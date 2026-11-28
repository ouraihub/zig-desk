//! Shared settings-page density and small presentation helpers.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Roles = design.theme.Roles;
const space = design.tokens.space;

pub const field_height = design.tokens.control.field_height;
pub const field_gap: f32 = 6;
pub const field_radius = design.tokens.radius.field;
pub const card_radius = design.tokens.radius.card;
pub const card_padding = space.sm;
pub const section_gap = space.md;
pub const toolbar_wrap = design.tokens.breakpoint.toolbar_wrap;
pub const provider_wide = design.tokens.breakpoint.settings_wide;

pub fn heading(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .size = 14, .weight = .semibold, .wrap = true, .color = r.text_default });
}

pub fn note(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .size = 12, .wrap = true, .color = r.text_muted });
}

pub fn surface(c: *ui.Context, r: Roles) ui.Div {
    return ui.div(c).wFull().h(field_height).px(space.xs).justifyCenter()
        .rounded(field_radius).bg(r.workspace_bg).border(r.border_muted);
}
