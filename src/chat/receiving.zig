//! Main-thread completion of a user-initiated attachment or preview.
const std = @import("std");
const store = @import("store");
const State = @import("controller.zig").State;
const panel = @import("zig_kit_ai_ui");
const worker = @import("media_task.zig");

pub fn finish(s: *State, data: *store.Data, a: std.mem.Allocator) void {
    const storage = store.chat_storage;
    const r = if (s.run) |*run| run else return;
    const done = if (r.terminal) |*terminal| terminal else return;
    const status: storage.Status = switch (done.result) {
        .success => .completed,
        .failure, .status => .failed,
        .cancelled => .cancelled,
        .timeout => .timeout,
    };
    var sources: [32]storage.extras.Source = undefined;
    var count: usize = 0;
    if (done.result == .success) {
        const list = &done.result.success.response.sources;
        count = list.len;
        for (list.entries[0..count], sources[0..count]) |item, *source|
            source.* = .{ .url = list.bytes[item.url..item.end], .title = list.bytes[item.title..item.title_end] };
    }
    var rounds: [panel.Activity.round_limit]panel.Activity.Round = undefined;
    State.db(data).finishWith(
        r.conversation,
        r.attempt,
        status,
        r.output.items,
        done.details.chatUsage(),
        sources[0..count],
        done.details.project(&rounds),
    ) catch {
        s.notice = "保存回答失败。请重试保存；不会重复请求。";
        return;
    };
    s.trace = if (status == .completed) null else r.operation.traceId();
    s.http_status = if (done.result == .status) done.result.status else null;
    s.notice = done.result.notice();
    @import("controller.zig").complete(&r.operation, data, done.result.terminal());
    r.output.deinit(a);
    s.run = null;
    s.reload(data, a) catch {
        s.loaded = false;
        s.notice = "回答已保存，但未能刷新历史。";
    };
}

pub fn startPreview(data: *store.Data, a: std.mem.Allocator, wake: ?worker.Wake, snap: panel.Snapshot, ref: panel.MediaRef, side: u32) !*worker.Task {
    const conversation = snap.selected orelse return error.NotFound;
    const st: store.chat_storage.Store = .{ .db = &data.chat_db };
    var arena: std.heap.ArenaAllocator = .init(a);
    errdefer arena.deinit();
    if (ref == .generated) {
        const target = ref.generated;
        for (snap.entries) |e| {
            if (e.id != target.attempt) continue;
            if (std.mem.indexOfScalar(i64, e.generated, target.id) == null) break;
            const img = try st.extrasStore().image(arena.allocator(), e.id, target.id);
            return worker.Task.startPreview(a, data.io, arena, img.mime, img.bytes, side, wake);
        }
        return error.NotFound;
    }
    const files = switch (ref) {
        .draft => try st.extrasStore().attachments(arena.allocator(), .draft, conversation),
        .turn => |m| blk: {
            for (snap.entries) |e| if (e.turn == m.turn) break :blk try st.extrasStore().attachments(arena.allocator(), .turn, m.turn);
            return error.NotFound;
        },
        .generated => return error.NotFound,
    };
    const id = switch (ref) {
        .draft => |v| v,
        .turn => |v| v.id,
        .generated => return error.NotFound,
    };
    for (files) |f| if (f.id == id and !std.mem.eql(u8, f.mime, "text/plain"))
        return worker.Task.startPreview(a, data.io, arena, f.mime, f.bytes, side, wake);
    return error.NotFound;
}

pub fn receiveMedia(s: *State, data: *store.Data, a: std.mem.Allocator) bool {
    const task = s.media_job orelse return false;
    if (!task.ready()) return false;
    s.media_job = null;
    var result = task.take();
    defer result.deinit(a);
    if (s.close_requested) return false;
    switch (result) {
        .preview => |preview| {
            s.clearPreview();
            s.preview_generation +%= 1;
            s.preview = .{ .value = preview, .allocator = a };
            result = .{ .failed = error.Cancelled }; // Ownership moved to the view host.
            return false;
        },
        .failed => {
            s.notice = "无法读取附件或预览；请检查文件格式和大小。";
            return false;
        },
        .pick => |maybe| {
            const file = maybe orelse return false;
            const st: store.chat_storage.Store = .{ .db = &data.chat_db };
            const id = s.ensureConversation(st) catch {
                s.notice = "无法保存附件。";
                return false;
            };
            _ = st.extrasStore().addDraft(id, file.name, file.mime, file.bytes) catch {
                s.notice = "无法保存附件或已达到附件上限。";
                return false;
            };
            return true;
        },
    }
}

pub fn commitImages(s: *State, data: *store.Data, a: std.mem.Allocator, job: *@import("job.zig").Job, attempt: i64) void {
    var result = job.takeImages() orelse return;
    defer result.deinit(std.heap.smp_allocator);
    data.chat_db.transaction(Batch{ .id = attempt, .images = result.images }, saveImages) catch {
        s.notice = "无法保存生成的图片。";
        job.image_ack.store(2, .release);
        return;
    };
    job.image_ack.store(1, .release);
    s.reload(data, a) catch {
        s.loaded = false;
    };
}

const Batch = struct { id: i64, images: []const @import("zig_kit_ai").image_generation.Image };
fn saveImages(db: *const @import("zig_kit_support").sqlite.Database, batch: Batch) @import("zig_kit_support").sqlite.Error!void {
    const extras: store.chat_storage.extras.Store = .{ .db = db };
    for (batch.images) |img| {
        _ = extras.addImage(batch.id, img.mime, img.bytes) catch return error.WriteFailed;
    }
}
