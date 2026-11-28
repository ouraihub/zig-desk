const std = @import("std");
const ui = @import("zig_kit_design").native.ui;
const Launcher = @import("launcher").Launcher;
const Data = @import("store").Data;
const testing = std.testing;

const route = "preset-qiniu-main";

fn find(t: *ui.Tester, label: []const u8) !ui.access.Element {
    return findRole(t, label, .button);
}

fn findRole(t: *ui.Tester, label: []const u8, role: ui.access.Role) !ui.access.Element {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &list);
    for (list.items) |item| {
        if (item.role == role and std.mem.eql(u8, item.label, label)) return item;
    }
    std.debug.print("Missing control: {s}\n", .{label});
    return error.MissingControl;
}

fn click(t: *ui.Tester, launcher: *Launcher, label: []const u8) !void {
    const item = try find(t, label);
    try testing.expect(item.enabled);
    t.click(item.rect.x + item.rect.w / 2, item.rect.y + item.rect.h / 2);
    launcher.applyPendingModelAction();
    t.settle(0.5);
}

/// Stands in for a finished detection; the network path has its own loopback tests.
fn detected(launcher: *Launcher, ids: []const []const u8) !void {
    const a = testing.allocator;
    const state = &launcher.models.detection;
    state.allocator = a;
    const owned = try a.alloc([]const u8, ids.len);
    for (ids, owned) |id, *copy| copy.* = try a.dupe(u8, id);
    state.candidates = owned;
    state.route = try a.dupe(u8, route);
    state.notice = .{ .result = .{ .remote = .{ .models = owned } }, .trace = @splat('0') };
    try launcher.models.openSync(a, route);
}

fn count(data: *Data, sql: [:0]const u8) !i64 {
    return data.provider_db.scalarInt(sql);
}

fn open(io: std.Io, a: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) !Data {
    var parent: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &parent);
    const path = try std.fmt.allocPrint(a, "{s}\\{s}", .{ parent[0..len], name });
    defer a.free(path);
    return Data.openPath(io, a, path);
}

test "picker saves each + and − at once and keeps manual models" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data = try open(testing.io, a, &tmp, "zig-sync-ui");
    defer data.deinit();
    try data.models().apply(a, .{ .model = .{
        .existing = false,
        .endpoint_id = route,
        .model_id = "gpt-manual",
        .settings_json = "{}",
    } });

    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1000, .height = 920, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try click(&t, &launcher, "设置");
    try click(&t, &launcher, "重新加载模型服务");
    try click(&t, &launcher, "七牛云");

    const ids = [_][]const u8{ "gpt-manual", "gpt-6-luna", "gpt-image-2", "grok-4" };
    try detected(&launcher, &ids);
    t.frame();
    try testing.expect(t.hasText("挑选模型"));
    try testing.expect(t.hasText("已选 1 个"));
    // Manual rows show as chosen but cannot be removed here.
    try testing.expect(!(try find(&t, "移除模型 gpt-manual")).enabled);

    try click(&t, &launcher, "添加模型 gpt-image-2");
    try testing.expectEqual(@as(i64, 1), try count(&data, "SELECT count(*) FROM models WHERE model_id='gpt-image-2' AND manual=0 AND json_extract(settings_json,'$.model_type')='image'"));
    try testing.expect(launcher.models.sync_dialog != null);
    try testing.expect(t.hasText("已选 2 个"));

    try click(&t, &launcher, "移除模型 gpt-image-2");
    try testing.expectEqual(@as(i64, 0), try count(&data, "SELECT count(*) FROM models WHERE model_id='gpt-image-2'"));

    // The image tab narrows bulk add to the shown models.
    try click(&t, &launcher, "图片");
    try click(&t, &launcher, "全部添加");
    try testing.expectEqual(@as(i64, 2), try count(&data, "SELECT count(*) FROM models"));
    try click(&t, &launcher, "全部");
    try click(&t, &launcher, "全部添加");
    try testing.expectEqual(@as(i64, 4), try count(&data, "SELECT count(*) FROM models"));
    if (std.process.Environ.getAlloc(testing.environ, a, "ZIG_DESK_SYNC_SNAPSHOT")) |out| {
        defer a.free(out);
        const pixels = try t.render(a);
        defer pixels.deinit(a);
        try ui.png.writePng(a, testing.io, out, pixels);
    } else |_| {}
    try click(&t, &launcher, "全部移除");
    try testing.expectEqual(@as(i64, 1), try count(&data, "SELECT count(*) FROM models WHERE model_id='gpt-manual' AND manual=1"));
    try testing.expectEqual(@as(i64, 1), try count(&data, "SELECT count(*) FROM models"));

    try click(&t, &launcher, "关闭");
    try testing.expect(launcher.models.sync_dialog == null);
    try testing.expect(t.hasText("gpt-manual"));
}

test "model list groups by ID prefix, shows type and capabilities, and removes at once" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data = try open(testing.io, a, &tmp, "zig-model-list");
    defer data.deinit();
    const rows = [_][2][]const u8{
        .{ "gpt-6.2-sol", "{\"schema\":1,\"supports_tools\":true,\"reasoning_override\":true}" },
        .{ "gpt-6.2-astra", "{}" },
        .{ "gpt-6.1-terra", "{}" },
        .{ "gpt-image-2", "{\"schema\":1,\"model_type\":\"image\",\"input_modalities\":[\"text\",\"image\"]}" },
        .{ "grok-2-image", "{\"schema\":1,\"model_type\":\"image\"}" },
        .{ "grok-imagine-image", "{\"schema\":1,\"model_type\":\"image\",\"input_modalities\":[\"image\"]}" },
    };
    for (rows) |row| try data.models().apply(a, .{ .model = .{
        .existing = false,
        .endpoint_id = route,
        .model_id = row[0],
        .settings_json = row[1],
    } });
    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1000, .height = 780, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try click(&t, &launcher, "设置");
    try click(&t, &launcher, "重新加载模型服务");
    try click(&t, &launcher, "七牛云");
    if (std.process.Environ.getAlloc(testing.environ, a, "ZIG_DESK_LIST_SNAPSHOT")) |out| {
        defer a.free(out);
        const pixels = try t.render(a);
        defer pixels.deinit(a);
        try ui.png.writePng(a, testing.io, out, pixels);
    } else |_| {}
    _ = try find(&t, "gpt，4 个");
    _ = try find(&t, "grok，2 个");
    try testing.expect(t.hasText("图片"));

    try click(&t, &launcher, "按能力筛选：全部");
    try click(&t, &launcher, "视觉");
    try testing.expectError(error.MissingControl, find(&t, "移除模型 gpt-6.2-sol"));
    _ = try find(&t, "移除模型 gpt-6.1-terra");
    try click(&t, &launcher, "按能力筛选：视觉");
    try click(&t, &launcher, "全部");

    try click(&t, &launcher, "移除模型 gpt-6.2-astra");
    try testing.expectEqual(@as(i64, 5), try count(&data, "SELECT count(*) FROM models"));
    try click(&t, &launcher, "移除分组模型 grok");
    try testing.expectEqual(@as(i64, 3), try count(&data, "SELECT count(*) FROM models"));
    try click(&t, &launcher, "收起全部分组");
    try testing.expectError(error.MissingControl, find(&t, "移除模型 gpt-6.2-sol"));
}

test "model dialog fits narrow windows and saves an adopted reference tariff" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data = try open(testing.io, a, &tmp, "zig-model-editor");
    defer data.deinit();
    try data.models().apply(a, .{ .model = .{
        .existing = false,
        .endpoint_id = route,
        .model_id = "gpt-6.1-terra",
        .settings_json = "{}",
    } });
    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1000, .height = 780, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try click(&t, &launcher, "设置");
    try click(&t, &launcher, "重新加载模型服务");
    try click(&t, &launcher, "七牛云");
    try click(&t, &launcher, "编辑模型 gpt-6.1-terra");
    try editorSnapshot(&t, "ZIG_DESK_EDITOR_SNAPSHOT");
    try testing.expect((try find(&t, "工具调用")).selected);
    try testing.expect((try find(&t, "推理强度：高")).selected);
    for ([_]f32{ 320, 375, 414, 768 }) |w| {
        t.resize(w, 780);
        for ([_][]const u8{ "取消", "保存", "模型类型：重排" }) |label| {
            const rect = (try find(&t, label)).rect;
            try testing.expect(rect.x > 0 and rect.x + rect.w < w);
        }
    }
    t.resize(1000, 780);
    t.scroll(500, 350, -220);
    try testing.expect((try find(&t, "视觉输入")).selected);
    try click(&t, &launcher, "视觉输入");
    t.scroll(500, 350, -10000);
    try testing.expect(t.containsText("公开标价"));
    try editorSnapshot(&t, "ZIG_DESK_EDITOR_LIMITS_SNAPSHOT");
    try click(&t, &launcher, "设置自定义价格");
    try testing.expectEqual(@as(usize, 2), launcher.models.draft.?.fields.s.pricing.?.len);
    launcher.appearance.preset = .warm_light;
    for ([_]f32{ 320, 375, 414, 768 }) |w| {
        t.resize(w, 749);
        try expectPriceGutter(&t);
    }
    try editorSnapshot(&t, "ZIG_DESK_EDITOR_GUTTER_SNAPSHOT");
    try click(&t, &launcher, "保存");
    const saved = try count(&data, "SELECT count(*) FROM models WHERE " ++
        "json_extract(settings_json,'$.supports_vision')=0 AND " ++
        "json_extract(settings_json,'$.pricing.tiers[1].min_input_tokens')=272001");
    try testing.expectEqual(@as(i64, 1), saved);
}

fn expectPriceGutter(t: *ui.Tester) !void {
    const label = "第 1 档 · 输入价格";
    const nodes = t.ctx.nodes.items;
    const input = for (t.ctx.a11y_items.items) |item| {
        if (item.role == .text_field and std.mem.eql(u8, item.label, label))
            break nodes[item.node_index];
    } else return error.MissingPriceField;
    const surface = nodes[input.parent];
    var parent = surface.parent;
    while (!nodes[parent].style.scroll) parent = nodes[parent].parent;
    const viewport = nodes[parent].rect;
    const middle = viewport.y + viewport.h / 2;
    t.scroll(viewport.x + viewport.w / 2, middle, middle - input.rect.y - input.rect.h / 2);
    const price = try findRole(t, label, .text_field);
    const hit_strip = viewport.x + viewport.w - 10;
    try testing.expect(surface.rect.x + surface.rect.w < hit_strip);
    t.moveTo(hit_strip + 5, price.rect.y + price.rect.h / 2);
    t.click(price.rect.x + price.rect.w - 1, price.rect.y + price.rect.h / 2);
    try testing.expectEqual(price.id, t.ctx.focus);
    t.moveTo(hit_strip + 5, price.rect.y + price.rect.h / 2);
}

fn editorSnapshot(t: *ui.Tester, key: []const u8) !void {
    const a = testing.allocator;
    const out = std.process.Environ.getAlloc(testing.environ, a, key) catch return;
    defer a.free(out);
    const pixels = try t.render(a);
    defer pixels.deinit(a);
    try ui.png.writePng(a, testing.io, out, pixels);
}

test "type change keeps settings of a saved model and drops chat-only fields" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data = try open(testing.io, a, &tmp, "zig-sync-type");
    defer data.deinit();
    const models = data.models();
    const one = [_]@TypeOf(models).Synced{.{ .id = "remote-a", .purpose = .chat }};
    try models.setSynced(route, &one, true);
    try models.setSynced(route, &one, true); // Re-adding keeps the row unchanged.
    try testing.expectEqual(@as(i64, 1), try count(&data, "SELECT count(*) FROM models"));
    _ = try data.provider_db.execute("UPDATE models SET settings_json='{\"schema\":1,\"name\":\"A\",\"supports_tools\":true}'", &.{});
    try models.setPurpose(a, route, "remote-a", .embedding);
    try testing.expectEqual(@as(i64, 1), try count(&data, "SELECT count(*) FROM models WHERE json_extract(settings_json,'$.name')='A' AND json_extract(settings_json,'$.model_type')='embedding' AND json_extract(settings_json,'$.supports_tools') IS NULL"));

    const bad = [_]@TypeOf(models).Synced{ .{ .id = "ok", .purpose = .chat }, .{ .id = "", .purpose = .chat } };
    try testing.expectError(error.InvalidInput, models.setSynced(route, &bad, true));
    try testing.expectEqual(@as(i64, 1), try count(&data, "SELECT count(*) FROM models"));
}
