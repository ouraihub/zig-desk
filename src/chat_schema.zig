//! Product chat schema. Add-on tables leave the shipped v1 text tables and ledger intact.

const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;

pub const now_ms = "(CAST(strftime('%s','now') AS INTEGER)*1000 + " ++
    "CAST(substr(strftime('%f','now'),4,3) AS INTEGER))";
const recent_limit = 12;
const recent_limit_sql = std.fmt.comptimePrint("{d}", .{recent_limit});
pub const untitled = "新对话";
pub const branch_suffix = "（分支）";
const title_default = "    title TEXT NOT NULL DEFAULT '" ++ untitled ++ "',";

pub const initial: [:0]const u8 =
    \\CREATE TABLE conversations (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
++ "\n" ++ title_default ++ "\n" ++
    \\    draft TEXT NOT NULL DEFAULT '',
    \\    model TEXT,
    \\    effort TEXT,
    \\    CHECK (model IS NOT NULL OR effort IS NULL)
    \\);
    \\CREATE TABLE turns (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    \\    position INTEGER NOT NULL CHECK (typeof(position)='integer' AND position>=0),
    \\    input TEXT NOT NULL,
    \\    UNIQUE (conversation_id, position)
    \\);
    \\CREATE TABLE attempts (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    turn_id INTEGER NOT NULL REFERENCES turns(id) ON DELETE CASCADE,
    \\    position INTEGER NOT NULL CHECK (typeof(position)='integer' AND position>=0),
    \\    parent_position INTEGER CHECK (parent_position IS NULL OR
    \\        (typeof(parent_position)='integer' AND parent_position>=0 AND parent_position<position)),
    \\    model TEXT NOT NULL,
    \\    effort TEXT,
    \\    status TEXT NOT NULL DEFAULT 'running'
    \\        CHECK (status IN ('running','completed','failed','cancelled','timeout','interrupted')),
    \\    output TEXT NOT NULL DEFAULT '',
    \\    chosen INTEGER NOT NULL DEFAULT 0 CHECK (chosen=0 OR (chosen=1 AND status='completed')),
    \\    finished_ms INTEGER,
    \\    UNIQUE (turn_id, position),
    \\    FOREIGN KEY (turn_id, parent_position) REFERENCES attempts(turn_id, position)
    \\);
    \\CREATE UNIQUE INDEX chosen_per_turn ON attempts(turn_id) WHERE chosen=1;
    \\CREATE UNIQUE INDEX running_per_turn ON attempts(turn_id) WHERE status='running';
    \\CREATE TABLE usage_requests (
    \\    request_id INTEGER PRIMARY KEY,
    \\    started_ms INTEGER NOT NULL,
    \\    model TEXT NOT NULL,
    \\    effort TEXT,
    \\    input_tokens TEXT,
    \\    output_tokens TEXT
    \\);
    \\CREATE INDEX usage_started ON usage_requests(started_ms);
    \\CREATE TABLE defaults (
    \\    id INTEGER PRIMARY KEY CHECK (id=1),
    \\    model TEXT NOT NULL,
    \\    effort TEXT
    \\);
    \\CREATE TABLE recents (
    \\    request_id INTEGER PRIMARY KEY,
    \\    model TEXT NOT NULL,
    \\    effort TEXT
    \\);
;

// The SQLite adapter owns user_version=1. Adopt only the exact base or complete extended schema.
const addons: [:0]const u8 =
    \\CREATE TABLE toolbar_preference (
    \\    id INTEGER PRIMARY KEY CHECK (id=1),
    \\    encoded BLOB NOT NULL
    \\);
    \\CREATE TABLE composer_options (
    \\    conversation_id INTEGER PRIMARY KEY REFERENCES conversations(id) ON DELETE CASCADE,
    \\    web_search INTEGER NOT NULL DEFAULT 0 CHECK (web_search IN (0,1)),
    \\    image_model TEXT
    \\);
    \\CREATE TABLE draft_attachments (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    \\    name TEXT NOT NULL,
    \\    mime TEXT NOT NULL,
    \\    bytes BLOB NOT NULL
    \\);
    \\CREATE INDEX draft_attachment_order ON draft_attachments(conversation_id,id);
    \\CREATE TABLE turn_attachments (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    turn_id INTEGER NOT NULL REFERENCES turns(id) ON DELETE CASCADE,
    \\    name TEXT NOT NULL,
    \\    mime TEXT NOT NULL,
    \\    bytes BLOB NOT NULL
    \\);
    \\CREATE INDEX turn_attachment_order ON turn_attachments(turn_id,id);
    \\CREATE TABLE attempt_options (
    \\    attempt_id INTEGER PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE,
    \\    web_search INTEGER NOT NULL CHECK (web_search IN (0,1)),
    \\    image_model TEXT
    \\);
    \\CREATE TABLE attempt_sources (
    \\    attempt_id INTEGER NOT NULL REFERENCES attempts(id) ON DELETE CASCADE,
    \\    position INTEGER NOT NULL CHECK (position>=0),
    \\    url TEXT NOT NULL,
    \\    title TEXT NOT NULL,
    \\    PRIMARY KEY (attempt_id,position)
    \\) WITHOUT ROWID;
    \\CREATE TABLE generated_images (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    attempt_id INTEGER NOT NULL REFERENCES attempts(id) ON DELETE CASCADE,
    \\    mime TEXT NOT NULL,
    \\    bytes BLOB NOT NULL
    \\);
    \\CREATE INDEX generated_image_order ON generated_images(attempt_id,id);
;

const selection: [:0]const u8 =
    \\CREATE TABLE chat_selection (
    \\    id INTEGER PRIMARY KEY CHECK (id=1),
    \\    conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE
    \\);
;
const activity = @import("chat_activity.zig").ddl;

/// Verify exact DDL before migrating or recovering existing attempts.
pub fn ensure(db: *const sqlite.Database) sqlite.Error!void {
    const base_count = try verifyDDL(db, initial);
    const actual_count = try db.scalarInt(
        "SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'",
    );
    if (actual_count == base_count) {
        return db.execTransaction(addons ++ "\n" ++ selection ++ "\n" ++ activity);
    }
    const extended_count = base_count + try verifyDDL(db, addons);
    if (actual_count == extended_count) return db.execTransaction(selection ++ "\n" ++ activity);
    const selected_count = extended_count + try verifyDDL(db, selection);
    if (actual_count == selected_count) return db.execTransaction(activity);
    if (actual_count != selected_count + try verifyDDL(db, activity))
        return error.StoreSchemaInvalid;
}

fn verifyDDL(db: *const sqlite.Database, sql: []const u8) sqlite.Error!i64 {
    var statements = std.mem.tokenizeScalar(u8, sql, ';');
    var count: i64 = 0;
    while (statements.next()) |statement| {
        const ddl = std.mem.trim(u8, statement, "\n");
        if (ddl.len == 0) continue;
        var rows = try db.query("SELECT count(*) FROM sqlite_master WHERE sql=?1", &.{
            .{ .text = ddl },
        });
        defer rows.deinit();
        if (!try rows.next() or try rows.integer(0) != 1) return error.StoreSchemaInvalid;
        count += 1;
    }
    return count;
}

pub const recover = "UPDATE attempts SET status='interrupted',finished_ms=" ++ now_ms ++
    " WHERE status='running'";
pub const spend = "INSERT INTO usage_requests(request_id,started_ms,model,effort) VALUES(?1," ++
    now_ms ++ ",?2,?3)";
pub const trim_recents = "DELETE FROM recents WHERE request_id IN (" ++
    "SELECT request_id FROM recents ORDER BY request_id DESC LIMIT -1 OFFSET " ++
    recent_limit_sql ++ ")";
