//! A worker owns one immutable request and publishes one terminal result.
const std = @import("std");
const store = @import("store");
const storage = store.search_store;
const search = storage.protocol;
const support = @import("zig_kit_support");
const log = support.diagnostics;
const App = @import("zig_kit_design").native.App;
const Allocator = std.mem.Allocator;

pub const Wake = struct {
    context: *anyopaque,
    callback: *const fn (?*anyopaque) callconv(.c) void,
};

pub const Result = union(enum) {
    success: search.Outcome,
    failure: log.Code,
    status: u16,
    cancelled,
    timeout,

    pub fn deinit(result: *Result) void {
        if (result.* == .success) result.success.deinit();
    }

    pub fn terminal(result: Result) log.Outcome {
        return switch (result) {
            .success => .completed,
            .failure => |code| .{ .failed = code },
            .status => .{ .failed = .http_status },
            .cancelled => .cancelled,
            .timeout => .timeout,
        };
    }
};

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    inventory: storage.CiphertextSnapshot,
    input: search.Options,
    io: std.Io,
    wake: ?Wake,
    operation: log.Operation,
    check: bool,
    discarded: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    result: Result = undefined,

    pub fn start(
        a: Allocator,
        db: storage.Store,
        input: search.Options,
        check: bool,
        wake: ?Wake,
        op: log.Operation,
    ) !*Job {
        const j = try a.create(Job);
        errdefer a.destroy(j);
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const aa = arena.allocator();
        var snapshot = try db.ciphertextSnapshot(a, input.provider);
        errdefer snapshot.deinit();
        if (snapshot.keys.len == 0 and
            (snapshot.has_saved_keys or input.provider.info().requires_key)) return error.NoEnabledKey;
        var owned = input;
        owned.input = try aa.dupe(u8, input.input);
        owned.endpoint = if (input.endpoint) |ep| try aa.dupe(u8, ep) else null;
        owned.username = try aa.dupe(u8, input.username);
        const rules = try aa.alloc([]const u8, input.preferences.blacklist.len);
        for (rules, input.preferences.blacklist) |*dst, rule| dst.* = try aa.dupe(u8, rule);
        owned.preferences.blacklist = rules;
        owned.deadline = search.deadline(db.io, input.provider);
        j.* = .{
            .arena = arena,
            .inventory = snapshot,
            .input = owned,
            .io = db.io,
            .wake = wake,
            .operation = op,
            .check = check,
        };
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    fn run(j: *Job) void {
        j.result = execute(j.arena.child_allocator, j.io, &j.inventory, j.input, &j.cancel, j.check);
        j.ready.store(true, .release);
        const wake = j.wake orelse return;
        while (!j.stop.load(.acquire)) {
            if (App.onMain(wake.context, wake.callback)) return;
            j.io.sleep(.fromMilliseconds(20), .awake) catch return;
        }
    }

    /// Joins before freeing worker inputs. The owner receives the result and logs its terminal.
    pub fn take(j: *Job) struct { result: Result, op: log.Operation } {
        j.stop.store(true, .release);
        j.thread.join();
        const result = j.result;
        const op = j.operation;
        const a = j.arena.child_allocator;
        j.inventory.deinit();
        j.arena.deinit();
        a.destroy(j);
        return .{ .result = result, .op = op };
    }
};

/// Both callers borrow owner-thread snapshots and share a single absolute deadline per lookup.
pub fn execute(
    a: Allocator,
    io: std.Io,
    inventory: *const storage.CiphertextSnapshot,
    input: search.Options,
    cancel: *const std.atomic.Value(bool),
    check: bool,
) Result {
    for (0..@max(1, inventory.keys.len)) |i| {
        if (cancel.load(.acquire)) return .cancelled;
        const secret = if (inventory.keys.len != 0)
            support.secrets.open(a, inventory.keys[i]) catch return .{ .failure = .secret_unavailable }
        else
            null;
        defer if (secret) |s| s.deinit();
        var options = input;
        options.key = if (secret) |s| s.borrow() else null;
        var outcome = search.execute(a, io, cancel, options) catch |err| return switch (err) {
            error.Cancelled => .cancelled,
            error.TimedOut => .timeout,
            error.KeyRequired => .{ .failure = .no_enabled_key },
            error.InvalidInput, error.InvalidEndpoint, error.InvalidTarget, error.InvalidPreferences, error.InvalidBlacklist, error.TargetBlocked, error.UnexpectedCredential => .{ .failure = .invalid_catalog_input },
            error.ResponseTooLarge => .{ .failure = .response_limit },
            error.ProviderError, error.InvalidResponse, error.UnsupportedContent => .{ .failure = .response_invalid },
            else => .{ .failure = .transport_failed },
        };
        if (outcome == .http_status) {
            const status = outcome.http_status;
            if (i + 1 < inventory.keys.len and rotates(status)) continue;
            return .{ .status = status };
        }
        if (check and outcome == .search and outcome.search.hits.len == 0) {
            outcome.deinit();
            return .{ .failure = .response_invalid };
        }
        return .{ .success = outcome };
    }
    unreachable;
}

fn rotates(status: u16) bool {
    return status == 401 or status == 403 or status == 429;
}
