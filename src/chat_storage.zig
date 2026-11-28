//! Owner-thread text chat storage. The host holds the data-root lock for the connection lifetime.
//! Reads allocate snapshots on the caller's arena; discard the arena on any error. History is not
//! paged: total allocation scales with the number and size of rows, and can fail with OutOfMemory.
//! Each prompt/draft is capped at 1 MiB and each answer at 4 MiB. Model references and efforts are
//! nonblank UTF-8 fields of up to 4096 and 64 bytes. IDs are never reused after a committed write.
const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;
const wire = @import("zig_kit_ai");
const schema = @import("chat_schema.zig");
pub const extras = @import("chat_extras.zig");
pub const activity = @import("chat_activity.zig");
const Allocator = std.mem.Allocator;
const Value = sqlite.Value;
const change = extras.change;
const insert = extras.insert;
const int = extras.int;
const optionalText = extras.optionalText;

pub const filename = "zig-chat.db";
pub const application_id: u31 = 0x5A434854; // ZCHT
pub const Status = enum { running, completed, failed, cancelled, timeout, interrupted };
pub const Choice = struct { model: []const u8, effort: ?[]const u8 = null };
pub const Conversation = struct { id: i64, title: []const u8, draft: []const u8, choice: ?Choice };
pub const Entry = struct {
    id: i64,
    turn: i64,
    input: []const u8,
    output: []const u8,
    model: []const u8,
    effort: ?[]const u8,
    status: Status,
    chosen: bool,
};

/// NotFound: stale or foreign ID. Conflict: wrong state, old turn, protected answer, or stale text.
/// InvalidInput: invalid UTF-8, size/empty violations, or an illegal finish status.
pub const Error = extras.Error || error{Conflict};
pub const ReadError = extras.ReadError;

// Bounds are UTF-8 bytes, except the 80-code-point display title. Output matches the wire cap.
pub const input_limit = 1024 * 1024;
pub const output_limit = 4 * 1024 * 1024;
const model_limit = 4096;
const effort_limit = 64;
const title_chars = 80;
const whitespace = " \t\r\n\x0b\x0c";

/// Opens an absolute DB filename, and atomically interrupts all abandoned running attempts.
/// The returned owning connection must be deinitialized by the host.
pub fn open(io: std.Io, path: [:0]const u8) sqlite.Error!sqlite.Database {
    var db = try sqlite.Database.open(io, path, .{
        .application_id = application_id,
        .initial = schema.initial,
    });
    errdefer db.deinit();
    try schema.ensure(&db);
    try db.exec(schema.recover);
    return db;
}

/// Non-owning handle; the database must remain live on the owner thread. Do not nest transactions.
pub const Store = struct {
    db: *const sqlite.Database,

    pub fn extrasStore(s: Store) extras.Store {
        return .{ .db = s.db };
    }

    pub fn conversations(s: Store, a: Allocator) ReadError![]Conversation {
        var rows = try s.db.query(
            "SELECT id,title,draft,model,effort FROM conversations ORDER BY id DESC",
            &.{},
        );
        defer rows.deinit();
        var result: std.ArrayList(Conversation) = .empty;
        while (try rows.next()) try result.append(a, .{
            .id = try rows.integer(0),
            .title = try readText(a, rows, 1, title_chars * 4),
            .draft = try readText(a, rows, 2, input_limit),
            .choice = try readChoice(a, rows, 3, 4),
        });
        return result.items;
    }

    /// Up to 12 distinct model/effort pairs, newest send or retry first.
    pub fn recents(s: Store, a: Allocator) ReadError![]Choice {
        var rows = try s.db.query("SELECT model,effort FROM recents ORDER BY request_id DESC", &.{});
        defer rows.deinit();
        var result: std.ArrayList(Choice) = .empty;
        while (try rows.next()) try result.append(a, (try readChoice(a, rows, 0, 1)) orelse
            return error.ReadFailed);
        return result.items;
    }

    /// Oldest turn and attempt first. Missing conversation returns an empty slice.
    /// Candidate rows share their turn's input allocation.
    pub fn entries(s: Store, a: Allocator, conversation: i64) ReadError![]Entry {
        var rows = try s.db.query(
            "SELECT a.id,t.id,t.input,a.output,a.model,a.status,a.chosen,a.effort FROM turns t " ++
                "JOIN attempts a ON a.turn_id=t.id WHERE t.conversation_id=?1 " ++
                "ORDER BY t.position,a.position",
            &.{int(conversation)},
        );
        defer rows.deinit();
        var result: std.ArrayList(Entry) = .empty;
        var previous_turn: ?i64 = null;
        var input: []const u8 = "";
        while (try rows.next()) {
            const turn = try rows.integer(1);
            if (previous_turn != turn) {
                input = try readText(a, rows, 2, input_limit);
                previous_turn = turn;
            }
            const chosen = try rows.integer(6);
            if (chosen != 0 and chosen != 1) return error.ReadFailed;
            const status = try readStatus(rows, 5);
            if (chosen == 1 and status != .completed) return error.ReadFailed;
            const choice = (try readChoice(a, rows, 4, 7)) orelse return error.ReadFailed;
            try result.append(a, .{
                .id = try rows.integer(0),
                .turn = turn,
                .input = input,
                .output = try readText(a, rows, 3, output_limit),
                .model = choice.model,
                .effort = choice.effort,
                .status = status,
                .chosen = chosen == 1,
            });
        }
        return result.items;
    }

    /// Counts actual recorded requests attached to this conversation. Copied answers
    /// have no request row. Missing provider counts make the total unknown.
    pub fn conversationTokens(s: Store, conversation: i64) sqlite.Error!?u64 {
        var rows = try s.db.query(
            "SELECT u.input_tokens,u.output_tokens FROM turns t " ++
                "JOIN attempts a ON a.turn_id=t.id JOIN usage_requests u ON u.request_id=a.id " ++
                "WHERE t.conversation_id=?1",
            &.{int(conversation)},
        );
        defer rows.deinit();
        var total: u64 = 0;
        while (try rows.next()) {
            for (0..2) |i| {
                const text = (try rows.text(@intCast(i))) orelse return null;
                total +|= std.fmt.parseInt(u64, text, 10) catch return error.ReadFailed;
            }
        }
        return total;
    }

    pub fn create(s: Store, choice: ?Choice) Error!i64 {
        if (choice) |c| try validateChoice(c);
        return transact(s, createTx, .{choice});
    }

    fn createTx(s: Store, choice: ?Choice) Error!i64 {
        const id = try insert(s.db, "INSERT INTO conversations(model,effort) VALUES(?1,?2)", &.{
            optionalText(if (choice) |c| c.model else null),
            optionalText(if (choice) |c| c.effort else null),
        });
        try s.extrasStore().selectConversation(id);
        return id;
    }

    /// Deletes history and preferences, but never the durable request ledger or recents.
    pub fn delete(s: Store, conversation: i64) Error!void {
        return transact(s, deleteTx, .{conversation});
    }

    fn deleteTx(s: Store, conversation: i64) Error!void {
        try s.requireIdle(conversation);
        try change(s.db, "DELETE FROM conversations WHERE id=?1", &.{int(conversation)});
    }

    /// Stores up to 1 MiB UTF-8, including empty drafts.
    pub fn saveDraft(s: Store, conversation: i64, text: []const u8) Error!void {
        try validateText(text, input_limit);
        try change(s.db, "UPDATE conversations SET draft=?2 WHERE id=?1", &.{
            int(conversation), .{ .text = text },
        });
    }

    pub fn saveChoice(s: Store, conversation: i64, choice: ?Choice) Error!void {
        if (choice) |c| try validateChoice(c);
        try change(s.db, "UPDATE conversations SET model=?2,effort=?3 WHERE id=?1", &.{
            int(conversation),                                optionalText(if (choice) |c| c.model else null),
            optionalText(if (choice) |c| c.effort else null),
        });
    }

    pub fn defaultChoice(s: Store, a: Allocator) ReadError!?Choice {
        var rows = try s.db.query("SELECT model,effort FROM defaults WHERE id=1", &.{});
        defer rows.deinit();
        if (!try rows.next()) return null;
        return (try readChoice(a, rows, 0, 1)) orelse return error.ReadFailed;
    }

    pub fn saveDefault(s: Store, choice: Choice) Error!void {
        try validateChoice(choice);
        try change(s.db, "INSERT OR REPLACE INTO defaults(id,model,effort) VALUES(1,?1,?2)", &.{
            .{ .text = choice.model }, optionalText(choice.effort),
        });
    }

    /// Creates a running attempt and request identity before dispatch. Retry takes an attempt ID on
    /// the latest turn; it uses the persisted input (ignoring `input`) and leaves the draft intact.
    pub fn begin(s: Store, conversation: i64, retry: ?i64, input: []const u8, choice: Choice) Error!i64 {
        return s.beginWith(conversation, retry, input, choice, false);
    }

    /// A new send moves draft attachments into the new turn; a retry keeps the draft untouched.
    /// Search is snapshotted independently for each attempt, including a retry.
    pub fn beginWith(
        s: Store,
        conversation: i64,
        retry: ?i64,
        input: []const u8,
        choice: Choice,
        web_search: bool,
    ) Error!i64 {
        return s.beginConfigured(conversation, retry, input, choice, .{ .web_search = web_search });
    }

    pub fn beginConfigured(
        s: Store,
        conversation: i64,
        retry: ?i64,
        input: []const u8,
        choice: Choice,
        options: extras.Composer,
    ) Error!i64 {
        try validateChoice(choice);
        if (retry == null) try validateText(input, input_limit);
        return transact(s, beginTx, .{ conversation, retry, input, choice, options });
    }

    fn beginTx(
        s: Store,
        conversation: i64,
        retry: ?i64,
        input: []const u8,
        choice: Choice,
        options: extras.Composer,
    ) Error!i64 {
        try s.requireIdle(conversation);
        const parent = if (retry) |id| try s.attemptRef(conversation, id) else null;
        const turn = if (parent) |ref| retry_turn: {
            var rows = try s.db.query(
                "SELECT id FROM turns WHERE conversation_id=?1 ORDER BY position DESC LIMIT 1",
                &.{int(conversation)},
            );
            defer rows.deinit();
            if (!try rows.next() or try rows.integer(0) != ref.turn) return error.Conflict;
            break :retry_turn ref.turn;
        } else new_turn: {
            const adjuncts = s.extrasStore();
            if (std.mem.trim(u8, input, whitespace).len == 0 and
                !try adjuncts.hasDraft(conversation)) return error.InvalidInput;
            try change(s.db, "UPDATE conversations SET draft='',title=CASE WHEN EXISTS(" ++
                "SELECT 1 FROM turns WHERE conversation_id=?1) THEN title ELSE ?2 END " ++
                "WHERE id=?1", &.{ int(conversation), .{ .text = inputTitle(input) } });
            const id = try insert(s.db, "INSERT INTO turns(conversation_id,position,input) " ++
                "SELECT ?1,coalesce(max(position)+1,0),?2 FROM turns WHERE conversation_id=?1", &.{ int(conversation), .{ .text = input } });
            try adjuncts.snapshotDraft(conversation, id);
            break :new_turn id;
        };
        const model: Value = .{ .text = choice.model };
        const effort = optionalText(choice.effort);
        const id = try insert(s.db, "INSERT INTO attempts(turn_id,position,parent_position,model,effort) " ++
            "SELECT ?1,coalesce(max(position)+1,0),?2,?3,?4 FROM attempts WHERE turn_id=?1", &.{ int(turn), if (parent) |ref| int(ref.position) else .null_value, model, effort });
        try s.extrasStore().snapshotOptions(id, options);
        try change(s.db, schema.spend, &.{ int(id), model, effort });
        _ = try s.db.execute("DELETE FROM recents WHERE model=?1 AND effort IS ?2", &.{ model, effort });
        try change(s.db, "INSERT INTO recents VALUES(?1,?2,?3)", &.{ int(id), model, effort });
        try s.db.exec(schema.trim_recents);
        return id;
    }

    /// Records a terminal attempt and usage exactly once. Success becomes the chosen context;
    /// other terminal outcomes preserve any existing chosen answer.
    pub fn finish(
        s: Store,
        conversation: i64,
        attempt: i64,
        status: Status,
        output: []const u8,
        usage: wire.Usage,
    ) Error!void {
        return s.finishWith(conversation, attempt, status, output, usage, &.{}, &.{});
    }

    /// Commits terminal output, usage, citations, and reply activity atomically.
    pub fn finishWith(
        s: Store,
        conversation: i64,
        attempt: i64,
        status: Status,
        output: []const u8,
        usage: wire.Usage,
        sources: []const extras.Source,
        rounds: []const wire.Activity.Round,
    ) Error!void {
        if (status == .running) return error.InvalidInput;
        try validateText(output, output_limit);
        try transact(s, finishTx, .{ conversation, attempt, status, output, usage, sources, rounds });
    }

    fn finishTx(
        s: Store,
        conversation: i64,
        attempt: i64,
        status: Status,
        output: []const u8,
        usage: wire.Usage,
        sources: []const extras.Source,
        rounds: []const wire.Activity.Round,
    ) Error!void {
        const ref = try s.attemptRef(conversation, attempt);
        if (ref.status != .running) return error.Conflict;
        try change(s.db, "UPDATE attempts SET status=?2,output=?3,finished_ms=" ++ schema.now_ms ++
            " WHERE id=?1", &.{ int(attempt), .{ .text = @tagName(status) }, .{ .text = output } });
        var input_bytes: [20]u8 = undefined;
        var output_bytes: [20]u8 = undefined;
        // Exact decimal TEXT preserves the entire u64 range and distinguishes NULL from zero.
        try change(s.db, "UPDATE usage_requests SET input_tokens=?2,output_tokens=?3 WHERE request_id=?1", &.{
            int(attempt),                                     activity.tokenValue(&input_bytes, usage.input),
            activity.tokenValue(&output_bytes, usage.output),
        });
        if (status == .completed) try s.choose(ref.turn, attempt);
        try s.extrasStore().saveSources(attempt, sources);
        try activity.save(s.db, attempt, rounds);
    }

    pub fn useAnswer(s: Store, conversation: i64, attempt: i64) Error!void {
        return transact(s, useAnswerTx, .{ conversation, attempt });
    }

    fn useAnswerTx(s: Store, conversation: i64, attempt: i64) Error!void {
        const ref = try s.attemptRef(conversation, attempt);
        if (ref.status != .completed) return error.Conflict;
        try s.choose(ref.turn, attempt);
    }

    fn choose(s: Store, turn: i64, attempt: i64) Error!void {
        _ = try s.db.execute("UPDATE attempts SET chosen=0 WHERE turn_id=?1 AND chosen=1", &.{int(turn)});
        try change(s.db, "UPDATE attempts SET chosen=1 WHERE id=?1", &.{int(attempt)});
    }

    /// The chosen context, running attempts, and retry parents cannot be deleted.
    /// Removing the last unchosen candidate also removes its now-empty turn.
    pub fn deleteAnswer(s: Store, conversation: i64, attempt: i64) Error!void {
        return transact(s, deleteAnswerTx, .{ conversation, attempt });
    }

    fn deleteAnswerTx(s: Store, conversation: i64, attempt: i64) Error!void {
        const ref = try s.attemptRef(conversation, attempt);
        if (ref.chosen or ref.status == .running) return error.Conflict;
        const deleted = try s.db.execute(
            "DELETE FROM attempts WHERE id=?1 AND NOT EXISTS(" ++
                "SELECT 1 FROM attempts WHERE turn_id=?2 AND parent_position=?3)",
            &.{ int(attempt), int(ref.turn), int(ref.position) },
        );
        if (deleted != 1) return error.Conflict;
        _ = try s.db.execute("DELETE FROM turns WHERE id=?1 AND NOT EXISTS(" ++
            "SELECT 1 FROM attempts WHERE turn_id=?1)", &.{int(ref.turn)});
    }

    /// Compare-and-swap terminal text; status, choice and usage are unchanged.
    pub fn editAnswer(s: Store, conversation: i64, attempt: i64, expected: []const u8, replacement: []const u8) Error!void {
        try validateText(expected, output_limit);
        try validateNonblank(replacement, output_limit);
        return transact(s, editAnswerTx, .{ conversation, attempt, expected, replacement });
    }

    fn editAnswerTx(s: Store, conversation: i64, attempt: i64, expected: []const u8, replacement: []const u8) Error!void {
        if ((try s.attemptRef(conversation, attempt)).status == .running) return error.Conflict;
        if (try s.db.execute("UPDATE attempts SET output=?3 WHERE id=?1 AND output=?2", &.{
            int(attempt), .{ .text = expected }, .{ .text = replacement },
        }) != 1) return error.Conflict;
    }

    /// Copies history through the target turn with new IDs. On that turn copies only the requested
    /// answer. Prior choices are preserved; the branch starts with no draft and creates no usage.
    pub fn branch(s: Store, conversation: i64, attempt: i64) Error!i64 {
        return transact(s, branchTx, .{ conversation, @as(?i64, attempt) });
    }

    pub fn duplicate(s: Store, conversation: i64) Error!i64 {
        return transact(s, branchTx, .{ conversation, @as(?i64, null) });
    }

    fn branchTx(s: Store, conversation: i64, attempt: ?i64) Error!i64 {
        try s.requireIdle(conversation);
        const turn = if (attempt) |id| (try s.attemptRef(conversation, id)).turn else null;
        const id = try @import("chat_copy.zig").run(s.db, conversation, turn, attempt);
        try s.extrasStore().selectConversation(id);
        return id;
    }

    fn requireIdle(s: Store, conversation: i64) Error!void {
        var rows = try s.db.query("SELECT EXISTS(SELECT 1 FROM turns t JOIN attempts a " ++
            "ON a.turn_id=t.id AND a.status='running' WHERE t.conversation_id=c.id) " ++
            "FROM conversations c WHERE c.id=?1", &.{int(conversation)});
        defer rows.deinit();
        if (!try rows.next()) return error.NotFound;
        if (try rows.integer(0) != 0) return error.Conflict;
    }

    const AttemptRef = struct { turn: i64, position: i64, status: Status, chosen: bool };

    fn attemptRef(s: Store, conversation: i64, attempt: i64) Error!AttemptRef {
        var rows = try s.db.query("SELECT t.id,a.position,a.status,a.chosen FROM attempts a " ++
            "JOIN turns t ON t.id=a.turn_id WHERE t.conversation_id=?1 AND a.id=?2", &.{ int(conversation), int(attempt) });
        defer rows.deinit();
        if (!try rows.next()) return error.NotFound;
        return .{
            .turn = try rows.integer(0),
            .position = try rows.integer(1),
            .status = try readStatus(rows, 2),
            .chosen = try rows.integer(3) != 0,
        };
    }
};

fn transact(s: Store, comptime func: anytype, args: anytype) @typeInfo(@TypeOf(func)).@"fn".return_type.? {
    try s.db.exec("BEGIN IMMEDIATE");
    const result = @call(.auto, func, .{s} ++ args) catch |err| {
        s.db.exec("ROLLBACK") catch return error.RollbackFailed;
        return err;
    };
    s.db.exec("COMMIT") catch |err| {
        s.db.exec("ROLLBACK") catch return error.RollbackFailed;
        return err;
    };
    return result;
}

fn readStatus(rows: sqlite.Rows, col: c_int) sqlite.Error!Status {
    const text = (try rows.text(col)) orelse return error.ReadFailed;
    return std.meta.stringToEnum(Status, text) orelse error.ReadFailed;
}

fn readText(a: Allocator, rows: sqlite.Rows, col: c_int, limit: usize) ReadError![]const u8 {
    const text = (try rows.text(col)) orelse return error.ReadFailed;
    validateText(text, limit) catch return error.ReadFailed;
    return a.dupe(u8, text);
}

fn readChoice(a: Allocator, rows: sqlite.Rows, model_col: c_int, effort_col: c_int) ReadError!?Choice {
    const model = try rows.text(model_col);
    const effort = try rows.text(effort_col);
    const choice: Choice = .{ .model = model orelse {
        if (effort != null) return error.ReadFailed;
        return null;
    }, .effort = effort };
    validateChoice(choice) catch return error.ReadFailed;
    return .{
        .model = try a.dupe(u8, choice.model),
        .effort = if (effort) |text| try a.dupe(u8, text) else null,
    };
}

fn validateText(text: []const u8, limit: usize) Error!void {
    if (text.len > limit or !std.unicode.utf8ValidateSlice(text)) return error.InvalidInput;
}

fn validateNonblank(text: []const u8, limit: usize) Error!void {
    try validateText(text, limit);
    if (std.mem.trim(u8, text, whitespace).len == 0) return error.InvalidInput;
}

fn validateChoice(choice: Choice) Error!void {
    try validateNonblank(choice.model, model_limit);
    if (std.mem.indexOfScalar(u8, choice.model, 0) != null) return error.InvalidInput;
    if (choice.effort) |effort| {
        try validateNonblank(effort, effort_limit);
        if (std.mem.indexOfScalar(u8, effort, 0) != null) return error.InvalidInput;
    }
}

fn inputTitle(input: []const u8) []const u8 {
    const text = std.mem.trim(u8, input, whitespace);
    var lines = std.mem.splitAny(u8, text, "\r\n\x00");
    const line = lines.next() orelse return schema.untitled;
    if (line.len == 0) return schema.untitled;
    // Input is already validated. Count leading bytes so truncation never splits a code point.
    var chars: usize = 0;
    for (line, 0..) |byte, i| {
        if (byte & 0xc0 == 0x80) continue;
        if (chars == title_chars) return line[0..i];
        chars += 1;
    }
    return line;
}

test {
    _ = @import("chat_storage_tests.zig");
}
