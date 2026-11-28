const std = @import("std");
const storage = @import("chat_storage.zig");
const testing = std.testing;

fn pathFor(dir: std.Io.Dir, buffer: []u8) ![:0]const u8 {
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &root);
    return std.mem.printSentinel(buffer, "{s}\\{s}", .{ root[0..len], storage.filename }, 0);
}

test "chat commits before dispatch and recovers only abandoned attempts" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try pathFor(tmp.dir, &buffer);
    const choice: storage.Choice = .{ .model = "synthetic/model", .effort = "high" };
    const conversation, const abandoned = ids: {
        var db = try storage.open(testing.io, path);
        defer db.deinit();
        const s: storage.Store = .{ .db = &db };
        const id = try s.create(null);
        try testing.expectEqual(@as(?storage.Choice, null), try s.defaultChoice(a));
        try s.saveDefault(choice);
        try s.saveChoice(id, choice);
        try s.saveDraft(id, " 一次提问\n后续内容 ");
        try testing.expectError(error.InvalidInput, s.begin(id, null, " \t\n", choice));
        try db.exec("CREATE TEMP TRIGGER deny_request BEFORE INSERT ON usage_requests " ++
            "BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try testing.expectError(error.WriteFailed, s.begin(id, null, "lost?", choice));
        try testing.expectEqual(@as(usize, 0), (try s.entries(a, id)).len);
        try testing.expectEqual(@as(usize, 0), (try s.recents(a)).len);
        const saved = (try s.conversations(a))[0];
        try testing.expectEqualStrings("新对话", saved.title);
        try testing.expectEqualStrings(" 一次提问\n后续内容 ", saved.draft);
        try db.exec("DROP TRIGGER deny_request");
        const current = try s.begin(id, null, saved.draft, choice);
        try testing.expectEqualStrings("一次提问", (try s.conversations(a))[0].title);
        try testing.expectEqualStrings("", (try s.conversations(a))[0].draft);
        try testing.expectError(error.Conflict, s.begin(id, null, "second active", choice));
        try testing.expectError(error.Conflict, s.delete(id));
        try s.saveDraft(id, "keep my unrelated draft");
        try db.exec("CREATE TEMP TRIGGER deny_usage BEFORE UPDATE ON usage_requests " ++
            "BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try testing.expectError(error.WriteFailed, s.finish(id, current, .completed, "answer", .{
            .input = 0,
            .output = std.math.maxInt(u64),
        }));
        try testing.expectEqual(.running, (try s.entries(a, id))[0].status);
        try testing.expectEqualStrings("", (try s.entries(a, id))[0].output);
        try db.exec("DROP TRIGGER deny_usage");
        try s.finish(id, current, .completed, "answer", .{
            .input = 0,
            .output = std.math.maxInt(u64),
        });
        try testing.expectError(error.Conflict, s.finish(id, current, .failed, "late", .{}));
        const pending = try s.begin(id, current, "ignored in retry", .{ .model = choice.model });
        try testing.expectEqualStrings(saved.draft, (try s.entries(a, id))[1].input);
        try testing.expectEqualStrings("keep my unrelated draft", (try s.conversations(a))[0].draft);
        try db.exec("UPDATE attempts SET output='partial' WHERE status='running'");
        break :ids .{ id, pending };
    };
    var db = try storage.open(testing.io, path);
    defer db.deinit();
    const s: storage.Store = .{ .db = &db };
    const history = try s.entries(a, conversation);
    try testing.expectEqual(@as(usize, 2), history.len);
    try testing.expect(history[0].chosen);
    try testing.expectEqualStrings("answer", history[0].output);
    try testing.expectEqual(abandoned, history[1].id);
    try testing.expectEqual(.interrupted, history[1].status);
    try testing.expect(!history[1].chosen);
    try testing.expectEqualStrings("high", (try s.defaultChoice(a)).?.effort.?);
    try testing.expectEqualStrings(choice.model, (try s.conversations(a))[0].choice.?.model);
    try testing.expectEqualStrings("partial", history[1].output);
    const recent = try s.recents(a);
    try testing.expectEqual(@as(usize, 2), recent.len);
    try testing.expectEqual(@as(?[]const u8, null), recent[0].effort);
    try testing.expectEqualStrings("high", recent[1].effort.?);
    try s.saveChoice(conversation, null);
    try testing.expectEqual(@as(?storage.Choice, null), (try s.conversations(a))[0].choice);
    try s.delete(conversation);
    try testing.expectEqual(@as(usize, 0), (try s.entries(a, conversation)).len);
    try testing.expectEqual(@as(i64, 2), try db.scalarInt("SELECT count(*) FROM usage_requests"));
    var token_bytes: [24]u8 = undefined;
    try testing.expectEqualStrings("18446744073709551615", (try db.readText(
        "SELECT output_tokens FROM usage_requests WHERE input_tokens='0'",
        &token_bytes,
    )).?);
}

test "chat candidate ownership, optimistic edits, retry lineage and branch isolation" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try pathFor(tmp.dir, &buffer);
    var db = try storage.open(testing.io, path);
    defer db.deinit();
    const s: storage.Store = .{ .db = &db };
    const choice: storage.Choice = .{ .model = "synthetic/model" };
    const original = try s.create(null);
    const foreign = try s.create(null);
    const first = try s.begin(original, null, "first question", choice);
    try testing.expectError(error.Conflict, s.editAnswer(original, first, "", "edit running"));
    try testing.expectError(error.NotFound, s.finish(foreign, first, .completed, "wrong", .{}));
    try s.finish(original, first, .completed, "first answer", .{});
    const retry = try s.begin(original, first, "", choice);
    try s.finish(original, retry, .completed, "second answer", .{});
    try testing.expectError(error.Conflict, s.deleteAnswer(original, retry));
    try s.useAnswer(original, first);
    try testing.expectError(error.NotFound, s.useAnswer(foreign, first));
    try testing.expectError(error.NotFound, s.deleteAnswer(foreign, retry));
    try testing.expectError(error.NotFound, s.editAnswer(foreign, retry, "second answer", "wrong"));
    try testing.expectError(error.NotFound, s.branch(foreign, first));
    try testing.expectError(error.NotFound, s.begin(foreign, first, "", choice));
    try testing.expectError(error.Conflict, s.editAnswer(original, retry, "old", "revised"));
    try s.editAnswer(original, retry, "second answer", "revised");
    try s.useAnswer(original, retry);
    try testing.expectError(error.Conflict, s.deleteAnswer(original, first)); // retry parent
    try s.useAnswer(original, first);
    const last = try s.begin(original, null, "later question", choice);
    try s.finish(original, last, .timeout, "partial", .{});
    try testing.expectError(error.Conflict, s.useAnswer(original, last));
    try testing.expectError(error.Conflict, s.begin(original, retry, "", choice));
    const copied = try s.branch(original, retry);
    const branch = try s.entries(a, copied);
    try testing.expectEqual(@as(usize, 1), branch.len);
    try testing.expect(branch[0].id != retry and branch[0].chosen);
    try testing.expectEqualStrings("first question", branch[0].input);
    try testing.expectEqualStrings("revised", branch[0].output);
    const suffix = try s.branch(original, last);
    const longer = try s.entries(a, suffix);
    try testing.expectEqual(@as(usize, 3), longer.len);
    try testing.expect(longer[0].chosen and !longer[1].chosen and !longer[2].chosen);
    try s.deleteAnswer(original, retry);
    try testing.expectEqualStrings("revised", (try s.entries(a, copied))[0].output);
    try testing.expectEqual(@as(usize, 1), (try s.recents(a)).len);
    try testing.expectEqual(@as(i64, 3), try db.scalarInt("SELECT count(*) FROM usage_requests"));
    for (0..14) |n| {
        var model_bytes: [16]u8 = undefined;
        const model = try std.mem.print(&model_bytes, "synthetic/{d}", .{n});
        const id = try s.begin(foreign, null, "recent", .{ .model = model });
        try s.finish(foreign, id, .cancelled, "", .{});
    }
    const recent = try s.recents(a);
    try testing.expectEqual(@as(usize, 12), recent.len);
    try testing.expectEqualStrings("synthetic/13", recent[0].model);
    try testing.expectEqualStrings("synthetic/2", recent[11].model);
}

test "chat refuses non-product or modified schema before recovering live rows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const sqlite = @import("zig_kit_support").sqlite;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try pathFor(tmp.dir, &buffer);
    {
        var db = try storage.open(testing.io, path);
        defer db.deinit();
        const s: storage.Store = .{ .db = &db };
        const conversation = try s.create(null);
        _ = try s.begin(conversation, null, "pending", .{ .model = "synthetic" });
        try db.exec("DROP INDEX chosen_per_turn");
    }
    try testing.expectError(error.StoreSchemaInvalid, storage.open(testing.io, path));
    var db = try sqlite.Database.open(testing.io, path, .{
        .application_id = storage.application_id,
        .initial = "",
    });
    defer db.deinit();
    try testing.expectEqual(@as(i64, 1), try db.scalarInt(
        "SELECT count(*) FROM attempts WHERE status='running'",
    ));
    try db.exec("PRAGMA application_id = 1");
    try testing.expectError(error.StoreIdentityMismatch, storage.open(testing.io, path));
}

test "chat add-ons migrate legacy rows without reinterpreting text or usage" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const sqlite = @import("zig_kit_support").sqlite;
    const schema = @import("chat_schema.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try pathFor(tmp.dir, &buffer);
    {
        var db = try sqlite.Database.open(testing.io, path, .{
            .application_id = storage.application_id,
            .initial = schema.initial,
        });
        defer db.deinit();
        try db.exec(
            "INSERT INTO conversations(id,title,draft) VALUES(7,'legacy title','legacy draft');" ++
                "INSERT INTO turns(id,conversation_id,position,input) VALUES(9,7,0,'legacy prompt');" ++
                "INSERT INTO attempts(id,turn_id,position,model,status,output,chosen) " ++
                "VALUES(11,9,0,'legacy model','completed','legacy answer',1);" ++
                "INSERT INTO usage_requests VALUES(11,10,'legacy model',NULL,'3','5');",
        );
        // A partial/mismatched add-on layout cannot be adopted.
        try db.exec("CREATE TABLE composer_options(conversation_id INTEGER PRIMARY KEY)");
        try testing.expectError(error.StoreSchemaInvalid, storage.open(testing.io, path));
        try db.exec("DROP TABLE composer_options");
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..3) |pass| {
        var db = try storage.open(testing.io, path);
        defer db.deinit();
        const s: storage.Store = .{ .db = &db };
        const x = s.extrasStore();
        try testing.expectEqualStrings("legacy draft", (try s.conversations(a))[0].draft);
        try testing.expectEqualStrings("legacy answer", (try s.entries(a, 7))[0].output);
        try testing.expectEqual(@as(?u64, 8), try s.conversationTokens(7));
        try testing.expectEqual(storage.extras.Composer{}, try x.composer(a, 7));
        try testing.expect(!try x.webSearch(11));
        try testing.expectEqual(@as(usize, 0), (try x.attachments(a, .turn, 9)).len);
        try testing.expectEqual(@as(usize, 0), (try x.sources(a, 11)).len);
        try testing.expectEqual(@as(usize, 0), (try x.images(a, 11)).len);
        try testing.expectEqual(@as(usize, 0), (try storage.activity.read(&db, a, 11)).len);
        // Exercise both previous complete schemas, including the most recent release.
        if (pass < 2) try db.exec("DROP TABLE attempt_rounds");
        if (pass == 0) try db.exec("DROP TABLE chat_selection");
        if (pass == 1) try x.selectConversation(7);
        if (pass == 2) try testing.expectEqual(@as(?i64, 7), try x.selectedConversation());
    }
}

test "chat add-ons snapshot, roll back, branch and cascade independently" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try pathFor(tmp.dir, &buffer);
    const choice: storage.Choice = .{ .model = "synthetic" };
    const media = "\x00\xff\x00\x01";
    const sources: [2]storage.extras.Source = .{
        .{ .url = "https://example.invalid/first", .title = "First" },
        .{ .url = "https://example.invalid/second", .title = "" },
    };
    const original, const branch = created: {
        var db = try storage.open(testing.io, path);
        defer db.deinit();
        const s: storage.Store = .{ .db = &db };
        const x = s.extrasStore();
        const id = try s.create(null);
        const foreign = try s.create(null);
        try testing.expect((try x.toolbar(a)) == null);
        try x.saveToolbar("");
        try testing.expectEqualStrings("", (try x.toolbar(a)).?);
        try x.saveToolbar("images\x00search\x00files");
        try x.saveWebSearch(id, true);
        try x.saveImageModel(id, "image-model");
        try testing.expect(!(try x.composer(a, foreign)).web_search);
        try testing.expectError(error.NotFound, x.saveWebSearch(-1, true));

        const draft = try x.addDraft(id, "local.png", "image/png", media);
        _ = try x.addDraft(id, "notes.txt", "text/plain", "notes");
        try testing.expectError(error.NotFound, x.removeDraft(foreign, draft));
        try db.exec("CREATE TEMP TRIGGER deny_request BEFORE INSERT ON usage_requests " ++
            "BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try testing.expectError(error.WriteFailed, s.beginWith(id, null, "", choice, true));
        try testing.expectEqual(draft, (try x.attachments(a, .draft, id))[0].id);
        try testing.expectEqual(@as(i64, 0), try db.scalarInt("SELECT count(*) FROM turn_attachments"));
        try db.exec("DROP TRIGGER deny_request");
        const first = try s.beginWith(id, null, "", choice, true);
        try testing.expect(try x.webSearch(first));
        try testing.expectEqual(@as(usize, 0), (try x.attachments(a, .draft, id)).len);
        const entries = try s.entries(a, id);
        const files = try x.attachments(a, .turn, entries[0].turn);
        try testing.expectEqual(@as(usize, 2), files.len);
        try testing.expectEqualStrings(media, files[0].bytes);
        try testing.expectEqualStrings("notes.txt", files[1].name);
        try x.saveWebSearch(id, false);
        try testing.expect(try x.webSearch(first));

        const rounds: []const @import("zig_kit_ai").Activity.Round = &.{
            .{ .usage = .{ .input = std.math.maxInt(u64), .output = 0 } },
            .{ .image = .{ .id = "call_1", .prompt = "红点", .size = "1024x1536", .outcome = .saved } },
        };
        try db.exec("CREATE TEMP TRIGGER deny_source BEFORE INSERT ON attempt_sources " ++
            "WHEN NEW.position=1 BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try testing.expectError(
            error.WriteFailed,
            s.finishWith(id, first, .completed, "ok", .{}, &sources, rounds),
        );
        try testing.expectEqual(.running, (try s.entries(a, id))[0].status);
        try testing.expectEqual(@as(usize, 0), (try x.sources(a, first)).len);
        try db.exec("DROP TRIGGER deny_source");
        try db.exec("CREATE TEMP TRIGGER deny_round BEFORE INSERT ON attempt_rounds " ++
            "WHEN NEW.position=1 BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try testing.expectError(error.WriteFailed, s.finishWith(id, first, .completed, "ok", .{}, &sources, rounds));
        try testing.expectEqual(.running, (try s.entries(a, id))[0].status);
        try testing.expectEqual(@as(usize, 0), (try storage.activity.read(&db, a, first)).len);
        try testing.expectEqual(@as(usize, 0), (try x.sources(a, first)).len);
        try db.exec("DROP TRIGGER deny_round");
        try s.finishWith(id, first, .completed, "ok", .{}, &sources, rounds);
        const image = try x.addImage(first, "image/png", media);

        const next_draft = try x.addDraft(id, "later.txt", "text/plain", "later");
        const retry = try s.beginWith(id, first, "ignored", choice, false);
        try testing.expect(!try x.webSearch(retry));
        try testing.expectEqual(next_draft, (try x.attachments(a, .draft, id))[0].id);
        try testing.expectEqual(entries[0].turn, (try s.entries(a, id))[1].turn);
        try s.finish(id, retry, .completed, "retry", .{});
        _ = try x.addImage(retry, "image/png", "excluded");
        try db.exec("CREATE TEMP TRIGGER deny_image_copy BEFORE INSERT ON generated_images " ++
            "BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try testing.expectError(error.WriteFailed, s.branch(id, first));
        try testing.expectEqual(@as(usize, 2), (try s.conversations(a)).len);
        try db.exec("DROP TRIGGER deny_image_copy");
        const copied = try s.branch(id, first);
        const copied_entries = try s.entries(a, copied);
        try testing.expectEqual(@as(usize, 1), copied_entries.len);
        const entry = copied_entries[0];
        try testing.expect(first != entry.id and entries[0].turn != entry.turn);
        const copied_files = try x.attachments(a, .turn, entry.turn);
        try testing.expect(files[0].id != copied_files[0].id);
        try testing.expectEqualStrings(media, copied_files[0].bytes);
        const copied_images = try x.images(a, entry.id);
        try testing.expectEqual(@as(usize, 1), copied_images.len);
        try testing.expect(image != copied_images[0].id);
        try testing.expectEqualStrings(media, copied_images[0].bytes);
        try testing.expectEqual(@as(usize, 0), (try x.attachments(a, .draft, copied)).len);
        break :created .{ id, copied };
    };
    var db = try storage.open(testing.io, path);
    defer db.deinit();
    const s: storage.Store = .{ .db = &db };
    const x = s.extrasStore();
    try testing.expectEqualStrings("images\x00search\x00files", (try x.toolbar(a)).?);
    try s.delete(original);
    const composer = try x.composer(a, branch);
    try testing.expect(!composer.web_search);
    try testing.expectEqualStrings("image-model", composer.image_model.?);
    try x.saveImageModel(branch, null);
    try testing.expect((try x.composer(a, branch)).image_model == null);
    const entry = (try s.entries(a, branch))[0];
    try testing.expect(try x.webSearch(entry.id));
    const copied_sources = try x.sources(a, entry.id);
    try testing.expectEqual(@as(usize, 2), copied_sources.len);
    for (sources, copied_sources) |expected, actual| {
        try testing.expectEqualStrings(expected.url, actual.url);
        try testing.expectEqualStrings(expected.title, actual.title);
    }
    try testing.expectEqualStrings(media, (try x.images(a, entry.id))[0].bytes);
    const copied_rounds = try storage.activity.read(&db, a, entry.id);
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), copied_rounds[0].usage.input);
    try testing.expectEqual(@as(?u64, 0), copied_rounds[0].usage.output);
    try testing.expectEqualStrings("红点", copied_rounds[1].image.?.prompt);
    try testing.expectEqual(.saved, copied_rounds[1].image.?.outcome.?);
    try testing.expectEqual(@as(i64, 2), try db.scalarInt("SELECT count(*) FROM usage_requests"));
    try s.delete(branch);
    inline for (.{
        "draft_attachments", "turn_attachments", "generated_images", "composer_options",
        "attempt_options",   "attempt_sources",  "attempt_rounds",
    }) |table| {
        try testing.expectEqual(@as(i64, 0), try db.scalarInt("SELECT count(*) FROM " ++ table));
    }
}

test "chat add-ons reject oversized or excessive media without replacing saved rows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try storage.open(testing.io, try pathFor(tmp.dir, &buffer));
    defer db.deinit();
    const s: storage.Store = .{ .db = &db };
    const x = s.extrasStore();
    const id = try s.create(null);
    const full = try testing.allocator.alloc(u8, storage.extras.attachment_text_limit);
    defer testing.allocator.free(full);
    @memset(full, 'x');
    const file = try x.addDraft(id, "a.txt", "text/plain", full);
    try testing.expectError(error.InvalidInput, x.addDraft(id, "b.txt", "text/plain", "y"));
    try x.removeDraft(id, file);
    try testing.expectError(error.NotFound, x.removeDraft(id, file));
    for (0..storage.extras.attachment_count_limit) |_| {
        _ = try x.addDraft(id, "file", "image/gif", "data");
    }
    try testing.expectError(error.InvalidInput, x.addDraft(id, "file", "image/gif", "data"));
    const attempt = try s.begin(id, null, "files", .{ .model = "synthetic" });
    for (0..storage.extras.image_count_limit) |_| {
        _ = try x.addImage(attempt, "image/gif", "data");
    }
    try testing.expectError(error.InvalidInput, x.addImage(attempt, "image/gif", "data"));
    try testing.expectError(error.InvalidInput, x.addImage(attempt, "image/gif", ""));
    const too_large = try testing.allocator.alloc(u8, storage.extras.image_byte_limit + 1);
    defer testing.allocator.free(too_large);
    try testing.expectError(error.InvalidInput, x.addImage(attempt, "image/gif", too_large));
}
