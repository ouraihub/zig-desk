//! Host-only search credential persistence. Views receive Metadata, never Store or Secret.
//! Operations return typed failures without logging inputs or creating a second error owner.
//! The host action that calls this store owns the final, allowlisted diagnostic.
const std = @import("std");
const support = @import("zig_kit_support");
const sqlite = support.sqlite;
const secrets = support.secrets;
const Allocator = std.mem.Allocator;

pub const Id = [32]u8;
pub const Metadata = struct {
    id: Id,
    label: ?[]const u8,
    masked: []const u8,
    enabled: bool,
    busy: bool = false,

    /// Releases the snapshot using the allocator passed to metadata().
    pub fn deinit(snapshot: Metadata, allocator: Allocator) void {
        if (snapshot.label) |label| allocator.free(label);
        allocator.free(snapshot.masked);
    }
};

pub const Store = struct {
    db: *const sqlite.Database,
    io: std.Io,

    const InsertError = sqlite.Error || secrets.Error || std.Io.RandomSecureError;
    const ReadError = sqlite.Error || Allocator.Error;
    const InsertRows = struct { provider: []const u8, values: [5]sqlite.Value };
    const UpdateError = sqlite.Error || error{ InvalidInput, CredentialNotFound };

    /// The caller owns (and clears) plaintext. No saved state is published before commit.
    /// Provider and label are nonsecret host inputs; masked is never derived from plaintext.
    pub fn insert(
        store: Store,
        allocator: Allocator,
        provider: []const u8,
        label: ?[]const u8,
        enabled: bool,
        plaintext: []const u8,
    ) InsertError!Id {
        if (provider.len == 0 or !validText(provider) or !validLabel(label))
            return error.InvalidInput;
        const ciphertext = try secrets.seal(allocator, plaintext);
        defer allocator.free(ciphertext);
        var random: [16]u8 = undefined;
        try store.io.randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        try store.db.transaction(InsertRows{
            .provider = provider,
            .values = [5]sqlite.Value{
                .{ .text = &id },
                .{ .text = provider },
                labelValue(label),
                .{ .integer = @intFromBool(enabled) },
                .{ .blob = ciphertext },
            },
        }, insertRows);
        return id;
    }

    fn insertRows(db: *const sqlite.Database, context: InsertRows) sqlite.Error!void {
        // A09 only provisions a storage parent, not an endpoint or an enabled service.
        _ = try db.execute(
            "INSERT INTO search_configs(provider,enabled) SELECT ?1,0 " ++
                "WHERE NOT EXISTS (SELECT 1 FROM search_configs WHERE provider=?1)",
            &.{.{ .text = context.provider }},
        );
        if (try db.execute(
            "INSERT INTO search_keys(id,provider,position,label,masked,enabled,ciphertext) " ++
                "VALUES(?1,?2,(SELECT COALESCE(MAX(position),-1)+1 FROM search_keys " ++
                "WHERE provider=?2),?3,'********',?4,?5)",
            &context.values,
        ) != 1) return error.WriteFailed;
    }

    /// Atomically changes only metadata. Neither reads nor writes ciphertext.
    /// Label is nonsecret host input, never a secret editor value.
    pub fn updateMetadata(store: Store, id: Id, label: ?[]const u8, enabled: bool) UpdateError!void {
        if (!validLabel(label)) return error.InvalidInput;
        if (try store.db.execute(
            "UPDATE search_keys SET label=?2,enabled=?3 WHERE id=?1",
            &.{ .{ .text = &id }, labelValue(label), .{ .integer = @intFromBool(enabled) } },
        ) != 1) return error.CredentialNotFound;
    }

    /// Returns an owned view snapshot, or null for an absent ID. No decryption occurs.
    pub fn metadata(store: Store, allocator: Allocator, id: Id) ReadError!?Metadata {
        var rows = try store.db.query(
            "SELECT label,masked,enabled FROM search_keys WHERE id=?1",
            &.{.{ .text = &id }},
        );
        defer rows.deinit();
        if (!try rows.next()) return null;
        const enabled = switch (try rows.integer(2)) {
            0 => false,
            1 => true,
            else => return error.ReadFailed,
        };
        const mask = (try rows.text(1)) orelse return error.ReadFailed;
        const label = if (try rows.text(0)) |text| try allocator.dupe(u8, text) else null;
        errdefer if (label) |bytes| allocator.free(bytes);
        return .{
            .id = id,
            .label = label,
            .masked = try allocator.dupe(u8, mask),
            .enabled = enabled,
        };
    }

    /// Explicit host-only read (including disabled rows). Caller must deinit the Secret.
    /// Null means absent; corrupt ciphertext never returns an empty or fallback credential.
    pub fn openSecret(
        store: Store,
        allocator: Allocator,
        id: Id,
    ) (sqlite.Error || secrets.Error)!?*secrets.Secret {
        var rows = try store.db.query(
            "SELECT ciphertext FROM search_keys WHERE id=?1",
            &.{.{ .text = &id }},
        );
        defer rows.deinit();
        if (!try rows.next()) return null;
        return try secrets.open(allocator, rows.blob(0) catch return error.SecretUnavailable);
    }
};

fn validText(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text) and std.mem.indexOfScalar(u8, text, 0) == null;
}

fn validLabel(label: ?[]const u8) bool {
    return if (label) |text| validText(text) else true;
}

fn labelValue(label: ?[]const u8) sqlite.Value {
    return if (label) |text| .{ .text = text } else .null_value;
}

pub const prefs_sql = "CREATE TABLE prefs (key TEXT PRIMARY KEY, schema INTEGER NOT NULL, " ++
    "value_json TEXT NOT NULL, updated_ms INTEGER NOT NULL)";
const configs_sql = "CREATE TABLE search_configs (provider TEXT NOT NULL PRIMARY KEY, " ++
    "endpoint TEXT, username TEXT, enabled INTEGER NOT NULL CHECK(enabled IN (0,1)), " ++
    "preferred_key_id TEXT, FOREIGN KEY(provider,preferred_key_id) " ++
    "REFERENCES search_keys(provider,id) DEFERRABLE INITIALLY DEFERRED)";
const keys_sql = "CREATE TABLE search_keys (id TEXT NOT NULL PRIMARY KEY, " ++
    "provider TEXT NOT NULL REFERENCES search_configs(provider) ON DELETE CASCADE, " ++
    "position INTEGER NOT NULL CHECK(typeof(position)='integer' AND position>=0), " ++
    "label TEXT, masked TEXT NOT NULL, enabled INTEGER NOT NULL CHECK(enabled IN (0,1)), " ++
    "ciphertext BLOB NOT NULL CHECK(typeof(ciphertext)='blob' AND length(ciphertext)>0), " ++
    "UNIQUE(provider,id))";
const credential_sql = configs_sql ++ ";" ++ keys_sql;
pub const initial_sql = prefs_sql ++ ";" ++ credential_sql;

/// Shipped v1 contained just prefs. Only that exact predecessor can gain the v1 tables.
/// Refuse partial layouts, foreign definitions, and unexpected user schema objects.
pub fn ensureSchema(db: *const sqlite.Database) sqlite.Error!void {
    switch (try classify(db)) {
        .legacy => try db.transaction({}, upgrade),
        .current => {},
    }
}

fn upgrade(db: *const sqlite.Database, _: void) sqlite.Error!void {
    if (try classify(db) != .legacy) return error.StoreSchemaInvalid;
    try db.exec(credential_sql);
    if (try classify(db) != .current) return error.StoreSchemaInvalid;
}

fn classify(db: *const sqlite.Database) sqlite.Error!enum { legacy, current } {
    // sqlite_master (not sqlite_schema) is compatible with older system SQLite versions.
    var rows = try db.query(
        "SELECT name,type,sql FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'",
        &.{},
    );
    defer rows.deinit();
    var prefs = false;
    var configs = false;
    var keys = false;
    while (try rows.next()) {
        const kind = (try rows.text(1)) orelse return error.StoreSchemaInvalid;
        if (!std.mem.eql(u8, kind, "table")) return error.StoreSchemaInvalid;
        const name = (try rows.text(0)) orelse return error.StoreSchemaInvalid;
        const ddl = (try rows.text(2)) orelse return error.StoreSchemaInvalid;
        const spec = for ([_]struct { []const u8, *bool, []const u8 }{
            .{ "prefs", &prefs, prefs_sql },
            .{ "search_configs", &configs, configs_sql },
            .{ "search_keys", &keys, keys_sql },
        }) |entry| {
            if (std.mem.eql(u8, name, entry[0])) break .{ entry[1], entry[2] };
        } else return error.StoreSchemaInvalid;
        if (spec[0].* or !std.mem.eql(u8, ddl, spec[1])) return error.StoreSchemaInvalid;
        spec[0].* = true;
    }
    if (!prefs or configs != keys) return error.StoreSchemaInvalid;
    return if (configs) .current else .legacy;
}
