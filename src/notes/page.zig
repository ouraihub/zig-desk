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
const catalog = @import("library.zig");
const Library = catalog.Library;
const note_menu = @import("note_menu.zig");
const chrome = @import("chrome.zig");
const Sidebar = @import("sidebar.zig").Sidebar;
const kit = native.kit;
const extensions = [_][]const u8{ "md", "markdown", "txt" };
const workspace_inset = 4;
const sidebar_width = 170;

pub const Action = union(enum) {
    new,
    open,
    open_entry: usize,
    create_folder,
    toggle_favorite: usize,
    toggle_draft_favorite,
    note_action: note_menu.Action,
    save,
    save_as,
    close_tab,
    close_window,
    pick_image: Target,
};
const Job = struct { action: Action, decision: enum { clean, save, discard } = .clean };

pub const Page = struct {
    state: State = .{},
    editor: Editor = .{},
    confirmation: ?Action = null,
    pending: ?Job = null,
    pending_rename: ?note_menu.Action = null,
    notice: []const u8 = "",
    library: Library = .{},
    library_unavailable: bool = false,
    sidebar: Sidebar = .{},
    sidebar_hidden: bool = false,
    menu_open: bool = false,
    draft_folder: ?usize = null,
    draft_favorite: bool = false,
    draft_title: ?[]const u8 = null,

    pub fn deinit(p: *Page) void {
        p.editor.deinit();
        p.state.deinit();
        p.sidebar.deinit();
        p.library.deinit();
        p.clearDraftTitle();
    }

    /// Opening the notes app shows the library without creating a document.
    pub fn begin(p: *Page) void {
        p.notice = "";
        p.menu_open = false;
        p.sidebar.dismissNoteMenu();
        p.clearDraftTitle();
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
            .open_entry => |i| {
                if (p.state.path) |path| {
                    if (catalog.samePath(path, p.library.entries.items[i].path)) return false;
                }
                if (p.state.isDirty()) {
                    p.confirmation = action;
                    return false;
                }
            },
            .new, .open, .close_tab, .close_window => if (p.state.isDirty()) {
                p.confirmation = action;
                return false;
            },
            .save, .save_as => if (p.state.document == null) return false,
            .create_folder, .toggle_favorite, .toggle_draft_favorite => {},
            .note_action => |item| if (item.kind == .remove) {
                p.confirmation = action;
                return false;
            },
            .pick_image => return false,
        }
        p.pending = .{ .action = action };
        return true;
    }

    pub fn queueRenameOutside(p: *Page, c: *ui.Context) bool {
        if (p.pending != null or p.pending_rename != null or p.confirmation != null or
            p.editor.popupOpen() or p.editor.inputComposing(c)) return false;
        p.pending_rename = p.sidebar.renameOutside(c) orelse return false;
        return true;
    }

    pub fn queueFailed(p: *Page) void {
        p.pending = null;
        p.pending_rename = null;
        p.notice = "无法排入笔记操作，请重试。";
    }

    /// Flush before an action from the same click can replace the document.
    pub fn flushRename(p: *Page) bool {
        const item = p.pending_rename orelse return true;
        p.pending_rename = null;
        if (p.run(.{ .action = .{ .note_action = item } })) return true;
        p.pending = null;
        p.confirmation = null;
        if (p.sidebar.rename_open) p.sidebar.rename_input.focus();
        return false;
    }

    /// Runs on the owning thread outside rendering. Only close intents return to the shell.
    pub fn dispatch(p: *Page) ?Action {
        if (!p.flushRename()) return null;
        const job = p.pending orelse return null;
        defer {
            p.pending = null;
            switch (job.action) {
                .new, .open, .open_entry, .save, .save_as => {
                    if (p.state.document != null and p.confirmation == null) p.focusDocument();
                },
                else => {},
            }
        }
        if (!p.run(job)) return null;
        p.confirmation = null;
        return if (job.action == .close_tab or job.action == .close_window) job.action else null;
    }

    fn run(p: *Page, job: Job) bool {
        p.notice = "";
        return p.perform(job) catch |err| {
            p.notice = switch (err) {
                error.ExternalChange => "原文件已变更或移除，请另存为。",
                error.PathAlreadyExists => if (job.action == .create_folder)
                    "同名文件或文件夹已存在。"
                else
                    "文件已存在，请选择新文件名。",
                error.InvalidFolderName => "请输入有效的文件夹名称，不能包含路径分隔符或保留名称。",
                error.InvalidFolder, error.UnsafeNotesPath => "此文件夹已不可用，请返回笔记库。",
                error.NotesUnavailable => "笔记库不可用，无法创建文件夹。",
                error.FolderRollbackFailed => "文件夹已创建，但登记失败且无法撤销，请检查笔记目录。",
                error.InvalidTitle => "请输入有效的笔记名称（最多 255 字节）。",
                error.OpenFailed => "无法使用系统默认应用打开这份笔记。",
                error.FileTooBig => "文件超过 16 MiB。",
                error.InvalidUtf8 => "文件不是有效的 UTF-8。",
                else => "笔记操作失败，请检查路径、权限或可用内存。",
            };
            return false;
        };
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
                p.draft_folder = p.sidebar.folder;
                p.draft_favorite = false;
                p.clearDraftTitle();
                p.sidebar.dismissNoteMenu();
                p.sidebar.resetFilters();
                p.editor.live.activate(0);
            },
            .open => {
                const paths = (try native.dialog.open(arena, .{
                    .title = "打开笔记",
                    .button = "打开",
                    .directory = p.folderPath(p.sidebar.folder),
                    .extensions = &extensions,
                })) orelse return false;
                if (paths.len == 0) return false;
                try p.openDocument(paths[0], job.decision == .discard);
                p.trackFile(false);
            },
            .open_entry => |i| try p.openDocument(p.library.entries.items[i].path, job.decision == .discard),
            .create_folder => {
                try p.library.createFolder(p.sidebar.folder, p.sidebar.folder_name.text());
                p.sidebar.folder_name.clear();
                p.sidebar.creating = false;
                p.sidebar.resetFilters();
            },
            .toggle_favorite => |i| try p.library.toggleFavorite(i),
            .toggle_draft_favorite => p.draft_favorite = !p.draft_favorite,
            .note_action => |item| try p.performNoteAction(arena, item),
            .save, .save_as => return p.save(arena, job.action == .save_as),
            .pick_image => |target| {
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

    fn focusDocument(p: *Page) void {
        if (p.editor.mode == .preview) {
            if (p.editor.live.caret != null) p.editor.live.field.focus();
        } else p.editor.source_field.focus();
    }

    fn openDocument(p: *Page, path: []const u8, discard: bool) !void {
        if (discard) try p.state.openDiscarding(path) else try p.state.open(path);
        p.bindDocument();
        p.sidebar.dismissNoteMenu();
        p.clearDraftTitle();
        p.draft_folder = null;
        p.draft_favorite = false;
        if (p.editor.text().len == 0) p.editor.live.activate(0);
    }

    fn clearDraftTitle(p: *Page) void {
        if (p.draft_title) |name| p.state.allocator.free(name);
        p.draft_title = null;
    }

    fn performNoteAction(p: *Page, arena: std.mem.Allocator, item: note_menu.Action) !void {
        const path = if (item.index) |i| p.library.entries.items[i].path else p.state.path;
        const current = if (item.index == null) p.state.document != null else if (p.state.path) |active|
            catalog.samePath(active, path.?)
        else
            false;
        if (item.index == null and !current) return error.NoDocument;
        switch (item.kind) {
            .favorite => if (item.index) |i| try p.library.toggleFavorite(i) else {
                p.draft_favorite = !p.draft_favorite;
            },
            .external => try note_menu.openExternal(p.state.io orelse return error.NoIo, path orelse return error.NoPath),
            .generate, .rename => {
                var other: State = .{ .allocator = arena, .io = p.state.io };
                defer other.deinit();
                const name = if (item.kind == .rename) p.sidebar.rename_input.text() else blk: {
                    if (!current) try other.open(path.?);
                    const doc = if (current) &p.state.document.? else &other.document.?;
                    break :blk note_menu.generatedName(doc.text());
                };
                if (item.index) |i| try p.library.renameNote(i, name) else {
                    const owned = try catalog.copyTitle(p.state.allocator, name);
                    p.clearDraftTitle();
                    p.draft_title = owned;
                }
                p.sidebar.dismissNoteMenu();
            },
            .markdown => {
                var other: State = .{ .allocator = arena, .io = p.state.io };
                defer other.deinit();
                if (!current) try other.open(path.?);
                const doc = if (current) &p.state.document.? else &other.document.?;
                try note_menu.exportMarkdown(&p.state, arena, if (path) |file| std.fs.path.stem(file) else "笔记", doc.text());
            },
            .remove => {
                if (item.index) |i| {
                    try p.library.removeNote(i);
                    if (p.sidebar.folder) |folder| {
                        if (folder > i) p.sidebar.folder = folder - 1;
                    }
                    if (p.draft_folder) |folder| {
                        if (folder > i) p.draft_folder = folder - 1;
                    }
                }
                p.sidebar.dismissNoteMenu();
                if (current) {
                    p.editor.deinit();
                    p.state.discard();
                    p.clearDraftTitle();
                }
            },
        }
    }

    fn folderPath(p: *const Page, folder: ?usize) []const u8 {
        return if (folder) |i| p.library.entries.items[i].path else p.library.base orelse "";
    }

    fn trackFile(p: *Page, saved: bool) void {
        if (p.library.base == null) return;
        const path = p.state.path.?;
        p.library.remember(path) catch {
            p.notice = if (saved) "笔记已保存，但未能加入笔记列表。" else "笔记已打开，但未能加入笔记列表。";
            return;
        };
        const index = p.library.find(path).?;
        if (p.draft_title) |name| {
            p.library.renameNote(index, name) catch {
                p.notice = "笔记已保存，但未能保存名称。再次保存可重试。";
                return;
            };
            p.clearDraftTitle();
        }
        if (!p.draft_favorite) return;
        p.library.setFavorite(index, true) catch {
            p.notice = "笔记已保存，但未能保存收藏状态。再次保存可重试。";
            return;
        };
        p.draft_favorite = false;
    }

    fn save(p: *Page, arena: std.mem.Allocator, save_as: bool) !bool {
        if (p.state.path != null and !save_as) {
            try p.state.save();
        } else {
            const chosen = (try native.dialog.save(arena, .{
                .title = "另存为笔记",
                .button = "保存",
                .directory = if (p.state.path) |path| std.fs.path.dirname(path) orelse "" else p.folderPath(p.draft_folder),
                .name = if (p.state.path) |path| std.fs.path.basename(path) else "未命名.md",
                .extensions = &extensions,
            })) orelse return false;
            const path = if (std.fs.path.extension(chosen).len == 0)
                try std.mem.concat(arena, u8, &.{ chosen, ".md" })
            else
                chosen;
            try p.state.saveAs(path);
        }
        p.trackFile(true);
        return true;
    }

    pub fn content(p: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32) bool {
        const margin = ui.div(c).column().grow().hFull().p(workspace_inset);
        defer margin.end();
        const pane = ui.div(c).column().sizeFull().rounded(10).border(palette.hairline)
            .bg(palette.paper).clip();
        defer pane.end();
        if (p.library_unavailable) {
            ui.text(c, "无法加载笔记库；仍可打开并编辑 Markdown 文件。", .{ .color = roles.danger, .wrap = true });
        }
        if (p.notice.len != 0) ui.text(c, p.notice, .{ .color = roles.danger, .wrap = true });
        if (p.confirmation) |next| return p.confirm(c, roles, next);
        if (p.pending != null and p.pending.?.action != .pick_image) return false;

        const blocked = p.editor.popupOpen() or p.editor.inputComposing(c);
        var action = p.workspace(c, roles, palette, width - 2 * workspace_inset, blocked);
        if (p.pending == null) if (p.editor.takeImageRequest()) |target| {
            p.pending = .{ .action = .{ .pick_image = target } };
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
            const doc_title = if (p.state.document != null) p.title() else null;
            // Keep the sidebar text field mounted while its own IME composition is active.
            const sidebar_blocked = blocked and
                (p.editor.popupOpen() or !p.sidebar.ownsFocus(c.focus));
            const intent = p.sidebar.draw(
                c,
                roles,
                palette,
                list_width,
                sidebar_blocked,
                &p.library,
                doc_title,
                p.state.path,
                p.draft_favorite,
                p.draft_folder,
            );
            if (intent) |selection| {
                action = switch (selection) {
                    .new => .new,
                    .open => .open,
                    .create_folder => .create_folder,
                    .open_entry => |i| .{ .open_entry = i },
                    .toggle_favorite => |i| .{ .toggle_favorite = i },
                    .toggle_draft_favorite => .toggle_draft_favorite,
                    .note_action => |item| .{ .note_action = item },
                };
            }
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
            chrome.status(c, roles, palette, &p.editor, editor_width, p.title(), p.state.isDirty());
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
        const toggle = chrome.iconButton(c, roles, .sidebar, if (p.sidebar_hidden) "展开笔记侧栏" else "收起笔记侧栏", !blocked);
        if (toggle.clicked) {
            p.sidebar_hidden = !p.sidebar_hidden;
            p.sidebar.dismissNoteMenu();
        }
        if (p.state.document != null) {
            const name = ui.div(c).grow().clip();
            ui.text(c, p.title(), .{ .size = 13, .truncate = .ellipsis });
            name.end();
        } else ui.spacer(c);
        const more = chrome.iconButton(c, roles, .more, "笔记菜单", !blocked);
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
        if (p.draft_title) |name| return name;
        const path = p.state.path orelse return "无标题笔记";
        if (p.library.find(path)) |i| {
            if (p.library.entries.items[i].title) |name| return name;
        }
        return std.fs.path.basename(path);
    }

    fn confirm(p: *Page, c: *ui.Context, roles: Roles, next: Action) bool {
        const deleting = next == .note_action;
        const message = if (!deleting) "笔记有未保存的更改。" else if (next.note_action.index != null or p.state.path != null)
            "要移除此笔记吗？原文件保留，未保存的改动会被丢弃。"
        else
            "要删除这份未保存的笔记吗？";
        ui.text(c, message, .{ .wrap = true });
        if (p.pending != null) return false;
        const choices = ui.div(c).row().wFull().wrapRows(4).gap(6);
        defer choices.end();
        if (deleting) {
            if (kit.button(c, "确认删除", .{ .variant = .danger }).clicked)
                p.pending = .{ .action = next, .decision = .discard };
        } else {
            for ([_][]const u8{ "保存并继续", "放弃更改" }, [_]@FieldType(Job, "decision"){ .save, .discard }) |label, decision| {
                if (control(c, roles, .{ .label = label, .text = label }))
                    p.pending = .{ .action = next, .decision = decision };
            }
        }
        if (control(c, roles, .{ .label = "取消", .text = "取消" }) or c.shortcut(.{ .key = ui.Shortcut.escape })) {
            p.confirmation = null;
            if (p.state.document != null) p.editor.focus(c);
            c.changed = true;
        }
        return p.pending != null;
    }
};
