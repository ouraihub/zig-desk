//! Reading and window preferences with a live note preview.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const theme = design.theme;
const code_cards = @import("code_cards.zig");
const view = @import("appearance_view.zig");
const Appearance = theme.Appearance;
const Roles = theme.Roles;
const Reading = theme.Reading;
const BodyFont = @FieldType(Reading, "body_font");
const CodeFont = @FieldType(Reading, "code_font");
const interact = view.interact;

pub fn draw(c: *ui.Context, p: *Appearance, r: Roles, text_width: f32, window_width: f32) void {
    const opts = &p.reading;
    {
        const box = view.panel(c, r, text_width);
        defer box.end();
        _ = box.gap(3);
        view.title(c, r, 4, "文字设置", "调整字体与排版", text_width - 20);
        number(c, r, "字体大小", &opts.size, 12, 32, 1, "px");
        number(c, r, "行高", &opts.line_height, 120, 240, 5, "em");
        choice(c, r, "正文字体", &opts.body_font, &.{ "跟随主题", "无衬线", "衬线", "楷体" });
        choice(c, r, "代码字体", &opts.code_font, &.{ "跟随主题", "Consolas", "Cascadia", "JetBrains Mono" });
        toggle(c, r, "行号显示", &opts.line_numbers);
        choice(c, r, "标签页动画", &opts.animation, &.{ "渐入效果", "无动画" });
    }
    {
        const box = view.panel(c, r, window_width);
        defer box.end();
        _ = box.gap(3);
        view.title(c, r, 5, "窗口设置", "自定义窗口行为", window_width - 20);
        toggle(c, r, "窗口状态栏", &opts.status);
        toggle(c, r, "显示工具栏", &opts.toolbar);
        toggle(c, r, "悬浮大纲", &opts.outline);
        ui.text(c, "移至预览右侧刻度，展开大纲。", .{ .size = 11, .color = r.text_muted, .wrap = true });
        choice(c, r, "状态栏", &opts.status_position, &.{ "底部状态栏", "顶部状态栏" });
        choice(c, r, "标签页", &opts.tabs, &.{ "顶部横排", "侧边栏" });
    }
}

pub fn details(c: *ui.Context, p: *Appearance, r: Roles, width: f32) void {
    const options = ui.div(c).row().wFull().wrapRows(6).gap(24);
    defer options.end();
    const slot = if (width >= 500) (width - 24) / 2 else width;
    {
        const item = ui.div(c).column().w(slot);
        defer item.end();
        number(c, r, "正文宽度", &p.reading.width, 400, 1200, 20, "px");
    }
    {
        const item = ui.div(c).column().w(slot);
        defer item.end();
        toggle(c, r, "标题自动编号", &p.reading.numbering);
    }
}

fn row(c: *ui.Context, r: Roles, title: []const u8) ui.Div {
    ui.key(c, title);
    const line = ui.div(c).row().wFull().h(25).gap(4).itemsCenter().justifyBetween();
    ui.text(c, title, .{ .size = 12, .color = r.text_default });
    return line;
}

fn number(
    c: *ui.Context,
    r: Roles,
    title: []const u8,
    value: anytype,
    min: u16,
    max: u16,
    step: u16,
    unit: []const u8,
) void {
    const line = row(c, r, title);
    defer line.end();
    const group = ui.div(c).row().itemsCenter().gap(4);
    defer group.end();
    {
        const box = ui.div(c).row().itemsCenter().rounded(6).border(r.border_muted).bg(r.workspace_bg);
        defer box.end();
        const n: u16 = value.*;
        if (stepButton(c, r, title, false)) value.* = @intCast(@max(min, n -| step));
        {
            const center = ui.div(c).size(54, 23).center();
            defer center.end();
            const shown = if (unit[0] == 'e') c.print("{d:.2}", .{@as(f32, @floatFromInt(n)) / 100}) else c.print("{d}", .{n});
            ui.text(c, shown, .{ .size = 12, .tabular = true, .color = r.text_default });
        }
        if (stepButton(c, r, title, true)) value.* = @intCast(@min(max, n +| step));
    }
    ui.text(c, unit, .{ .size = 11, .color = r.text_muted });
}

fn stepButton(c: *ui.Context, r: Roles, title: []const u8, up: bool) bool {
    const name = c.print("{s}{s}", .{ if (up) "增大" else "减小", title });
    ui.key(c, name);
    const part = ui.div(c).size(23, 23).center().rounded(6).control();
    defer part.end();
    const it = interact(c, part, .button, name, false, r.accent);
    if (it.hovered) _ = part.bg(r.control_hover);
    ui.text(c, if (up) "+" else "−", .{ .size = 14, .color = r.text_muted });
    return it.clicked;
}

fn choice(c: *ui.Context, r: Roles, title: []const u8, value: anytype, labels: []const []const u8) void {
    const line = row(c, r, title);
    defer line.end();
    const state = c.state(struct { open: bool = false }, title);
    const btn = ui.div(c).row().size(124, 24).px(7).itemsCenter().justifyBetween()
        .rounded(6).border(r.border_muted).bg(r.workspace_bg).control();
    const it = interact(c, btn, .menu_button, title, state.open, r.accent);
    ui.text(c, labels[@backingInt(value.*)], .{ .size = 11, .color = r.text_default });
    ui.icon(c, "chevron.down", .{ .size = 10, .color = r.text_muted });
    btn.end();
    if (it.clicked) state.open = !state.open;
    const pop = design.native.kit.popover(c, title, &state.open, it.rect, .{ .width = 132, .padding = 4 }) orelse return;
    defer pop.end();
    for (labels, 0..) |label, i| {
        ui.key(c, label);
        const option = ui.div(c).row().wFull().h(25).px(6).itemsCenter().rounded(5).control();
        defer option.end();
        const selected = @backingInt(value.*) == i;
        const hit = interact(c, option, .radio_button, label, selected, r.accent);
        if (hit.hovered or selected) _ = option.bg(r.accent.alpha(0.12));
        ui.text(c, label, .{ .size = 12, .color = if (selected) r.accent else r.text_default });
        if (hit.clicked and state.open) {
            value.* = @fromBackingInt(@intCast(i));
            state.open = false;
            c.focus = it.id;
        }
    }
}

fn toggle(c: *ui.Context, r: Roles, title: []const u8, value: *bool) void {
    const line = row(c, r, title);
    defer line.end();
    const track = ui.div(c).row().size(34, 18).px(2).itemsCenter().roundedFull().circular()
        .bg(if (value.*) r.accent else r.border_strong).control();
    defer track.end();
    if (value.*) _ = track.justifyEnd();
    const it = interact(c, track, .switch_toggle, title, value.*, r.accent);
    ui.div(c).size(14, 14).roundedFull().circular().bg(if (value.*) theme.onAccent(r.accent) else r.workspace_bg).end();
    if (it.clicked) value.* = !value.*;
}

pub fn preview(c: *ui.Context, p: Appearance, r: Roles, width: f32, system_dark: bool) void {
    const opts = p.reading;
    const outer = ui.div(c).column().wFull().gap(8);
    defer outer.end();
    ui.text(c, "笔记预览 · 仅演示排版和窗口设置", .{ .size = 12, .color = r.text_muted, .wrap = true });
    const shell = ui.div(c).row().wFull().rounded(12).border(r.border_muted).clip().bg(r.workspace_bg);
    defer shell.end();
    const side = opts.tabs == .side;
    if (side) tabs_side(c, &p, r);
    const available = width - @as(f32, if (side) 76 else 0);
    const paper = ui.div(c).column().w(available).itemsCenter();
    defer paper.end();
    if (!side) tabs_top(c, r);
    if (opts.toolbar) toolbar(c, r);
    if (opts.status and opts.status_position == .top) status(c, r);
    {
        const inner = @min(available - 32, @as(f32, @floatFromInt(opts.width)) / 2);
        const page = ui.div(c).column().w(inner).py(16).gap(8).clip();
        defer page.end();
        const size: f32 = @floatFromInt(opts.size);
        const family = font_family(opts.body_font);
        ui.text(c, if (opts.numbering) "1. 雨后手记" else "雨后手记", .{
            .size = size + 4,
            .weight = .semibold,
            .tracking = @floatFromInt(p.styles.heading_spacing),
            .family = family,
            .color = r.text_default,
            .wrap = true,
        });
        ui.text(c, "雨停后，沿着江岸走了一段。远处的灯火落在水面上。", .{
            .size = size,
            .line_height = size * @as(f32, @floatFromInt(opts.line_height)) / 100,
            .color = r.text_default,
            .family = family,
            .wrap = true,
        });
        code_sample(c, code_cards.colors(p, system_dark), opts.code_font, opts.line_numbers);
    }
    if (opts.status and opts.status_position == .bottom) status(c, r);
    if (opts.outline) outline(c, &p, r, available);
}

fn tabs_top(c: *ui.Context, r: Roles) void {
    const tabs = ui.div(c).row().wFull().h(28).px(10).gap(12).itemsCenter().bg(r.sidebar_bg);
    defer tabs.end();
    ui.text(c, "欢迎", .{ .size = 11, .color = r.accent, .weight = .semibold });
    ui.text(c, "阅读设置", .{ .size = 11, .color = r.text_muted });
}
fn tabs_side(c: *ui.Context, p: *const Appearance, r: Roles) void {
    const tabs = ui.div(c).column().w(76).hFull().p(6).gap(5).bg(r.sidebar_bg).border(r.border_muted);
    defer tabs.end();
    ui.text(c, "欢迎", .{ .size = 11, .color = r.accent, .weight = .semibold });
    ui.text(c, "设置", .{ .size = 11, .color = if (p.reading.outline) r.text_default else r.text_muted });
}
fn toolbar(c: *ui.Context, r: Roles) void {
    const bar = ui.div(c).row().wFull().h(24).px(10).gap(10).itemsCenter().bg(r.control_bg);
    defer bar.end();
    ui.icon(c, "bold", .{ .size = 12, .color = r.text_muted });
    ui.icon(c, "link", .{ .size = 12, .color = r.text_muted });
    ui.text(c, "工具栏", .{ .size = 10, .color = r.text_subtle });
}
fn code_sample(c: *ui.Context, ink: anytype, font: CodeFont, numbers: bool) void {
    const code = ui.div(c).row().wFull().p(8).gap(8).rounded(6).bg(ink.bg);
    defer code.end();
    if (numbers) ui.text(c, "1\n2", .{ .size = 11, .line_height = 15, .mono = true, .color = ink.faint });
    const body = ui.div(c).column().grow().clip();
    defer body.end();
    const family: ?[]const u8 = switch (font) {
        .theme => null,
        .consolas => "Consolas",
        .cascadia => "Cascadia Mono",
        .jetbrains => "JetBrains Mono, ui-monospace",
    };
    ui.richText(c, "const note = \"hello\";", &.{
        .{ .start = 0, .end = 5, .color = ink.keyword },
        .{ .start = 13, .end = 20, .color = ink.string },
    }, .{ .size = 11, .line_height = 15, .mono = true, .family = family, .color = ink.fg });
    ui.text(c, "// 代码主题随当前外观变化", .{ .size = 10, .line_height = 14, .mono = true, .family = family, .color = ink.comment });
}
fn outline(c: *ui.Context, p: *const Appearance, r: Roles, width: f32) void {
    const marker = ui.div(c).absolute().offset(width - 25, 46).size(24, 30).center().control();
    defer marker.end();
    const it = c.interact(marker.index, .{ .focusable = true });
    ui.access.describe(c, marker.index, .{ .role = .group, .label = "悬浮大纲预览" });
    ui.text(c, "≡", .{ .size = 15, .color = r.text_muted });
    if (!it.hovered and !it.focused) return;
    const panel = ui.div(c).absolute().offset(-120, 0).column().w(120).p(8)
        .rounded(7).border(r.border_muted).bg(r.sidebar_bg).shadowSm();
    defer panel.end();
    ui.text(c, "大纲", .{ .size = 11, .weight = .semibold, .color = r.text_muted });
    ui.text(c, if (p.reading.numbering) "1. 雨后手记" else "雨后手记", .{ .size = 12, .color = r.accent });
}
fn status(c: *ui.Context, r: Roles) void {
    const bar = ui.div(c).row().wFull().h(20).px(10).itemsCenter().bg(r.sidebar_bg);
    defer bar.end();
    ui.text(c, "Markdown · UTF-8", .{ .size = 10, .color = r.text_subtle });
    ui.spacer(c);
    ui.text(c, "预览", .{ .size = 10, .color = r.text_muted });
}
fn font_family(font: BodyFont) ?[]const u8 {
    return switch (font) {
        .theme => null,
        .sans => "system-ui",
        .serif => "ui-serif",
        .kai => "KaiTi, STKaiti, ui-serif",
    };
}
