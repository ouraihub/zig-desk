const std = @import("std");
const testing = std.testing;
const m = @import("model_settings.zig");

fn roundTrip(a: std.mem.Allocator, json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    return m.encode(try m.decode(arena.allocator(), json), a, "");
}

test "schema 1 migrates: dialect, budget and auto dropped, one price becomes a USD tier" {
    const a = testing.allocator;
    const out = try roundTrip(a, "{\"schema\":1,\"input_modalities\":[\"text\",\"image\"]," ++
        "\"reasoning\":{\"dialect\":\"qwen\",\"efforts\":[\"auto\",\"high\"],\"budget_tokens\":9}," ++
        "\"pricing\":{\"input\":1,\"output\":3}}");
    defer a.free(out);
    try testing.expectEqualStrings("{\"schema\":2,\"model_type\":\"chat\",\"supports_vision\":true," ++
        "\"supports_audio\":false,\"supports_video\":false,\"reasoning\":{\"efforts\":[\"high\"]}," ++
        "\"pricing\":{\"currency\":\"USD\",\"tiers\":[{\"min_input_tokens\":0,\"input\":1,\"output\":3}]}}", out);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const partial = try m.decode(arena.allocator(), "{\"pricing\":{\"output\":3}}");
    try testing.expectEqual(@as(?f64, null), partial.pricing.?.tiers[0].input);
    try testing.expectError(error.InvalidInput, m.encode(partial, a, ""));
    // Only auto declared: no declaration remains, so the model inherits again.
    const auto_only = try roundTrip(a, "{\"schema\":1,\"reasoning\":{\"dialect\":\"qwen\",\"efforts\":[\"auto\"]}}");
    defer a.free(auto_only);
    try testing.expectEqualStrings("{\"schema\":2,\"model_type\":\"chat\"}", auto_only);
    const legacy_empty = try roundTrip(a, "{}");
    defer a.free(legacy_empty);
    try testing.expectEqualStrings("{\"schema\":2,\"model_type\":\"chat\"}", legacy_empty);
}

test "schema 2 round-trips tiers and refuses wrong types, unknown fields and bad tiers" {
    const a = testing.allocator;
    const json = "{\"schema\":2,\"model_type\":\"chat\",\"reasoning\":{\"efforts\":[\"none\",\"low\"]}," ++
        "\"pricing\":{\"currency\":\"CNY\",\"tiers\":[{\"min_input_tokens\":0,\"input\":1,\"output\":2," ++
        "\"cache_read\":0.5},{\"min_input_tokens\":200000,\"input\":2,\"output\":4}]}}";
    const out = try roundTrip(a, json);
    defer a.free(out);
    try testing.expectEqualStrings(json, out);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_][]const u8{
        "{\"schema\":2,\"context_window\":\"8000\"}",
        "{\"schema\":2,\"reasoning\":{\"dialect\":\"open_ai\",\"efforts\":[\"low\"]}}",
        "{\"schema\":2,\"reasoning\":{\"efforts\":[\"auto\"]}}",
        "{\"schema\":2,\"reasoning\":{\"efforts\":[]}}",
        "{\"schema\":2,\"pricing\":{\"currency\":\"EUR\",\"tiers\":[{\"min_input_tokens\":0,\"input\":1,\"output\":1}]}}",
        "{\"schema\":2,\"pricing\":{\"currency\":\"USD\",\"tiers\":[{\"min_input_tokens\":5,\"input\":1,\"output\":1}]}}",
        "{\"schema\":2,\"model_type\":\"image\",\"supports_tools\":true}",
        "{\"schema\":2,\"context_window\":4096}",
        "{\"schema\":3}",
    }) |bad| try testing.expectError(error.InvalidInput, m.decode(arena.allocator(), bad));
}

test "effective capabilities: explicit declarations win over the exact reference entry" {
    const plain: m.Settings = .{};
    try testing.expect(plain.vision("gpt-6.1-sol") and plain.tools("gpt-6.1-sol"));
    try testing.expect(plain.reasoning("gpt-6.1-sol", .openai_chat));
    try testing.expect(!plain.reasoning("gpt-6.1-sol", .anthropic_messages));
    try testing.expect(plain.efforts("gpt-6.1-sol", .openai_chat).contains(.minimal));
    try testing.expect(!plain.vision("relay/gpt-6.1-sol") and !plain.tools("unknown-model"));
    const off: m.Settings = .{ .supports_vision = false, .supports_tools = false, .reasoning_override = false };
    try testing.expect(!off.vision("gpt-6.1-sol") and !off.tools("gpt-6.1-sol"));
    try testing.expectEqual(@as(usize, 0), off.efforts("gpt-6.1-sol", .openai_chat).count());
    const image: m.Settings = .{ .model_type = .image };
    try testing.expect(!image.tools("gpt-6.1-sol") and !image.reasoning("gpt-6.1-sol", .openai_chat));
    // The reference context judges an explicit output limit.
    try testing.expectEqual(m.Issue.output_over_context, m.check(.{ .max_output = 2_000_000 }, "gpt-6.1-sol").?);
    try testing.expectEqual(@as(?m.Issue, null), m.check(.{ .max_output = 2_000_000 }, "unknown-model"));
}
