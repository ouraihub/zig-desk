//! Add-on storage on the chat connection. Read snapshots belong to the caller's arena.
const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;
const Allocator = std.mem.Allocator;
const Value = sqlite.Value;

pub const Error = sqlite.Error || error{ NotFound, InvalidInput };
pub const ReadError = sqlite.Error || Allocator.Error;
pub const Scope = enum { draft, turn };
pub const Composer = struct { web_search: bool = false, image_model: ?[]const u8 = null };
pub const Attachment = struct { id: i64, name: []const u8, mime: []const u8, bytes: []const u8 };
pub const Source = struct { url: []const u8, title: []const u8 };
pub const Image = struct { id: i64, mime: []const u8, bytes: []const u8 };

pub const attachment_count_limit = 4;
pub const attachment_text_limit = 1024 * 1024;
pub const image_byte_limit = 4 * 1024 * 1024;
pub const image_count_limit = 4;
const toolbar_limit = 4096;
const model_limit = 4096;
const name_limit = 1024;
const source_count_limit = 32;
const source_byte_limit = 16 * 1024;
const url_limit = 4096;
const title_limit = 512;
const whitespace = " \t\r\n\x0b\x0c";

/// Non-owning; use on the same owner thread as chat_storage.Store.
pub const Store = struct {
    db: *const sqlite.Database,

    /// Reads the last active saved conversation, if it still exists.
    pub fn selectedConversation(s: Store) sqlite.Error!?i64 {
        var rows = try s.db.query("SELECT conversation_id FROM chat_selection WHERE id=1", &.{});
        defer rows.deinit();
        return if (try rows.next()) try rows.integer(0) else null;
    }

    pub fn selectConversation(s: Store, id: i64) Error!void {
        try change(s.db, "INSERT INTO chat_selection SELECT 1,id FROM conversations WHERE id=?1 " ++
            "ON CONFLICT(id) DO UPDATE SET conversation_id=excluded.conversation_id", &.{int(id)});
    }

    pub fn toolbar(s: Store, a: Allocator) ReadError!?[]u8 {
        var rows = try s.db.query(
            "SELECT encoded,typeof(encoded)='blob' AND length(encoded)=0 " ++
                "FROM toolbar_preference WHERE id=1",
            &.{},
        );
        defer rows.deinit();
        if (!try rows.next()) return null;
        if (try rows.integer(1) == 1) return try a.alloc(u8, 0);
        return try copyBlob(a, rows, 0, toolbar_limit);
    }

    /// The host owns the encoding and order; the store preserves its bytes verbatim.
    pub fn saveToolbar(s: Store, encoded: []const u8) Error!void {
        if (encoded.len > toolbar_limit) return error.InvalidInput;
        try change(s.db, "INSERT INTO toolbar_preference VALUES(1,?1) " ++
            "ON CONFLICT(id) DO UPDATE SET encoded=excluded.encoded", &.{.{ .blob = encoded }});
    }

    /// An unset (or absent) conversation has default composer options.
    pub fn composer(s: Store, a: Allocator, conversation: i64) ReadError!Composer {
        var rows = try s.db.query(
            "SELECT web_search,image_model FROM composer_options WHERE conversation_id=?1",
            &.{int(conversation)},
        );
        defer rows.deinit();
        if (!try rows.next()) return .{};
        const model = try rows.text(1);
        return .{
            .web_search = try readBool(rows, 0),
            .image_model = if (model) |text| try copyText(a, text, model_limit, false) else null,
        };
    }

    pub fn saveWebSearch(s: Store, conversation: i64, enabled: bool) Error!void {
        try change(s.db, "INSERT INTO composer_options(conversation_id,web_search) " ++
            "SELECT id,?2 FROM conversations WHERE id=?1 " ++
            "ON CONFLICT(conversation_id) DO UPDATE SET web_search=excluded.web_search", &.{ int(conversation), int(@intFromBool(enabled)) });
    }

    pub fn saveImageModel(s: Store, conversation: i64, model: ?[]const u8) Error!void {
        if (model) |text| try validateText(text, model_limit, false);
        try change(s.db, "INSERT INTO composer_options(conversation_id,image_model) " ++
            "SELECT id,?2 FROM conversations WHERE id=?1 " ++
            "ON CONFLICT(conversation_id) DO UPDATE SET image_model=excluded.image_model", &.{ int(conversation), optionalText(model) });
    }

    /// Rows are ordered by insertion. `id` identifies the conversation or turn, not a file.
    pub fn attachments(s: Store, a: Allocator, scope: Scope, id: i64) ReadError![]Attachment {
        var rows = try s.db.query(switch (scope) {
            .draft => "SELECT id,name,mime,bytes FROM draft_attachments " ++
                "WHERE conversation_id=?1 ORDER BY id",
            .turn => "SELECT id,name,mime,bytes FROM turn_attachments " ++
                "WHERE turn_id=?1 ORDER BY id",
        }, &.{int(id)});
        defer rows.deinit();
        var result: std.ArrayList(Attachment) = .empty;
        var text_bytes: usize = 0;
        while (try rows.next()) {
            if (result.items.len == attachment_count_limit) return error.ReadFailed;
            const mime = (try rows.text(2)) orelse return error.ReadFailed;
            const bytes = try rows.blob(3);
            checkAttachment(mime, bytes) catch return error.ReadFailed;
            if (std.mem.eql(u8, mime, "text/plain")) {
                text_bytes += bytes.len;
                if (text_bytes > attachment_text_limit) return error.ReadFailed;
            }
            try result.append(a, .{
                .id = try rows.integer(0),
                .name = try readText(a, rows, 1, name_limit, false),
                .mime = try a.dupe(u8, mime),
                .bytes = try a.dupe(u8, bytes),
            });
        }
        return result.items;
    }

    /// Metadata only; transcript rendering must not load attachment BLOBs.
    pub fn attachmentNames(s: Store, a: Allocator, scope: Scope, id: i64) ReadError![]Attachment {
        var rows = try s.db.query(switch (scope) {
            .draft => "SELECT id,name,mime FROM draft_attachments WHERE conversation_id=?1 ORDER BY id",
            .turn => "SELECT id,name,mime FROM turn_attachments WHERE turn_id=?1 ORDER BY id",
        }, &.{int(id)});
        defer rows.deinit();
        var result: std.ArrayList(Attachment) = .empty;
        while (try rows.next()) {
            if (result.items.len == attachment_count_limit) return error.ReadFailed;
            try result.append(a, .{
                .id = try rows.integer(0),
                .name = try readText(a, rows, 1, name_limit, false),
                .mime = try readText(a, rows, 2, 64, false),
                .bytes = &.{},
            });
        }
        return result.items;
    }

    /// The host checks file provenance and image decoding; storage independently enforces bounds.
    pub fn addDraft(
        s: Store,
        conversation: i64,
        name: []const u8,
        mime: []const u8,
        bytes: []const u8,
    ) Error!i64 {
        try validateText(name, name_limit, false);
        try checkAttachment(mime, bytes);
        // The owner thread is the only writer; close the read before inserting.
        {
            var rows = try s.db.query(
                "SELECT (SELECT count(*) FROM draft_attachments WHERE conversation_id=c.id)," ++
                    "(SELECT coalesce(sum(length(bytes)),0) FROM draft_attachments " ++
                    "WHERE conversation_id=c.id AND mime='text/plain') " ++
                    "FROM conversations c WHERE c.id=?1",
                &.{int(conversation)},
            );
            defer rows.deinit();
            if (!try rows.next()) return error.NotFound;
            if (try rows.integer(0) >= attachment_count_limit) return error.InvalidInput;
            if (std.mem.eql(u8, mime, "text/plain") and
                try rows.integer(1) > attachment_text_limit - @as(i64, @intCast(bytes.len)))
                return error.InvalidInput;
        }
        return insert(s.db, "INSERT INTO draft_attachments(conversation_id,name,mime,bytes) " ++
            "VALUES(?1,?2,?3,?4)", &.{
            int(conversation), .{ .text = name }, .{ .text = mime }, .{ .blob = bytes },
        });
    }

    pub fn removeDraft(s: Store, conversation: i64, attachment: i64) Error!void {
        try change(s.db, "DELETE FROM draft_attachments WHERE conversation_id=?1 AND id=?2", &.{ int(conversation), int(attachment) });
    }

    /// Historical attempts without a snapshot did not request native search.
    pub fn webSearch(s: Store, attempt: i64) sqlite.Error!bool {
        var rows = try s.db.query(
            "SELECT web_search FROM attempt_options WHERE attempt_id=?1",
            &.{int(attempt)},
        );
        defer rows.deinit();
        return if (try rows.next()) readBool(rows, 0) else false;
    }

    pub fn imageModel(s: Store, a: Allocator, attempt: i64) ReadError!?[]const u8 {
        var rows = try s.db.query("SELECT image_model FROM attempt_options WHERE attempt_id=?1", &.{int(attempt)});
        defer rows.deinit();
        if (!try rows.next()) return null;
        return if (try rows.text(0)) |text| try copyText(a, text, model_limit, false) else null;
    }

    pub fn sources(s: Store, a: Allocator, attempt: i64) ReadError![]Source {
        var rows = try s.db.query(
            "SELECT url,title FROM attempt_sources WHERE attempt_id=?1 ORDER BY position",
            &.{int(attempt)},
        );
        defer rows.deinit();
        var result: std.ArrayList(Source) = .empty;
        var bytes: usize = 0;
        while (try rows.next()) {
            if (result.items.len == source_count_limit) return error.ReadFailed;
            const url = try readText(a, rows, 0, url_limit, false);
            const title = try readText(a, rows, 1, title_limit, true);
            bytes += url.len + title.len;
            if (bytes > source_byte_limit) return error.ReadFailed;
            try result.append(a, .{ .url = url, .title = title });
        }
        return result.items;
    }

    pub fn images(s: Store, a: Allocator, attempt: i64) ReadError![]Image {
        var rows = try s.db.query(
            "SELECT id,mime,bytes FROM generated_images WHERE attempt_id=?1 ORDER BY id",
            &.{int(attempt)},
        );
        defer rows.deinit();
        var result: std.ArrayList(Image) = .empty;
        while (try rows.next()) {
            if (result.items.len == image_count_limit) return error.ReadFailed;
            const mime = (try rows.text(1)) orelse return error.ReadFailed;
            if (!imageMime(mime)) return error.ReadFailed;
            try result.append(a, .{
                .id = try rows.integer(0),
                .mime = try a.dupe(u8, mime),
                .bytes = try copyBlob(a, rows, 2, image_byte_limit),
            });
        }
        return result.items;
    }

    pub fn image(s: Store, a: Allocator, attempt: i64, id: i64) (ReadError || error{NotFound})!Image {
        var rows = try s.db.query(
            "SELECT mime,bytes FROM generated_images WHERE attempt_id=?1 AND id=?2",
            &.{ int(attempt), int(id) },
        );
        defer rows.deinit();
        if (!try rows.next()) return error.NotFound;
        const mime = (try rows.text(0)) orelse return error.ReadFailed;
        if (!imageMime(mime)) return error.ReadFailed;
        const owned_mime = try a.dupe(u8, mime);
        errdefer a.free(owned_mime);
        return .{
            .id = id,
            .mime = owned_mime,
            .bytes = try copyBlob(a, rows, 1, image_byte_limit),
        };
    }

    pub fn imageIds(s: Store, a: Allocator, attempt: i64) ReadError![]i64 {
        var rows = try s.db.query("SELECT id FROM generated_images WHERE attempt_id=?1 ORDER BY id", &.{int(attempt)});
        defer rows.deinit();
        var result: std.ArrayList(i64) = .empty;
        while (try rows.next()) {
            if (result.items.len == image_count_limit) return error.ReadFailed;
            try result.append(a, try rows.integer(0));
        }
        return result.items;
    }

    /// Appends a validated generated image to an existing attempt. No decoding is done here.
    pub fn addImage(s: Store, attempt: i64, mime: []const u8, bytes: []const u8) Error!i64 {
        if (!imageMime(mime) or bytes.len == 0 or bytes.len > image_byte_limit)
            return error.InvalidInput;
        {
            var rows = try s.db.query("SELECT (SELECT count(*) FROM generated_images " ++
                "WHERE attempt_id=a.id) FROM attempts a WHERE a.id=?1", &.{int(attempt)});
            defer rows.deinit();
            if (!try rows.next()) return error.NotFound;
            if (try rows.integer(0) >= image_count_limit) return error.InvalidInput;
        }
        return insert(s.db, "INSERT INTO generated_images(attempt_id,mime,bytes) VALUES(?1,?2,?3)", &.{ int(attempt), .{ .text = mime }, .{ .blob = bytes } });
    }

    // Internal orchestration hooks. Call inside the parent chat transaction.
    pub fn hasDraft(s: Store, conversation: i64) sqlite.Error!bool {
        var rows = try s.db.query("SELECT 1 FROM draft_attachments WHERE conversation_id=?1 LIMIT 1", &.{int(conversation)});
        defer rows.deinit();
        return rows.next();
    }

    pub fn snapshotDraft(s: Store, conversation: i64, turn: i64) sqlite.Error!void {
        _ = try s.db.execute("INSERT INTO turn_attachments(turn_id,name,mime,bytes) " ++
            "SELECT ?2,name,mime,bytes FROM draft_attachments WHERE conversation_id=?1 ORDER BY id", &.{ int(conversation), int(turn) });
        _ = try s.db.execute("DELETE FROM draft_attachments WHERE conversation_id=?1", &.{int(conversation)});
    }

    pub fn snapshotOptions(s: Store, attempt: i64, options: Composer) Error!void {
        if (options.image_model) |model| try validateText(model, model_limit, false);
        try change(s.db, "INSERT INTO attempt_options VALUES(?1,?2,?3)", &.{
            int(attempt), int(@intFromBool(options.web_search)), optionalText(options.image_model),
        });
    }

    pub fn saveSources(s: Store, attempt: i64, items: []const Source) Error!void {
        if (items.len > source_count_limit) return error.InvalidInput;
        var bytes: usize = 0;
        for (items, 0..) |source, position| {
            try validateText(source.url, url_limit, false);
            try validateText(source.title, title_limit, true);
            bytes += source.url.len + source.title.len;
            if (bytes > source_byte_limit) return error.InvalidInput;
            try change(s.db, "INSERT INTO attempt_sources VALUES(?1,?2,?3,?4)", &.{
                int(attempt),              int(@intCast(position)), .{ .text = source.url },
                .{ .text = source.title },
            });
        }
    }

    pub fn copyBranch(s: Store, original: i64, branch: i64) sqlite.Error!void {
        const ids = [_]Value{ int(original), int(branch) };
        _ = try s.db.execute("INSERT INTO composer_options " ++
            "SELECT ?2,web_search,image_model FROM composer_options WHERE conversation_id=?1", &ids);
        // Copy only rows for turns/attempts that actually exist in the new conversation, by position.
        const turn_map = "FROM turns src JOIN turns dst ON dst.position=src.position ";
        const conversations = "WHERE src.conversation_id=?1 AND dst.conversation_id=?2 ";
        _ = try s.db.execute("INSERT INTO turn_attachments(turn_id,name,mime,bytes) " ++
            "SELECT dst.id,x.name,x.mime,x.bytes " ++ turn_map ++
            "JOIN turn_attachments x ON x.turn_id=src.id " ++ conversations ++ "ORDER BY x.id", &ids);
        const attempt_map = turn_map ++ "JOIN attempts a ON a.turn_id=src.id " ++
            "JOIN attempts b ON b.turn_id=dst.id AND b.position=a.position ";
        _ = try s.db.execute("INSERT INTO attempt_options SELECT b.id,x.web_search,x.image_model " ++
            attempt_map ++ "JOIN attempt_options x ON x.attempt_id=a.id " ++ conversations, &ids);
        _ = try s.db.execute("INSERT INTO attempt_sources SELECT b.id,x.position,x.url,x.title " ++
            attempt_map ++ "JOIN attempt_sources x ON x.attempt_id=a.id " ++ conversations, &ids);
        _ = try s.db.execute("INSERT INTO generated_images(attempt_id,mime,bytes) " ++
            "SELECT b.id,x.mime,x.bytes " ++ attempt_map ++
            "JOIN generated_images x ON x.attempt_id=a.id " ++ conversations ++ "ORDER BY x.id", &ids);
        _ = try s.db.execute("INSERT INTO attempt_rounds SELECT b.id,x.position,x.input_tokens," ++
            "x.output_tokens,x.call_id,x.prompt,x.size,x.outcome " ++ attempt_map ++
            "JOIN attempt_rounds x ON x.attempt_id=a.id " ++ conversations, &ids);
    }
};

fn readBool(rows: sqlite.Rows, column: c_int) sqlite.Error!bool {
    return switch (try rows.integer(column)) {
        0 => false,
        1 => true,
        else => error.ReadFailed,
    };
}

fn copyBlob(a: Allocator, rows: sqlite.Rows, column: c_int, limit: usize) ReadError![]u8 {
    const bytes = try rows.blob(column);
    if (bytes.len > limit) return error.ReadFailed;
    return a.dupe(u8, bytes);
}

fn readText(
    a: Allocator,
    rows: sqlite.Rows,
    column: c_int,
    limit: usize,
    allow_blank: bool,
) ReadError![]const u8 {
    return copyText(a, (try rows.text(column)) orelse return error.ReadFailed, limit, allow_blank);
}

fn copyText(a: Allocator, text: []const u8, limit: usize, allow_blank: bool) ReadError![]const u8 {
    validateText(text, limit, allow_blank) catch return error.ReadFailed;
    return a.dupe(u8, text);
}

fn validateText(text: []const u8, limit: usize, allow_blank: bool) Error!void {
    if (text.len > limit or !std.unicode.utf8ValidateSlice(text) or
        std.mem.indexOfScalar(u8, text, 0) != null or
        (!allow_blank and std.mem.trim(u8, text, whitespace).len == 0)) return error.InvalidInput;
}

fn imageMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or std.mem.eql(u8, mime, "image/jpeg") or
        std.mem.eql(u8, mime, "image/gif") or std.mem.eql(u8, mime, "image/webp");
}

fn checkAttachment(mime: []const u8, bytes: []const u8) Error!void {
    if (bytes.len == 0) return error.InvalidInput;
    if (std.mem.eql(u8, mime, "text/plain")) {
        if (bytes.len > attachment_text_limit or !std.unicode.utf8ValidateSlice(bytes))
            return error.InvalidInput;
    } else if (!imageMime(mime) or bytes.len > image_byte_limit) return error.InvalidInput;
}

pub fn change(db: *const sqlite.Database, sql: [:0]const u8, values: []const Value) Error!void {
    if (try db.execute(sql, values) != 1) return error.NotFound;
}

pub fn insert(db: *const sqlite.Database, sql: [:0]const u8, values: []const Value) Error!i64 {
    try change(db, sql, values);
    return db.scalarInt("SELECT last_insert_rowid()");
}

pub fn int(n: i64) Value {
    return .{ .integer = n };
}

pub fn optionalText(text: ?[]const u8) Value {
    return if (text) |bytes| .{ .text = bytes } else .null_value;
}
