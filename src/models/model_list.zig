//! Saved models of one route, after LumaDesk `view/models.rs` (`models_toolbar`, `model_group`,
//! `model_row`) and LumaKit `providers/models.rs`: one bordered list, a fold header per group,
//! and one 32 px row per model with avatar, name, type and capability tags, settings and remove.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const catalog = @import("store").model_catalog;
const provider = @import("zigui_model_provider");
const model_type = catalog.model_type;
const Editor = @import("editor.zig").Editor;
const compact = @import("controls.zig").compact;

const row_height = design.tokens.control.list_row_height; // LumaKit `size::SETTINGS_ROW`.
const avatar_size = 24; // LumaKit settings `AVATAR`.
const list_radius = design.tokens.radius.dialog; // LumaKit `radius::LG`.
const icon_size = design.tokens.icon.sm;
pub const max_groups = 256;

/// LumaDesk `CAPABILITY_FILTERS`; 联网 waits for native web search settings (A13).
pub const Filter = enum { all, vision, reasoning, tools };
const filter_labels = [_][]const u8{ "全部", "视觉", "推理", "工具" };

/// List state that outlives a frame. Folded groups are kept by name hash: names borrow the
/// snapshot, which every save replaces.
pub const State = struct {
    query: ui.TextBuffer = .{},
    filter: Filter = .all,
    filter_open: bool = false,
    folded: [max_groups]u64 = undefined,
    folded_len: usize = 0,

    pub fn clear(s: *State) void {
        s.query.clear();
        s.filter = .all;
        s.filter_open = false;
        s.folded_len = 0;
    }

    pub fn deinit(s: *State) void {
        s.query.deinit();
    }

    fn isFolded(s: *const State, name: []const u8) bool {
        return std.mem.indexOfScalar(u64, s.folded[0..s.folded_len], hash(name)) != null;
    }

    fn fold(s: *State, name: []const u8) void {
        if (s.isFolded(name) or s.folded_len == max_groups) return;
        s.folded[s.folded_len] = hash(name);
        s.folded_len += 1;
    }

    fn toggle(s: *State, name: []const u8) void {
        const i = std.mem.indexOfScalar(u64, s.folded[0..s.folded_len], hash(name)) orelse return s.fold(name);
        s.folded_len -= 1;
        s.folded[i] = s.folded[s.folded_len];
    }

    fn hash(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }
};

pub fn groupOf(model: catalog.Model) []const u8 {
    return model.group_name orelse provider.modelGroup(model.model_id);
}

fn shown(s: *const State, model: catalog.Model) bool {
    const name = model.display_name orelse model.model_id;
    if (!contains(model.model_id, s.query.text()) and !contains(name, s.query.text())) return false;
    return switch (s.filter) {
        .all => true,
        .vision => model.caps.vision,
        .reasoning => model.caps.reasoning,
        .tools => model.caps.tools,
    };
}

/// Toolbar in LumaKit order: 模型, fold-all, search, capability filter, then sync and add.
/// `sync` is drawn by the caller-provided button so the host keeps detection gating.
pub fn toolbar(c: *ui.Context, r: Roles, s: *State, snapshot: catalog.Snapshot, route: []const u8, wrap: bool) void {
    var names: [max_groups][]const u8 = undefined;
    const groups = collect(s, snapshot, route, &names, false);
    var all_folded = groups.len != 0;
    for (groups) |g| all_folded = all_folded and s.isFolded(g);
    ui.text(c, "模型", .{ .size = 14, .weight = .semibold, .color = r.text_default });
    const fold = compact(c, "", if (all_folded) "展开全部分组" else "收起全部分组", .{
        .variant = .ghost,
        .size = .xs,
        .icon = "chevron.up.chevron.down",
        .disabled = groups.len == 0,
        .tooltip = if (all_folded) "展开全部分组" else "收起全部分组",
    });
    if (fold.clicked) {
        s.folded_len = 0;
        if (!all_folded) for (groups) |g| s.fold(g);
    }
    search(c, r, &s.query);
    if (wrap) return;
    const title = filter_labels[@backingInt(s.filter)];
    const pick = compact(c, title, c.print("按能力筛选：{s}", .{title}), .{
        .variant = .ghost,
        .size = .xs,
        .icon = "chevron.down",
    });
    if (pick.clicked) s.filter_open = !s.filter_open;
    var items: [filter_labels.len]kit.MenuItem = undefined;
    for (filter_labels, &items, 0..) |label, *item, i| item.* = .{ .label = label, .checked = i == @backingInt(s.filter) };
    if (kit.menu(c, "model-capability-filter", &s.filter_open, pick.rect, &items, .{ .width = 120 })) |i|
        s.filter = @fromBackingInt(@intCast(i));
}

/// Groups in first-seen order (LumaDesk keeps saved order), honouring search and filter.
fn collect(s: *const State, snapshot: catalog.Snapshot, route: []const u8, out: *[max_groups][]const u8, filtered: bool) []const []const u8 {
    var len: usize = 0;
    for (snapshot.models) |model| {
        if (!same(model.endpoint_id, route) or (filtered and !shown(s, model))) continue;
        const name = groupOf(model);
        for (out[0..len]) |g| {
            if (same(g, name)) break;
        } else if (len < max_groups) {
            out[len] = name;
            len += 1;
        }
    }
    return out[0..len];
}

/// The bordered list. Removal saves at once, as LumaDesk `edit_models`; settings opens the editor.
pub fn list(e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, s: *State, snapshot: catalog.Snapshot, route: []const u8) ?Editor.Intent {
    var names: [max_groups][]const u8 = undefined;
    const groups = collect(s, snapshot, route, &names, true);
    if (groups.len == 0) {
        const any = for (snapshot.models) |m| {
            if (same(m.endpoint_id, route)) break true;
        } else false;
        const box = ui.div(c).row().wFull().py(space.lg).center().rounded(6).border(r.border_muted).dashed();
        defer box.end();
        ui.text(c, if (any) "没有匹配的模型" else "未选择模型", .{ .size = 12, .color = r.text_subtle });
        return null;
    }
    ui.key(c, "model-list");
    const box = ui.div(c).column().wFull().minW(0).rounded(list_radius).border(r.border_muted).clip();
    defer box.end();
    var intent: ?Editor.Intent = null;
    for (groups, 0..) |name, index| {
        var count: usize = 0;
        for (snapshot.models) |m| count += @intFromBool(same(m.endpoint_id, route) and shown(s, m) and same(groupOf(m), name));
        const folded = s.isFolded(name);
        switch (header(c, r, name, count, folded, index == 0)) {
            .none => {},
            .toggle => s.toggle(name),
            .remove => intent = .{ .remove_models = .{ .endpoint_id = route, .group = name } },
        }
        if (folded) continue;
        for (snapshot.models) |model| {
            if (!same(model.endpoint_id, route) or !shown(s, model) or !same(groupOf(model), name)) continue;
            if (row(e, c, r, a, model)) |next| intent = next;
        }
    }
    return intent;
}

const HeaderAction = enum { none, toggle, remove };

/// LumaKit `model_group`: elevated background, top rule except the first, fold toggle and −.
fn header(c: *ui.Context, r: Roles, name: []const u8, count: usize, folded: bool, first: bool) HeaderAction {
    if (!first) rule(c, r);
    const title = if (name.len == 0) "未分组" else name;
    ui.key(c, c.print("model-group-{s}", .{name}));
    const box = ui.div(c).row().wFull().h(row_height).px(space.sm).gap(space.xs).itemsCenter().bg(r.elevated_bg);
    defer box.end();
    var action: HeaderAction = .none;
    {
        const toggle = ui.div(c).row().grow().minW(0).hFull().gap(space.xs).itemsCenter().control();
        defer toggle.end();
        const hit = c.interact(toggle.index, .{ .focusable = true });
        ui.access.describe(c, toggle.index, .{ .label = c.print("{s}，{d} 个", .{ title, count }) });
        if (hit.focused) _ = toggle.border(r.accent);
        if (hit.clicked) action = .toggle;
        ui.icon(c, if (folded) "chevron.right" else "chevron.down", .{ .size = 12, .color = r.text_muted });
        ui.text(c, title, .{ .size = 14, .color = r.text_default, .truncate = .ellipsis });
        ui.text(c, c.print("{d}", .{count}), .{ .size = 12, .color = r.text_subtle });
    }
    if (compact(c, "", c.print("移除分组模型 {s}", .{title}), .{
        .variant = .ghost,
        .size = .xs,
        .icon = "minus",
        .tooltip = "移除分组模型",
    }).clicked) action = .remove;
    return action;
}

/// LumaDesk `model_row`: avatar, name (and ID when renamed), type unless chat, capability tags,
/// then settings and remove.
fn row(e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, model: catalog.Model) ?Editor.Intent {
    rule(c, r);
    const name = model.display_name orelse model.model_id;
    ui.key(c, c.print("model-row-{s}", .{model.model_id}));
    const box = ui.div(c).row().wFull().h(row_height).px(space.sm).gap(space.xs).itemsCenter();
    defer box.end();
    {
        const body = ui.div(c).row().grow().minW(0).gap(space.xs).itemsCenter().clip();
        defer body.end();
        avatar(c, r, name);
        ui.text(c, name, .{ .size = 14, .color = r.text_default, .truncate = .ellipsis });
        if (!same(name, model.model_id))
            ui.text(c, model.model_id, .{ .size = 12, .color = r.text_subtle, .truncate = .ellipsis });
        ui.spacer(c);
        const kind = model.purpose orelse .chat;
        if (kind != .chat) ui.text(c, model_type.label(kind), .{ .size = 12, .color = r.text_subtle });
        badges(c, r, model.caps);
    }
    const edit = iconButton(c, r, .settings, c.print("编辑模型 {s}", .{model.model_id}), "模型设置");
    if (edit.clicked) e.startModel(a, edit.id, model.model_id, model.settings_json);
    if (compact(c, "", c.print("移除模型 {s}", .{model.model_id}), .{
        .variant = .ghost,
        .size = .xs,
        .icon = "minus",
        .tooltip = "移除模型",
    }).clicked) return .{ .remove_models = .{ .endpoint_id = model.endpoint_id, .model_id = model.model_id } };
    return null;
}

/// LumaKit `model_capability_badges`: tinted pill per declared capability.
fn badges(c: *ui.Context, r: Roles, caps: catalog.Caps) void {
    const t = kit.tokens(c);
    const items = [_]struct { on: bool, glyph: Glyph, title: []const u8, color: ui.Color }{
        .{ .on = caps.vision, .glyph = .eye, .title = "视觉输入", .color = r.success },
        .{ .on = caps.reasoning, .glyph = .brain, .title = "推理", .color = t.info },
        .{ .on = caps.tools, .glyph = .wrench, .title = "工具调用", .color = t.warning },
    };
    for (items) |item| {
        if (!item.on) continue;
        const pill = ui.div(c).row().px(space.xxs).py(2).rounded(list_radius).itemsCenter().bg(item.color.alpha(0.14));
        defer pill.end();
        ui.access.describe(c, pill.index, .{ .role = .image, .label = item.title });
        glyph(c, item.glyph, item.color, 12);
    }
}

const Glyph = enum { eye, brain, wrench, settings };

fn glyph(c: *ui.Context, g: Glyph, color: ui.Color, size: f32) void {
    switch (g) {
        .brain => ui.icon(c, "brain", .{ .size = size, .color = color }),
        .wrench => ui.icon(c, "wrench.and.screwdriver", .{ .size = size, .color = color }),
        inline .eye, .settings => |tag| _ = ui.svg(c, .{
            .key = "lucide-" ++ @tagName(tag),
            .bytes = switch (tag) {
                .eye => @embedFile("../icons/eye.svg"),
                .settings => @embedFile("../icons/settings-2.svg"),
                else => unreachable,
            },
            .size = size,
            .color = color,
        }),
    }
}

/// Ghost icon button for an SVG glyph, with the same focus and access rules as `compact`.
fn iconButton(c: *ui.Context, r: Roles, g: Glyph, label: []const u8, tip: []const u8) ui.Interaction {
    const box = ui.div(c).row().size(24, 24).center().rounded(4).control().tooltip(tip, .{});
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    ui.access.describe(c, box.index, .{ .label = label });
    if (hit.hovered) _ = box.bg(r.control_hover);
    if (hit.focused) _ = box.border(r.accent);
    glyph(c, g, r.text_muted, icon_size);
    return hit;
}

/// LumaKit settings `avatar`: initial on the primary tint, 6 px corners.
fn avatar(c: *ui.Context, r: Roles, name: []const u8) void {
    const box = ui.div(c).size(avatar_size, avatar_size).center().rounded(6).bg(r.accent.alpha(0.14));
    defer box.end();
    const trimmed = std.mem.trim(u8, name, " \t");
    const len = if (trimmed.len != 0) std.unicode.utf8ByteSequenceLength(trimmed[0]) catch 1 else 0;
    const initial = trimmed[0..@min(len, trimmed.len)];
    const upper = if (initial.len == 1) c.print("{c}", .{std.ascii.toUpper(initial[0])}) else initial;
    ui.text(c, upper, .{ .size = 12, .weight = .medium, .color = r.accent });
}

fn rule(c: *ui.Context, r: Roles) void {
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = r.border_muted }, .none, null);
}

fn search(c: *ui.Context, r: Roles, buffer: *ui.TextBuffer) void {
    ui.key(c, "model-search");
    const box = ui.div(c).row().size(160, 24).px(space.xs).gap(space.xxs).itemsCenter()
        .rounded(4).border(r.border_muted).clip();
    defer box.end();
    ui.icon(c, "magnifyingglass", .{ .size = 12, .color = r.text_muted });
    const input = ui.div(c).column().grow().minW(0);
    defer input.end();
    const result = ui.textField(c, buffer, .{ .placeholder = "搜索名称或 ID…", .bare = true, .size = 12, .width = .fill });
    if (result.focused) _ = box.border(r.accent);
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn contains(value: []const u8, query: []const u8) bool {
    const needle = std.mem.trim(u8, query, " \t");
    if (needle.len == 0) return true;
    if (needle.len > value.len) return false;
    for (0..value.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(value[i..][0..needle.len], needle)) return true;
    }
    return false;
}
