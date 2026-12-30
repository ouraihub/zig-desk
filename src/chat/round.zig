//! Desk request snapshot and value conversions. The Agent owns model turns and call pairing.
const std = @import("std");
const wire = @import("zig_kit_ai");
const ai = @import("zigui_ai");
const support = @import("zig_kit_support");
const log = support.diagnostics;

pub const Result = union(enum) {
    success: struct {
        sources: Sources = .{},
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
            .failure => |code| if (code == .storage_write_failed)
                "图片未能保存，已停止续聊。"
            else
                "模型请求失败或回复不完整。",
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

    pub fn add(s: *Sources, citation: ai.Citation) void {
        if (citation.url.len == 0 or citation.url.len > 4096 or
            std.mem.indexOfScalar(u8, citation.url, 0) != null) return;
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
        if (entry.title_end != entry.title or citation.title.len > s.bytes.len - s.used or
            citation.title.len > 512 or std.mem.indexOfScalar(u8, citation.title, 0) != null) return;
        entry.title = s.used;
        s.used += @intCast(citation.title.len);
        entry.title_end = s.used;
        @memcpy(s.bytes[entry.title..entry.title_end], citation.title);
    }
};

pub const image_tool = ai.Tool{
    .name = "generate_image",
    .description = "仅按用户要求生成图片，描述完整画面、构图与氛围。每次回复最多调用两次，失败时如实报告，不重试同一请求。",
    .parameters =
    \\{"type":"object","properties":{"prompt":{"type":"string","minLength":1,"maxLength":4000},"size":{"type":"string","enum":["1024x1024","1024x1536","1536x1024"]}},"required":["prompt"],"additionalProperties":false}
    ,
};

pub fn imageCall(a: std.mem.Allocator, call: ai.Call) !wire.ImageCall {
    if (call.arguments.len > 32768) return error.InvalidResponse;
    const Args = struct { prompt: []const u8, size: []const u8 = "1024x1024" };
    const args = try std.json.parseFromSliceLeaky(Args, a, call.arguments, .{});
    const prompt = std.mem.trim(u8, args.prompt, " \r\n\t");
    if (prompt.len == 0 or try std.unicode.utf8CountCodepoints(prompt) > 4000) return error.InvalidResponse;
    for ([_][]const u8{ "1024x1024", "1024x1536", "1536x1024" }) |size| {
        if (std.mem.eql(u8, size, args.size)) return try wire.ImageCall.init(call.id, prompt, size);
    }
    return error.InvalidResponse;
}

pub fn sdkMessages(a: std.mem.Allocator, input: []const wire.Message) ![]const ai.Message {
    const out = try a.alloc(ai.Message, input.len);
    for (input, out) |msg, *dst| {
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
    return out;
}

pub fn failed(err: anyerror, status: ?u16, sink_timeout: bool) Result {
    if (status) |code| if (code >= 400) return .{ .status = code };
    return switch (err) {
        error.Canceled => if (sink_timeout) .timeout else .cancelled,
        error.Timeout => .timeout,
        error.SaveFailed => .{ .failure = .storage_write_failed },
        error.InvalidEndpoint, error.InvalidInput, error.UnsupportedCapability, error.InputTooLarge, error.ContextTooLarge => .{ .failure = .invalid_catalog_input },
        error.ResponseTooLarge => .{ .failure = .response_limit },
        error.OutOfMemory, error.TransportFailed, error.RedirectRejected => .{ .failure = .transport_failed },
        else => .{ .failure = .response_invalid },
    };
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
