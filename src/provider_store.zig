//! Host-owned catalog schema and first-run provisioning, under the data-root lock.
const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;
const presets = @import("zig_kit_provider_presets");
const catalog = @import("models/catalog.zig");

pub const application_id: u31 = 0x5A505256; // ZPRV
pub const filename = "providers.db";

const initialization_key = "presets_initialized";
const initialized_value = "1";
const initial_endpoint_suffix = "-main";
const initial_endpoint_name = "默认线路";
const initial_endpoint_position = 0;

const schema_start =
    \\CREATE TABLE providers (
    \\    id TEXT NOT NULL PRIMARY KEY,
    \\    name TEXT NOT NULL,
    \\    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
    \\    position INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0)
    \\);
    \\CREATE TABLE endpoints (
    \\    id TEXT NOT NULL PRIMARY KEY,
    \\    provider_id TEXT NOT NULL REFERENCES providers(id) ON DELETE CASCADE,
    \\    name TEXT NOT NULL,
    \\    base_url TEXT NOT NULL,
    \\    protocol TEXT NOT NULL CHECK (
    \\        protocol IN ('openai_chat', 'openai_responses', 'anthropic_messages')
    \\    ),
    \\    position INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
    \\    preferred_key_id TEXT,
    \\    preferred_model_id TEXT,
;

const schema_end =
    \\    FOREIGN KEY (id, preferred_key_id) REFERENCES endpoint_keys(endpoint_id, id)
    \\        DEFERRABLE INITIALLY DEFERRED,
    \\    FOREIGN KEY (id, preferred_model_id) REFERENCES models(endpoint_id, model_id)
    \\        DEFERRABLE INITIALLY DEFERRED
    \\);
    \\CREATE TABLE endpoint_keys (
    \\    id TEXT NOT NULL PRIMARY KEY,
    \\    endpoint_id TEXT NOT NULL REFERENCES endpoints(id) ON DELETE CASCADE,
    \\    position INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
    \\    label TEXT,
    \\    masked TEXT NOT NULL,
    \\    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
    \\    ciphertext BLOB NOT NULL CHECK (typeof(ciphertext) = 'blob' AND length(ciphertext) > 0),
    \\    UNIQUE (endpoint_id, id)
    \\);
    \\CREATE TABLE models (
    \\    endpoint_id TEXT NOT NULL REFERENCES endpoints(id) ON DELETE CASCADE,
    \\    model_id TEXT NOT NULL,
    \\    position INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
    \\    manual INTEGER NOT NULL CHECK (manual IN (0, 1)),
    \\    settings_json TEXT NOT NULL,
    \\    PRIMARY KEY (endpoint_id, model_id)
    \\);
    \\CREATE TABLE meta (key TEXT NOT NULL PRIMARY KEY, value TEXT NOT NULL);
;

const schema: [:0]const u8 =
    schema_start ++ "\n    " ++ catalog.endpoint_enabled_sql ++ ",\n" ++ schema_end;

pub fn open(io: std.Io, path: [:0]const u8) sqlite.Error!sqlite.Database {
    var db = try sqlite.Database.open(io, path, .{
        .application_id = application_id,
        .initial = schema,
    });
    errdefer db.deinit();
    try catalog.ensureSchema(&db);
    try db.exec(catalog.creation.schema);
    if (!(try initialized(&db))) try db.transaction({}, seed);
    return db;
}

fn initialized(db: *const sqlite.Database) sqlite.Error!bool {
    var rows = try db.query("SELECT value FROM meta WHERE key=?1", &.{
        .{ .text = initialization_key },
    });
    defer rows.deinit();
    if (!try rows.next()) return false;
    const value = (try rows.text(0)) orelse return error.StoreSchemaInvalid;
    if (!std.mem.eql(u8, value, initialized_value)) return error.StoreSchemaInvalid;
    return true;
}

fn seed(db: *const sqlite.Database, _: void) sqlite.Error!void {
    if (try initialized(db)) return;
    for (presets.builtins, 0..) |preset, position| {
        if (try db.execute(
            "INSERT INTO providers(id,name,enabled,position) VALUES(?1,?2,?3,?4)",
            &.{
                .{ .text = preset.id },
                .{ .text = preset.name },
                .{ .integer = @intFromBool(catalog.new_provider_enabled) },
                .{ .integer = @intCast(position) },
            },
        ) != 1) return error.WriteFailed;
        if (try db.execute(
            "INSERT INTO endpoints(id,provider_id,name,base_url,protocol,position) " ++
                "VALUES(?1 || ?2,?1,?3,?4,?5,?6)",
            &.{
                .{ .text = preset.id },
                .{ .text = initial_endpoint_suffix },
                .{ .text = initial_endpoint_name },
                .{ .text = preset.base_url },
                .{ .text = @tagName(preset.protocol) },
                .{ .integer = initial_endpoint_position },
            },
        ) != 1) return error.WriteFailed;
    }
    if (try db.execute("INSERT INTO meta(key,value) VALUES(?1,?2)", &.{
        .{ .text = initialization_key },
        .{ .text = initialized_value },
    }) != 1) return error.WriteFailed;
}

test "catalog migration preserves rows and deletion clears only scoped preferences" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}\\{s}", .{
        root_buffer[0..root_len], filename,
    }, 0);
    {
        var db = try sqlite.Database.open(io, path, .{
            .application_id = application_id,
            .initial = schema_start ++ "\n" ++ schema_end,
        });
        defer db.deinit();
        try db.exec("INSERT INTO providers VALUES('legacy','Legacy',0,3)");
        try db.exec("INSERT INTO endpoints VALUES" ++
            "('a','legacy','First','https://example.test/v1','openai_chat',5,NULL,NULL)," ++
            "('b','legacy','Second','https://example.test','openai_responses',6,NULL,NULL)");
        _ = try db.execute("INSERT INTO meta VALUES(?1,?2)", &.{
            .{ .text = initialization_key }, .{ .text = initialized_value },
        });
    }

    var db = try open(io, path);
    defer db.deinit();
    try catalog.ensureSchema(&db);
    const host: catalog.Catalog = .{ .db = &db, .io = io };
    var before = try host.read(a);
    defer before.deinit();
    try testing.expectEqualStrings("a", before.endpoints[0].id);
    try testing.expectEqualStrings("https://example.test/v1", before.endpoints[0].base_url);
    try testing.expect(before.endpoints[0].enabled and !before.providers[0].enabled);

    try host.apply(a, .{ .provider = .{ .id = null, .name = "New" } });
    try host.apply(a, .{ .endpoint = .{
        .id = null,
        .provider_id = "legacy",
        .name = "Third",
        .base_url = "http://127.0.0.1:8080/v1",
        .protocol = .anthropic_messages,
    } });
    for ([_][]const u8{
        "http://example.test",   "https://@example.test", "https://example.test?",
        "https://example.test#", "http://[::1]other",     "http://localhost:+80",
    }) |url| {
        try testing.expectError(error.InvalidInput, host.apply(a, .{ .endpoint = .{
            .id = null,
            .provider_id = "legacy",
            .name = "Invalid",
            .base_url = url,
            .protocol = .openai_chat,
        } }));
    }
    try host.apply(a, .{ .key = .{
        .id = null,
        .endpoint_id = "a",
        .label = "",
        .secret = "catalog-fixture-only",
    } });
    var added = try host.read(a);
    defer added.deinit();
    try testing.expect(!added.providers[1].enabled);
    try testing.expectEqualStrings("Third", added.endpoints[2].name);
    try testing.expect(added.endpoints[2].enabled);
    const endpoint_ref: catalog.Ref = .{ .kind = .endpoint, .id = "a", .parent = "legacy" };
    try host.apply(a, .{ .toggle = .{ .ref = endpoint_ref, .enabled = false } });
    try catalog.ensureSchema(&db);
    try testing.expectEqual(@as(i64, 0), try db.scalarInt(
        "SELECT enabled FROM endpoints WHERE id='a'",
    ));
    try testing.expectError(error.NotFound, host.apply(a, .{ .endpoint = .{
        .id = "a",
        .provider_id = added.providers[1].id,
        .name = "Wrong parent",
        .base_url = "https://example.test",
        .protocol = .openai_chat,
    } }));
    const key_id = added.keys[0].id;
    try testing.expectEqual(@as(usize, 32), key_id.len);
    try testing.expect(added.keys[0].enabled and added.keys[0].label.len == 0);
    try testing.expectEqualStrings("********", added.keys[0].masked);
    try db.exec("CREATE TEMP TRIGGER deny_cipher_update BEFORE UPDATE OF ciphertext " ++
        "ON endpoint_keys BEGIN SELECT RAISE(ABORT,'fixture'); END");
    try host.apply(a, .{ .key = .{
        .id = key_id,
        .endpoint_id = "a",
        .label = "Edited",
        .secret = "",
    } });
    try testing.expectEqual(@as(i64, 1), try db.scalarInt(
        "SELECT count(*) FROM endpoint_keys WHERE label='Edited'",
    ));
    const key_ref: catalog.Ref = .{ .kind = .key, .id = key_id, .parent = "a" };
    try host.apply(a, .{ .toggle = .{ .ref = key_ref, .enabled = false } });
    try testing.expectError(error.NotFound, host.apply(a, .{ .delete = .{
        .kind = .key,
        .id = key_id,
        .parent = "b",
    } }));

    var model: catalog.Mutation = .{ .model = .{
        .existing = false,
        .endpoint_id = "a",
        .model_id = "shared",
        .settings_json = "{}",
    } };
    var invalid = model;
    invalid.model.model_id = "shared\u{3000}";
    try testing.expectError(error.InvalidInput, host.apply(a, invalid));
    invalid = model;
    const oversized_settings: [16 * 1024 + 1]u8 = @splat(' ');
    invalid.model.settings_json = &oversized_settings;
    try testing.expectError(error.InvalidInput, host.apply(a, invalid));
    try host.apply(a, model);
    try testing.expectError(error.DuplicateModel, host.apply(a, model));
    model.model.endpoint_id = "b";
    try host.apply(a, model);
    model.model.existing = true;
    model.model.settings_json = "{\"name\":\"Scoped\"}";
    try host.apply(a, model);
    var edited = try host.read(a);
    defer edited.deinit();
    try testing.expectEqualStrings("{}", edited.models[0].settings_json);
    try testing.expectEqualStrings(model.model.settings_json, edited.models[1].settings_json);
    try db.exec("UPDATE endpoints SET preferred_model_id='shared' WHERE id IN ('a','b'); " ++
        "UPDATE endpoints SET preferred_key_id=(SELECT id FROM endpoint_keys) WHERE id='a'; " ++
        "CREATE TEMP TRIGGER deny_delete BEFORE DELETE ON models " ++
        "BEGIN SELECT RAISE(ABORT,'fixture'); END");
    const model_ref: catalog.Ref = .{ .kind = .model, .id = "shared", .parent = "a" };
    try testing.expectError(error.WriteFailed, host.apply(a, .{ .delete = model_ref }));
    try testing.expectEqual(@as(i64, 2), try db.scalarInt(
        "SELECT count(*) FROM endpoints WHERE preferred_model_id='shared'",
    ));
    try db.exec("DROP TRIGGER deny_delete");
    try host.apply(a, .{ .delete = model_ref });
    try host.apply(a, .{ .delete = key_ref });
    try testing.expectEqual(@as(i64, 1), try db.scalarInt(
        "SELECT count(*) FROM endpoints WHERE id='b' AND preferred_model_id='shared'",
    ));
    try testing.expectEqual(@as(i64, 5), try db.scalarInt(
        "SELECT position FROM endpoints WHERE id='a' AND preferred_key_id IS NULL " ++
            "AND preferred_model_id IS NULL",
    ));
    try host.apply(a, .{ .delete = .{ .kind = .provider, .id = "legacy" } });
    try testing.expectEqual(@as(i64, 0), try db.scalarInt("SELECT count(*) FROM models"));
}
