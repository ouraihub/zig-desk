//! Search settings host state; only drain performs storage, shell or network effects.
const std = @import("std");
const store = @import("store");
const db = store.search_store;
const protocol = db.protocol;
const design = @import("zig_kit_design");
const ui = design.native.ui;
const keys = @import("keys.zig");
const Job = @import("job.zig").Job;
const worker = @import("job.zig");
const log = @import("zig_kit_support").diagnostics;
const Draft = @import("../models/draft.zig").Draft;

pub const Card = struct {
    endpoint: ui.TextBuffer = .{},
    username: ui.TextBuffer = .{},
    menu: bool = false,
    notice: ?Notice = null,
    first_key: ?Draft = null,
    manager: keys.State = .{},

    fn deinit(card: *Card) void {
        card.endpoint.deinit();
        card.username.deinit();
        if (card.first_key) |*draft| draft.deinit();
        card.manager.deinit();
    }
};

pub const Notice = struct {
    result: union(enum) { saved, checked, opened, failed: log.Code, status: u16, cancelled, timeout, unavailable },
    trace: ?[24]u8 = null,
};

pub const Intent = union(enum) {
    load,
    choose: db.Provider,
    save: db.Provider,
    first_key: db.Provider,
    key: struct { provider: db.Provider, action: keys.Intent },
    preferences,
    check: db.Provider,
    run: db.Kind,
    cancel,
    open: []const u8,
    copy: []const u8,
};

pub const State = struct {
    snapshot: ?db.Snapshot = null,
    cards: std.EnumArray(db.Provider, Card) = .initFill(.{}),
    query: ui.TextBuffer = .{},
    target: ui.TextBuffer = .{},
    result_limit: ui.TextBuffer = .{},
    cutoff: ui.TextBuffer = .{},
    blacklist: ui.TextBuffer = .{},
    compression: db.Compression = .none,
    advanced: bool = false,
    modal: ?db.Provider = null,
    restore_focus: ?u64 = null,
    pending: ?Intent = null,
    job: ?*Job = null,
    result: ?protocol.Outcome = null,
    notice: ?Notice = null,
    available: bool = false,

    pub fn deinit(s: *State) void {
        if (s.snapshot) |*snapshot| snapshot.deinit();
        if (s.result) |*res| res.deinit();
        for (&s.cards.values) |*card| card.deinit();
        for ([_]*ui.TextBuffer{ &s.query, &s.target, &s.result_limit, &s.cutoff, &s.blacklist }) |b|
            b.deinit();
    }

    pub fn hideSecrets(s: *State) void {
        for (&s.cards.values) |*card| {
            card.manager.hide();
            if (card.first_key) |*draft| draft.clearSecret();
        }
    }

    pub fn leave(s: *State) void {
        s.hideSecrets();
        if (s.modal) |p| s.cards.getPtr(p).manager.reset();
        s.modal = null;
        if (s.job) |job| {
            job.discarded = true;
            job.cancel.store(true, .release);
        }
    }

    pub fn queueFailed(s: *State, intent: Intent) void {
        s.pending = null;
        s.finishKey(intent, false);
        if (intent == .key) s.cards.getPtr(intent.key.provider).manager.hide();
        s.notice = .{ .result = .unavailable };
    }

    pub fn drain(s: *State, data: *store.Data, a: std.mem.Allocator, wake: ?worker.Wake, visible: bool) void {
        const pending = s.pending;
        s.pending = null;
        if (!visible) s.leave() else if (pending) |intent| s.apply(data, a, wake, intent);
        s.collect(data, false);
    }

    pub fn shutdown(s: *State, data: *store.Data) void {
        s.leave();
        s.collect(data, true);
    }

    fn collect(s: *State, data: *store.Data, shutdown_now: bool) void {
        const job = s.job orelse return;
        if (!shutdown_now and !job.ready.load(.acquire)) return;
        const provider = job.input.provider;
        const discarded = job.discarded;
        const check = job.check;
        var out = job.take();
        s.job = null;
        const trace = out.op.traceId();
        finish(data, &out.op, out.result.terminal());
        if (discarded) {
            out.result.deinit();
            if (check) s.cards.getPtr(provider).notice = null;
            return;
        }
        const notice: Notice = .{ .trace = trace, .result = switch (out.result) {
            .success => if (check) .checked else .opened,
            .failure => |code| .{ .failed = code },
            .status => |status| .{ .status = status },
            .cancelled => .cancelled,
            .timeout => .timeout,
        } };
        if (check) s.cards.getPtr(provider).notice = notice else s.notice = notice;
        if (!check and out.result == .success) {
            if (s.result) |*previous| previous.deinit();
            s.result = out.result.success;
        } else out.result.deinit();
    }

    fn apply(s: *State, data: *store.Data, a: std.mem.Allocator, wake: ?worker.Wake, intent: Intent) void {
        switch (intent) {
            .cancel => {
                if (s.job) |job| job.cancel.store(true, .release);
                return;
            },
            .open => |url| {
                if (!design.native.shell.openUrl(url)) s.notice = .{ .result = .unavailable };
                return;
            },
            .copy => |text| return design.native.clipboard.writeText(text),
            else => {},
        }
        if (s.job != null) return;
        const p: ?db.Provider = switch (intent) {
            .choose, .save, .check, .first_key => |provider| provider,
            .key => |key| key.provider,
            else => null,
        };
        const notice = if (p) |provider| &s.cards.getPtr(provider).notice else &s.notice;
        const event: log.Event = switch (intent) {
            .load => .search_read,
            .check => .search_check,
            .run => |kind| if (kind == .fetch) .search_fetch else .search_query,
            .key => |key| switch (key.action) {
                .copy, .reveal => .credential_open,
                else => .credential_save,
            },
            .first_key => .credential_save,
            else => .search_save,
        };
        var op = data.log.begin(event) catch {
            notice.* = .{ .result = .{ .failed = .storage_write_failed } };
            s.finishKey(intent, false);
            return;
        };
        s.execute(data, a, wake, intent, op) catch |err| {
            const code: log.Code = switch (err) {
                error.NoEnabledKey => .no_enabled_key,
                error.TransportUnavailable => .transport_failed,
                error.SecretUnavailable => .secret_unavailable,
                error.ClipboardUnavailable => .clipboard_unavailable,
                error.ReadFailed => .storage_read_failed,
                error.WorkerStart => .worker_start_failed,
                error.InvalidInput, error.InvalidEndpoint, error.KeyLimitReached, error.InvalidPreferences, error.InvalidBlacklist, error.InvalidCharacter, error.Overflow => .invalid_catalog_input,
                else => if (intent == .load) .storage_read_failed else .storage_write_failed,
            };
            notice.* = .{ .result = .{ .failed = code }, .trace = op.traceId() };
            finish(data, &op, .{ .failed = code });
            s.finishKey(intent, false);
            return;
        };
        s.finishKey(intent, true);
        if (s.job != null) {
            notice.* = null;
            return;
        }
        finish(data, &op, .completed);
        notice.* = if (intent == .load or intent == .choose) null else .{ .result = .saved };
    }

    fn execute(s: *State, data: *store.Data, a: std.mem.Allocator, wake: ?worker.Wake, intent: Intent, op: log.Operation) !void {
        const storage: db.Store = .{ .db = &data.database, .io = data.io };
        switch (intent) {
            .load => {},
            .choose => |p| try storage.chooseDefault(if (p.info().fetch) .fetch else .search, p),
            .save, .check => |p| if (p != .direct) {
                const card = s.cards.getPtr(p);
                try storage.saveCard(p, card.endpoint.text(), card.username.text());
            },
            .preferences => try s.savePreferences(a, storage),
            .first_key => |p| {
                const draft = if (s.cards.getPtr(p).first_key) |*d| d else return error.InvalidInput;
                _ = try storage.addKey(a, p, null, draft.keyText());
            },
            .key => |key| if (!try s.keyAction(a, storage, key.provider, key.action)) return,
            .run => {},
            else => unreachable,
        }
        if (intent != .run) try s.reload(a, storage, intent);
        if (intent == .run or intent == .check) {
            if (!s.available) return error.TransportUnavailable;
            const snapshot = if (s.snapshot) |*snap| snap else return error.ReadFailed;
            const check = intent == .check;
            const p = if (check) intent.check else switch (intent.run) {
                .search => snapshot.default_search,
                .fetch => snapshot.default_fetch,
            };
            const config = snapshot.config(p);
            const input = if (check)
                (if (p.info().fetch) "https://example.com" else "web search")
            else if (p.info().fetch) s.target.text() else s.query.text();
            s.job = Job.start(a, storage, .{
                .provider = p,
                .input = std.mem.trim(u8, input, " \t\r\n"),
                .endpoint = if (p == .direct) null else config.endpoint,
                .username = config.username,
                .preferences = snapshot.preferences.request(),
            }, check, wake, op) catch |err| switch (err) {
                error.NoEnabledKey, error.ReadFailed, error.OutOfMemory => return err,
                else => return error.WorkerStart,
            };
            if (!check) {
                if (s.result) |*result| result.deinit();
                s.result = null;
            }
        }
    }

    fn reload(s: *State, a: std.mem.Allocator, storage: db.Store, intent: Intent) !void {
        var next = try storage.load(a);
        errdefer next.deinit();
        const initial = s.snapshot == null;
        for (next.configs) |config| {
            const card = s.cards.getPtr(config.provider);
            if (initial or (intent == .save and intent.save == config.provider) or
                (intent == .check and intent.check == config.provider))
            {
                try put(&card.endpoint, config.endpoint);
                try put(&card.username, config.username);
            }
        }
        if (initial or intent == .preferences) {
            var small: [24]u8 = undefined;
            try put(&s.result_limit, try std.fmt.bufPrint(&small, "{d}", .{next.preferences.max_results}));
            try put(&s.cutoff, try std.fmt.bufPrint(&small, "{d}", .{next.preferences.cutoff}));
            s.blacklist.clear();
            for (next.preferences.blacklist, 0..) |rule, i| {
                if (i != 0 and s.blacklist.insert(s.blacklist.text().len, "\n") != 1) return error.OutOfMemory;
                if (s.blacklist.insert(s.blacklist.text().len, rule) != rule.len) return error.OutOfMemory;
            }
            s.compression = next.preferences.compression;
        }
        if (s.snapshot) |*old| old.deinit();
        s.snapshot = next;
    }

    fn savePreferences(s: *State, a: std.mem.Allocator, storage: db.Store) !void {
        var rules: [32][]const u8 = undefined;
        var n: usize = 0;
        var lines = std.mem.tokenizeAny(u8, s.blacklist.text(), "\r\n");
        while (lines.next()) |line| {
            const rule = std.mem.trim(u8, line, " \t");
            if (rule.len == 0) continue;
            if (n == rules.len) return error.InvalidBlacklist;
            rules[n] = rule;
            n += 1;
        }
        try storage.savePreferences(a, .{
            .max_results = try std.fmt.parseInt(usize, s.result_limit.text(), 10),
            .cutoff = try std.fmt.parseInt(usize, s.cutoff.text(), 10),
            .compression = s.compression,
            .blacklist = rules[0..n],
        });
    }

    fn keyAction(s: *State, a: std.mem.Allocator, storage: db.Store, provider: db.Provider, action: keys.Intent) !bool {
        const card = s.cards.getPtr(provider);
        switch (action) {
            .add => |d| _ = try storage.addKey(a, provider, d.label, d.key),
            .edit => |d| try storage.editKey(a, provider, try keyId(d.id), d.label, d.key),
            .remove => |id| try storage.deleteKey(provider, try keyId(id)),
            .prefer => |id| try storage.preferKey(provider, try keyId(id)),
            .toggle => |d| try storage.setKeyEnabled(provider, try keyId(d.id), d.enabled),
            .copy, .reveal => |raw| {
                const secret = try storage.openSecret(a, provider, try keyId(raw)) orelse return error.SecretUnavailable;
                if (action == .copy) {
                    defer secret.deinit();
                    try @import("../platform/windows/credential_clipboard.zig").write(secret.borrow());
                } else card.manager.setRevealed(raw, secret);
                return false;
            },
            .close => return false,
        }
        card.manager.hide();
        return true;
    }

    fn finishKey(s: *State, intent: Intent, success: bool) void {
        if (intent == .first_key and success) {
            if (s.cards.getPtr(intent.first_key).first_key) |*draft| draft.clearSecret();
        }
        if (intent != .key) return;
        const manager = &s.cards.getPtr(intent.key.provider).manager;
        switch (intent.key.action) {
            .add, .edit => manager.finishDraft(success),
            .remove => manager.finishRemove(success),
            .reveal => if (!success) manager.hide(),
            else => {},
        }
    }
};

fn keyId(raw: []const u8) error{InvalidInput}!db.Id {
    if (raw.len != @sizeOf(db.Id)) return error.InvalidInput;
    return raw[0..@sizeOf(db.Id)].*;
}

fn put(b: *ui.TextBuffer, text: []const u8) error{OutOfMemory}!void {
    if (b.replace(0, b.text().len, text) != text.len) return error.OutOfMemory;
}

fn finish(data: *store.Data, op: *log.Operation, outcome: log.Outcome) void {
    op.finish(&data.log, outcome) catch std.log.warn("settings.search.log_failed", .{});
}
