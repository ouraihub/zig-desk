//! Launcher destinations and their native toolbar icons.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const svg_start = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' " ++
    "fill='none' stroke='currentColor' stroke-width='2' stroke-linecap='round' " ++
    "stroke-linejoin='round'>";

pub const Page = enum {
    launchpad,
    chat,
    work,
    notes,
    knowledge,
    translation,

    pub fn title(page: Page) []const u8 {
        return switch (page) {
            .launchpad => "启动台",
            .chat => "对话",
            .work => "工作",
            .notes => "笔记",
            .knowledge => "知识库",
            .translation => "翻译",
        };
    }

    pub fn content(
        page: Page,
        c: *ui.Context,
        appearance: design.theme.Appearance,
        roles: design.theme.Roles,
        width: f32,
        system_dark: bool,
    ) void {
        if (page == .notes) {
            @import("appearance/reading_options.zig").preview(c, appearance, roles, width, system_dark);
        } else {
            design.pageHeading(c, roles, page.title(), "应用业务尚未接入。");
        }
    }

    pub fn drawIcon(page: Page, c: *ui.Context, size: f32) void {
        switch (page) {
            .launchpad => ui.icon(c, "square.grid.2x2", .{ .size = size }),
            .work => ui.icon(c, "terminal", .{ .size = size }),
            .notes => ui.icon(c, "doc.text", .{ .size = size }),
            .translation => ui.icon(c, "globe", .{ .size = size }),
            .chat => _ = ui.svg(c, .{
                .key = "launcher-robot",
                .bytes = svg_start ++
                    "<rect x='4' y='8' width='16' height='12' rx='2'/>" ++
                    "<path d='M12 8V4H9 M2 13H4 M20 13H22 M9 13V15 M15 13V15'/>" ++
                    "</svg>",
                .size = size,
                .color = c.theme.text,
            }),
            .knowledge => _ = ui.svg(c, .{
                .key = "launcher-open-book",
                .bytes = svg_start ++
                    "<path d='M12 6C9 4 5 4 3 5V19C6 18 9 18 12 20" ++
                    "C15 18 18 18 21 19V5C19 4 15 4 12 6V20'/>" ++
                    "</svg>",
                .size = size,
                .color = c.theme.text,
            }),
        }
    }
};
