//! Native Markdown preview, source editing and file actions.
const std = @import("std");
const design = @import("zig_kit_design");
const native = design.native;
const ui = native.ui;
const Roles = design.theme.Roles;
const control = @import("../launcher_controls.zig").control;
const Editor = @import("zig_kit_note_editor").Editor;
const Target = @import("zig_kit_note").Target;
const State = @import("state.zig").State;
const Icon = @import("icons.zig").Icon;
const kit = native.kit;
const extensions = [_][]const u8{ "md", "markdown", "txt" };
const workspace_inset = 4;
const sidebar_width = 250;

pub const Action = enum { new, open, save, save_as, close_tab, close_window, pick_image };
const Job = struct { action: Action, decision: enum { clean, save, discard } = .clean, image: ?Target = null };

pub const Page = struct {
    state: State = .{},
    editor: Editor = .{},
    confirmation: ?Action = null,
    pending: ?Job = null,
    notice: []const u8 = "",
    sidebar_hidden: bool = false,
    menu_open: bool = false,

    pub fn deinit(p: *Page) void {
        p.editor.deinit();
        p.state.deinit();
    }

    /// Opening the notes app starts with an empty library, not an implicit document.
    pub fn begin(p: *Page) void {
        p.notice = "";
        p.menu_open = false;
        p.editor.bind(null);
    }

    fn bindDocument(p: *Page) void {
        p.editor.deinit();
        p.editor.placeholder = "Markdown 正文";
        p.editor.bind(if (p.state.document) |*doc| doc else null);
    }

    pub fn composing(p: *const Page) bool {
        return p.editor.live.composing or p.editor.native_composing;
    }

    /// Returns true when the host must enqueue dispatch, after the view returns.
    pub fn request(p: *Page, action: Action) bool {
        if (p.pending != null or p.confirmation != null or p.composing()) return false;
        switch (action) {
            .new, .open, .close_tab, .close_window => if (p.state.isDirty()) {
                p.confirmation = action;
                return false;
            },
            .save, .save_as => if (p.state.document == null) return false,
            .pick_image => return false,
        }
        p.pending = .{ .action = action };
        return true;
    }

    pub fn queueFailed(p: *Page) void {
        p.pending = null;
        p.notice = "无法排入笔记操作，请重试。";
    }

    /// Runs on the owning thread outside rendering. Only close intents return to the shell.
    pub fn dispatch(p: *Page) ?Action {
        const job = p.pending orelse return null;
        defer {
            p.pending = null;
            if (p.state.document != null and p.confirmation == null and job.action != .pick_image) {
                if (p.editor.mode == .preview) {
                    if (p.editor.live.caret != null) p.editor.live.field.focus();
                } else p.editor.source_field.focus();
            }
        }
        p.notice = "";
        const result = p.perform(job) catch |err| {
            p.notice = switch (err) {
                error.ExternalChange => "原文件已变更或移除，请另存为。",
                error.PathAlreadyExists => "文件已存在，请选择新文件名。",
                error.FileTooBig => "文件超过 16 MiB。",
                error.InvalidUtf8 => "文件不是有效的 UTF-8。",
                else => "笔记操作失败，请检查路径、权限或可用内存。",
            };
            return null;
        };
        if (result) p.confirmation = null;
        return if (result and (job.action == .close_tab or job.action == .close_window)) job.action else null;
    }

    fn perform(p: *Page, job: Job) !bool {
        var temp = std.heap.ArenaAllocator.init(p.state.allocator);
        defer temp.deinit();
        const arena = temp.allocator();
        if (job.decision == .save and !try p.save(arena, false)) return false;
        switch (job.action) {
            .new => {
                if (job.decision == .discard) try p.state.createDiscarding() else try p.state.create();
                p.bindDocument();
                p.editor.live.activate(0);
            },
            .open => {
                const paths = (try native.dialog.open(arena, .{
                    .title = "打开笔记",
                    .button = "打开",
                    .extensions = &extensions,
                })) orelse return false;
                if (paths.len == 0) return false;
                if (job.decision == .discard) try p.state.openDiscarding(paths[0]) else try p.state.open(paths[0]);
                p.bindDocument();
                if (p.editor.text().len == 0) p.editor.live.activate(0);
            },
            .save, .save_as => return p.save(arena, job.action == .save_as),
            .pick_image => {
                const target = job.image orelse return false;
                const paths = (try native.dialog.open(arena, .{
                    .title = "选择图片",
                    .button = "选择",
                    .extensions = &.{ "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp" },
                })) orelse return false;
                if (paths.len == 0) return false;
                p.editor.acceptImage(target, paths[0]);
                p.editor.link_dialog.address.focus();
            },
            .close_tab, .close_window => {
                p.editor.bind(null);
                if (job.decision == .discard) p.state.discard() else try p.state.close();
                p.editor.deinit();
            },
        }
        return true;
    }

    fn save(p: *Page, arena: std.mem.Allocator, save_as: bool) !bool {
        if (p.state.path != null and !save_as) {
            try p.state.save();
        } else {
            const chosen = (try native.dialog.save(arena, .{
                .title = "另存为笔记",
                .button = "保存",
                .name = if (p.state.path) |path| std.fs.path.basename(path) else "未命名.md",
                .extensions = &extensions,
            })) orelse return false;
            const path = if (std.fs.path.extension(chosen).len == 0)
                try std.mem.concat(arena, u8, &.{ chosen, ".md" })
            else
                chosen;
            try p.state.saveAs(path);
        }
        return true;
    }

    pub fn content(p: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32) bool {
        const margin = ui.div(c).column().grow().hFull().p(workspace_inset);
        defer margin.end();
        const pane = ui.div(c).column().sizeFull().rounded(10).border(palette.hairline)
            .bg(palette.paper).clip();
        defer pane.end();
        if (p.notice.len != 0) ui.text(c, p.notice, .{ .color = roles.danger, .wrap = true });
        if (p.confirmation) |next| return p.confirm(c, roles, next);
        if (p.pending != null and p.pending.?.action != .pick_image) return false;

        const blocked = p.editor.popupOpen() or p.editor.inputComposing(c);
        var action = p.workspace(c, roles, palette, width - 2 * workspace_inset, blocked);
        if (p.pending == null) if (p.editor.takeImageRequest()) |target| {
            p.pending = .{ .action = .pick_image, .image = target };
            return true;
        };
        if (blocked or p.editor.popupOpen() or p.editor.inputComposing(c)) return false;
        if (c.input.ops.len == 0) {
            if (c.shortcut(.{ .ctrl = true, .key = 'o' })) action = .open;
            if (c.shortcut(.{ .ctrl = true, .key = 's' })) action = .save;
            if (c.shortcut(.{ .ctrl = true, .shift = true, .key = 's' })) action = .save_as;
        }
        return if (action) |intent| p.request(intent) else false;
    }

    fn workspace(p: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32, blocked: bool) ?Action {
        const row = ui.div(c).row().wFull().grow().clip();
        defer row.end();
        var action: ?Action = null;
        const show_sidebar = !p.sidebar_hidden;
        const list_width = @min(sidebar_width, @floor(width * 0.49));
        if (show_sidebar) {
            action = p.drawSidebar(c, roles, palette, list_width, blocked);
            ui.div(c).w(1).hFull().bg(palette.hairline).end();
        }
        const main = ui.div(c).column().grow().hFull().clip();
        defer main.end();
        if (p.header(c, roles, palette, blocked)) |intent| action = intent;
        if (p.state.document) |*doc| {
            p.editor.bind(doc);
            const editor_width = width - if (show_sidebar) list_width + 1 else 0;
            p.editor.before(c);
            p.editor.toolbarView(c, palette);
            {
                ui.keyInt(c, doc.target().identity.generation);
                const body = ui.div(c).column().wFull().grow().clip();
                defer body.end();
                p.editor.draw(c, palette, editor_width);
            }
            p.editor.overlays(c, palette);
            if (p.editor.notice.len != 0) ui.text(c, p.editor.notice, .{ .color = roles.danger, .wrap = true });
            p.status(c, roles, palette, editor_width);
        } else {
            const empty = ui.div(c).column().wFull().grow().center().gap(12);
            defer empty.end();
            Icon.empty.draw(c, 64, palette.ink_faint);
            ui.text(c, "暂无笔记", .{ .size = 14, .color = palette.ink_soft });
            ui.key(c, "empty-new-note");
            if (kit.button(c, "新建笔记", .{ .size = .sm }).clicked) action = .new;
        }
        return action;
    }

    fn header(p: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, blocked: bool) ?Action {
        const bar = ui.div(c).row().wFull().h(43).px(12).gap(8).itemsCenter();
        const toggle = iconButton(c, roles, .sidebar, if (p.sidebar_hidden) "展开笔记侧栏" else "收起笔记侧栏", !blocked);
        if (toggle.clicked) p.sidebar_hidden = !p.sidebar_hidden;
        if (p.state.document != null) {
            const name = ui.div(c).grow().clip();
            ui.text(c, p.title(), .{ .size = 13, .truncate = .ellipsis });
            name.end();
        } else ui.spacer(c);
        const more = iconButton(c, roles, .more, "笔记菜单", !blocked);
        if (more.clicked) p.menu_open = !p.menu_open;
        bar.end();
        ui.div(c).wFull().h(1).bg(palette.hairline).end();
        const items = [_]kit.MenuItem{
            .{ .label = "打开笔记", .shortcut = "Ctrl+O" },
            .{ .label = "保存笔记", .shortcut = "Ctrl+S" },
            .{ .label = "另存为笔记", .shortcut = "Ctrl+Shift+S" },
        };
        if (blocked) p.menu_open = false;
        const count: usize = if (p.state.document == null) 1 else items.len;
        const choice = kit.menu(c, "note-actions", &p.menu_open, more.rect, items[0..count], .{
            .placement = .bottom_end,
        }) orelse return null;
        return ([_]Action{ .open, .save, .save_as })[choice];
    }

    fn title(p: *const Page) []const u8 {
        return if (p.state.path) |path| std.fs.path.basename(path) else "无标题笔记";
    }

    fn drawSidebar(p: *const Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32, blocked: bool) ?Action {
        const sidebar = ui.div(c).column().w(width).hFull().clip();
        defer sidebar.end();
        var action: ?Action = null;
        {
            const bar = ui.div(c).row().wFull().h(43).center().gap(2);
            defer bar.end();
            if (iconButton(c, roles, .new_note, "新建文件", !blocked).clicked) action = .new;
            _ = iconButton(c, roles, .new_folder, "新建文件夹", false);
            _ = iconButton(c, roles, .sort, "排序", false);
            _ = iconButton(c, roles, .star, "显示收藏的笔记", false);
            _ = iconButton(c, roles, .search, "搜索", false);
        }
        ui.div(c).wFull().h(1).bg(palette.hairline).end();
        {
            const list = ui.div(c).column().wFull().grow();
            defer list.end();
            if (p.state.document == null) {
                _ = list.center();
                ui.text(c, "暂无笔记", .{ .size = 12, .color = palette.ink_soft });
            } else {
                const item = ui.div(c).row().wFull().h(30).px(12).gap(6).itemsCenter()
                    .bg(palette.chrome_hover).rounded(5).clip();
                defer item.end();
                ui.icon(c, "doc.text", .{ .size = 14, .color = palette.accent });
                const name = ui.div(c).grow().clip();
                defer name.end();
                ui.text(c, p.title(), .{ .size = 12, .color = palette.ink, .truncate = .ellipsis });
            }
        }
        const footer = ui.div(c).row().wFull().h(48).px(12).itemsCenter();
        defer footer.end();
        ui.key(c, "notes-import");
        const import_button = ui.div(c).row().h(28).maxW(width - 24).px(4).gap(8)
            .itemsCenter().rounded(6).border(palette.hairline).control();
        defer import_button.end();
        const hit = c.interact(import_button.index, .{ .focusable = !blocked });
        ui.access.describe(c, import_button.index, .{ .role = .button, .label = "导入笔记", .enabled = !blocked });
        if (!blocked and hit.hovered) _ = import_button.bg(roles.control_hover);
        if (hit.focus_visible) _ = import_button.border(roles.accent);
        Icon.new_note.draw(c, 13, palette.ink_soft);
        ui.text(c, "从此处导入 .md 文件", .{ .size = 12, .color = palette.ink_soft, .truncate = .ellipsis });
        if (!blocked and hit.clicked) {
            c.changed = true;
            action = .open;
        }
        return action;
    }

    fn status(p: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32) void {
        const row = ui.div(c).row().wFull().h(27).px(4).gap(4).itemsCenter();
        defer row.end();
        const rendered = p.editor.mode == .preview;
        const blocked = p.editor.popupOpen() or p.editor.inputComposing(c);
        if (statusButton(c, roles, if (rendered) "编辑源码" else "所见即所得", "</>", !rendered) and !blocked) {
            p.editor.toggle(.preview);
            if (p.editor.mode == .preview) c.focus = p.editor.live.field.last_id;
        }
        const info = ui.div(c).grow().clip();
        const name = if (p.state.path) |path| std.fs.path.basename(path) else "未命名.md";
        ui.text(c, if (p.state.isDirty()) c.print("{s} · 未保存", .{name}) else name, .{ .size = 11.5, .color = palette.ink_faint, .truncate = .ellipsis });
        info.end();
        p.editor.statusInfo(c, palette, width);
    }

    fn confirm(p: *Page, c: *ui.Context, roles: Roles, next: Action) bool {
        ui.text(c, "笔记有未保存的更改。", .{ .wrap = true });
        if (p.pending != null) return false;
        const choices = ui.div(c).row().wFull().wrapRows(4).gap(6);
        defer choices.end();
        if (button(c, roles, "保存并继续")) p.pending = .{ .action = next, .decision = .save };
        if (button(c, roles, "放弃更改")) p.pending = .{ .action = next, .decision = .discard };
        if (button(c, roles, "取消") or c.shortcut(.{ .key = ui.Shortcut.escape })) {
            p.confirmation = null;
            p.editor.focus(c);
            c.changed = true;
        }
        return p.pending != null;
    }
};

fn iconButton(c: *ui.Context, roles: Roles, icon: Icon, label: []const u8, enabled: bool) ui.Interaction {
    ui.key(c, @tagName(icon));
    const box = ui.div(c).size(26, 28).center().rounded(5).control().tooltip(label, .{});
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = enabled });
    if (!enabled) c.node(box.index).interactive = false;
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .enabled = enabled });
    if (enabled and hit.hovered) _ = box.bg(roles.control_hover);
    if (enabled and hit.focus_visible) _ = box.border(roles.accent);
    icon.draw(c, 16, roles.text_muted);
    if (enabled and hit.clicked) c.changed = true;
    return hit;
}

fn statusButton(c: *ui.Context, roles: Roles, label: []const u8, text: []const u8, selected: bool) bool {
    ui.key(c, text);
    const box = ui.div(c).h(24).px(6).center().rounded(4).control().tooltip(label, .{});
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = selected });
    if (hit.hovered or selected) _ = box.bg(roles.control_hover);
    if (hit.focused) _ = box.border(roles.accent);
    ui.text(c, text, .{ .size = 11.5, .color = if (selected) roles.accent else roles.text_muted });
    if (hit.clicked) c.changed = true;
    return hit.clicked;
}

fn button(c: *ui.Context, roles: Roles, label: []const u8) bool {
    return control(c, roles, .{ .label = label, .text = label });
}
