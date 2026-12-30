const std = @import("std");
const testing = std.testing;
const store = @import("store");
const Launcher = @import("launcher").Launcher;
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
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    defer a.free(url);
    const cat = data.models();
    const provider = "preset-qiniu";
    const route = "preset-qiniu-main";
    try cat.apply(a, .{ .toggle = .{ .ref = .{ .kind = .provider, .id = provider }, .enabled = true } });
    try cat.apply(a, .{ .endpoint = .{ .id = route, .provider_id = provider, .name = "Fixture", .base_url = url, .protocol = .openai_responses } });
    try cat.apply(a, .{ .model = .{ .existing = false, .endpoint_id = route, .model_id = "chat", .settings_json = "{\"schema\":2,\"supports_streaming\":false}" } });
    try cat.apply(a, .{ .model = .{ .existing = false, .endpoint_id = route, .model_id = "painter", .settings_json = "{\"schema\":2,\"model_type\":\"image\"}" } });
    var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer l.deinit();
    l.chat_state.available = true;
    l.chat_state.refresh(&data, a, 0);
    const s = &l.chat_state;
    try testing.expectEqual(@as(usize, 1), s.snapshot.image_models.len);
    s.pending = .{ .choose = .{ .model = s.snapshot.models[0].key } };
    l.applyPendingModelAction();
    s.pending = .{ .set_web = true };
    l.applyPendingModelAction();
    s.pending = .{ .set_image = s.snapshot.image_models[0].key };
    l.applyPendingModelAction();
    const st: store.chat_storage.Store = .{ .db = &data.chat_db };
    _ = try st.extrasStore().addDraft(s.selected.?, "brief.txt", "text/plain", "fixture attachment");
    var fixture = try io.concurrent(serve, .{&listener});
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
    try fixture.await(io);
    s.pending = .close_preview;
    l.applyPendingModelAction();
    var outcomes = try io.concurrent(serveImageOutcomes, .{&listener});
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

fn finishChat(l: *Launcher) !void {
    for (0..500) |_| {
        l.applyPendingModelAction();
        if (l.chat_state.job == null and l.chat_state.run == null) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ChatDidNotFinish;
}

fn expectTools(tools: []const std.json.Value) !void {
    try testing.expectEqual(2, tools.len);
    var search = false;
    var image = false;
    for (tools) |item| {
        const kind = item.object.get("type").?.string;
        if (std.mem.eql(u8, kind, "web_search")) search = true;
        if (std.mem.eql(u8, kind, "function")) {
            try testing.expectEqualStrings("generate_image", item.object.get("name").?.string);
            image = true;
        }
    }
    try testing.expect(search and image);
}

fn serveImageOutcomes(listener: *std.Io.net.Server) !void {
    const text_reply = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[" ++
        "{\"type\":\"output_text\",\"text\":\"Text only\"}]}]}";
    const tool_reply = "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\"," ++
        "\"call_id\":\"failed_call\",\"name\":\"generate_image\"," ++
        "\"arguments\":\"{\\\"prompt\\\":\\\"Paint a dot\\\"}\"}]}";
    for (0..4) |step| {
        const conn = try listener.accept(io);
        defer conn.close(io);
        var buffer: [16384]u8 = undefined;
        var reader = conn.reader(io, &buffer);
        const r = &reader.interface;
        const path = if (step == 2) "/v1/images/generations" else "/v1/responses";
        var request_line: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&request_line, "POST {s} HTTP/1.1\r\n", .{path});
        try testing.expectEqualStrings(expected, try r.takeDelimiterInclusive('\n'));
        var n: usize = 0;
        while (true) {
            const header = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "Content-Length: "))
                n = try std.fmt.parseInt(usize, header[16..], 10);
        }
        const request = try r.take(n);
        if (step != 2) {
            const document = try std.json.parseFromSlice(std.json.Value, a, request, .{});
            defer document.deinit();
            try expectTools(document.value.object.get("tools").?.array.items);
            if (step == 3) {
                const input = document.value.object.get("input").?.array.items;
                const output = input[input.len - 1].object;
                try testing.expectEqualStrings("failed_call", output.get("call_id").?.string);
                try testing.expectEqualStrings(
                    "Image generation failed; do not retry this call.",
                    output.get("output").?.string,
                );
            }
        }
        var output: [4096]u8 = undefined;
        var writer = conn.writer(io, &output);
        if (step == 2) {
            try writer.interface.writeAll("HTTP/1.1 401 Unauthorized\r\n" ++
                "Content-Length: 0\r\nConnection: close\r\n\r\n");
        } else {
            const json = if (step == 1) tool_reply else text_reply;
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ json.len, json });
        }
        try writer.interface.flush();
    }
}

fn serve(listener: *std.Io.net.Server) !void {
    for (0..3) |step| {
        const conn = try listener.accept(io);
        defer conn.close(io);
        var buffer: [16384]u8 = undefined;
        var reader = conn.reader(io, &buffer);
        const r = &reader.interface;
        try testing.expectEqualStrings(if (step == 1) "POST /v1/images/generations HTTP/1.1\r\n" else "POST /v1/responses HTTP/1.1\r\n", try r.takeDelimiterInclusive('\n'));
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
        if (step == 1) {
            try testing.expectEqualStrings("painter", body.get("model").?.string);
            try testing.expectEqualStrings("A red dot", body.get("prompt").?.string);
        } else {
            const input = body.get("input").?.array.items;
            try testing.expect(std.mem.indexOf(u8, input[0].object.get("content").?.string, "fixture attachment") != null);
            try expectTools(body.get("tools").?.array.items);
            if (step == 2) {
                try testing.expectEqualStrings("call_1", input[2].object.get("call_id").?.string);
                try testing.expectEqualStrings("Image generated and saved.", input[2].object.get("output").?.string);
            }
        }
        const json = switch (step) {
            0 => "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"generate_image\",\"arguments\":\"{\\\"prompt\\\":\\\"A red dot\\\"}\"}],\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}",
            1 => "{\"data\":[{\"b64_json\":\"" ++ png ++ "\"}],\"usage\":{\"input_tokens\":5}}",
            else => "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done\",\"annotations\":[{\"type\":\"url_citation\",\"url\":\"https://example.com/source\",\"title\":\"Source\"}]}]}],\"usage\":{\"input_tokens\":4,\"output_tokens\":3}}",
        };
        var output: [4096]u8 = undefined;
        var writer = conn.writer(io, &output);
        try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ json.len, json });
        try writer.interface.flush();
    }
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
