const std = @import("std");
const testing = std.testing;
const ui = @import("zig_kit_design").native.ui;
const Launcher = @import("launcher").Launcher;
const Data = @import("store").Data;
const storage = @import("store").search_store;
const http = @import("zig_kit_http");
const a = testing.allocator;
const io = testing.io;

fn open(tmp: *const testing.TmpDir) !Data {
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const root = try std.fmt.allocPrint(a, "{s}\\settings-test", .{path[0..len]});
    defer a.free(root);
    return Data.openPath(io, a, root);
}

fn element(t: *ui.Tester, label: []const u8, role: ui.access.Role) !ui.access.Element {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |entry| {
        if (entry.role == role and std.mem.eql(u8, entry.label, label)) return entry;
    }
    std.debug.print("Missing search control: {s}\n", .{label});
    return error.MissingSearchControl;
}

fn activate(t: *ui.Tester, l: *Launcher, label: []const u8) !void {
    const button = try element(t, label, .button);
    try testing.expect(button.enabled);
    t.click(button.rect.x + button.rect.w / 2, button.rect.y + button.rect.h / 2);
    l.applyPendingModelAction();
    t.settle(0.4);
}

fn enter(t: *ui.Tester, l: *Launcher) !void {
    try activate(t, l, "设置");
    try activate(t, l, "网络搜索");
}

fn snapshot(t: *ui.Tester, env: [:0]const u8) !void {
    const path = std.process.Environ.getAlloc(testing.environ, a, env) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return,
        else => return err,
    };
    defer a.free(path);
    const pixels = try t.render(a);
    defer pixels.deinit(a);
    try ui.png.writePng(a, io, path, pixels);
}

test "switching settings pages keeps the title bar and sidebar in place" {
    var l: Launcher = .{};
    defer l.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, l.nativeView(), .{ .width = 1200, .height = 800, .scale = 1 });
    defer t.deinit();
    try activate(&t, &l, "设置");

    const title_bar_height = t.ctx.title_bar_height;
    const back = (try element(&t, "返回", .button)).rect;
    const search_field = (try element(&t, "搜索设置", .text_field)).rect;
    for ([_][]const u8{ "网络搜索", "MCP 工具", "用量统计", "模型服务" }) |label| {
        try activate(&t, &l, label);
        try testing.expect((try element(&t, label, .button)).selected);
        try testing.expectEqual(title_bar_height, t.ctx.title_bar_height);
        try testing.expectEqual(back, (try element(&t, "返回", .button)).rect);
        try testing.expectEqual(search_field, (try element(&t, "搜索设置", .text_field)).rect);
    }
}

test "native search keeps credential operations independent of address drafts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data = try open(&tmp);
    defer data.deinit();
    var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer l.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, l.nativeView(), .{ .width = 1120, .height = 920, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try enter(&t, &l);
    try snapshot(&t, "ZIG_DESK_SEARCH_SNAPSHOT");
    for ([_]f32{ 320, 375, 414, 768 }) |width| {
        t.resize(width, 920);
        const rect = (try element(&t, "网页搜索服务商", .button)).rect;
        try testing.expect(rect.x >= 0 and rect.x + rect.w < width);
    }
    t.resize(1120, 920);
    try activate(&t, &l, "网页搜索服务商");
    try activate(&t, &l, "Brave Search");
    try testing.expectEqual(.brave, l.search_settings.snapshot.?.default_search);
    try testing.expectEqual(.jina, l.search_settings.snapshot.?.default_fetch);
    try activate(&t, &l, "网页搜索服务商");
    try activate(&t, &l, "Tavily");
    const draft = l.search_settings.cards.getPtr(.tavily);
    draft.endpoint.set("not an endpoint");
    const input = try element(&t, "新密钥", .text_field);
    t.click(input.rect.x + input.rect.w / 2, input.rect.y + input.rect.h / 2);
    t.typeText("fixture-search-private-a");
    try testing.expect(!t.containsText("fixture-search-private-a"));
    try testing.expectEqualStrings("", (try element(&t, "新密钥", .text_field)).value);
    try activate(&t, &l, "加密保存");
    try testing.expectEqualStrings("not an endpoint", draft.endpoint.text());
    const cfg = l.search_settings.snapshot.?.config(.tavily);
    try testing.expectEqualStrings("https://api.tavily.com", cfg.endpoint);
    try testing.expectEqual(@as(usize, 1), cfg.keys.len);
    try activate(&t, &l, "管理密钥");
    const key = try element(&t, "API 密钥", .text_field);
    t.click(key.rect.x + key.rect.w / 2, key.rect.y + key.rect.h / 2);
    t.typeText("fixture-search-private-b");
    try activate(&t, &l, "添加 API 密钥");
    try testing.expectEqual(@as(usize, 2), l.search_settings.snapshot.?.config(.tavily).keys.len);
    try snapshot(&t, "ZIG_DESK_SEARCH_KEYS_SNAPSHOT");
    try activate(&t, &l, "关闭密钥管理");
    try testing.expect(l.search_settings.modal == null);
    try testing.expectEqual((try element(&t, "管理密钥", .button)).id, t.ctx.focus);
}

test "search uses the preferred key, rotates only on authentication or rate limit, and reads without credentials" {
    try http.init();
    defer http.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data = try open(&tmp);
    defer data.deinit();
    const db: storage.Store = .{ .db = &data.database, .io = io };
    const first = try db.addKey(a, .tavily, "First", "fixture-key-one");
    const second = try db.addKey(a, .tavily, "Second", "fixture-key-two");
    try db.preferKey(.tavily, second);
    try db.chooseDefault(.fetch, .direct);
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    defer a.free(endpoint);
    try db.saveCard(.tavily, endpoint, "");
    var waiting = std.atomic.Value(bool).init(false);
    var fixture = try io.concurrent(serve, .{ &listener, &waiting });
    errdefer fixture.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("Search fixture: {s}\n", .{@errorName(err)});
    };
    var l: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer l.deinit();
    l.search_settings.available = true;
    var t: ui.Tester = undefined;
    try t.init(a, l.nativeView(), .{ .width = 1120, .height = 920, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try enter(&t, &l);
    l.search_settings.query.set("desk fixture");
    t.frame();
    t.scroll(600, 500, -3000);
    try activate(&t, &l, "搜索");
    try drain(&l);
    try testing.expectEqualStrings("Local fixture", l.search_settings.result.?.search.hits[0].title);
    l.search_settings.pending = .{ .run = .search };
    try drain(&l);
    try testing.expectEqual(@as(u16, 500), l.search_settings.notice.?.result.status);
    l.search_settings.target.set(endpoint);
    l.search_settings.pending = .{ .run = .fetch };
    try drain(&l);
    try testing.expectEqualStrings("Fixture article", l.search_settings.result.?.page.body);
    l.search_settings.pending = .{ .run = .fetch };
    l.applyPendingModelAction();
    for (0..300) |_| {
        if (waiting.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(waiting.load(.acquire));
    try activate(&t, &l, "模型服务");
    try drain(&l);
    try testing.expect(l.search_settings.result == null);
    try activate(&t, &l, "网络搜索");
    try fixture.await(io);
    try db.setKeyEnabled(.tavily, first, false);
    try db.setKeyEnabled(.tavily, second, false);
    l.search_settings.pending = .{ .run = .search };
    try drain(&l);
    try testing.expectEqual(.no_enabled_key, l.search_settings.notice.?.result.failed);
}

fn drain(l: *Launcher) !void {
    l.applyPendingModelAction();
    for (0..800) |_| {
        if (l.search_settings.job == null) return;
        try io.sleep(.fromMilliseconds(10), .awake);
        l.applyPendingModelAction();
    }
    return error.SearchDidNotFinish;
}

fn serve(listener: *std.Io.net.Server, waiting: *std.atomic.Value(bool)) !void {
    const hits = "{\"results\":[{\"url\":\"https://example.com/local\",\"title\":\"Local fixture\"}]}";
    const expected = [_]struct { line: []const u8, auth: ?[]const u8, status: []const u8, body: []const u8, hold: bool = false }{
        .{ .line = "POST /search HTTP/1.1", .auth = "Bearer fixture-key-two", .status = "401 Unauthorized", .body = "" },
        .{ .line = "POST /search HTTP/1.1", .auth = "Bearer fixture-key-one", .status = "200 OK", .body = hits },
        .{ .line = "POST /search HTTP/1.1", .auth = "Bearer fixture-key-two", .status = "500 Error", .body = "" },
        .{ .line = "GET / HTTP/1.1", .auth = null, .status = "200 OK", .body = "Fixture article" },
        .{ .line = "GET / HTTP/1.1", .auth = null, .status = "", .body = "", .hold = true },
    };
    for (expected) |step| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var buffer: [8192]u8 = undefined;
        var reader = connection.reader(io, &buffer);
        const r = &reader.interface;
        const line = try r.takeDelimiterInclusive('\n');
        try testing.expectEqualStrings(step.line, std.mem.trimEnd(u8, line, "\r\n"));
        var saw_auth = false;
        var length: usize = 0;
        while (true) {
            const header = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "Authorization: ")) {
                saw_auth = true;
                try testing.expectEqualStrings(step.auth orelse return error.LeakedCredential, header[15..]);
            }
            if (std.ascii.startsWithIgnoreCase(header, "Content-Length: "))
                length = try std.fmt.parseInt(usize, header[16..], 10);
        }
        try testing.expectEqual(step.auth != null, saw_auth);
        if (length != 0) {
            const request = try r.take(length);
            try testing.expect(std.mem.find(u8, request, "desk fixture") != null);
        }
        if (step.hold) {
            waiting.store(true, .release);
            try testing.expectError(error.EndOfStream, r.takeByte());
            continue;
        }
        var output: [512]u8 = undefined;
        var writer = connection.writer(io, &output);
        try writer.interface.print("HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
            step.status, step.body.len, step.body,
        });
        try writer.interface.flush();
    }
}
