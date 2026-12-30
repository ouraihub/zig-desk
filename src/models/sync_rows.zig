//! Picker list: fold headers per ID prefix, then one row per model (LumaDesk `sync_row`).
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
const dialog = @import("sync_dialog.zig");

const row_height = design.tokens.control.list_row_height;
const mark_width = 32;
const type_width = 92;

pub fn list(e: *Editor, c: *ui.Context, r: Roles, state: *dialog.State) ?Editor.Intent {
    const groups = collect(c, state) catch return null;
    if (groups.len == 0) {
        const empty = ui.div(c).column().wFull().h(dialog.list_height).center();
        defer empty.end();
        ui.text(c, "没有匹配的模型", .{ .size = 12, .color = r.text_subtle });
        return null;
    }
    ui.key(c, "sync-list");
    ui.scroll(c, .{
        .width = .fill,
        .height = .{ .px = @min(dialog.list_height, @max(120, c.size.h - 260)) },
        .scrollbar = .{ .overlay = r.border_strong },
    });
    defer ui.end(c);
    const searching = std.mem.trim(u8, state.query.text(), " \t").len != 0;
    var intent: ?Editor.Intent = null;
    for (groups, 0..) |name, index| {
        var count: usize = 0;
        for (state.ids, 0..) |id, i| count += @intFromBool(state.shown(i) and same(groupLabel(id), name));
        const folded = !searching and state.folded.contains(name);
        if (header(c, r, name, count, folded, index == 0)) {
            if (folded) _ = state.folded.remove(name) else state.folded.put(state.allocator, name, {}) catch {};
        }
        if (folded) continue;
        for (state.ids, 0..) |id, i| {
            if (!state.shown(i) or !same(groupLabel(id), name)) continue;
            if (row(e, c, r, state, i)) |next| intent = next;
        }
    }
    return intent;
}

fn groupLabel(id: []const u8) []const u8 {
    const prefix = provider.modelGroup(id);
    return if (prefix.len == 0) "其他" else prefix;
}

/// Group names of shown models, sorted, borrowed from `state.ids`.
fn collect(c: *ui.Context, state: *const dialog.State) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (state.ids, 0..) |id, i| {
        if (!state.shown(i)) continue;
        const name = groupLabel(id);
        for (names.items) |seen| {
            if (same(seen, name)) break;
        } else try names.append(c.alloc(), name);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return names.items;
}

/// One-pixel rule between rows, as LumaKit `picker_row`'s bottom border.
fn separator(c: *ui.Context, r: Roles) void {
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = r.border_muted }, .none, null);
}

fn header(c: *ui.Context, r: Roles, name: []const u8, count: usize, folded: bool, first: bool) bool {
    if (!first) separator(c, r);
    ui.key(c, c.print("sync-group-{s}", .{name}));
    const box = ui.div(c).row().wFull().h(row_height).px(space.sm).gap(space.xs).itemsCenter()
        .bg(r.elevated_bg).control();
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    ui.access.describe(c, box.index, .{ .label = c.print("{s}，{d} 个", .{ name, count }) });
    if (hit.focused) _ = box.border(r.accent);
    ui.icon(c, if (folded) "chevron.right" else "chevron.down", .{ .size = 12, .color = r.text_muted });
    ui.text(c, name, .{ .size = 13, .color = r.text_default, .truncate = .ellipsis });
    ui.text(c, c.print("{d}", .{count}), .{ .size = 12, .color = r.text_subtle });
    return hit.clicked;
}

fn row(e: *Editor, c: *ui.Context, r: Roles, state: *dialog.State, i: usize) ?Editor.Intent {
    const id = state.ids[i];
    const saved = savedModel(e.snapshot, state.endpoint_id, id);
    const picked = saved != null;
    ui.key(c, c.print("sync-row-{s}", .{id}));
    defer separator(c, r);
    const box = ui.div(c).row().wFull().h(row_height).px(space.xs).gap(space.xs).itemsCenter();
    defer box.end();
    if (picked) _ = box.bg(r.control_hover);
    {
        const label = ui.div(c).row().grow().minW(0).clip();
        defer label.end();
        ui.text(c, id, .{ .size = 13, .mono = true, .color = r.text_default, .truncate = .ellipsis });
    }
    var intent: ?Editor.Intent = null;
    const kind = state.types[i];
    const menu = compact(c, model_type.label(kind), c.print("{s} 的类型：{s}", .{ id, model_type.label(kind) }), .{
        .variant = .ghost,
        .size = .xs,
        .icon_after = "chevron.down",
    });
    if (menu.clicked) state.type_menu = if (state.type_menu == i) null else i;
    if (state.type_menu == i) {
        var open = true;
        var items: [model_type.all.len]kit.MenuItem = undefined;
        for (model_type.all, &items) |value, *item| item.* = .{ .label = model_type.label(value), .checked = value == kind };
        ui.key(c, c.print("sync-type-menu-{s}", .{id}));
        if (kit.menu(c, "sync-type-menu", &open, menu.rect, &items, .{ .width = 120 })) |chosen| {
            intent = .{ .sync_type = .{ .index = i, .purpose = model_type.all[chosen] } };
        }
        if (!open) state.type_menu = null;
    }
    const manual = if (saved) |m| m.manual else false;
    {
        const mark = ui.div(c).row().w(mark_width).itemsCenter();
        defer mark.end();
        if (picked) ui.text(c, if (manual) "手工" else "已选", .{ .size = 12, .color = if (manual) r.text_subtle else r.success });
    }
    const action = if (picked) "移除模型" else "添加模型";
    if (compact(c, "", c.print("{s} {s}", .{ action, id }), .{
        .variant = .ghost,
        .size = .xs,
        .icon = if (picked) "minus" else "plus",
        .disabled = manual,
        .tooltip = if (manual) "手工模型请在模型列表中删除" else action,
    }).clicked) intent = .{ .sync_toggle = i };
    return intent;
}

pub fn savedModel(snapshot: ?catalog.Snapshot, endpoint_id: []const u8, id: []const u8) ?catalog.Model {
    const s = snapshot orelse return null;
    for (s.models) |m| {
        if (same(m.endpoint_id, endpoint_id) and same(m.model_id, id)) return m;
    }
    return null;
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
