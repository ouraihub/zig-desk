const std = @import("std");
const Data = @import("store").Data;
const panic_log = @import("zig_kit_support").diagnostics.Panic;

pub const panic = std.debug.FullPanic(panic_log.handle);

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const interrupt = args.len == 3 and std.mem.eql(u8, args[2], "interrupt");
    const crash = args.len == 3 and std.mem.eql(u8, args[2], "panic");
    if (args.len != 2 and !interrupt and !crash) return error.ExpectedIsolatedDataRoot;
    var data = Data.openPath(init.io, init.gpa, args[1]) catch |err| switch (err) {
        error.WouldBlock => std.process.exit(10),
        else => return err,
    };
    defer data.deinit();
    if (crash) {
        panic_log.attach(&data.log);
        @panic("synthetic-private-panic-payload");
    }
    if (data.appearance.preset != .warm_dark) return error.MissingSavedAppearance;
    if (interrupt) {
        try data.database.exec("BEGIN IMMEDIATE; DELETE FROM prefs WHERE key='appearance'");
        // Deliberately leave the transaction and handles open in the isolated child.
        std.process.exit(11);
    }
}
