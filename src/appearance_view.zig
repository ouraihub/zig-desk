//! Native equivalent of LumaKit's appearance cards, swatches and settings rows.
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

const card_width = 112;
const preview_height = 42;
const swatch_size = 40;
const dot_size = 24;
const corner = tokens.radius.card;
const presets = [_]struct { value: Preset, label: []const u8 }{
    .{ .value = .dark, .label = "深色" },
    .{ .value = .light, .label = "浅色" },
    .{ .value = .minimal_dark, .label = "极简深色" },
    .{ .value = .minimal_light, .label = "极简浅色" },
    .{ .value = .high_contrast_dark, .label = "高对比度深色" },
    .{ .value = .high_contrast_light, .label = "高对比度浅色" },
    .{ .value = .warm_dark, .label = "暖纸深色" },
    .{ .value = .warm_light, .label = "暖纸浅色" },
    .{ .value = .yoru_xuan, .label = "Yoru 宣纸" },
    .{ .value = .yoru_snow, .label = "Yoru 素雪" },
    .{ .value = .yoru_mist, .label = "Yoru 青岚" },
    .{ .value = .yoru_lilac, .label = "Yoru 丁香" },
    .{ .value = .yoru_rouge, .label = "Yoru 胭脂" },
    .{ .value = .yoru_celadon, .label = "Yoru 豆青" },
    .{ .value = .yoru_letter, .label = "Yoru 素笺" },
    .{ .value = .yoru_mo, .label = "Yoru 墨夜" },
    .{ .value = .yoru_sea, .label = "Yoru 沧海" },
    .{ .value = .yoru_rime, .label = "Yoru 雾凇" },
    .{ .value = .yoru_dusk, .label = "Yoru 暮山" },
    .{ .value = .yoru_pine, .label = "Yoru 松烟" },
    .{ .value = .yoru_lacquer, .label = "Yoru 玄漆" },
    .{ .value = .yoru_lamplight, .label = "Yoru 灯下" },
};

pub fn draw(
    c: *ui.Context,
    p: *Appearance,
    r: Roles,
    width: f32,
    system_dark: bool,
    saves: bool,
) void {
    design.pageHeading(c, r, "外观", if (saves)
        "选择后立即保存，应用于整个工作区。"
    else
        "主题预览不会保存。");
    {
        const group = ui.div(c).column().wFull();
        defer group.end();
        caption(c, r, "主题");
        themeCards(c, p, r, width, system_dark);
        {
            const row = settingRow(c, r, "跟随系统", if (p.follow_system)
                "浅色与深色各选一个主题，随系统外观切换。"
            else
                "开启后按系统浅色 / 深色外观切换主题。");
            defer row.end();
            if (systemSwitch(c, r, p.follow_system)) setFollow(p, system_dark);
        }
        rule(c, r);
    }
    {
        const group = ui.div(c).column().wFull();
        defer group.end();
        caption(c, r, "强调色");
        const note = ui.div(c).pt(space.xxs);
        ui.text(c, "主题默认使用所选主题自带的强调色。", .{
            .size = 12,
            .line_height = 15,
            .color = r.text_muted,
            .wrap = true,
        });
        note.end();
        accents(c, p, r, width);
    }
    {
        const group = ui.div(c).column().wFull();
        defer group.end();
        caption(c, r, "密度");
        {
            const row = settingRow(c, r, "界面密度", "紧凑同时缩小全部字号。");
            defer row.end();
            density(c, p, r);
        }
        {
            const language_group = ui.div(c).column().wFull();
            defer language_group.end();
            caption(c, r, "语言 / Language");
            const row = ui.div(c).row().gap(space.xs).py(space.sm);
            defer row.end();
            for ([_]struct { value: design.locale.Locale, label: []const u8 }{
                .{ .value = .zh_cn, .label = "中文" },
                .{ .value = .en_us, .label = "English" },
            }) |item| {
                const part = ui.div(c).px(space.sm).py(space.xxs).rounded(tokens.radius.field).control();
                defer part.end();
                const hit = interact(c, part, .button, item.label, p.locale == item.value, r.accent);
                if (p.locale == item.value or hit.hovered) _ = part.bg(r.control_hover);
                ui.text(c, item.label, .{ .size = 12, .color = r.text_default });
                if (hit.clicked) p.locale = item.value;
            }
        }
        rule(c, r);
    }
}

fn previewRoles(preset: Preset) Roles {
    if (theme.yoruId(preset)) |id| return yoru.get(id).roles();
    return preset.roles();
}

fn columns(width: f32, item: f32, count: usize) usize {
    const fits = @floor((width + space.xs) / (item + space.xs));
    return @intFromFloat(@max(1, @min(@as(f32, @floatFromInt(count)), fits)));
}

test "follow-system cards distinguish the active theme from the saved pair" {
    const appearance = Appearance{ .follow_system = true, .system_light = .yoru_xuan, .system_dark = .yoru_mo };
    try std.testing.expect(cardState(appearance, .yoru_xuan, true).assigned);
    try std.testing.expect(!cardState(appearance, .yoru_xuan, true).selected);
    try std.testing.expect(cardState(appearance, .yoru_mo, true).selected);
    try std.testing.expect(cardState(appearance, .yoru_mo, false).assigned);
    try std.testing.expect(!cardState(appearance, .yoru_mo, false).selected);
    try std.testing.expect(cardState(appearance, .yoru_xuan, false).selected);
    try std.testing.expect(cardState(.{ .preset = .yoru_lilac }, .yoru_lilac, true).selected);
    try std.testing.expect(!cardState(.{ .preset = .yoru_lilac }, .yoru_xuan, true).selected);
}

const CardState = struct { assigned: bool, selected: bool };

fn cardState(p: Appearance, preset: Preset, system_dark: bool) CardState {
    const palette = previewRoles(preset);
    const assigned = if (p.follow_system)
        preset == (if (palette.dark) p.system_dark else p.system_light)
    else
        preset == p.preset;
    return .{ .assigned = assigned, .selected = assigned and (!p.follow_system or palette.dark == system_dark) };
}
fn themeCards(c: *ui.Context, p: *Appearance, r: Roles, width: f32, system_dark: bool) void {
    const grid = ui.div(c).column().wFull().gap(space.xs).py(space.sm);
    defer grid.end();
    const cols = columns(width, card_width, presets.len);
    var first: usize = 0;
    while (first < presets.len) : (first += cols) {
        const row = ui.div(c).row().gap(space.xs);
        defer row.end();
        for (presets[first..@min(first + cols, presets.len)]) |item| {
            const palette = previewRoles(item.value);
            const state = cardState(p.*, item.value, system_dark);
            const assigned = state.assigned;
            const selected = state.selected;
            const card = ui.div(c).column().w(@min(card_width, width)).p(1).rounded(corner)
                .border(if (selected) r.accent else r.border_muted).control();
            defer card.end();
            const it = interact(c, card, .button, item.label, selected, r.accent);
            if (it.hovered) _ = card.bg(r.control_bg);
            {
                const preview = ui.div(c).row().wFull().h(preview_height - 1).px(space.xs - 1)
                    .gap(space.xxs).itemsCenter().rounded(corner - 1).bg(palette.workspace_bg);
                defer preview.end();
                box(c, space.sm, space.sm, space.sm / 2, palette.accent);
                const line = ui.div(c).grow().h(space.xxs).rounded(2).bg(palette.text_muted);
                line.end();
            }
            _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = palette.border_muted }, .none, null);
            const label = ui.div(c).row().wFull().h(27).px(space.xs).itemsCenter().gap(space.xxs);
            defer label.end();
            ui.text(c, item.label, .{ .size = 12, .color = if (assigned) r.text_default else r.text_muted });
            if (selected) {
                ui.spacer(c);
                if (p.follow_system) ui.text(c, if (palette.dark) "深" else "浅", .{ .size = 10, .color = r.text_subtle });
                ui.icon(c, "checkmark", .{ .size = 12, .color = r.accent });
            } else if (assigned and p.follow_system) {
                ui.spacer(c);
                ui.text(c, if (palette.dark) "深" else "浅", .{ .size = 10, .color = r.text_subtle });
            }
            if (it.clicked) {
                if (p.follow_system) {
                    if (palette.dark) {
                        p.system_dark = item.value;
                        if (previewRoles(p.system_light).dark) p.system_light = .yoru_xuan;
                    } else {
                        p.system_light = item.value;
                        if (!previewRoles(p.system_dark).dark) p.system_dark = .yoru_mo;
                    }
                }
                p.preset = item.value;
            }
        }
    }
}

fn setFollow(p: *Appearance, system_dark: bool) void {
    if (p.follow_system) {
        p.preset = p.activePreset(system_dark);
    } else {
        const pair: [2]Preset = if (theme.yoruId(p.preset) != null) blk: {
            const palette = previewRoles(p.preset);
            break :blk if (palette.dark) .{ .yoru_xuan, p.preset } else .{ p.preset, .yoru_mo };
        } else switch (p.preset) {
            .light, .dark => .{ .light, .dark },
            .minimal_light, .minimal_dark => .{ .minimal_light, .minimal_dark },
            .high_contrast_light, .high_contrast_dark => .{ .high_contrast_light, .high_contrast_dark },
            .warm_light, .warm_dark => .{ .warm_light, .warm_dark },
            else => unreachable,
        };
        p.system_light = pair[0];
        p.system_dark = pair[1];
    }
    p.follow_system = !p.follow_system;
}

fn systemSwitch(c: *ui.Context, r: Roles, on: bool) bool {
    const track = ui.div(c).row().size(36, 20).px(2).itemsCenter().roundedFull().circular()
        .bg(if (on) r.accent else r.border_strong).control();
    defer track.end();
    if (on) _ = track.justifyEnd();
    const it = interact(c, track, .switch_toggle, "跟随系统", on, r.accent);
    box(c, 16, 16, 8, if (on) r.primary_text else r.text_default);
    return it.clicked;
}

fn accents(c: *ui.Context, p: *Appearance, r: Roles, width: f32) void {
    const grid = ui.div(c).column().wFull().gap(space.xs).py(space.sm);
    defer grid.end();
    const colors = theme.accent_presets;
    const custom = if (p.accent) |value| theme.accentPreset(value) == null else false;
    const count = colors.len + 1 + @as(usize, @intFromBool(custom));
    const cols = columns(width, swatch_size, count);
    var first: usize = 0;
    while (first < count) : (first += cols) {
        const row = ui.div(c).row().gap(space.xs);
        defer row.end();
        for (first..@min(first + cols, count)) |i| {
            const value = if (i == 0) null else if (i <= colors.len) colors[i - 1].light else p.accent;
            const name = if (i == 0) "主题默认" else if (i <= colors.len) colors[i - 1].label else "自定义色";
            const fill = if (value) |hex| theme.accentColor(hex, r.dark) else r.accent;
            const selected = p.accent == value;
            const swatch = ui.div(c).size(swatch_size, swatch_size).center().roundedFull()
                .circular().control();
            defer swatch.end();
            if (selected) _ = swatch.border(r.text_default).borderW(2);
            const it = interact(c, swatch, .button, name, selected, r.accent);
            if (it.hovered) _ = swatch.bg(r.control_bg);
            if (it.hovered or it.focused) ui.tooltip(c, swatch.index, name, .{});
            const dot = ui.div(c).size(dot_size, dot_size).center().roundedFull().circular().bg(fill);
            defer dot.end();
            if (value == null) _ = dot.border(r.border_strong);
            if (selected) ui.icon(c, "checkmark", .{ .size = 13, .color = theme.onAccent(fill) });
            if (it.clicked) p.accent = value;
        }
    }
}

fn density(c: *ui.Context, p: *Appearance, r: Roles) void {
    const segment = ui.div(c).row().h(24).p(2).gap(2).rounded(4).bg(r.control_bg);
    defer segment.end();
    for ([_]theme.Density{ .comfortable, .compact }, [_][]const u8{ "舒适", "紧凑" }) |value, label| {
        const selected = p.density == value;
        const part = ui.div(c).size(38, 20).center().rounded(2).control();
        defer part.end();
        const it = interact(c, part, .button, label, selected, r.accent);
        if (selected or it.hovered) _ = part.bg(r.control_hover);
        ui.text(c, label, .{ .size = 12, .color = r.text_default });
        if (it.clicked) p.density = value;
    }
}

fn settingRow(c: *ui.Context, r: Roles, title: []const u8, note: []const u8) ui.Div {
    const row = ui.div(c).row().wFull().py(space.sm).gap(space.md).itemsCenter();
    const labels = ui.div(c).column().grow().gap(2);
    ui.text(c, title, .{ .size = 14, .line_height = 18, .color = r.text_default, .wrap = true });
    ui.text(c, note, .{ .size = 12, .line_height = 15, .color = r.text_subtle, .wrap = true });
    labels.end();
    return row;
}

fn caption(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .size = 12, .line_height = 17, .color = r.text_subtle });
}

fn rule(c: *ui.Context, r: Roles) void {
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = r.border_muted }, .none, null);
}

fn box(c: *ui.Context, w: f32, h: f32, radius: f32, color: ui.Color) void {
    const shape = ui.div(c).size(w, h).rounded(radius).circular().bg(color);
    shape.end();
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
