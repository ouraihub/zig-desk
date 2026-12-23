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

const search = @import("search/controller.zig");
const search_view = @import("search/view.zig");
const chat = @import("chat/controller.zig");
const NotesPage = @import("notes/page.zig").Page;
const apps = [_]Page{ .chat, .work, .notes, .knowledge, .translation };

fn notePalette(appearance: design.theme.Appearance, system_dark: bool, roles: Roles) design.yoru.Palette {
    const preset = appearance.activePreset(system_dark);
    const id: design.yoru.Id = design.theme.yoruId(preset) orelse if (roles.dark) .mo else .xuan;
    var palette = design.yoru.get(id).*;
    palette.paper = roles.workspace_bg;
    palette.paper_raised = roles.elevated_bg;
    palette.chrome = roles.header_bg;
    palette.chrome_hover = roles.control_hover;
    palette.ink = roles.text_default;
    palette.ink_soft = roles.text_muted;
    palette.ink_faint = roles.text_subtle;
    palette.hairline = roles.border_muted;
    palette.hairline_strong = roles.border_strong;
    if (appearance.accent != null or appearance.styles.accent != null or design.theme.yoruId(preset) == null) {
        palette.accent = roles.accent;
        palette.accent_ink = design.theme.onAccent(roles.accent);
        palette.accent_soft = roles.accent.mix(roles.workspace_bg, 0.85);
        palette.selection = roles.accent.alpha(0.22);
    }
    return palette;
}

pub const Page = @import("launcher_page.zig").Page;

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
    notes: NotesPage = .{},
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

    pub const WindowAction = enum { minimize, maximize, style };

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
        l.notes.deinit();
    }

    pub fn onClose(l: *Launcher) @TypeOf(@as(design.native.WindowOptions, undefined).on_close) {
        return .{ .ctx = l, .func = windowClosed };
    }

    pub fn shouldClose(l: *Launcher) @TypeOf(@as(design.native.WindowOptions, undefined).should_close) {
        return .{ .ctx = l, .func = canClose };
    }

    fn canClose(ctx: *anyopaque, closing: *design.native.Window) bool {
        const l: *Launcher = @ptrCast(@alignCast(ctx));
        if (l.notes.pending != null or l.notes.composing() or @import("zig_kit_note_editor").nativeComposing(closing)) return false;
        if (!l.notes.flushRename()) {
            closing.redraw();
            return false;
        }
        if (l.notes.state.isDirty()) {
            if (l.index(.notes)) |i| l.active = i;
            l.settings = false;
            _ = l.notes.request(.close_window);
            closing.redraw();
            return false;
        }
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

    pub fn openLaunchpad(l: *Launcher) void {
        l.keepLaunchpadFirst();
        l.settings = false;
        l.active = 0;
    }

    fn keepLaunchpadFirst(l: *Launcher) void {
        const i = l.index(.launchpad) orelse {
            if (l.count >= l.tabs.len) return;
            for (1..l.count + 1) |slot| l.tabs[slot] = l.tabs[slot - 1];
            l.tabs[0] = .launchpad;
            l.count += 1;
            if (l.active != 0) l.active += 1;
            return;
        };
        if (i == 0) return;
        const launchpad = l.tabs[i];
        for (1..i + 1) |slot| l.tabs[slot] = l.tabs[slot - 1];
        l.tabs[0] = launchpad;
        if (l.active == i) l.active = 0 else if (l.active <= i) l.active += 1;
    }

    fn index(l: *const Launcher, page: Page) ?usize {
        for (l.tabs[0..l.count], 0..) |entry, i| if (entry == page) return i;
        return null;
    }

    fn launch(l: *Launcher, page: Page) void {
        l.keepLaunchpadFirst();
        if (l.index(page)) |i| {
            l.active = i;
        } else {
            l.tabs[l.count] = page;
            l.active = l.count;
            l.count += 1;
            if (page == .notes) l.notes.begin();
        }
        if (page == .chat and l.model_host != null and l.window != null and
            !design.native.App.onMain(l, dispatchModelAction))
        {
            l.chat_state.notice = "无法加载对话，请重新打开。";
        }
    }

    pub fn closeTab(l: *Launcher, i: usize) void {
        l.keepLaunchpadFirst();
        if (i == 0 and l.tabs[0] == .launchpad) return;
        if (l.tabs[i] == .notes) {
            if (l.notes.pending != null or l.notes.composing()) return;
            if (l.notes.pending_rename != null or l.notes.state.isDirty()) {
                l.active = i;
                l.settings = false;
                _ = l.notes.request(.close_tab);
                return;
            }
            l.notes.state.close() catch return;
            l.notes.confirmation = null;
            l.notes.editor.deinit();
            l.notes.notice = "";
        }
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
        l.keepLaunchpadFirst();
        const system_dark = design.native.isDark();
        const roles = l.appearance.roles(system_dark);
        c.setZoom(l.appearance.density.zoom());
        c.theme_chosen = roles.native();
        c.theme = roles.native();
        const narrow = c.size.w < tokens.size.narrow;
        const search_modal = l.settings and l.settings_panel.showsSearch() and l.search_settings.modal != null;
        const note_modal = !l.settings and l.tabs[l.active] == .notes and l.notes.editor.diagram_dialog.open;
        l.notes.editor.native_composing = @import("zig_kit_note_editor").nativeComposing(l.window);
        const modal = note_modal or search_modal or (l.settings and l.settings_panel.showsModels() and l.models.hasDialog());
        const input, const focus = .{ c.input, c.focus };
        if (modal) {
            c.input.clearEdges();
            if (note_modal) c.input.down = false;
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
            if (note_modal) {
                l.notes.editor.drawDiagram(c, &notePalette(l.appearance, system_dark, roles));
            } else if (search_modal) {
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
        // Capture the note before this click can hide or replace its workspace.
        const rename_queued = !modal and !l.settings and l.tabs[l.active] == .notes and
            l.notes.queueRenameOutside(c);
        defer if (rename_queued) l.queueNote();
        @import("launcher_title.zig").draw(l, c, roles, narrow);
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
            if (l.tabs[l.active] == .notes) {
                const palette = notePalette(l.appearance, system_dark, roles);
                l.notes.editor.code_colors = if (l.appearance.code_theme == .follow) null else design.code_themes.resolve(@backingInt(l.appearance.code_theme), &palette);
                if (l.notes.content(c, roles, &palette, width) and !rename_queued) l.queueNote();
                if (!note_modal and l.notes.editor.diagram_dialog.open) c.changed = true;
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
            page.content(c, roles);
        }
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

    fn queueNote(l: *Launcher) void {
        if (l.window == null) return;
        if (!design.native.App.onMain(l, dispatchNote)) l.notes.queueFailed();
    }

    fn dispatchNote(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Launcher = @ptrCast(@alignCast(ctx orelse return));
        const window = l.window orelse return;
        if (l.notes.dispatch()) |action| switch (action) {
            .close_tab => if (l.index(.notes)) |i| l.closeTab(i),
            .close_window => {
                window.close();
                return;
            },
            else => unreachable,
        };
        if (window.surface) |surface| surface.requestFrame();
    }

    pub fn postWindowAction(l: *Launcher, action: WindowAction) void {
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
    _ = @import("notes/state.zig");
}
