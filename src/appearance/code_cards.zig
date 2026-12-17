//! Code theme picker and the matching palette for the reading preview.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const theme = design.theme;
const codes = design.code_themes;
const yoru = design.yoru;
const space = design.tokens.space;
const interact = @import("appearance_view.zig").interact;

fn surface(p: theme.Appearance, system_dark: bool) *const yoru.Palette {
    const preset = p.activePreset(system_dark);
    if (theme.yoruId(preset)) |id| return yoru.get(id);
    // The original Desk presets have no syntax tokens of their own.
    return yoru.get(if (preset.roles().dark) .mo else .xuan);
}

pub fn colors(p: theme.Appearance, system_dark: bool) codes.Colors {
    return codes.resolve(@backingInt(p.code_theme), surface(p, system_dark));
}

pub fn draw(
    c: *ui.Context,
    p: *theme.Appearance,
    r: theme.Roles,
    width: f32,
    system_dark: bool,
) void {
    const gap = 8;
    const grid = ui.div(c).column().wFull().gap(6);
    defer grid.end();
    const expanded = c.state(struct { open: bool = false }, "more-code-themes");
    const compact_count = 12;
    const current = @backingInt(p.code_theme);
    const more = expanded.open or current >= compact_count;
    {
        const heading = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        defer heading.end();
        @import("appearance_view.zig").title(c, r, 3, "代码主题", "让代码块更具表现力", width - 100);
        if (current < compact_count) {
            const part = ui.div(c).px(5).h(21).center().rounded(5).control();
            defer part.end();
            const name = if (more) "收起" else "更多主题";
            const hit = interact(c, part, .button, name, more, r.accent);
            if (hit.clicked) expanded.open = !expanded.open;
            ui.text(c, name, .{ .size = 11, .color = r.text_muted });
        }
    }
    const palette = surface(p.*, system_dark);
    const cols = @min(6, @max(1, @as(usize, @intFromFloat((width + gap) / 130))));
    const card_width = @floor((width + gap) / @as(f32, @floatFromInt(cols))) - gap;
    const count: usize = if (more) codes.all.len + 1 else compact_count;
    var first: usize = 0;
    while (first < count) : (first += cols) {
        const row = ui.div(c).row().wFull().gap(gap);
        defer row.end();
        for (first..@min(first + cols, count)) |i| {
            const id: codes.Id = @fromBackingInt(@intCast(i));
            const name = if (i == 0) "跟随主题" else codes.all[i - 1].name;
            const dark_only = i != 0 and codes.all[i - 1].light == null;
            const selected = id == p.code_theme;
            ui.key(c, codes.idFor(i));
            const card = ui.div(c).column().w(card_width).gap(space.xxs).rounded(10).control();
            defer card.end();
            const hit = interact(c, card, .button, name, selected, r.accent);
            if (hit.clicked) p.code_theme = id;
            {
                const ink = codes.resolve(i, palette);
                const preview = ui.div(c).row().wFull().h(62).pl(8).pr(4).pt(4).rounded(7)
                    .bg(ink.bg).border(if (selected) r.accent else if (hit.hovered)
                    r.border_strong
                else
                    r.border_muted);
                defer preview.end();
                if (selected) _ = preview.borderW(2);
                sample(c, &ink);
                if (selected) {
                    const disk = ui.div(c).absolute().offset(card_width - 20, 2).size(18, 18)
                        .center().roundedFull().circular().bg(r.accent);
                    defer disk.end();
                    ui.icon(c, "checkmark", .{
                        .size = 12,
                        .weight = .bold,
                        .color = theme.onAccent(r.accent),
                    });
                }
            }
            const label = ui.div(c).row().itemsCenter().wFull().px(2).gap(space.xxs).clip();
            defer label.end();
            ui.text(c, name, .{
                .size = 11,
                .line_height = 15,
                .color = if (selected) r.accent else r.text_default,
            });
            if (dark_only) ui.icon(c, "moon", .{ .size = 12, .color = r.text_muted });
        }
    }
}

fn sample(c: *ui.Context, ink: *const codes.Colors) void {
    const lines = ui.div(c).column().grow().minW(0).pt(2).clip();
    defer lines.end();
    var style: ui.TextStyle = .{ .mono = true, .size = 9, .line_height = 13, .color = ink.punct };
    ui.richText(c, "class Brush(Tool):", &.{
        .{ .start = 0, .end = 5, .color = ink.keyword },
        .{ .start = 6, .end = 11, .color = ink.className },
        .{ .start = 12, .end = 16, .color = ink.typ },
    }, style);
    style.color = ink.comment;
    ui.text(c, "  # ink on paper", style);
    style.color = ink.punct;
    ui.richText(c, "  def draw(n=42):", &.{
        .{ .start = 2, .end = 5, .color = ink.keyword },
        .{ .start = 6, .end = 10, .color = ink.func },
        .{ .start = 11, .end = 12, .color = ink.params },
        .{ .start = 12, .end = 13, .color = ink.fg },
        .{ .start = 13, .end = 15, .color = ink.number },
    }, style);
    style.color = ink.fg;
    ui.richText(c, "    return \"墨\" * n", &.{
        .{ .start = 4, .end = 10, .color = ink.keyword },
        .{ .start = 11, .end = 16, .color = ink.string },
        .{ .start = 19, .end = 20, .color = ink.variable },
    }, style);
}

test "follow uses the active surface or matching light and dark syntax defaults" {
    const expect = std.testing.expectEqual;
    try expect(yoru.get(.xuan).code_block_bg, colors(.{ .preset = .light }, true).bg);
    try expect(yoru.get(.mo).syn_keyword, colors(.{ .preset = .minimal_dark }, false).keyword);
    const pair = theme.Appearance{
        .follow_system = true,
        .system_light = .yoru_lilac,
        .system_dark = .yoru_sea,
    };
    try expect(yoru.get(.lilac).syn_function, colors(pair, false).func);
    try expect(yoru.get(.sea).code_block_bg, colors(pair, true).bg);
}

test "named themes switch variants with the UI and dark-only themes stay dark" {
    var p = theme.Appearance{ .follow_system = true, .code_theme = .github };
    try std.testing.expectEqual(ui.Color.hex(0xf6f8fa), colors(p, false).bg);
    try std.testing.expectEqual(ui.Color.hex(0x161b22), colors(p, true).bg);
    for ([_]codes.Id{ .nord, .dracula, .monokai }) |id| {
        p.code_theme = id;
        try std.testing.expectEqual(codes.all[@backingInt(id) - 1].dark, colors(p, false));
    }
}
