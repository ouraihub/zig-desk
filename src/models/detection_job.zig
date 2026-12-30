//! One outstanding request. Worker borrows only owned inputs and publishes one result.
const std = @import("std");
const provider = @import("zigui_model_provider");
// Kit preserves the HTTP status for the UI and 401/403/429 rotation, plus Desk's URL and paging rules.
const discovery = @import("zig_kit_model_discovery");
const store = @import("store");
const log = @import("zig_kit_support").diagnostics;
const Allocator = std.mem.Allocator;
const secrets = @import("zig_kit_support").secrets;

pub const Result = union(enum) {
    remote: discovery.Result,
    local: enum { storage_read_failed, worker_start_failed, no_enabled_key, invalid_catalog_input },
};

const Keys = struct {
    count: usize,
    ciphertexts: []const []const u8,

    pub fn open(keys: Keys, index: usize) secrets.Error!*secrets.Secret {
        return secrets.open(std.heap.page_allocator, keys.ciphertexts[index]);
    }
};

pub const Wake = struct {
    context: *anyopaque,
    callback: *const fn (?*anyopaque) callconv(.c) void,
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    url: [:0]const u8,
    keys: []const []const u8,
    endpoint_id: []const u8,
    protocol: store.model_catalog.Protocol,
    wake: ?Wake,
    operation: log.Operation,
    thread: std.Thread = undefined,
    cancel: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    result: discovery.Result = undefined,
    discarded: bool = false,

    fn run(job: *Job) void {
        job.result = discovery.run(job.arena.allocator(), job.io, &job.cancel, job.url, job.protocol, Keys{
            .count = job.keys.len,
            .ciphertexts = job.keys,
        });
        job.ready.store(true, .release);
        const wake = job.wake orelse return;
        const App = @import("zig_kit_design").native.App;
        while (!job.stop.load(.acquire)) {
            if (App.onMain(wake.context, wake.callback)) return;
            job.io.sleep(.fromMilliseconds(20), .awake) catch return;
        }
    }
};

pub const State = struct {
    job: ?*Job = null,
    notice: ?Notice = null,
    candidates: []const []const u8 = &.{},
    route: []const u8 = "", // Owned route ID the candidates came from.
    allocator: ?Allocator = null,
    available: bool = false,

    pub const Notice = struct { result: Result, trace: [24]u8 };

    pub fn start(s: *State, data: *store.Data, a: Allocator, line: store.model_catalog.Endpoint, wake: ?Wake) void {
        if (s.job != null) return;
        s.discard();
        s.allocator = a;
        var op = data.log.begin(.model_catalog_check) catch {
            return;
        };
        s.job = spawn(data, a, line, wake, op) catch |err| {
            s.notice = .{ .trace = op.traceId(), .result = .{ .local = switch (err) {
                error.InvalidUrl => .invalid_catalog_input,
                error.NoEnabledKey => .no_enabled_key,
                error.ReadFailed => .storage_read_failed,
                else => .worker_start_failed,
            } } };
            finish(&data.log, &op, s.notice.?.result);
            return;
        };
    }

    pub fn cancel(s: *State) void {
        if (s.job) |job| job.cancel.store(true, .release);
    }

    /// Callers close any sync dialog first: it borrows `candidates`.
    pub fn discard(s: *State) void {
        s.notice = null;
        s.freeCandidates();
        if (s.job) |job| {
            job.discarded = true;
            s.cancel();
        }
    }

    pub fn cancelling(s: *const State) bool {
        return if (s.job) |job| job.cancel.load(.acquire) else false;
    }

    /// Candidates from the last successful detection of `route`, if any.
    pub fn candidatesFor(s: *const State, route: []const u8) ?[]const []const u8 {
        if (s.notice == null or s.notice.?.result != .remote) return null;
        if (s.notice.?.result.remote != .models or !std.mem.eql(u8, s.route, route)) return null;
        return s.candidates;
    }

    pub fn drain(s: *State, logger: *log.Logger, shutdown: bool) void {
        const job = s.job orelse return;
        if (shutdown) s.discard() else if (!job.ready.load(.acquire)) return;
        job.stop.store(true, .release);
        job.thread.join();
        s.job = null;
        var result: Result = .{ .remote = job.result };
        // OutOfMemory maps to transport_failed, as in model_discovery itself.
        if (!job.discarded and job.result == .models) keep: {
            result = .{ .remote = .{ .failed = .transport_failed } };
            const a = s.allocator orelse break :keep;
            const models = job.result.models;
            const owned = a.alloc([]const u8, models.len) catch break :keep;
            for (owned) |*id| id.* = "";
            s.candidates = owned;
            for (models, owned) |id, *copy| copy.* = a.dupe(u8, id) catch {
                s.freeCandidates();
                break :keep;
            };
            s.route = a.dupe(u8, job.endpoint_id) catch {
                s.freeCandidates();
                break :keep;
            };
            result = .{ .remote = .{ .models = s.candidates } }; // The job arena is freed below.
        }
        if (!job.discarded) s.notice = .{ .result = result, .trace = job.operation.traceId() };
        finish(logger, &job.operation, result);
        const child = job.arena.child_allocator;
        job.arena.deinit();
        child.destroy(job);
    }

    fn freeCandidates(s: *State) void {
        const a = s.allocator orelse return;
        provider.freeModels(a, s.candidates);
        a.free(s.route);
        s.candidates = &.{};
        s.route = "";
        s.allocator = null;
    }
};

fn spawn(
    data: *store.Data,
    a: Allocator,
    line: store.model_catalog.Endpoint,
    wake: ?Wake,
    op: log.Operation,
) !*Job {
    const job = try a.create(Job);
    errdefer a.destroy(job);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const url = try discovery.url(owned, line.base_url, line.protocol);
    const keys = loadKeys(data, owned, line.id) catch |err| switch (err) {
        error.NoEnabledKey, error.OutOfMemory => return err,
        else => return error.ReadFailed,
    };
    job.* = .{
        .arena = arena,
        .io = data.io,
        .url = url,
        .keys = keys,
        .endpoint_id = try owned.dupe(u8, line.id),
        .protocol = line.protocol,
        .wake = wake,
        .operation = op,
    };
    job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    return job;
}

fn loadKeys(data: *store.Data, a: Allocator, route: []const u8) ![]const []const u8 {
    const text = store.model_catalog.text;
    var rows = try data.provider_db.query(
        "SELECT k.enabled,k.ciphertext FROM endpoint_keys k " ++
            "JOIN endpoints e ON e.id=k.endpoint_id WHERE e.id=?1 " ++
            "ORDER BY COALESCE(k.id=e.preferred_key_id,0) DESC,k.position,k.id",
        &.{text(route)},
    );
    defer rows.deinit();
    var had_keys = false;
    var keys: std.ArrayList([]const u8) = .empty;
    while (try rows.next()) {
        had_keys = true;
        if (try rows.integer(0) == 1) try keys.append(a, try a.dupe(u8, try rows.blob(1)));
    }
    if (had_keys and keys.items.len == 0) return error.NoEnabledKey;
    return keys.items;
}

fn finish(logger: *log.Logger, op: *log.Operation, result: Result) void {
    op.finish(logger, switch (result) {
        .local => |failure| switch (failure) {
            inline else => |tag| .{ .failed = @field(log.Code, @tagName(tag)) },
        },
        .remote => |remote| switch (remote) {
            .models => .completed,
            .status => .{ .failed = .http_status },
            .failed => |failure| switch (failure) {
                .request_timeout => .timeout,
                .request_cancelled => .cancelled,
                inline else => |tag| .{ .failed = @field(log.Code, @tagName(tag)) },
            },
        },
    }) catch std.log.warn("settings.models.log_failed", .{});
}
