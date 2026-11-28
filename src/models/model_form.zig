//! Model editor draft: saved declarations plus the text being typed. Text fields are parsed on
//! every frame, so the dialog shows the first problem and saving encodes exactly what is shown.
const std = @import("std");
const ui = @import("zig_kit_design").native.ui;
const ms = @import("store").model_catalog.settings;
const Allocator = std.mem.Allocator;

pub const Limit = enum { context, input, output };
pub const TierField = enum { start, input, output, read, write };
pub const tier_step = 200_000;

pub const Form = struct {
    /// Non-text declarations; names, limits and tiers come from the buffers below.
    s: ms.Settings = .{},
    name: ui.TextBuffer = .{},
    group: ui.TextBuffer = .{},
    limits: [3]ui.TextBuffer = @splat(.{}),
    tiers: [ms.max_tiers][5]ui.TextBuffer = @splat(@splat(.{})),
    more: bool = true,
    other_types: bool = false,
    purpose_open: bool = false,

    pub const Bad = struct { tier: ?usize = null, field: []const u8 };
    pub const Parsed = union(enum) { ok: ms.Settings, bad: Bad };

    pub fn deinit(f: *Form) void {
        f.name.deinit();
        f.group.deinit();
        for (&f.limits) |*b| b.deinit();
        for (&f.tiers) |*row| for (row) |*b| b.deinit();
        f.* = .{};
    }

    /// Replaces the form only after the whole saved document decodes.
    pub fn load(f: *Form, a: Allocator, json: []const u8) error{ InvalidInput, OutOfMemory }!void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const saved = try ms.decode(arena.allocator(), json);
        var next: Form = .{ .s = saved };
        errdefer next.deinit();
        next.s.name = "";
        next.s.group_name = "";
        try put(&next.name, saved.name);
        try put(&next.group, saved.group_name);
        for ([_]?u32{ saved.context_window, saved.max_input, saved.max_output }, &next.limits) |v, *b|
            if (v) |n| try putNumber(b, n);
        if (saved.pricing) |*p| try next.fillTiers(p.slice());
        f.deinit();
        f.* = next;
    }

    pub fn limit(f: *Form, which: Limit) *ui.TextBuffer {
        return &f.limits[@backingInt(which)];
    }

    pub fn tier(f: *Form, index: usize, field: TierField) *ui.TextBuffer {
        return &f.tiers[index][@backingInt(field)];
    }

    /// The settings the buffers describe, or the first field that does not parse.
    pub fn parse(f: *const Form) Parsed {
        var s = f.s;
        s.name = std.mem.trim(u8, f.name.text(), " \t\r\n");
        s.group_name = std.mem.trim(u8, f.group.text(), " \t\r\n");
        const titles = [_][]const u8{ "上下文窗口", "最大输入 Token", "最大输出 Token" };
        for ([_]*?u32{ &s.context_window, &s.max_input, &s.max_output }, f.limits, titles) |out, b, title| {
            out.* = count(b.text()) catch return .{ .bad = .{ .field = title } };
        }
        if (s.pricing) |*p| for (p.tiers[0..p.len], 0..) |*t, i| {
            const row = &f.tiers[i];
            t.min_input_tokens = if (i == 0) 0 else (count(row[0].text()) catch null) orelse
                return .{ .bad = .{ .tier = i, .field = "起点" } };
            t.input = (price(row[1].text()) catch null) orelse return .{ .bad = .{ .tier = i, .field = "输入价格" } };
            t.output = (price(row[2].text()) catch null) orelse return .{ .bad = .{ .tier = i, .field = "输出价格" } };
            t.cache_read = price(row[3].text()) catch return .{ .bad = .{ .tier = i, .field = "缓存读取" } };
            t.cache_write = price(row[4].text()) catch return .{ .bad = .{ .tier = i, .field = "缓存写入" } };
        };
        return .{ .ok = s };
    }

    /// Owned schema-2 JSON, refused while a field does not parse or a rule is broken.
    pub fn encode(f: *const Form, a: Allocator, id: []const u8) error{ InvalidInput, OutOfMemory }![]u8 {
        return switch (f.parse()) {
            .ok => |s| ms.encode(s, a, id),
            .bad => error.InvalidInput,
        };
    }

    /// LumaDesk `set_type`: a non-chat type drops reasoning, tools and pricing.
    pub fn setType(f: *Form, kind: ms.Purpose) void {
        if (f.s.model_type == kind) return;
        f.s.model_type = kind;
        if (kind == .chat) return;
        f.s.reasoning_efforts = null;
        f.s.reasoning_override = null;
        f.s.supports_tools = null;
        f.clearPricing();
    }

    /// Toggles one declared level, starting from the effective list so a reference prefill is
    /// kept. Clearing every level returns to the reference declaration.
    pub fn toggleEffort(f: *Form, id: []const u8, protocol: ms.Protocol, level: ms.Effort) void {
        var set = f.s.reasoning_efforts orelse f.s.efforts(id, protocol);
        set.toggle(level);
        f.s.reasoning_efforts = if (set.count() == 0) null else set;
    }

    /// Custom prices start from the exact reference tariff, else one zero tier.
    pub fn customPricing(f: *Form, id: []const u8) error{OutOfMemory}!void {
        var p: ms.Pricing = .{};
        if (ms.reference.resolve(id)) |model| if (model.pricing) |source| if (source.tiers.len <= ms.max_tiers) {
            p.currency = std.meta.stringToEnum(ms.Currency, source.currency) orelse .USD;
            p.len = source.tiers.len;
            for (source.tiers, 0..) |t, i| p.tiers[i] = .{
                .min_input_tokens = t.min_input_tokens,
                .input = t.input,
                .output = t.output,
                .cache_read = t.cache_read,
                .cache_write = t.cache_write,
            };
        };
        try f.fillTiers(p.slice());
        f.s.pricing = p;
    }

    pub fn clearPricing(f: *Form) void {
        f.s.pricing = null;
        for (&f.tiers) |*row| for (row) |*b| b.clear();
    }

    /// The next tier's start, or null when the list is full or would overflow.
    pub fn nextStart(f: *const Form) ?u32 {
        const p = f.s.pricing orelse return null;
        if (p.len == 0 or p.len >= ms.max_tiers) return null;
        const last = if (p.len == 1) 0 else (count(f.tiers[p.len - 1][0].text()) catch null) orelse return null;
        return std.math.add(u32, last, tier_step) catch null;
    }

    pub fn addTier(f: *Form) error{OutOfMemory}!void {
        const start = f.nextStart() orelse return;
        const p = &f.s.pricing.?;
        try f.fillTier(p.len, .{ .min_input_tokens = start });
        p.len += 1;
    }

    /// Removes tier `index`; the first remaining tier starts at zero, and none leaves no price.
    pub fn removeTier(f: *Form, index: usize) error{OutOfMemory}!void {
        const p = if (f.s.pricing) |*pricing| pricing else return;
        for (&f.tiers[index]) |*b| b.deinit();
        std.mem.copyForwards([5]ui.TextBuffer, f.tiers[index .. p.len - 1], f.tiers[index + 1 .. p.len]);
        f.tiers[p.len - 1] = @splat(.{});
        p.len -= 1;
        if (p.len == 0) return f.clearPricing();
        try put(&f.tiers[0][0], "0");
    }

    fn fillTiers(f: *Form, tiers: []const ms.Tier) error{OutOfMemory}!void {
        for (tiers, 0..) |t, i| try f.fillTier(i, t);
    }

    fn fillTier(f: *Form, i: usize, t: ms.Tier) error{OutOfMemory}!void {
        const row = &f.tiers[i];
        try putNumber(&row[0], t.min_input_tokens);
        if (t.input) |n| try putNumber(&row[1], n) else row[1].clear();
        if (t.output) |n| try putNumber(&row[2], n) else row[2].clear();
        if (t.cache_read) |n| try putNumber(&row[3], n) else row[3].clear();
        if (t.cache_write) |n| try putNumber(&row[4], n) else row[4].clear();
    }
};

pub fn put(b: *ui.TextBuffer, text: []const u8) error{OutOfMemory}!void {
    if (b.replace(0, b.text().len, text) != text.len) return error.OutOfMemory;
    b.want_caret = text.len;
}

pub fn putNumber(b: *ui.TextBuffer, value: anytype) error{OutOfMemory}!void {
    var scratch: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    try put(b, std.fmt.bufPrint(&scratch, "{d}", .{value}) catch unreachable);
}

/// A positive token count; empty is null.
pub fn count(raw: []const u8) error{InvalidInput}!?u32 {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len == 0) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidInput;
    const n = std.fmt.parseInt(u32, text, 10) catch return error.InvalidInput;
    return if (n == 0) error.InvalidInput else n;
}

/// A finite price from 0 to 1000000 per million tokens; empty is null.
pub fn price(raw: []const u8) error{InvalidInput}!?f64 {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len == 0) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte) and byte != '.') return error.InvalidInput;
    const n = std.fmt.parseFloat(f64, text) catch return error.InvalidInput;
    return if (ms.validPrice(n)) n else error.InvalidInput;
}

test "form loads, edits tiers and encodes what the buffers show" {
    const a = std.testing.allocator;
    var f: Form = .{};
    defer f.deinit();
    try f.load(a, "{\"schema\":2,\"name\":\"N\",\"context_window\":128000}");
    try std.testing.expectEqualStrings("N", f.name.text());
    try std.testing.expectEqualStrings("128000", f.limit(.context).text());
    try f.customPricing("gpt-6.1-terra");
    try std.testing.expectEqual(@as(usize, 2), f.s.pricing.?.len);
    try std.testing.expectEqualStrings("272001", f.tier(1, .start).text());
    try std.testing.expectEqualStrings("0.05", f.tier(0, .read).text());
    try f.removeTier(0);
    try std.testing.expectEqualStrings("0", f.tier(0, .start).text());
    try std.testing.expectEqualStrings("2", f.tier(0, .input).text());
    try f.addTier();
    try std.testing.expectEqualStrings("200000", f.tier(1, .start).text());
    try put(f.tier(1, .input), "x");
    try std.testing.expectEqualStrings("输入价格", f.parse().bad.field);
    try put(f.tier(1, .input), "3");
    const out = try f.encode(a, "gpt-6.1-terra");
    defer a.free(out);
    try std.testing.expectEqualStrings("{\"schema\":2,\"name\":\"N\",\"model_type\":\"chat\",\"context_window\":128000," ++
        "\"pricing\":{\"currency\":\"USD\",\"tiers\":[{\"min_input_tokens\":0,\"input\":2,\"output\":7.5," ++
        "\"cache_read\":0.1,\"cache_write\":2.5},{\"min_input_tokens\":200000,\"input\":3,\"output\":0}]}}", out);
    f.setType(.embedding);
    try std.testing.expect(f.s.pricing == null);
    try std.testing.expectEqualStrings("", f.tier(0, .input).text());
}

test "effort toggles start from the reference and empty returns to it" {
    var f: Form = .{};
    f.toggleEffort("gpt-6.1-terra", .openai_chat, .low);
    try std.testing.expect(!f.s.reasoning_efforts.?.contains(.low) and f.s.reasoning_efforts.?.contains(.max));
    for ([_]ms.Effort{ .medium, .high, .xhigh, .max }) |level| f.toggleEffort("gpt-6.1-terra", .openai_chat, level);
    try std.testing.expect(f.s.reasoning_efforts == null);
}
