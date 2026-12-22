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
const extensions = [_][]const u8{ "md", "markdown", "txt" };

pub const Action = enum { new, open, save, save_as, close_tab, close_window, pick_image };
const Job = struct { action: Action, decision: enum { clean, save, discard } = .clean, image: ?Target = null };

pub const Page = struct {
    state: State = .{},
    editor: Editor = .{},
    confirmation: ?Action = null,
    pending: ?Job = null,
    notice: []const u8 = "",

    pub fn deinit(p: *Page) void {
        p.editor.deinit();
        p.state.deinit();
    }

    /// Opening the notes app starts with an empty library, not an implicit document.
    pub fn begin(p: *Page) void {
        p.notice = "";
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
        const pane = ui.div(c).column().grow().hFull().bg(palette.paper).clip();
        defer pane.end();
        if (p.notice.len != 0) ui.text(c, p.notice, .{ .color = roles.danger, .wrap = true });
        if (p.confirmation) |next| return p.confirm(c, roles, next);
        if (p.pending != null and p.pending.?.action != .pick_image) return false;

        var action: ?Action = null;
        if (p.state.document) |*doc| {
            p.editor.bind(doc);
            if (p.editor.live.caret == null) p.editor.live.activate(0);
            const workspace = ui.div(c).row().wFull().grow().clip();
            p.drawSidebar(c, roles, palette);
            const editor = ui.div(c).column().grow().hFull().clip();
            const title = ui.div(c).row().wFull().h(44).px(18).itemsCenter().border(palette.hairline);
            ui.icon(c, "doc.text", .{ .size = 15, .color = palette.ink_soft });
            ui.text(c, if (p.state.path) |path| std.fs.path.basename(path) else "无标题笔记", .{ .size = 13, .color = palette.ink });
            ui.spacer(c);
            ui.icon(c, "star", .{ .size = 16, .color = palette.ink_faint });
            ui.icon(c, "more-horizontal", .{ .size = 16, .color = palette.ink_faint });
            title.end();
            p.editor.before(c);
            p.editor.toolbarView(c, palette);
            ui.keyInt(c, doc.target().identity.generation);
            const body = ui.div(c).column().wFull().grow().clip();
            p.editor.draw(c, palette, width - 250);
            if (p.editor.live.field.last_id != 0 and p.editor.live.field.last_id <= std.math.maxInt(u32))
                ui.access.describe(c, @intCast(p.editor.live.field.last_id), .{ .role = .text_field, .label = "Markdown 正文" });
            body.end();
            p.editor.overlays(c, palette);
            if (p.editor.notice.len != 0) ui.text(c, p.editor.notice, .{ .color = roles.danger, .wrap = true });
            editor.end();
            workspace.end();
            if (p.pending == null) if (p.editor.takeImageRequest()) |target| {
                p.pending = .{ .action = .pick_image, .image = target };
                return true;
            };
            action = p.status(c, roles, palette, width - 250);
        } else {
            action = p.empty(c, roles, palette, width);
        }
        if (!p.editor.popupOpen() and !p.editor.inputComposing(c) and c.input.ops.len == 0) {
            if (c.shortcut(.{ .ctrl = true, .key = 'o' })) action = .open;
            if (c.shortcut(.{ .ctrl = true, .key = 's' })) action = .save;
            if (c.shortcut(.{ .ctrl = true, .shift = true, .key = 's' })) action = .save_as;
        }
        return if (action) |intent| p.request(intent) else false;
    }

    fn drawSidebar(_: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette) void {
        const sidebar = ui.div(c).column().w(250).hFull().border(roles.border_muted).bg(palette.paper_raised);
        const header = ui.div(c).row().wFull().h(44).px(16).gap(14).itemsCenter();
        for ([_]struct { label: []const u8, icon: []const u8 }{
            .{ .label = "新建笔记", .icon = "file-plus" },
            .{ .label = "新建文件夹", .icon = "folder-plus" },
            .{ .label = "排序笔记", .icon = "list-ordered" },
            .{ .label = "显示收藏笔记", .icon = "star" },
            .{ .label = "搜索笔记", .icon = "search" },
        }) |item| _ = control(c, roles, .{ .label = item.label, .icon = item.icon, .w = 25, .h = 25 });
        header.end();
        const list = ui.div(c).column().grow();
        const item = ui.div(c).row().wFull().h(30).px(12).gap(6).itemsCenter().bg(palette.chrome_hover).rounded(5).clip();
        defer item.end();
        ui.icon(c, "doc.text", .{ .size = 14, .color = palette.accent });
        const name = ui.div(c).grow().clip();
        ui.text(c, "无标题笔记", .{ .size = 12, .color = palette.ink, .truncate = .ellipsis });
        name.end();
        ui.icon(c, "more-horizontal", .{ .size = 14, .color = palette.ink_faint });
        list.end();
        const footer_actions = ui.div(c).row().wFull().h(30).px(14).gap(12).itemsCenter();
        _ = control(c, roles, .{ .label = "显示收藏笔记", .icon = "star", .w = 25, .h = 25 });
        _ = control(c, roles, .{ .label = "搜索笔记", .icon = "search", .w = 25, .h = 25 });
        footer_actions.end();
        const footer = ui.div(c).row().wFull().h(42).itemsCenter().justifyCenter();
        const hint = ui.div(c).row().h(28).px(8).gap(5).itemsCenter().rounded(6).bg(palette.paper).border(palette.hairline);
        ui.icon(c, "file-text", .{ .size = 13, .color = palette.ink_faint });
        ui.text(c, "拖拽 .md 文件或目录到此处导入", .{ .size = 11.5, .color = palette.ink_faint });
        hint.end();
        footer.end();
        sidebar.end();
    }

    fn empty(_: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32) ?Action {
        const shell = ui.div(c).row().wFull().grow().clip();
        defer shell.end();
        const sidebar = ui.div(c).column().w(250).hFull().border(roles.border_muted).bg(palette.paper_raised);
        const header = ui.div(c).row().wFull().h(44).px(16).gap(14).itemsCenter();
        var intent: ?Action = null;
        for ([_]struct { label: []const u8, icon: []const u8, action: ?Action }{
            .{ .label = "新建笔记", .icon = "file-plus", .action = .new },
            .{ .label = "新建文件夹", .icon = "folder-plus", .action = null },
            .{ .label = "排序笔记", .icon = "list-ordered", .action = null },
            .{ .label = "显示收藏笔记", .icon = "star", .action = null },
            .{ .label = "搜索笔记", .icon = "search", .action = null },
        }) |item| {
            if (control(c, roles, .{ .label = item.label, .icon = item.icon, .w = 25, .h = 25 })) {
                if (item.action) |action| intent = action;
            }
        }
        header.end();
        const empty_list = ui.div(c).column().wFull().grow().center();
        ui.text(c, "暂无笔记", .{ .size = 12, .color = palette.ink_soft });
        empty_list.end();
        const footer = ui.div(c).row().wFull().h(42).itemsCenter().justifyCenter();
        const hint = ui.div(c).row().h(28).px(8).gap(5).itemsCenter().rounded(6).bg(palette.paper).border(palette.hairline);
        ui.icon(c, "file-text", .{ .size = 13, .color = palette.ink_faint });
        ui.text(c, "拖拽 .md 文件或目录到此处导入", .{ .size = 11.5, .color = palette.ink_faint });
        hint.end();
        footer.end();
        sidebar.end();

        const main = ui.div(c).column().grow().hFull().clip();
        const main_header = ui.div(c).row().wFull().h(44).px(18).itemsCenter().border(palette.hairline);
        ui.icon(c, "panel-left", .{ .size = 15, .color = palette.ink_soft });
        ui.spacer(c);
        ui.icon(c, "more-horizontal", .{ .size = 16, .color = palette.ink_faint });
        main_header.end();
        const main_empty = ui.div(c).column().grow().itemsCenter().justifyCenter().gap(12);
        ui.icon(c, "inbox", .{ .size = 42, .color = palette.ink_faint });
        ui.text(c, "暂无笔记", .{ .size = 14, .color = palette.ink_soft });
        if (button(c, roles, "新建笔记")) intent = .new;
        main_empty.end();
        main.end();
        _ = width;
        return intent;
    }

    fn status(p: *Page, c: *ui.Context, roles: Roles, palette: *const design.yoru.Palette, width: f32) ?Action {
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
        return null;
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
