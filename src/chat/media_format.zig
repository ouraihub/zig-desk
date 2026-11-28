//! Byte-level checks before any native codec sees an attachment.
const std = @import("std");

pub const max_side = 8192;
pub const max_pixels = 16 * 1024 * 1024;
pub const Dimensions = struct { width: u32, height: u32 };
pub const Error = error{ InvalidImage, ImageDimensions };
pub const Format = enum {
    jpeg,
    png,
    gif,
    webp,

    pub fn mime(f: Format) []const u8 {
        return switch (f) {
            .jpeg => "image/jpeg",
            .png => "image/png",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }
};

pub const Header = struct { size: Dimensions, frames: u32 = 1 };

pub fn checkSize(width: u32, height: u32) Error!Dimensions {
    if (width == 0 or height == 0) return error.InvalidImage;
    if (width > max_side or height > max_side or @as(u64, width) * height > max_pixels)
        return error.ImageDimensions;
    return .{ .width = width, .height = height };
}

pub fn header(format: Format, bytes: []const u8) Error!Header {
    return switch (format) {
        .jpeg => .{ .size = try jpeg(bytes) },
        .png => .{ .size = try png(bytes) },
        .gif => gif(bytes),
        .webp => webp(bytes),
    };
}

fn jpeg(bytes: []const u8) Error!Dimensions {
    if (bytes.len < 6 or !starts(bytes, "\xff\xd8\xff") or
        !std.mem.endsWith(u8, bytes, "\xff\xd9")) return error.InvalidImage;
    var pos: usize = 2;
    var size: ?Dimensions = null;
    var in_scan = false;
    var saw_scan = false;
    while (pos < bytes.len) {
        if (in_scan) {
            pos = std.mem.indexOfScalarPos(u8, bytes, pos, 0xff) orelse
                return error.InvalidImage;
        } else if (bytes[pos] != 0xff) return error.InvalidImage;
        while (pos < bytes.len and bytes[pos] == 0xff) pos += 1;
        if (pos == bytes.len) return error.InvalidImage;
        const marker = bytes[pos];
        pos += 1;
        if (in_scan and (marker == 0 or (marker >= 0xd0 and marker <= 0xd7))) continue;
        in_scan = false;
        if (marker == 0xd9) {
            if (pos != bytes.len or !saw_scan) return error.InvalidImage;
            return size orelse error.InvalidImage;
        }
        if (bytes.len - pos < 2) return error.InvalidImage;
        const len = int(u16, bytes[pos..][0..2], .big);
        if (len < 2 or len > bytes.len - pos) return error.InvalidImage;
        switch (marker) {
            0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => {
                if (len < 8 or size != null) return error.InvalidImage;
                size = try checkSize(
                    int(u16, bytes[pos + 5 ..][0..2], .big),
                    int(u16, bytes[pos + 3 ..][0..2], .big),
                );
            },
            0xda => {
                if (size == null or len < 6) return error.InvalidImage;
                saw_scan = true;
                in_scan = true;
            },
            0x00, 0x01, 0xd0...0xd9 => return error.InvalidImage,
            else => {},
        }
        pos += len;
    }
    return error.InvalidImage;
}

fn png(bytes: []const u8) Error!Dimensions {
    if (bytes.len < 33 or !starts(bytes, "\x89PNG\r\n\x1a\n") or
        !eq(bytes[12..16], "IHDR") or int(u32, bytes[8..12], .big) != 13)
        return error.InvalidImage;
    const size = try checkSize(int(u32, bytes[16..20], .big), int(u32, bytes[20..24], .big));
    var chunks = bytes[8..];
    var data = false;
    while (chunks.len >= 12) {
        const len = int(u32, chunks[0..4], .big);
        if (len > chunks.len - 12) return error.InvalidImage;
        const typ = chunks[4..8];
        if (eq(typ, "IHDR") and chunks.len != bytes.len - 8)
            return error.InvalidImage;
        // WIC's PNG codec decodes the default image, not APNG frames.
        if (eq(typ, "acTL") or eq(typ, "fcTL") or eq(typ, "fdAT"))
            return error.InvalidImage;
        const crc = std.hash.Crc32.hash(chunks[4 .. 8 + len]);
        if (crc != int(u32, chunks[8 + len ..][0..4], .big)) return error.InvalidImage;
        if (eq(typ, "IEND")) {
            if (len != 0 or chunks.len != 12 or !data) return error.InvalidImage;
            return size;
        }
        if (eq(typ, "IDAT")) data = true;
        chunks = chunks[12 + len ..];
    }
    return error.InvalidImage;
}

fn gif(bytes: []const u8) Error!Header {
    if (bytes.len < 13 or !(starts(bytes, "GIF87a") or starts(bytes, "GIF89a")))
        return error.InvalidImage;
    const size = try checkSize(int(u16, bytes[6..8], .little), int(u16, bytes[8..10], .little));
    var tail = try skipColorTable(bytes[13..], bytes[10]);
    var frames: u32 = 0;
    var pixels: u64 = 0;
    while (tail.len != 0) {
        switch (tail[0]) {
            0x3b => {
                if (tail.len != 1 or frames == 0) return error.InvalidImage;
                return .{ .size = size, .frames = frames };
            },
            0x21 => {
                if (tail.len < 2) return error.InvalidImage;
                tail = try skipBlocks(tail[2..]);
            },
            0x2c => {
                if (tail.len < 10) return error.InvalidImage;
                const frame = try checkSize(
                    int(u16, tail[5..7], .little),
                    int(u16, tail[7..9], .little),
                );
                if (@as(u32, int(u16, tail[1..3], .little)) + frame.width > size.width or
                    @as(u32, int(u16, tail[3..5], .little)) + frame.height > size.height)
                    return error.InvalidImage;
                pixels += @as(u64, frame.width) * frame.height;
                if (pixels > max_pixels) return error.ImageDimensions;
                frames += 1;
                tail = try skipColorTable(tail[10..], tail[9]);
                if (tail.len < 2 or tail[0] < 2 or tail[0] > 8 or tail[1] == 0)
                    return error.InvalidImage;
                tail = try skipBlocks(tail[1..]);
            },
            else => return error.InvalidImage,
        }
    }
    return error.InvalidImage;
}

fn skipColorTable(tail: []const u8, flags: u8) Error![]const u8 {
    if (flags & 0x80 == 0) return tail;
    const len = @as(usize, 6) << @as(u3, @truncate(flags));
    if (len > tail.len) return error.InvalidImage;
    return tail[len..];
}

fn skipBlocks(input: []const u8) Error![]const u8 {
    var tail = input;
    while (tail.len != 0) {
        const len = tail[0];
        if (len >= tail.len) return error.InvalidImage;
        tail = tail[1 + @as(usize, len) ..];
        if (len == 0) return tail;
    }
    return error.InvalidImage;
}

fn webp(bytes: []const u8) Error!Header {
    if (bytes.len < 20 or !starts(bytes, "RIFF") or !eq(bytes[8..12], "WEBP") or
        int(u32, bytes[4..8], .little) != bytes.len - 8) return error.InvalidImage;
    var chunks = bytes[12..];
    var canvas: ?Dimensions = null;
    var image: ?Dimensions = null;
    var animated = false;
    var frames: u32 = 0;
    var pixels: u64 = 0;
    while (chunks.len != 0) {
        const chunk = try nextChunk(&chunks);
        const data = chunk.data;
        if (eq(chunk.tag, "VP8X")) {
            if (chunk.tag.ptr != bytes[12..].ptr or data.len != 10) return error.InvalidImage;
            canvas = try checkSize(1 + @as(u32, le24(data[4..7])), 1 + @as(u32, le24(data[7..10])));
            animated = data[0] & 2 != 0;
        } else if (eq(chunk.tag, "ANMF")) {
            const size = canvas orelse return error.InvalidImage;
            if (!animated or data.len < 16) return error.InvalidImage;
            const frame = try checkSize(
                1 + @as(u32, le24(data[6..9])),
                1 + @as(u32, le24(data[9..12])),
            );
            if (@as(u32, le24(data[0..3])) * 2 + frame.width > size.width or
                @as(u32, le24(data[3..6])) * 2 + frame.height > size.height)
                return error.InvalidImage;
            var nested = data[16..];
            var payload: ?Dimensions = null;
            while (nested.len != 0) {
                const sub = try nextChunk(&nested);
                if (try webpPayload(sub)) |dimensions| {
                    if (payload != null) return error.InvalidImage;
                    payload = dimensions;
                }
            }
            if (!std.meta.eql(payload orelse return error.InvalidImage, frame))
                return error.InvalidImage;
            // The platform codec may produce composited canvases per frame.
            pixels += @as(u64, size.width) * size.height;
            if (pixels > max_pixels) return error.ImageDimensions;
            frames += 1;
        } else if (try webpPayload(chunk)) |dimensions| {
            if (image != null) return error.InvalidImage;
            image = dimensions;
        }
    }
    if (animated) {
        if (image != null or frames == 0) return error.InvalidImage;
        return .{ .size = canvas orelse return error.InvalidImage, .frames = frames };
    }
    const size = image orelse return error.InvalidImage;
    if (canvas) |declared| if (!std.meta.eql(size, declared)) return error.InvalidImage;
    return .{ .size = size };
}

const Chunk = struct { tag: []const u8, data: []const u8 };

fn nextChunk(tail: *[]const u8) Error!Chunk {
    const bytes = tail.*;
    if (bytes.len < 8) return error.InvalidImage;
    const len = int(u32, bytes[4..8], .little);
    if (len > bytes.len - 8 or len % 2 > bytes.len - 8 - len) return error.InvalidImage;
    tail.* = bytes[8 + len + len % 2 ..];
    return .{ .tag = bytes[0..4], .data = bytes[8..][0..len] };
}

fn webpPayload(chunk: Chunk) Error!?Dimensions {
    const d = chunk.data;
    if (eq(chunk.tag, "VP8 ")) {
        if (d.len < 10 or d[0] & 1 != 0 or !eq(d[3..6], "\x9d\x01\x2a"))
            return error.InvalidImage;
        return try checkSize(int(u16, d[6..8], .little) & 0x3fff, int(u16, d[8..10], .little) & 0x3fff);
    }
    if (eq(chunk.tag, "VP8L")) {
        if (d.len < 5 or d[0] != 0x2f or d[4] >> 5 != 0) return error.InvalidImage;
        const bits = int(u32, d[1..5], .little);
        return try checkSize(1 + (bits & 0x3fff), 1 + ((bits >> 14) & 0x3fff));
    }
    return null;
}

fn le24(bytes: *const [3]u8) u24 {
    return int(u24, bytes, .little);
}

const int = std.mem.readInt;
fn starts(bytes: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, bytes, prefix);
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
