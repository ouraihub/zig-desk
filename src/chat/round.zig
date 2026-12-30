//! One chat request. The worker owns the snapshot; each send borrows its key and tool history.
const std = @import("std");
const wire = @import("zig_kit_ai");
const ai = @import("zigui_ai");
const support = @import("zig_kit_support");
const log = support.diagnostics;

pub const Result = union(enum) {
    success: struct {
        response: struct { usage: wire.Usage, image_call: ?wire.ImageCall, sources: Sources = .{} },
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

fn statusNotice(code: u16) []const u8 {
    return switch (code) {
        400, 422 => "模型服务拒绝了请求参数，请检查模型配置和推理档位。",
        401, 403 => "模型服务拒绝授权，请检查线路密钥和模型权限。",
        404 => "模型服务未找到接口或模型，请检查线路地址、协议和模型 ID。",
        429 => "模型服务限制了请求频率或额度，请检查服务商账户。",
        500...599 => "模型服务返回服务器错误，请稍后重试。",
        else => "模型服务拒绝请求，具体状态见诊断详情。",
    };
}

/// Arena-owned; never retain a borrowed credential or another worker's image history.
pub fn snapshot(arena: std.mem.Allocator, options: wire.Options) !wire.Options {
    if (options.key != null or options.image_exchange.len != 0) return error.InvalidInput;
    var owned = options;
    owned.base_url = try arena.dupe(u8, options.base_url);
    owned.model = try arena.dupe(u8, options.model);
    owned.effort = if (options.effort) |effort| try arena.dupe(u8, effort) else null;
    const messages = try arena.alloc(wire.Message, options.messages.len);
    for (messages, options.messages) |*dst, src| {
        const attached = try arena.alloc(wire.Image, src.images.len);
        for (attached, src.images) |*image, item| image.* = .{
            .mime = try arena.dupe(u8, item.mime),
            .data = try arena.dupe(u8, item.data),
        };
        dst.* = .{ .role = src.role, .text = try arena.dupe(u8, src.text), .images = attached };
    }
    owned.messages = messages;
    return owned;
}

// Fixed storage survives both the SDK response and the worker's arena.
pub const Sources = struct {
    const Entry = struct { url: u16, end: u16, title: u16 = 0, title_end: u16 = 0 };
    entries: [32]Entry = undefined,
    bytes: [16384]u8 = undefined,
    len: usize = 0,
    used: u16 = 0,

    fn add(s: *Sources, citation: ai.Citation) void {
        const entry = for (s.entries[0..s.len]) |*e| {
            if (std.mem.eql(u8, s.bytes[e.url..e.end], citation.url)) break e;
        } else blk: {
            if (s.len == s.entries.len or citation.url.len > s.bytes.len - s.used) return;
            const begin = s.used;
            s.used += @intCast(citation.url.len);
            @memcpy(s.bytes[begin..s.used], citation.url);
            s.entries[s.len] = .{ .url = begin, .end = s.used };
            s.len += 1;
            break :blk &s.entries[s.len - 1];
        };
        if (entry.title_end != entry.title or citation.title.len > s.bytes.len - s.used) return;
        entry.title = s.used;
        s.used += @intCast(citation.title.len);
        entry.title_end = s.used;
        @memcpy(s.bytes[entry.title..entry.title_end], citation.title);
    }
};

const image_tool = ai.Tool{
    .name = "generate_image",
    .description = "仅按用户要求生成图片，描述完整画面、构图与氛围。每次回复最多调用两次，失败时如实报告，不重试同一请求。",
    .parameters =
    \\{"type":"object","properties":{"prompt":{"type":"string","minLength":1,"maxLength":4000},"size":{"type":"string","enum":["1024x1024","1024x1536","1536x1024"]}},"required":["prompt"],"additionalProperties":false}
    ,
};

fn imageCall(a: std.mem.Allocator, calls: []const ai.Call) !?wire.ImageCall {
    if (calls.len == 0) return null;
    const call = calls[0];
    if (calls.len != 1 or !std.mem.eql(u8, call.name, image_tool.name) or call.arguments.len > 32768)
        return error.InvalidResponse;
    const Args = struct { prompt: []const u8, size: []const u8 = "1024x1024" };
    const args = try std.json.parseFromSliceLeaky(Args, a, call.arguments, .{});
    const prompt = std.mem.trim(u8, args.prompt, " \r\n\t");
    if (prompt.len == 0 or try std.unicode.utf8CountCodepoints(prompt) > 4000) return error.InvalidResponse;
    for ([_][]const u8{ "1024x1024", "1024x1536", "1536x1024" }) |size| {
        if (std.mem.eql(u8, size, args.size)) return try wire.ImageCall.init(call.id, prompt, size);
    }
    return error.InvalidResponse;
}

fn sdkMessages(a: std.mem.Allocator, input: []const wire.Message, history: []const wire.ImageExchange) ![]const ai.Message {
    const out = try a.alloc(ai.Message, input.len + history.len * 2);
    for (input, out[0..input.len]) |msg, *dst| {
        if (msg.role == .assistant) {
            dst.* = .{ .assistant = .{ .text = msg.text } };
            continue;
        }
        const images = try a.alloc(ai.Image, msg.images.len);
        for (msg.images, images) |item, *img| {
            if (!std.mem.startsWith(u8, item.mime, "image/")) return error.InvalidInput;
            img.* = .{
                .format = std.meta.stringToEnum(@FieldType(ai.Image, "format"), item.mime[6..]) orelse return error.InvalidInput,
                .bytes = item.data,
            };
        }
        dst.* = .{ .user = .{ .text = msg.text, .images = images } };
    }
    for (history, 0..) |*item, i| {
        const calls = try a.alloc(ai.Call, 1);
        calls[0] = .{
            .id = item.call.id(),
            .name = image_tool.name,
            .arguments = try std.json.Stringify.valueAlloc(a, .{ .prompt = item.call.prompt(), .size = item.call.size() }, .{}),
        };
        out[input.len + i * 2] = .{ .assistant = .{ .calls = calls } };
        out[input.len + i * 2 + 1] = .{ .tool = .{
            .call_id = calls[0].id,
            .text = if (item.succeeded) "Image generated and saved." else "Image generation failed; do not retry this call.",
            .is_error = !item.succeeded,
        } };
    }
    return out;
}

pub fn send(
    io: std.Io,
    cancel: *const ai.CancelToken,
    options: wire.Options,
    secret: ?*support.secrets.Secret,
    history: []const wire.ImageExchange,
    sources: *Sources,
    sink: ai.EventSink,
    sink_timeout: *const bool,
) Result {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var status: ?u16 = null;
    const request: ai.Request = .{
        .target = .{
            .protocol = std.meta.stringToEnum(ai.Protocol, @tagName(options.protocol)).?,
            .base_url = options.base_url,
            .model = options.model,
            .key = if (secret) |key| key.borrow() else null,
            .tools = options.generation,
            .streaming = options.stream,
            .vision = true, // The composer already rejects images for non-vision models.
            .web_search = options.web_search,
            .reasoning = options.effort != null,
        },
        .messages = sdkMessages(a, options.messages, history) catch return .{ .failure = .invalid_catalog_input },
        .tools = if (options.generation and history.len < wire.Activity.image_limit) &.{image_tool} else &.{},
        .effort = if (options.effort) |value| std.meta.stringToEnum(@typeInfo(@FieldType(ai.Request, "effort")).optional.child, value) orelse
            return .{ .failure = .invalid_catalog_input } else null,
        .web_search = options.web_search,
        .max_output = options.max_output,
        .timeout_ms = @intCast(wire.request_timeout.toMilliseconds()),
        .cancel = cancel,
        .http_status = &status,
    };
    const client: ai.Client = .{ .io = io, .allocator = std.heap.smp_allocator };
    var response = (if (options.stream) client.stream(request, sink) else client.complete(request)) catch |err| {
        if (status) |code| if (code >= 400) return .{ .status = code };
        return switch (err) {
            error.Canceled => if (sink_timeout.*) .timeout else .cancelled,
            error.Timeout => .timeout,
            error.InvalidEndpoint, error.InvalidInput, error.UnsupportedCapability, error.InputTooLarge => .{ .failure = .invalid_catalog_input },
            error.ResponseTooLarge => .{ .failure = .response_limit },
            error.OutOfMemory, error.TransportFailed, error.RedirectRejected => .{ .failure = .transport_failed },
            else => .{ .failure = .response_invalid },
        };
    };
    defer response.deinit();
    const image = imageCall(a, response.calls) catch return .{ .failure = .response_invalid };
    if (!options.stream and !sink.on_text(sink.ptr, response.text)) return if (sink_timeout.*) .timeout else .cancelled;
    for (response.citations) |citation| sources.add(citation);
    return .{ .success = .{ .response = .{
        .usage = .{ .input = response.usage.input, .output = response.usage.output },
        .image_call = image,
    } } };
}

test "worker snapshot survives composer edits and rejects borrowed per-round state" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var text = "draft".*;
    var bytes = "image".*;
    var options: wire.Options = .{
        .protocol = .openai_chat,
        .base_url = "http://127.0.0.1",
        .model = "local",
        .max_input = 8192,
        .max_output = 128,
        .messages = &.{.{ .role = .user, .text = &text, .images = &.{.{ .mime = "image/png", .data = &bytes }} }},
    };
    const owned = try snapshot(arena.allocator(), options);
    @memset(&text, 0);
    @memset(&bytes, 0);
    try t.expectEqualStrings("draft", owned.messages[0].text);
    try t.expectEqualStrings("image", owned.messages[0].images[0].data);
    options.key = "not-a-credential";
    try t.expectError(error.InvalidInput, snapshot(arena.allocator(), options));
    options.key = null;
    options.image_exchange = &.{.{ .call = undefined, .succeeded = true }};
    try t.expectError(error.InvalidInput, snapshot(arena.allocator(), options));
}
