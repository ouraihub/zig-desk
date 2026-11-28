//! Right-hand manager for the selected route's saved API keys.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const catalog = @import("store").model_catalog;
const editor = @import("editor.zig");
const Editor = editor.Editor;
const Draft = @import("draft.zig").Draft;
const compact = @import("controls.zig").compact;
const route_ui = @import("route_dialog.zig");

const drawer_width = 398;
const icon_size = design.tokens.icon.sm;
const card_height = 48;

pub const State = struct {
    allocator: std.mem.Allocator,
    trigger: u64,
    initial_focus: bool = true,
    copied: bool = false,
};

pub fn trigger(c: *ui.Context, r: Roles) ui.Interaction {
    const holder = ui.div(c).row();
    defer holder.end();
    const hit = compact(c, "", "管理密钥", .{ .tooltip = "API 密钥管理" });
    const glyph = ui.div(c).absolute().sizeFull().center();
    defer glyph.end();
    _ = ui.svg(c, .{
        .key = "key_round",
        .bytes = @embedFile("../icons/key-round.svg"),
        .size = icon_size,
        .color = r.text_default,
    });
    return hit;
}

pub fn draw(e: *Editor, c: *ui.Context, r: Roles) ?Editor.Intent {
    const state = if (e.key_dialog) |*s| s else return null;
    const busy = e.pending != null;
    if (route_ui.escape(c) and !busy) {
        if (e.draft != null or e.confirmation != null) {
            cancelEdit(e);
            state.initial_focus = true;
        } else {
            e.dismissKeys();
            c.changed = true;
            return null;
        }
        c.changed = true;
    }
    const line = e.activeRoute() orelse return null;
    const snapshot = e.snapshot orelse return null;
    var open = true;
    const sheet = kit.sheet(c, "api-key-manager", &open, .{ .size = @min(drawer_width, c.size.w) }) orelse return null;
    defer sheet.end();
    _ = sheet.rounded(space.md);
    if (!open and !busy) {
        e.dismissKeys();
        return null;
    }
    {
        const header = ui.div(c).row().wFull().itemsCenter().gap(space.xs);
        defer header.end();
        const title = ui.div(c).column().grow().minW(0).gap(space.xxs);
        ui.text(c, "API 密钥管理", design.tokens.text.heading);
        ui.text(c, "管理当前线路的多个 API 密钥", .{ .size = 12, .color = r.text_muted });
        title.end();
        const close = compact(c, "", "关闭密钥管理", .{
            .icon = "xmark",
            .variant = .ghost,
            .disabled = busy,
        });
        if (state.initial_focus and !busy) {
            c.focus = close.id;
            c.changed = true;
            state.initial_focus = false;
        }
        if (close.clicked) {
            e.dismissKeys();
            c.changed = true;
            return null;
        }
    }
    route_ui.notice(e, c, r);
    if (state.copied) ui.text(c, "密钥已复制", .{ .size = 12, .color = r.success });
    var count: usize = 0;
    var enabled: usize = 0;
    {
        ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = space.xs, .padding = .{ .right = space.sm }, .scrollbar = .always });
        defer ui.end(c);
        for (snapshot.keys) |key| {
            if (!std.mem.eql(u8, key.endpoint_id, line.id)) continue;
            count += 1;
            enabled += @intFromBool(key.enabled);
            ui.key(c, key.id);
            if (savedRow(e, c, r, state.allocator, key, busy)) |intent| return intent;
        }
        if (e.draft) |*draft| {
            if (!draft.existing) {
                ui.key(c, "new-key");
                if (draftRow(e, c, draft, busy)) |intent| return intent;
            }
        } else if (count == 0) {
            const empty = ui.div(c).wFull().py(space.sm).center();
            ui.text(c, "尚未保存密钥", .{ .size = 13, .color = r.text_muted });
            empty.end();
        }
        if (compact(c, "新增 API 密钥", "", .{
            .icon = "plus",
            .variant = .secondary,
            .full_width = true,
            .disabled = busy or e.draft != null or e.confirmation != null,
        }).clicked) startEdit(e, c, state.allocator, null);
    }
    ui.textf(c, .{ .size = 12, .color = r.text_muted }, "{d} / {d} 已启用", .{ enabled, count });
    return null;
}

fn savedRow(e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, key: catalog.Key, busy: bool) ?Editor.Intent {
    if (e.draft) |*d| {
        if (d.existing and std.mem.eql(u8, d.id.text(), key.id)) return draftRow(e, c, d, busy);
    }
    const ref: catalog.Ref = .{ .kind = .key, .id = key.id, .parent = key.endpoint_id };
    if (e.confirmation) |target| {
        if (std.mem.eql(u8, target.id, key.id)) {
            const card = ui.div(c).column().wFull().gap(space.xs).p(space.xs)
                .rounded(space.xs).border(r.border_muted);
            defer card.end();
            ui.text(c, "删除此密钥？此操作不可撤销。", .{ .size = 12, .wrap = true });
            const actions = ui.div(c).row().wFull().justifyEnd().gap(space.xxs);
            defer actions.end();
            if (compact(c, "取消删除", "", .{ .disabled = busy }).clicked) cancelEdit(e);
            if (compact(c, "确认删除", "", .{ .variant = .danger, .disabled = busy }).clicked)
                return .{ .delete = ref };
            return null;
        }
    }
    const disabled = busy or e.draft != null or e.confirmation != null;
    const row = ui.div(c).row().wFull().h(card_height).itemsCenter().p(space.xs).gap(space.xxs)
        .rounded(space.xs).border(r.border_muted);
    defer row.end();
    const text = ui.div(c).column().grow().minW(0).clip();
    if (key.label.len != 0) ui.text(c, key.label, .{ .size = 12, .truncate = .ellipsis });
    ui.text(c, key.masked, .{ .size = 12, .mono = true });
    text.end();
    if (icon(c, "doc.on.doc", "复制密钥", disabled)) return .{ .copy_key = ref };
    if (icon(c, "pencil", "编辑密钥", disabled)) startEdit(e, c, a, key);
    if (icon(c, "trash", "删除密钥", disabled)) {
        e.confirm(ref);
        e.key_dialog.?.copied = false;
        c.changed = true;
    }
    const label = if (key.enabled) "停用密钥" else "启用密钥";
    if (@import("controls.zig").accentSwitch(c, label, key.enabled, disabled))
        return editor.toggle(ref, key.enabled);
    return null;
}

fn icon(c: *ui.Context, symbol: []const u8, label: []const u8, disabled: bool) bool {
    return actionIcon(c, symbol, label, disabled).clicked;
}

pub fn actionIcon(c: *ui.Context, symbol: []const u8, label: []const u8, disabled: bool) ui.Interaction {
    return compact(c, "", label, .{
        .variant = .ghost,
        .size = .xs,
        .icon = symbol,
        .tooltip = label,
        .disabled = disabled,
    });
}

pub fn visibilityIcon(c: *ui.Context, r: Roles, visible: bool) ui.Interaction {
    if (!visible) return actionIcon(c, "eye.slash", "显示密钥", false);
    const holder = ui.div(c).row();
    defer holder.end();
    const hit = actionIcon(c, "", "隐藏密钥", false);
    const glyph = ui.div(c).absolute().sizeFull().center();
    defer glyph.end();
    _ = ui.svg(c, .{
        .key = "key_eye",
        .bytes = eye_svg,
        .size = icon_size,
        .color = r.text_default,
    });
    return hit;
}

const eye_svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' " ++
    "fill='none' stroke='currentColor' stroke-width='2' stroke-linejoin='round'>" ++
    "<path d='M2 12s4-7 10-7 10 7 10 7-4 7-10 7-10-7-10-7Z'/>" ++
    "<circle cx='12' cy='12' r='3'/></svg>";

pub fn startEdit(e: *Editor, c: *ui.Context, a: std.mem.Allocator, key: ?catalog.Key) void {
    e.start(.{ .kind = .key, .id = if (key) |k| k.id else null, .name = if (key) |k| k.label else "" }, a);
    e.key_dialog.?.copied = false;
    if (e.draft) |*draft| draft.secret.focus();
    c.changed = true;
}

fn draftRow(e: *Editor, c: *ui.Context, d: *Draft, busy: bool) ?Editor.Intent {
    const form = ui.div(c).column().wFull().gap(space.xxs).p(space.xs)
        .rounded(space.xs).border(c.theme.border);
    defer form.end();
    if (busy) return null;
    ui.key(c, "key-label");
    _ = ui.textField(c, &d.name, .{ .placeholder = "密钥备注", .width = .fill, .size = 12 });
    const result = d.password(c, .{
        .placeholder = "新 API 密钥",
        .width = .fill,
        .size = 12,
    });
    if (d.existing) ui.text(c, "留空则保留原密钥", .{ .size = 12, .color = c.theme.muted });
    const composing = if (c.edits.getPtr(d.secret.last_id)) |edit| edit.marked != null else false;
    const disabled = composing or ((!d.existing or d.secret_required) and d.keyText().len == 0);
    const actions = ui.div(c).row().wFull().justifyEnd().gap(space.xxs);
    defer actions.end();
    if (compact(c, "取消编辑", "", .{ .variant = .ghost }).clicked) {
        cancelEdit(e);
        return null;
    }
    if ((compact(c, "保存修改", "", .{ .variant = .primary, .disabled = disabled }).clicked or result.submitted) and !disabled)
        return .save;
    return null;
}

fn cancelEdit(e: *Editor) void {
    e.closeDraft();
    e.confirmation = null;
    e.problem = null;
    e.key_dialog.?.copied = false;
}
