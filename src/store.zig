//! Product-owned data root, appearance, credentials and provider catalog.
const std = @import("std");
const support = @import("zig_kit_support");
const design = @import("zig_kit_design");
const credential_store = @import("credential_store.zig");
const provider_store = @import("provider_store.zig");
const settings_db_id: u31 = 0x5A534554; // ZSET
const settings_db_name = "settings.db";
const foreign_root_markers = [_][]const u8{ "lumadesk.lock", "chat.db" };
const foreign_parent_markers = foreign_root_markers ++ .{provider_store.filename};

pub const CredentialId = credential_store.Id;
pub const CredentialMetadata = credential_store.Metadata;
pub const model_catalog = @import("models/catalog.zig");
pub const search_store = @import("search_store.zig");
pub const chat_storage = @import("chat_storage.zig");

pub fn modelKeyUrl(id: []const u8) ?[]const u8 {
    return if (model_catalog.preset(id)) |entry| entry.key_url else null;
}

pub const Data = struct {
    io: std.Io,
    logs_dir: std.Io.Dir,
    root: std.Io.Dir,
    lock: support.FileLock,
    database: support.sqlite.Database,
    provider_db: support.sqlite.Database,
    chat_db: support.sqlite.Database,
    log: support.diagnostics.Logger,
    appearance: design.theme.Appearance,

    pub fn open(init: std.process.Init) !Data {
        const allocator = init.gpa;
        const path = try dataPath(init, allocator);
        defer allocator.free(path);
        return openPath(init.io, allocator, path);
    }

    pub fn openPath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Data {
        try validatePath(path);
        const parent = std.fs.path.dirname(path) orelse return error.InvalidDataRoot;
        const leaf = std.fs.path.basename(path);
        const parent_dir = try std.Io.Dir.openDirAbsolute(io, parent, .{});
        defer parent_dir.close(io);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const parent_len = try parent_dir.realPath(io, &buffer);
        try validatePath(buffer[0..parent_len]);
        try checkReserved(io, parent_dir, &foreign_parent_markers);
        parent_dir.createDir(io, leaf, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const root = try parent_dir.openDir(io, leaf, .{ .follow_symlinks = false });
        errdefer root.close(io);
        const root_len = try root.realPath(io, &buffer);
        const canonical = buffer[0..root_len];
        try validatePath(canonical);
        try checkReserved(io, root, &foreign_root_markers);
        try verifyDatabase(io, allocator, root, canonical, settings_db_name, settings_db_id);
        try verifyDatabase(
            io,
            allocator,
            root,
            canonical,
            provider_store.filename,
            provider_store.application_id,
        );
        try verifyDatabase(io, allocator, root, canonical, chat_storage.filename, chat_storage.application_id);
        var lock = try support.FileLock.acquire(io, root, "zig-desk.lock");
        errdefer lock.deinit(io);
        root.createDir(io, "logs", .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const logs_dir = try root.openDir(io, "logs", .{ .follow_symlinks = false });
        errdefer logs_dir.close(io);
        var log = try support.diagnostics.Logger.init(io, logs_dir, support.diagnostics.rotation_bytes);
        errdefer log.deinit();
        var operation = try log.begin(.startup);
        const database = openDatabase(io, allocator, canonical) catch |err| {
            try operation.finish(&log, .{ .failed = .storage_read_failed });
            return err;
        };
        var owned_db = database;
        errdefer owned_db.deinit();
        const appearance = readAppearance(database) catch |err| {
            try operation.finish(&log, .{ .failed = .storage_read_failed });
            return err;
        };
        var provider_db = openProviders(io, allocator, canonical) catch |err| {
            try operation.finish(&log, .{ .failed = .storage_read_failed });
            return err;
        };
        errdefer provider_db.deinit();
        var chat_db = openChat(io, allocator, canonical) catch |err| {
            try operation.finish(&log, .{ .failed = .storage_read_failed });
            return err;
        };
        errdefer chat_db.deinit();
        try operation.finish(&log, .completed);
        return .{
            .io = io,
            .logs_dir = logs_dir,
            .root = root,
            .lock = lock,
            .database = database,
            .provider_db = provider_db,
            .chat_db = chat_db,
            .log = log,
            .appearance = appearance,
        };
    }

    pub fn deinit(data: *Data) void {
        data.chat_db.deinit();
        data.provider_db.deinit();
        data.database.deinit();
        data.log.deinit();
        data.logs_dir.close(data.io);
        data.lock.deinit(data.io);
        data.root.close(data.io);
    }

    /// Host-only operations. The returned handle borrows data until deinit; owner thread only.
    pub fn credentials(data: *const Data) credential_store.Store {
        return .{ .db = &data.database, .io = data.io };
    }

    /// Owner-thread handle borrowed from the live, locked data root.
    pub fn models(data: *const Data) model_catalog.Catalog {
        return .{ .db = &data.provider_db, .io = data.io };
    }

    fn readAppearance(database: support.sqlite.Database) !design.theme.Appearance {
        var buf: [512]u8 = undefined;
        const json = try database.readText(
            "SELECT CASE WHEN schema=1 THEN value_json END FROM prefs WHERE key='appearance'",
            &buf,
        ) orelse return .{};
        const parsed = std.json.parseFromSlice(
            design.theme.Appearance,
            std.heap.page_allocator,
            json,
            .{},
        ) catch return error.InvalidAppearance;
        defer parsed.deinit();
        return parsed.value;
    }

    pub fn saveAppearance(data: *Data, appearance: design.theme.Appearance) !void {
        var buf: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try std.json.Stringify.value(.{
            .preset = @tagName(appearance.preset),
            .follow_system = appearance.follow_system,
            .system_light = @tagName(appearance.system_light),
            .system_dark = @tagName(appearance.system_dark),
            .density = @tagName(appearance.density),
            .accent = appearance.accent,
            .locale = @import("zig_kit_design").locale.tag(appearance.locale),
        }, .{}, &writer);
        try writer.writeByte(0);
        const encoded = writer.buffered();
        const json: [:0]const u8 = buf[0 .. encoded.len - 1 :0];
        var operation = try data.log.begin(.appearance_save);
        data.database.writeText(
            "INSERT OR REPLACE INTO prefs(key,schema,value_json,updated_ms) " ++
                "VALUES('appearance',1,?1,CAST(strftime('%s','now') AS INTEGER)*1000)",
            json,
        ) catch |err| {
            operation.finish(&data.log, .{ .failed = .storage_write_failed }) catch
                return error.AppearanceWriteAndLogFailed;
            return err;
        };
        operation.finish(&data.log, .completed) catch {
            std.log.warn("settings.appearance.log_failed", .{});
        };
        data.appearance = appearance;
    }
};

fn dataPath(init: std.process.Init, allocator: std.mem.Allocator) ![:0]u8 {
    if (init.environ_map.get("ZIG_DESK_DATA_DIR")) |configured| {
        if (configured.len == 0 or !std.fs.path.isAbsolute(configured))
            return error.InvalidDataRoot;
        return allocator.dupeSentinel(u8, configured, 0);
    }
    const exe = try std.process.executablePathAlloc(init.io, allocator);
    defer allocator.free(exe);
    const parent = std.fs.path.dirname(exe) orelse return error.InvalidDataRoot;
    return std.fmt.allocPrintSentinel(allocator, "{s}\\data-zig", .{parent}, 0);
}

fn openDatabase(io: std.Io, a: std.mem.Allocator, root: []const u8) !support.sqlite.Database {
    const path = try std.fmt.allocPrintSentinel(a, "{s}\\" ++ settings_db_name, .{root}, 0);
    defer a.free(path);
    var db = try support.sqlite.Database.open(io, path, .{
        .application_id = settings_db_id,
        .initial = credential_store.initial_sql,
    });
    errdefer db.deinit();
    try credential_store.ensureSchema(&db);
    return db;
}

fn openProviders(io: std.Io, a: std.mem.Allocator, root: []const u8) !support.sqlite.Database {
    const path = try std.fmt.allocPrintSentinel(a, "{s}\\" ++ provider_store.filename, .{root}, 0);
    defer a.free(path);
    return provider_store.open(io, path);
}

fn openChat(io: std.Io, a: std.mem.Allocator, root: []const u8) !support.sqlite.Database {
    const path = try std.fmt.allocPrintSentinel(a, "{s}\\{s}", .{ root, chat_storage.filename }, 0);
    defer a.free(path);
    return chat_storage.open(io, path);
}

fn validatePath(path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidDataRoot;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            std.ascii.eqlIgnoreCase(part, "data-gpui") or std.ascii.eqlIgnoreCase(part, "LumaDesk"))
            return error.ReservedDataRoot;
    }
}

fn checkReserved(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !void {
    // A Rust data root may have been renamed. Never create a lock or log in one.
    for (names) |name| {
        if (dir.statFile(io, name, .{ .follow_symlinks = false })) |_| {
            return error.ReservedDataRoot;
        } else |err| if (err != error.FileNotFound) return err;
    }
}

fn verifyDatabase(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: std.Io.Dir,
    canonical: []const u8,
    name: []const u8,
    application_id: u31,
) !void {
    const entry = root.statFile(io, name, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
    if (entry.kind != .file) return error.ReservedDataRoot;
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}\\{s}", .{ canonical, name }, 0);
    defer allocator.free(path);
    try support.sqlite.Database.verifyExisting(path, application_id);
}

test {
    _ = provider_store;
    _ = search_store;
    _ = chat_storage;
}
