const std = @import("std");
const testing = std.testing;
const store = @import("store");
const Launcher = @import("launcher").Launcher;
const outcomes_peer = @import("chat_outcomes.zig");
const http = @import("zig_kit_http");
const io = testing.io;
const a = testing.allocator;
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR42" ++
    "mP4z8AAAAMBAQD3A0FDAAAAAElFTkSuQmCC";

test "native search and image continuation use saved models, commit media, and restore citations" {
    try http.init();
    defer http.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const root = try std.fmt.allocPrint(a, "{s}\\features", .{path[0..len]});
    defer a.free(root);
    var data = try store.Data.openPath(io, a, root);
    defer data.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer l.deinit();
    try configure(&l, &data, &listener, true);
    const cat = data.models();
    const s = &l.chat_state;
    const st: store.chat_storage.Store = .{ .db = &data.chat_db };
    var single: Scenario = .{ .kind = .single };
    var fixture = try io.concurrent(serve, .{ &listener, &single });
    errdefer fixture.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("Chat features fixture: {s}\n", .{@errorName(err)});
    };
    s.view.draft.set("Draw a red dot");
    s.pending = .send;
    l.applyPendingModelAction();
    try finishChat(&l);
    try testing.expectEqual(@as(usize, 1), s.snapshot.entries.len);
    const entry = s.snapshot.entries[0];
    try testing.expectEqual(.completed, entry.status);
    try testing.expectEqualStrings("Done", entry.output);
    try testing.expectEqualStrings("brief.txt", entry.attachments[0].name);
    try testing.expectEqualStrings("https://example.com/source", entry.sources[0].url);
    try testing.expectEqual(@as(usize, 1), entry.generated.len);
    try testing.expectEqual(@as(?u64, 10), s.snapshot.conversation_tokens);
    try testing.expectEqual(@as(usize, 3), entry.rounds.len);
    try testing.expectEqual(@as(?u64, 2), entry.rounds[0].usage.input);
    try testing.expectEqualStrings("call_1", entry.rounds[1].image.?.id);
    try testing.expectEqualStrings("A red dot", entry.rounds[1].image.?.prompt);
    try testing.expectEqual(.saved, entry.rounds[1].image.?.outcome.?);
    try testing.expectEqual(@as(?u64, 5), entry.rounds[1].usage.input);
    try testing.expectEqual(@as(?u64, 4), entry.rounds[2].usage.input);
    s.pending = .{ .load_thumbnail = .{ .attempt = entry.id, .id = entry.generated[0] } };
    l.applyPendingModelAction();
    for (0..300) |_| {
        l.applyPendingModelAction();
        if (s.thumbnails.task == null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    var projected: [@TypeOf(s.thumbnails).capacity]@import("zig_kit_ai_ui").Thumbnail = undefined;
    const images = s.thumbnails.project(&projected);
    try testing.expectEqual(@as(usize, 1), images.len);
    try testing.expectEqual(entry.generated[0], images[0].id);
    try testing.expectEqual(@as(u32, 1), images[0].pixels.?.width);
    try testing.expect(s.preview == null);
    s.pending = .{ .preview_media = .{ .generated = .{ .attempt = entry.id, .id = entry.generated[0] } } };
    l.applyPendingModelAction();
    for (0..300) |_| {
        l.applyPendingModelAction();
        if (s.media_job == null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(@as(u32, 1), s.preview.?.value.source().pixels.width);
    try single.finish(&fixture);
    s.pending = .close_preview;
    l.applyPendingModelAction();
    var outcomes = try io.concurrent(outcomes_peer.serveImageOutcomes, .{&listener});
    errdefer outcomes.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("Image fixture: {s}\n", .{@errorName(err)});
    };
    for ([_][]const u8{ "没有调用生图工具", "没有得到可保存的图片" }, 1..) |notice, i| {
        s.view.draft.set("Draw using the image tool");
        s.pending = .send;
        l.applyPendingModelAction();
        try finishChat(&l);
        try testing.expect(std.mem.indexOf(u8, s.notice, notice) != null);
        try testing.expectEqualStrings("Text only", s.snapshot.entries[i].output);
        try testing.expectEqual(@as(usize, 0), s.snapshot.entries[i].generated.len);
        const rounds = s.snapshot.entries[i].rounds;
        if (i == 1) {
            try testing.expectEqual(@as(usize, 1), rounds.len);
            try testing.expect(rounds[0].image == null);
        } else {
            try testing.expectEqual(@as(usize, 3), rounds.len);
            try testing.expectEqual(.request_failed, rounds[1].image.?.outcome.?);
            try testing.expect(rounds[1].usage.input == null);
        }
    }
    try outcomes.await(io);

    // A short prompt can exceed the input budget when selected history contains long code.
    const conversation = s.selected.?;
    const long_answer = try a.alloc(u8, 8_000);
    defer a.free(long_answer);
    @memset(long_answer, 'x');
    const prior = try st.begin(conversation, null, "Draw an SVG", .{ .model = s.snapshot.choice.?.model });
    try st.finish(conversation, prior, .completed, long_answer, .{});
    s.pending = .{ .select = conversation };
    l.applyPendingModelAction();
    const draft = "画一幅夏日插画";
    s.view.draft.set(draft);
    s.pending = .send;
    l.applyPendingModelAction();
    try testing.expect(s.job == null and s.run == null and s.trace == null);
    try testing.expectEqual(@as(i64, 4), try data.chat_db.scalarInt("SELECT count(*) FROM attempts"));
    try testing.expectEqualStrings(draft, s.view.draft.text());
    try testing.expect(std.mem.indexOf(u8, s.notice, "超过模型输入预算") != null);

    s.pending = .{ .refresh_models = false };
    l.applyPendingModelAction();
    try testing.expect(s.model_refresh.snapshot == null);
    var discovery = try io.concurrent(serveCatalog, .{ &listener, true });
    errdefer discovery.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("Catalog fixture: {s}\n", .{@errorName(err)});
    };
    s.pending = .{ .refresh_models = true };
    l.applyPendingModelAction();
    for (0..500) |_| {
        l.applyPendingModelAction();
        if (s.model_refresh.snapshot == null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(s.model_refresh.snapshot == null and s.model_catalog_changed);
    try discovery.await(io);
    var saved = try cat.read(a);
    defer saved.deinit();
    var existing: ?store.model_catalog.Model = null;
    var added = false;
    for (saved.models) |m| {
        if (std.mem.eql(u8, m.model_id, "chat")) existing = m;
        if (std.mem.eql(u8, m.model_id, "gpt-fixture-new")) added = !m.manual;
    }
    try testing.expect(added and existing.?.manual);
    try testing.expectEqualStrings(
        "{\"schema\":2,\"supports_streaming\":false}",
        existing.?.settings_json,
    );

    var failure = try io.concurrent(serveCatalog, .{ &listener, false });
    errdefer failure.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("Catalog fixture: {s}\n", .{@errorName(err)});
    };
    s.pending = .{ .refresh_models = true };
    l.applyPendingModelAction();
    for (0..500) |_| {
        l.applyPendingModelAction();
        if (s.model_refresh.snapshot == null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(s.model_refresh.snapshot == null);
    try testing.expect(s.model_refresh.trace != null);
    try testing.expectEqual(@as(?@TypeOf(s.model_refresh.code.?), .http_status), s.model_refresh.code);
    try failure.await(io);
    var preserved = try cat.read(a);
    defer preserved.deinit();
    try testing.expectEqual(saved.models.len, preserved.models.len);
    for (saved.models, preserved.models) |before, after| {
        try testing.expectEqualStrings(before.model_id, after.model_id);
        try testing.expectEqualStrings(before.settings_json, after.settings_json);
    }
}

fn configure(l: *Launcher, data: *store.Data, listener: *std.Io.net.Server, enable_image: bool) !void {
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    defer a.free(url);
    const cat = data.models();
    const provider = "preset-qiniu";
    const route = "preset-qiniu-main";
    try cat.apply(a, .{ .toggle = .{ .ref = .{ .kind = .provider, .id = provider }, .enabled = true } });
    try cat.apply(a, .{ .endpoint = .{ .id = route, .provider_id = provider, .name = "Fixture", .base_url = url, .protocol = .openai_responses } });
    try cat.apply(a, .{ .model = .{ .existing = false, .endpoint_id = route, .model_id = "chat", .settings_json = "{\"schema\":2,\"supports_streaming\":false}" } });
    try cat.apply(a, .{ .model = .{ .existing = false, .endpoint_id = route, .model_id = "painter", .settings_json = "{\"schema\":2,\"model_type\":\"image\"}" } });
    const s = &l.chat_state;
    s.available = true;
    s.refresh(data, a, 0);
    try testing.expectEqual(@as(usize, 1), s.snapshot.image_models.len);
    s.pending = .{ .choose = .{ .model = s.snapshot.models[0].key } };
    l.applyPendingModelAction();
    s.pending = .{ .set_web = true };
    l.applyPendingModelAction();
    if (enable_image) {
        s.pending = .{ .set_image = s.snapshot.image_models[0].key };
        l.applyPendingModelAction();
    }
    const st: store.chat_storage.Store = .{ .db = &data.chat_db };
    _ = try st.extrasStore().addDraft(s.selected.?, "brief.txt", "text/plain", "fixture attachment");
}

const Case = enum { single, twice, repeated, unknown_tool, disabled, save_failure, cancel };

const Scenario = struct {
    kind: Case,
    requests: usize = 0,
    in_flight: std.atomic.Value(bool) = .init(false),

    fn count(self: *const Scenario) usize {
        return switch (self.kind) {
            .twice => 5,
            .single, .repeated => 3,
            .unknown_tool, .disabled => 1,
            .save_failure, .cancel => 2,
        };
    }

    fn finish(self: *const Scenario, fixture: anytype) !void {
        // The worker has terminated. Interrupt accept even if it sent too few requests.
        fixture.cancel(io) catch |err| if (err != error.Canceled) return err;
        try testing.expectEqual(self.count(), self.requests);
    }
};

test "two consecutive image calls save both images and replay both results before final text" {
    try imageCase(.twice);
}

test "a repeated call ID on a later chat turn cannot start another image request" {
    try imageCase(.repeated);
}

test "an unadvertised function cannot invoke the image worker" {
    try imageCase(.unknown_tool);
}

test "generate_image is unauthorized without image opt-in" {
    try imageCase(.disabled);
}

test "SQLite image insert failure stops before a success continuation" {
    try imageCase(.save_failure);
}

test "stop cancels an in-flight image request without continuing chat" {
    try imageCase(.cancel);
}

fn imageCase(kind: Case) !void {
    try http.init();
    defer http.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const root = try std.fmt.allocPrint(a, "{s}\\features", .{path[0..len]});
    defer a.free(root);
    var scenario: Scenario = .{ .kind = kind };
    {
        var data = try store.Data.openPath(io, a, root);
        defer data.deinit();
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
        defer l.deinit();
        try configure(&l, &data, &listener, kind != .disabled);
        if (kind == .save_failure) try data.chat_db.exec(
            "CREATE TEMP TRIGGER reject_image BEFORE INSERT ON generated_images " ++
                "BEGIN SELECT RAISE(ABORT, 'fixture image write failure'); END;",
        );
        var fixture = try io.concurrent(serve, .{ &listener, &scenario });
        errdefer fixture.cancel(io) catch |err| {
            if (err != error.Canceled) std.debug.print("Image fixture: {s}\n", .{@errorName(err)});
        };
        const s = &l.chat_state;
        s.view.draft.set("Draw two dots");
        s.pending = .send;
        l.applyPendingModelAction();
        if (kind == .cancel) {
            for (0..500) |_| {
                l.applyPendingModelAction();
                if (scenario.in_flight.load(.acquire)) break;
                if (s.job == null) return error.ImageRequestNotStarted;
                try io.sleep(.fromMilliseconds(10), .awake);
            } else return error.ImageRequestNotStarted;
            s.pending = .stop;
            l.applyPendingModelAction();
        }
        try finishChat(&l);
        try scenario.finish(&fixture);
    }

    var reopened = try store.Data.openPath(io, a, root);
    defer reopened.deinit();
    var restored: Launcher = .{ .model_host = .{ .data = &reopened, .allocator = a } };
    defer restored.deinit();
    restored.chat_state.available = true;
    restored.chat_state.refresh(&reopened, a, 0);
    const snap = &restored.chat_state.snapshot;
    try testing.expectEqual(1, snap.entries.len);
    const entry = snap.entries[0];
    const status: @TypeOf(entry.status) = switch (kind) {
        .twice => .completed,
        .cancel => .cancelled,
        else => .failed,
    };
    try testing.expectEqual(status, entry.status);
    try testing.expectEqualStrings("Draw two dots", entry.input);
    try testing.expectEqualStrings(if (kind == .twice) "Done" else "", entry.output);
    try testing.expectEqual(1, entry.attachments.len);
    try testing.expectEqualStrings("brief.txt", entry.attachments[0].name);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const st: store.chat_storage.Store = .{ .db = &reopened.chat_db };
    const extras = st.extrasStore();
    const files = try extras.attachments(arena.allocator(), .turn, entry.turn);
    try testing.expectEqual(1, files.len);
    try testing.expectEqualStrings("fixture attachment", files[0].bytes);
    try testing.expectEqual(@as(usize, if (kind == .twice) 1 else 0), entry.sources.len);
    if (kind == .twice) {
        try testing.expectEqualStrings("https://example.com/source", entry.sources[0].url);
        try testing.expectEqualStrings("Source", entry.sources[0].title);
    }
    const saved: usize = switch (kind) {
        .twice => 2,
        .repeated => 1,
        else => 0,
    };
    try testing.expectEqual(saved, entry.generated.len);
    for (entry.generated, 0..) |id, i| {
        if (i != 0) try testing.expect(id != entry.generated[i - 1]);
        const image = try extras.image(arena.allocator(), entry.id, id);
        try testing.expectEqualStrings("image/png", image.mime);
        try testing.expectEqual(png.len, std.base64.standard.Encoder.calcSize(image.bytes.len));
        var encoded: [png.len]u8 = undefined;
        try testing.expectEqualStrings(png, std.base64.standard.Encoder.encode(&encoded, image.bytes));
    }
    try testing.expectEqual(scenario.count(), entry.rounds.len);
    for (entry.rounds, 0..) |round, i| {
        if (i % 2 == 0) {
            try testing.expect(round.image == null);
            if (kind == .unknown_tool or kind == .disabled) {
                try testing.expect(round.usage.input == null and round.usage.output == null);
                continue;
            }
            try testing.expectEqual(@as(?u64, if (i == 0) 2 else if (i == 2) 6 else 4), round.usage.input);
            try testing.expectEqual(@as(?u64, if (i == 0) 1 else if (i == 2) 2 else 3), round.usage.output);
        } else {
            const call = round.image orelse return error.MissingImageRound;
            try testing.expectEqualStrings(if (i == 1) "call_1" else "call_2", call.id);
            try testing.expectEqualStrings(if (i == 1) "A red dot" else "A blue dot", call.prompt);
            try testing.expectEqualStrings("1024x1024", call.size);
            const outcome = call.outcome orelse return error.MissingImageOutcome;
            switch (kind) {
                .cancel => try testing.expectEqual(.cancelled, outcome),
                .save_failure => try testing.expectEqual(.save_failed, outcome),
                else => try testing.expectEqual(.saved, outcome),
            }
            try testing.expectEqual(@as(?u64, if (kind == .cancel) null else if (i == 1) 5 else 7), round.usage.input);
            try testing.expect(round.usage.output == null);
        }
    }
    const tokens: ?u64 = switch (kind) {
        .twice => 18,
        .repeated => 11,
        .save_failure, .cancel => 3,
        else => null,
    };
    try testing.expectEqual(tokens, snap.conversation_tokens);
}

fn finishChat(l: *Launcher) !void {
    for (0..500) |_| {
        l.applyPendingModelAction();
        if (l.chat_state.job == null and l.chat_state.run == null) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ChatDidNotFinish;
}

fn serve(listener: *std.Io.net.Server, scenario: *Scenario) !void {
    const kind = scenario.kind;
    while (true) {
        const conn = try listener.accept(io);
        defer conn.close(io);
        const step = scenario.requests;
        scenario.requests += 1;
        if (step >= scenario.count()) return error.UnexpectedContinuation;
        var buffer: [16384]u8 = undefined;
        var reader = conn.reader(io, &buffer);
        const r = &reader.interface;
        try testing.expectEqualStrings(if (step % 2 == 1) "POST /v1/images/generations HTTP/1.1\r\n" else "POST /v1/responses HTTP/1.1\r\n", try r.takeDelimiterInclusive('\n'));
        var n: usize = 0;
        while (true) {
            const header = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "Content-Length: "))
                n = try std.fmt.parseInt(usize, header[16..], 10);
        }
        const document = try std.json.parseFromSlice(std.json.Value, a, try r.take(n), .{});
        defer document.deinit();
        const body = document.value.object;
        if (step % 2 == 1) {
            try testing.expectEqualStrings("painter", body.get("model").?.string);
            try testing.expectEqualStrings(if (step == 1) "A red dot" else "A blue dot", body.get("prompt").?.string);
            try testing.expectEqualStrings("1024x1024", body.get("size").?.string);
            if (kind == .cancel) {
                // Hold the socket open until the application has observed cancellation.
                scenario.in_flight.store(true, .release);
                try io.sleep(.fromSeconds(15), .awake);
                return error.ImageNotCancelled;
            }
        } else {
            try testing.expectEqualStrings("chat", body.get("model").?.string);
            const input = body.get("input").?.array.items;
            try testing.expectEqual(step + 1, input.len);
            try testing.expect(std.mem.indexOf(u8, input[0].object.get("content").?.string, "fixture attachment") != null);
            const tools = (body.get("tools") orelse return error.MissingTools).array.items;
            if (step == 4 or kind == .disabled) {
                try testing.expectEqual(1, tools.len);
                try testing.expectEqualStrings("web_search", tools[0].object.get("type").?.string);
            } else try outcomes_peer.expectTools(tools);
            for (0..step / 2) |i| {
                const id = if (i == 0) "call_1" else "call_2";
                const call = input[1 + 2 * i].object;
                const result = input[2 + 2 * i].object;
                try testing.expectEqualStrings("function_call", call.get("type").?.string);
                try testing.expectEqualStrings("generate_image", call.get("name").?.string);
                try testing.expectEqualStrings(id, call.get("call_id").?.string);
                const args = try std.json.parseFromSlice(std.json.Value, a, call.get("arguments").?.string, .{});
                defer args.deinit();
                try testing.expectEqualStrings(if (i == 0) "A red dot" else "A blue dot", args.value.object.get("prompt").?.string);
                try testing.expectEqualStrings("function_call_output", result.get("type").?.string);
                try testing.expectEqualStrings(id, result.get("call_id").?.string);
                try testing.expectEqualStrings("Image generated and saved.", result.get("output").?.string);
            }
        }
        const json: []const u8 = switch (step) {
            0 => if (kind == .unknown_tool)
                callReply("call_1", "other_tool", "A red dot", "2", "1")
            else
                callReply("call_1", "generate_image", "A red dot", "2", "1"),
            1 => "{\"data\":[{\"b64_json\":\"" ++ png ++ "\"}],\"usage\":{\"input_tokens\":5}}",
            2 => switch (kind) {
                .repeated => callReply("call_1", "generate_image", "A blue dot", "6", "2"),
                .twice => callReply("call_2", "generate_image", "A blue dot", "6", "2"),
                else => final_reply,
            },
            3 => "{\"data\":[{\"b64_json\":\"" ++ png ++ "\"}],\"usage\":{\"input_tokens\":7}}",
            else => final_reply,
        };
        var output: [4096]u8 = undefined;
        var writer = conn.writer(io, &output);
        try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ json.len, json });
        try writer.interface.flush();
    }
}

const final_reply = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done\",\"annotations\":[{\"type\":\"url_citation\",\"url\":\"https://example.com/source\",\"title\":\"Source\"}]}]}],\"usage\":{\"input_tokens\":4,\"output_tokens\":3}}";

fn callReply(comptime id: []const u8, comptime name: []const u8, comptime prompt: []const u8, comptime input: []const u8, comptime output: []const u8) []const u8 {
    return "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"" ++ id ++ "\",\"name\":\"" ++ name ++
        "\",\"arguments\":\"{\\\"prompt\\\":\\\"" ++ prompt ++ "\\\"}\"}],\"usage\":{\"input_tokens\":" ++ input ++ ",\"output_tokens\":" ++ output ++ "}}";
}

fn serveCatalog(listener: *std.Io.net.Server, success: bool) !void {
    const conn = try listener.accept(io);
    defer conn.close(io);
    var input: [4096]u8 = undefined;
    var reader = conn.reader(io, &input);
    try testing.expectEqualStrings(
        "GET /v1/models HTTP/1.1\r\n",
        try reader.interface.takeDelimiterInclusive('\n'),
    );
    while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
    const json = if (success) "{\"data\":[{\"id\":\"chat\"},{\"id\":\"gpt-fixture-new\"}]}" else "{}";
    var output: [4096]u8 = undefined;
    var writer = conn.writer(io, &output);
    const status = if (success) "200 OK" else "503 Service Unavailable";
    try writer.interface.print("HTTP/1.1 {s}\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, json.len, json });
    try writer.interface.flush();
}
