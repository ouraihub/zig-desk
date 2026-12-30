//! Explicit user-chosen attachments. Only names and owned bytes persist, never
//! picker paths. Native decode and file I/O belong on a host-owned worker.
const std = @import("std");
const builtin = @import("builtin");
const native = @import("zig_kit_design").native;
const image = @import("media_format.zig");
const win = @import("media_windows.zig");
const Allocator = std.mem.Allocator;

pub const max_attachments = 4;
pub const max_document_bytes = 1024 * 1024;
pub const max_image_bytes = 4 * 1024 * 1024;
pub const Dimensions = image.Dimensions;
pub const Kind = enum { document, image };
pub const Error = win.DecodeError || error{
    UnsupportedPlatform,
    DialogFailed,
    InvalidPath,
    InvalidName,
    ReadFailed,
    NotRegularFile,
    EmptyAttachment,
    DocumentTooLarge,
    ImageTooLarge,
    InvalidText,
    UnsupportedMime,
};

pub const Attachment = struct {
    /// Basename and contents are owned; MIME is a static canonical string.
    name: []const u8,
    mime: []const u8,
    bytes: []const u8,
    dimensions: ?Dimensions,

    pub fn deinit(self: *Attachment, a: Allocator) void {
        a.free(self.name);
        a.free(self.bytes);
        self.* = undefined;
    }
};

pub const Preview = struct {
    /// First frame, at most 1024 pixels on either side, premultiplied BGRA8.
    bitmap: win.Bitmap,

    pub fn deinit(self: *Preview, a: Allocator) void {
        a.free(self.bitmap.bgra);
        self.* = undefined;
    }

    /// Pass to `native.ui.image` using a stable key for the registered media ID.
    /// Keep this preview alive while shown. No filesystem or URL is involved.
    pub fn source(self: Preview) native.ui.ImageSource {
        return .{ .pixels = .{
            .bgra = self.bitmap.bgra,
            .width = self.bitmap.width,
            .height = self.bitmap.height,
        } };
    }
};

/// Use only for an explicit user action. Windows: call on a fresh host-owned
/// worker (STA); the unparented picker returns null on cancel. An open picker
/// cannot be dismissed by the host; defer shutdown until its worker exits.
/// Before spawn, the host marks the composer pending and snapshots the remaining
/// document budget. Until completion it blocks repeat pick/send; on scope change
/// or shutdown it discards stale results and joins before freeing worker state.
pub fn pick(io: std.Io, a: Allocator, kind: Kind, document_budget: usize) Error!?Attachment {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (kind == .document and document_budget == 0) return error.DocumentTooLarge;
    const paths = (try win.choose(native.dialog, a, switch (kind) {
        .document => .{ .title = "选择 UTF-8 文本附件" },
        .image => .{
            .title = "选择图片附件",
            .filters = &.{.{
                .name = "JPEG、PNG、GIF 或 WebP",
                .extensions = &.{ "jpg", "jpeg", "png", "gif", "webp" },
            }},
        },
    })) orelse return null;
    defer native.dialog.freePaths(a, paths);
    if (paths.len != 1) return error.DialogFailed;
    return try readSelected(io, a, paths[0], kind, document_budget);
}

pub fn pastePng(a: Allocator, sequence: u32) Error!Attachment {
    const bytes = try win.readPng(a, sequence, max_image_bytes);
    errdefer a.free(bytes);
    const dimensions = try validate(a, "image/png", bytes);
    return .{ .name = try a.dupe(u8, "clipboard.png"), .mime = "image/png", .bytes = bytes, .dimensions = dimensions };
}

/// Worker-side reader for a path returned by the system picker (or an isolated
/// fixture in tests). Never call on paths supplied by providers or Markdown.
/// A document budget is the remaining total for the draft; enforce the count
/// separately in the host before starting the picker and before accepting it.
pub fn readSelected(
    io: std.Io,
    a: Allocator,
    path: []const u8,
    kind: Kind,
    document_budget: usize,
) Error!Attachment {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    const name = std.fs.path.basename(path);
    if (name.len == 0 or !validText(name, false)) return error.InvalidName;
    const ext = std.fs.path.extension(name);
    const format = extensionFormat(ext);
    // Windows shell links are not attachments even if their bytes happen to
    // pass UTF-8 checks. Images require the extension and actual codec to agree.
    if (std.ascii.eqlIgnoreCase(ext, ".lnk") or std.ascii.eqlIgnoreCase(ext, ".url"))
        return error.InvalidPath;
    const mime = switch (kind) {
        .document => if (format == null) text_mime else return error.UnsupportedMime,
        .image => (format orelse return error.UnsupportedMime).mime(),
    };
    const limit: usize = switch (kind) {
        .document => @min(max_document_bytes, document_budget),
        .image => max_image_bytes,
    };
    const too_large: Error = switch (kind) {
        .document => error.DocumentTooLarge,
        .image => error.ImageTooLarge,
    };
    if (limit == 0) return too_large;
    const bytes = try readBytes(io, a, path, limit, too_large);
    errdefer a.free(bytes);
    const dimensions = try validate(a, mime, bytes);
    return .{ .name = try a.dupe(u8, name), .mime = mime, .bytes = bytes, .dimensions = dimensions };
}

fn readBytes(io: std.Io, a: Allocator, path: []const u8, limit: usize, too_large: Error) Error![]u8 {
    const file = try win.open(a, path);
    defer file.close(io);
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > limit) return too_large;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(a, .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => too_large,
        else => error.ReadFailed,
    };
}

/// Revalidate bytes from storage or a chosen file. Returns null for text.
/// For images this performs a full bounded decode; call off the UI thread.
pub fn validate(a: Allocator, mime: []const u8, bytes: []const u8) Error!?Dimensions {
    if (std.mem.eql(u8, mime, text_mime)) {
        if (bytes.len == 0) return error.EmptyAttachment;
        if (bytes.len > max_document_bytes) return error.DocumentTooLarge;
        if (!validText(bytes, true)) return error.InvalidText;
        return null;
    }
    const format = try mimeFormat(mime);
    const header = try probe(format, bytes);
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    _ = try win.decode(a, format, bytes, header, null);
    return header.size;
}

/// Decode registered image BLOBs on a worker. Open by rendering the same
/// pixels in an app-owned preview view; never shell-open the source path.
pub fn decodePreview(a: Allocator, mime: []const u8, bytes: []const u8) Error!Preview {
    return decodeSizedPreview(a, mime, bytes, 1024);
}

pub fn decodeSizedPreview(a: Allocator, mime: []const u8, bytes: []const u8, side: u32) Error!Preview {
    const format = try mimeFormat(mime);
    const header = try probe(format, bytes);
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    return .{ .bitmap = (try win.decode(a, format, bytes, header, side)) orelse
        return error.InvalidImage };
}

const text_mime = "text/plain";

fn probe(format: image.Format, bytes: []const u8) Error!image.Header {
    if (bytes.len == 0) return error.EmptyAttachment;
    if (bytes.len > max_image_bytes) return error.ImageTooLarge;
    return image.header(format, bytes);
}

fn mimeFormat(mime: []const u8) Error!image.Format {
    inline for (@typeInfo(image.Format).@"enum".field_names) |name| {
        const format = @field(image.Format, name);
        if (std.mem.eql(u8, format.mime(), mime)) return format;
    }
    return error.UnsupportedMime;
}

fn extensionFormat(ext: []const u8) ?image.Format {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(ext, ".jpg") or eq(ext, ".jpeg")) return .jpeg;
    if (eq(ext, ".png")) return .png;
    if (eq(ext, ".gif")) return .gif;
    if (eq(ext, ".webp")) return .webp;
    return null;
}

fn validText(bytes: []const u8, multiline: bool) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        '\t', '\r', '\n' => if (!multiline) return false,
        0...8, 11, 12, 14...31, 127...159 => return false,
        else => {},
    };
    return true;
}

test "attachment BLOB validation rejects bad text, MIME, truncation and oversized canvas" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(?Dimensions, null), try validate(a, text_mime, "中文\n"));
    try std.testing.expectError(error.InvalidText, validate(a, text_mime, "abc\x00"));
    try std.testing.expectError(error.InvalidText, validate(a, text_mime, "\xff"));
    try std.testing.expectError(error.EmptyAttachment, validate(a, text_mime, ""));
    try std.testing.expectError(error.UnsupportedMime, validate(a, "image/svg+xml", "<svg/>"));
    try std.testing.expectError(error.InvalidImage, validate(a, "image/png", "GIF89a"));
    try std.testing.expectError(error.InvalidImage, validate(a, "image/jpeg", "\xff\xd8\xff"));
    try std.testing.expectError(error.ImageDimensions, validate(
        a,
        "image/gif",
        "GIF89a\x01\x20\x01\x00\x00\x00\x00",
    ));
}

test "exhausted document budget does not open the picker" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.expectError(error.DocumentTooLarge, pick(
        std.testing.io,
        std.testing.allocator,
        .document,
        0,
    ));
}

test "small real GIF has an owned NanoUI pixel preview" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const gif = "GIF89a\x01\x00\x01\x00\x80\x00\x00" ++
        "\xff\x00\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00" ++
        "\x02\x02\x44\x01\x00\x3b";
    try std.testing.expectEqual(Dimensions{ .width = 1, .height = 1 }, (try validate(a, "image/gif", gif)).?);
    var preview = try decodePreview(a, "image/gif", gif);
    defer preview.deinit(a);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, preview.source().pixels.bgra);
}

test "Windows image codecs decode synthetic PNG and JPEG bytes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const cases = .{
        .{ "image/png", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR42" ++
            "mP4z8AAAAMBAQD3A0FDAAAAAElFTkSuQmCC" },
        .{ "image/jpeg", "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsN" ++
            "DhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQU" ++
            "FBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAABAAEDASIAAhEBAxEB/8QA" ++
            "FQABAQAAAAAAAAAAAAAAAAAAAAj/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAA" ++
            "AAAABwn/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCdAAYqm//Z" },
    };
    inline for (cases) |case| {
        const bytes = try fixture(a, case[1]);
        defer a.free(bytes);
        var preview = try decodePreview(a, case[0], bytes);
        defer preview.deinit(a);
        const pixels = preview.source().pixels;
        try std.testing.expectEqual(@as(u32, 1), pixels.width);
        try std.testing.expectEqual(@as(u32, 1), pixels.height);
        try std.testing.expect(pixels.bgra[2] >= 240 and pixels.bgra[3] == 255);
    }
}

test "synthetic WebP validates and decodes when the OS codec is installed" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const bytes = try fixture(a, "UklGRjwAAABXRUJQVlA4IDAAAADQAQCdASoBAAEAAUAmJaACdLoB+AADsAD+8ut//NgVzXPv9//S4P0uD9Lg/9KQAAA=");
    defer a.free(bytes);
    const hdr = try probe(.webp, bytes);
    try std.testing.expectEqual(Dimensions{ .width = 1, .height = 1 }, hdr.size);
    var preview = decodePreview(a, "image/webp", bytes) catch |err| switch (err) {
        error.DecoderUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer preview.deinit(a);
    const pixels = preview.source().pixels;
    try std.testing.expectEqual(@as(u32, 1), pixels.width);
    try std.testing.expectEqual(@as(u32, 1), pixels.height);
    try std.testing.expect(pixels.bgra[2] >= 240 and pixels.bgra[3] == 255);
}

test "pasting PNG reads a private window station and refuses stale clipboard gestures" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const api = struct {
        extern "user32" fn CreateWindowStationW(?[*:0]const u16, u32, u32, ?*anyopaque) callconv(.winapi) ?*anyopaque;
        extern "user32" fn CreateDesktopW([*:0]const u16, ?*anyopaque, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) ?*anyopaque;
        extern "user32" fn CloseDesktop(*anyopaque) callconv(.winapi) i32;
        extern "user32" fn SetThreadDesktop(*anyopaque) callconv(.winapi) i32;
        extern "user32" fn CountClipboardFormats() callconv(.winapi) i32;
        extern "user32" fn CloseWindowStation(*anyopaque) callconv(.winapi) i32;
        extern "user32" fn GetProcessWindowStation() callconv(.winapi) ?*anyopaque;
        extern "user32" fn SetProcessWindowStation(*anyopaque) callconv(.winapi) i32;
        extern "user32" fn OpenClipboard(?*anyopaque) callconv(.winapi) i32;
        extern "user32" fn CloseClipboard() callconv(.winapi) i32;
        extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
        extern "user32" fn SetClipboardData(u32, *anyopaque) callconv(.winapi) ?*anyopaque;
        extern "user32" fn RegisterClipboardFormatW([*:0]const u16) callconv(.winapi) u32;
        extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn GlobalFree(*anyopaque) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn GlobalLock(*anyopaque) callconv(.winapi) ?[*]u8;
        extern "kernel32" fn GlobalUnlock(*anyopaque) callconv(.winapi) i32;
    };
    const t = std.testing;
    const original = api.GetProcessWindowStation() orelse return error.NoStation;
    var name: [64]u8 = undefined;
    var name_w: [64]u16 = undefined;
    const id = try std.fmt.bufPrint(&name, "DeskClipboardTest-{d}", .{std.os.windows.GetCurrentProcessId()});
    const n = try std.unicode.utf8ToUtf16Le(&name_w, id);
    name_w[n] = 0;
    const station = api.CreateWindowStationW(name_w[0..n :0], 1, 0x0000037f, null) orelse return error.SkipZigTest;
    defer _ = api.CloseWindowStation(station);
    try t.expect(station != original and api.SetProcessWindowStation(station) != 0);
    defer if (api.SetProcessWindowStation(original) == 0) unreachable;
    try t.expect(api.GetProcessWindowStation() == station);
    const desktop = api.CreateDesktopW(name_w[0..n :0], null, null, 0, 0x1ff, null) orelse return error.NoDesktop;
    defer _ = api.CloseDesktop(desktop);
    const Worker = struct {
        fn run(d: *anyopaque, outcome: *anyerror!void) void {
            outcome.* = exercise(d);
        }
        fn exercise(d: *anyopaque) !void {
            try t.expect(api.SetThreadDesktop(d) != 0);
            const bytes = try fixture(t.allocator, "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR42mP4z8AAAAMBAQD3A0FDAAAAAElFTkSuQmCC");
            defer t.allocator.free(bytes);
            {
                const format = api.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
                try t.expect(format != 0 and api.OpenClipboard(null) != 0);
                defer _ = api.CloseClipboard();
                try t.expect(api.CountClipboardFormats() == 0);
                try t.expect(api.EmptyClipboard() != 0);
                const mem = api.GlobalAlloc(0x42, bytes.len) orelse return error.OutOfMemory;
                errdefer _ = api.GlobalFree(mem);
                const ptr = api.GlobalLock(mem) orelse return error.ReadFailed;
                @memcpy(ptr[0..bytes.len], bytes);
                _ = api.GlobalUnlock(mem);
                try t.expect(api.SetClipboardData(format, mem) != null);
            }
            const seq = win.pngSequence() orelse return error.ReadFailed;
            try t.expectError(error.ReadFailed, pastePng(t.allocator, seq -% 1));
            var file = try pastePng(t.allocator, seq);
            defer file.deinit(t.allocator);
            try t.expectEqualSlices(u8, bytes, file.bytes);
            try t.expectEqual(1, file.dimensions.?.width);
        }
    };
    var outcome: anyerror!void = undefined;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ desktop, &outcome });
    thread.join();
    try outcome;
}

fn fixture(a: Allocator, encoded: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(encoded));
    errdefer a.free(bytes);
    try decoder.decode(bytes, encoded);
    return bytes;
}

test "selected document is bounded, plain and owned after deleting source" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "abc";
    try tmp.dir.writeFile(io, .{ .sub_path = "document.txt", .data = text });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    const path = try std.fs.path.join(a, &.{ root[0..len], "document.txt" });
    defer a.free(path);
    var got = try readSelected(io, a, path, .document, text.len);
    defer got.deinit(a);
    try std.testing.expectError(error.DocumentTooLarge, readSelected(io, a, path, .document, 2));
    try std.testing.expectError(
        error.NotRegularFile,
        readSelected(io, a, root[0..len], .document, 3),
    );
    try std.testing.expectError(
        error.InvalidPath,
        readSelected(io, a, "C:\\temp\\..\\doc", .document, 3),
    );
    try std.testing.expectError(
        error.InvalidPath,
        readSelected(io, a, "C:\\temp\\doc:ads", .document, 3),
    );
    try tmp.dir.deleteFile(io, "document.txt");
    try std.testing.expectEqualStrings("document.txt", got.name);
    try std.testing.expectEqualStrings(text_mime, got.mime);
    try std.testing.expectEqualStrings(text, got.bytes);
}

test "selected leaf and ancestor reparse points are rejected" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "real", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "real\\text.txt", .data = "abc" });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    tmp.dir.symLink(io, "real\\text.txt", "leaf.txt", .{}) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
    for ([_][]const u8{ "leaf.txt", "alias\\text.txt" }) |name| {
        const path = try std.fs.path.join(a, &.{ root[0..len], name });
        defer a.free(path);
        if (readSelected(io, a, path, .document, 3)) |selected| {
            var unexpected = selected;
            unexpected.deinit(a);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expect(err == error.ReadFailed or err == error.NotRegularFile);
        }
    }
}
