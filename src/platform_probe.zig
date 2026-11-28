//! Isolated NanoUI probe; never enter actual credentials here.
const std = @import("std");
const nanoui = @import("nanoui");
const design = @import("zig_kit_design");
const ui = nanoui.ui;

const tokens = design.tokens;
const caption_button_width = 36;
const WindowAction = enum { minimize, maximize };

pub const Probe = struct {
    preset: design.theme.Preset = .light,
    window: ?*nanoui.Window = null,
    window_action: ?WindowAction = null,
    dispatch_failed: bool = false,
    choice: ?usize = null,
    password: ui.TextBuffer = .{},
    composer: ui.TextBuffer = .{},
    clicks: u32 = 0,
    submissions: u32 = 0,

    pub const password_label = "测试密码（不要输入真实凭据）";

    pub fn attach(p: *Probe, window: *nanoui.Window) void {
        p.window = window;
    }

    pub fn onClose(p: *Probe) @TypeOf(@as(nanoui.WindowOptions, undefined).on_close) {
        return .{ .ctx = p, .func = windowClosed };
    }

    fn windowClosed(ctx: *anyopaque, _: *nanoui.Window) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.window = null;
        p.window_action = null;
    }

    pub fn deinit(p: *Probe) void {
        p.password.deinit();
        p.composer.deinit();
    }

    pub fn nativeView(p: *Probe) ui.View {
        return .init(p, view);
    }

    pub fn nativeTheme(p: *const Probe) ui.Theme {
        return p.preset.roles().native();
    }
    fn view(p: *Probe, c: *ui.Context) void {
        const roles = p.preset.roles();
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        p.caption(c, roles);
        ui.scroll(c, .{
            .grow = 1,
            .width = .fill,
            .height = .fill,
            .padding = .all(tokens.space.md),
            .gap = tokens.space.sm,
        });
        defer ui.end(c);
        design.pageHeading(c, roles, "原生平台探针", "验证窗口、键盘、选择和输入。请仅使用测试文本。");
        ui.key(c, "activation");
        if (ui.button(c, "测试按钮", .{ .variant = .primary }).clicked) p.clicks +|= 1;
        ui.textf(c, .{}, "激活次数：{d}", .{p.clicks});
        {
            const row = design.settingsRow(c, roles, "选项");
            defer row.end();
            _ = nanoui.kit.select(c, "probe-choice", &.{ "第一项", "第二项" }, &p.choice, .{
                .placeholder = "选择测试项",
            });
        }
        ui.key(c, "password");
        _ = ui.textField(c, &p.password, .{
            .placeholder = password_label,
            .password = true,
            .width = .fill,
        });
        ui.key(c, "composer");
        const edit = ui.textArea(c, &p.composer, .{
            .placeholder = "中文输入测试",
            .min_lines = 2,
            .max_lines = 5,
            .bare = false,
            .submit_on_return = false,
        });
        if (edit.focused and c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true })) {
            const composing = if (c.focused_text) |field| field.marked != null else false;
            const text = std.mem.trim(u8, p.composer.text(), " \t\r\n");
            if (!composing and !c.input.repeat and text.len != 0) p.submissions +|= 1;
        }
        ui.text(c, "Enter 换行 · Ctrl+Enter 提交", .{ .color = roles.text_muted });
        ui.textf(c, .{}, "提交次数：{d}", .{p.submissions});
        if (p.dispatch_failed) ui.text(c, "窗口操作未排入队列。", .{ .color = roles.danger });
    }

    fn caption(p: *Probe, c: *ui.Context, roles: design.theme.Roles) void {
        c.title_bar_height = tokens.size.title_bar;
        const bar = ui.div(c).row().wFull().h(tokens.size.title_bar).bg(roles.header_bg);
        defer bar.end();
        {
            const drag = c.open(.{
                .grow = 1,
                .height = .fill,
                .padding = .xy(tokens.space.sm, 0),
                .align_items = .center,
                .window_drag = true,
            }, "caption-drag");
            defer c.end();
            _ = c.interact(drag, .{});
            ui.text(c, "Zig Desk", .{ .weight = .semibold });
        }
        if (captionButton(c, "最小化", "−", false)) p.postWindowAction(.minimize);
        if (captionButton(c, "最大化或还原", "□", true)) p.postWindowAction(.maximize);
        if (captionButton(c, "关闭", "×", false)) c.requestClose();
    }

    fn postWindowAction(p: *Probe, action: WindowAction) void {
        if (p.window == null or p.window_action != null) return;
        p.window_action = action;
        p.dispatch_failed = !nanoui.App.onMain(p, runWindowAction);
        if (p.dispatch_failed) p.window_action = null;
    }

    fn runWindowAction(ctx: ?*anyopaque) callconv(.c) void {
        const p: *Probe = @ptrCast(@alignCast(ctx orelse return));
        const action = p.window_action orelse return;
        p.window_action = null;
        const window = p.window orelse return;
        switch (action) {
            .minimize => window.minimize(),
            .maximize => window.zoom(),
        }
    }
};

fn captionButton(c: *ui.Context, label: []const u8, glyph: []const u8, maximize: bool) bool {
    const i = c.open(.{
        .width = .{ .px = caption_button_width },
        .height = .fill,
        .align_items = .center,
        .justify = .center,
        .control = true,
        .window_maximize = maximize,
    }, label);
    defer c.end();
    const it = c.interact(i, .{ .focusable = true });
    ui.access.describe(c, i, .{ .role = .button, .label = label });
    if (it.focused) {
        c.node(i).style.border = c.theme.accent;
        c.node(i).style.border_width = 1;
    }
    if (it.hovered) c.node(i).style.background = c.theme.surface_hover;
    ui.text(c, glyph, .{});
    return it.clicked;
}
