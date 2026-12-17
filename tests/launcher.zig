const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Launcher = @import("launcher").Launcher;
const Data = @import("store").Data;
const testing = std.testing;

fn elementFor(t: *ui.Tester, label: []const u8, role: ui.access.Role) !ui.access.Element {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &elements);
    for (elements.items) |element| {
        if (element.role == role and std.mem.eql(u8, element.label, label)) {
            return element;
        }
    }
    return error.MissingLauncherAction;
}

fn action(t: *ui.Tester, label: []const u8, role: ui.access.Role) !ui.Rect {
    return (try elementFor(t, label, role)).rect;
}

fn click(t: *ui.Tester, label: []const u8, role: ui.access.Role) !void {
    const r = try action(t, label, role);
    t.click(r.x + r.w / 2, r.y + r.h / 2);
}

test "launcher tiles wrap and stay inside narrow windows" {
    for ([_]f32{ 320, 375, 414, 768 }) |width| {
        var launcher: Launcher = .{};
        defer launcher.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, launcher.nativeView(), .{
            .width = width,
            .height = 480,
            .scale = 1,
        });
        defer t.deinit();
        for ([_][]const u8{ "对话", "工作", "笔记", "知识库", "翻译", "设置" }) |label| {
            const r = try action(&t, label, .button);
            try testing.expect(r.x >= 0 and r.x + r.w <= width);
        }
        try click(&t, "设置", .button);
        try click(&t, "搜索设置", .text_field);
        t.typeText("TrAcEiD");
        try testing.expectError(error.MissingLauncherAction, action(&t, "外观", .button));
        try click(&t, "后台日志", .button);
        try testing.expect(t.hasText("此功能尚未接入。"));
        try click(&t, "搜索设置", .text_field);
        t.typeText("-no-match");
        try testing.expect(t.hasText("没有匹配的设置项"));
        try click(&t, "返回", .button);
        _ = try action(&t, "对话", .button);
    }
}

test "launching an existing page reuses its tab and closing the last returns home" {
    var launcher: Launcher = .{};
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, launcher.nativeView(), .{
        .width = 375,
        .height = 480,
        .scale = 1,
    });
    defer t.deinit();
    try click(&t, "对话", .button);
    _ = try action(&t, "对话", .tab);
    try click(&t, "打开启动台", .button);
    try click(&t, "对话", .button);
    try testing.expectError(error.MissingLauncherAction, action(&t, "启动台", .tab));
    try click(&t, "关闭对话", .button);
    _ = try action(&t, "启动台", .tab);
    _ = try action(&t, "翻译", .button);
}

test "open pages appear side by side and the earlier page remains selectable" {
    var launcher: Launcher = .{};
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, launcher.nativeView(), .{
        .width = 768,
        .height = 480,
        .scale = 1,
    });
    defer t.deinit();

    try click(&t, "对话", .button);
    try click(&t, "打开启动台", .button);
    try click(&t, "工作", .button);
    const chat = try action(&t, "对话", .tab);
    const work = try action(&t, "工作", .tab);
    try testing.expectEqual(chat.y, work.y);
    try testing.expect(chat.x + chat.w <= work.x);
    try click(&t, "对话", .tab);
    try testing.expectEqualStrings("chat", @tagName(launcher.tabs[launcher.active]));
    try click(&t, "关闭工作", .button);
    try testing.expectError(error.MissingLauncherAction, action(&t, "工作", .tab));
}

test "settings appearance controls preview follow-system, density and accent" {
    var launcher: Launcher = .{};
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, launcher.nativeView(), .{ .width = 1188, .height = 791, .scale = 1 });
    defer t.deinit();
    t.ctx.reduce_motion = true;
    try click(&t, "设置", .button);
    try click(&t, "外观", .button);
    const first = try action(&t, "Yoru 宣纸", .button);
    const seventh = try action(&t, "Yoru 素笺", .button);
    const dark = try action(&t, "Yoru 墨夜", .button);
    try testing.expectEqual(first.y, seventh.y);
    try testing.expect(dark.y > first.y and dark.x == first.x);
    try click(&t, "跟随系统", .radio_button);
    try testing.expect(launcher.appearance.follow_system);
    const system_dark = design.native.isDark();
    const expected = launcher.appearance.roles(system_dark).workspace_bg;
    try testing.expectEqual(expected, t.ctx.theme.background);
    try click(&t, "Yoru 暮山", .button);
    try testing.expectEqual(design.theme.Preset.yoru_dusk, launcher.appearance.system_dark);
    try testing.expectEqual(design.theme.Preset.light, launcher.appearance.system_light);
    try click(&t, "Yoru 丁香", .button);
    const active: design.theme.Preset = if (system_dark) .yoru_dusk else .yoru_lilac;
    try testing.expectEqual(active, launcher.appearance.activePreset(system_dark));
    try testing.expectEqual(if (system_dark) design.theme.Preset.yoru_lilac else .yoru_dusk, launcher.appearance.activePreset(!system_dark));
    try testing.expect(!std.meta.eql(expected, t.ctx.theme.background));
    try testing.expectEqual(system_dark, (try elementFor(&t, "Yoru 暮山", .button)).selected);
    try testing.expectEqual(!system_dark, (try elementFor(&t, "Yoru 丁香", .button)).selected);
    try click(&t, if (system_dark) "深色主题" else "浅色主题", .radio_button);
    try testing.expect(!launcher.appearance.follow_system);
    try testing.expectEqual(active, launcher.appearance.preset);
    t.scroll(500, 600, -10000);
    try click(&t, "紧凑", .button);
    try testing.expectEqual(design.theme.Density.compact, launcher.appearance.density);
    try click(&t, "朱红", .button);
    try testing.expectEqual(@as(?u24, 0xae3224), launcher.appearance.accent);
    try testing.expectEqual(design.theme.accentColor(0xae3224, system_dark), t.ctx.theme.accent);
    try click(&t, "主题默认", .button);
    try testing.expectEqual(@as(?u24, null), launcher.appearance.accent);
}

test "appearance wraps and scrolls to density at narrow widths" {
    for ([_]f32{ 320, 375, 414, 768 }) |width| {
        var launcher: Launcher = .{};
        defer launcher.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, launcher.nativeView(), .{
            .width = width,
            .height = 480,
            .scale = 1,
        });
        defer t.deinit();
        try click(&t, "设置", .button);
        try click(&t, "外观", .button);
        const first = try action(&t, "Yoru 宣纸", .button);
        const second = try action(&t, "Yoru 素雪", .button);
        try testing.expect(first.x + first.w <= second.x and second.x + second.w <= width);
        t.scroll(width - 30, 460, -10000);
        try click(&t, "紧凑", .button);
        try testing.expectEqual(design.theme.Density.compact, launcher.appearance.density);
    }
}

test "installed Windows fonts shape mixed scripts at default and 150 percent scale" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const line = "Zig Desk：简体、繁體（設定）";
    for ([_]f32{ 1, 1.5 }) |scale| {
        var launcher: Launcher = .{};
        defer launcher.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, launcher.nativeView(), .{
            .width = 320,
            .height = 480,
            .scale = scale,
        });
        defer t.deinit();
        const layout = t.text.layout(line, design.tokens.text.heading);
        const count = try std.unicode.utf8CountCodepoints(line);
        try testing.expectEqual(count, layout.glyphs.len);
        for (layout.glyphs) |glyph| try testing.expect(glyph.glyph != 0);
        try testing.expect(layout.width > 0 and layout.width < 320);
    }
}

fn modelButton(t: *ui.Tester, launcher: *Launcher, label: []const u8) !void {
    try click(t, label, .button);
    launcher.applyPendingModelAction();
    t.frame();
}

test "model settings place provider rail beside details only above reference breakpoint" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &parent);
    const path = try std.fmt.allocPrint(a, "{s}\\zig-model-layout", .{parent[0..len]});
    defer a.free(path);
    var data = try Data.openPath(io, a, path);
    defer data.deinit();
    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1187, .height = 785, .scale = 1 });
    defer t.deinit();
    launcher.appearance.accent = design.theme.accent_presets[0].light;
    t.ctx.reduced_motion = true;
    try modelButton(&t, &launcher, "设置");
    try modelButton(&t, &launcher, "重新加载模型服务");
    const provider_query = "搜索模型平台...";
    const key_input = "输入 API 密钥，失焦或按 Enter 保存";
    const rail = try action(&t, "七牛云", .button);
    const detail = try action(&t, key_input, .text_field);
    const image = testing.environ.getAlloc(a, "ZIG_DESK_MODEL_SNAPSHOT") catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    if (image) |name| {
        defer a.free(name);
        try t.screenshot(name);
    }
    try testing.expectApproxEqAbs(@as(f32, 232), detail.x - rail.x, 2);
    try testing.expect(detail.w > 600);
    try testing.expect((try action(&t, "手动添加模型", .button)).y < 450);
    try expectDisabled(&t, "检测");
    try expectDisabled(&t, "同步模型");

    for ([_]f32{ 320, 375, 414, 768, 880 }) |width| {
        t.resize(width, 785);
        const search = try action(&t, provider_query, .text_field);
        const key = try action(&t, key_input, .text_field);
        const add = try action(&t, "手动添加模型", .button);
        try testing.expect(key.y > search.y and @abs(key.x - search.x) < 24);
        try testing.expect(add.x >= 0 and add.x + add.w <= width);
    }
    t.resize(1187, 785);
    try click(&t, provider_query, .text_field);
    t.typeText("fEnNo");
    try testing.expectError(error.MissingLauncherAction, action(&t, "硅基流动", .button));
    try modelButton(&t, &launcher, "Fenno");
    try testing.expect(t.hasText("https://api.fenno.ai/v1"));
    const secret = "fixture-inline-key";
    try click(&t, key_input, .text_field);
    t.textOps(&.{.{ .insert = secret }}); // Windows clipboard delivers a text insertion.
    try testing.expectEqualStrings("", (try elementFor(&t, key_input, .text_field)).value);
    try testing.expect(launcher.models.pending == null);
    try data.provider_db.exec("CREATE TEMP TRIGGER deny_first_key BEFORE INSERT ON endpoint_keys " ++
        "BEGIN SELECT RAISE(ABORT,'fixture'); END");
    try click(&t, provider_query, .text_field);
    try testing.expect(launcher.models.pending.? == .save_first_key);
    launcher.applyPendingModelAction();
    t.frame();
    try testing.expect(launcher.models.problem.?.trace != null);
    try data.provider_db.exec("DROP TRIGGER deny_first_key");
    try click(&t, key_input, .text_field);
    t.key(.tab);
    try testing.expect(launcher.models.pending == null); // No automatic retry of the same draft.
    try click(&t, key_input, .text_field);
    t.key(.enter); // Retry explicitly without re-pasting.
    launcher.applyPendingModelAction();
    t.frame();
    try testing.expect(t.hasText("********"));
    try testing.expectEqual(@as(i64, 1), try data.provider_db.scalarInt(
        "SELECT count(*) FROM endpoint_keys WHERE endpoint_id='preset-fenno-main'",
    ));
    try testing.expect(!t.containsText(secret));
    try click(&t, provider_query, .text_field);
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = "" } });
    try click(&t, "七牛云", .button);
    try click(&t, key_input, .text_field);
    t.textOps(&.{.{ .insert = "fixture-wrong-route" }});
    try click(&t, "硅基流动", .button);
    try testing.expect(launcher.models.pending == null);
    try testing.expectEqual(@as(i64, 1), try data.provider_db.scalarInt("SELECT count(*) FROM endpoint_keys"));
}

fn expectDisabled(t: *ui.Tester, title: []const u8) !void {
    try testing.expect(!(try elementFor(t, title, .button)).enabled);
}

test "native model editor saves only submitted drafts and masks credentials" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &parent);
    const path = try std.fmt.allocPrint(a, "{s}\\zig-model-test", .{parent[0..len]});
    defer a.free(path);
    const secret = "fixture-private-738927";
    {
        var data = try Data.openPath(io, a, path);
        defer data.deinit();
        var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
        defer launcher.deinit();
        var t: ui.Tester = undefined;
        try t.init(a, launcher.nativeView(), .{ .width = 1000, .height = 920, .scale = 1 });
        defer t.deinit();
        try modelButton(&t, &launcher, "设置");
        try modelButton(&t, &launcher, "重新加载模型服务");
        try testing.expect(t.hasText("七牛云"));
        try testing.expect(t.hasText("https://api.qnaigc.com"));
        try modelButton(&t, &launcher, "硅基流动");
        try testing.expect(t.hasText("https://api.siliconflow.cn/v1"));
        try modelButton(&t, &launcher, "七牛云");

        try modelButton(&t, &launcher, "手动添加模型");
        try click(&t, "模型 ID", .text_field);
        t.typeText("not-saved");
        try testing.expectError(error.MissingLauncherAction, action(&t, "启用服务商", .switch_toggle));
        try testing.expectEqualStrings("not-saved", launcher.models.draft.?.id.text());
        const cancel = try elementFor(&t, "取消", .button);
        for (0..t.ctx.last_focusable_ids.items.len) |_| {
            if (t.ctx.focus == cancel.id) break;
            t.key(.tab);
        }
        try testing.expectEqual(cancel.id, t.ctx.focus);
        t.key(.enter);
        t.frame();
        try testing.expect(launcher.models.draft == null);
        try testing.expectEqual(@as(i64, 0), try data.provider_db.scalarInt("SELECT count(*) FROM models"));
        try click(&t, "启用服务商", .switch_toggle);
        launcher.applyPendingModelAction();
        t.frame();
        try testing.expectEqual(@as(i64, 1), try data.provider_db.scalarInt("SELECT sum(enabled) FROM providers"));

        try modelButton(&t, &launcher, "手动添加模型");
        try click(&t, "模型 ID", .text_field);
        t.typeText("shared-model");
        try click(&t, "模型名称", .text_field);
        t.typeText("Fixture model");
        try data.provider_db.exec("CREATE TEMP TRIGGER no_model BEFORE INSERT ON models " ++
            "BEGIN SELECT RAISE(ABORT,'save rejected'); END");
        try modelButton(&t, &launcher, "保存");
        try testing.expectEqualStrings("shared-model", launcher.models.draft.?.id.text());
        try testing.expect(launcher.models.problem.?.trace != null);
        try data.provider_db.exec("DROP TRIGGER no_model");
        try modelButton(&t, &launcher, "保存");
        try testing.expect(launcher.models.draft == null);
        try testing.expect(t.hasText("shared-model"));
        try modelButton(&t, &launcher, "编辑模型 shared-model");
        try testing.expectEqualStrings("Fixture model", launcher.models.draft.?.fields.name.text());
        try modelButton(&t, &launcher, "取消");

        try modelButton(&t, &launcher, "管理密钥");
        t.settle(0.5);
        try testing.expect(t.hasText("API 密钥管理"));
        try testing.expectError(error.MissingLauncherAction, action(&t, "服务商设置", .button));
        try modelButton(&t, &launcher, "新增 API 密钥");
        try click(&t, "新 API 密钥", .text_field);
        t.typeText(secret);
        try testing.expect(!t.containsText(secret));
        try testing.expectEqualStrings("", (try elementFor(&t, "新 API 密钥", .text_field)).value);
        try modelButton(&t, &launcher, "保存修改");
        try testing.expect(launcher.models.draft == null);
        try testing.expect(t.hasText("********"));
        try testing.expect(t.hasText("1 / 1 已启用"));
        try modelButton(&t, &launcher, "关闭密钥管理");
        try testing.expectEqual((try elementFor(&t, "管理密钥", .button)).id, t.ctx.focus);
    }
    {
        var data = try Data.openPath(io, a, path);
        defer data.deinit();
        var saved = try data.models().read(a);
        defer saved.deinit();
        try testing.expectEqual(@as(usize, 1), saved.models.len);
        try testing.expectEqualStrings("shared-model", saved.models[0].model_id);
        try testing.expectEqual(@as(usize, 1), saved.keys.len);
        try testing.expectEqualStrings("********", saved.keys[0].masked);
        const files = [_][]const u8{ "providers.db", "logs\\app.log" };
        for (files) |file| {
            const bytes = try data.root.readFileAlloc(io, file, a, .limited(1024 * 1024));
            defer a.free(bytes);
            try testing.expect(std.mem.find(u8, bytes, secret) == null);
        }
    }
}

test "route settings modal edits protocol and deletes a saved route" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &parent);
    const path = try std.fmt.allocPrint(a, "{s}\\zig-route-test", .{parent[0..len]});
    defer a.free(path);
    var data = try Data.openPath(io, a, path);
    defer data.deinit();
    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1000, .height = 920, .scale = 1 });
    defer t.deinit();
    try modelButton(&t, &launcher, "设置");
    try modelButton(&t, &launcher, "重新加载模型服务");
    try modelButton(&t, &launcher, "七牛云");
    try click(&t, "线路设置", .button);
    try testing.expectError(error.MissingLauncherAction, action(&t, "七牛云", .button));
    try testing.expect(t.hasText("线路设置"));
    try testing.expect(t.hasText("https://api.qnaigc.com"));
    try click(&t, "协议", .button);
    t.settle(0.5);
    try click(&t, "OpenAI Responses", .button);
    try testing.expectEqual(.openai_responses, launcher.models.draft.?.protocol);
    try testing.expect(t.hasText("GET https://api.qnaigc.com/v1/models"));
    try click(&t, "取消", .button);
    try testing.expectEqual((try elementFor(&t, "线路设置", .button)).id, t.ctx.focus);
    try testing.expect(t.hasText("API 地址"));
    try click(&t, "线路设置", .button);
    try testing.expectEqual(.openai_chat, launcher.models.draft.?.protocol);
    try click(&t, "协议", .button);
    t.settle(0.5);
    try click(&t, "Anthropic Messages", .button);
    try testing.expect(t.hasText("GET https://api.qnaigc.com/v1/models"));
    try modelButton(&t, &launcher, "保存");
    try testing.expect(t.hasText("Anthropic Messages · GET https://api.qnaigc.com/v1/models"));
    try click(&t, "线路设置", .button);
    try testing.expectEqual(.anthropic_messages, launcher.models.draft.?.protocol);
    try click(&t, "删除线路…", .button);
    try testing.expect(t.hasText("删除线路？"));
    try click(&t, "确认删除", .button);
    launcher.applyPendingModelAction();
    t.frame();
    try testing.expect(!t.hasText("https://api.qnaigc.com"));
    try testing.expectEqual(@as(i64, 2), try data.provider_db.scalarInt("SELECT count(*) FROM endpoints"));
    try modelButton(&t, &launcher, "Fenno");
    try click(&t, "添加线路", .button);
    try modelButton(&t, &launcher, "保存");
    try testing.expect(launcher.models.problem.?.trace != null);
    try click(&t, "API 地址", .text_field);
    t.typeText("https://example.test/v1");
    try modelButton(&t, &launcher, "保存");
    try testing.expect(t.hasText("https://example.test/v1"));
    try testing.expectEqual(@as(i64, 3), try data.provider_db.scalarInt("SELECT count(*) FROM endpoints"));
}

test "catalog isolates same model ID and cascades only owned rows" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &parent);
    const path = try std.fmt.allocPrint(a, "{s}\\zig-model-scope", .{parent[0..len]});
    defer a.free(path);
    var data = try Data.openPath(io, a, path);
    defer data.deinit();
    const models = data.models();
    const first = "preset-qiniu-main";
    try models.apply(a, .{ .endpoint = .{
        .id = null,
        .provider_id = "preset-qiniu",
        .name = "Test route",
        .base_url = "http://localhost:8080/v1",
        .protocol = .openai_responses,
    } });
    var before = try models.read(a);
    defer before.deinit();
    const second = for (before.endpoints) |endpoint| {
        if (std.mem.eql(u8, endpoint.name, "Test route")) break endpoint.id;
    } else return error.MissingTestRoute;
    const catalog = @import("store").model_catalog;
    const settings = "{\"name\":\"First model\"}";
    var change: catalog.Mutation = .{ .model = .{
        .existing = false,
        .endpoint_id = first,
        .model_id = "same-id",
        .settings_json = settings,
    } };
    try models.apply(a, change);
    try testing.expectError(error.DuplicateModel, models.apply(a, change));
    change.model.endpoint_id = second;
    change.model.settings_json = "{\"name\":\"Second model\"}";
    try models.apply(a, change);
    const ref: catalog.Ref = .{ .kind = .endpoint, .id = first, .parent = "preset-qiniu" };
    try models.apply(a, .{ .toggle = .{ .ref = ref, .enabled = false } });
    var toggled = try models.read(a);
    defer toggled.deinit();
    for (toggled.endpoints) |endpoint| {
        try testing.expectEqual(!std.mem.eql(u8, endpoint.id, first), endpoint.enabled);
    }
    try testing.expectEqual(@as(usize, 2), toggled.models.len);
    try models.apply(a, .{ .delete = ref });
    var after = try models.read(a);
    defer after.deinit();
    try testing.expectEqual(@as(usize, 1), after.models.len);
    try testing.expectEqualStrings(second, after.models[0].endpoint_id);
    try testing.expectEqualStrings(change.model.settings_json, after.models[0].settings_json);
}
