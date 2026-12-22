//! Native Markdown preview, source editing and file actions.
const std = @import("std");
const design = @import("zig_kit_design");
const native = design.native;
const ui = native.ui;
const Roles = design.theme.Roles;
const control = @import("../launcher_controls.zig").control;
const Editor = @import("editor_view.zig").Editor;
const State = @import("state.zig").State;
const extensions = [_][]const u8{ "md", "markdown", "txt" };

pub const Action = enum { open, save, save_as, close_tab, close_window };
const Job = struct { action: Action, decision: enum { clean, save, discard } = .clean };

pub const Page = struct {
    state: State = .{},
    editor: Editor = .{},
    editing_source: bool = false,
    confirmation: ?Action = null,
    pending: ?Job = null,
    notice: []const u8 = "",

    pub fn deinit(p: *Page) void {
        p.editor.field.deinit();
        p.state.deinit();
    }

    /// The launcher only calls this for a new tab, never when focusing one.
    pub fn begin(p: *Page) void {
        p.state.create() catch {
            p.notice = "无法新建笔记。";
            return;
        };
        p.notice = "";
        p.editing_source = true;
    }

    /// Returns true when the host must enqueue dispatch, after the view returns.
    pub fn request(p: *Page, action: Action) bool {
        if (p.pending != null or p.confirmation != null or p.editor.composing) return false;
        switch (action) {
            .open, .close_tab, .close_window => if (p.state.isDirty()) {
                p.confirmation = action;
                return false;
            },
            .save, .save_as => if (p.state.document == null) return false,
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
            // The pending view omits the field, so the window can clear its focus.
            if (p.editing_source and p.state.document != null and p.confirmation == null)
                p.editor.field.focus();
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
            .open => {
                const paths = (try native.dialog.open(arena, .{
                    .title = "打开笔记",
                    .button = "打开",
                    .extensions = &extensions,
                })) orelse return false;
                if (paths.len == 0) return false;
                if (job.decision == .discard) try p.state.openDiscarding(paths[0]) else try p.state.open(paths[0]);
                p.editing_source = false;
            },
            .save, .save_as => return p.save(arena, job.action == .save_as),
            .close_tab, .close_window => {
                if (job.decision == .discard) p.state.discard() else try p.state.close();
                p.editor.field.deinit();
                p.editor = .{};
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

    pub fn content(p: *Page, c: *ui.Context, roles: Roles) bool {
        const pane = ui.div(c).column().grow().hFull().p(16).gap(8).clip();
        defer pane.end();
        var action: ?Action = null;
        const blocked = p.pending != null or p.confirmation != null;
        {
            const bar = ui.div(c).row().wFull().wrapRows(4).itemsCenter().gap(6);
            defer bar.end();
            if (!blocked) {
                if (button(c, roles, "打开笔记")) action = .open;
                if (p.state.document != null) {
                    if (button(c, roles, "保存笔记")) action = .save;
                    if (button(c, roles, "另存为笔记")) action = .save_as;
                    if (button(c, roles, if (p.editing_source) "预览 Markdown" else "编辑源码") and !p.editor.composing) {
                        p.editing_source = !p.editing_source;
                        if (p.editing_source) p.editor.field.focus();
                    }
                }
            }
            if (p.state.document != null) {
                const name = if (p.state.path) |path| std.fs.path.basename(path) else "未命名.md";
                ui.text(c, c.print("{s}{s}", .{ name, if (p.state.isDirty()) " · 未保存" else "" }), .{
                    .color = roles.text_muted,
                    .truncate = .ellipsis,
                });
            }
        }
        if (p.notice.len != 0) ui.text(c, p.notice, .{ .color = roles.danger, .wrap = true });
        if (p.confirmation) |next| {
            ui.text(c, "笔记有未保存的更改。", .{ .wrap = true });
            if (p.pending == null) {
                const choices = ui.div(c).row().wFull().wrapRows(4).gap(6);
                defer choices.end();
                if (button(c, roles, "保存并继续")) p.pending = .{ .action = next, .decision = .save };
                if (button(c, roles, "放弃更改")) p.pending = .{ .action = next, .decision = .discard };
                if (button(c, roles, "取消") or c.shortcut(.{ .key = ui.Shortcut.escape })) {
                    p.confirmation = null;
                    p.editor.field.focus();
                    c.changed = true;
                }
                return p.pending != null;
            }
            return false;
        }
        if (blocked) return false;
        if (!p.editor.composing and c.input.ops.len == 0) {
            if (c.shortcut(.{ .ctrl = true, .key = 'o' })) action = .open;
            if (c.shortcut(.{ .ctrl = true, .key = 's' })) action = .save;
            if (c.shortcut(.{ .ctrl = true, .shift = true, .key = 's' })) action = .save_as;
        }
        if (p.state.document) |*doc| {
            if (p.editing_source) {
                const lines: u16 = @intFromFloat(std.math.clamp(@floor((c.size.h - c.title_bar_height - 96) / 23), 3, 4096));
                p.editor.draw(c, doc, lines) catch {
                    p.notice = "无法提交编辑，正文已保留。";
                };
            } else {
                const preview = ui.div(c).column().wFull().grow().scrollY().clip();
                defer preview.end();
                drawPreview(c, roles, doc.text());
            }
        }
        return if (action) |intent| p.request(intent) else false;
    }
};

fn drawPreview(c: *ui.Context, roles: Roles, text: []const u8) void {
    // The native renderer lays out one rich-text node; bound its per-frame work.
    const limit = 64 * 1024;
    const end = if (text.len > limit)
        std.mem.lastIndexOfScalar(u8, text[0..limit], '\n') orelse
            @import("zig_kit_note").position.floor(text, limit)
    else
        text.len;
    ui.markdown.view(c, text[0..end], .{
        .color = roles.text_default,
        .size = 16,
        .line_height = 25,
        .wrap = true,
    }, .{ .code_background = roles.control_hover });
    if (end != text.len) ui.text(c, "预览仅显示开头，完整内容可在源码中查看。", .{
        .color = roles.text_muted,
        .wrap = true,
    });
}

fn button(c: *ui.Context, roles: Roles, label: []const u8) bool {
    return control(c, roles, .{ .label = label, .text = label });
}
