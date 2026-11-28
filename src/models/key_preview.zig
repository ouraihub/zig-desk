//! Paint revealed credentials without a text node or a cached string layout.
const std = @import("std");
const ui = @import("zig_kit_design").native.ui;
const TextSystem = std.meta.Child(@FieldType(ui.Context, "text"));
const Layout = @typeInfo(@TypeOf(TextSystem.layout)).@"fn".return_type.?;
const Glyph = std.meta.Elem(@FieldType(Layout, "glyphs"));
const glyph_quad = 1; // NanoUI's glyph-atlas instance kind.

pub fn draw(c: *ui.Context, bytes: []const u8, color: ui.Color) void {
    const style: ui.TextStyle = .{ .size = 12, .mono = true };
    const font = c.text.font(style);
    const canvas = ui.canvas(c, .{ .width = .fill, .height = .{ .px = font.lineHeight() } });
    if (canvas.size.w <= 0) return;
    const baseline = font.ascent + font.leading / 2;
    var iter = (std.unicode.Utf8View.init(bytes) catch return).iterator();
    var x: f32 = 0;
    while (x < canvas.size.w) {
        const char = iter.nextCodepointSlice() orelse break;
        // Only individual characters enter the font cache, never the full key.
        const run = c.text.layout(char, style);
        paint(c, canvas, run.glyphs, x, baseline, color);
        x += run.width;
    }
}

fn paint(c: *ui.Context, canvas: *ui.Canvas, glyphs: []const Glyph, x: f32, baseline: f32, color: ui.Color) void {
    for (glyphs) |glyph| {
        const sp = c.text.glyph(glyph, 0, 0) orelse continue;
        canvas.shapes.append(c.alloc(), .{
            .rect = .{ x + glyph.x + sp.x, baseline - glyph.y + sp.y, sp.w, sp.h },
            .color = .{ color.r, color.g, color.b, color.a },
            .uv = sp.uv,
            .kind = glyph_quad,
        }) catch return;
    }
}
