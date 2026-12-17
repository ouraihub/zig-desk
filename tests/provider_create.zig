const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Launcher = @import("launcher").Launcher;
const Data = @import("store").Data;
const Catalog = @import("store").model_catalog;
const testing = std.testing;

fn element(t: *ui.Tester, label: []const u8, role: ui.access.Role) !ui.access.Element {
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

fn click(t: *ui.Tester, label: []const u8, role: ui.access.Role) !void {
    const r = (try element(t, label, role)).rect;
    t.click(r.x + r.w / 2, r.y + r.h / 2);
    t.settle(0.5);
}

fn fill(t: *ui.Tester, label: []const u8, content: []const u8) !void {
    try click(t, label, .text_field);
    t.typeText(content);
    t.settle(0.5);
}

fn expectSwitchColor(t: *ui.Tester, label: []const u8, color: ui.Color) !void {
    const rect = (try element(t, label, .switch_toggle)).rect;
    const pixels = try t.render(testing.allocator);
    defer pixels.deinit(testing.allocator);
    const x: usize = @intFromFloat(rect.x + 8);
    const y: usize = @intFromFloat(rect.y + rect.h / 2);
    const pixel = pixels.bytes[(y * pixels.width + x) * 4 ..][0..3];
    for (pixel, [_]f32{ color.b, color.g, color.r }) |actual, expected|
        try testing.expectApproxEqAbs(expected * 255, @as(f32, @floatFromInt(actual)), 1);
}

test "provider dialog commits chosen logo, route and sealed key together" {
    const a = testing.allocator;
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.dir.realPath(io, &root);
    const path = try std.fmt.allocPrint(a, "{s}\\catalog", .{root[0..len]});
    defer a.free(path);
    var data = try Data.openPath(io, a, path);
    defer data.deinit();
    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    launcher.model_host.?.run(&launcher.models, .reload);
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1200, .height = 800, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try click(&t, "设置", .button);
    try click(&t, "服务商设置", .button);
    try testing.expect(t.hasText("服务商资料"));
    try testing.expect(!t.hasText("启用服务商"));
    try testing.expect(!t.hasText("停用服务商"));
    try click(&t, "取消编辑", .button);
    try click(&t, "启用服务商", .switch_toggle);
    launcher.applyPendingModelAction();
    t.frame();
    try click(&t, "外观", .button);
    t.scroll(500, 500, -10000);
    try click(&t, "暖纸浅色", .button);
    try click(&t, "朱红", .button);
    try click(&t, "模型服务", .button);
    t.advance(0.5);
    try expectSwitchColor(&t, "停用服务商", .hex(design.theme.accent_presets[0].light));
    try click(&t, "外观", .button);
    t.scroll(500, 500, -10000);
    try click(&t, "蓝", .button);
    try click(&t, "模型服务", .button);
    t.advance(0.5);
    try expectSwitchColor(&t, "停用服务商", .hex(design.theme.accent_presets[1].light));
    try click(&t, "新建服务商", .button);
    try testing.expect(!(try element(&t, "添加", .button)).enabled);
    const protocol_width = (try element(&t, "协议", .button)).rect.w;
    for ([_][]const u8{ "例如 OpenAI", "输入 API 密钥（可选）", "Base URL：https://example.com" }) |label| {
        try testing.expectApproxEqAbs(protocol_width, (try element(&t, label, .text_field)).rect.w, 1);
    }
    try click(&t, "取消", .button);
    try testing.expectEqual(@as(i64, 3), try data.provider_db.scalarInt("SELECT count(*) FROM providers"));
    try click(&t, "新建服务商", .button);
    try click(&t, "内置头像", .button);
    const search_rect = (try element(&t, "搜索头像", .text_field)).rect;
    var bars = t.ctx.scrollbars.iterator();
    const bar = while (bars.next()) |item| {
        const g = item.value_ptr.*;
        if (@abs(g.track_x + 10 - search_rect.x - search_rect.w) <= 1) break g;
    } else return error.MissingAvatarScrollbar;
    t.scroll(search_rect.x + 24, bar.track_y + 24, -48);
    const scrolled = (try element(&t, "百度 Baidu", .button)).rect;
    try testing.expect(scrolled.y < bar.track_y + 50);
    t.scroll(search_rect.x + 24, bar.track_y + 24, 48);
    const x = bar.track_x + 5;
    t.drag(x, bar.thumb_y + bar.thumb_h / 2, x, bar.track_y + bar.track_h - 1);
    try click(&t, "zhipu", .button);
    try testing.expectEqual(Catalog.creation.Builtin.zhipu, launcher.models.provider_dialog.?.choice.builtin);
    try click(&t, "内置头像", .button);
    try fill(&t, "搜索头像", "deepseek");
    try click(&t, "DeepSeek", .button);
    try click(&t, "重置头像", .button);
    try testing.expect(!(try element(&t, "重置头像", .button)).enabled);
    try click(&t, "内置头像", .button);
    try click(&t, "DeepSeek", .button);
    try fill(&t, "例如 OpenAI", "Fixture Provider");
    try fill(&t, "输入 API 密钥（可选）", "fixture-provider-secret");
    try testing.expectEqualStrings("", (try element(&t, "输入 API 密钥（可选）", .text_field)).value);
    try click(&t, "协议", .button);
    try click(&t, "Anthropic Messages", .button);
    try fill(&t, "Base URL：https://example.com", "https://example.test");
    try testing.expect(t.hasText("GET https://example.test/v1/models"));
    try data.provider_db.exec("CREATE TEMP TRIGGER reject_key BEFORE INSERT ON endpoint_keys " ++
        "BEGIN SELECT RAISE(ABORT,'fixture'); END");
    try click(&t, "添加", .button);
    try testing.expectEqual(.create_provider, std.meta.activeTag(launcher.models.pending orelse return error.NotQueued));
    launcher.applyPendingModelAction();
    t.frame();
    t.settle(0.5);
    try testing.expectEqual(.write, (launcher.models.problem orelse return error.ExpectedWriteFailure).code);
    for ([_][:0]const u8{
        "SELECT count(*) FROM providers WHERE name='Fixture Provider'",
        "SELECT count(*) FROM endpoints WHERE base_url='https://example.test'",
        "SELECT count(*) FROM provider_avatars",
    }) |sql| try testing.expectEqual(@as(i64, 0), try data.provider_db.scalarInt(sql));
    try data.provider_db.exec("DROP TRIGGER reject_key");
    try click(&t, "添加", .button);
    try testing.expectEqual(.create_provider, std.meta.activeTag(launcher.models.pending orelse return error.RetryNotQueued));
    launcher.applyPendingModelAction();
    t.frame();
    if (launcher.models.problem) |problem| {
        std.debug.print("Provider retry error: {s}\n", .{@tagName(problem.code)});
        return error.ProviderRetryFailed;
    }
    var saved = try data.models().read(a);
    defer saved.deinit();
    const provider = launcher.models.selectedProvider(saved) orelse return error.NoProvider;
    try testing.expectEqualStrings("Fixture Provider", provider.name);
    try testing.expectEqual(Catalog.creation.Builtin.deepseek, provider.avatar.builtin);
    const route = launcher.models.selectedEndpoint(saved, provider) orelse return error.NoEndpoint;
    try testing.expectEqual(.anthropic_messages, route.protocol);
    try testing.expectEqualStrings(route.id, saved.keys[0].endpoint_id);
    try testing.expectEqualStrings("********", saved.keys[0].masked);

    const primary = (try element(&t, "打开 API 密钥管理", .button)).rect;
    t.moveTo(primary.x + 10, primary.y + primary.h / 2);
    try click(&t, "复制密钥", .button);
    const main_copy = launcher.models.pending orelse return error.CopyNotQueued;
    try testing.expectEqualStrings(saved.keys[0].id, main_copy.copy_key.id);
    launcher.models.pending = null; // Do not write the system clipboard in tests.
    t.frame();
    try click(&t, "显示密钥", .button);
    launcher.applyPendingModelAction();
    t.frame();
    t.frame();
    _ = try element(&t, "隐藏密钥", .button);
    try testing.expect(!t.containsText("fixture-provider-secret"));
    t.ctx.input.window_active = false;
    t.frame();
    try testing.expect(launcher.models.view.revealed_key == null);
    t.ctx.input.window_active = true;
    t.frame();
    _ = try element(&t, "显示密钥", .button);
    t.moveTo(primary.x + 10, primary.y + primary.h / 2);
    try click(&t, "删除密钥", .button);
    try click(&t, "取消删除", .button);
    try click(&t, "关闭密钥管理", .button);
    t.moveTo(primary.x + 10, primary.y + primary.h / 2);
    try click(&t, "编辑密钥", .button);
    _ = try element(&t, "新 API 密钥", .text_field);
    try click(&t, "取消编辑", .button);
    const ref: Catalog.Ref = .{ .kind = .key, .id = saved.keys[0].id, .parent = route.id };
    try click(&t, "复制密钥", .button);
    const copy = launcher.models.pending orelse return error.CopyNotQueued;
    try testing.expectEqualStrings(ref.id, copy.copy_key.id);
    const secret = try data.models().openKey(a, copy.copy_key);
    defer secret.deinit();
    try testing.expect(std.mem.eql(u8, "fixture-provider-secret", secret.borrow()));
    var other = ref;
    other.parent = "preset-qiniu-main";
    try testing.expectError(error.NotFound, data.models().openKey(a, other));
    launcher.models.pending = null; // Do not write the system clipboard in tests.
    t.frame();
    t.advance(0.5);
    try expectSwitchColor(&t, "停用密钥", .hex(design.theme.accent_presets[1].light));
    try click(&t, "停用密钥", .switch_toggle);
    launcher.applyPendingModelAction();
    t.frame();
    try testing.expect(t.hasText("0 / 1 已启用"));
    try click(&t, "编辑密钥", .button);
    try fill(&t, "密钥备注", "Fixture label");
    try click(&t, "保存修改", .button);
    launcher.applyPendingModelAction();
    t.frame();
    try testing.expect(t.hasText("Fixture label"));
    const unchanged = try data.models().openKey(a, ref);
    defer unchanged.deinit();
    try testing.expect(std.mem.eql(u8, secret.borrow(), unchanged.borrow()));
    try click(&t, "删除密钥", .button);
    try click(&t, "取消删除", .button);
    try testing.expect(t.hasText("Fixture label"));
    try click(&t, "删除密钥", .button);
    try click(&t, "确认删除", .button);
    launcher.applyPendingModelAction();
    t.frame();
    try testing.expect(t.hasText("0 / 0 已启用"));
    try testing.expectError(error.NotFound, data.models().openKey(a, ref));
}

test "preset creation keeps the draft and saves a separate route" {
    const a = testing.allocator;
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.dir.realPath(io, &root);
    const path = try std.fmt.allocPrint(a, "{s}\\catalog", .{root[0..len]});
    defer a.free(path);
    var data = try Data.openPath(io, a, path);
    defer data.deinit();
    var launcher: Launcher = .{ .model_host = .{ .data = &data, .allocator = a } };
    defer launcher.deinit();
    launcher.model_host.?.run(&launcher.models, .reload);
    var t: ui.Tester = undefined;
    try t.init(a, launcher.nativeView(), .{ .width = 1024, .height = 580, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    try click(&t, "设置", .button);
    try click(&t, "新建服务商", .button);
    try testing.expect(!t.hasText("从预设创建（可选）"));
    try fill(&t, "例如 OpenAI", "Separate Fenno");
    const secret = "fixture-new-instance-key";
    try fill(&t, "输入 API 密钥（可选）", secret);
    // On a short window the form scrolls independently of the footer.
    const endpoint = (try element(&t, "协议", .button)).rect;
    t.scroll(endpoint.x + 10, endpoint.y + 10, -350);
    try click(&t, "更多设置", .button);
    try click(&t, "从预设创建（可选）", .button);
    try click(&t, "七牛云", .button);
    try testing.expect(t.hasText("GET https://api.qnaigc.com/v1/models"));
    try click(&t, "从预设创建（可选）", .button);
    try click(&t, "Fenno", .button);
    try testing.expect(t.hasText("GET https://api.fenno.ai/v1/models"));
    const url = (try element(&t, "Base URL：https://example.com", .text_field)).rect;
    t.click(url.x + url.w / 2, url.y + url.h / 2);
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = "https://example.test/v1" } });
    try click(&t, "从预设创建（可选）", .button);
    try click(&t, "硅基流动", .button);
    try testing.expect(t.hasText("GET https://example.test/v1/models"));
    try click(&t, "更多设置", .button);
    try testing.expect(!t.hasText("从预设创建（可选）"));
    try click(&t, "添加", .button);
    launcher.applyPendingModelAction();
    t.frame();
    var saved = try data.models().read(a);
    defer saved.deinit();
    const provider = launcher.models.selectedProvider(saved) orelse return error.NoProvider;
    try testing.expectEqualStrings("Separate Fenno", provider.name);
    try testing.expect(!std.mem.eql(u8, provider.id, "preset-siliconflow"));
    const route = launcher.models.selectedEndpoint(saved, provider) orelse return error.NoEndpoint;
    try testing.expectEqualStrings("https://example.test/v1", route.base_url);
    try testing.expectEqual(.openai_chat, route.protocol);
    try testing.expectEqual(@as(usize, 1), saved.keys.len);
    const added_key = saved.keys[0];
    try testing.expectEqualStrings(route.id, added_key.endpoint_id);
    const opened = try data.models().openKey(a, .{ .kind = .key, .id = added_key.id, .parent = route.id });
    defer opened.deinit();
    try testing.expect(std.mem.eql(u8, secret, opened.borrow()));
    try testing.expectEqual(@as(i64, 1), try data.provider_db.scalarInt(
        "SELECT count(*) FROM endpoints WHERE provider_id='preset-siliconflow' " ++
            "AND base_url='https://api.siliconflow.cn/v1'",
    ));
}
