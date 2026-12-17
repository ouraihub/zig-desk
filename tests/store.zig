const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;
const Data = @import("store").Data;
const design = @import("zig_kit_design");
const child_exe = @import("store_options").child_exe;
const testing = std.testing;

fn fixturePath(dir: std.Io.Dir, name: []const u8, buf: []u8) ![]const u8 {
    var parent: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &parent);
    return std.mem.print(buf, "{s}\\{s}", .{ parent[0..len], name });
}

fn expectChild(args: []const []const u8, code: u8) !void {
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = args,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
}

test "a second process is refused while the owner can still save, then reads the new value" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-data", &buffer);
    {
        var data = try Data.openPath(testing.io, testing.allocator, path);
        defer data.deinit();
        try expectChild(&.{ child_exe, path }, 10);
        try data.saveAppearance(.{ .preset = .warm_dark });
    }
    try expectChild(&.{ child_exe, path }, 0);
    try expectChild(&.{ child_exe, path, "interrupt" }, 11);
    try expectChild(&.{ child_exe, path }, 0);
}

test "appearance persists across reopen and concurrent ownership is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-data", &buffer);
    {
        var data = try Data.openPath(testing.io, testing.allocator, path);
        defer data.deinit();
        const appearance = design.theme.Appearance{
            .preset = .warm_dark,
            .follow_system = true,
            .system_light = .warm_light,
            .system_dark = .warm_dark,
            .density = .compact,
            .accent = 0x3867d6,
            .locale = .en_us,
            .code_theme = .dracula,
            .reading = .{ .size = 19, .tabs = .side, .numbering = true },
            .styles = .{ .accent = 0xb4532a, .heading_spacing = 2 },
        };
        try Data.saveAppearance(&data, appearance);
        try testing.expectError(error.WouldBlock, Data.openPath(
            testing.io,
            testing.allocator,
            path,
        ));
    }
    var reopened = try Data.openPath(testing.io, testing.allocator, path);
    defer reopened.deinit();
    try testing.expectEqual(.warm_dark, reopened.appearance.system_dark);
    try testing.expect(reopened.appearance.follow_system);
    try testing.expectEqual(.compact, reopened.appearance.density);
    try testing.expectEqual(.en_us, reopened.appearance.locale);
    try testing.expectEqual(@as(?u24, 0x3867d6), reopened.appearance.accent);
    try reopened.database.exec(
        "CREATE TRIGGER reject_save BEFORE INSERT ON prefs " ++
            "BEGIN SELECT RAISE(ABORT,'test failure'); END",
    );
    const original = reopened.appearance;
    try testing.expectError(error.WriteFailed, reopened.saveAppearance(.{}));
    try testing.expectEqual(original, reopened.appearance);
    try testing.expectEqual(.dracula, original.code_theme);
    try testing.expectEqual(.side, original.reading.tabs);
    try testing.expect(original.reading.numbering);
    try testing.expectEqual(19, original.reading.size);
    try testing.expectEqual(2, original.styles.heading_spacing);
    try testing.expectEqual(design.native.ui.Color.hex(0xb4532a), original.roles(true).accent);
    try testing.expectError(error.InvalidAppearance, reopened.saveAppearance(.{
        .reading = .{ .size = 0 },
    }));
    try testing.expectEqual(original, reopened.appearance);
    var saved: [2048]u8 = undefined;
    const json = try reopened.database.readText(
        "SELECT value_json FROM prefs WHERE key='appearance'",
        &saved,
    ) orelse return error.MissingSavedAppearance;
    const parsed = try std.json.parseFromSlice(design.theme.Appearance, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(original, parsed.value);
}

test "a foreign data root is rejected before lock and log creation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "foreign", .default_dir);
    const foreign = try tmp.dir.openDir(io, "foreign", .{});
    defer foreign.close(io);
    try foreign.writeFile(io, .{ .sub_path = "settings.db", .data = "not our database" });
    var contents: [32]u8 = undefined;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "foreign", &buffer);
    try testing.expectError(error.ReadFailed, Data.openPath(io, testing.allocator, path));
    try testing.expectError(error.FileNotFound, foreign.access(io, "zig-desk.lock", .{}));
    try testing.expectError(error.FileNotFound, foreign.access(io, "logs", .{}));
    const actual = try foreign.readFile(io, "settings.db", &contents);
    try testing.expectEqualStrings("not our database", actual);
}

fn openLegacy(dir: std.Io.Dir, schema: [:0]const u8) !sqlite.Database {
    try dir.createDir(testing.io, "zig-data", .default_dir);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(dir, "zig-data\\settings.db", buffer[0 .. buffer.len - 1]);
    buffer[path.len] = 0;
    return sqlite.Database.open(testing.io, buffer[0..path.len :0], .{
        .application_id = 0x5A534554,
        .initial = schema,
    });
}

// Copy the shipped DDL, not the new production schema or migration constants.
const legacy_prefs = "CREATE TABLE prefs (key TEXT PRIMARY KEY, schema INTEGER NOT NULL, " ++
    "value_json TEXT NOT NULL, updated_ms INTEGER NOT NULL)";

test "legacy appearance still loads and a future database is unchanged after refusal" {
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-data", &buffer);
    {
        var db = try openLegacy(tmp.dir, legacy_prefs);
        defer db.deinit();
        try db.writeText(
            "INSERT INTO prefs VALUES ('appearance', 1, ?1, 0)",
            "{\"preset\":\"warm_dark\"}",
        );
    }
    {
        var data = try Data.openPath(io, allocator, path);
        defer data.deinit();
        try testing.expectEqual(design.theme.Appearance{ .preset = .warm_dark }, data.appearance);
        try testing.expectEqual(@as(i64, 1), try data.database.scalarInt("PRAGMA user_version"));
        try testing.expectEqual(@as(i64, 2), try data.database.scalarInt(
            "SELECT count(*) FROM sqlite_master WHERE name IN ('search_configs','search_keys')",
        ));
        try data.database.exec("PRAGMA user_version = 2");
    }

    const db_path = "zig-data\\settings.db";
    const before = try tmp.dir.readFileAlloc(io, db_path, allocator, .limited(65536));
    defer allocator.free(before);
    try testing.expectError(error.StoreVersionUnsupported, Data.openPath(io, allocator, path));
    const after = try tmp.dir.readFileAlloc(io, db_path, allocator, .limited(65536));
    defer allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) i32;

test "read-only settings are refused at startup without changing saved preferences" {
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-data", &buffer);
    const original: design.theme.Appearance = .{ .preset = .warm_dark };
    {
        var data = try Data.openPath(io, allocator, path);
        defer data.deinit();
        try data.saveAppearance(original);
    }

    var db_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.mem.print(&db_buffer, "{s}\\settings.db", .{path});
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, db_path);
    defer allocator.free(wide);
    {
        try testing.expect(SetFileAttributesW(wide, 1) != 0); // FILE_ATTRIBUTE_READONLY
        defer testing.expect(SetFileAttributesW(wide, 0x80) != 0) catch @panic("restore attributes");
        try testing.expectError(error.StoreReadOnly, Data.openPath(io, allocator, path));
    }
    var reopened = try Data.openPath(io, allocator, path);
    defer reopened.deinit();
    try testing.expectEqual(original, reopened.appearance);
}

test "an isolated panic writes one safe summary without exposing its payload" {
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-data", &buffer);
    try expectChild(&.{ child_exe, path, "panic" }, 3);
    const log = try tmp.dir.readFileAlloc(io, "zig-data\\logs\\app.log", allocator, .limited(4096));
    defer allocator.free(log);
    try testing.expect(std.mem.find(u8, log, "synthetic-private-panic-payload") == null);
    const Record = struct { event: []const u8, status: []const u8, code: ?[]const u8 };
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    var summaries: usize = 0;
    while (lines.next()) |line| {
        const record = try std.json.parseFromSlice(Record, allocator, line, .{
            .ignore_unknown_fields = true,
        });
        defer record.deinit();
        if (!std.mem.eql(u8, record.value.event, "app.lifecycle.panic")) continue;
        summaries += 1;
        try testing.expectEqualStrings("failed", record.value.status);
        try testing.expectEqualStrings("panic_summary", record.value.code orelse "");
    }
    try testing.expectEqual(@as(usize, 1), summaries);
}

test "partial or malformed settings schemas are refused without rewriting the database" {
    const io = testing.io;
    const allocator = testing.allocator;
    for ([_][:0]const u8{
        legacy_prefs ++ "; CREATE TABLE search_configs (provider TEXT PRIMARY KEY)",
        "CREATE TABLE prefs (key TEXT, schema INTEGER, value_json TEXT, updated_ms INTEGER)",
        legacy_prefs ++ "; CREATE TABLE search_configs (provider TEXT PRIMARY KEY); " ++
            "CREATE TABLE search_keys (id TEXT PRIMARY KEY, ciphertext TEXT)",
    }) |schema| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var db = try openLegacy(tmp.dir, schema);
        db.deinit();

        const db_path = "zig-data\\settings.db";
        const before = try tmp.dir.readFileAlloc(io, db_path, allocator, .limited(65536));
        defer allocator.free(before);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try fixturePath(tmp.dir, "zig-data", &buffer);
        try testing.expectError(error.StoreSchemaInvalid, Data.openPath(io, allocator, path));
        const after = try tmp.dir.readFileAlloc(io, db_path, allocator, .limited(65536));
        defer allocator.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
}

const credential_marker = "A09-synthetic-plaintext-never-persist-this-7e2a";

fn readCipher(data: *const Data, id: @import("store").CredentialId) ![]u8 {
    var rows = try data.database.query(
        "SELECT ciphertext FROM search_keys WHERE id=?1",
        &.{.{ .text = &id }},
    );
    defer rows.deinit();
    if (!try rows.next()) return error.MissingCiphertext;
    return testing.allocator.dupe(u8, try rows.blob(0));
}

fn expectCredentialMetadata(data: *const Data, id: @import("store").CredentialId) !void {
    const a = testing.allocator;
    const projection = (try data.credentials().metadata(a, id)) orelse
        return error.MissingCredentialMetadata;
    defer projection.deinit(a);
    try testing.expectEqual(id, projection.id);
    try testing.expectEqualStrings("Renamed", projection.label orelse "");
    try testing.expectEqualStrings("********", projection.masked);
    try testing.expect(!projection.enabled and !projection.busy);
    const encoded = try std.json.Stringify.valueAlloc(a, projection, .{});
    defer a.free(encoded);
    try testing.expect(std.mem.indexOf(u8, encoded, credential_marker) == null);
    try testing.expect(std.mem.indexOf(u8, encoded, "ciphertext") == null);
}

fn expectCredentialFilesClean(dir: std.Io.Dir) !void {
    for ([_][]const u8{
        "zig-data\\settings.db",
        "zig-data\\logs\\app.log",
        "zig-data\\settings.db-journal",
        "zig-data\\settings.db-wal",
        "zig-data\\logs\\app.log.1",
    }, 0..) |file, i| {
        const a = testing.allocator;
        const contents = dir.readFileAlloc(testing.io, file, a, .limited(6 * 1024 * 1024)) catch |err|
            switch (err) {
                error.FileNotFound => if (i >= 2) continue else return err,
                else => return err,
            };
        defer a.free(contents);
        try testing.expect(std.mem.indexOf(u8, contents, credential_marker) == null);
    }
}

test "host seals credential before persistence and only projects committed metadata" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-data", &buffer);
    const id, const original = inserted: {
        var data = try Data.openPath(io, a, path);
        defer data.deinit();
        const host = data.credentials();
        try testing.expectError(error.InvalidInput, host.insert(
            a,
            "invalid-provider",
            null,
            true,
            "",
        ));
        const saved_id = try host.insert(
            a,
            "synthetic-provider",
            "Original",
            true,
            credential_marker,
        );
        const cipher = try readCipher(&data, saved_id);
        errdefer a.free(cipher);
        try testing.expect(std.mem.indexOf(u8, cipher, credential_marker) == null);

        try data.database.exec(
            "CREATE TEMP TRIGGER reject_credential BEFORE INSERT ON search_keys " ++
                "BEGIN SELECT RAISE(ABORT,'fixture'); END",
        );
        try testing.expectError(error.WriteFailed, host.insert(
            a,
            "synthetic-rollback-provider",
            null,
            false,
            credential_marker,
        ));
        try testing.expectEqual(@as(i64, 1), try data.database.scalarInt(
            "SELECT count(*) FROM search_configs",
        ));
        try testing.expectEqual(@as(i64, 1), try data.database.scalarInt(
            "SELECT count(*) FROM search_keys",
        ));

        // Any UPDATE targeting ciphertext (even an equal write) must fail in this scope.
        try data.database.exec(
            "CREATE TEMP TRIGGER reject_reseal BEFORE UPDATE OF ciphertext ON search_keys " ++
                "BEGIN SELECT RAISE(ABORT,'fixture'); END",
        );
        try host.updateMetadata(saved_id, "Renamed", false);
        try data.database.exec(
            "CREATE TEMP TRIGGER reject_metadata AFTER UPDATE OF enabled ON search_keys " ++
                "BEGIN SELECT RAISE(ABORT,'fixture'); END",
        );
        try testing.expectError(error.WriteFailed, host.updateMetadata(saved_id, "Rejected", true));
        try expectCredentialMetadata(&data, saved_id);
        const updated = try readCipher(&data, saved_id);
        defer a.free(updated);
        try testing.expectEqualSlices(u8, cipher, updated);
        break :inserted .{ saved_id, cipher };
    };
    defer a.free(original);

    {
        var data = try Data.openPath(io, a, path);
        defer data.deinit();
        const host = data.credentials();
        try expectCredentialMetadata(&data, id);
        const reopened = try readCipher(&data, id);
        defer a.free(reopened);
        try testing.expectEqualSlices(u8, original, reopened);
        {
            const plaintext = (try host.openSecret(a, id)) orelse return error.MissingCredential;
            defer plaintext.deinit();
            try testing.expect(std.mem.eql(u8, credential_marker, plaintext.borrow()));
        }
        try expectCredentialFilesClean(tmp.dir);
        try data.database.exec("UPDATE search_keys SET ciphertext=x'00'");
        try testing.expectError(error.SecretUnavailable, host.openSecret(a, id));
        try expectCredentialMetadata(&data, id);
    }
    try expectCredentialFilesClean(tmp.dir);
}

test "catalog seeds once and reopens without restoring deleted presets" {
    const io = testing.io;
    const allocator = testing.allocator;
    const root_name = "zig-data";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, root_name, &buffer);
    {
        var data = try Data.openPath(io, allocator, path);
        defer data.deinit();
        const db = data.provider_db;
        try testing.expectEqual(@as(i64, 0x5A505256), try db.scalarInt("PRAGMA application_id"));
        try testing.expectEqual(@as(i64, 3), try db.scalarInt("SELECT count(*) FROM providers"));
        const enabled_count = try db.scalarInt("SELECT sum(enabled) FROM providers");
        try testing.expectEqual(@as(i64, 0), enabled_count);
        try testing.expectEqual(@as(i64, 3), try db.scalarInt(
            "SELECT count(DISTINCT provider_id) FROM endpoints WHERE protocol='openai_chat'",
        ));
        const key_count = try db.scalarInt("SELECT count(*) FROM endpoint_keys");
        try testing.expectEqual(@as(i64, 0), key_count);
        try testing.expectEqual(@as(i64, 0), try db.scalarInt("SELECT count(*) FROM models"));
        try testing.expectEqual(@as(i64, 1), try db.scalarInt(
            "SELECT count(*) FROM endpoints WHERE base_url='https://api.qnaigc.com'",
        ));
    }
    {
        var data = try Data.openPath(io, allocator, path);
        defer data.deinit();
        const db = data.provider_db;
        try testing.expectEqual(@as(i64, 3), try db.scalarInt("SELECT count(*) FROM providers"));
        try db.exec("DELETE FROM providers");
        try testing.expectEqual(@as(i64, 0), try db.scalarInt("SELECT count(*) FROM endpoints"));
    }
    var reopened = try Data.openPath(io, allocator, path);
    defer reopened.deinit();
    try testing.expectEqual(@as(i64, 0), try reopened.provider_db.scalarInt(
        "SELECT count(*) FROM providers",
    ));
}

test "preset providers cannot be deleted but user providers can" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(tmp.dir, "zig-delete-policy", &buffer);
    var data = try Data.openPath(testing.io, a, path);
    defer data.deinit();
    const catalog = data.models();
    for ([_][]const u8{ "preset-qiniu", "preset-siliconflow", "preset-fenno" }) |preset_id| {
        try testing.expectError(error.PresetProtected, catalog.apply(a, .{
            .delete = .{ .kind = .provider, .id = preset_id },
        }));
    }
    try catalog.apply(a, .{ .provider = .{ .id = null, .name = "User Provider" } });
    var snapshot = try catalog.read(a);
    defer snapshot.deinit();
    var id: []const u8 = "";
    for (snapshot.providers) |provider| if (std.mem.eql(u8, provider.name, "User Provider")) {
        id = provider.id;
        break;
    };
    try testing.expect(id.len != 0);
    try catalog.apply(a, .{ .delete = .{ .kind = .provider, .id = id } });
    try testing.expectEqual(@as(i64, 3), try data.provider_db.scalarInt("SELECT count(*) FROM providers"));
}

test "a foreign provider database is refused before creating host files" {
    const io = testing.io;
    const allocator = testing.allocator;
    const root_name = "foreign";
    const database_name = "providers.db";
    const foreign_id: u31 = 0x52505256; // synthetic Rust-owned database
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, root_name, .default_dir);
    const foreign = try tmp.dir.openDir(io, root_name, .{});
    defer foreign.close(io);
    var db_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try fixturePath(
        tmp.dir,
        root_name ++ "\\" ++ database_name,
        db_buffer[0 .. db_buffer.len - 1],
    );
    db_buffer[path.len] = 0;
    {
        var db = try sqlite.Database.open(io, db_buffer[0..path.len :0], .{
            .application_id = foreign_id,
            .initial = "CREATE TABLE fixture (id INTEGER PRIMARY KEY)",
        });
        db.deinit();
    }
    const before = try foreign.readFileAlloc(io, database_name, allocator, .limited(65536));
    defer allocator.free(before);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try fixturePath(tmp.dir, root_name, &buffer);
    try testing.expectError(error.StoreIdentityMismatch, Data.openPath(io, allocator, root));
    try testing.expectError(error.FileNotFound, foreign.access(io, "zig-desk.lock", .{}));
    try testing.expectError(error.FileNotFound, foreign.access(io, "logs", .{}));
    try testing.expectError(error.FileNotFound, foreign.access(io, "settings.db", .{}));
    const after = try foreign.readFileAlloc(io, database_name, allocator, .limited(65536));
    defer allocator.free(after);
    try testing.expect(std.mem.eql(u8, before, after));
}
