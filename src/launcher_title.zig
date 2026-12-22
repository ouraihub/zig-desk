//! Native launcher caption and application tabs.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const tokens = design.tokens;
const Roles = design.theme.Roles;
const Launcher = @import("launcher.zig").Launcher;
const Page = @import("launcher_page.zig").Page;
const control = @import("launcher_controls.zig").control;
const caption_button_width = 34;
const tab_height = 24;

pub fn draw(l: *Launcher, c: *ui.Context, roles: Roles, narrow: bool) void {
    const height = if (l.settings) tokens.layout.settings_title_bar else tokens.layout.title_bar;
    c.title_bar_height = height;
    const bar = ui.div(c).row().wFull().h(height)
        .itemsCenter().bg(roles.header_bg).pl(tokens.space.xs);
    defer bar.end();
    const reserved = 3 * caption_button_width + tab_height * (@as(f32, if (narrow) 2 else 1));
    const content_width = @as(f32, @floatFromInt(l.count)) * 72;
    const tabs_width = @min(c.size.w - reserved - tokens.space.xs, content_width);
    {
        _ = c.open(.{
            .direction = .row,
            .width = .{ .px = @max(tab_height, tabs_width) },
            .height = .fill,
            .align_items = .center,
            .scroll_x = true,
            .clip = true,
        }, "app-tabs");
        defer c.end();
        for (l.tabs[0..l.count], 0..) |page, i| {
            if (tab(l, c, roles, page, i)) break;
        }
    }
    if (control(c, roles, .{ .label = "打开启动台", .icon = "plus", .w = tab_height })) {
        l.openLaunchpad();
    }
    if (narrow and !l.settings and
        control(c, roles, .{ .label = "设置", .icon = "gearshape", .w = tab_height }))
    {
        l.settings_panel.reset();
        l.settings = true;
    }
    const drag = c.open(.{ .grow = 1, .height = .fill, .window_drag = true }, "caption");
    _ = c.interact(drag, .{});
    c.end();
    if (control(c, roles, .{ .w = caption_button_width, .label = "最小化", .icon = "minus" })) {
        l.postWindowAction(.minimize);
    }
    if (control(c, roles, .{
        .w = caption_button_width,
        .label = "最大化或还原",
        .text = "□",
        .maximize = true,
    })) l.postWindowAction(.maximize);
    if (control(c, roles, .{ .w = caption_button_width, .label = "关闭窗口", .icon = "xmark" })) {
        c.requestClose();
    }
}

fn tab(l: *Launcher, c: *ui.Context, roles: Roles, page: Page, i: usize) bool {
    ui.key(c, @tagName(page));
    const row = ui.div(c).row().itemsCenter();
    defer row.end();
    if (l.appearance.reading.animation == .fade and !c.reduced_motion and !c.reduce_motion)
        _ = row.opacity(c.animate(row.id(), 1, if (l.active == i) 1 else 0.78, 14));
    if (control(c, roles, .{
        .label = page.title(),
        .text = page.title(),
        .selected = !l.settings and l.active == i,
        .role = .tab,
    })) {
        l.active = i;
        l.settings = false;
    }
    if (control(c, roles, .{
        .label = c.print("关闭{s}", .{page.title()}),
        .icon = "xmark",
        .w = tab_height,
    })) {
        const count = l.count;
        l.closeTab(i);
        return count != l.count or l.tabs[i] != page;
    }
    return false;
}
