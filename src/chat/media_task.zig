//! One-shot worker tasks for explicit media picking and preview decoding.
const std = @import("std");
const media = @import("media.zig");
const job = @import("job.zig");
const App = @import("zig_kit_design").native.App;
const Allocator = std.mem.Allocator;

pub const Wake = job.Wake;
pub const Error = media.Error || error{Cancelled};
const retry_interval: std.Io.Duration = .fromMilliseconds(20);

pub const Result = union(enum) {
    pick: ?media.Attachment,
    preview: media.Preview,
    failed: Error,

    pub fn deinit(result: *Result, a: Allocator) void {
        switch (result.*) {
            .pick => |*v| if (v.*) |*attachment| attachment.deinit(a),
            .preview => |*v| v.deinit(a),
            .failed => {},
        }
        result.* = .{ .failed = error.Cancelled };
    }
};

const Request = union(enum) {
    paste_png: u32,
    pick: struct { kind: media.Kind, budget: usize },
    preview: struct { mime: []const u8, bytes: []const u8, side: u32 },
};

pub const Task = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    request: Request,
    wake: ?Wake,
    cancel: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    completed: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    result: Result = undefined,

    pub fn startPaste(a: Allocator, io: std.Io, sequence: u32, wake: ?Wake) !*Task {
        return start(a, io, .{ .paste_png = sequence }, wake);
    }

    pub fn startPick(a: Allocator, io: std.Io, kind: media.Kind, budget: usize, wake: ?Wake) !*Task {
        return start(a, io, .{ .pick = .{ .kind = kind, .budget = budget } }, wake);
    }

    pub fn startPreview(a: Allocator, io: std.Io, arena: std.heap.ArenaAllocator, mime: []const u8, bytes: []const u8, side: u32, wake: ?Wake) !*Task {
        return startOwned(a, io, arena, .{ .preview = .{ .mime = mime, .bytes = bytes, .side = side } }, wake);
    }

    pub fn ready(task: *const Task) bool {
        return task.completed.load(.acquire);
    }

    pub fn take(task: *Task) Result {
        std.debug.assert(task.ready());
        task.stop.store(true, .release);
        task.thread.join();
        const result = task.result;
        task.destroy();
        return result;
    }

    pub fn shutdown(task: *Task) void {
        task.cancel.store(true, .release);
        task.stop.store(true, .release);
        task.thread.join();
        task.result.deinit(task.allocator);
        task.destroy();
    }

    fn start(a: Allocator, io: std.Io, request: Request, wake: ?Wake) !*Task {
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        return startOwned(a, io, arena, request, wake);
    }

    fn startOwned(a: Allocator, io: std.Io, arena: std.heap.ArenaAllocator, request: Request, wake: ?Wake) !*Task {
        const task = try a.create(Task);
        errdefer a.destroy(task);
        task.* = .{ .allocator = a, .arena = arena, .io = io, .request = request, .wake = wake };
        task.thread = try std.Thread.spawn(.{}, run, .{task});
        return task;
    }

    fn run(task: *Task) void {
        task.result = task.execute();
        task.completed.store(true, .release);
        task.notify();
    }

    fn execute(task: *Task) Result {
        if (task.cancel.load(.acquire)) return .{ .failed = error.Cancelled };
        return switch (task.request) {
            .paste_png => |seq| .{ .pick = media.pastePng(task.allocator, seq) catch |err| return .{ .failed = err } },
            .pick => |r| .{ .pick = media.pick(task.io, task.allocator, r.kind, r.budget) catch |err| return .{ .failed = err } },
            .preview => |r| .{ .preview = media.decodeSizedPreview(task.allocator, r.mime, r.bytes, r.side) catch |err| return .{ .failed = err } },
        };
    }

    fn notify(task: *Task) void {
        const wake = task.wake orelse return;
        while (!task.stop.load(.acquire)) {
            if (App.onMain(wake.context, wake.callback)) return;
            task.io.sleep(retry_interval, .awake) catch return;
        }
    }

    fn destroy(task: *Task) void {
        const a = task.allocator;
        task.arena.deinit();
        a.destroy(task);
    }
};
