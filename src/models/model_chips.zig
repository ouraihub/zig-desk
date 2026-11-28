//! LumaDesk editor `action` buttons: small outlined chips with a Lucide glyph, selected when on.
//! NanoUI rows do not wrap, so `Flow` breaks chips into rows by their measured width.
const ui = @import("zig_kit_design").native.ui;
const design = @import("zig_kit_design");
const Roles = design.theme.Roles;
const space = design.tokens.space;

const height = 28;
const pad = 10;
const glyph = 14;
const gap = 6;
const corner = design.tokens.radius.field;
const style: ui.TextStyle = .{ .size = 12 };

pub const Icon = enum {
    type,
    image,
    boxes,
    arrow_up_down,
    video,
    volume_2,
    mic,
    circle_question_mark,
    brain,
    wrench,
    eye,
    ear,
    copy,
    chevron_up,
    chevron_down,

    fn bytes(comptime i: Icon) []const u8 {
        return switch (i) {
            .type => @embedFile("../icons/type.svg"),
            .image => @embedFile("../icons/image.svg"),
            .boxes => @embedFile("../icons/boxes.svg"),
            .arrow_up_down => @embedFile("../icons/arrow-up-down.svg"),
            .video => @embedFile("../icons/video.svg"),
            .volume_2 => @embedFile("../icons/volume-2.svg"),
            .mic => @embedFile("../icons/mic.svg"),
            .circle_question_mark => @embedFile("../icons/circle-question-mark.svg"),
            .brain => @embedFile("../icons/brain.svg"),
            .wrench => @embedFile("../icons/wrench.svg"),
            .eye => @embedFile("../icons/eye.svg"),
            .ear => @embedFile("../icons/ear.svg"),
            .copy => @embedFile("../icons/copy.svg"),
            .chevron_up => @embedFile("../icons/chevron-up.svg"),
            .chevron_down => @embedFile("../icons/chevron-down.svg"),
        };
    }
};

pub fn draw(c: *ui.Context, i: Icon, color: ui.Color, size: f32) void {
    switch (i) {
        inline else => |tag| _ = ui.svg(c, .{
            .key = "lucide-" ++ @tagName(tag),
            .bytes = Icon.bytes(tag),
            .size = size,
            .color = color,
        }),
    }
}

pub const Chip = struct {
    /// Accessible name; the title when empty.
    label: []const u8 = "",
    icon: ?Icon = null,
    on: bool = false,
    disabled: bool = false,
    danger: bool = false,
    tooltip: []const u8 = "",
};

fn width(c: *ui.Context, title: []const u8, o: Chip) f32 {
    const icon: f32 = if (o.icon == null) 0 else glyph + @as(f32, if (title.len == 0) 0 else gap);
    return 2 * pad + icon + c.text.width(title, style);
}

/// One chip; true when activated by pointer or keyboard.
pub fn chip(c: *ui.Context, r: Roles, key: []const u8, title: []const u8, o: Chip) bool {
    ui.key(c, key);
    const box = ui.div(c).row().h(height).px(pad).gap(gap).itemsCenter().rounded(corner).control()
        .border(if (o.on) r.accent else r.border_muted);
    defer box.end();
    if (o.tooltip.len != 0) _ = box.tooltip(o.tooltip, .{});
    const hit = c.interact(box.index, .{ .focusable = !o.disabled });
    ui.access.describe(c, box.index, .{
        .label = if (o.label.len != 0) o.label else title,
        .selected = o.on,
        .enabled = !o.disabled,
        .hint = o.tooltip,
    });
    if (o.on) _ = box.bg(r.accent.alpha(0.12)) else if (hit.hovered and !o.disabled) _ = box.bg(r.control_hover);
    if (hit.focused and !o.disabled) _ = box.border(r.accent).borderW(2);
    const color = if (o.disabled) r.text_subtle else if (o.danger) r.danger else if (o.on) r.accent else r.text_default;
    if (o.icon) |i| draw(c, i, color, glyph);
    if (title.len != 0) {
        var s = style;
        s.color = color;
        ui.text(c, title, s);
    }
    if (o.disabled or !hit.clicked) return false;
    c.changed = true;
    return true;
}

/// Chips laid out left to right, starting a new row when the next one would not fit `avail`.
pub const Flow = struct {
    c: *ui.Context,
    avail: f32,
    column: ui.Div,
    row: ?ui.Div = null,
    rows: usize = 0,
    x: f32 = 0,

    pub fn begin(c: *ui.Context, key: []const u8, avail: f32) Flow {
        ui.key(c, key);
        return .{ .c = c, .avail = avail, .column = ui.div(c).column().wFull().gap(gap) };
    }

    pub fn chip(f: *Flow, r: Roles, key: []const u8, title: []const u8, o: Chip) bool {
        const w = width(f.c, title, o);
        if (f.row == null or f.x + w > f.avail) {
            if (f.row) |row| row.end();
            ui.key(f.c, f.c.print("row-{d}", .{f.rows}));
            f.row = ui.div(f.c).row().gap(gap).itemsCenter();
            f.rows += 1;
            f.x = 0;
        }
        f.x += w + gap;
        return @import("model_chips.zig").chip(f.c, r, key, title, o);
    }

    pub fn end(f: *Flow) void {
        if (f.row) |row| row.end();
        f.column.end();
    }
};

pub fn groupLabel(c: *ui.Context, r: Roles, title: []const u8) void {
    const node: u32 = @intCast(c.nodes.items.len);
    ui.text(c, title, .{ .size = 13, .weight = .semibold, .color = r.text_default });
    ui.access.describe(c, node, .{ .role = .static_text, .label = title, .header = true });
}

pub fn note(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .size = 12, .color = r.text_subtle, .wrap = true });
}

pub fn section(c: *ui.Context) ui.Div {
    return ui.div(c).column().wFull().gap(space.sm);
}
