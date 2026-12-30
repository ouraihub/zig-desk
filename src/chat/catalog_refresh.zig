//! Main-thread catalog refresh; one existing detection worker at a time.
const std = @import("std");
const store = @import("store");
const provider = @import("zigui_model_provider");
const detection = @import("../models/detection_job.zig");
const log = @import("zig_kit_support").diagnostics;
const catalog = store.model_catalog;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const State = struct {
    snapshot: ?catalog.Snapshot = null,
    detection_state: detection.State = .{},
    next: usize = 0,
    added: usize = 0,
    checked: usize = 0,
    failed: usize = 0,
    stale: usize = 0,
    trace: ?[24]u8 = null,
    code: ?log.Code = null,
    text: [256]u8 = undefined,
    text_len: usize = 0,

    pub fn notice(s: *const State) []const u8 {
        return s.text[0..s.text_len];
    }

    pub fn report(s: *State, comptime fmt: []const u8, args: anytype) void {
        const message: []const u8 = std.fmt.bufPrint(&s.text, fmt, args) catch "目录刷新状态过长";
        if (message.ptr != &s.text) @memcpy(s.text[0..message.len], message);
        s.text_len = message.len;
    }

    pub fn start(s: *State, saved: catalog.Snapshot) void {
        s.snapshot = saved;
        s.next = 0;
        s.added = 0;
        s.checked = 0;
        s.failed = 0;
        s.stale = 0;
        s.trace = null;
        s.code = null;
        s.report("正在刷新模型目录…", .{});
    }

    /// Returns true when settings need to read the database again.
    pub fn drain(s: *State, data: *store.Data, a: Allocator, wake: ?detection.Wake) bool {
        const saved = s.snapshot orelse return false;
        var changed = false;
        if (s.detection_state.job != null) {
            s.detection_state.drain(&data.log, false);
            if (s.detection_state.job != null) return false;
            changed = s.consume(data, a, saved.endpoints[s.next - 1]);
        }
        while (s.next < saved.endpoints.len) {
            const route = saved.endpoints[s.next];
            s.next += 1;
            if (!eligible(saved, route)) continue;
            const current = routeStillEnabled(data, route) catch {
                s.failure(.storage_read_failed, null);
                continue;
            };
            if (!current) {
                s.stale += 1;
                continue;
            }
            s.detection_state.start(data, a, route, wake);
            if (s.detection_state.job != null) return changed;
            changed = s.consume(data, a, route) or changed;
        }
        if (s.checked == 0 and s.failed == 0 and s.stale == 0) {
            s.report("没有已启用的已保存线路；未请求网络", .{});
        } else if (s.failed != 0) {
            s.report("新增 {d} 个模型；{d} 条线路失败（{s}）", .{
                s.added, s.failed, @tagName(s.code orelse .transport_failed),
            });
        } else {
            s.report("已刷新 {d} 条线路，新增 {d} 个模型；跳过 {d} 条已变更线路", .{
                s.checked, s.added, s.stale,
            });
        }
        s.clear();
        return changed;
    }

    fn consume(s: *State, data: *store.Data, a: Allocator, route: catalog.Endpoint) bool {
        defer s.detection_state.discard();
        const result = s.detection_state.notice orelse {
            s.failure(.worker_start_failed, null);
            return false;
        };
        const ids = s.detection_state.candidatesFor(route.id) orelse {
            s.failure(resultCode(result.result), result.trace);
            return false;
        };
        var op = data.log.begin(.model_catalog_write) catch {
            s.failure(.storage_write_failed, null);
            return false;
        };
        const count = merge(data, a, route, ids) catch |err| {
            const code: log.Code = switch (err) {
                error.CatalogLimit, error.InvalidInput => .invalid_catalog_input,
                error.ReadFailed => .storage_read_failed,
                else => .storage_write_failed,
            };
            s.failure(code, op.traceId());
            finish(data, &op, .{ .failed = code });
            return err == error.RollbackFailed;
        };
        if (count) |n| {
            s.added += n;
            s.checked += 1;
            finish(data, &op, .completed);
            return n != 0;
        }
        s.stale += 1;
        finish(data, &op, .cancelled);
        return false;
    }

    fn failure(s: *State, code: log.Code, trace: ?[24]u8) void {
        s.failed += 1;
        if (s.code == null or (s.trace == null and trace != null)) {
            s.trace = trace;
            s.code = code;
        }
    }

    pub fn shutdown(s: *State, data: *store.Data) void {
        s.detection_state.drain(&data.log, true);
        s.clear();
    }

    fn clear(s: *State) void {
        s.detection_state.discard();
        if (s.snapshot) |*saved| saved.deinit();
        s.snapshot = null;
    }
};

fn eligible(saved: catalog.Snapshot, route: catalog.Endpoint) bool {
    if (!route.enabled) return false;
    for (saved.providers) |entry| {
        if (eql(u8, entry.id, route.provider_id)) return entry.enabled;
    }
    return false;
}

fn merge(data: *store.Data, a: Allocator, route: catalog.Endpoint, ids: []const []const u8) !?usize {
    const db = data.models();
    if (!try routeStillEnabled(data, route)) return null;
    const candidates = try a.alloc(@TypeOf(db).Synced, ids.len);
    defer a.free(candidates);
    for (candidates, ids) |*candidate, id| candidate.* = .{
        .id = id,
        .purpose = switch (provider.inferModelPurpose(id)) {
            inline else => |kind| @field(catalog.Purpose, @tagName(kind)),
        },
    };
    return try db.addDiscovered(route.id, candidates);
}

fn routeStillEnabled(data: *store.Data, route: catalog.Endpoint) !bool {
    var rows = try data.provider_db.query(
        "SELECT 1 FROM endpoints e JOIN providers p ON p.id=e.provider_id " ++
            "WHERE e.id=?1 AND e.provider_id=?2 AND e.base_url=?3 AND e.protocol=?4 " ++
            "AND e.enabled=1 AND p.enabled=1",
        &.{ catalog.text(route.id), catalog.text(route.provider_id), catalog.text(route.base_url), catalog.text(@tagName(route.protocol)) },
    );
    defer rows.deinit();
    return rows.next();
}

fn resultCode(result: detection.Result) log.Code {
    return switch (result) {
        .local => |failure| switch (failure) {
            inline else => |code| @field(log.Code, @tagName(code)),
        },
        .remote => |remote| switch (remote) {
            .status => .http_status,
            .models => .transport_failed,
            .failed => |failure| switch (failure) {
                .request_timeout, .request_cancelled => .transport_failed,
                inline else => |code| @field(log.Code, @tagName(code)),
            },
        },
    };
}

pub fn finish(data: *store.Data, op: *log.Operation, outcome: log.Outcome) void {
    op.finish(&data.log, outcome) catch std.log.warn("chat.models.log_failed", .{});
}

pub fn reload(chat: *@import("controller.zig").State, data: *store.Data, a: Allocator, force: bool) void {
    const s = &chat.model_refresh;
    if (s.snapshot != null) return;
    var op = data.log.begin(.model_catalog_read) catch {
        s.report("无法开始目录刷新；旧目录保留", .{});
        s.trace = null;
        return;
    };
    var saved = data.models().read(a) catch return readFailed(s, data, &op);
    chat.installModels(a, saved) catch {
        saved.deinit();
        return readFailed(s, data, &op);
    };
    finish(data, &op, .completed);
    s.trace = null;
    if (force and chat.available) {
        s.start(saved);
    } else {
        saved.deinit();
        if (force) s.report("模型传输不可用；未请求网络", .{}) else s.report("已重新载入本地目录：{d} 个聊天模型", .{chat.snapshot.models.len});
    }
}

fn readFailed(s: *State, data: *store.Data, op: *log.Operation) void {
    s.trace = op.traceId();
    s.report("无法读取模型目录；旧目录保留", .{});
    finish(data, op, .{ .failed = .storage_read_failed });
}
