const std = @import("std");
const ui = @import("nanoui").ui;
const Probe = @import("platform_probe").Probe;
const testing = std.testing;

const options: ui.TesterOptions = .{ .width = 560, .height = 480, .scale = 1 };

test "native button and select apply one action each" {
    var probe: Probe = .{};
    defer probe.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, probe.nativeView(), options);
    defer t.deinit();

    try t.clickText("测试按钮");
    try testing.expect(t.hasText("激活次数：1"));
    try t.clickText("选择测试项");
    try t.clickText("第二项");
    try testing.expectEqual(@as(?usize, 1), probe.choice);
}

test "caption maps its drag, maximize and client regions separately" {
    var probe: Probe = .{};
    defer probe.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, probe.nativeView(), options);
    defer t.deinit();

    try testing.expect(t.ctx.framePartAt(.{ .x = 100, .y = 20 }, true) == .caption);
    try testing.expect(t.ctx.framePartAt(.{ .x = 510, .y = 20 }, true) == .maximize);
    try testing.expect(t.ctx.framePartAt(.{ .x = 540, .y = 20 }, true) == .client);
}

test "Enter inserts a newline and Ctrl+Enter only submits outside composition" {
    var probe: Probe = .{};
    defer probe.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, probe.nativeView(), options);
    defer t.deinit();

    const submit: ui.Shortcut = .{ .key = ui.Shortcut.enter, .ctrl = true };
    try testing.expect(!t.shortcut(submit));
    try t.clickText("中文输入测试");
    t.typeText("中文");
    t.key(.enter);
    try testing.expectEqualStrings("中文\n", probe.composer.text());
    try testing.expect(t.shortcut(submit));
    try testing.expect(t.hasText("提交次数：1"));
    t.textOps(&.{.{ .set_marked = .{ .text = "ni", .sel_start = 0, .sel_len = 0 } }});
    try testing.expect(t.shortcut(submit));
    try testing.expect(t.hasText("提交次数：1"));
}

test "the password field masks its pixels and never reports its value" {
    const label = Probe.password_label;
    const secret = "probe-fixture-secret";
    const other = "MMMMMMMMMMMMMMMMMMMM";
    comptime std.debug.assert(secret.len == other.len);
    var probe: Probe = .{};
    defer probe.deinit();
    probe.password.set(secret);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, probe.nativeView(), options);
    defer t.deinit();
    t.ctx.reduce_motion = true;
    t.settle(0.5);

    // Content of equal length must produce identical pixels before focus.
    const first = try t.render(testing.allocator);
    defer first.deinit(testing.allocator);
    probe.password.set(other);
    t.settle(0.5);
    const second = try t.render(testing.allocator);
    defer second.deinit(testing.allocator);
    try testing.expect(std.mem.eql(u8, first.bytes, second.bytes));
    probe.password.clear();
    t.settle(0.5);
    const empty = try t.render(testing.allocator);
    defer empty.deinit(testing.allocator);
    try testing.expect(!std.mem.eql(u8, second.bytes, empty.bytes));

    try t.clickText(label);
    t.typeText(secret);
    try testing.expectEqualStrings(secret, probe.password.text());
    try testing.expect(!t.containsText(secret));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &elements);
    for (elements.items) |element| {
        if (element.role == .text_field and std.mem.eql(u8, element.label, label)) {
            try testing.expectEqualStrings("", element.value);
            return;
        }
    }
    return error.PasswordFieldMissingFromSemanticTree;
}

test "the warm preset reaches the native canvas and the caption" {
    var probe: Probe = .{ .preset = .warm_light };
    defer probe.deinit();
    var t: ui.Tester = undefined;
    const opts: ui.TesterOptions = .{
        .width = options.width,
        .height = options.height,
        .scale = options.scale,
        .theme = probe.nativeTheme(),
    };
    try t.init(testing.allocator, probe.nativeView(), opts);
    defer t.deinit();

    try testing.expectEqual(ui.Color.hex(0xf2e6cd), t.ctx.theme.background);
    const caption = t.findText("Zig Desk") orelse return error.MissingCaption;
    for (t.ctx.nodes.items) |node| {
        if (node.rect.contains(.{ .x = caption.x, .y = caption.y }) and
            node.style.background != null and
            std.meta.eql(node.style.background.?, ui.Color.hex(0xebdcbf))) return;
    }
    return error.MissingWarmCaption;
}

const WindowsHook = struct {
    const Hwnd = *opaque {};
    const Proc = *const fn (Hwnd, u32, usize, isize, usize, usize) callconv(.winapi) isize;
    const id = 1;
    const query = 0x003d; // WM_GETOBJECT
    const hit_test = 0x0084; // WM_NCHITTEST
    const destroy = 0x0082; // WM_NCDESTROY
    const app_object_id = -25; // UiaRootObjectId

    queries: usize = 0,
    detached: bool = false,

    extern "comctl32" fn SetWindowSubclass(Hwnd, Proc, usize, usize) callconv(.winapi) i32;
    extern "comctl32" fn RemoveWindowSubclass(Hwnd, Proc, usize) callconv(.winapi) i32;
    extern "comctl32" fn DefSubclassProc(Hwnd, u32, usize, isize) callconv(.winapi) isize;
    extern "user32" fn SendMessageW(Hwnd, u32, usize, isize) callconv(.winapi) isize;
    extern "user32" fn ClientToScreen(Hwnd, *Point) callconv(.winapi) i32;

    const Point = extern struct { x: i32, y: i32 };

    fn handle(
        h: Hwnd,
        message: u32,
        wp: usize,
        lp: isize,
        _: usize,
        data: usize,
    ) callconv(.winapi) isize {
        const hook: *WindowsHook = @ptrFromInt(data);
        if (message == query and lp == app_object_id) hook.queries += 1;
        if (message == destroy) hook.detached = RemoveWindowSubclass(h, handle, id) != 0;
        return DefSubclassProc(h, message, wp, lp);
    }
};

test "hidden HWND supports a project-owned accessibility message hook" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const native = @import("nanoui");
    const app = try testing.allocator.create(native.App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    var probe: Probe = .{};
    defer probe.deinit();
    var hook: WindowsHook = .{};
    defer app.destroy();
    const window = try app.newWindow(.{
        .title = "Hidden integration test",
        .width = options.width,
        .height = options.height,
        .visible = false,
        .title_bar = .hidden,
        .content = .{ .view = probe.nativeView() },
        .on_close = probe.onClose(),
    });
    probe.attach(window);
    try testing.expect(!window.isVisible());
    const surface = window.surface orelse return error.MissingNativeSurface;
    const hwnd: WindowsHook.Hwnd = @ptrCast(surface.nativeHandle() orelse
        return error.MissingNativeHandle);
    surface.frame();

    var pt: WindowsHook.Point = .{ .x = 100, .y = 20 };
    try testing.expect(WindowsHook.ClientToScreen(hwnd, &pt) != 0);
    const x: u16 = @bitCast(@as(i16, @truncate(pt.x)));
    const y: u16 = @bitCast(@as(i16, @truncate(pt.y)));
    const coords: isize = @bitCast(@as(usize, x) | (@as(usize, y) << 16));
    const original = WindowsHook.SendMessageW(hwnd, WindowsHook.hit_test, 0, coords);
    try testing.expectEqual(@as(isize, 2), original); // HTCAPTION
    try testing.expect(WindowsHook.SetWindowSubclass(
        hwnd,
        WindowsHook.handle,
        WindowsHook.id,
        @intFromPtr(&hook),
    ) != 0);
    _ = WindowsHook.SendMessageW(hwnd, WindowsHook.query, 0, WindowsHook.app_object_id);
    try testing.expectEqual(@as(usize, 1), hook.queries);
    try testing.expectEqual(original, WindowsHook.SendMessageW(
        hwnd,
        WindowsHook.hit_test,
        0,
        coords,
    ));
    window.destroyNow();
    try testing.expect(hook.detached);
    try testing.expect(probe.window == null);
}

test "Windows UIA client invokes probe controls without exposing the password" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const native = @import("nanoui");
    var probe: Probe = .{};
    defer probe.deinit();
    probe.password.set("synthetic-password-fixture");
    const composer_text = "合成输入测试";
    probe.composer.set(composer_text);
    const app = try testing.allocator.create(native.App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    defer app.destroy();
    const title = "Hidden UI Automation probe";
    const window = try app.newWindow(.{
        .title = title,
        .width = options.width,
        .height = options.height,
        .visible = false,
        .title_bar = .hidden,
        .content = .{ .view = probe.nativeView() },
        .on_close = probe.onClose(),
    });
    probe.attach(window);
    const surface = window.surface orelse return error.MissingNativeSurface;
    // The popup starts transparent. Make its semantics available in the action frame.
    surface.ctx.reduce_motion = true;
    try @import("uia").attach(surface, title, Probe.password_label);
    surface.frame();
    const hwnd = surface.nativeHandle() orelse return error.MissingNativeHandle;
    const client = try @import("uia_client.zig").Client.init(@ptrCast(hwnd));
    defer client.deinit();

    try client.checkPassword(Probe.password_label);
    try client.checkValue("中文输入测试", composer_text);
    try client.activate("测试按钮");
    native.runFor(0);
    try testing.expectEqual(@as(u32, 1), probe.clicks);
    // A hidden HWND must not report OS keyboard focus after an Invoke.
    try client.checkFocus("测试按钮", false);
    try client.activate("选择测试项");
    native.runFor(0);
    try client.activate("第二项");
    native.runFor(0);
    try testing.expectEqual(@as(?usize, 1), probe.choice);
    try testing.expect(!window.isVisible());
    try client.expectUnavailableAfter("测试按钮", window, native.Window.destroyNow);
    try testing.expect(probe.window == null);
}
