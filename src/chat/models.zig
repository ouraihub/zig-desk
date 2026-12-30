//! Saved catalog projection; no credentials leave the host except to the active worker.
const std = @import("std");
const catalog = @import("store").model_catalog;
const panel = @import("zig_kit_ai_ui");
const wire = @import("zig_kit_ai");
const model_settings = catalog.settings;
const model_provider = @import("zigui_model_provider");
const Allocator = std.mem.Allocator;
const Choice = @import("store").chat_storage.Choice;

/// The database owns explicit choices; projection can also offer an unambiguous local default.
pub const Selection = struct {
    current: ?Choice = null,
    default: ?Choice = null,

    pub fn project(saved: Selection, snap: *panel.Snapshot) void {
        snap.default_choice = liveChoice(snap.models, saved.default);
        snap.choice = if (saved.current != null)
            liveChoice(snap.models, saved.current)
        else
            snap.default_choice orelse singleConfigured(snap.models);
    }
};

pub fn storedChoice(value: ?panel.Choice) ?Choice {
    const choice = value orelse return null;
    return .{ .model = choice.model, .effort = choice.effort };
}

fn liveChoice(rows: []const panel.Model, value: ?Choice) ?panel.Choice {
    const choice = value orelse return null;
    for (rows) |row| if (std.mem.eql(u8, row.key, choice.model)) {
        return .{ .model = choice.model, .effort = if (validEffort(row, choice.effort)) choice.effort else null };
    };
    return null;
}

fn singleConfigured(rows: []const panel.Model) ?panel.Choice {
    var result: ?panel.Choice = null;
    for (rows) |row| {
        if (!row.has_key) continue;
        if (result != null) return null;
        result = .{ .model = row.key };
    }
    return result;
}

pub const Model = struct {
    source: catalog.Model,
    route: catalog.Endpoint,
    settings: model_settings.Settings,
    display: panel.Model,

    pub fn resolve(m: Model, saved: catalog.Snapshot, generation: u64) !model_provider.selection.Target {
        const s = m.settings;
        const id = m.source.model_id;
        const ep = m.route;
        const protocol = std.meta.stringToEnum(model_provider.Protocol, @tagName(ep.protocol)).?;
        return model_provider.selection.resolve(.{
            .revision = generation,
            .url = ep.base_url,
            .protocol = protocol,
            .model = id,
            .binding = .{ .endpoint = .{
                .provider_id = ep.provider_id,
                .id = ep.id,
                .credential = if (saved.enabledKey(ep.id)) |key|
                    .{ .enabled = .{ .id = key.id, .endpoint_id = key.endpoint_id } }
                else if (saved.primaryKey(ep.id) != null)
                    .all_disabled
                else
                    .anonymous,
            } },
        }, .{
            .features = .{
                .vision = m.display.supports_vision,
                .tools = s.supports_tools,
                .streaming = s.supports_streaming,
                .reasoning = m.display.efforts.len != 0,
            },
            .context_window = s.contextWindow(id) orelse model_settings.default_context,
            .max_input = s.max_input,
            .max_output = s.outputLimit(),
        }, null, .empty) catch |err| switch (err) {
            error.KeysDisabled => return error.NoEnabledKey,
            else => return err,
        };
    }

    pub fn options(m: Model, target: model_provider.selection.Target, messages: []const wire.Message, effort: ?[]const u8) !wire.Options {
        if (!validEffort(m.display, effort)) return error.InvalidEffort;
        const output = target.profile.max_output.?;
        const budget = target.profile.inputBudget(output) catch return error.InvalidBudget;
        return .{
            .protocol = m.route.protocol,
            .base_url = target.route.url,
            .model = target.route.model,
            .messages = messages,
            .stream = target.profile.features.streaming orelse true,
            .max_output = output,
            .max_input = budget.?,
            .effort = effort,
        };
    }
};

pub fn list(a: Allocator, snapshot: catalog.Snapshot, purpose: catalog.Purpose) ![]const Model {
    var output: std.ArrayList(Model) = .empty;
    for (snapshot.models) |row| {
        const route = for (snapshot.endpoints) |route| {
            if (std.mem.eql(u8, route.id, row.endpoint_id)) break route;
        } else continue;
        if (!route.enabled) continue;
        const provider = for (snapshot.providers) |provider| {
            if (std.mem.eql(u8, provider.id, route.provider_id)) break provider;
        } else continue;
        if (!provider.enabled) continue;
        const settings = model_settings.decode(a, row.settings_json) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (settings.model_type != purpose or (purpose == .image and route.protocol == .anthropic_messages)) continue;
        const key = try std.fmt.allocPrint(a, "{s}/{s}/{s}/{s}", .{
            provider.id, route.id, @tagName(route.protocol), row.model_id,
        });
        const offered = settings.efforts(row.model_id, route.protocol);
        var efforts: std.ArrayList([]const u8) = .empty;
        for (model_settings.offered) |level| {
            if (offered.contains(level)) try efforts.append(a, @tagName(level));
        }
        try output.append(a, .{
            .source = row,
            .route = route,
            .settings = settings,
            .display = .{
                .key = key,
                .label = row.display_name orelse row.model_id,
                .detail = try detail(a, row, route, settings),
                .provider_id = try a.dupe(u8, provider.id),
                .provider_name = try a.dupe(u8, provider.name),
                .route_name = try a.dupe(u8, route.name),
                .provider_initial = try providerInitial(a, provider.name),
                .has_key = snapshot.enabledKey(route.id) != null,
                .context_window = settings.contextWindow(row.model_id),
                .supports_web = route.protocol != .openai_chat or settings.supports_tools != false,
                .supports_vision = settings.vision(row.model_id),
                .supports_tools = settings.tools(row.model_id),
                .efforts = efforts.items,
            },
        });
    }
    return output.items;
}

pub fn displayList(a: Allocator, snapshot: catalog.Snapshot, purpose: catalog.Purpose) ![]panel.Model {
    const items = try list(a, snapshot, purpose);
    const display = try a.alloc(panel.Model, items.len);
    for (display, items) |*out, item| {
        out.* = item.display;
        out.label = try a.dupe(u8, item.display.label);
    }
    return display;
}

fn detail(a: Allocator, row: catalog.Model, route: catalog.Endpoint, settings: model_settings.Settings) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    errdefer text.deinit();
    const w = &text.writer;
    try w.writeAll(route.name);
    if (row.display_name) |name| if (!std.mem.eql(u8, name, row.model_id)) {
        try w.print(" · {s}", .{row.model_id});
    };
    if (settings.pricing) |price| if (price.len != 0) {
        const tier = price.tiers[0];
        if (tier.input != null or tier.output != null) {
            try w.print(" · {s} ", .{@tagName(price.currency)});
            if (tier.input) |value| try w.print("{d}", .{value}) else try w.writeAll("—");
            try w.writeAll(" / ");
            if (tier.output) |value| try w.print("{d}", .{value}) else try w.writeAll("—");
            try w.writeAll(" 每百万 token 起");
        }
    };
    if (settings.contextWindow(row.model_id)) |n| {
        if (n >= 1_000_000) {
            const count: f64 = @floatFromInt(n);
            try w.print(" · {d:.1}M 上下文", .{count / 1_000_000});
        } else if (n >= 1000) {
            try w.print(" · {d}K 上下文", .{n / 1000});
        } else try w.print(" · {d} 上下文", .{n});
    }
    return text.toOwnedSlice();
}

fn providerInitial(a: Allocator, name: []const u8) ![]const u8 {
    if (name.len == 0) return "";
    const len = std.unicode.utf8ByteSequenceLength(name[0]) catch return "";
    if (len > name.len) return "";
    const initial = try a.dupe(u8, name[0..len]);
    if (len == 1) initial[0] = std.ascii.toUpper(initial[0]);
    return initial;
}

pub fn validEffort(model: panel.Model, effort: ?[]const u8) bool {
    const text = effort orelse return true;
    for (model.efforts) |value| if (std.mem.eql(u8, text, value)) return true;
    return false;
}

pub fn find(rows: []const Model, key: []const u8) ?Model {
    for (rows) |row| if (std.mem.eql(u8, key, row.display.key)) return row;
    return null;
}
