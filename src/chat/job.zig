//! The owner drains merged deltas; only the worker runs the wire request.
const std = @import("std");
const wire = @import("zig_kit_ai");
const support = @import("zig_kit_support");
const log = support.diagnostics;
const App = @import("zig_kit_design").native.App;
const Allocator = std.mem.Allocator;

pub const Wake = @import("../search/job.zig").Wake;
const images = wire.image_generation;
const media = @import("media.zig");
const journal = @import("journal.zig");
pub const Completion = struct { result: Result, details: journal.Journal = .{} };
pub const Painting = struct {
    url: []const u8,
    model: []const u8,
    secret: ?*support.secrets.Secret,
};

pub const Result = union(enum) {
    success: struct {
        response: wire.Result,
        image: enum { normal, not_called, failed } = .normal,
    },
    failure: log.Code,
    status: u16,
    cancelled,
    timeout,

    pub fn terminal(result: Result) log.Outcome {
        return switch (result) {
            .success => .completed,
            .failure => |code| .{ .failed = code },
            .status => |code| .{ .http_status = code },
            .cancelled => .cancelled,
            .timeout => .timeout,
        };
    }

    pub fn notice(result: Result) []const u8 {
        return switch (result) {
            .success => |ok| switch (ok.image) {
                .normal => "",
                .not_called => "已开启生图，但聊天模型没有调用生图工具。请换支持工具调用的聊天模型，再发送一次。",
                .failed => "已调用生图工具，但没有得到可保存的图片。请检查生图模型的线路、密钥及额度。",
            },
            .status => |code| statusNotice(code),
            .failure => "模型请求失败或回复不完整。",
            .cancelled => "已停止生成。",
            .timeout => "模型请求超时。",
        };
    }
};

pub fn statusNotice(code: u16) []const u8 {
    return switch (code) {
        400, 422 => "模型服务拒绝了请求参数，请检查模型配置和推理档位。",
        401, 403 => "模型服务拒绝授权，请检查线路密钥和模型权限。",
        404 => "模型服务未找到接口或模型，请检查线路地址、协议和模型 ID。",
        429 => "模型服务限制了请求频率或额度，请检查服务商账户。",
        500...599 => "模型服务返回服务器错误，请稍后重试。",
        else => "模型服务拒绝请求，具体状态见诊断详情。",
    };
}

const capacity = 256 * 1024;
const retry_interval: std.Io.Duration = .fromMilliseconds(20);

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    options: wire.Options,
    secret: ?*support.secrets.Secret,
    painting: ?Painting = null,
    generated: ?images.Result = null, // Protected by mutex.
    published_image_round: ?usize = null, // Worker writes; owner reads only after join.
    image_ack: std.atomic.Value(u8) = .init(0),
    drawing_phase: std.atomic.Value(DrawingPhase) = .init(.waiting),
    wake: ?Wake,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    wake_pending: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    bytes: [capacity]u8 = undefined,
    len: usize = 0,
    thread: std.Thread = undefined,
    result: Result = undefined,
    details: journal.Journal = .{}, // Protected by mutex until join.
    deadline: std.Io.Clock.Timestamp = undefined,
    sink_timeout: bool = false,

    const DrawingPhase = enum(u8) { waiting, generating, continuing };

    /// A fixed presentation label, sampled on the owner thread while the job is live.
    pub fn drawingProgress(j: *const Job) ?[]const u8 {
        if (j.painting == null) return null;
        return switch (j.drawing_phase.load(.acquire)) {
            .waiting => "等待聊天模型调用生图工具…",
            .generating => "图片生成中…",
            .continuing => "正在根据生图结果继续回复…",
        };
    }

    fn setDrawingPhase(j: *Job, phase: DrawingPhase) void {
        j.drawing_phase.store(phase, .release);
        // Progress is advisory; data delivery and the terminal update still retry their wakes.
        _ = j.notify();
    }

    /// Validate on the owner before saving; start only after commit. Copies all request
    /// slices and takes `secret` only on success. `options.key` must be null.
    /// Wake context belongs to the host and must outlive any queued callback (not the job).
    pub fn start(
        a: Allocator,
        io: std.Io,
        options: wire.Options,
        secret: ?*support.secrets.Secret,
        painting: ?Painting,
        wake: ?Wake,
    ) !*Job {
        if (options.key != null) return error.InvalidInput;
        const j = try a.create(Job);
        errdefer a.destroy(j);
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const aa = arena.allocator();
        var owned = options;
        owned.base_url = try aa.dupe(u8, options.base_url);
        owned.model = try aa.dupe(u8, options.model);
        owned.effort = if (options.effort) |effort| try aa.dupe(u8, effort) else null;
        const messages = try aa.alloc(wire.Message, options.messages.len);
        for (messages, options.messages) |*dst, src| {
            const attached = try aa.alloc(wire.Image, src.images.len);
            for (attached, src.images) |*image, item| image.* = .{
                .mime = try aa.dupe(u8, item.mime),
                .data = try aa.dupe(u8, item.data),
            };
            dst.* = .{ .role = src.role, .text = try aa.dupe(u8, src.text), .images = attached };
        }
        owned.messages = messages;
        const owned_painting: ?Painting = if (painting) |p| .{
            .url = try aa.dupe(u8, p.url),
            .model = try aa.dupe(u8, p.model),
            .secret = p.secret,
        } else null;
        j.* = .{ .arena = arena, .io = io, .options = owned, .secret = secret, .painting = owned_painting, .wake = wake };
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    fn run(j: *Job) void {
        j.result = j.execute();
        j.done.store(true, .release);
        // Once ready, the worker can only be in this retry loop. take/abort stop it
        // before joining, even if the platform cannot accept another callback.
        while (!j.stop.load(.acquire) and !j.notify()) {
            j.io.sleep(retry_interval, .awake) catch return;
        }
    }

    fn execute(j: *Job) Result {
        var options = j.options;
        options.key = if (j.secret) |secret| secret.borrow() else null;
        var calls: [wire.Activity.image_limit]wire.ImageExchange = undefined;
        var sources: wire.Sources = .{};
        for (0..wire.Activity.image_limit + 1) |i| {
            options.image_exchange = calls[0..i];
            options.generation = j.painting != null and i < calls.len;
            const slot = j.recordRound(.{});
            var result = j.round(options);
            if (result != .success) return result;
            const reply = &result.success.response;
            j.mutex.lockUncancelable(j.io);
            j.details.rounds[slot].usage = reply.usage;
            j.mutex.unlock(j.io);
            sources.merge(&reply.sources);
            const call = reply.image_call orelse {
                reply.sources = sources;
                if (j.painting != null) {
                    result.success.image = if (i == 0) .not_called else .failed;
                    for (calls[0..i]) |*previous| if (previous.succeeded) {
                        result.success.image = .normal;
                        break;
                    };
                }
                return result;
            };
            if (i >= calls.len) return .{ .failure = .response_invalid };
            for (calls[0..i]) |*prior| if (std.mem.eql(u8, prior.call.id(), call.id()))
                return .{ .failure = .response_invalid };
            const p = j.painting orelse return .{ .failure = .response_invalid };
            j.mutex.lockUncancelable(j.io);
            j.details.calls[i] = call;
            j.mutex.unlock(j.io);
            const tool_slot = j.recordRound(.{ .call = i });
            j.setDrawingPhase(.generating);
            const outcome = j.paint(p, &call, tool_slot);
            j.mutex.lockUncancelable(j.io);
            j.details.rounds[tool_slot].outcome = outcome;
            j.mutex.unlock(j.io);
            calls[i] = .{ .call = call, .succeeded = outcome == .saved };
            if (j.cancel.load(.acquire)) return .cancelled;
            if (j.image_ack.load(.acquire) == 2) return .{ .failure = .storage_write_failed };
            j.setDrawingPhase(.continuing);
        }
        return .{ .failure = .response_invalid };
    }

    fn recordRound(j: *Job, item: journal.Item) usize {
        j.mutex.lockUncancelable(j.io);
        defer j.mutex.unlock(j.io);
        const slot = j.details.len;
        j.details.rounds[slot] = item;
        j.details.len += 1;
        return slot;
    }

    /// Only metadata is copied; call strings remain immutable until take/abort.
    pub fn project(j: *Job, out: *[wire.Activity.round_limit]wire.Activity.Round) []const wire.Activity.Round {
        j.mutex.lockUncancelable(j.io);
        defer j.mutex.unlock(j.io);
        return j.details.project(out);
    }

    fn paint(j: *Job, p: Painting, call: *const wire.ImageCall, slot: usize) wire.Activity.ImageOutcome {
        const a = std.heap.smp_allocator;
        const deadline: std.Io.Clock.Timestamp = .fromNow(j.io, .{ .clock = .awake, .raw = .fromSeconds(180) });
        var result = images.run(a, j.io, .{
            .base_url = p.url,
            .model = p.model,
            .key = if (p.secret) |key| key.borrow() else null,
            .prompt = call.prompt(),
            .size = call.size(),
        }, &j.cancel, deadline) catch |err| return switch (err) {
            error.Cancelled => .cancelled,
            error.TimedOut => .timeout,
            else => .request_failed,
        };
        j.mutex.lockUncancelable(j.io);
        j.details.rounds[slot].usage = result.usage;
        j.mutex.unlock(j.io);
        for (result.images) |image| _ = media.validate(a, image.mime, image.bytes) catch {
            result.deinit(a);
            return .invalid_image;
        };
        j.image_ack.store(0, .release);
        j.mutex.lockUncancelable(j.io);
        j.published_image_round = slot;
        j.generated = result;
        j.mutex.unlock(j.io);
        while (!j.cancel.load(.acquire) and deadline.durationFromNow(j.io).raw.nanoseconds > 0) {
            if (j.image_ack.load(.acquire) != 0)
                return if (j.image_ack.load(.acquire) == 1) .saved else .save_failed;
            _ = j.notify();
            j.io.sleep(retry_interval, .awake) catch break;
        }
        return switch (j.image_ack.load(.acquire)) {
            1 => .saved,
            2 => .save_failed,
            else => if (j.cancel.swap(true, .acq_rel)) .cancelled else .timeout,
        };
    }

    pub fn takeImages(j: *Job) ?images.Result {
        if (!j.mutex.tryLock()) return null;
        defer j.mutex.unlock(j.io);
        const result = j.generated;
        j.generated = null;
        return result;
    }

    fn round(j: *Job, options: wire.Options) Result {
        j.deadline = .fromNow(j.io, .{ .clock = .awake, .raw = wire.request_timeout });
        // Wire scratch stays on this thread; the owner's allocator need not be thread-safe.
        const response = wire.execute(std.heap.smp_allocator, j.io, &j.cancel, options, .{
            .context = j,
            .append = append,
        }) catch |err| return switch (err) {
            error.Cancelled => .cancelled,
            error.TimedOut => .timeout,
            error.InvalidRequest,
            error.InvalidEndpoint,
            error.InvalidInput,
            error.InvalidEffort,
            error.InputTooLarge,
            error.InputBudgetExceeded,
            => .{ .failure = .invalid_catalog_input },
            error.ConsumerRejected => if (j.sink_timeout)
                .timeout
            else
                .{ .failure = .response_invalid },
            error.ResponseTooLarge => .{ .failure = .response_limit },
            error.InvalidResponse, error.ProviderFailed, error.IncompleteResponse => .{ .failure = .response_invalid },
            error.OutOfMemory, error.TransportFailed, error.TlsFailed, error.RedirectRejected => .{ .failure = .transport_failed },
        };
        return if (response.status >= 200 and response.status < 300)
            .{ .success = .{ .response = response } }
        else
            .{ .status = response.status };
    }

    /// One notification per drain; false means no callback was queued.
    fn notify(j: *Job) bool {
        const wake = j.wake orelse return true;
        if (j.wake_pending.swap(true, .acq_rel)) return true;
        if (App.onMain(wake.context, wake.callback)) return true;
        j.wake_pending.store(false, .release);
        return false;
    }

    fn append(context: *anyopaque, delta: []const u8) bool {
        const j: *Job = @ptrCast(@alignCast(context));
        var remaining = delta;
        while (remaining.len != 0) {
            const len = chunkLen(remaining);
            var fits = false;
            while (true) {
                if (j.cancel.load(.acquire)) return false;
                // Transport cannot check its time limit while inside the synchronous sink.
                if (j.deadline.durationFromNow(j.io).raw.nanoseconds <= 0) {
                    j.sink_timeout = true;
                    return false;
                }
                if (!fits) {
                    j.mutex.lockUncancelable(j.io);
                    fits = len <= j.bytes.len - j.len;
                    if (fits) {
                        @memcpy(j.bytes[j.len..][0..len], remaining[0..len]);
                        j.len += len;
                    }
                    j.mutex.unlock(j.io);
                }
                // Retry a failed post even if this delta fit: the provider might
                // send no further data for the rest of the request.
                if (j.notify() and fits) break;
                // ponytail: poll only under backpressure or failed enqueue; use a timed
                // space signal if throughput needs sub-20 ms resumption after a drain.
                j.io.sleep(retry_interval, .awake) catch return false;
            }
            remaining = remaining[len..];
        }
        return true;
    }

    /// Deltas from the wire are UTF-8. Keep ordinary deltas whole and split an
    /// oversized delta only at a code-point boundary, including on cancel/timeout.
    fn chunkLen(delta: []const u8) usize {
        if (delta.len <= capacity) return delta.len;
        var len: usize = capacity;
        while (delta[len] & 0xc0 == 0x80) len -= 1;
        return len;
    }

    /// Owner-only, never waits for the worker. An allocation failure retains the bytes;
    /// the owner must drain again or abort. Call again after ready() before take().
    pub fn consume(j: *Job, a: Allocator, dst: *std.ArrayList(u8)) !void {
        // Acknowledge before trying the lock. The acquire pairs with notify's swap
        // even if the worker coalesced its terminal wake into this callback.
        _ = j.wake_pending.swap(false, .acq_rel);
        if (!j.mutex.tryLock()) return;
        defer j.mutex.unlock(j.io);
        try dst.appendSlice(a, j.bytes[0..j.len]);
        j.len = 0;
    }

    pub fn ready(j: *const Job) bool {
        return j.done.load(.acquire);
    }

    /// Owner-only: requires ready and a final successful consume. Invalidates `j`.
    pub fn take(j: *Job) Completion {
        std.debug.assert(j.ready() and j.len == 0);
        return j.finish();
    }

    /// Owner-only: cancel, join and discard unread deltas. Returns the actual terminal
    /// outcome for logging, even if it was already a failure before cancellation.
    pub fn abort(j: *Job) Completion {
        j.cancel.store(true, .release);
        return j.finish();
    }

    fn finish(j: *Job) Completion {
        j.stop.store(true, .release);
        j.thread.join();
        // The owner can finish committing a claimed batch just as the worker stops waiting.
        if (j.published_image_round) |slot| switch (j.image_ack.load(.acquire)) {
            1 => j.details.rounds[slot].outcome = .saved,
            2 => j.details.rounds[slot].outcome = .save_failed,
            else => {},
        };
        const result: Completion = .{ .result = j.result, .details = j.details };
        if (j.secret) |secret| secret.deinit();
        if (j.painting) |p| if (p.secret) |secret| secret.deinit();
        if (j.generated) |*result_images| result_images.deinit(std.heap.smp_allocator);
        const a = j.arena.child_allocator;
        j.arena.deinit();
        a.destroy(j);
        return result;
    }
};

test "mailbox does not cut an oversized delta inside a code point" {
    var text: [capacity + 2]u8 = @splat('a');
    @memcpy(text[capacity - 1 ..], "€");
    try std.testing.expectEqual(capacity - 1, Job.chunkLen(&text));
    try std.testing.expectEqual(capacity, Job.chunkLen(text[0..capacity]));
}

test "draining a full mailbox preserves byte order and retains data on OOM" {
    const a = std.testing.allocator;
    const j = try a.create(Job);
    defer a.destroy(j);
    j.* = .{
        .arena = undefined,
        .io = std.testing.io,
        .options = undefined,
        .secret = null,
        .wake = null,
    };
    j.deadline = .fromNow(j.io, .{ .clock = .awake, .raw = wire.request_timeout });
    var dst: std.ArrayList(u8) = .empty;
    defer dst.deinit(a);

    const input = try a.alloc(u8, capacity);
    defer a.free(input);
    @memset(input, 'a');
    input[capacity - 1] = 'b';
    try std.testing.expect(Job.append(j, input));
    try std.testing.expectError(error.OutOfMemory, j.consume(std.testing.failing_allocator, &dst));
    try j.consume(a, &dst);
    try std.testing.expectEqualSlices(u8, input, dst.items);
    try std.testing.expect(Job.append(j, "end"));
    try j.consume(a, &dst);
    try std.testing.expectEqualStrings("end", dst.items[capacity..]);
}

test "cancelling an oversized delta unblocks its producer without dropping queued bytes" {
    const a = std.testing.allocator;
    const j = try a.create(Job);
    defer a.destroy(j);
    j.* = .{
        .arena = undefined,
        .io = std.testing.io,
        .options = undefined,
        .secret = null,
        .wake = null,
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromSeconds(2) }),
    };
    const input = try a.alloc(u8, capacity + 1);
    defer a.free(input);
    @memset(input, 'x');
    const Producer = struct {
        fn run(job: *Job, text: []const u8, accepted: *bool) void {
            accepted.* = Job.append(job, text);
        }
    };
    var accepted: bool = undefined;
    const producer = try std.Thread.spawn(.{}, Producer.run, .{ j, input, &accepted });
    var full = false;
    while (j.deadline.durationFromNow(j.io).raw.nanoseconds > 0) {
        if (j.mutex.tryLock()) {
            full = j.len == capacity;
            j.mutex.unlock(j.io);
            if (full) break;
        }
        j.io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    j.cancel.store(true, .release);
    producer.join();
    try std.testing.expect(full and !accepted and !j.sink_timeout);

    var dst: std.ArrayList(u8) = .empty;
    defer dst.deinit(a);
    try j.consume(a, &dst);
    try std.testing.expectEqualSlices(u8, input[0..capacity], dst.items);
}
