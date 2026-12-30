//! "挑选模型", after LumaDesk `view/picker.rs` (ThinkRail `ModelPicker`): search with one bulk
//! button, type tabs, groups by ID prefix, and per-row type menu and + / −. Every action is an
//! intent the host saves at once; selection is read from the saved catalog each frame.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const catalog = @import("store").model_catalog;
const provider = @import("zigui_model_provider");
const model_type = catalog.model_type;
const Purpose = catalog.Purpose;
const Editor = @import("editor.zig").Editor;
const compact = @import("controls.zig").compact;
const rows = @import("sync_rows.zig");

const dialog_width = 640;
pub const list_height = 440;
const dialog_layer = 11;

/// Borrows the route ID and candidate IDs from `Editor.detection`; close it before those change.
pub const State = struct {
    allocator: std.mem.Allocator,
    endpoint_id: []const u8,
    ids: []const []const u8,
    /// Per candidate: the saved type, else the inferred one. Unselected edits stay here.
    types: []Purpose,
    filter: ?Purpose = null,
    folded: std.StringHashMapUnmanaged(void) = .empty, // Keys borrow `ids`.
    query: ui.TextBuffer = .{},
    type_menu: ?usize = null,

    pub fn init(a: std.mem.Allocator, endpoint_id: []const u8, ids: []const []const u8, snapshot: ?catalog.Snapshot) error{OutOfMemory}!State {
        const types = try a.alloc(Purpose, ids.len);
        for (ids, types) |id, *kind| kind.* = switch (provider.inferModelPurpose(id)) {
            inline else => |purpose| @field(Purpose, @tagName(purpose)),
        };
        if (snapshot) |s| for (s.models) |model| {
            if (!std.mem.eql(u8, model.endpoint_id, endpoint_id)) continue;
            const saved = model.purpose orelse continue;
            for (ids, types) |id, *kind| if (std.mem.eql(u8, id, model.model_id)) {
                kind.* = saved;
            };
        };
        return .{ .allocator = a, .endpoint_id = endpoint_id, .ids = ids, .types = types };
    }

    pub fn deinit(s: *State) void {
        s.query.deinit();
        s.folded.deinit(s.allocator);
        s.allocator.free(s.types);
        s.* = undefined;
    }

    pub fn shown(s: *const State, i: usize) bool {
        return contains(s.ids[i], s.query.text()) and (s.filter == null or s.filter.? == s.types[i]);
    }
};

/// Saved models of the route. Manual rows count: they are on the list too.
pub fn isSelected(snapshot: ?catalog.Snapshot, endpoint_id: []const u8, id: []const u8) bool {
    const s = snapshot orelse return false;
    for (s.models) |m| {
        if (std.mem.eql(u8, m.endpoint_id, endpoint_id) and std.mem.eql(u8, m.model_id, id)) return true;
    }
    return false;
}

pub fn draw(e: *Editor, c: *ui.Context, r: Roles) ?Editor.Intent {
    const state = if (e.sync_dialog) |*value| value else return null;
    if (state.type_menu == null and c.shortcut(.{ .key = ui.Shortcut.escape })) return .close_sync;
    ui.key(c, "sync-shade");
    const shade = ui.div(c).fixed().size(c.size.w, c.size.h).layer(dialog_layer - 1)
        .bg(ui.Color.black.alpha(0.5));
    _ = shade.interaction();
    shade.end();
    const width = @min(dialog_width, c.size.w - 2 * space.sm);
    ui.key(c, "sync-dialog");
    const panel = ui.div(c).fixed().offset((c.size.w - width) / 2, space.sm).layer(dialog_layer)
        .column().w(width).p(space.sm).gap(space.sm).rounded(8).border(r.border_muted)
        .bg(r.elevated_bg).shadow(.{ .color = c.theme.shadow, .blur = 16, .y = 6 });
    defer panel.end();
    _ = panel.interaction();
    ui.text(c, "挑选模型", design.tokens.text.heading);
    ui.textf(c, .{ .size = 12, .color = r.text_muted, .wrap = true }, "发现 {d} 个；点 + 添加，点 − 移除；即时保存，不改动本次目录之外的模型。", .{state.ids.len});
    if (searchRow(e, c, r, state)) |intent| return intent;
    tabs(c, state);
    if (rows.list(e, c, r, state)) |intent| return intent;
    if (e.problem) |problem| {
        ui.text(c, problem.code.message(), .{ .size = 12, .color = r.danger, .wrap = true });
        if (problem.trace) |trace| ui.textf(c, .{ .size = 12, .color = r.text_subtle }, "TraceId: {s}", .{&trace});
    }
    const foot = ui.div(c).row().wFull().itemsCenter().gap(space.xs);
    defer foot.end();
    ui.spacer(c);
    var count: usize = 0;
    for (state.ids) |id| count += @intFromBool(isSelected(e.snapshot, state.endpoint_id, id));
    ui.textf(c, .{ .size = 12, .color = r.text_muted }, "已选 {d} 个", .{count});
    if (compact(c, "", "关闭", .{ .icon = "xmark", .variant = .ghost, .size = .xs, .tooltip = "关闭" }).clicked)
        return .close_sync;
    return null;
}

fn searchRow(e: *Editor, c: *ui.Context, r: Roles, state: *State) ?Editor.Intent {
    const row = ui.div(c).row().wFull().gap(space.xs).itemsCenter();
    defer row.end();
    {
        const box = ui.div(c).row().grow().minW(0).h(28).px(space.xs).gap(space.xxs).itemsCenter()
            .rounded(4).border(r.border_muted);
        defer box.end();
        ui.icon(c, "magnifyingglass", .{ .size = 14, .color = r.text_muted });
        const field = ui.div(c).column().grow().minW(0);
        defer field.end();
        const result = ui.textField(c, &state.query, .{ .placeholder = "搜索模型…", .bare = true, .width = .fill, .size = 12 });
        if (result.focused) _ = box.border(r.accent);
    }
    var any = false;
    var all = true;
    for (state.ids, 0..) |id, i| if (state.shown(i)) {
        any = true;
        all = all and isSelected(e.snapshot, state.endpoint_id, id);
    };
    const picked = any and all;
    if (compact(c, if (picked) "全部移除" else "全部添加", "", .{ .variant = .outline, .disabled = !any }).clicked)
        return .{ .sync_bulk = !picked };
    return null;
}

fn tabs(c: *ui.Context, state: *State) void {
    const row = ui.div(c).row().wFull().gap(space.xxs).itemsCenter().clip();
    defer row.end();
    for (0..model_type.all.len + 1) |slot| {
        const kind: ?Purpose = if (slot == 0) null else model_type.all[slot - 1];
        var hits: usize = 0;
        for (state.ids, state.types) |id, t| {
            if (contains(id, state.query.text()) and (kind == null or kind.? == t)) hits += 1;
        }
        const current = state.filter == kind;
        const name = if (kind) |k| model_type.label(k) else "全部";
        ui.key(c, c.print("sync-tab-{s}", .{name}));
        if (compact(c, c.print("{s} {d}", .{ name, hits }), name, .{
            .size = .xs,
            .variant = if (current) .outline else .ghost,
            .selected = current,
            .disabled = hits == 0 and kind != null,
        }).clicked) state.filter = kind;
    }
}

pub fn contains(value: []const u8, query: []const u8) bool {
    const needle = std.mem.trim(u8, query, " \t");
    if (needle.len == 0) return true;
    if (needle.len > value.len) return false;
    for (0..value.len - needle.len + 1) |i|
        if (std.ascii.eqlIgnoreCase(value[i..][0..needle.len], needle)) return true;
    return false;
}
