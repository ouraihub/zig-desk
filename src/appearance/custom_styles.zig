//! A small declarative CSS subset for native roles. No browser, URL or script evaluation.
const std = @import("std");
const design = @import("zig_kit_design");
const Styles = design.theme.Styles;
const Roles = design.theme.Roles;
const ui = design.native.ui;
const controls = @import("../settings_controls.zig");
const eql = std.mem.eql;
const max_bytes = 16 * 1024;
const example = ":root {\n    --accent: #8b5cf6;\n    --primary: #6366f1;\n}";

pub const Action = enum { open, reload };

pub const State = struct {
    input: ui.TextBuffer = .{},
    applied: ?Styles = null,
    request: ?Action = null,
    note: []const u8 = "",
    problem: []const u8 = "",

    pub fn folderRow(s: *State, c: *ui.Context, r: Roles, saves: bool, width: f32) void {
        const group = ui.div(c).wFull().px(14).py(12).gap(10);
        defer group.end();
        if (width < 500) _ = group.column() else _ = group.row().itemsCenter();
        {
            const label = ui.div(c).column().grow().gap(3);
            defer label.end();
            ui.text(c, "自定义主题", .{ .size = 13, .color = r.text_default });
            controls.note(c, r, if (s.note.len == 0)
                "导入 themes/custom.css 后点击应用。支持 :root 的 --accent、--primary、--paper、--ink（#RRGGBB），以及 #write h1 的 letter-spacing（-2～8px）。"
            else
                s.note);
        }
        const buttons = ui.div(c).row().gap(6);
        defer buttons.end();
        for ([_]Action{ .open, .reload }, [_][]const u8{ "打开主题文件夹", "重新加载" }) |action, name| {
            if (ui.button(c, name, .{ .size = 12, .disabled = !saves, .focusable = true }).clicked)
                s.request = action;
        }
    }

    /// Called by the host outside the render pass. Only read the named file in the data root.
    pub fn run(s: *State, root: std.Io.Dir, io: std.Io) void {
        const action = s.request orelse return;
        s.request = null;
        s.note = s.perform(root, io, action) catch |err| switch (err) {
            error.FileNotFound => "未找到 themes/custom.css。",
            error.InvalidFile => "请使用不超过 16 KiB 的 UTF-8 CSS 文件。",
            else => "无法打开主题文件夹或文件，请检查权限后重试。",
        };
    }

    pub fn queueFailed(s: *State) void {
        s.request = null;
        s.note = "无法调度主题操作，请重试。";
    }

    fn perform(s: *State, root: std.Io.Dir, io: std.Io, action: Action) ![]const u8 {
        root.createDir(io, "themes", .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const dir = try root.openDir(io, "themes", .{ .follow_symlinks = false });
        defer dir.close(io);
        if (action == .open) {
            var path: [std.fs.max_path_bytes]u8 = undefined;
            const n = try dir.realPath(io, &path);
            if (!design.native.shell.openPath(path[0..n])) return error.OpenFailed;
            return "已打开主题文件夹。将样式保存为 custom.css。";
        }
        const file = try dir.openFile(io, "custom.css", .{ .follow_symlinks = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size > max_bytes) return error.InvalidFile;
        var bytes: [max_bytes]u8 = undefined;
        const n = try file.readPositionalAll(io, &bytes, 0);
        const css = if (std.mem.startsWith(u8, bytes[0..n], "\xef\xbb\xbf")) bytes[3..n] else bytes[0..n];
        if (n != stat.size or !std.unicode.utf8ValidateSlice(css) or
            std.mem.findScalar(u8, css, 0) != null) return error.InvalidFile;
        s.input.set(css);
        if (!eql(u8, s.input.text(), css)) return error.OutOfMemory;
        s.problem = "";
        return "已载入 custom.css，确认后请在「自定义 CSS」中应用。";
    }

    pub fn editor(s: *State, c: *ui.Context, p: *design.theme.Appearance, r: Roles, width: f32) void {
        const view = @import("appearance_view.zig");
        const state = c.state(struct { expanded: bool = false }, "css-size");
        {
            const head = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            defer head.end();
            view.title(c, r, 6, "自定义 CSS", "高级自定义样式", width - 44);
            const expand = ui.div(c).size(24, 21).center().control();
            defer expand.end();
            const hit = view.interact(c, expand, .button, "展开样式编辑器", state.expanded, r.accent);
            if (hit.clicked) state.expanded = !state.expanded;
            ui.text(c, if (state.expanded) "↙" else "↗", .{ .size = 15, .color = r.text_muted });
        }
        if (s.applied == null or !std.meta.eql(s.applied.?, p.styles)) {
            format(&s.input, p.styles) catch {
                ui.text(c, "无法载入已保存的样式。", .{ .color = r.danger });
                return;
            };
            s.applied = p.styles;
            s.problem = "";
        }
        const lines: u8 = if (state.expanded) 14 else 7;
        {
            const editor_box = ui.div(c).row().wFull().p(8).gap(8).rounded(7).border(r.border_muted)
                .bg(r.workspace_bg).clip();
            defer editor_box.end();
            const lh = c.text.font(.{ .size = 12 }).lineHeight();
            const gutter = ui.div(c).column().w(19);
            const count = @min(lines, 1 + std.mem.countScalar(u8, s.input.text(), '\n'));
            for (0..count) |i| ui.text(c, c.print("{d}", .{i + 1}), .{
                .size = 11,
                .mono = true,
                .line_height = lh,
                .color = r.text_subtle,
            });
            gutter.end();
            ui.div(c).w(1).h(lh * @as(f32, @floatFromInt(lines))).bg(r.border_muted).end();
            const input = ui.div(c).column().grow().minW(0);
            defer input.end();
            ui.key(c, "custom-css");
            const field = ui.textArea(c, &s.input, .{
                .placeholder = "输入 :root { --accent: #8b5cf6 }",
                .size = 12,
                .min_lines = lines,
                .max_lines = lines,
                .submit_on_return = false,
                .color = r.text_default,
                .caret_color = r.accent,
            });
            if (field.focused) _ = editor_box.border(r.accent);
            if (field.changed) {
                const composing = if (c.focused_text) |t| t.marked != null else false;
                if (!composing) s.apply(p);
            }
        }
        const foot = ui.div(c).row().wFull().itemsCenter().gap(7);
        defer foot.end();
        const info = ui.div(c).column().grow().minW(0);
        ui.text(c, if (s.problem.len > 0) s.problem else "支持 --accent、--primary、--paper、--ink。有效样式即时生效。", .{
            .size = 11,
            .color = if (s.problem.len > 0) r.danger else r.text_muted,
            .wrap = true,
        });
        info.end();
        if (ui.button(c, "重置", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
            s.input.clear();
            s.apply(p);
            c.changed = true;
        }
        if (ui.button(c, "应用", .{ .size = 11, .focusable = true }).clicked) {
            s.apply(p);
            c.changed = true;
        }
    }

    fn apply(s: *State, p: *design.theme.Appearance) void {
        p.styles = parse(s.input.text()) catch {
            s.problem = "样式未生效，请检查变量、颜色与字距。";
            return;
        };
        s.applied = p.styles;
        s.problem = "";
    }
};

fn format(input: *ui.TextBuffer, styles: Styles) !void {
    var buf: [192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    inline for (.{ "accent", "primary", "paper", "ink" }) |key| {
        if (@field(styles, key)) |value|
            try writer.print(":root {{ --{s}: #{x:0>6}; }}\n", .{ key, value });
    }
    if (styles.heading_spacing != 0)
        try writer.print("#write h1 {{ letter-spacing: {d}px; }}", .{styles.heading_spacing});
    input.set(writer.buffered());
    if (!eql(u8, input.text(), writer.buffered())) return error.OutOfMemory;
}

fn trim(v: []const u8) []const u8 {
    return std.mem.trim(u8, v, " \t\r\n");
}

fn parse(css: []const u8) error{InvalidStyle}!Styles {
    if (css.len > max_bytes) return error.InvalidStyle;
    var rest = trim(css);
    var out: Styles = .{};
    while (rest.len > 0) {
        const l = std.mem.findScalar(u8, rest, '{') orelse return error.InvalidStyle;
        const selector = trim(rest[0..l]);
        const root = eql(u8, selector, ":root");
        if (!root and !eql(u8, selector, "#write h1")) return error.InvalidStyle;
        rest = rest[l + 1 ..];
        const end = std.mem.findScalar(u8, rest, '}') orelse return error.InvalidStyle;
        var fields = std.mem.splitScalar(u8, rest[0..end], ';');
        rest = trim(rest[end + 1 ..]);
        while (fields.next()) |declaration| {
            if (trim(declaration).len == 0) continue;
            const colon = std.mem.findScalar(u8, declaration, ':') orelse return error.InvalidStyle;
            const key = trim(declaration[0..colon]);
            const val = trim(declaration[colon + 1 ..]);
            if (root) {
                if (val.len != 7 or val[0] != '#') return error.InvalidStyle;
                for (val[1..]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidStyle;
                const color = std.fmt.parseInt(u24, val[1..], 16) catch return error.InvalidStyle;
                if (eql(u8, key, "--accent")) {
                    out.accent = color;
                } else if (eql(u8, key, "--primary")) {
                    out.primary = color;
                } else if (eql(u8, key, "--paper")) {
                    out.paper = color;
                } else if (eql(u8, key, "--ink")) {
                    out.ink = color;
                } else return error.InvalidStyle;
            } else {
                if (!eql(u8, key, "letter-spacing")) return error.InvalidStyle;
                const raw = if (std.mem.endsWith(u8, val, "px")) val[0 .. val.len - 2] else if (eql(u8, val, "0")) val else return error.InvalidStyle;
                const n = std.fmt.parseInt(i8, raw, 10) catch return error.InvalidStyle;
                if (n < -2 or n > 8) return error.InvalidStyle;
                out.heading_spacing = n;
            }
        }
    }
    return out;
}

test "CSS accepts native tokens, refuses unsupported declarations and round-trips" {
    const expect = std.testing.expectEqual;
    const sample = try parse(example);
    try expect(@as(?u24, 0x8b5cf6), sample.accent);
    try expect(@as(?u24, 0x6366f1), sample.primary);
    const styles = try parse(":root{--paper:#001234;--ink:#FFFFFF} #write h1{letter-spacing:2px}");
    var buffer: ui.TextBuffer = .{};
    defer buffer.deinit();
    try format(&buffer, styles);
    try expect(styles, try parse(buffer.text()));
    var state: State = .{};
    defer state.input.deinit();
    var appearance: design.theme.Appearance = .{ .styles = styles };
    state.input.set(":root { --accent: #8b5cf6; --primary: #6 }");
    state.apply(&appearance);
    try expect(styles, appearance.styles);
    try std.testing.expect(state.problem.len != 0);
    state.input.set(example);
    state.apply(&appearance);
    try expect(sample, appearance.styles);
    try expect(ui.Color.hex(0x6366f1), appearance.roles(false).primary_bg);
    try expect(@as(usize, 0), state.problem.len);
    for ([_][]const u8{ ":root{--accent:#123456;other:bad}", ":root{--ink:#01234g}", "#write h1{letter-spacing:9px}", ":root{--paper:url(test)}", ":root{" }) |bad|
        try std.testing.expectError(error.InvalidStyle, parse(bad));
}

test "theme reload is isolated and never writes the original file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: State = .{};
    defer s.input.deinit();
    const io = std.testing.io;
    try std.testing.expectError(error.FileNotFound, s.perform(tmp.dir, io, .reload));
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/custom.css", .data = example });
    _ = try s.perform(tmp.dir, io, .reload);
    try std.testing.expectEqualStrings(example, s.input.text());
}
