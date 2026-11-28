//! Host-owned model catalog. Read and write on the database's owning thread.
const std = @import("std");
const support = @import("zig_kit_support");
const sqlite = support.sqlite;
const secrets = support.secrets;
const Allocator = std.mem.Allocator;

pub const creation = @import("provider_create.zig");
pub const presets = @import("zig_kit_provider_presets");
pub const Protocol = presets.Protocol;
pub const Kind = enum { provider, endpoint, key, model };
pub const Ref = struct { kind: Kind, id: []const u8, parent: []const u8 = "" };

pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    enabled: bool,
    avatar: creation.Avatar = .initial,
};
pub const Endpoint = struct {
    id: []const u8,
    provider_id: []const u8,
    name: []const u8,
    base_url: []const u8,
    protocol: Protocol,
    enabled: bool,
};
pub const Key = struct {
    id: []const u8,
    endpoint_id: []const u8,
    label: []const u8,
    masked: []const u8,
    enabled: bool,
};
pub const model_type = presets.model_type;
pub const Purpose = model_type.Purpose;
pub const Caps = @import("metadata.zig").Caps;
pub const settings = @import("model_settings.zig");
const sync = @import("catalog_sync.zig");

pub const Model = struct {
    endpoint_id: []const u8,
    model_id: []const u8,
    settings_json: []const u8,
    display_name: ?[]const u8 = null,
    group_name: ?[]const u8 = null, // Saved group; the list falls back to the ID prefix.
    purpose: ?Purpose = null, // Saved type; null when the row does not name one.
    caps: Caps = .{},
    manual: bool = true,
};

pub const Snapshot = struct {
    providers: []const Provider = &.{},
    endpoints: []const Endpoint = &.{},
    keys: []const Key = &.{},
    models: []const Model = &.{},
    arena: ?std.heap.ArenaAllocator = null,

    /// Releases all owned rows and strings together. Do not copy an owned snapshot.
    pub fn deinit(snapshot: *Snapshot) void {
        if (snapshot.arena) |*arena| arena.deinit();
        snapshot.* = .{};
    }

    /// First enabled key on a route, in saved order.
    pub fn enabledKey(snapshot: Snapshot, endpoint: []const u8) ?Key {
        for (snapshot.keys) |key| {
            if (key.enabled and std.mem.eql(u8, key.endpoint_id, endpoint)) return key;
        }
        return null;
    }

    /// Key shown on the route's main row: the enabled one, else the first saved.
    pub fn primaryKey(snapshot: Snapshot, endpoint: []const u8) ?Key {
        return snapshot.enabledKey(endpoint) orelse for (snapshot.keys) |key| {
            if (std.mem.eql(u8, key.endpoint_id, endpoint)) break key;
        } else null;
    }
};

pub const Mutation = union(enum) {
    provider: struct { id: ?[]const u8, name: []const u8 },
    endpoint: struct {
        id: ?[]const u8,
        provider_id: []const u8,
        name: []const u8,
        base_url: []const u8,
        protocol: Protocol,
    },
    key: struct { id: ?[]const u8, endpoint_id: []const u8, label: []const u8, secret: []const u8 },
    model: struct {
        existing: bool,
        endpoint_id: []const u8,
        model_id: []const u8,
        settings_json: []const u8,
    },
    toggle: struct { ref: Ref, enabled: bool },
    delete: Ref,
};

pub const ReadError = sqlite.Error || Allocator.Error;
pub const ApplyError = sqlite.Error || secrets.Error || std.Io.RandomSecureError ||
    error{ InvalidInput, NotFound, DuplicateModel, PresetProtected };

pub const new_provider_enabled = false;
pub const new_key_enabled = true;
const new_model_manual = true;
pub const key_mask = "********";
pub const max_name_bytes = 256;
const max_label_bytes = 256;
pub const max_id_bytes = route_url.max_id_bytes;
pub const max_secret_bytes = 16 * 1024;
const max_settings_bytes = 16 * 1024;

const endpoint_enabled_column = "enabled";
const default_endpoint_enabled_sql = "1";
pub const endpoint_enabled_sql = endpoint_enabled_column ++
    " INTEGER NOT NULL DEFAULT " ++ default_endpoint_enabled_sql ++
    " CHECK (" ++ endpoint_enabled_column ++ " IN (0, 1))";

pub const insert_provider_sql = "INSERT INTO providers(id,name,enabled,position) " ++
    "VALUES(?1,?2,?3,(SELECT COALESCE(MAX(position),-1)+1 FROM providers))";
pub const insert_endpoint_sql = "INSERT INTO endpoints(id,provider_id,name,base_url,protocol,position) " ++
    "SELECT ?1,id,?3,?4,?5,(SELECT COALESCE(MAX(position),-1)+1 " ++
    "FROM endpoints WHERE provider_id=?2) FROM providers WHERE id=?2";
pub const insert_key_sql = "INSERT INTO endpoint_keys(id,endpoint_id,label,masked,ciphertext,enabled,position) " ++
    "SELECT ?1,id,?3,?4,?5,?6,(SELECT COALESCE(MAX(position),-1)+1 " ++
    "FROM endpoint_keys WHERE endpoint_id=?2) FROM endpoints WHERE id=?2";

/// Add the v1 endpoint flag under the host's data-root lock. The default covers old and new rows.
pub fn ensureSchema(db: *const sqlite.Database) sqlite.Error!void {
    {
        var rows = try db.query("PRAGMA table_info(endpoints)", &.{});
        defer rows.deinit();
        if (!try rows.next()) return error.StoreSchemaInvalid;
        while (true) {
            const name = (try rows.text(1)) orelse return error.StoreSchemaInvalid;
            if (std.mem.eql(u8, name, endpoint_enabled_column)) return;
            if (!try rows.next()) break;
        }
    }
    try db.exec("ALTER TABLE endpoints ADD COLUMN " ++ endpoint_enabled_sql);
}

pub const Catalog = struct {
    db: *const sqlite.Database,
    io: std.Io,

    /// Returns an owned snapshot containing metadata only, in saved sibling order.
    pub fn read(catalog: Catalog, allocator: Allocator) ReadError!Snapshot {
        var snapshot: Snapshot = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer snapshot.deinit();
        const a = snapshot.arena.?.allocator();
        const db = catalog.db;
        snapshot.providers = try readRows(
            Provider,
            db,
            a,
            "SELECT p.id,p.name,p.enabled,COALESCE(a.avatar,x'00') FROM providers p " ++
                "LEFT JOIN provider_avatars a ON p.id=a.provider_id ORDER BY p.position,p.id",
        );
        snapshot.endpoints = try readRows(
            Endpoint,
            db,
            a,
            "SELECT id,provider_id,name,base_url,protocol,enabled FROM endpoints " ++
                "ORDER BY provider_id,position,id",
        );
        snapshot.keys = try readRows(
            Key,
            db,
            a,
            "SELECT id,endpoint_id,label,enabled FROM endpoint_keys ORDER BY endpoint_id,position,id",
        );
        snapshot.models = try readRows(
            Model,
            db,
            a,
            "SELECT m.endpoint_id,m.model_id,m.settings_json,m.manual,e.protocol FROM models m " ++
                "JOIN endpoints e ON e.id=m.endpoint_id ORDER BY m.endpoint_id,m.position,m.model_id",
        );
        return snapshot;
    }

    /// Commits one mutation. The caller owns and clears any plaintext passed to this method.
    pub fn apply(catalog: Catalog, allocator: Allocator, mutation: Mutation) ApplyError!void {
        const db = catalog.db;
        switch (mutation) {
            .provider => |p| {
                if (!validRequired(p.name, max_name_bytes)) return error.InvalidInput;
                if (p.id) |id| {
                    if (!validId(id, max_id_bytes)) return error.InvalidInput;
                    return writeOne(db, "UPDATE providers SET name=?2 WHERE id=?1", &.{
                        text(id), text(p.name),
                    });
                }
                const id = try catalog.newId();
                return insertOne(db, insert_provider_sql, &.{
                    text(&id), text(p.name), flag(new_provider_enabled),
                });
            },
            .endpoint => |e| {
                if (!validId(e.provider_id, max_id_bytes) or !validRequired(e.name, max_name_bytes) or
                    !route_url.valid(e.base_url)) return error.InvalidInput;
                const protocol = text(@tagName(e.protocol));
                if (e.id) |id| {
                    if (!validId(id, max_id_bytes)) return error.InvalidInput;
                    return writeOne(db, "UPDATE endpoints SET name=?3,base_url=?4,protocol=?5 " ++
                        "WHERE id=?1 AND provider_id=?2", &.{
                        text(id), text(e.provider_id), text(e.name), text(e.base_url), protocol,
                    });
                }
                const id = try catalog.newId();
                return writeOne(db, insert_endpoint_sql, &.{
                    text(&id), text(e.provider_id), text(e.name), text(e.base_url), protocol,
                });
            },
            .key => |k| {
                if (!validId(k.endpoint_id, max_id_bytes) or checkedText(k.label, max_label_bytes) == null or
                    (k.id == null and k.secret.len == 0) or
                    (k.secret.len != 0 and !validRequired(k.secret, max_secret_bytes)))
                    return error.InvalidInput;
                if (k.id) |id| if (!validId(id, max_id_bytes)) return error.InvalidInput;
                const label = if (k.label.len == 0) sqlite.Value.null_value else text(k.label);
                if (k.secret.len == 0) return writeOne(db, comptime "UPDATE endpoint_keys SET label=?3 WHERE " ++ identity(.key), &.{
                    text(k.id orelse return error.InvalidInput), text(k.endpoint_id), label,
                });
                const ciphertext = try secrets.seal(allocator, k.secret);
                defer allocator.free(ciphertext);
                const sealed: sqlite.Value = .{ .blob = ciphertext };
                if (k.id) |id| return writeOne(db, comptime "UPDATE endpoint_keys SET label=?3,masked=?4,ciphertext=?5 WHERE " ++
                    identity(.key), &.{
                    text(id), text(k.endpoint_id), label, text(key_mask), sealed,
                });
                const id = try catalog.newId();
                return writeOne(db, insert_key_sql, &.{
                    text(&id), text(k.endpoint_id), label, text(key_mask), sealed, flag(new_key_enabled),
                });
            },
            .model => |m| {
                if (!validId(m.endpoint_id, max_id_bytes) or !validId(m.model_id, max_id_bytes) or
                    m.settings_json.len > max_settings_bytes) return error.InvalidInput;
                const ids = [_]sqlite.Value{ text(m.model_id), text(m.endpoint_id) };
                const json = text(m.settings_json);
                if (m.existing) return writeOne(db, comptime "UPDATE models SET settings_json=?3 WHERE " ++ identity(.model), &.{
                    ids[0], ids[1], json,
                });
                const count = try db.execute(comptime "INSERT INTO models" ++
                    "(model_id,endpoint_id,settings_json,manual,position) " ++
                    "SELECT ?1,id,?3,?4,(SELECT COALESCE(MAX(position),-1)+1 " ++
                    "FROM models WHERE endpoint_id=?2) FROM endpoints WHERE id=?2 " ++
                    "AND NOT EXISTS(SELECT 1 FROM models WHERE " ++ identity(.model) ++ ")", &.{
                    ids[0], ids[1], json, flag(new_model_manual),
                });
                if (count == 1) return;
                if (try exists(db, comptime "SELECT 1 FROM models WHERE " ++ identity(.model), &ids))
                    return error.DuplicateModel;
                if (!try exists(db, "SELECT 1 FROM endpoints WHERE id=?1", ids[1..]))
                    return error.NotFound;
                return error.WriteFailed;
            },
            .toggle => |t| {
                if (!validRef(t.ref)) return error.InvalidInput;
                switch (t.ref.kind) {
                    .model => return error.InvalidInput,
                    inline else => |kind| {
                        const ids = refValues(t.ref);
                        const enabled = flag(t.enabled);
                        if (kind == .provider) return writeOne(
                            db,
                            comptime "UPDATE providers SET enabled=?2 WHERE " ++ identity(.provider),
                            &.{ ids[0], enabled },
                        );
                        return writeOne(
                            db,
                            comptime "UPDATE " ++ table(kind) ++ " SET enabled=?3 WHERE " ++ identity(kind),
                            &.{ ids[0], ids[1], enabled },
                        );
                    },
                }
            },
            .delete => |ref| {
                if (!validRef(ref)) return error.InvalidInput;
                if (ref.kind == .provider and preset(ref.id) != null)
                    return error.PresetProtected;
                var deleted = false;
                try db.transaction(Delete{ .ref = ref, .deleted = &deleted }, deleteRow);
                if (!deleted) return error.NotFound;
            },
        }
    }
    pub const Synced = sync.Synced;
    pub fn setSynced(catalog: Catalog, endpoint_id: []const u8, models: []const Synced, on: bool) ApplyError!void {
        return sync.setSynced(catalog.db, endpoint_id, models, on);
    }
    pub fn addDiscovered(catalog: Catalog, endpoint_id: []const u8, models: []const Synced) (ApplyError || error{CatalogLimit})!usize {
        return sync.addDiscovered(catalog.db, endpoint_id, models);
    }
    pub fn setPurpose(catalog: Catalog, a: Allocator, endpoint_id: []const u8, model_id: []const u8, purpose: Purpose) ApplyError!void {
        return sync.setPurpose(catalog.db, a, endpoint_id, model_id, purpose);
    }
    pub fn removeModels(catalog: Catalog, endpoint_id: []const u8, ids: []const []const u8) ApplyError!void {
        return sync.removeModels(catalog.db, endpoint_id, ids);
    }
    /// Opens one explicitly selected key on its owning route. Caller clears it via deinit.
    pub fn openKey(catalog: Catalog, a: Allocator, ref: Ref) ApplyError!*secrets.Secret {
        if (ref.kind != .key or !validRef(ref)) return error.InvalidInput;
        var rows = try catalog.db.query(
            comptime "SELECT ciphertext FROM endpoint_keys WHERE " ++ identity(.key),
            &refValues(ref),
        );
        defer rows.deinit();
        if (!try rows.next()) return error.NotFound;
        return secrets.open(a, rows.blob(0) catch return error.SecretUnavailable);
    }

    pub fn newId(catalog: Catalog) std.Io.RandomSecureError![32]u8 {
        var bytes: [16]u8 = undefined;
        try catalog.io.randomSecure(&bytes);
        return std.fmt.bytesToHex(bytes, .lower);
    }
};

fn readRows(
    comptime T: type,
    db: *const sqlite.Database,
    a: Allocator,
    sql: [:0]const u8,
) ReadError![]const T {
    var rows = try db.query(sql, &.{});
    defer rows.deinit();
    var result: std.ArrayList(T) = .empty;
    while (try rows.next()) {
        const item: T = switch (T) {
            Provider => .{
                .id = try readText(rows, a, 0),
                .name = try readText(rows, a, 1),
                .enabled = try readFlag(rows, 2),
                .avatar = switch (creation.decode(try rows.blob(3))) {
                    .image => |bytes| .{ .image = try a.dupe(u8, bytes) },
                    else => |choice| choice,
                },
            },
            Endpoint => .{
                .id = try readText(rows, a, 0),
                .provider_id = try readText(rows, a, 1),
                .name = try readText(rows, a, 2),
                .base_url = try readText(rows, a, 3),
                .protocol = try readProtocol(rows),
                .enabled = try readFlag(rows, 5),
            },
            Key => .{
                .id = try readText(rows, a, 0),
                .endpoint_id = try readText(rows, a, 1),
                .label = if (try rows.text(2)) |label| try a.dupe(u8, label) else "",
                .masked = key_mask,
                .enabled = try readFlag(rows, 3),
            },
            Model => blk: {
                const json = try readText(rows, a, 2);
                const id = try readText(rows, a, 1);
                const meta = try @import("metadata.zig").project(a, json, id, try readProtocol(rows));
                break :blk .{
                    .endpoint_id = try readText(rows, a, 0),
                    .model_id = id,
                    .settings_json = json,
                    .display_name = meta.name,
                    .group_name = meta.group,
                    .purpose = meta.purpose,
                    .caps = meta.caps,
                    .manual = try readFlag(rows, 3),
                };
            },
            else => @compileError("Unsupported catalog row type"),
        };
        try result.append(a, item);
    }
    return result.items;
}

fn readText(rows: sqlite.Rows, a: Allocator, column: c_int) ReadError![]const u8 {
    return a.dupe(u8, (try rows.text(column)) orelse return error.ReadFailed);
}

fn readProtocol(rows: sqlite.Rows) ReadError!Protocol {
    return std.meta.stringToEnum(Protocol, (try rows.text(4)) orelse return error.ReadFailed) orelse error.ReadFailed;
}

fn readFlag(rows: sqlite.Rows, column: c_int) sqlite.Error!bool {
    return switch (try rows.integer(column)) {
        0 => false,
        1 => true,
        else => error.ReadFailed,
    };
}

pub fn text(value: []const u8) sqlite.Value {
    return .{ .text = value };
}

fn flag(value: bool) sqlite.Value {
    return .{ .integer = @intFromBool(value) };
}

fn table(comptime kind: Kind) [:0]const u8 {
    return switch (kind) {
        .provider => "providers",
        .endpoint => "endpoints",
        .key => "endpoint_keys",
        .model => "models",
    };
}

fn identity(comptime kind: Kind) [:0]const u8 {
    return switch (kind) {
        .provider => "id=?1",
        .endpoint => "id=?1 AND provider_id=?2",
        .key => "id=?1 AND endpoint_id=?2",
        .model => "model_id=?1 AND endpoint_id=?2",
    };
}

fn refValues(ref: Ref) [2]sqlite.Value {
    return .{ text(ref.id), text(ref.parent) };
}

fn exists(
    db: *const sqlite.Database,
    sql: [:0]const u8,
    values: []const sqlite.Value,
) sqlite.Error!bool {
    var rows = try db.query(sql, values);
    defer rows.deinit();
    return rows.next();
}

fn writeOne(
    db: *const sqlite.Database,
    sql: [:0]const u8,
    values: []const sqlite.Value,
) (sqlite.Error || error{NotFound})!void {
    switch (try db.execute(sql, values)) {
        0 => return error.NotFound,
        1 => {},
        else => return error.WriteFailed,
    }
}

pub fn insertOne(
    db: *const sqlite.Database,
    sql: [:0]const u8,
    values: []const sqlite.Value,
) sqlite.Error!void {
    if (try db.execute(sql, values) != 1) return error.WriteFailed;
}

const Delete = struct { ref: Ref, deleted: *bool };

fn deleteRow(db: *const sqlite.Database, ctx: Delete) sqlite.Error!void {
    switch (ctx.ref.kind) {
        inline else => |kind| {
            const ids = refValues(ctx.ref);
            const values = ids[0..if (kind == .provider) 1 else 2];
            const target = comptime table(kind) ++ " WHERE " ++ identity(kind);
            if (!try exists(db, "SELECT 1 FROM " ++ target, values)) return;
            _ = try db.execute(comptime switch (kind) {
                .provider => "UPDATE endpoints SET preferred_key_id=NULL,preferred_model_id=NULL " ++
                    "WHERE provider_id=?1 AND (preferred_key_id IS NOT NULL " ++
                    "OR preferred_model_id IS NOT NULL)",
                .endpoint => "UPDATE endpoints SET preferred_key_id=NULL,preferred_model_id=NULL " ++
                    "WHERE " ++ identity(.endpoint) ++
                    " AND (preferred_key_id IS NOT NULL OR preferred_model_id IS NOT NULL)",
                .key => "UPDATE endpoints SET preferred_key_id=NULL " ++
                    "WHERE id=?2 AND preferred_key_id=?1",
                .model => "UPDATE endpoints SET preferred_model_id=NULL " ++
                    "WHERE id=?2 AND preferred_model_id=?1",
            }, values);
            if (try db.execute("DELETE FROM " ++ target, values) != 1) return error.WriteFailed;
            ctx.deleted.* = true;
        },
    }
}

fn validRef(ref: Ref) bool {
    return validId(ref.id, max_id_bytes) and
        (if (ref.kind == .provider) ref.parent.len == 0 else validId(ref.parent, max_id_bytes));
}

const isSpace = route_url.isSpace;
const checkedText = route_url.checkedText;
const validId = route_url.validId;

pub fn validRequired(bytes: []const u8, max: usize) bool {
    const view = checkedText(bytes, max) orelse return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (!isSpace(cp)) return true;
    return false;
}
pub const route_url = presets.config;
pub const preset = @import("metadata.zig").preset;
