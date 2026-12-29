//! "模型设置" dialog, after LumaDesk `model_editor` inside `form_body`: a 400-wide modal with a
//! fixed title and footer around a scrolling form. Saving and errors belong to the host.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const Editor = @import("editor.zig").Editor;
const Draft = @import("draft.zig").Draft;
const route = @import("route_dialog.zig");
const chips = @import("model_chips.zig");
const parts = @import("model_dialog_parts.zig");
const ms = @import("store").model_catalog.settings;
const catalog = @import("store").model_catalog;

pub const width = 400;
const dialog_layer = 11;
// Keep the overlay's 10-point hit strip outside the form, even while dragging.
const scrollbar_gutter = space.sm;

pub const State = struct { trigger: u64, initial_focus: bool = true };

pub fn draw(e: *Editor, c: *ui.Context, r: Roles) ?Editor.Intent {
    const state = if (e.model_dialog) |*s| s else return null;
    const d = if (e.draft) |*draft| draft else return null;
    const busy = e.pending != null;
    const protocol = if (e.activeRoute()) |line| line.protocol else .openai_chat;
    if (!busy and !d.fields.purpose_open and route.escape(c)) {
        e.dismissModel();
        c.changed = true;
        return null;
    }
    ui.key(c, "model-dialog-shade");
    const shade = ui.div(c).fixed().size(c.size.w, c.size.h).layer(dialog_layer - 1)
        .bg(ui.Color.black.alpha(0.5));
    _ = shade.interaction();
    shade.end();
    const w = @min(width, c.size.w - 2 * space.sm);
    const body_h = @max(120, c.size.h - 2 * space.lg - 120);
    ui.key(c, c.print("model-dialog-{d}", .{e.generation}));
    const panel = ui.div(c).fixed().offset((c.size.w - w) / 2, space.lg).layer(dialog_layer)
        .column().w(w).p(space.md).gap(space.md).rounded(8).border(r.border_muted).bg(r.elevated_bg)
        .shadow(.{ .color = c.theme.shadow, .blur = 16, .y = 6 });
    defer panel.end();
    _ = panel.interaction();
    route.title(c, r, "模型设置");
    var pick: ?ui.Interaction = null;
    var copy = false;
    {
        ui.scroll(c, .{
            .width = .fill,
            .max_height = body_h,
            .padding = .{ .right = scrollbar_gutter },
            .gap = space.md,
            .scrollbar = .{ .overlay = r.border_strong },
        });
        defer ui.end(c);
        if (state.initial_focus and !busy) {
            if (d.existing) d.fields.name.focus() else d.id.focus();
            state.initial_focus = false;
        }
        const form_width = w - 2 * space.md - scrollbar_gutter;
        if (body(c, r, d, protocol, form_width, busy, &copy, e)) |p| pick = p;
    }
    const issue = problem(c, d, d.id.text());
    if (issue.len != 0) ui.text(c, issue, .{ .size = 12, .color = r.danger, .wrap = true });
    route.notice(e, c, r);
    {
        const row = route.footer(c);
        defer row.end();
        ui.spacer(c);
        if (route.action(c, r, "取消", .default, busy).clicked) {
            e.dismissModel();
            c.changed = true;
            return null;
        }
        if (route.action(c, r, "保存", .primary, busy or issue.len != 0).clicked) return .save;
    }
    if (pick) |p| if (!busy) parts.purposeList(c, &d.fields, p);
    if (copy) return .{ .copy_text = d.id.text() };
    return null;
}

/// The first reason saving is refused, in LumaDesk's wording; empty when it may save.
fn problem(c: *ui.Context, d: *const Draft, id: []const u8) []const u8 {
    if (!catalog.route_url.validId(id, catalog.max_id_bytes))
        return "模型 ID 须为 1–512 字节，且不含首尾空白或控制字符";
    return switch (d.fields.parse()) {
        .bad => |b| if (b.tier) |i|
            c.print("第 {d} 档 · {s}：请输入有效数字", .{ i + 1, b.field })
        else
            c.print("{s}：请输入正整数", .{b.field}),
        .ok => |s| if (ms.check(s, id)) |issue| switch (issue) {
            .label => "模型名称和分组最多 80 个字符，且不含控制字符",
            .zero_limit => "上下文、输入和输出上限必须大于零",
            .input_over_context => "最大输入不能超过上下文窗口",
            .output_over_context => "输出上限（默认 4096）必须小于上下文窗口",
            .chat_only => "推理、工具和聊天计费只适用于聊天模型",
            .efforts => "推理强度不能为空或含不支持的档位",
            .pricing => "价格须为 USD/CNY、0 起始升序的 1 至 8 档，单价须为 0 至 1000000 的有限数值",
        } else "",
    };
}

fn body(c: *ui.Context, r: Roles, d: *Draft, protocol: ms.Protocol, avail: f32, busy: bool, copy: *bool, e: *Editor) ?ui.Interaction {
    const f = &d.fields;
    {
        const group = route.fieldGroup(c, r, "模型 ID");
        defer group.end();
        const box = route.surface(c, r).row().itemsCenter().gap(space.xxs);
        defer box.end();
        const field = ui.div(c).column().grow().minW(0);
        if (d.existing or busy) {
            ui.text(c, d.id.text(), .{ .size = 12, .color = r.text_muted, .truncate = .ellipsis });
        } else {
            ui.key(c, "model-id");
            if (ui.textField(c, &d.id, .{ .placeholder = "模型 ID", .bare = true, .width = .fill, .size = 12 }).focused)
                _ = box.border(r.accent);
        }
        field.end();
        copy.* = chips.chip(c, r, "copy-id", "", .{ .label = "复制模型 ID", .icon = .copy, .tooltip = "复制模型 ID" });
    }
    text(c, r, "模型名称", "留空使用模型 ID", &f.name, busy);
    text(c, r, "分组名称", "留空自动分组", &f.group, busy);
    const pick = parts.purpose(c, r, f, busy);
    if (chips.chip(c, r, "more", "更多设置", .{ .on = f.more, .icon = if (f.more) .chevron_up else .chevron_down }))
        f.more = !f.more;
    if (!f.more) return pick;
    const id = d.id.text();
    parts.classification(c, r, f, id, protocol, avail);
    parts.limits(c, r, f, id, avail, busy);
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(space.xs);
        defer row.end();
        ui.text(c, "支持流式输出", .{ .size = 13, .color = r.text_default });
        ui.spacer(c);
        const on = f.s.supports_streaming orelse true;
        if (@import("controls.zig").accentSwitch(c, "支持流式输出", on, busy)) f.s.supports_streaming = !on;
    }
    if (f.s.model_type == .chat) parts.pricing(c, r, f, id, avail, busy) catch {
        e.problem = .{ .code = .memory };
    };
    return pick;
}

fn text(c: *ui.Context, r: Roles, title: []const u8, hint: []const u8, buffer: *ui.TextBuffer, busy: bool) void {
    const group = route.fieldGroup(c, r, title);
    defer group.end();
    const box = route.surface(c, r);
    defer box.end();
    ui.key(c, "input");
    if (busy) {
        ui.text(c, buffer.text(), .{ .size = 12, .color = r.text_muted });
        return;
    }
    const node: u32 = @intCast(c.nodes.items.len);
    const result = ui.textField(c, buffer, .{ .placeholder = hint, .bare = true, .width = .fill, .size = 12 });
    // The accessible name is the caption, not the placeholder.
    for (c.a11y_items.items) |*item| if (item.node_index >= node and item.role == .text_field) {
        item.label = title;
    };
    if (result.focused) _ = box.border(r.accent);
}
