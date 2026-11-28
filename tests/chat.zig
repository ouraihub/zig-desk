const std = @import("std");
const testing = std.testing;
const ui = @import("zig_kit_design").native.ui;
const Launcher = @import("launcher").Launcher;
const store = @import("store");
const http = @import("zig_kit_http");
const io = testing.io;
const a = testing.allocator;

fn pathFor(tmp: testing.TmpDir) ![]u8 {
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    return std.fmt.allocPrint(a, "{s}\\conversation-test", .{path[0..len]});
}

fn activate(l: *Launcher, t: *ui.Tester, label: []const u8) !void {
    try activateRole(l, t, label, .button);
}

fn activateRole(l: *Launcher, t: *ui.Tester, label: []const u8, role: ui.access.Role) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |e| {
        if (e.role != role or !std.mem.eql(u8, e.label, label)) continue;
        try testing.expect(e.enabled);
        t.click(e.rect.x + e.rect.w / 2, e.rect.y + e.rect.h / 2);
        l.applyPendingModelAction();
        t.settle(0.2);
        return;
    }
    std.debug.print("Missing chat control: {s}\n", .{label});
    return error.MissingChatControl;
}

fn snapshot(t: *ui.Tester) !void {
    try snapshotNamed(t, "ZIG_DESK_CHAT_SNAPSHOT");
}

fn snapshotNamed(t: *ui.Tester, name: [:0]const u8) !void {
    const path = std.process.Environ.getAlloc(testing.environ, a, name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return,
        else => return err,
    };
    defer a.free(path);
    const pixels = try t.render(a);
    defer pixels.deinit(a);
    try ui.png.writePng(a, io, path, pixels);
}

const Phase = enum { delta, finished };
fn pump(l: *Launcher, phase: Phase) !void {
    for (0..500) |_| {
        l.applyPendingModelAction();
        switch (phase) {
            .delta => if (l.chat_state.run) |r| {
                if (r.output.items.len != 0) return;
                if (l.chat_state.job == null) return error.ChatEndedBeforeDelta;
            } else return error.ChatDidNotStart,
            .finished => if (l.chat_state.job == null) return,
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ChatDidNotAdvance;
}

fn request(l: *Launcher, intent: @TypeOf(l.chat_state.pending.?)) void {
    l.chat_state.pending = intent;
    l.applyPendingModelAction();
}

test "rapid IME commits keep focus while a draft save is queued" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try pathFor(tmp);
    defer a.free(path);
    var data = try store.Data.openPath(io, a, path);
    defer data.deinit();
    var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer l.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, l.nativeView(), .{ .width = 900, .height = 700 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try activate(&l, &t, "对话");
    try activateRole(&l, &t, "输入消息", .text_field);

    t.textOps(&.{.{ .set_marked = .{ .text = "ni", .sel_start = 2, .sel_len = 0 } }});
    t.textOps(&.{.{ .insert = "你" }});
    t.textOps(&.{.{ .set_marked = .{ .text = "hao", .sel_start = 3, .sel_len = 0 } }});
    try testing.expectEqualStrings("你hao", l.chat_state.view.draft.text());
    l.applyPendingModelAction();
    try testing.expectEqual(@as(?i64, null), l.chat_state.selected);

    t.textOps(&.{.{ .insert = "好" }});
    t.textOps(&.{.{ .insert = "！" }});
    try testing.expectEqualStrings("你好！", l.chat_state.view.draft.text());
    l.applyPendingModelAction();
    const history: store.chat_storage.Store = .{ .db = &data.chat_db };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const rows = try history.conversations(arena.allocator());
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("你好！", rows[0].draft);
}

test "native conversation displays live text, saves independently from the network and restores history" {
    try http.init();
    defer http.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try pathFor(tmp);
    defer a.free(root);
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    defer a.free(endpoint);
    var proceed = std.atomic.Value(bool).init(false);
    var hits = std.atomic.Value(u32).init(0);
    var fixture = try io.concurrent(serve, .{ &listener, &proceed, &hits });
    errdefer fixture.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("Chat fixture: {s}\n", .{@errorName(err)});
    };
    var id: i64 = undefined;
    {
        var data = try store.Data.openPath(io, a, root);
        defer data.deinit();
        const catalog = data.models();
        const provider = "preset-qiniu";
        try catalog.apply(a, .{ .toggle = .{ .ref = .{ .kind = .provider, .id = provider }, .enabled = true } });
        var saved = try catalog.read(a);
        defer saved.deinit();
        const route = for (saved.endpoints) |row| {
            if (std.mem.eql(u8, row.provider_id, provider)) break row;
        } else return error.NoPresetRoute;
        try catalog.apply(a, .{ .endpoint = .{ .id = route.id, .provider_id = provider, .name = "本地线路", .base_url = endpoint, .protocol = .openai_chat } });
        try catalog.apply(a, .{ .toggle = .{ .ref = .{ .kind = .endpoint, .id = route.id, .parent = provider }, .enabled = true } });
        try catalog.apply(a, .{ .key = .{ .id = null, .endpoint_id = route.id, .label = "", .secret = "loopback-only" } });
        try catalog.apply(a, .{ .model = .{
            .existing = false,
            .endpoint_id = route.id,
            .model_id = "fixture-model",
            .settings_json = "{\"schema\":2,\"name\":\"回环模型\"," ++
                "\"reasoning\":{\"efforts\":[\"none\",\"minimal\",\"low\",\"medium\",\"high\"]}}",
        } });
        var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
        defer l.deinit();
        l.chat_state.available = true;
        var t: ui.Tester = undefined;
        try t.init(a, l.nativeView(), .{ .width = 900, .height = 700 });
        defer t.deinit();
        t.ctx.reduced_motion = true;
        try activate(&l, &t, "对话");
        try testing.expectEqual(@as(usize, 1), l.chat_state.snapshot.models.len);
        const item = l.chat_state.snapshot.models[0];
        try testing.expectEqualStrings(item.key, l.chat_state.snapshot.choice.?.model);
        try testing.expectEqual(null, l.chat_state.snapshot.choice.?.effort);
        try testing.expectEqual(null, l.chat_state.snapshot.default_choice);
        request(&l, .{ .choose = .{ .model = item.key, .effort = "low" } });
        id = l.chat_state.selected.?;
        l.chat_state.view.draft.set("fixture question");
        // A write rejection must not launch HTTP or clear the draft.
        try data.chat_db.exec("PRAGMA query_only=ON");
        request(&l, .send);
        try testing.expect(l.chat_state.job == null);
        try testing.expectEqualStrings("fixture question", l.chat_state.view.draft.text());
        try testing.expectEqual(@as(u32, 0), hits.load(.acquire));
        try data.chat_db.exec("PRAGMA query_only=OFF");
        t.frame();
        try activateRole(&l, &t, "输入消息", .text_field);
        try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
        l.applyPendingModelAction();
        try pump(&l, .delta);
        t.frame();
        try testing.expect(t.containsText("回环回答"));
        try data.chat_db.exec("PRAGMA query_only=ON");
        proceed.store(true, .release);
        try pump(&l, .finished);
        try testing.expect(l.chat_state.run != null);
        try data.chat_db.exec("PRAGMA query_only=OFF");
        t.frame();
        try activate(&l, &t, "重试保存");
        try testing.expect(l.chat_state.run == null);
        try testing.expectEqual(@as(u32, 1), hits.load(.acquire));
        try testing.expectEqualStrings("回环回答", l.chat_state.snapshot.entries[0].output);
        try testing.expect(l.chat_state.snapshot.entries[0].chosen);
        try testing.expectEqual(@as(?u64, 7), l.chat_state.snapshot.conversation_tokens);
        try testing.expect(t.hasText("7 tokens"));
        for ([_]f32{ 320, 375, 414, 768 }) |width| {
            t.resize(width, 700);
            try testing.expect(t.containsText("回环回答"));
        }
        try snapshot(&t);
        t.resize(992, 700);
        t.moveTo(4, 4);
        t.settle(0.3);
        try snapshotNamed(&t, "ZIG_DESK_COMPOSER_SNAPSHOT");
        try activate(&l, &t, "选择模型");
        try testing.expect(t.containsText("已重新载入本地目录"));
        try testing.expectEqual(@as(u32, 1), hits.load(.acquire));
        // The newly loaded notice changes the anchored popover's height.
        t.frame();
        try activate(&l, &t, "推理强度 最低");
        try testing.expectEqualStrings("minimal", l.chat_state.snapshot.choice.?.effort.?);
        try snapshotNamed(&t, "ZIG_DESK_PICKER_MINIMAL_SNAPSHOT");
        try activate(&l, &t, "推理强度 低");
        try testing.expectEqualStrings("low", l.chat_state.snapshot.choice.?.effort.?);
        try snapshotNamed(&t, "ZIG_DESK_PICKER_LOW_SNAPSHOT");
        try activate(&l, &t, "推理强度 高");
        try testing.expectEqualStrings("high", l.chat_state.snapshot.choice.?.effort.?);
        try snapshotNamed(&t, "ZIG_DESK_PICKER_SNAPSHOT");
        try activate(&l, &t, "设为默认");
        try testing.expectEqualStrings("high", l.chat_state.snapshot.default_choice.?.effort.?);
        t.key(.escape);
        t.settle(0.2);
        try activate(&l, &t, "添加附件与输入工具");
        try activate(&l, &t, "自定义工具栏");
        try activateRole(&l, &t, "上传附件", .switch_toggle);
        try testing.expect(!l.chat_state.snapshot.web_search);
        t.key(.escape);
        // A composer change must not silently change the original retry's reasoning request.
        request(&l, .{ .choose = .{ .model = l.chat_state.snapshot.models[0].key, .effort = "none" } });
        request(&l, .{ .retry = l.chat_state.snapshot.entries[0].id });
        try pump(&l, .delta);
        t.frame();
        try activate(&l, &t, "停止");
        try pump(&l, .finished);
        try testing.expectEqual(.cancelled, l.chat_state.snapshot.entries[1].status);
        try testing.expect(l.chat_state.snapshot.entries[0].chosen);
        request(&l, .{ .retry = l.chat_state.snapshot.entries[0].id });
        try pump(&l, .finished);
        try testing.expectEqual(.failed, l.chat_state.snapshot.entries[2].status);
        try testing.expectEqual(@as(?u16, 401), l.chat_state.http_status);
        t.frame();
        try activate(&l, &t, "诊断详情");
        try testing.expect(t.containsText("HTTP 401"));
        const logs = try data.logs_dir.readFileAlloc(io, "app.log", a, .limited(65536));
        defer a.free(logs);
        try testing.expect(std.mem.indexOf(u8, logs, "\"http_status\":401") != null);
        try testing.expect(std.mem.indexOf(u8, logs, "private-fixture-error") == null);
        const history: store.chat_storage.Store = .{ .db = &data.chat_db };
        _ = try history.begin(id, null, "during shutdown", .{ .model = l.chat_state.snapshot.models[0].key });
        try history.saveDraft(id, "restart draft");
        request(&l, .new);
        try testing.expectEqualStrings("high", l.chat_state.snapshot.choice.?.effort.?);
        try testing.expect(l.chat_state.selected.? != id);
        try testing.expectEqualStrings("", l.chat_state.view.draft.text());
        request(&l, .{ .select = id });
    }
    try fixture.await(io);
    var data = try store.Data.openPath(io, a, root);
    defer data.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const history: store.chat_storage.Store = .{ .db = &data.chat_db };
    const restored = try history.entries(arena.allocator(), id);
    try testing.expectEqual(@as(usize, 4), restored.len);
    try testing.expectEqual(.interrupted, restored[3].status);
    try testing.expectEqualStrings("回环回答", restored[0].output);
    var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer l.deinit();
    l.chat_state.refresh(&data, a, 0);
    try testing.expectEqualStrings("high", l.chat_state.snapshot.default_choice.?.effort.?);
    try testing.expectEqual(@as(?i64, id), l.chat_state.selected);
    try testing.expectEqualStrings("none", l.chat_state.snapshot.choice.?.effort.?);
    try testing.expectEqualStrings("restart draft", l.chat_state.view.draft.text());
    const pinned = l.chat_state.snapshot.toolbar.slice();
    try testing.expectEqualSlices(@TypeOf(pinned[0]), &.{ .new, .web, .attachment }, pinned);
}

fn serve(listener: *std.Io.net.Server, proceed: *const std.atomic.Value(bool), hits: *std.atomic.Value(u32)) !void {
    for (0..3) |attempt| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &read_buffer);
        const r = &reader.interface;
        try testing.expectEqualStrings("POST /v1/chat/completions HTTP/1.1\r\n", try r.takeDelimiterInclusive('\n'));
        var length: usize = 0;
        while (true) {
            const header = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "Content-Length: ")) length = try std.fmt.parseInt(usize, header[16..], 10);
        }
        const body = try r.take(length);
        const json = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer json.deinit();
        try testing.expectEqualStrings("low", json.value.object.get("reasoning_effort").?.string);
        const messages = json.value.object.get("messages").?.array.items;
        try testing.expectEqual(@as(usize, 1), messages.len);
        try testing.expectEqualStrings("fixture question", messages[0].object.get("content").?.string);
        _ = hits.fetchAdd(1, .release);
        var write_buffer: [1024]u8 = undefined;
        var writer = connection.writer(io, &write_buffer);
        const w = &writer.interface;
        if (attempt == 2) {
            try w.writeAll("HTTP/1.1 401 Unauthorized\r\nContent-Length: 21\r\n" ++
                "Connection: close\r\n\r\nprivate-fixture-error");
            try w.flush();
            return;
        }
        try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
            "data: {\"choices\":[{\"delta\":{\"content\":\"回环回答\"}}]}\n\n");
        try w.flush();
        if (attempt == 1) {
            try testing.expectError(error.EndOfStream, r.takeByte());
            continue;
        }
        while (!proceed.load(.acquire)) try io.sleep(.fromMilliseconds(5), .awake);
        try w.writeAll("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":4}}\n\n" ++
            "data: [DONE]\n\n");
        try w.flush();
    }
}
