//! Notes workspace glyphs on a 24-unit grid, independent of system symbol fonts.
const ui = @import("zig_kit_design").native.ui;

pub const Icon = enum {
    new_note,
    new_folder,
    sort,
    star,
    search,
    sidebar,
    more,
    empty,

    pub fn draw(icon: Icon, c: *ui.Context, size: f32, color: ui.Color) void {
        const svg = switch (icon) {
            .new_note => line("M5 9V5a2 2 0 0 1 2-2h8l5 5v11a2 2 0 0 1-2 2H7m8-18v5h5M3 15h7m-3.5-3.5v7"),
            .new_folder => line("M3 19V6a2 2 0 0 1 2-2h5l2 3h7a2 2 0 0 1 2 2v10a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1Zm6-6h6m-3-3v6"),
            .sort => line("M6 21V3M2 7l4-4 4 4m1 4h5m-5 5h8m-8 5h11"),
            .star => line("m12 2 3 6 7 1-5 5 1 7-6-3-6 3 1-7-5-5 7-1z"),
            .search => line("M16 16l5 5M18 10a8 8 0 1 1-16 0 8 8 0 0 1 16 0z"),
            .sidebar => line("M4 3h16a1 1 0 0 1 1 1v16a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1Zm5 0v18m7-13-3 4 3 4"),
            .more => "<svg viewBox='0 0 24 24' fill='currentColor'>" ++
                "<circle cx='5' cy='12' r='2'/><circle cx='12' cy='12' r='2'/>" ++
                "<circle cx='19' cy='12' r='2'/></svg>",
            .empty => "<svg viewBox='0 0 64 64' stroke-linejoin='round'>" ++
                "<ellipse cx='32' cy='47' rx='30' ry='6' fill='currentColor' opacity='.13'/>" ++
                "<path d='M10 28 21 15h22l11 13v19a2 2 0 0 1-2 2H12a2 2 0 0 1-2-2z' " ++
                "fill='currentColor' fill-opacity='.10' stroke='currentColor' stroke-opacity='.65'/>" ++
                "<path d='M10 28h11l3 6h16l3-6h11M10 38h44' fill='none' " ++
                "stroke='currentColor' stroke-opacity='.65'/></svg>",
        };
        _ = ui.svg(c, .{
            .key = @tagName(icon),
            .bytes = svg,
            .size = size,
            .color = if (icon == .empty) null else color,
            .current = if (icon == .empty) color else null,
        });
    }
};

fn line(comptime path: []const u8) []const u8 {
    return "<svg viewBox='0 0 24 24' fill='none' stroke='currentColor' stroke-width='1.8' " ++
        "stroke-linecap='round' stroke-linejoin='round'><path d='" ++ path ++ "'/></svg>";
}
