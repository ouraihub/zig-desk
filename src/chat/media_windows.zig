//! Windows attachment boundary: an STA system picker, no-reparse file open,
//! and in-memory Windows Imaging Component (WIC) decoding.
const std = @import("std");
const windows = std.os.windows;
const guid = windows.GUID;
const image = @import("media_format.zig");

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(
    *const guid,
    ?*anyopaque,
    u32,
    *const guid,
    *?*Com,
) callconv(.winapi) i32;
extern "kernel32" fn GetFileType(windows.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn QueryDosDeviceW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;

extern "user32" fn RegisterClipboardFormatW([*:0]const u16) callconv(.winapi) u32;
extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) u32;
extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) i32;
extern "user32" fn OpenClipboard(?*anyopaque) callconv(.winapi) i32;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalSize(*anyopaque) callconv(.winapi) usize;
extern "kernel32" fn GlobalLock(*anyopaque) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn GlobalUnlock(*anyopaque) callconv(.winapi) i32;

fn pngFormat() u32 {
    return RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
}

pub fn pngSequence() ?u32 {
    const sequence = GetClipboardSequenceNumber();
    if (sequence == 0 or IsClipboardFormatAvailable(pngFormat()) == 0) return null;
    return sequence;
}

/// Do not attach a later copy if the clipboard changed after the paste gesture.
pub fn readPng(a: std.mem.Allocator, sequence: u32, limit: usize) error{ ReadFailed, ImageTooLarge, OutOfMemory }![]u8 {
    if (OpenClipboard(null) == 0) return error.ReadFailed;
    defer _ = CloseClipboard();
    if (GetClipboardSequenceNumber() != sequence) return error.ReadFailed;
    const mem = GetClipboardData(pngFormat()) orelse return error.ReadFailed;
    const size = GlobalSize(mem);
    if (size == 0) return error.ReadFailed;
    if (size > limit + 15) return error.ImageTooLarge;
    const bytes = GlobalLock(mem) orelse return error.ReadFailed;
    defer _ = GlobalUnlock(mem);
    return a.dupe(u8, try pngPayload(bytes[0..size], limit));
}

// GlobalSize includes padding; never attach bytes following the last PNG chunk.
fn pngPayload(bytes: []const u8, limit: usize) error{ ReadFailed, ImageTooLarge }![]const u8 {
    var pos: usize = 8;
    while (pos + 12 <= bytes.len) {
        const length = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        if (length > bytes.len - pos - 12) return error.ReadFailed;
        const end = pos + 12 + length;
        if (end > limit) return error.ImageTooLarge;
        if (std.mem.eql(u8, bytes[pos + 4 ..][0..4], "IEND")) return bytes[0..end];
        pos = end;
    }
    return error.ReadFailed;
}

test "paste excludes allocation padding and rejects truncated or oversized clipboard chunks" {
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x00IEND\xaeB`\x82";
    try std.testing.expectEqualSlices(u8, png, try pngPayload(png ++ "padding", png.len));
    try std.testing.expectError(error.ImageTooLarge, pngPayload(png, png.len - 1));
    try std.testing.expectError(error.ReadFailed, pngPayload(png[0 .. png.len - 1], png.len));
}

pub fn choose(
    comptime dialog: type,
    a: std.mem.Allocator,
    opts: dialog.OpenOptions,
) error{ DialogFailed, OutOfMemory }!?[][]u8 {
    // The host uses a fresh worker. Never proceed in an incompatible apartment.
    if (CoInitializeEx(null, 2) < 0) return error.DialogFailed;
    defer CoUninitialize();
    var texts: dialog.Texts = .{};
    const d = dialog.make(opts, &texts) catch return error.DialogFailed;
    defer d.release();
    // FOS_NODEREFERENCELINKS: let the reader reject the selected shortcut rather
    // than silently changing it into a different file. Don't add private paths to MRU.
    const no_recent = 0x02000000;
    const no_dereference_links = 0x00100000;
    const set_options = d.slot(*const fn (@TypeOf(d), u32) callconv(.winapi) i32, 9);
    if (set_options(d, dialog.options(d) | no_dereference_links | no_recent) < 0)
        return error.DialogFailed;
    const show = d.slot(*const fn (@TypeOf(d), ?*anyopaque) callconv(.winapi) i32, 3);
    const result = show(d, null);
    if (result == @as(i32, @bitCast(@as(u32, 0x800704c7)))) return null;
    if (result < 0) return error.DialogFailed;
    var raw: ?*anyopaque = null;
    const get_results = d.slot(*const fn (@TypeOf(d), *?*anyopaque) callconv(.winapi) i32, 27);
    if (get_results(d, &raw) < 0) return error.DialogFailed;
    const items: @TypeOf(d) = @ptrCast(@alignCast(raw orelse return error.DialogFailed));
    defer items.release();
    return dialog.paths(a, items) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.DialogFailed,
    };
}

pub fn open(a: std.mem.Allocator, path: []const u8) error{
    InvalidPath,
    ReadFailed,
    NotRegularFile,
    OutOfMemory,
}!std.Io.File {
    // Accept local DOS file names only: no device namespaces, UNC, ADS, or
    // ambiguous dot components. Construct the NT path without renormalization.
    if (path.len < 4 or !std.ascii.isAlphabetic(path[0]) or
        path[1] != ':' or path[2] != '\\') return error.InvalidPath;
    const root = [3:0]u16{ path[0], ':', '\\' };
    // Reject network-mapped drives as well as UNC spellings. A remote file
    // server need not honor the local kernel's no-reparse lookup.
    switch (GetDriveTypeW(&root)) {
        2, 3, 5, 6 => {}, // removable, fixed, optical, RAM disk
        else => return error.InvalidPath,
    }
    const drive = [2:0]u16{ path[0], ':' };
    var device: [512]u16 = undefined;
    const device_len = QueryDosDeviceW(&drive, &device, device.len);
    const device_prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\Device\\");
    // SUBST aliases resolve through a filesystem path before the root handle
    // is opened; only direct drive-to-device mappings are allowed here.
    if (device_len == 0 or !std.mem.startsWith(u16, device[0..device_len], device_prefix))
        return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path[3..], '\\');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.indexOfAny(u8, part, "\x00/:") != null or
            std.mem.endsWith(u8, part, ".") or std.mem.endsWith(u8, part, " "))
            return error.InvalidPath;
    }
    const relative = path[3..];
    const len = std.unicode.calcUtf16LeLen(relative) catch return error.InvalidPath;
    if (len > std.math.maxInt(u15)) return error.InvalidPath;
    const name = try a.alloc(u16, len);
    defer a.free(name);
    _ = std.unicode.utf8ToUtf16Le(name, relative) catch return error.InvalidPath;
    // Open the drive root normally (device names are object-manager links).
    // Resolve all selected path components atomically relative to that handle.
    const root_end = std.mem.indexOfScalar(u16, device[0..device_len], 0) orelse
        return error.InvalidPath;
    device[root_end] = '\\';
    var root_name = windows.UNICODE_STRING.init(device[0 .. root_end + 1]);
    var nt_name = windows.UNICODE_STRING.init(name);
    var status: windows.IO_STATUS_BLOCK = undefined;
    var volume: windows.HANDLE = undefined;
    if (windows.ntdll.NtCreateFile(
        &volume,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .GENERIC = .{ .READ = true } },
        &.{ .ObjectName = &root_name },
        &status,
        null,
        .{},
        .VALID_FLAGS,
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT, .DIRECTORY_FILE = true },
        null,
        0,
    ) != .SUCCESS) return error.ReadFailed;
    defer windows.CloseHandle(volume);
    var handle: windows.HANDLE = undefined;
    switch (windows.ntdll.NtCreateFile(
        &handle,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .GENERIC = .{ .READ = true } },
        &.{ .RootDirectory = volume, .ObjectName = &nt_name, .Attributes = .{ .DONT_REPARSE = true } },
        &status,
        null,
        .{},
        .{ .READ = true },
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT, .NON_DIRECTORY_FILE = true, .OPEN_REPARSE_POINT = true },
        null,
        0,
    )) {
        .SUCCESS => {},
        .FILE_IS_A_DIRECTORY, .IO_REPARSE_TAG_NOT_HANDLED => return error.NotRegularFile,
        else => return error.ReadFailed,
    }
    errdefer windows.CloseHandle(handle);
    // Disk files only. The caller also stats this exact handle, rejecting leaf
    // reparse points (which OPEN_REPARSE_POINT may return), before reading.
    if (GetFileType(handle) != 1) return error.NotRegularFile;
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

pub const DecodeError = image.Error || error{ OutOfMemory, DecoderUnavailable };
pub const Bitmap = struct { width: u32, height: u32, bgra: []u8 };
const max_frames = 256;

/// Fully copies each bounded frame once; keeps only a static first-frame thumbnail.
pub fn decode(
    a: std.mem.Allocator,
    format: image.Format,
    bytes: []const u8,
    header: image.Header,
    preview_side: ?u32,
) DecodeError!?Bitmap {
    if (header.frames > max_frames) return error.ImageDimensions;
    const initialized = CoInitializeEx(null, 2);
    const already_initialized = @as(i32, @bitCast(@as(u32, 0x80010106)));
    if (initialized < 0 and initialized != already_initialized) return error.DecoderUnavailable;
    defer if (initialized >= 0) CoUninitialize();

    const factory = try create(&factory_id, &factory_iid);
    defer factory.release();
    const stream = try factory.child(14); // IWICImagingFactory::CreateStream
    defer stream.release();
    // InitializeFromMemory requires mutable storage by signature; the read-only
    // decoder only uses IStream::Read/Seek and doesn't retain the byte slice.
    try check(stream.slot(16, fn (*Com, [*]u8, u32) callconv(.winapi) i32)(
        stream,
        @constCast(bytes.ptr),
        @intCast(bytes.len),
    ));
    const clsid = switch (format) {
        .jpeg => comptime guid.parse("{9456a480-e88b-43ea-9e73-0b2d9b71b1ca}"),
        .png => comptime guid.parse("{389ea17b-5078-4cde-b6ef-25c15175c751}"),
        .gif => comptime guid.parse("{381dda3c-9ce9-4834-a23e-1f98f8fc52be}"),
        .webp => comptime guid.parse("{7693e886-51c9-4070-8419-9f70738ec8fa}"),
    };
    const decoder = try create(&clsid, &decoder_iid);
    defer decoder.release();
    try check(decoder.slot(4, fn (*Com, *Com, u32) callconv(.winapi) i32)(decoder, stream, 0));
    var count: u32 = undefined;
    try check(decoder.slot(12, fn (*Com, *u32) callconv(.winapi) i32)(decoder, &count));
    if (count != header.frames) return error.InvalidImage;

    var preview: ?Bitmap = null;
    errdefer if (preview) |p| a.free(p.bgra);
    var total_pixels: u64 = 0;
    for (0..count) |index| {
        var out: ?*Com = null;
        try check(decoder.slot(13, fn (*Com, u32, *?*Com) callconv(.winapi) i32)(
            decoder,
            @intCast(index),
            &out,
        ));
        const frame = out orelse return error.InvalidImage;
        defer frame.release();
        var width: u32 = undefined;
        var height: u32 = undefined;
        try check(frame.slot(3, fn (*Com, *u32, *u32) callconv(.winapi) i32)(frame, &width, &height));
        const size = try image.checkSize(width, height);
        if (format == .gif) {
            if (width > header.size.width or height > header.size.height) return error.InvalidImage;
        } else if (!std.meta.eql(size, header.size)) return error.InvalidImage;
        total_pixels += @as(u64, width) * height;
        if (total_pixels > image.max_pixels) return error.ImageDimensions;

        const converter = try factory.child(10); // IWICImagingFactory::CreateFormatConverter
        defer converter.release();
        const init = converter.slot(8, fn (
            *Com,
            *Com,
            *const guid,
            u32,
            ?*Com,
            f64,
            u32,
        ) callconv(.winapi) i32);
        try check(init(converter, frame, &bgra_premul, 0, null, 0, 0));
        const bgra = try a.alloc(u8, @as(usize, width) * height * 4);
        var retain = false;
        defer if (!retain) a.free(bgra);
        const copy = converter.slot(7, fn (
            *Com,
            ?*const anyopaque,
            u32,
            u32,
            [*]u8,
        ) callconv(.winapi) i32);
        try check(copy(converter, null, width * 4, @intCast(bgra.len), bgra.ptr));
        if (index == 0 and preview_side != null) {
            preview = try thumbnail(a, .{ .width = width, .height = height, .bgra = bgra }, preview_side.?);
            retain = preview.?.bgra.ptr == bgra.ptr;
        }
    }
    return preview;
}

fn thumbnail(a: std.mem.Allocator, source: Bitmap, preview_side: u32) error{OutOfMemory}!Bitmap {
    const side = @max(source.width, source.height);
    if (side <= preview_side) return source;
    const w = @max(1, source.width * preview_side / side);
    const h = @max(1, source.height * preview_side / side);
    const bgra = try a.alloc(u8, @as(usize, w) * h * 4);
    // Average the premultiplied source pixels instead of discarding all but one.
    for (0..h) |y| {
        const y0 = y * source.height / h;
        const y1 = (y + 1) * source.height / h;
        for (0..w) |x| {
            const x0 = x * source.width / w;
            const x1 = (x + 1) * source.width / w;
            var sum: [4]u32 = @splat(0);
            for (y0..y1) |sy| for (x0..x1) |sx| {
                const pixel = source.bgra[(sy * source.width + sx) * 4 ..][0..4];
                for (pixel, &sum) |v, *total| total.* += v;
            };
            const count: u32 = @intCast((y1 - y0) * (x1 - x0));
            const dst = bgra[(y * w + x) * 4 ..][0..4];
            for (dst, sum) |*v, total| v.* = @intCast((total + count / 2) / count);
        }
    }
    return .{ .width = w, .height = h, .bgra = bgra };
}

test "shrinking a preview preserves fine detail without nearest-neighbor aliasing" {
    const a = std.testing.allocator;
    var checker = [_]u8{
        0,   0,   0,   255, 255, 255, 255, 255,
        255, 255, 255, 255, 0,   0,   0,   255,
    };
    const reduced = try thumbnail(a, .{ .width = 2, .height = 2, .bgra = &checker }, 1);
    defer a.free(reduced.bgra);
    try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, reduced.bgra);
}

// Slots follow wincodec.h and IUnknown. Each object is released on the calling
// COM apartment, and only owned Zig bytes cross the worker boundary.
const factory_id = guid.parse("{cacaf262-9370-4615-a13b-9f5539da4c0a}");
const factory_iid = guid.parse("{ec5ec8a9-c395-4314-9c77-54d7a935ff70}");
const decoder_iid = guid.parse("{9edde9e7-8dee-47ea-99df-e6faf2ed44bf}");
const bgra_premul = guid.parse("{6fddc324-4e03-4bfe-b185-3d77768dc910}");
const Com = extern struct {
    vtable: [*]const *const anyopaque,

    fn slot(self: *Com, comptime index: usize, comptime Fn: type) *const Fn {
        return @ptrCast(self.vtable[index]);
    }

    fn release(self: *Com) void {
        _ = self.slot(2, fn (*Com) callconv(.winapi) u32)(self);
    }

    fn child(self: *Com, comptime index: usize) DecodeError!*Com {
        var out: ?*Com = null;
        try check(self.slot(index, fn (*Com, *?*Com) callconv(.winapi) i32)(self, &out));
        return out orelse error.InvalidImage;
    }
};

fn check(hr: i32) DecodeError!void {
    if (hr == @as(i32, @bitCast(@as(u32, 0x8007000e)))) return error.OutOfMemory;
    if (hr < 0) return error.InvalidImage;
}

fn create(clsid: *const guid, iid: *const guid) DecodeError!*Com {
    var out: ?*Com = null;
    const hr = CoCreateInstance(clsid, null, 1, iid, &out);
    if (hr == @as(i32, @bitCast(@as(u32, 0x8007000e)))) return error.OutOfMemory;
    if (hr < 0) return error.DecoderUnavailable;
    return out orelse error.DecoderUnavailable;
}
