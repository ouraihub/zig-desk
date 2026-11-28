//! Reply display history, not the billing ledger. Called only on the storage owner thread.
const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;
const activity = @import("zig_kit_ai").Activity;
const extras = @import("chat_extras.zig");
const int = extras.int;

pub const ddl: [:0]const u8 =
    \\CREATE TABLE attempt_rounds (
    \\    attempt_id INTEGER NOT NULL REFERENCES attempts(id) ON DELETE CASCADE,
    \\    position INTEGER NOT NULL CHECK (position BETWEEN 0 AND 4),
    \\    input_tokens TEXT,
    \\    output_tokens TEXT,
    \\    call_id TEXT,
    \\    prompt TEXT,
    \\    size TEXT,
    \\    outcome TEXT,
    \\    PRIMARY KEY (attempt_id, position)
    \\);
;

/// Caller owns the terminal transaction. An active tool call is not a terminal record.
pub fn save(db: *const sqlite.Database, attempt: i64, rounds: []const activity.Round) extras.Error!void {
    if (rounds.len > activity.round_limit) return error.InvalidInput;
    for (rounds, 0..) |round, i| {
        const image = round.image;
        const outcome = if (image) |call| call.outcome orelse return error.InvalidInput else null;
        if (image) |call| if (!valid(call.id, 256) or !valid(call.prompt, 16000) or
            !validSize(call.size)) return error.InvalidInput;
        var input: [20]u8 = undefined;
        var output: [20]u8 = undefined;
        try extras.change(db, "INSERT INTO attempt_rounds VALUES(?1,?2,?3,?4,?5,?6,?7,?8)", &.{
            int(attempt),                                               int(@intCast(i)),                                                tokenValue(&input, round.usage.input),
            tokenValue(&output, round.usage.output),                    extras.optionalText(if (image) |call| call.id else null),        extras.optionalText(if (image) |call| call.prompt else null),
            extras.optionalText(if (image) |call| call.size else null), extras.optionalText(if (outcome) |tag| @tagName(tag) else null),
        });
    }
}

/// Read into the caller's snapshot arena. Pre-migration replies have no round records.
pub fn read(db: *const sqlite.Database, a: std.mem.Allocator, attempt: i64) extras.ReadError![]const activity.Round {
    var rows = try db.query("SELECT position,input_tokens,output_tokens,call_id,prompt,size,outcome " ++
        "FROM attempt_rounds WHERE attempt_id=?1 ORDER BY position", &.{int(attempt)});
    defer rows.deinit();
    var buffer: [activity.round_limit]activity.Round = undefined;
    var n: usize = 0;
    while (try rows.next()) : (n += 1) {
        if (n == buffer.len or try rows.integer(0) != @as(i64, @intCast(n))) return error.ReadFailed;
        const id = try rows.text(3);
        const prompt = try rows.text(4);
        const size = try rows.text(5);
        const state = try rows.text(6);
        buffer[n] = .{
            .usage = .{ .input = try readToken(rows, 1), .output = try readToken(rows, 2) },
            .image = if (id) |call_id| image: {
                const text = prompt orelse return error.ReadFailed;
                const dimensions = size orelse return error.ReadFailed;
                if (!valid(call_id, 256) or !valid(text, 16000) or !validSize(dimensions))
                    return error.ReadFailed;
                break :image .{
                    .id = try a.dupe(u8, call_id),
                    .prompt = try a.dupe(u8, text),
                    .size = try a.dupe(u8, dimensions),
                    .outcome = std.meta.stringToEnum(activity.ImageOutcome, state orelse
                        return error.ReadFailed) orelse return error.ReadFailed,
                };
            } else if (prompt == null and size == null and state == null) null else return error.ReadFailed,
        };
    }
    return a.dupe(activity.Round, buffer[0..n]);
}

pub fn tokenValue(buffer: *[20]u8, count: ?u64) sqlite.Value {
    const n = count orelse return .null_value;
    return .{ .text = std.mem.print(buffer, "{d}", .{n}) catch unreachable }; // u64 fits.
}

fn readToken(rows: sqlite.Rows, col: c_int) sqlite.Error!?u64 {
    const text = (try rows.text(col)) orelse return null;
    return std.fmt.parseInt(u64, text, 10) catch error.ReadFailed;
}

fn valid(text: []const u8, max: usize) bool {
    return text.len != 0 and text.len <= max and std.unicode.utf8ValidateSlice(text);
}

fn validSize(size: []const u8) bool {
    const eq = std.mem.eql;
    return eq(u8, size, "1024x1024") or eq(u8, size, "1024x1536") or eq(u8, size, "1536x1024");
}
