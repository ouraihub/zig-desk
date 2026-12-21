const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Session = @import("zig_kit_testing").Session;
const testing = std.testing;
const roles = design.theme.Preset.light.roles();

// D0-03 probe: this wire shape is the planned compatibility boundary.
test "appearance wire defaults missing locale and rejects unknown locale" {
    const Locale = enum { zh_cn, en_us };
    const Wire = struct {
        preset: design.theme.Preset = .light,
        follow_system: bool = false,
        system_light: design.theme.Preset = .light,
        system_dark: design.theme.Preset = .dark,
        density: design.theme.Density = .comfortable,
        accent: ?u24 = null,
        locale: Locale = .zh_cn,
    };
    const legacy = try std.json.parseFromSlice(Wire, testing.allocator, "{\"preset\":\"warm_dark\",\"density\":\"compact\"}", .{});
    defer legacy.deinit();
    try testing.expectEqual(.warm_dark, legacy.value.preset);
    try testing.expectEqual(.compact, legacy.value.density);
    try testing.expectEqual(.zh_cn, legacy.value.locale);
    const english = try std.json.parseFromSlice(Wire, testing.allocator, "{\"locale\":\"en_us\"}", .{});
    defer english.deinit();
    try testing.expectEqual(.en_us, english.value.locale);
    try testing.expectError(error.InvalidEnumTag, std.json.parseFromSlice(Wire, testing.allocator, "{\"locale\":\"fr_fr\"}", .{}));
}

const FocusFixture = struct {
    const Locale = enum { zh_cn, en_us };
    draft: ui.TextBuffer = .{},
    locale: Locale = .zh_cn,

    fn view(f: *FocusFixture, c: *ui.Context) void {
        const label = if (f.locale == .zh_cn) "中文标签" else "English label";
        ui.text(c, label, .{ .color = roles.text_default });
        ui.key(c, "d0-draft");
        _ = ui.textField(c, &f.draft, .{ .placeholder = "输入消息", .width = .fill });
    }
};

test "host label change preserves text focus, caret and marked input" {
    var fixture: FocusFixture = .{};
    defer fixture.draft.deinit();
    var tester: Session = undefined;
    try tester.init(testing.allocator, ui.View.init(&fixture, FocusFixture.view), .{ .width = 320, .height = 160 });
    defer tester.deinit();
    try tester.clickText("输入消息");
    tester.typeText("abc");
    tester.textOps(&.{.{ .set_marked = .{ .text = "预", .sel_start = 0, .sel_len = 0 } }});
    const before = tester.ctx.focused_text.?;
    const id = before.id;
    const caret = before.caret;
    const anchor = before.anchor;
    try testing.expect(before.marked != null);
    fixture.locale = .en_us;
    tester.frame();
    const after = tester.ctx.focused_text.?;
    try testing.expectEqual(id, after.id);
    try testing.expectEqual(caret, after.caret);
    try testing.expectEqual(anchor, after.anchor);
    try testing.expect(after.marked != null);
    try testing.expectEqualStrings("abc预", fixture.draft.text());
}

test "all current themes expose nonempty semantic color roles" {
    const presets = [_]design.theme.Preset{
        .light,         .dark,         .high_contrast_light, .high_contrast_dark,
        .minimal_light, .minimal_dark, .warm_light,          .warm_dark,
    };
    for (presets) |preset| {
        const palette = preset.roles();
        try testing.expect(palette.text_default.a > 0);
        try testing.expect(palette.border_muted.a > 0);
        try testing.expect(palette.danger.a > 0);
        try testing.expect(palette.success.a > 0);
    }
}
