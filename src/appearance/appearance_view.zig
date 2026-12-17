//! Appearance settings. The launcher owns the persisted selection and save failures.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const theme = design.theme;
const tokens = design.tokens;
const space = tokens.space;
const Roles = theme.Roles;
const Appearance = theme.Appearance;
const Preset = theme.Preset;
const yoru = design.yoru;
const styles = @import("custom_styles.zig");
const controls = @import("../settings_controls.zig");
const inset = 10;
const gap = 8;
const reading = @import("reading_options.zig");

const classic = [_]struct { value: Preset, label: []const u8 }{
    .{ .value = .dark, .label = "深色" },
    .{ .value = .light, .label = "浅色" },
    .{ .value = .minimal_dark, .label = "极简深色" },
    .{ .value = .minimal_light, .label = "极简浅色" },
    .{ .value = .high_contrast_dark, .label = "高对比度深色" },
    .{ .value = .high_contrast_light, .label = "高对比度浅色" },
    .{ .value = .warm_dark, .label = "暖纸深色" },
    .{ .value = .warm_light, .label = "暖纸浅色" },
};

pub fn draw(
    c: *ui.Context,
    p: *Appearance,
    r: Roles,
    width: f32,
    system_dark: bool,
    saves: bool,
    css: *styles.State,
) void {
    const inner = width - 2 * inset;
    const violet = yoru.get(if (r.dark) .dusk else .lilac);
    var skin = r;
    if (p.accent == null and p.styles.accent == null)
        skin.accent = if (r.dark) violet.syn_type else violet.accent;
    const area = ui.div(c).column().wFull().gap(gap)
        .bg(r.workspace_bg.mix(skin.accent, 0.065)).gradient(r.workspace_bg);
    defer area.end();
    for ([_]bool{ false, true }) |dark| {
        const group = panel(c, skin, width);
        defer group.end();
        if (dark) {
            title(c, skin, 2, "深色主题", "为你提供沉浸式的暗色方案", inner);
        } else {
            const header = ui.div(c).wFull().gap(4);
            defer header.end();
            if (inner < 430) _ = header.column() else _ = header.row().itemsCenter().justifyBetween();
            title(c, skin, 1, "主题", "选择你喜欢的整体风格", inner);
            modeRow(c, p, skin, system_dark);
        }
        grid(c, p, skin, inner, system_dark, dark);
    }
    {
        const group = panel(c, skin, width);
        defer group.end();
        @import("code_cards.zig").draw(c, p, skin, inner, system_dark);
    }
    {
        const wide = width >= 790;
        const split = width >= 500;
        const text_width = if (wide) @floor(width * 0.29) else if (split) @floor((width - gap) / 2) else width;
        const window_width = if (wide) @floor(width * 0.27) else text_width;
        const css_width = if (wide) width - text_width - window_width - gap * 2 else width;
        const panels = ui.div(c).row().wFull().itemsStretch().gap(gap).wrapRows(gap);
        defer panels.end();
        reading.draw(c, p, skin, text_width, window_width);
        const group = panel(c, skin, css_width);
        defer group.end();
        css.editor(c, p, skin, css_width - inset * 2);
    }
    reading.details(c, p, skin, width);
    reading.preview(c, p.*, r, width, system_dark);
    {
        const group = panel(c, skin, width);
        defer group.end();
        caption(c, r, "Zig Desk 经典主题");
        grid(c, p, skin, inner, system_dark, null);
        ui.divider(c);
        css.folderRow(c, r, saves, inner);
    }
    {
        const group = panel(c, skin, width);
        defer group.end();
        ui.text(c, "强调色", .{ .size = 13, .color = r.text_default });
        controls.note(c, r, if (p.styles.accent != null)
            "自定义 CSS 正在覆盖强调色。选择下方颜色可移除此覆盖。"
        else
            "第一项使用当前主题的默认强调色。");
        accents(c, p, r, inner, system_dark);
        ui.divider(c);
        choiceRow(c, r, "语言 / Language", &p.locale, &.{ "中文", "English" });
        ui.divider(c);
        choiceRow(c, r, "界面密度", &p.density, &.{ "紧凑", "舒适" });
    }
    if (!saves) controls.note(c, r, "当前为预览，设置不会保存。");
}

pub fn panel(c: *ui.Context, r: Roles, width: f32) ui.Div {
    return ui.div(c).column().w(width).p(inset).gap(6).rounded(11)
        .bg(r.workspace_bg.mix(r.accent, 0.022)).border(r.border_muted.mix(r.accent, 0.08))
        .shadow(.{ .color = r.accent.alpha(0.06), .blur = 6, .y = 2 });
}

pub fn title(c: *ui.Context, r: Roles, n: u8, name: []const u8, hint: []const u8, width: f32) void {
    const row = ui.div(c).row().gap(7).h(21).itemsCenter();
    defer row.end();
    {
        const disk = ui.div(c).size(16, 16).center().roundedFull().circular().bg(r.accent);
        defer disk.end();
        ui.text(c, c.print("{d}", .{n}), .{ .size = 10, .weight = .bold, .color = theme.onAccent(r.accent) });
    }
    ui.text(c, name, .{ .size = 13, .weight = .semibold, .color = r.text_default });
    if (width >= 192) ui.text(c, hint, .{ .size = 11, .color = r.text_muted });
}

fn caption(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .size = 12, .weight = .semibold, .color = r.text_muted });
}

fn choiceRow(c: *ui.Context, r: Roles, name: []const u8, value: anytype, labels: []const []const u8) void {
    const row = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    defer row.end();
    ui.text(c, name, .{ .size = 13, .color = r.text_default });
    const segment = ui.div(c).row().p(2).gap(2).rounded(7).bg(r.workspace_bg);
    defer segment.end();
    for (labels, 0..) |label, i| {
        const chosen = @backingInt(value.*) == i;
        const part = ui.div(c).px(space.xs).py(space.xxs).rounded(6).control();
        defer part.end();
        const hit = interact(c, part, .button, label, chosen, r.accent);
        if (chosen or hit.hovered) _ = part.bg(r.control_hover);
        ui.text(c, label, .{ .size = 12, .color = r.text_default });
        if (hit.clicked) value.* = @fromBackingInt(@intCast(i));
    }
}

const Mode = enum { auto, light, dark };

fn modeRow(c: *ui.Context, p: *Appearance, r: Roles, system_dark: bool) void {
    const segment = ui.div(c).row().itemsCenter().rounded(8).p(2).bg(r.accent.alpha(0.07));
    defer segment.end();
    const mode: Mode = if (p.follow_system) .auto else if (p.preset.roles().dark) .dark else .light;
    for ([_]Mode{ .light, .dark, .auto }, [_][]const u8{ "浅色主题", "深色主题", "跟随系统" }) |m, label| {
        ui.key(c, @tagName(m));
        const part = ui.div(c).size(62, 22).center().rounded(6).control();
        defer part.end();
        const hit = interact(c, part, .radio_button, label, m == mode, r.accent);
        if (mode == m) {
            _ = part.bg(r.workspace_bg).border(r.border_muted).shadowSm();
        } else if (hit.hovered) _ = part.bg(r.control_hover);
        ui.text(c, label, .{ .size = 11, .weight = .medium, .color = if (mode == m) r.accent else r.text_default });
        if (hit.clicked and m != mode) setMode(p, m);
        if (m == .auto and (hit.hovered or hit.focused)) ui.tooltip(c, part.index, if (system_dark)
            "系统当前为深色，浅色选择将在系统变浅时生效。"
        else
            "系统当前为浅色，深色选择将在系统变暗时生效。", .{});
    }
}

fn select(p: *Appearance, preset: Preset) void {
    if (preset.roles().dark) p.system_dark = preset else p.system_light = preset;
    if (!p.follow_system) p.preset = preset;
}

fn setMode(p: *Appearance, mode: Mode) void {
    // A legacy fixed selection may predate the two remembered slots.
    if (!p.follow_system) select(p, p.preset);
    p.follow_system = mode == .auto;
    if (!p.follow_system) p.preset = if (mode == .dark) p.system_dark else p.system_light;
}

fn grid(c: *ui.Context, p: *Appearance, r: Roles, width: f32, system_dark: bool, dark: ?bool) void {
    const max_cols: usize = if (dark != null) 7 else 8;
    const cols = @min(max_cols, @max(1, @as(usize, @intFromFloat((width + gap) / 108))));
    const w = @floor((width + gap) / @as(f32, @floatFromInt(cols))) - gap;
    const row = ui.div(c).row().wFull().gap(gap).wrapRows(6);
    defer row.end();
    const active = p.activePreset(system_dark);
    if (dark) |is_dark| {
        inline for (@typeInfo(Preset).@"enum".field_names) |name| {
            const preset = @field(Preset, name);
            if (comptime theme.yoruId(preset)) |id| {
                const pal = yoru.get(id);
                const label = comptime "Yoru " ++ yoru.get(id).zh;
                if (pal.dark == is_dark and card(c, p.*, r, w, active, preset, label, pal))
                    select(p, preset);
            }
        }
    } else for (classic) |item| {
        if (card(c, p.*, r, w, active, item.value, item.label, null)) select(p, item.value);
    }
}

fn card(
    c: *ui.Context,
    p: Appearance,
    r: Roles,
    width: f32,
    active: Preset,
    preset: Preset,
    label: []const u8,
    pal: ?*const yoru.Palette,
) bool {
    const selected = preset == active;
    const paired = p.follow_system and !selected and
        (preset == p.system_light or preset == p.system_dark);
    ui.key(c, @tagName(preset));
    const tile = ui.div(c).column().w(width).gap(3).rounded(7).control();
    defer tile.end();
    const it = interact(c, tile, .button, label, selected, r.accent);
    // Keep the focus ring distinct from the active theme indication.
    if (it.focused) _ = tile.border(r.border_strong).borderW(1);
    {
        const height: f32 = if (preset.roles().dark) 52 else 64;
        const sample = ui.div(c).size(width, height).rounded(8).clip().bg(preset.roles().workspace_bg)
            .border(if (selected) r.accent else if (it.hovered) r.border_strong else r.border_muted);
        defer sample.end();
        if (selected) _ = sample.borderW(2).shadowSm();
        const cv = ui.canvas(c, .{ .width = .{ .px = width }, .height = .{ .px = height } });
        miniature(cv, preset.roles(), pal, width, height);
        if (selected) {
            const marker = ui.div(c).absolute().offset(width - 20, 2).size(18, 18).center()
                .roundedFull().circular().bg(r.accent);
            defer marker.end();
            ui.icon(c, "checkmark", .{ .size = 12, .weight = .bold, .color = theme.onAccent(r.accent) });
        }
    }
    const line = ui.div(c).row().wFull().itemsCenter().gap(4).px(2).h(17).clip();
    defer line.end();
    ui.text(c, if (pal) |v| v.zh else label, .{
        .size = 12,
        .weight = .semibold,
        .color = if (selected) r.accent else r.text_default,
    });
    if (paired) {
        ui.text(c, "自动备用", .{ .size = 11, .color = r.text_muted });
    } else if (pal) |v| ui.text(c, v.name, .{ .size = 11, .color = r.text_muted });
    return it.clicked;
}

fn miniature(cv: *ui.Canvas, r: Roles, pal: ?*const yoru.Palette, width: f32, height: f32) void {
    const side = @round(width * 0.26);
    const left = side + 9;
    const line = width - left - 11;
    const faint = r.text_muted.alpha(0.38);
    const unit = height / 8;
    cv.rect(.{ .x = 2, .y = 2, .w = side - 2, .h = height - 4 }, r.header_bg, 4);
    for ([_]f32{ 0.8, 1, 0.7, 0.9 }, 0..) |frac, i| {
        const y = (1.6 + @as(f32, @floatFromInt(i))) * unit;
        cv.rect(.{ .x = 8, .y = y, .w = (side - 14) * frac, .h = 3 }, if (i == 0) r.accent else faint, 2);
    }
    cv.rect(.{ .x = left, .y = unit * 1.6, .w = line * 0.53, .h = 4 }, r.text_default, 2);
    cv.rect(.{ .x = left, .y = unit * 2.8, .w = line, .h = 3 }, faint, 2);
    cv.rect(.{ .x = left, .y = unit * 3.9, .w = line * 0.48, .h = 3 }, faint, 2);
    cv.rect(.{ .x = left + line * 0.52, .y = unit * 3.9, .w = line * 0.3, .h = 3 }, r.accent, 2);
    const colors = if (pal) |v| [3]ui.Color{ v.syn_keyword, v.syn_function, v.syn_string } else [3]ui.Color{ r.danger, r.accent, r.success };
    for (colors, 0..) |color, i| cv.rect(.{
        .x = left + 2 + line * 0.28 * @as(f32, @floatFromInt(i)),
        .y = unit * 5.3,
        .w = line * 0.23,
        .h = 3,
    }, color, 2);
}

fn accents(c: *ui.Context, p: *Appearance, r: Roles, width: f32, system_dark: bool) void {
    const colors = theme.accent_presets;
    const custom = if (p.accent) |v| theme.accentPreset(v) == null else false;
    const row = ui.div(c).row().w(width).gap(space.xs).wrapRows(space.xs);
    defer row.end();
    for (0..colors.len + 1 + @as(usize, @intFromBool(custom))) |i| {
        const item = if (i > 0 and i <= colors.len) colors[i - 1] else null;
        const value = if (item) |v| v.light else if (i == 0) null else p.accent;
        const name = if (item) |v| v.label else if (i == 0) "主题默认" else "自定义色";
        const fill = if (value) |hex| theme.accentColor(hex, r.dark) else p.activePreset(system_dark).roles().accent;
        const selected = p.styles.accent == null and p.accent == value;
        ui.key(c, name);
        const swatch = ui.div(c).size(34, 34).center().roundedFull().circular().control();
        defer swatch.end();
        if (selected) _ = swatch.border(r.text_default).borderW(2);
        const it = interact(c, swatch, .button, name, selected, r.accent);
        if (it.hovered or it.focused) ui.tooltip(c, swatch.index, name, .{});
        const dot = ui.div(c).size(24, 24).center().roundedFull().circular().bg(fill);
        defer dot.end();
        if (selected) ui.icon(c, "checkmark", .{ .size = 13, .color = theme.onAccent(fill) });
        if (it.clicked) {
            p.styles.accent = null;
            p.accent = value;
        }
    }
}

pub fn interact(
    c: *ui.Context,
    control: ui.Div,
    role: ui.access.Role,
    label: []const u8,
    selected: bool,
    focus: ui.Color,
) ui.Interaction {
    const it = c.interact(control.index, .{ .focusable = true });
    ui.access.describe(c, control.index, .{ .role = role, .label = label, .selected = selected });
    if (it.focused) _ = control.border(focus).borderW(2);
    if (it.clicked) c.changed = true;
    return it;
}

test "manual choice switches immediately and automatic mode remembers both variants" {
    var p: Appearance = .{};
    select(&p, .yoru_sea);
    try std.testing.expect(p.roles(false).dark);
    setMode(&p, .auto);
    select(&p, .yoru_celadon);
    try std.testing.expectEqual(.yoru_sea, p.activePreset(true));
    try std.testing.expectEqual(.yoru_celadon, p.activePreset(false));
    setMode(&p, .dark);
    try std.testing.expectEqual(.yoru_sea, p.activePreset(false));
    setMode(&p, .light);
    try std.testing.expectEqual(.yoru_celadon, p.activePreset(true));
}
