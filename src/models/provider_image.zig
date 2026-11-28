//! Reads only the file explicitly selected by the user; no source path is saved.
const std = @import("std");
const native = @import("zig_kit_design").native;
const creation = @import("store").model_catalog.creation;
const Images = @FieldType(std.meta.Child(@FieldType(native.ui.Context, "text")), "images");
const preview_side = 64;

pub fn pick(io: std.Io, a: std.mem.Allocator) !?[]u8 {
    const paths = try native.dialog.open(a, .{
        .title = "选择服务商头像",
        .filters = &.{.{ .name = "PNG、JPEG 或 GIF", .extensions = &.{ "png", "jpg", "jpeg", "gif" } }},
    }) orelse return null;
    defer native.dialog.freePaths(a, paths);
    if (paths.len != 1) return error.InvalidImage;
    return try load(io, a, paths[0]);
}

fn load(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidImage;
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{
        .allow_directory = false,
        .follow_symlinks = false,
    });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > creation.max_image_bytes) return error.InvalidImage;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(creation.max_image_bytes));
    errdefer a.free(bytes);
    try validate(a, bytes);
    return bytes;
}

pub fn validate(a: std.mem.Allocator, bytes: []const u8) error{InvalidImage}!void {
    if (!creation.imageFormat(bytes)) return error.InvalidImage;
    var images: Images = .{
        .gpa = a,
        .side = preview_side + 2,
        .limits = .{ .picture_side = preview_side, .atlas_side = preview_side + 2 },
    };
    defer images.deinit();
    const source: native.ui.ImageSource = .{ .encoded = bytes };
    const info = images.info(0, source) orelse return error.InvalidImage;
    if (@max(info.width, info.height) > creation.max_image_side) return error.InvalidImage;
    _ = images.get(0, source, preview_side) orelse return error.InvalidImage;
}
