//! One worker-owned Agent run. Desk controls grants, image commits and activity projection.
const std = @import("std");
const wire = @import("zig_kit_ai");
const ai = @import("zigui_ai");
const agent = @import("zigui_agent");
const round = @import("round.zig");
const lookup = @import("lookup.zig");
const Job = @import("job.zig").Job;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const max_calls = wire.Activity.image_limit + 1;

pub fn execute(job: *Job) round.Result {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var host: Host = .{ .job = job, .a = arena.allocator() };
    return host.start() catch |err| round.failed(err, host.status, job.sink_timeout);
}

const Host = struct {
    job: *Job,
    a: Allocator,
    status: ?u16 = null,
    sources: round.Sources = .{},
    slot: usize = 0,
    ids: [max_calls][]const u8 = undefined,
    calls: usize = 0,
    images: usize = 0,
    saved: bool = false,
    searched: bool = false,
    merge_usage: bool = false,

    fn from(ptr: *anyopaque) *Host {
        return @ptrCast(@alignCast(ptr));
    }

    fn start(h: *Host) !round.Result {
        const j = h.job;
        const opts = j.options;
        var tools: [2]agent.Tool = undefined;
        var n: usize = 0;
        if (j.painting != null) {
            tools[n] = .{
                .spec = round.image_tool,
                .context = h,
                .limit = wire.Activity.image_limit,
                .prepare = prepareImage,
                .execute = draw,
            };
            n += 1;
        }
        if (j.lookup != null) {
            tools[n] = .{
                .spec = lookup.spec,
                .context = h,
                .limit = 1,
                .prepare = prepareSearch,
                .execute = search,
            };
            n += 1;
        }
        const allowance: u32 = (if (j.painting != null) @as(u32, wire.Activity.image_limit) else 0) +
            @as(u32, @intFromBool(j.lookup != null));
        const Effort = @typeInfo(@FieldType(ai.Request, "effort")).optional.child;
        var run = try agent.Run.init(.{
            .client = .{ .io = j.io, .allocator = std.heap.smp_allocator },
            .scope = j.scope,
            .target = .{
                .protocol = std.meta.stringToEnum(ai.Protocol, @tagName(opts.protocol)).?,
                .base_url = opts.base_url,
                .model = opts.model,
                .key = if (j.secret) |key| key.borrow() else null,
                .tools = n != 0,
                .streaming = opts.stream,
                .vision = true,
                .web_search = opts.web_search,
                .reasoning = opts.effort != null,
            },
            .model = .{
                .effort = if (opts.effort) |v| std.meta.stringToEnum(Effort, v) orelse
                    return error.InvalidInput else null,
                .web_search = opts.web_search,
                .max_output = opts.max_output,
                .timeout_ms = @intCast(wire.request_timeout.toMilliseconds()),
                .http_status = &h.status,
            },
            .tools = tools[0..n],
            .limits = .{
                .steps = allowance + 1,
                .calls = allowance,
                // SDK accepts four 4 MiB attachments in addition to the text allowance.
                .context_bytes = 17 * 1024 * 1024,
            },
            .cancel = &j.cancel,
            .streaming = opts.stream,
            .events = .{ .context = h, .notify = event },
            .rounds = .{ .ptr = h, .begin = begin, .accept = accept },
        });
        defer run.deinit();
        const result = try run.start(try round.sdkMessages(h.a, opts.messages));
        if (result != .completed) return error.InvalidResponse;
        return .{ .success = .{
            .sources = h.sources,
            .image = if (j.painting == null or h.saved) .normal else if (h.images == 0)
                .not_called
            else
                .failed,
        } };
    }

    fn begin(ptr: *anyopaque, _: agent.Operation) void {
        const h = from(ptr);
        const j = h.job;
        j.deadline = .fromNow(j.io, .{ .clock = .awake, .raw = wire.request_timeout });
        // The saved journal has five slots. A search and its continuation are one chat group.
        if (!h.merge_usage) h.slot = j.recordRound(.{});
    }

    fn event(ptr: *anyopaque, e: agent.Event) void {
        if (e.kind != .delta) return;
        const j = from(ptr).job;
        if (!Job.append(j, e.text)) j.cancel.cancel();
    }

    fn accept(ptr: *anyopaque, _: agent.Operation, reply: *const ai.Response) !void {
        const h = from(ptr);
        const j = h.job;
        if (reply.calls.len > 1) return error.InvalidResponse;
        if (reply.calls.len == 1) {
            const name = reply.calls[0].name;
            if (!(j.painting != null and eql(u8, name, round.image_tool.name)) and
                !(j.lookup != null and eql(u8, name, lookup.spec.name))) return error.InvalidResponse;
        }
        j.mutex.lockUncancelable(j.io);
        const usage = &j.details.rounds[h.slot].usage;
        if (h.merge_usage) {
            usage.input = add(usage.input, reply.usage.input);
            usage.output = add(usage.output, reply.usage.output);
            h.merge_usage = false;
        } else usage.* = .{ .input = reply.usage.input, .output = reply.usage.output };
        j.mutex.unlock(j.io);
        if (reply.calls.len == 1) {
            const call = reply.calls[0];
            for (h.ids[0..h.calls]) |id| if (eql(u8, id, call.id)) return error.InvalidResponse;
            if (h.calls == h.ids.len) return error.InvalidResponse;
            h.ids[h.calls] = try h.a.dupe(u8, call.id);
            h.calls += 1;
        }
        if (!j.options.stream and !Job.append(j, reply.text)) return error.Canceled;
        for (reply.citations) |citation| h.sources.add(citation);
    }

    fn add(left: ?u64, right: ?u64) ?u64 {
        return (left orelse return null) +| (right orelse return null);
    }

    fn prepareImage(ptr: *anyopaque, a: Allocator, scope: agent.Scope, raw: []const u8) !agent.Check {
        const h = from(ptr);
        if (h.images >= wire.Activity.image_limit or h.job.painting == null) return error.InvalidResponse;
        const call = &h.job.details.calls[h.images];
        call.* = try round.imageCall(a, .{
            .id = h.ids[h.calls - 1],
            .name = round.image_tool.name,
            .arguments = raw,
        });
        return .{ .ready = .{
            .resource = scope.run,
            .version = h.images,
            .arguments = raw,
            .permission = .allow,
        } };
    }

    fn draw(ptr: *anyopaque, _: Allocator, _: agent.Operation, _: agent.Plan, cancel: *const ai.CancelToken) !agent.Result {
        const h = from(ptr);
        const j = h.job;
        const i = h.images;
        h.images += 1;
        const slot = j.recordRound(.{ .call = i });
        j.setDrawingPhase(.generating);
        const outcome = j.paint(j.painting.?, &j.details.calls[i], slot);
        j.mutex.lockUncancelable(j.io);
        j.details.rounds[slot].outcome = outcome;
        j.mutex.unlock(j.io);
        if (outcome == .save_failed) return error.SaveFailed;
        if (outcome == .timeout) return error.Timeout;
        if (cancel.isCanceled() or outcome == .cancelled) return error.Canceled;
        j.setDrawingPhase(.continuing);
        if (outcome != .saved) return .{
            .text = "Image generation failed; do not retry this call.",
            .is_error = true,
        };
        h.saved = true;
        return .{ .text = "Image generated and saved." };
    }

    fn prepareSearch(ptr: *anyopaque, a: Allocator, scope: agent.Scope, raw: []const u8) !agent.Check {
        const h = from(ptr);
        if (h.job.lookup == null or h.searched) return error.InvalidResponse;
        return .{ .ready = .{
            .resource = scope.run,
            .version = 0,
            .arguments = try lookup.Lookup.query(a, raw),
            .permission = .allow,
        } };
    }

    fn search(ptr: *anyopaque, a: Allocator, _: agent.Operation, plan: agent.Plan, cancel: *const ai.CancelToken) !agent.Result {
        const h = from(ptr);
        h.searched = true;
        h.merge_usage = true;
        return h.job.lookup.?.perform(a, h.job.io, cancel, plan.arguments, &h.sources);
    }
};
