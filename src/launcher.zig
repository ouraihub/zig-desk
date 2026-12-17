//! Product navigation and native workbench composition.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const tokens = design.tokens;
const Settings = @import("settings.zig").Settings;
const ModelEditor = @import("models/editor.zig").Editor;
const ModelHost = @import("models/host.zig").Host;
const Roles = design.theme.Roles;
const controls = @import("launcher_controls.zig");
const control = controls.control;
const activity = controls.activity;
const divider = controls.divider;

const rail_width = 64;
const tile_width = 112;
const tile_height = 88;
const caption_button_width = 34;
const tab_height = 24;

const Page = @import("launcher_page.zig").Page;
const search = @import("search/controller.zig");
const search_view = @import("search/view.zig");
const chat = @import("chat/controller.zig");
const apps = [_]Page{ .chat, .work, .notes, .knowledge, .translation };

pub const Launcher = struct {
    tabs: [apps.len + 1]Page = @splat(.launchpad),
    count: usize = 1,
    active: usize = 0,
    settings: bool = false,
    settings_panel: Settings = .{},
    models: ModelEditor = .{},
    model_host: ?ModelHost = null,
    search_settings: search.State = .{},
    chat_state: chat.State = .{},
    appearance: design.theme.Appearance = .{},
    appearance_save: ?AppearanceSave = null,
    appearance_failed: ?design.theme.Appearance = null,
    appearance_pending: ?design.theme.Appearance = null,
    window: ?*design.native.Window = null,
    pending: ?WindowAction = null,
    window_action_failed: bool = false,

    pub const AppearanceSave = struct {
        context: *anyopaque,
        save: *const fn (*anyopaque, design.theme.Appearance) bool,
    };

    const WindowAction = enum { minimize, maximize, style };

    pub fn nativeView(l: *Launcher) ui.View {
        return .init(l, view);
    }

    pub fn deinit(l: *Launcher) void {
        l.settings_panel.deinit();
        if (l.model_host) |host| {
            l.chat_state.shutdown(host.data, host.allocator);
            l.search_settings.shutdown(host.data);
            host.deinit(&l.models);
        }
        l.search_settings.deinit();
        l.chat_state.deinit();
    }

    pub fn onClose(l: *Launcher) @TypeOf(@as(design.native.WindowOptions, undefined).on_close) {
        return .{ .ctx = l, .func = windowClosed };
    }

    pub fn shouldClose(l: *Launcher) @TypeOf(@as(design.native.WindowOptions, undefined).should_close) {
        return .{ .ctx = l, .func = canClose };
    }

    fn canClose(ctx: *anyopaque, _: *design.native.Window) bool {
        const l: *Launcher = @ptrCast(@alignCast(ctx));
        if (l.chat_state.media_job != null) {
            l.chat_state.close_requested = true;
            return false;
        }
        if (l.chat_state.run != null) {
            l.chat_state.close_requested = true;
            l.chat_state.stop();
            if (l.chat_state.job == null) {
                if (l.index(.chat) == null) {
                    l.tabs[l.count] = .chat;
                    l.count += 1;
                }
                l.active = l.index(.chat).?;
                l.settings = false;
                if (l.window) |window| if (window.surface) |surface| surface.requestFrame();
            }
            return false;
        }
        return l.appearance_pending == null and l.models.pending == null and
            l.search_settings.pending == null and l.chat_state.pending == null and !l.chat_state.draft_dirty;
    }

    fn windowClosed(ctx: *anyopaque, _: *design.native.Window) void {
        const l: *Launcher = @ptrCast(@alignCast(ctx));
        l.window = null;
        l.pending = null;
        l.appearance_pending = null;
        if (l.model_host) |host| l.models.leave(host.allocator);
        l.search_settings.leave();
    }

    fn openLaunchpad(l: *Launcher) void {
        l.settings = false;
        if (l.index(.launchpad)) |i| {
            l.active = i;
        } else {
            l.tabs[l.count] = .launchpad;
            l.active = l.count;
            l.count += 1;
        }
    }

    fn index(l: *const Launcher, page: Page) ?usize {
        for (l.tabs[0..l.count], 0..) |entry, i| if (entry == page) return i;
        return null;
    }

    fn launch(l: *Launcher, page: Page) void {
        if (l.index(page)) |i| {
            const previous = l.active;
            l.active = i;
            if (l.tabs[previous] == .launchpad) l.closeTab(previous);
        } else {
            l.tabs[l.active] = page;
        }
        if (page == .chat and l.model_host != null and l.window != null and
            !design.native.App.onMain(l, dispatchModelAction))
        {
            l.chat_state.notice = "无法加载对话，请重新打开。";
        }
    }

    fn closeTab(l: *Launcher, i: usize) void {
        if (l.tabs[i] == .chat) {
            if (l.chat_state.media_job != null) return;
            if (l.chat_state.run != null and l.chat_state.job == null) return;
            l.chat_state.stop();
        }
        for (i + 1..l.count) |next| l.tabs[next - 1] = l.tabs[next];
        l.count -= 1;
        if (l.count == 0) {
            l.count = 1;
            l.tabs[0] = .launchpad;
            l.active = 0;
        } else if (l.active > i) {
            l.active -= 1;
        } else {
            l.active = @min(l.active, l.count - 1);
        }
    }

    fn view(l: *Launcher, c: *ui.Context) void {
        const system_dark = design.native.isDark();
        const roles = l.appearance.roles(system_dark);
        c.setZoom(l.appearance.density.zoom());
        c.theme_chosen = roles.native();
        c.theme = roles.native();
        const narrow = c.size.w < tokens.size.narrow;
        const search_modal = l.settings and l.settings_panel.showsSearch() and l.search_settings.modal != null;
        const modal = search_modal or (l.settings and l.settings_panel.showsModels() and l.models.hasDialog());
        const input, const focus = .{ c.input, c.focus };
        if (modal) {
            c.input.clearEdges();
            c.focus = 0;
        } else if (l.models.restore_focus) |id| {
            c.focus = id;
            l.models.restore_focus = null;
        } else if (l.search_settings.restore_focus) |id| {
            c.focus = id;
            l.search_settings.restore_focus = null;
        }
        defer if (modal) {
            c.input = input;
            c.focus = focus;
            c.focusable_ids.clearRetainingCapacity();
            if (search_modal) {
                if (search_view.dialog(&l.search_settings, c, roles)) |intent| l.requestSearchAction(intent);
            } else {
                const left = Settings.contentLeft(narrow);
                const top = c.title_bar_height + tokens.space.lg;
                if (l.models.drawDialog(c, roles, left, top)) |intent| l.requestModelAction(intent);
            }
        };
        const root = ui.div(c).column().sizeFull().bg(roles.workspace_bg);
        defer root.end();
        if (modal) ui.access.hide(c, root.index);
        l.titleBar(c, roles, narrow);
        divider(c, roles, false);
        if (!l.settings) if (l.model_host) |host| l.models.leave(host.allocator);
        defer if (!l.settings or !l.settings_panel.showsSearch()) l.search_settings.leave();
        if (l.settings) {
            var selected = l.appearance_pending orelse l.appearance_failed orelse l.appearance;
            const previous = selected;
            const action = l.settings_panel.draw(
                c,
                &selected,
                roles,
                narrow,
                l.appearance_save != null,
                l.appearance_failed != null and l.appearance_pending == null,
                system_dark,
                &l.models,
                &l.search_settings,
                if (l.model_host) |host| host.allocator else null,
                l.appearance.locale,
            );
            if (action == .discard) {
                l.appearance_failed = null;
                c.changed = true;
            } else if (action == .retry or !std.meta.eql(previous, selected)) {
                if (l.appearance_save == null) l.appearance = selected else l.requestAppearance(selected);
            }
            switch (action) {
                .leave => l.settings = false,
                .style => l.postWindowAction(.style),
                .models => |intent| l.requestModelAction(intent),
                .search => |intent| l.requestSearchAction(intent),
                else => {},
            }
            if (l.settings and l.settings_panel.showsModels() and l.chat_state.model_catalog_changed and
                !l.models.hasDialog() and l.models.draft == null and l.models.pending == null)
                l.requestModelAction(.reload);
            if (!l.settings or !l.settings_panel.showsModels())
                if (l.model_host) |host| l.models.leave(host.allocator);
        } else {
            const body = ui.div(c).row().wFull().grow();
            defer body.end();
            if (!narrow) {
                l.rail(c, roles);
                divider(c, roles, true);
            }
            const width = c.size.w - if (narrow) @as(f32, 0) else rail_width + tokens.layout.border;
            if (l.tabs[l.active] == .chat) {
                if (l.chat_state.draw(c, roles, width)) |intent| l.requestChatAction(intent);
                return;
            }
            ui.scroll(c, .{
                .grow = 1,
                .height = .fill,
                .padding = .all(tokens.space.lg),
                .gap = tokens.space.lg,
            });
            defer ui.end(c);
            if (l.window_action_failed)
                ui.text(c, "窗口操作失败，请重试。", .{ .color = roles.danger });
            const page = l.tabs[l.active];
            if (page == .launchpad) return l.tiles(c, roles, width);
            page.content(c, l.appearance, roles, width - 2 * tokens.space.lg, system_dark);
        }
    }

    fn titleBar(l: *Launcher, c: *ui.Context, roles: Roles, narrow: bool) void {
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
                if (l.tab(c, roles, page, i)) break;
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
            l.closeTab(i);
            return true;
        }
        return false;
    }

    fn rail(l: *Launcher, c: *ui.Context, roles: Roles) void {
        const column = ui.div(c).column().w(rail_width).hFull().itemsCenter()
            .py(tokens.space.xs).gap(tokens.space.xs).bg(roles.sidebar_bg);
        defer column.end();
        if (activity(c, roles, .launchpad, l.tabs[l.active] == .launchpad)) {
            l.openLaunchpad();
        }
        for (l.tabs[0..l.count], 0..) |page, i| {
            if (page == .launchpad) continue;
            if (activity(c, roles, page, l.active == i)) {
                l.active = i;
                l.settings = false;
            }
        }
        ui.spacer(c);
        if (control(c, roles, .{
            .label = "设置",
            .icon = "gearshape",
            .w = tokens.layout.activity_item,
            .h = tokens.layout.activity_item,
            .selected = l.settings,
        })) {
            l.settings_panel.reset();
            l.settings = true;
        }
    }

    fn tiles(l: *Launcher, c: *ui.Context, roles: Roles, width: f32) void {
        design.pageHeading(c, roles, "启动台", "选择应用；已打开的应用会出现在左侧和上方。");
        const gap = tokens.space.sm;
        const content_width = @max(tile_width, width - 2 * tokens.space.lg);
        const fits = @floor((content_width + gap) / (tile_width + gap));
        const columns: usize = @intFromFloat(@min(fits, apps.len));
        var first: usize = 0;
        while (first < apps.len) : (first += columns) {
            const row = ui.div(c).row().gap(gap);
            defer row.end();
            for (apps[first..@min(first + columns, apps.len)]) |page| {
                ui.key(c, @tagName(page));
                if (control(c, roles, .{
                    .label = page.title(),
                    .text = page.title(),
                    .page_icon = page,
                    .w = tile_width,
                    .h = tile_height,
                    .tile = true,
                })) l.launch(page);
            }
        }
    }

    fn requestModelAction(l: *Launcher, intent: ModelEditor.Intent) void {
        if (l.model_host == null or l.models.pending != null) return;
        l.models.pending = intent;
        if (l.window != null and !design.native.App.onMain(l, dispatchModelAction)) {
            l.models.pending = null;
            l.models.clearSecret();
            l.models.problem = .{ .code = .queue };
        }
    }

    fn requestSearchAction(l: *Launcher, intent: search.Intent) void {
        if (l.model_host == null or l.search_settings.pending != null) return;
        l.search_settings.pending = intent;
        if (l.window != null and !design.native.App.onMain(l, dispatchModelAction))
            l.search_settings.queueFailed(intent);
    }

    fn requestChatAction(l: *Launcher, intent: chat.Intent) void {
        if (intent == .open_settings) {
            l.settings_panel.reset();
            l.settings = true;
            return;
        }
        if (l.model_host == null) return;
        const already_queued = l.chat_state.draft_dirty or l.chat_state.pending != null;
        if (intent == .draft_changed) {
            // Autosaving must not remove the editor between IME messages.
            l.chat_state.draft_dirty = true;
        } else if (l.chat_state.pending == null or l.chat_state.pending.? == .load_thumbnail) {
            l.chat_state.pending = intent;
        }
        if (already_queued) return;
        if (l.window != null and !design.native.App.onMain(l, dispatchModelAction)) {
            l.chat_state.pending = null;
            l.chat_state.draft_dirty = false;
            l.chat_state.notice = "无法调度对话操作，请重试。";
        }
    }

    /// Drain from the main event callback; offscreen drivers drain between frames.
    pub fn applyPendingModelAction(l: *Launcher) void {
        if (l.model_host) |host| {
            const showing_models = l.settings and l.settings_panel.showsModels();
            if (showing_models) if (l.models.pending) |intent| {
                if (intent == .reload) l.chat_state.model_catalog_changed = false;
            };
            host.drain(&l.models, showing_models);
            const wake: ?@import("search/job.zig").Wake = if (l.window != null)
                .{ .context = l, .callback = dispatchModelAction }
            else
                null;
            l.search_settings.drain(host.data, host.allocator, wake, l.settings and l.settings_panel.showsSearch());
            l.chat_state.drain(host.data, host.allocator, wake);
            if (l.index(.chat) != null)
                l.chat_state.refresh(host.data, host.allocator, l.models.catalog_revision);
        }
    }

    pub fn dispatchModelAction(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Launcher = @ptrCast(@alignCast(ctx orelse return));
        l.applyPendingModelAction();
        if (l.chat_state.close_requested and l.chat_state.run == null and
            l.chat_state.media_job == null)
        {
            l.chat_state.close_requested = false;
            if (l.window) |window| window.close();
        }
        if (l.window) |window| if (window.surface) |surface| surface.requestFrame();
    }

    fn requestAppearance(l: *Launcher, selected: design.theme.Appearance) void {
        const already_queued = l.appearance_pending != null;
        l.appearance_pending = selected;
        if (!already_queued and !design.native.App.onMain(l, persistAppearance)) {
            l.appearance_pending = null;
            l.appearance_failed = selected;
        }
    }

    fn persistAppearance(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Launcher = @ptrCast(@alignCast(ctx orelse return));
        const selected = l.appearance_pending orelse return;
        l.appearance_pending = null;
        const sink = l.appearance_save orelse return;
        const saved = sink.save(sink.context, selected);
        if (saved) l.appearance = selected;
        l.appearance_failed = if (saved) null else selected;
        if (l.window) |window| if (window.surface) |surface| surface.requestFrame();
    }

    fn postWindowAction(l: *Launcher, action: WindowAction) void {
        if (l.window == null or l.pending != null) return;
        l.pending = action;
        l.window_action_failed = !design.native.App.onMain(l, dispatchWindowAction);
        if (l.window_action_failed) l.pending = null;
        if (l.window_action_failed and action == .style) l.settings_panel.css.queueFailed();
    }

    fn dispatchWindowAction(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Launcher = @ptrCast(@alignCast(ctx orelse return));
        const action = l.pending orelse return;
        l.pending = null;
        const window = l.window orelse return;
        defer if (window.surface) |surface| surface.requestFrame();
        switch (action) {
            .minimize => window.minimize(),
            .maximize => window.zoom(),
            .style => if (l.model_host) |host| l.settings_panel.css.run(host.data.root, host.data.io),
        }
    }
};

test {
    _ = @import("chat/job.zig");
    _ = @import("chat/media.zig");
}
