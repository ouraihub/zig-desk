//! Project display metadata when loading the catalog, not during drawing.
const std = @import("std");
const settings = @import("model_settings.zig");
const Purpose = settings.Purpose;

/// Effective capabilities: explicit declarations, then the exact reference entry (LumaKit
/// `effective_settings`). Unknown models claim nothing.
pub const Caps = struct { vision: bool = false, reasoning: bool = false, tools: bool = false };

pub const Projection = struct {
    name: ?[]const u8 = null,
    group: ?[]const u8 = null,
    purpose: ?Purpose = null,
    caps: Caps = .{},
};

/// List fields from saved settings. Unreadable settings keep the ID visible and claim nothing;
/// editing reports them.
pub fn project(
    a: std.mem.Allocator,
    json: []const u8,
    id: []const u8,
    protocol: settings.Protocol,
) error{OutOfMemory}!Projection {
    const s = settings.decode(a, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    return .{
        .name = nonEmpty(s.name),
        .group = nonEmpty(s.group_name),
        .purpose = s.model_type,
        .caps = .{ .vision = s.vision(id), .reasoning = s.reasoning(id, protocol), .tools = s.tools(id) },
    };
}

fn nonEmpty(value: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// Returns owned settings with `model_type` replaced. Non-chat types drop chat-only fields.
pub fn withPurpose(a: std.mem.Allocator, json: []const u8, kind: Purpose) error{ OutOfMemory, InvalidInput }![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var s = try settings.decode(arena.allocator(), json);
    s.model_type = kind;
    if (kind != .chat) {
        s.supports_tools = null;
        s.reasoning_override = null;
        s.reasoning_efforts = null;
        s.pricing = null;
    }
    return settings.encode(s, a, "");
}

test "changing purpose keeps unrelated settings and drops chat-only ones" {
    const a = std.testing.allocator;
    const out = try withPurpose(a, "{\"schema\":2,\"name\":\"N\",\"supports_tools\":true,\"pricing\":" ++
        "{\"currency\":\"USD\",\"tiers\":[{\"min_input_tokens\":0,\"input\":1,\"output\":1}]}}", .image);
    defer a.free(out);
    try std.testing.expectEqualStrings("{\"schema\":2,\"name\":\"N\",\"model_type\":\"image\"}", out);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const projected = try project(arena.allocator(), out, "gpt-6.1-sol", .openai_chat);
    try std.testing.expectEqual(Purpose.image, projected.purpose.?);
    try std.testing.expect(!projected.caps.tools and projected.caps.vision);
}

const presets = @import("zig_kit_provider_presets");

pub fn preset(id: []const u8) ?presets.Preset {
    for (presets.builtins) |entry| {
        if (std.mem.eql(u8, id, entry.id)) return entry;
    }
    return null;
}
