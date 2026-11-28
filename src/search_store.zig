//! Owner-thread search settings. Only metadata snapshots go to views; workers get owned ciphertext.
//! The calling host action owns diagnostics. Never log inputs or secret material here.
const std = @import("std");
const support = @import("zig_kit_support");
const credentials = @import("credential_store.zig");
const sqlite = support.sqlite;
const secrets = support.secrets;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Value = sqlite.Value;

pub const protocol = @import("zig_kit_search");
pub const Provider = protocol.Provider;
pub const Id = credentials.Id;
pub const Kind = enum { search, fetch };
pub const Compression = enum { none, cutoff };
pub const max_keys = 16;
const providers = protocol.search_providers ++ protocol.fetch_providers;
const policy_errors = error{ InvalidPreferences, InvalidBlacklist };
pub const ReadError = sqlite.Error || Allocator.Error;
pub const KeyError = sqlite.Error || error{ InvalidInput, CredentialNotFound, KeyLimitReached };
pub const Preferences = struct {
    max_results: usize = 5,
    cutoff: usize = 2000,
    blacklist: []const []const u8 = &.{},
    compression: Compression = .none,

    pub fn request(prefs: Preferences) protocol.Preferences {
        var result = prefs.policy();
        if (prefs.compression == .none) result.cutoff = null;
        return result;
    }

    fn policy(prefs: Preferences) protocol.Preferences {
        return .{
            .max_results = prefs.max_results,
            .cutoff = prefs.cutoff,
            .blacklist = prefs.blacklist,
        };
    }
};

pub const Key = struct { id: []const u8, label: ?[]const u8, enabled: bool };
pub const Config = struct {
    provider: Provider,
    endpoint: []const u8,
    username: []const u8 = "",
    preferred_key_id: ?Id = null,
    keys: []const Key = &.{},
};

pub const Snapshot = struct {
    arena: Arena,
    default_search: Provider,
    default_fetch: Provider,
    preferences: Preferences,
    configs: []const Config,

    /// Do not copy the owned snapshot. The projected rows borrow this arena.
    pub fn deinit(snapshot: *Snapshot) void {
        snapshot.arena.deinit();
        snapshot.* = undefined;
    }

    pub fn config(snapshot: *const Snapshot, provider: Provider) *const Config {
        for (snapshot.configs) |*row| if (row.provider == provider) return row;
        unreachable; // load populates every catalog provider.
    }
};

pub const CiphertextSnapshot = struct {
    arena: Arena,
    keys: []const []const u8,
    /// True with an empty `keys` slice means all saved credentials are disabled, not anonymous.
    has_saved_keys: bool,

    /// Do not copy. The worker owns its snapshot until completion.
    pub fn deinit(snapshot: *CiphertextSnapshot) void {
        snapshot.arena.deinit();
        snapshot.* = undefined;
    }
};

const Defaults = struct { search: []const u8 = "tavily", fetch: []const u8 = "jina" };
const defaults_key = "search_defaults";
const policy_key = "search_policy";
const key_order = "position,id";

pub const Store = struct {
    db: *const sqlite.Database,
    io: std.Io,

    pub fn load(store: Store, allocator: Allocator) ReadError!Snapshot {
        var arena = Arena.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const defaults = try readPrefs(store.db, a, Defaults, defaults_key);
        const preferences = try readPrefs(store.db, a, Preferences, policy_key);
        protocol.validatePreferences(preferences.policy()) catch return error.ReadFailed;
        const configs = try a.alloc(Config, providers.len);
        for (configs, providers) |*row, provider| row.* = .{
            .provider = provider,
            .endpoint = provider.info().endpoint,
        };
        {
            var rows = try store.db.query(
                "SELECT provider,endpoint,username,preferred_key_id FROM search_configs",
                &.{},
            );
            defer rows.deinit();
            while (try rows.next()) {
                const index = providerIndex((try rows.text(0)) orelse return error.ReadFailed) orelse continue; // The credential probe can have non-catalog rows.
                const row = &configs[index];
                if (try rows.text(1)) |endpoint| {
                    protocol.validateEndpoint(row.provider, endpoint) catch return error.ReadFailed;
                    row.endpoint = try a.dupe(u8, endpoint);
                }
                if (try rows.text(2)) |username| {
                    validateUsername(username) catch return error.ReadFailed;
                    row.username = try a.dupe(u8, username);
                }
                if (try rows.text(3)) |id| row.preferred_key_id = try readId(id);
            }
        }
        var keys: [providers.len][max_keys]Key = undefined;
        var counts: [providers.len]usize = @splat(0);
        var rows = try store.db.query(
            "SELECT provider,id,label,enabled FROM search_keys ORDER BY provider," ++ key_order,
            &.{},
        );
        defer rows.deinit();
        while (try rows.next()) {
            const index = providerIndex((try rows.text(0)) orelse return error.ReadFailed) orelse continue;
            const count = &counts[index];
            if (count.* == max_keys) return error.ReadFailed;
            const id = (try rows.text(1)) orelse return error.ReadFailed;
            _ = try readId(id);
            const label = try rows.text(2);
            if (label) |text| checkedText(text, 128) catch return error.ReadFailed;
            keys[index][count.*] = .{
                .id = try a.dupe(u8, id),
                .label = if (label) |text| try a.dupe(u8, text) else null,
                .enabled = try readEnabled(rows, 3),
            };
            count.* += 1;
        }
        for (configs, &keys, counts) |*row, *saved, count| {
            row.keys = try a.dupe(Key, saved[0..count]);
            if (row.preferred_key_id) |id| {
                for (row.keys) |key| {
                    if (std.mem.eql(u8, key.id, &id)) break;
                } else return error.ReadFailed;
            }
        }
        return .{
            .arena = arena,
            .default_search = try decodeDefault(.search, defaults.search),
            .default_fetch = try decodeDefault(.fetch, defaults.fetch),
            .preferences = preferences,
            .configs = configs,
        };
    }

    /// Save address and Basic username only; blank address restores the catalog endpoint.
    pub fn saveCard(store: Store, provider: Provider, endpoint: []const u8, username: []const u8) (sqlite.Error || error{ InvalidInput, InvalidEndpoint })!void {
        const url = try trim(endpoint);
        const user = try trim(username);
        try protocol.validateEndpoint(provider, if (url.len == 0) provider.info().endpoint else url);
        try validateUsername(user);
        if (try store.db.execute(
            "INSERT INTO search_configs(provider,endpoint,username,enabled) VALUES(?1,?2,?3,1) " ++
                "ON CONFLICT(provider) DO UPDATE SET endpoint=?2,username=?3",
            &.{
                providerValue(provider),
                optionalText(if (url.len == 0) null else url),
                .{ .text = user },
            },
        ) != 1) return error.WriteFailed;
    }

    pub fn chooseDefault(store: Store, kind: Kind, provider: Provider) (sqlite.Error || error{InvalidInput})!void {
        if (provider.info().fetch != (kind == .fetch)) return error.InvalidInput;
        try store.db.transaction(DefaultWrite{ kind, provider }, saveDefault);
    }

    pub fn savePreferences(store: Store, allocator: Allocator, preferences: Preferences) (ReadError || policy_errors)!void {
        var arena = Arena.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var rules: std.ArrayList([]const u8) = .empty;
        for (preferences.blacklist) |raw| {
            const rule = trim(raw) catch return error.InvalidBlacklist;
            if (rule.len == 0) continue;
            if (rules.items.len == 32) return error.InvalidBlacklist;
            try rules.append(a, try protocol.normalizeRule(a, rule));
        }
        var next = preferences;
        next.blacklist = rules.items;
        try protocol.validatePreferences(next.policy());
        const encoded = try std.json.Stringify.valueAlloc(a, next, .{});
        try writePrefs(store.db, policy_key, encoded);
    }

    /// The host owns and clears plaintext. Only DPAPI ciphertext enters the transaction.
    pub fn addKey(
        store: Store,
        a: Allocator,
        provider: Provider,
        label: ?[]const u8,
        plaintext: []const u8,
    ) (KeyError || secrets.Error || std.Io.RandomSecureError)!Id {
        if (provider == .direct) return error.InvalidInput;
        const name = try normalizeLabel(label);
        const sealed = try secrets.seal(a, try normalizeSecret(plaintext));
        defer a.free(sealed);
        var random: [16]u8 = undefined;
        try store.io.randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        var full = false;
        try store.db.transaction(Insert{ .values = .{
            providerValue(provider), .{ .text = &id }, name, .{ .blob = sealed },
        }, .full = &full }, insertKey);
        if (full) return error.KeyLimitReached;
        return id;
    }

    /// Null or blank plaintext preserves ciphertext; label and replacement commit together.
    pub fn editKey(
        store: Store,
        a: Allocator,
        provider: Provider,
        id: Id,
        label: ?[]const u8,
        plaintext: ?[]const u8,
    ) (KeyError || secrets.Error)!void {
        const name = try normalizeLabel(label);
        const secret = plaintext orelse "";
        const sealed = if ((try trim(secret)).len != 0)
            try secrets.seal(a, try normalizeSecret(secret))
        else
            null;
        defer if (sealed) |bytes| a.free(bytes);
        const values = [_]Value{ providerValue(provider), .{ .text = &id }, name };
        const changed = if (sealed) |bytes|
            try store.db.execute(
                "UPDATE search_keys SET label=?3,ciphertext=?4 WHERE provider=?1 AND id=?2",
                &(values ++ [1]Value{.{ .blob = bytes }}),
            )
        else
            try store.db.execute(
                "UPDATE search_keys SET label=?3 WHERE provider=?1 AND id=?2",
                &values,
            );
        if (changed != 1) return error.CredentialNotFound;
    }

    pub fn deleteKey(store: Store, provider: Provider, id: Id) KeyError!void {
        var deleted = false;
        try store.db.transaction(Delete{
            .values = keyValues(provider, &id),
            .deleted = &deleted,
        }, deleteRows);
        if (!deleted) return error.CredentialNotFound;
    }

    pub fn setKeyEnabled(store: Store, provider: Provider, id: Id, enabled: bool) KeyError!void {
        if (try store.db.execute(
            "UPDATE search_keys SET enabled=?3 WHERE provider=?1 AND id=?2",
            &(keyValues(provider, &id) ++ [1]Value{.{ .integer = @intFromBool(enabled) }}),
        ) != 1) return error.CredentialNotFound;
    }

    pub fn preferKey(store: Store, provider: Provider, id: Id) KeyError!void {
        if (try store.db.execute(
            "UPDATE search_configs SET preferred_key_id=?2 WHERE provider=?1 AND " ++
                "EXISTS (SELECT 1 FROM search_keys WHERE provider=?1 AND id=?2)",
            &keyValues(provider, &id),
        ) != 1) return error.CredentialNotFound;
    }

    /// Explicit host-only read, even for a disabled row. Caller must deinit the Secret.
    pub fn openSecret(store: Store, a: Allocator, provider: Provider, id: Id) (sqlite.Error || secrets.Error)!?*secrets.Secret {
        var rows = try store.db.query(
            "SELECT ciphertext FROM search_keys WHERE provider=?1 AND id=?2",
            &keyValues(provider, &id),
        );
        defer rows.deinit();
        if (!try rows.next()) return null;
        return try secrets.open(a, rows.blob(0) catch return error.SecretUnavailable);
    }

    /// Start at the enabled preferred key and wrap once in saved order. Never decrypt here.
    pub fn ciphertextSnapshot(store: Store, allocator: Allocator, provider: Provider) ReadError!CiphertextSnapshot {
        var arena = Arena.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var rows = try store.db.query(
            "SELECT k.enabled,CASE WHEN k.enabled=1 THEN k.ciphertext END," ++
                "CASE WHEN k.id=c.preferred_key_id THEN 1 ELSE 0 END " ++
                "FROM search_keys k JOIN search_configs c ON c.provider=k.provider " ++
                "WHERE k.provider=?1 ORDER BY k.position,k.id",
            &.{providerValue(provider)},
        );
        defer rows.deinit();
        var keys: [max_keys][]const u8 = undefined;
        var saved: usize = 0;
        var enabled: usize = 0;
        var first: usize = 0;
        while (try rows.next()) {
            if (saved == max_keys) return error.ReadFailed;
            saved += 1;
            if (!try readEnabled(rows, 0)) continue;
            if (try rows.integer(2) == 1) first = enabled;
            keys[enabled] = try a.dupe(u8, try rows.blob(1));
            enabled += 1;
        }
        const ordered = try a.dupe([]const u8, keys[0..enabled]);
        std.mem.rotate([]const u8, ordered, first);
        return .{ .arena = arena, .keys = ordered, .has_saved_keys = saved != 0 };
    }
};

fn readPrefs(db: *const sqlite.Database, a: Allocator, T: type, key: []const u8) ReadError!T {
    var rows = try db.query("SELECT schema,value_json FROM prefs WHERE key=?1", &.{.{ .text = key }});
    defer rows.deinit();
    if (!try rows.next()) return .{};
    if (try rows.integer(0) != 1) return error.StoreVersionUnsupported;
    const json = (try rows.text(1)) orelse return error.ReadFailed;
    return std.json.parseFromSliceLeaky(T, a, json, .{ .allocate = .alloc_always }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.ReadFailed;
}

fn writePrefs(db: *const sqlite.Database, key: []const u8, json: []const u8) sqlite.Error!void {
    if (try db.execute(
        "INSERT INTO prefs(key,schema,value_json,updated_ms) " ++
            "VALUES(?1,1,?2,CAST(strftime('%s','now') AS INTEGER)*1000) " ++
            "ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json," ++
            "updated_ms=excluded.updated_ms WHERE prefs.schema=1",
        &.{ .{ .text = key }, .{ .text = json } },
    ) != 1) return error.WriteFailed;
}
const DefaultWrite = struct { Kind, Provider };
fn saveDefault(db: *const sqlite.Database, args: DefaultWrite) sqlite.Error!void {
    var scratch: [2048]u8 = undefined;
    var buffer = std.heap.FixedBufferAllocator.init(&scratch);
    var defaults = readPrefs(db, buffer.allocator(), Defaults, defaults_key) catch |err|
        return if (err == error.OutOfMemory) error.ReadFailed else @errorCast(err);
    _ = try decodeDefault(.search, defaults.search);
    _ = try decodeDefault(.fetch, defaults.fetch);
    switch (args[0]) {
        .search => defaults.search = args[1].info().id,
        .fetch => defaults.fetch = args[1].info().id,
    }
    var json: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&json);
    std.json.Stringify.value(defaults, .{}, &writer) catch return error.WriteFailed;
    try writePrefs(db, defaults_key, writer.buffered());
}
const Insert = struct { values: [4]Value, full: *bool };
fn insertKey(db: *const sqlite.Database, args: Insert) sqlite.Error!void {
    const provider = args.values[0..1];
    {
        var rows = try db.query("SELECT COUNT(*) FROM search_keys WHERE provider=?1", provider);
        defer rows.deinit();
        if (!try rows.next()) return error.ReadFailed;
        if (try rows.integer(0) >= max_keys) {
            args.full.* = true;
            return;
        }
    }
    _ = try db.execute(
        "INSERT OR IGNORE INTO search_configs(provider,enabled) VALUES(?1,1)",
        provider,
    );
    if (try db.execute(
        "INSERT INTO search_keys(provider,id,position,label,masked,enabled,ciphertext) " ++
            "VALUES(?1,?2,(SELECT COALESCE(MAX(position),-1)+1 FROM search_keys " ++
            "WHERE provider=?1),?3,'********',1,?4)",
        &args.values,
    ) != 1) return error.WriteFailed;
    _ = try db.execute(
        "UPDATE search_configs SET preferred_key_id=?2 WHERE provider=?1 AND preferred_key_id IS NULL",
        args.values[0..2],
    );
}

const Delete = struct { values: [2]Value, deleted: *bool };
fn deleteRows(db: *const sqlite.Database, args: Delete) sqlite.Error!void {
    const values = &args.values;
    const changed = try db.execute("DELETE FROM search_keys WHERE provider=?1 AND id=?2", values);
    args.deleted.* = changed == 1;
    if (args.deleted.*) _ = try db.execute(
        "UPDATE search_configs SET preferred_key_id=(SELECT id FROM search_keys " ++
            "WHERE provider=?1 ORDER BY " ++ key_order ++ " LIMIT 1) " ++
            "WHERE provider=?1 AND preferred_key_id=?2",
        values,
    );
}

fn providerIndex(id: []const u8) ?usize {
    for (providers, 0..) |provider, index| if (std.mem.eql(u8, id, provider.info().id)) return index;
    return null;
}

fn decodeDefault(kind: Kind, id: []const u8) sqlite.Error!Provider {
    const provider = providers[providerIndex(id) orelse return error.ReadFailed];
    if (provider.info().fetch != (kind == .fetch)) return error.ReadFailed;
    return provider;
}

fn providerValue(provider: Provider) Value {
    return .{ .text = provider.info().id };
}

fn optionalText(value: ?[]const u8) Value {
    return if (value) |text| .{ .text = text } else .null_value;
}

fn keyValues(provider: Provider, id: *const Id) [2]Value {
    return .{ providerValue(provider), .{ .text = id } };
}

fn readId(bytes: []const u8) sqlite.Error!Id {
    if (bytes.len != @sizeOf(Id)) return error.ReadFailed;
    for (bytes) |byte| if (!std.ascii.isHex(byte)) return error.ReadFailed;
    return bytes[0..@sizeOf(Id)].*;
}

fn readEnabled(rows: sqlite.Rows, column: c_int) sqlite.Error!bool {
    return switch (try rows.integer(column)) {
        0 => false,
        1 => true,
        else => error.ReadFailed,
    };
}

fn trim(text: []const u8) error{InvalidInput}![]const u8 {
    var it = (std.unicode.Utf8View.init(text) catch return error.InvalidInput).iterator();
    var first: ?usize = null;
    var end: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        switch (std.unicode.utf8Decode(bytes) catch unreachable) {
            9...13, ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => continue,
            else => {},
        }
        if (first == null) first = it.i - bytes.len;
        end = it.i;
    }
    return text[first orelse 0 .. end];
}

fn checkedText(text: []const u8, max_scalars: usize) error{InvalidInput}!void {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidInput;
    var it = view.iterator();
    var len: usize = 0;
    while (it.nextCodepoint()) |cp| : (len += 1) {
        if (len == max_scalars or cp < ' ' or (cp >= 0x7f and cp <= 0x9f)) return error.InvalidInput;
    }
}

fn validateUsername(username: []const u8) error{InvalidInput}!void {
    if (username.len > 256 or std.mem.indexOfScalar(u8, username, ':') != null) return error.InvalidInput;
    try checkedText(username, 256);
}

fn normalizeLabel(label: ?[]const u8) error{InvalidInput}!Value {
    const text = try trim(label orelse "");
    try checkedText(text, 128);
    return optionalText(if (text.len == 0) null else text);
}

fn normalizeSecret(plaintext: []const u8) error{InvalidInput}![]const u8 {
    if (plaintext.len > 4096) return error.InvalidInput;
    try checkedText(plaintext, 4096);
    const text = try trim(plaintext);
    return if (text.len == 0) error.InvalidInput else text;
}

test "search and fetch defaults stay in their own catalog and credential text is validated" {
    const t = std.testing;
    try t.expectEqual(Provider.tavily, try decodeDefault(.search, (Defaults{}).search));
    try t.expectEqual(Provider.jina, try decodeDefault(.fetch, (Defaults{}).fetch));
    try t.expectError(error.ReadFailed, decodeDefault(.fetch, "tavily"));
    try t.expectEqualStrings("合成标签", (try normalizeLabel("　合成标签 ")).text);
    try t.expectEqualStrings("synthetic-key", try normalizeSecret(" synthetic-key "));
    try t.expectError(error.InvalidInput, normalizeSecret("synthetic\x00key"));
    try t.expectError(error.InvalidInput, validateUsername("user:password"));
}
