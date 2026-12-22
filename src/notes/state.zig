//! Owns the desktop's single Markdown document and its last saved bytes.
const std = @import("std");
const Document = @import("zig_kit_note").Document;
const Dir = std.Io.Dir;
const File = std.Io.File;

pub const State = struct {
    allocator: std.mem.Allocator = std.heap.page_allocator,
    io: ?std.Io = null,
    document: ?Document = null,
    path: ?[]const u8 = null,
    saved: []const u8 = &.{},
    saved_revision: u64 = 0,
    generation: u64 = 0,

    pub fn isDirty(s: *const State) bool {
        const doc = if (s.document) |*doc| doc else return false;
        return doc.target().revision != s.saved_revision and !std.mem.eql(u8, doc.text(), s.saved);
    }

    pub fn create(s: *State) !void {
        if (s.isDirty()) return error.Dirty;
        try s.createDiscarding();
    }

    pub fn createDiscarding(s: *State) !void {
        const doc = try s.newDocument("");
        s.install(doc, null, &.{});
    }

    pub fn open(s: *State, path: []const u8) !void {
        if (s.isDirty()) return error.Dirty;
        try s.openDiscarding(path);
    }

    pub fn openDiscarding(s: *State, path: []const u8) !void {
        const io = s.io orelse return error.NoIo;
        try validatePath(path);
        if ((try Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .file)
            return error.NotRegularFile;
        const file = try openFile(io, .cwd(), path);
        defer file.close(io);
        const before = try file.stat(io);
        if (before.kind != .file) return error.NotRegularFile;
        if (before.size > Document.max_text_bytes) return error.FileTooBig;
        const bytes = try s.allocator.alloc(u8, @intCast(before.size));
        errdefer s.allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.ExternalChange;
        try checkUnchanged(io, .cwd(), path, before);
        const owned_path = try s.allocator.dupe(u8, path);
        errdefer s.allocator.free(owned_path);
        const doc = try s.newDocument(bytes);
        s.install(doc, owned_path, bytes);
    }

    pub fn save(s: *State) !void {
        const path = s.path orelse return error.NoPath;
        try s.saveTo(path, true);
    }

    pub fn saveAs(s: *State, path: []const u8) !void {
        try validatePath(path);
        const owned_path = try s.allocator.dupe(u8, path);
        errdefer s.allocator.free(owned_path);
        try s.saveTo(owned_path, false);
        if (s.path) |old| s.allocator.free(old);
        s.path = owned_path;
    }

    fn saveTo(s: *State, path: []const u8, replace: bool) !void {
        const io = s.io orelse return error.NoIo;
        const doc = if (s.document) |*doc| doc else return error.NoDocument;
        const bytes = doc.text();
        if (bytes.len > Document.max_text_bytes) return error.FileTooBig;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        const new_saved = if (s.isDirty()) try s.allocator.dupe(u8, bytes) else null;
        errdefer if (new_saved) |saved| s.allocator.free(saved);
        var stage = Dir.cwd().createFileAtomic(io, path, .{ .replace = replace }) catch |err| {
            return if (replace) conflictError(err) else err;
        };
        defer stage.deinit(io);
        try stage.file.writeStreamingAll(io, bytes);
        try stage.file.sync(io);
        if (replace) {
            replaceOriginal(io, &stage, s.saved) catch |err| return conflictError(err);
        } else {
            try stage.link(io);
        }
        if (new_saved) |saved| {
            s.allocator.free(s.saved);
            s.saved = saved;
        }
        s.saved_revision = doc.target().revision;
    }

    pub fn close(s: *State) !void {
        if (s.isDirty()) return error.Dirty;
        s.discard();
    }

    pub fn discard(s: *State) void {
        if (s.document) |*doc| doc.deinit();
        if (s.path) |path| s.allocator.free(path);
        s.allocator.free(s.saved);
        s.document = null;
        s.path = null;
        s.saved = &.{};
    }

    pub fn deinit(s: *State) void {
        s.discard();
    }

    fn newDocument(s: *const State, bytes: []const u8) !Document {
        return Document.init(s.allocator, .{ .id = 1, .generation = s.generation + 1 }, bytes);
    }

    fn install(s: *State, doc: Document, path: ?[]const u8, saved: []const u8) void {
        s.discard();
        s.generation += 1;
        s.document = doc;
        s.path = path;
        s.saved = saved;
        s.saved_revision = doc.target().revision;
    }
};

fn validatePath(path: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidUtf8;
    if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null or
        std.fs.path.isSep(path[path.len - 1])) return error.BadPathName;
    if (@import("builtin").os.tag == .windows and std.fs.path.parsePathWindows(u8, path).kind == .rooted)
        return error.BadPathName;
}

fn openFile(io: std.Io, dir: Dir, path: []const u8) !File {
    return dir.openFile(io, path, .{ .allow_directory = false, .follow_symlinks = false });
}

fn checkUnchanged(io: std.Io, dir: Dir, path: []const u8, before: File.Stat) !void {
    const current = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (current.kind != .file or current.inode != before.inode or current.size != before.size or
        current.mtime.nanoseconds != before.mtime.nanoseconds or current.ctime.nanoseconds != before.ctime.nanoseconds)
        return error.ExternalChange;
}

fn conflictError(err: anyerror) anyerror {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop, error.WouldBlock => error.ExternalChange,
        else => err,
    };
}

fn replaceOriginal(io: std.Io, stage: *File.Atomic, saved: []const u8) !void {
    if ((try stage.dir.statFile(io, stage.dest_sub_path, .{ .follow_symlinks = false })).kind != .file)
        return error.ExternalChange;
    const file = try stage.dir.openFile(io, stage.dest_sub_path, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer file.close(io);
    const before = try file.stat(io);
    if (before.kind != .file or before.size != saved.len) return error.ExternalChange;
    var buffer: [16 * 1024]u8 = undefined;
    var offset: usize = 0;
    while (offset < saved.len) {
        const chunk = buffer[0..@min(buffer.len, saved.len - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len or
            !std.mem.eql(u8, chunk, saved[offset..][0..chunk.len])) return error.ExternalChange;
        offset += chunk.len;
    }
    // The portable rename API cannot compare-and-swap against an uncooperative writer.
    try checkUnchanged(io, stage.dir, stage.dest_sub_path, before);
    try stage.replace(io);
}

test "note conflict, exclusive Save As, undo and reopen preserve bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const original = try std.fs.path.join(t.allocator, &.{ dir, "original.md" });
    defer t.allocator.free(original);
    const copy = try std.fs.path.join(t.allocator, &.{ dir, "copy.md" });
    defer t.allocator.free(copy);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "original.md", .data = "旧稿\r\n" });
    var state: State = .{ .allocator = t.allocator, .io = t.io };
    defer state.deinit();
    try state.open(original);
    const doc = &state.document.?;
    _ = try doc.typeText(doc.target(), "# ");
    try t.expectError(error.Dirty, state.close());
    try t.expectError(error.Dirty, state.create());
    try t.expectError(error.Dirty, state.open(copy));
    try t.expectError(error.FileNotFound, state.openDiscarding(copy));
    {
        const large = try tmp.dir.createFile(t.io, "original.md", .{});
        defer large.close(t.io);
        try large.setLength(t.io, Document.max_text_bytes + 1);
    }
    try t.expectError(error.FileTooBig, state.openDiscarding(original));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "original.md", .data = "\xff" });
    try t.expectError(error.InvalidUtf8, state.openDiscarding(original));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "original.md", .data = "外改\r\n" });
    try t.expectError(error.ExternalChange, state.save());
    try t.expectError(error.PathAlreadyExists, state.saveAs(original));
    try t.expect(state.isDirty());
    try t.expectEqualStrings(original, state.path.?);
    try t.expectEqualStrings("# 旧稿\r\n", doc.text());
    try state.saveAs(copy);
    try t.expect(!state.isDirty());
    _ = try doc.typeText(doc.target(), "!");
    try t.expect(state.isDirty());
    _ = doc.undo() orelse return error.ExpectedUndo;
    try t.expect(!state.isDirty());
    _ = doc.redo() orelse return error.ExpectedRedo;
    try state.save();
    try state.close();
    try state.open(copy);
    try t.expectEqualStrings("# !旧稿\r\n", state.document.?.text());
    try state.open(original);
    try t.expectEqualStrings("外改\r\n", state.document.?.text());
    try state.create();
    const untitled = &state.document.?;
    _ = try untitled.typeText(untitled.target(), "unsaved");
    try t.expectError(error.NoPath, state.save());
    state.discard();
    try t.expect(state.document == null and state.path == null and !state.isDirty());
}
