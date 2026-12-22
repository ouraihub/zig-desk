const std = @import("std");
const design = @import("zig_kit_design");
const Data = @import("store").Data;
const Launcher = @import("launcher").Launcher;
const http = @import("zig_kit_http");
const panic_log = @import("zig_kit_support").diagnostics.Panic;

pub const panic = std.debug.FullPanic(panic_log.handle);

fn saveAppearance(ctx: *anyopaque, appearance: design.theme.Appearance) bool {
    const data: *Data = @ptrCast(@alignCast(ctx));
    data.saveAppearance(appearance) catch return false;
    return true;
}

pub fn main(init: std.process.Init) !void {
    const detection_available = blk: {
        http.init() catch {
            std.log.warn("settings.models.transport_unavailable", .{});
            break :blk false;
        };
        break :blk true;
    };
    defer if (detection_available) http.deinit();
    const app = try design.native.App.create(init, .{ .name = "Zig Desk" });
    var data = if (app.flags.snapshot == null or init.environ_map.get("ZIG_DESK_DATA_DIR") != null)
        Data.open(init) catch |err| {
            app.destroy();
            return err;
        }
    else
        null;
    defer if (data) |*store| store.deinit();
    defer panic_log.detach();
    var launcher: Launcher = .{};
    launcher.notes.state = .{ .io = init.io, .allocator = init.gpa };
    defer launcher.deinit();
    if (data) |*store| {
        panic_log.attach(&store.log);
        launcher.notes.library.load(init.io, init.gpa, store.root) catch {
            launcher.notes.library_unavailable = true;
        };
        launcher.appearance = store.appearance;
        launcher.appearance_save = .{ .context = store, .save = saveAppearance };
        launcher.models.detection.available = detection_available;
        launcher.search_settings.available = detection_available;
        launcher.chat_state.available = detection_available;
        launcher.model_host = .{
            .data = store,
            .allocator = init.gpa,
            .detection_wake = .{ .context = &launcher, .callback = Launcher.dispatchModelAction },
        };
        launcher.model_host.?.run(&launcher.models, .reload);
    }
    defer app.destroy();
    defer if (data) |*store| launcher.models.detection.drain(&store.log, true);
    defer if (data) |*store| launcher.search_settings.shutdown(store);
    defer if (data) |*store| launcher.chat_state.shutdown(store, init.gpa);
    launcher.window = try app.newWindow(.{
        .title = "Zig Desk",
        .width = 1200,
        .height = 800,
        .min_width = 320,
        .min_height = 480,
        .title_bar = .hidden,
        .hide_caption_buttons = true, // The launcher draws its own controls.
        .content = .{ .view = launcher.nativeView() },
        .on_close = launcher.onClose(),
        .should_close = launcher.shouldClose(),
    });
    try app.run();
}
