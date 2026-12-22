const std = @import("std");
const nanoui = @import("nanoui");
const Probe = @import("platform_probe").Probe;

pub fn main(init: std.process.Init) !void {
    var probe: Probe = .{};
    defer probe.deinit();
    const app = try nanoui.App.create(init, .{ .name = "Zig Desk Platform Probe" });
    defer app.destroy();
    const window = try app.newWindow(.{
        .title = "Zig Desk · 平台探针",
        .visible = false,
        .title_bar = .hidden,
        .hide_caption_buttons = true, // The probe draws its own controls.
        .width = 560,
        .height = 480,
        .min_width = 320,
        .min_height = 320,
        .theme = probe.nativeTheme(),
        .on_close = probe.onClose(),
        .content = .{ .view = probe.nativeView() },
    });
    probe.attach(window);
    if (@import("builtin").os.tag == .windows) {
        if (window.surface) |surface|
            try @import("uia").attach(surface, "Zig Desk · 平台探针", Probe.password_label);
    }
    if (!app.flags.hidden and app.flags.snapshot == null) window.show();
    try app.run();
}
