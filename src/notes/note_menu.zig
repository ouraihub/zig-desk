//! Actions for a saved library row or the currently open note (null).
const std = @import("std");
const native = @import("zig_kit_design").native;
const ui = native.ui;
const State = @import("state.zig").State;

pub const Kind = enum { generate, rename, external, favorite, markdown, remove };
pub const Action = struct { kind: Kind, index: ?usize };

pub fn draw(c: *ui.Context, open: *bool, anchor: ui.Rect, saved: bool, favorite: bool) ?Kind {
    const formats = [_]native.kit.MenuItem{
        .{ .label = "Markdown (.md)", .id = "markdown", .icon = "doc.text" },
    };
    const items = [_]native.kit.MenuItem{
        .{ .label = "生成笔记名称", .icon = "sparkles", .id = "generate" },
        .{ .label = "重命名", .icon = "pencil", .id = "rename" },
        .{ .label = "从外部打开", .icon = "folder", .id = "external", .disabled = !saved },
        .{ .label = if (favorite) "取消收藏" else "收藏笔记", .icon = "star", .id = "favorite" },
        .{ .label = "导出笔记到知识库", .icon = "doc.on.doc", .disabled = true },
        .{ .label = "导出", .icon = "square.and.arrow.up", .submenu = &formats },
        .{ .separator = true },
        .{ .label = "删除", .icon = "trash", .id = "remove", .danger = true },
    };
    var chosen: []const u8 = "";
    _ = native.kit.menu(c, "note-context", open, anchor, &items, .{ .width = 180, .chosen_id = &chosen });
    return std.meta.stringToEnum(Kind, chosen);
}

pub fn generatedName(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \t\r#>*`_-");
        if (name.len == 0) continue;
        var end = @min(name.len, 96);
        while (end < name.len and name[end] & 0xC0 == 0x80) end -= 1;
        return name[0..end];
    }
    return @import("library.zig").default_title;
}

pub fn exportMarkdown(s: *const State, arena: std.mem.Allocator, name: []const u8, bytes: []const u8) !void {
    const io = s.io orelse return error.NoIo;
    const chosen = (try native.dialog.save(arena, .{
        .title = "导出 Markdown",
        .button = "导出",
        .name = name,
        .extensions = &.{"md"},
    })) orelse return;
    const path = if (std.fs.path.extension(chosen).len == 0)
        try std.mem.concat(arena, u8, &.{ chosen, ".md" })
    else
        chosen;
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = false });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.link(io);
}

pub fn supportsExternal(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(extension, ".md") or
        std.ascii.eqlIgnoreCase(extension, ".markdown") or std.ascii.eqlIgnoreCase(extension, ".txt");
}

pub fn openExternal(io: std.Io, path: []const u8) !void {
    if (!supportsExternal(path)) return error.InvalidNotePath;
    if ((try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .file)
        return error.InvalidNotePath;
    if (!native.shell.openPath(path)) return error.OpenFailed;
}
