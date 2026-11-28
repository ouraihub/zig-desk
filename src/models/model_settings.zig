//! Saved model settings (`models.settings_json`). Schema 2 is what the editor writes. Schema 1
//! (and the unversioned empty object) migrates on read: its reasoning dialect and budget are
//! dropped, `auto` levels go, and its single input/output price becomes one USD tier. A field of
//! the wrong JSON type, an unknown field or an invalid combination refuses the whole document.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const reference = @import("zig_kit_model_reference");
const presets = @import("zig_kit_provider_presets");
pub const Protocol = presets.Protocol;
pub const Purpose = presets.model_type.Purpose;
pub const Effort = reference.Effort;
pub const Efforts = std.EnumSet(Effort);
pub const Currency = enum { USD, CNY };
const Error = error{ InvalidInput, OutOfMemory };

pub const schema_version = 2;
pub const max_bytes = 16 * 1024;
pub const max_label_chars = 80;
pub const max_tiers = 8;
pub const max_price = 1_000_000.0;
pub const default_output = 4096;
pub const default_context = 32_000;
/// Levels offered for declaration, in request order; `auto` has no OpenAI or Anthropic encoding.
pub const offered = [_]Effort{ .none, .minimal, .low, .medium, .high, .xhigh, .max };

pub const Tier = struct {
    min_input_tokens: u32 = 0,
    input: ?f64 = 0,
    output: ?f64 = 0,
    /// Null means the input price applies.
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
};

/// Per million tokens; no currency conversion.
pub const Pricing = struct {
    currency: Currency = .USD,
    len: usize = 1,
    tiers: [max_tiers]Tier = @splat(.{}),

    pub fn slice(p: *const Pricing) []const Tier {
        return p.tiers[0..p.len];
    }
};

/// Saved declarations; null inherits the exact reference entry, then the built-in default.
/// Strings are borrowed from the decoded document or the editor's buffers.
pub const Settings = struct {
    name: []const u8 = "",
    group_name: []const u8 = "",
    model_type: Purpose = .chat,
    context_window: ?u32 = null,
    max_input: ?u32 = null,
    max_output: ?u32 = null,
    supports_streaming: ?bool = null,
    supports_vision: ?bool = null,
    supports_audio: ?bool = null,
    supports_video: ?bool = null,
    supports_tools: ?bool = null,
    // The capability override and the declared levels are independent: switching reasoning
    // off keeps the declaration, and the effective settings mask it.
    reasoning_override: ?bool = null,
    reasoning_efforts: ?Efforts = null,
    pricing: ?Pricing = null,

    pub fn vision(s: Settings, id: []const u8) bool {
        return s.supports_vision orelse ((reference.resolve(id) orelse return false).supports_vision orelse false);
    }

    pub fn tools(s: Settings, id: []const u8) bool {
        if (s.model_type != .chat) return false;
        return s.supports_tools orelse ((reference.resolve(id) orelse return false).supports_tools orelse false);
    }

    /// LumaKit `supports_reasoning` over the reference-completed settings.
    pub fn reasoning(s: Settings, id: []const u8, protocol: Protocol) bool {
        if (s.model_type != .chat) return false;
        return s.reasoning_override orelse
            (s.reasoning_efforts != null or reference.reasoning(id, protocol) != null);
    }

    /// Levels the chat picker may offer: saved, else the protocol-compatible reference.
    pub fn efforts(s: Settings, id: []const u8, protocol: Protocol) Efforts {
        if (s.model_type != .chat or s.reasoning_override == false) return .empty;
        if (s.reasoning_efforts) |set| return set;
        var set: Efforts = .empty;
        if (reference.reasoning(id, protocol)) |r| for (r.efforts) |level| set.insert(level);
        return set;
    }

    pub fn contextWindow(s: Settings, id: []const u8) ?u32 {
        return s.context_window orelse if (reference.resolve(id)) |m| m.context_window else null;
    }

    pub fn outputLimit(s: Settings) u32 {
        return s.max_output orelse default_output;
    }
};

pub const Issue = enum {
    label,
    zero_limit,
    input_over_context,
    output_over_context,
    chat_only,
    efforts,
    pricing,

    pub fn message(i: Issue) []const u8 {
        return switch (i) {
            .label => "模型名称和分组最多 80 个字符，且不含控制字符",
            .zero_limit => "上下文、输入和输出上限必须大于零",
            .input_over_context => "最大输入不能超过上下文窗口",
            .output_over_context => "输出上限（默认 4096）必须小于上下文窗口",
            .chat_only => "推理、工具和聊天计费只适用于聊天模型",
            .efforts => "推理强度不能为空或含不支持的档位",
            .pricing => "价格须为 USD/CNY、0 起始升序的 1 至 8 档，单价须为 0 至 1000000 的有限数值",
        };
    }
};

/// The first rule `s` breaks, judged with the reference context of `id` filled in
/// (an empty `id` judges the saved values alone).
pub fn check(s: Settings, id: []const u8) ?Issue {
    return checkRules(s, id, true);
}

fn checkRules(s: Settings, id: []const u8, reserve_default_output: bool) ?Issue {
    if (!validLabel(s.name) or !validLabel(s.group_name)) return .label;
    if (s.context_window == 0 or s.max_input == 0 or s.max_output == 0) return .zero_limit;
    if (s.contextWindow(id)) |context| {
        if (s.max_input) |input| if (input > context) return .input_over_context;
        const output: ?u32 = if (reserve_default_output and s.model_type == .chat)
            s.outputLimit()
        else
            s.max_output;
        if (output) |n| if (n > context or (s.model_type == .chat and n == context))
            return .output_over_context;
    }
    if (s.model_type != .chat and (s.reasoning_efforts != null or s.reasoning_override != null or
        s.supports_tools != null or s.pricing != null)) return .chat_only;
    if (s.reasoning_efforts) |set| if (set.count() == 0 or set.contains(.auto)) return .efforts;
    if (s.pricing) |*p| {
        if (p.len == 0 or p.len > max_tiers or p.tiers[0].min_input_tokens != 0) return .pricing;
        for (p.slice(), 0..) |t, i| {
            if (i > 0 and t.min_input_tokens <= p.tiers[i - 1].min_input_tokens) return .pricing;
            for ([_]?f64{ t.input, t.output, t.cache_read, t.cache_write }) |price| {
                if (price) |n| if (!validPrice(n)) return .pricing;
            }
        }
    }
    return null;
}

pub fn validPrice(n: f64) bool {
    return std.math.isFinite(n) and n >= 0 and n <= max_price;
}

fn validLabel(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    var count: usize = 0;
    while (it.nextCodepoint()) |cp| {
        count += 1;
        if (count > max_label_chars or cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

// The stdlib's default scalar parser accepts quoted numbers, numeric enum tags and byte
// arrays for strings. The saved schema requires their JSON types to match.
fn Scalar(comptime T: type) type {
    return struct {
        value: T,

        pub fn jsonParse(a: Allocator, source: anytype, opts: std.json.ParseOptions) !@This() {
            const tag: std.json.TokenType = switch (@typeInfo(T)) {
                .int, .float => .number,
                else => .string,
            };
            if (try source.peekNextTokenType() != tag) return error.UnexpectedToken;
            const value = switch (@typeInfo(T)) {
                .int => blk: {
                    const token = try source.nextAllocMax(a, .alloc_if_needed, opts.max_value_len.?);
                    break :blk switch (token) {
                        inline .number, .allocated_number => |bytes| try std.fmt.parseInt(T, bytes, 10),
                        else => return error.UnexpectedToken,
                    };
                },
                .@"enum" => blk: {
                    const text = try std.json.innerParse([]const u8, a, source, opts);
                    break :blk std.meta.stringToEnum(T, text) orelse return error.InvalidEnumTag;
                },
                else => try std.json.innerParse(T, a, source, opts),
            };
            return .{ .value = value };
        }

        pub fn jsonStringify(self: @This(), out: *std.json.Stringify) !void {
            try out.write(self.value);
        }
    };
}

const Int = Scalar(u32);
const Num = Scalar(f64);
const Str = Scalar([]const u8);
const WireTier = struct {
    min_input_tokens: Int,
    input: Num,
    output: Num,
    cache_read: ?Num = null,
    cache_write: ?Num = null,
};
const V2 = struct {
    schema: Int = .{ .value = schema_version },
    name: ?Str = null,
    group_name: ?Str = null,
    model_type: Scalar(Purpose) = .{ .value = .chat },
    context_window: ?Int = null,
    max_input: ?Int = null,
    max_output: ?Int = null,
    supports_streaming: ?bool = null,
    supports_vision: ?bool = null,
    supports_audio: ?bool = null,
    supports_video: ?bool = null,
    supports_tools: ?bool = null,
    reasoning_override: ?bool = null,
    reasoning: ?struct { efforts: []const Scalar(Effort) } = null,
    pricing: ?struct { currency: Scalar(Currency), tiers: []const WireTier } = null,
};
const V1 = struct {
    schema: Int = .{ .value = 1 },
    name: ?Str = null,
    group_name: ?Str = null,
    model_type: Scalar(Purpose) = .{ .value = .chat },
    input_modalities: ?[]const Scalar(enum { text, image, audio, video }) = null,
    context_window: ?Int = null,
    max_input: ?Int = null,
    max_output: ?Int = null,
    supports_streaming: ?bool = null,
    supports_tools: ?bool = null,
    reasoning_override: ?bool = null,
    reasoning: ?struct {
        dialect: Scalar(enum { open_ai, anthropic_budget, anthropic_adaptive, thinking_type, qwen }),
        efforts: []const Scalar(Effort),
        budget_tokens: ?Int = null,
    } = null,
    pricing: ?struct { input: ?Num = null, output: ?Num = null } = null,
};

/// Decodes into `arena`; strings in the result live there.
pub fn decode(arena: Allocator, json: []const u8) Error!Settings {
    if (json.len > max_bytes or !std.unicode.utf8ValidateSlice(json)) return error.InvalidInput;
    const Head = struct { schema: Int = .{ .value = 1 } };
    const head = try parse(Head, arena, json, true);
    const s = switch (head.schema.value) {
        1 => try fromV1(try parse(V1, arena, json, false)),
        schema_version => try fromV2(try parse(V2, arena, json, false)),
        else => return error.InvalidInput,
    };
    // Legacy rows without an output override remain editable.
    if (checkRules(s, "", head.schema.value != 1) != null) return error.InvalidInput;
    return s;
}

fn parse(comptime T: type, arena: Allocator, json: []const u8, lenient: bool) Error!T {
    return std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = lenient }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidInput,
    };
}

fn common(w: anytype) Settings {
    return .{
        .name = if (w.name) |n| n.value else "",
        .group_name = if (w.group_name) |g| g.value else "",
        .model_type = w.model_type.value,
        .context_window = if (w.context_window) |n| n.value else null,
        .max_input = if (w.max_input) |n| n.value else null,
        .max_output = if (w.max_output) |n| n.value else null,
        .supports_streaming = w.supports_streaming,
        .supports_tools = w.supports_tools,
        .reasoning_override = w.reasoning_override,
    };
}

fn levels(items: []const Scalar(Effort), drop_auto: bool) error{InvalidInput}!?Efforts {
    var set: Efforts = .empty;
    for (items) |item| {
        if (set.contains(item.value)) return error.InvalidInput;
        set.insert(item.value);
    }
    if (drop_auto) set.remove(.auto);
    return if (drop_auto and set.count() == 0) null else set;
}

fn fromV1(w: V1) error{InvalidInput}!Settings {
    var s = common(w);
    if (w.input_modalities) |modes| {
        var seen: std.EnumSet(@TypeOf(modes[0].value)) = .empty;
        for (modes) |m| {
            if (seen.contains(m.value)) return error.InvalidInput;
            seen.insert(m.value);
        }
        s.supports_vision = seen.contains(.image);
        s.supports_audio = seen.contains(.audio);
        s.supports_video = seen.contains(.video);
    }
    if (w.reasoning) |r| s.reasoning_efforts = try levels(r.efforts, true);
    if (w.pricing) |p| if (p.input != null or p.output != null) {
        s.pricing = .{};
        s.pricing.?.tiers[0] = .{
            .input = if (p.input) |n| n.value else null,
            .output = if (p.output) |n| n.value else null,
        };
    };
    // Schema 1 let a non-chat model keep chat declarations; LumaDesk's type change drops them.
    if (s.model_type != .chat) {
        s.supports_tools = null;
        s.reasoning_override = null;
        s.reasoning_efforts = null;
        s.pricing = null;
    }
    return s;
}

fn fromV2(w: V2) error{InvalidInput}!Settings {
    var s = common(w);
    s.supports_vision = w.supports_vision;
    s.supports_audio = w.supports_audio;
    s.supports_video = w.supports_video;
    if (w.reasoning) |r| s.reasoning_efforts = try levels(r.efforts, false);
    if (w.pricing) |p| {
        if (p.tiers.len == 0 or p.tiers.len > max_tiers) return error.InvalidInput;
        s.pricing = .{ .currency = p.currency.value, .len = p.tiers.len };
        for (p.tiers, 0..) |t, i| s.pricing.?.tiers[i] = .{
            .min_input_tokens = t.min_input_tokens.value,
            .input = t.input.value,
            .output = t.output.value,
            .cache_read = if (t.cache_read) |n| n.value else null,
            .cache_write = if (t.cache_write) |n| n.value else null,
        };
    }
    return s;
}

/// Owned schema-2 JSON, refused when `check(s, id)` names a broken rule.
pub fn encode(s: Settings, a: Allocator, id: []const u8) Error![]u8 {
    if (check(s, id) != null) return error.InvalidInput;
    var effort_buf: [offered.len + 1]Scalar(Effort) = undefined;
    var effort_len: usize = 0;
    if (s.reasoning_efforts) |set| for (std.enums.values(Effort)) |level| if (set.contains(level)) {
        effort_buf[effort_len] = .{ .value = level };
        effort_len += 1;
    };
    var tier_buf: [max_tiers]WireTier = undefined;
    if (s.pricing) |*p| for (p.slice(), 0..) |t, i| {
        tier_buf[i] = .{
            .min_input_tokens = .{ .value = t.min_input_tokens },
            .input = .{ .value = t.input orelse return error.InvalidInput },
            .output = .{ .value = t.output orelse return error.InvalidInput },
            .cache_read = if (t.cache_read) |n| .{ .value = n } else null,
            .cache_write = if (t.cache_write) |n| .{ .value = n } else null,
        };
    };
    const count = struct {
        fn f(v: ?u32) ?Int {
            return if (v) |n| .{ .value = n } else null;
        }
    }.f;
    const w: V2 = .{
        .name = if (s.name.len == 0) null else .{ .value = s.name },
        .group_name = if (s.group_name.len == 0) null else .{ .value = s.group_name },
        .model_type = .{ .value = s.model_type },
        .context_window = count(s.context_window),
        .max_input = count(s.max_input),
        .max_output = count(s.max_output),
        .supports_streaming = s.supports_streaming,
        .supports_vision = s.supports_vision,
        .supports_audio = s.supports_audio,
        .supports_video = s.supports_video,
        .supports_tools = s.supports_tools,
        .reasoning_override = s.reasoning_override,
        .reasoning = if (s.reasoning_efforts != null) .{ .efforts = effort_buf[0..effort_len] } else null,
        .pricing = if (s.pricing) |p| .{ .currency = .{ .value = p.currency }, .tiers = tier_buf[0..p.len] } else null,
    };
    var buf: [max_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    std.json.Stringify.value(w, .{ .emit_null_optional_fields = false }, &writer) catch return error.InvalidInput;
    return a.dupe(u8, writer.buffered());
}

test {
    _ = @import("model_settings_tests.zig");
}
