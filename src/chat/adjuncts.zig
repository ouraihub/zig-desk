//! Product bridge from durable chat extras to the shared panel and wire.
const std = @import("std");
const panel = @import("zig_kit_ai_ui");
const storage = @import("store").chat_storage;
const extras = storage.extras;
const wire = @import("zig_kit_ai");
const Allocator = std.mem.Allocator;

pub fn restoreDraft(view: *panel.State, text: []const u8) error{OutOfMemory}!?u64 {
    const draft = &view.draft;
    if (draft.replace(0, draft.text().len, text) != text.len) return error.OutOfMemory;
    draft.want_caret = text.len;
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    return if (trimmed.len == 0) 0 else wire.estimateMessage(trimmed) catch null;
}

pub fn attachments(a: Allocator, db: extras.Store, scope: extras.Scope, id: i64) ![]panel.Attachment {
    const rows = try db.attachmentNames(a, scope, id);
    const out = try a.alloc(panel.Attachment, rows.len);
    for (out, rows) |*entry, row| entry.* = .{
        .id = row.id,
        .name = row.name,
        .image = !std.mem.eql(u8, row.mime, "text/plain"),
    };
    return out;
}

pub fn sources(a: Allocator, db: extras.Store, id: i64) ![]panel.Source {
    const rows = try db.sources(a, id);
    const out = try a.alloc(panel.Source, rows.len);
    for (out, rows) |*item, row| item.* = .{ .url = row.url, .title = row.title };
    return out;
}

pub fn message(a: Allocator, text: []const u8, files: []const extras.Attachment, vision: bool) !wire.Message {
    if (files.len == 0) return .{ .role = .user, .text = text };
    var content: std.Io.Writer.Allocating = .init(a);
    try content.writer.writeAll(text);
    var images: std.ArrayList(wire.Image) = .empty;
    for (files) |file| {
        if (std.mem.eql(u8, file.mime, "text/plain")) {
            try content.writer.print("\n\n附件：{s}\n{s}", .{ file.name, file.bytes });
        } else {
            if (!vision) return error.VisionRequired;
            try images.append(a, .{ .mime = file.mime, .data = file.bytes });
        }
    }
    return .{ .role = .user, .text = content.written(), .images = images.items };
}

pub fn sourceAllowed(snapshot: panel.Snapshot, url: []const u8) bool {
    // Only provider citations already displayed in the selected transcript can open.
    for (snapshot.entries) |entry| for (entry.sources) |source| {
        if (std.mem.eql(u8, source.url, url)) {
            const parsed = std.Uri.parse(url) catch return false;
            return (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) and
                parsed.host != null and parsed.user == null and parsed.password == null and
                std.mem.findAny(u8, url, "\x00\r\n\t \\") == null;
        }
    };
    return false;
}
