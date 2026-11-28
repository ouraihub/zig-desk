//! Main-thread cache for visible, registered generated images. One decode runs at a time.
const Cache = @This();
const std = @import("std");
const store = @import("store");
const panel = @import("zig_kit_ai_ui");
const media = @import("media.zig");
const worker = @import("media_task.zig");
const receiving = @import("receiving.zig");
const Allocator = std.mem.Allocator;

pub const capacity = 32;
// The 240-point thumbnail needs 480 source pixels on a 200% display.
const side = 480;
const Item = struct {
    id: i64,
    preview: ?media.Preview,
    allocator: Allocator,
};

items: [capacity]Item = undefined,
len: usize = 0,
next: usize = 0,
task: ?struct {
    worker: *worker.Task,
    conversation: i64,
    ref: panel.GeneratedRef,
    allocator: Allocator,
} = null,

pub fn start(
    cache: *Cache,
    data: *store.Data,
    a: Allocator,
    wake: ?worker.Wake,
    snapshot: panel.Snapshot,
    ref: panel.GeneratedRef,
) void {
    if (cache.task != null or !registered(snapshot, ref)) return;
    const conversation = snapshot.selected orelse return;
    for (cache.items[0..cache.len]) |item| if (item.id == ref.id) return;
    const task = receiving.startPreview(data, a, wake, snapshot, .{ .generated = ref }, side) catch {
        cache.insert(.{ .id = ref.id, .preview = null, .allocator = a });
        return;
    };
    cache.task = .{ .worker = task, .conversation = conversation, .ref = ref, .allocator = a };
}

pub fn drain(cache: *Cache, snapshot: panel.Snapshot) void {
    const pending = cache.task orelse return;
    if (!pending.worker.ready()) return;
    cache.task = null;
    var result = pending.worker.take();
    if (snapshot.selected != pending.conversation or !registered(snapshot, pending.ref)) {
        result.deinit(pending.allocator);
        return;
    }
    const preview = if (result == .preview) result.preview else null;
    if (preview == null) result.deinit(pending.allocator);
    cache.insert(.{ .id = pending.ref.id, .preview = preview, .allocator = pending.allocator });
}

pub fn project(cache: *const Cache, out: *[capacity]panel.Thumbnail) []const panel.Thumbnail {
    for (out[0..cache.len], cache.items[0..cache.len]) |*entry, item| {
        entry.* = .{
            .id = item.id,
            .pixels = if (item.preview) |image| image.source().pixels else null,
        };
    }
    return out[0..cache.len];
}

pub fn shutdown(cache: *Cache) void {
    if (cache.task) |pending| pending.worker.shutdown();
    cache.task = null;
}

pub fn deinit(cache: *Cache) void {
    cache.shutdown();
    for (cache.items[0..cache.len]) |*item| free(item);
    cache.* = .{};
}

fn insert(cache: *Cache, item: Item) void {
    if (cache.len == capacity) free(&cache.items[cache.next]) else cache.len += 1;
    cache.items[cache.next] = item;
    cache.next = (cache.next + 1) % capacity;
}

fn free(item: *Item) void {
    if (item.preview) |*preview| preview.deinit(item.allocator);
}

fn registered(snapshot: panel.Snapshot, ref: panel.GeneratedRef) bool {
    for (snapshot.entries) |entry| {
        if (entry.id == ref.attempt) return std.mem.indexOfScalar(i64, entry.generated, ref.id) != null;
    }
    return false;
}
