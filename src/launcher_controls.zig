//! Native controls shared within the launcher shell.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const tokens = design.tokens;
const Roles = design.theme.Roles;
const Page = @import("launcher_page.zig").Page;
const tab_height = 24;
const Control = struct {
    label: []const u8,
    text: []const u8 = "",
    icon: []const u8 = "",
    page_icon: ?Page = null,
    w: ?f32 = null,
    h: f32 = tab_height,
    tile: bool = false,
    selected: bool = false,
    maximize: bool = false,
    role: ui.access.Role = .button,
};

pub fn control(c: *ui.Context, roles: Roles, o: Control) bool {
    const i = c.open(.{
        .direction = .row,
        .width = if (o.w) |w| .{ .px = w } else .auto,
        .height = .{ .px = o.h },
        .padding = if (o.w == null) .xy(tokens.space.xxs, 0) else .{},
        .gap = tokens.space.xxs,
        .align_items = .center,
        .justify = .center,
        .radius = tokens.space.xxs,
        .control = true,
        .window_maximize = o.maximize,
        .border = if (o.tile) roles.border_muted else null,
    }, o.label);
    defer c.end();
    const it = c.interact(i, .{ .focusable = true });
    if (it.focused) c.node(i).style.border = roles.accent;
    c.node(i).style.background = if (o.selected or it.hovered)
        roles.control_hover
    else if (o.tile) roles.elevated_bg else null;
    ui.access.describe(c, i, .{ .role = o.role, .label = o.label, .selected = o.selected });
    if (o.page_icon) |page| page.drawIcon(c, if (o.tile) 14 else 16);
    if (o.icon.len > 0) ui.icon(c, o.icon, .{ .size = 12 });
    if (o.text.len > 0) ui.text(c, o.text, .{ .size = tokens.text.metadata.size });
    if (it.clicked) c.changed = true;
    return it.clicked;
}

pub fn activity(c: *ui.Context, roles: Roles, page: Page, selected: bool) bool {
    ui.key(c, @tagName(page));
    const row = ui.div(c).row().w(tokens.size.activity_item).h(tokens.size.activity_item);
    defer row.end();
    _ = c.leaf(.{
        .width = .{ .px = 2 },
        .height = .fill,
        .background = if (selected) roles.accent else null,
    }, .none, null);
    return control(c, roles, .{
        .label = page.title(),
        .page_icon = page,
        .w = tokens.size.activity_item - 2,
        .h = tokens.size.activity_item,
        .selected = selected,
    });
}
pub fn divider(c: *ui.Context, roles: Roles, vertical: bool) void {
    _ = c.leaf(.{
        .width = if (vertical) .{ .px = tokens.size.border } else .fill,
        .height = if (vertical) .fill else .{ .px = tokens.size.border },
        .background = roles.border_muted,
    }, .none, null);
}
