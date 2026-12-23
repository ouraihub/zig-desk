//! Small controls for the Notes header and status bar.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Roles = design.theme.Roles;
const Icon = @import("icons.zig").Icon;
const Editor = @import("zig_kit_note_editor").Editor;

pub fn status(c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, editor: *Editor, width: f32, title: []const u8, dirty: bool) void {
    const row = ui.div(c).row().wFull().h(27).px(4).gap(4).itemsCenter();
    defer row.end();
    const rendered = editor.mode == .preview;
    const blocked = editor.popupOpen() or editor.inputComposing(c);
    if (modeButton(c, roles, rendered) and !blocked) {
        editor.toggle(.preview);
        if (editor.mode == .preview) c.focus = editor.live.field.last_id;
    }
    const info = ui.div(c).grow().clip();
    ui.text(c, if (dirty) c.print("{s} · 未保存", .{title}) else title, .{
        .size = 11.5,
        .color = palette.ink_faint,
        .truncate = .ellipsis,
    });
    info.end();
    editor.statusInfo(c, palette, width);
}

pub fn iconButton(c: *ui.Context, roles: Roles, icon: Icon, label: []const u8, enabled: bool) ui.Interaction {
    ui.key(c, @tagName(icon));
    const box = ui.div(c).size(26, 28).center().rounded(5).control().tooltip(label, .{});
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = enabled });
    if (!enabled) c.node(box.index).interactive = false;
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .enabled = enabled });
    if (enabled and hit.hovered) _ = box.bg(roles.control_hover);
    if (enabled and hit.focus_visible) _ = box.border(roles.accent);
    icon.draw(c, 16, roles.text_muted);
    if (enabled and hit.clicked) c.changed = true;
    return hit;
}

fn modeButton(c: *ui.Context, roles: Roles, rendered: bool) bool {
    const label = if (rendered) "编辑源码" else "所见即所得";
    ui.key(c, "</>");
    const box = ui.div(c).h(24).px(6).center().rounded(4).control().tooltip(label, .{});
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = !rendered });
    if (hit.hovered or !rendered) _ = box.bg(roles.control_hover);
    if (hit.focused) _ = box.border(roles.accent);
    ui.text(c, "</>", .{ .size = 11.5, .color = if (rendered) roles.text_muted else roles.accent });
    if (hit.clicked) c.changed = true;
    return hit.clicked;
}
