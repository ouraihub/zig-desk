//! Desk-owned note and folder metadata. No document I/O or filesystem scan.
const std = @import("std");
const windows = std.os.windows;
const native_os = @import("builtin").os.tag;
const is_windows = native_os == .windows;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Allocator = std.mem.Allocator;
const fs_path = std.fs.path;
const notes_name = "notes";
const catalog_name = "notes-library.json";
const max_catalog_bytes = 1024 * 1024;

pub const Entry = struct {
    path: []const u8,
    folder: bool,
    favorite: bool,
    title: ?[]const u8 = null,
};

pub const Library = struct {
    entries: std.ArrayList(Entry) = .empty,
    base: ?[]const u8 = null,
    allocator: Allocator = std.heap.page_allocator,
    storage: ?Storage = null,

    const Storage = struct { io: std.Io, root: Dir };

    /// Owns paths and entries; borrows Data.root until deinit. Only the owner mutates it.
    pub fn load(l: *Library, io: std.Io, a: Allocator, root: Dir) !void {
        var next: Library = .{ .allocator = a, .storage = .{ .io = io, .root = root } };
        errdefer next.deinit();
        var absolute: [Dir.max_path_bytes]u8 = undefined;
        const len = try root.realPath(io, &absolute);
        if (!validNotePath(absolute[0..len])) return error.UnsafeNotesPath;
        next.base = try fs_path.join(a, &.{ absolute[0..len], notes_name });
        try next.readCatalog(io, root);
        const notes = openDirectory(io, root, notes_name) catch |err| switch (err) {
            error.FileNotFound => createDirectory(io, root, notes_name, false) catch |create_err|
                switch (create_err) {
                    error.PathAlreadyExists => try openDirectory(io, root, notes_name),
                    else => return create_err,
                },
            else => return err,
        };
        notes.close(io);
        l.deinit();
        l.* = next;
    }

    pub fn deinit(l: *Library) void {
        const a = l.allocator;
        for (l.entries.items) |entry| {
            a.free(entry.path);
            if (entry.title) |title| a.free(title);
        }
        l.entries.deinit(a);
        if (l.base) |base| a.free(base);
        l.* = .{};
    }

    pub fn find(l: *const Library, path: []const u8) ?usize {
        for (l.entries.items, 0..) |entry, i| if (samePath(entry.path, path)) return i;
        return null;
    }

    /// Register a file only after the editor successfully opened or saved it.
    pub fn remember(l: *Library, path: []const u8) !void {
        const storage = l.storage orelse return;
        if (!validNotePath(path)) return error.InvalidNotePath;
        if (l.find(path)) |i| {
            if (l.entries.items[i].folder) return error.PathAlreadyExists;
            return;
        }
        try l.entries.ensureUnusedCapacity(l.allocator, 1);
        const owned = try l.allocator.dupe(u8, path);
        errdefer l.allocator.free(owned);
        l.entries.appendAssumeCapacity(.{ .path = owned, .folder = false, .favorite = false });
        errdefer _ = l.entries.pop();
        try l.persist(storage);
    }

    pub fn createFolder(l: *Library, parent: ?usize, name: []const u8) !void {
        const storage = l.storage orelse return error.NotesUnavailable;
        if (!validFolderName(name)) return error.InvalidFolderName;
        const base = l.base.?;
        const dir_path = if (parent) |i| blk: {
            if (i >= l.entries.items.len or !l.entries.items[i].folder) return error.InvalidFolder;
            break :blk l.entries.items[i].path;
        } else base;
        const owned = try fs_path.join(l.allocator, &.{ dir_path, name });
        errdefer l.allocator.free(owned);
        if (owned.len >= Dir.max_path_bytes) return error.NameTooLong;
        if (l.find(owned) != null) return error.PathAlreadyExists;
        try l.entries.ensureUnusedCapacity(l.allocator, 1);

        const io = storage.io;
        var dir = try openDirectory(io, storage.root, notes_name);
        defer dir.close(io);
        var ancestors: std.ArrayList(Dir) = .empty;
        defer {
            Dir.closeMany(io, ancestors.items);
            ancestors.deinit(l.allocator);
        }
        if (parent != null) {
            const relative = dir_path[base.len + 1 ..];
            try ancestors.ensureTotalCapacity(l.allocator, std.mem.count(u8, relative, fs_path.sep_str) + 1);
            var parts = std.mem.splitScalar(u8, relative, fs_path.sep);
            while (parts.next()) |part| {
                const next = try openDirectory(io, dir, part);
                ancestors.appendAssumeCapacity(dir);
                dir = next;
            }
        }
        const created = try createDirectory(io, dir, name, true);
        defer created.close(io);

        l.entries.appendAssumeCapacity(.{ .path = owned, .folder = true, .favorite = false });
        errdefer _ = l.entries.pop();
        l.persist(storage) catch |err| {
            try rollbackDirectory(io, dir, name, created);
            return err;
        };
    }

    pub fn toggleFavorite(l: *Library, i: usize) !void {
        if (i >= l.entries.items.len) return error.InvalidEntry;
        try l.setFavorite(i, !l.entries.items[i].favorite);
    }

    pub fn setFavorite(l: *Library, i: usize, value: bool) !void {
        const storage = l.storage orelse return error.NotesUnavailable;
        if (i >= l.entries.items.len) return error.InvalidEntry;
        const entry = &l.entries.items[i];
        const old = entry.favorite;
        if (old == value) return;
        entry.favorite = value;
        errdefer entry.favorite = old;
        try l.persist(storage);
    }

    pub fn renameNote(l: *Library, i: usize, title: []const u8) !void {
        const storage = l.storage orelse return error.NotesUnavailable;
        if (i >= l.entries.items.len or l.entries.items[i].folder) return error.InvalidEntry;
        const owned = try copyTitle(l.allocator, title);
        errdefer l.allocator.free(owned);
        const entry = &l.entries.items[i];
        const old = entry.title;
        entry.title = owned;
        errdefer entry.title = old;
        try l.persist(storage);
        if (old) |previous| l.allocator.free(previous);
    }

    pub fn removeNote(l: *Library, i: usize) !void {
        const storage = l.storage orelse return error.NotesUnavailable;
        if (i >= l.entries.items.len or l.entries.items[i].folder) return error.InvalidEntry;
        const entry = l.entries.orderedRemove(i);
        errdefer l.entries.insertAssumeCapacity(i, entry);
        try l.persist(storage);
        l.allocator.free(entry.path);
        if (entry.title) |title| l.allocator.free(title);
    }

    fn readCatalog(l: *Library, io: std.Io, root: Dir) !void {
        if (!try hasCatalog(io, root)) return;
        const file = openCatalog(io, root) catch |err| switch (err) {
            error.IsDir, error.SymLinkLoop => return error.InvalidCatalog,
            else => return err,
        };
        defer file.close(io);
        const st = try file.stat(io);
        if (st.kind != .file) return error.InvalidCatalog;
        if (st.size > max_catalog_bytes) return error.CatalogTooLarge;
        const bytes = try l.allocator.alloc(u8, @intCast(st.size));
        defer l.allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len or
            try file.length(io) != bytes.len) return error.InvalidCatalog;
        const parsed = std.json.parseFromSlice([]Entry, l.allocator, bytes, .{}) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidCatalog;
        };
        defer parsed.deinit();
        try l.entries.ensureTotalCapacity(l.allocator, parsed.value.len);
        for (parsed.value) |entry| {
            const path = if (entry.folder) blk: {
                var parts = std.mem.splitScalar(u8, entry.path, fs_path.sep);
                while (parts.next()) |part| if (!validFolderName(part)) return error.InvalidCatalog;
                break :blk try fs_path.join(l.allocator, &.{ l.base.?, entry.path });
            } else blk: {
                if (!validNotePath(entry.path)) return error.InvalidCatalog;
                break :blk try l.allocator.dupe(u8, entry.path);
            };
            errdefer l.allocator.free(path);
            if (path.len >= Dir.max_path_bytes or l.find(path) != null) return error.InvalidCatalog;
            const title = if (entry.title) |label| try copyTitle(l.allocator, label) else null;
            l.entries.appendAssumeCapacity(.{
                .path = path,
                .folder = entry.folder,
                .favorite = entry.favorite,
                .title = title,
            });
        }
    }

    fn persist(l: *const Library, storage: Storage) !void {
        const io = storage.io;
        const root = storage.root;
        const replace = try hasCatalog(io, root);
        var stage = try root.createFileAtomic(io, catalog_name, .{ .replace = replace });
        defer stage.deinit(io);
        var buffer: [4096]u8 = undefined;
        var writer = stage.file.writerStreaming(io, &buffer);
        var json: std.json.Stringify = .{ .writer = &writer.interface };
        try json.beginArray();
        for (l.entries.items) |entry| {
            var stored = entry;
            if (entry.folder) stored.path = entry.path[l.base.?.len + 1 ..];
            try json.write(stored);
            if (writer.logicalPos() >= max_catalog_bytes) return error.CatalogTooLarge;
        }
        try json.endArray();
        try writer.flush();
        try stage.file.sync(io);
        if (replace) try stage.replace(io) else try stage.link(io);
    }
};

pub fn copyTitle(a: Allocator, value: []const u8) ![]const u8 {
    const title = std.mem.trim(u8, value, " \t");
    if (title.len == 0 or title.len > 255 or !std.unicode.utf8ValidateSlice(title))
        return error.InvalidTitle;
    for (title) |byte| if (byte < 32 or byte == 127) return error.InvalidTitle;
    return a.dupe(u8, title);
}

/// Compare expected UTF-8 paths without rewriting user-selected paths.
pub fn samePath(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (!is_windows) return false;
    var lhs = std.mem.splitAny(u8, a, "/\\");
    var rhs = std.mem.splitAny(u8, b, "/\\");
    while (lhs.next()) |part| {
        const other = rhs.next() orelse return false;
        if (std.ascii.eqlIgnoreCase(part, other)) continue;
        if (!std.unicode.wtf8ValidateSlice(part) or !std.unicode.wtf8ValidateSlice(other) or
            !windows.eqlIgnoreCaseWtf8(part, other)) return false;
    }
    return rhs.next() == null;
}

fn validNotePath(path: []const u8) bool {
    return path.len < Dir.max_path_bytes and fs_path.isAbsolute(path) and
        !fs_path.isSep(path[path.len - 1]) and std.mem.findScalar(u8, path, 0) == null and
        std.unicode.utf8ValidateSlice(path) and
        (!is_windows or fs_path.parsePathWindows(u8, path).kind != .rooted);
}

fn validFolderName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 * 3 or name[name.len - 1] == '.' or
        name[name.len - 1] == ' ' or std.mem.indexOfAny(u8, name, "<>:\"/\\|?*") != null)
        return false;
    for (name) |byte| if (byte < 32) return false;
    const units = std.unicode.calcUtf16LeLen(name) catch return false;
    if (units > 255 or (!is_windows and name.len > 255)) return false;

    const stem_end = std.mem.findScalar(u8, name, '.') orelse name.len;
    const stem = std.mem.trimEnd(u8, name[0..stem_end], " ");
    const eq = std.ascii.eqlIgnoreCase;
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CLOCK$", "CONIN$", "CONOUT$" }) |reserved| {
        if (eq(stem, reserved)) return false;
    }
    if (stem.len > 3 and (eq(stem[0..3], "COM") or eq(stem[0..3], "LPT"))) {
        const port = stem[3..];
        if ((port.len == 1 and port[0] >= '1' and port[0] <= '9') or
            eq(port, "¹") or eq(port, "²") or eq(port, "³")) return false;
    }
    return true;
}

fn hasCatalog(io: std.Io, root: Dir) !bool {
    const stat = root.statFile(io, catalog_name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    if (stat.kind != .file) return error.InvalidCatalog;
    return true;
}

fn openCatalog(io: std.Io, root: Dir) !File {
    if (!is_windows and @hasField(std.posix.O, "NONBLOCK") and native_os != .wasi) {
        // A raced replacement with a FIFO must not block before fstat rejects it.
        var flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true };
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        return .{
            .handle = try std.posix.openatZ(root.handle, catalog_name, flags, 0),
            .flags = .{ .nonblocking = true },
        };
    }
    return root.openFile(io, catalog_name, .{ .allow_directory = false, .follow_symlinks = false });
}

fn openDirectory(io: std.Io, parent: Dir, name: []const u8) !Dir {
    // Keep each ancestor open and deny write/delete sharing on Windows, so the
    // checked directory cannot be converted into a junction or moved under us.
    const dir = if (is_windows)
        try windowsDirectory(parent, name, .OPEN, false)
    else
        parent.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop => return error.UnsafeNotesPath,
            else => return err,
        };
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.UnsafeNotesPath;
    return dir;
}

fn createDirectory(io: std.Io, parent: Dir, name: []const u8, rollback: bool) !Dir {
    if (is_windows) return windowsDirectory(parent, name, .CREATE, rollback);
    try parent.createDir(io, name, .default_dir);
    return openDirectory(io, parent, name) catch |err| {
        parent.deleteDir(io, name) catch return error.FolderRollbackFailed;
        return err;
    };
}

fn windowsDirectory(
    parent: Dir,
    name: []const u8,
    disposition: windows.FILE.CREATE_DISPOSITION,
    rollback: bool,
) !Dir {
    // Dir.createDir does not set DONT_REPARSE. Keep the exact created handle
    // for rollback rather than reopening the name to delete it.
    var buffer: [255]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buffer, name) catch return error.InvalidFolderName;
    var path = windows.UNICODE_STRING.init(buffer[0..len]);
    var dir: Dir = .{ .handle = undefined };
    var status: windows.IO_STATUS_BLOCK = undefined;
    const result = windows.ntdll.NtCreateFile(
        &dir.handle,
        .{
            .STANDARD = .{ .SYNCHRONIZE = true, .RIGHTS = .{ .DELETE = rollback } },
            .SPECIFIC = .{ .FILE_DIRECTORY = .{ .READ_ATTRIBUTES = true, .TRAVERSE = true } },
        },
        &.{
            .RootDirectory = parent.handle,
            .ObjectName = &path,
            .Attributes = .{ .DONT_REPARSE = true },
        },
        &status,
        null,
        .{},
        .{ .READ = true },
        disposition,
        .{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
        null,
        0,
    );
    switch (result) {
        .SUCCESS => return dir,
        .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
        .OBJECT_NAME_INVALID => return error.InvalidFolderName,
        .OBJECT_PATH_NOT_FOUND, .OBJECT_NAME_NOT_FOUND => return error.FileNotFound,
        .ACCESS_DENIED => return error.AccessDenied,
        .SHARING_VIOLATION => return error.FileBusy,
        .NOT_A_DIRECTORY, .DIRECTORY_IS_A_REPARSE_POINT => return error.UnsafeNotesPath,
        .MEDIA_WRITE_PROTECTED => return error.ReadOnlyFileSystem,
        .DISK_FULL => return error.NoSpaceLeft,
        .IO_REPARSE_TAG_NOT_HANDLED, .REPARSE_POINT_NOT_RESOLVED, @fromBackingInt(@intCast(0xC000050B)) => return error.UnsafeNotesPath,
        else => return windows.unexpectedStatus(result),
    }
}

fn rollbackDirectory(
    io: std.Io,
    parent: Dir,
    name: []const u8,
    created: Dir,
) error{FolderRollbackFailed}!void {
    if (!is_windows) {
        const original = created.stat(io) catch return error.FolderRollbackFailed;
        const current = parent.statFile(io, name, .{ .follow_symlinks = false }) catch
            return error.FolderRollbackFailed;
        if (current.kind != .directory or current.inode != original.inode)
            return error.FolderRollbackFailed;
        parent.deleteDir(io, name) catch return error.FolderRollbackFailed;
        return;
    }
    var status: windows.IO_STATUS_BLOCK = undefined;
    var disposition: windows.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
    if (windows.ntdll.NtSetInformationFile(
        created.handle,
        &status,
        &disposition,
        @sizeOf(@TypeOf(disposition)),
        .Disposition,
    ) != .SUCCESS) return error.FolderRollbackFailed;
}

test "folder names cannot escape the notes directory or resolve to a Windows device" {
    for ([_][]const u8{
        ".",         "..",         "../escape", "a\\b", "name:stream", "NUL.txt",
        "lpt²",
        "COM9 .tmp", "trailing. ",
    }) |bad| {
        try std.testing.expect(!validFolderName(bad));
    }
    try std.testing.expect(validFolderName("项目 1.md"));
}

test "failed catalog persistence rolls back the created directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var library: Library = .{};
    defer library.deinit();
    try library.load(t.io, t.allocator, tmp.dir);
    try library.createFolder(null, "parent");
    const parent = try tmp.dir.openDir(t.io, notes_name ++ std.fs.path.sep_str ++ "parent", .{});
    defer parent.close(t.io);
    try tmp.dir.deleteFile(t.io, catalog_name);
    try tmp.dir.createDir(t.io, catalog_name, .default_dir);
    try t.expectError(error.InvalidCatalog, library.createFolder(0, "child"));
    try t.expectError(error.FileNotFound, parent.statFile(t.io, "child", .{}));
    try t.expectEqual(@as(usize, 1), library.entries.items.len);
}
