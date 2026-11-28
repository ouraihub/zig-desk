//! Route settings, following LumaDesk's compact provider form.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const catalog = @import("store").model_catalog;
const route_url = catalog.route_url;
const Draft = @import("draft.zig").Draft;
const compact = @import("controls.zig").compact;
const settings = @import("../settings_controls.zig");
const Editor = @import("editor.zig").Editor;

const max_width = 640;
const max_body_height = 380;
const corner = 8;
const field_corner = settings.field_radius;
const field_height = settings.field_height;
const label_gap = 4;
const dialog_layer = 11;
const backdrop_layer = dialog_layer - 1;
const protocols = [_]catalog.Protocol{ .openai_chat, .openai_responses, .anthropic_messages };

pub const State = struct {
    trigger: u64,
    list: bool = false,
    initial_focus: bool = true,
};

pub fn draw(e: *Editor, c: *ui.Context, r: Roles, left: f32, top: f32) ?Editor.Intent {
    const state = if (e.route_dialog) |*s| s else return null;
    const busy = e.pending != null;
    if (!busy and !state.list and escape(c)) {
        e.dismissRouteDialog();
        c.changed = true;
        return null;
    }
    ui.key(c, "route-dialog-shade");
    const shade = ui.div(c).fixed().size(c.size.w, c.size.h).layer(backdrop_layer)
        .bg(ui.Color.black.alpha(0.5));
    _ = shade.interaction();
    shade.end();
    const width = @min(max_width, c.size.w - left - 2 * space.sm);
    const body_limit = @min(max_body_height, @max(100, c.size.h - top - 2 * space.sm - 72));
    ui.key(c, c.print("route-dialog-{d}", .{e.generation}));
    const panel = ui.div(c).fixed().offset(left + (c.size.w - left - width) / 2, top)
        .layer(dialog_layer).column().w(width).p(space.sm).gap(space.sm)
        .rounded(corner).border(r.border_muted).bg(r.elevated_bg)
        .shadow(.{ .color = c.theme.shadow, .blur = 16, .y = 6 });
    defer panel.end();
    _ = panel.interaction();
    if (e.confirmation) |ref| {
        title(c, r, "删除线路？");
        ui.text(c, "将永久删除此线路及模型与密钥。", .{
            .size = 12,
            .color = r.text_muted,
            .wrap = true,
        });
        notice(e, c, r);
        const row = footer(c);
        defer row.end();
        ui.spacer(c);
        const cancel = action(c, r, "取消", .default, busy);
        if (state.initial_focus and !busy) {
            c.focus = cancel.id;
            state.initial_focus = false;
            c.changed = true;
        }
        if (cancel.clicked) {
            e.dismissRouteDialog();
            c.changed = true;
        }
        if (action(c, r, "确认删除", .danger, busy).clicked) return .{ .delete = ref };
        return null;
    }
    const d = if (e.draft) |*draft| draft else return null;
    title(c, r, "线路设置");
    const pick = form(c, r, e, d, state, body_limit, busy);
    defer if (!busy and e.route_dialog != null and e.confirmation == null) {
        protocolList(c, &d.protocol, &state.list, pick);
    };
    const row = footer(c);
    defer row.end();
    if (d.existing and action(c, r, "删除线路…", .danger, busy).clicked) {
        if (e.activeRoute()) |line| {
            e.confirm(.{ .kind = .endpoint, .id = line.id, .parent = line.provider_id });
            e.closeDraft();
            state.initial_focus = true;
            state.list = false;
            c.changed = true;
        }
        return null;
    }
    ui.spacer(c);
    if (action(c, r, "取消", .default, busy).clicked) {
        e.dismissRouteDialog();
        c.changed = true;
        return null;
    }
    if (action(c, r, "保存", .primary, busy).clicked) return .save;
    return null;
}

fn form(c: *ui.Context, r: Roles, e: *Editor, d: *Draft, state: *State, body_limit: f32, busy: bool) ui.Interaction {
    ui.scroll(c, .{
        .width = .fill,
        .max_height = body_limit,
        .gap = space.md,
        .scrollbar = .{ .overlay = r.border_strong },
    });
    defer ui.end(c);
    if (state.initial_focus and !busy) {
        d.name.focus();
        state.initial_focus = false;
    }
    field(c, r, "线路名称", &d.name, busy);
    field(c, r, "API 地址", &d.secondary, busy);
    const pick = protocol(c, r, d.protocol, &state.list, busy);
    requestLine(c, r, d.secondary.text(), d.protocol, false);
    notice(e, c, r);
    return pick;
}

fn field(c: *ui.Context, r: Roles, label: []const u8, buffer: *ui.TextBuffer, busy: bool) void {
    const group = fieldGroup(c, r, label);
    defer group.end();
    const box = surface(c, r);
    defer box.end();
    ui.key(c, label);
    if (busy) {
        ui.text(c, buffer.text(), .{ .size = 12, .color = r.text_muted });
        return;
    }
    const result = ui.textField(c, buffer, .{
        .placeholder = label,
        .bare = true,
        .width = .fill,
        .size = 12,
    });
    if (result.focused) _ = box.border(r.accent);
}

pub fn protocol(c: *ui.Context, r: Roles, value: catalog.Protocol, open: *bool, busy: bool) ui.Interaction {
    const group = fieldGroup(c, r, "协议");
    defer group.end();
    ui.key(c, "route-protocol");
    const text = protocolName(value);
    const node: u32 = @intCast(c.nodes.items.len);
    const pick = compact(c, text, "协议", .{
        .full_width = true,
        .icon_after = "chevron.down",
        .disabled = busy,
        .selected = open.*,
    });
    c.node(node).style.justify = .space_between;
    c.node(node).style.background = r.workspace_bg;
    c.node(node).style.radius = field_corner;
    c.node(node).style.shadow = null;
    if (pick.clicked) {
        open.* = !open.*;
        c.changed = true;
    }
    return pick;
}

pub fn protocolList(c: *ui.Context, current: *catalog.Protocol, open: *bool, pick: ui.Interaction) void {
    if (!open.*) return;
    if (escape(c)) {
        open.* = false;
        c.focus = pick.id;
        c.changed = true;
        return;
    }
    const anchor = pick.rect orelse return;
    const popup = kit.popover(c, "route-protocol-list", open, anchor, .{
        .width = anchor.w,
        .padding = space.xxs,
    }) orelse return;
    defer popup.end();
    if (!open.*) return;
    for (protocols) |value| {
        ui.key(c, @tagName(value));
        if (compact(c, protocolName(value), "", .{
            .variant = .ghost,
            .full_width = true,
            .selected = value == current.*,
        }).clicked) {
            current.* = value;
            open.* = false;
            c.focus = pick.id;
            c.changed = true;
        }
    }
}

fn protocolName(value: catalog.Protocol) []const u8 {
    return switch (value) {
        .openai_chat => "OpenAI Chat",
        .openai_responses => "OpenAI Responses",
        .anthropic_messages => "Anthropic Messages",
    };
}

pub fn requestLine(c: *ui.Context, r: Roles, base: []const u8, protocol_value: catalog.Protocol, show_protocol: bool) void {
    const clean = std.mem.trim(u8, base, " \t\r\n");
    const style: ui.TextStyle = .{ .size = 11, .mono = true, .wrap = true, .color = r.text_subtle };
    if (route_url.modelListParts(clean, protocol_value)) |parts| {
        ui.textf(c, style, "{s}{s}GET {s}{s}", .{
            if (show_protocol) protocolName(protocol_value) else "",
            if (show_protocol) " · " else "",
            parts[0],
            parts[1],
        });
    } else {
        ui.text(c, if (clean.len == 0) "请输入 API 地址" else "API 地址无效", style);
    }
}

pub fn notice(e: *Editor, c: *ui.Context, r: Roles) void {
    if (e.pending != null) {
        ui.text(c, "正在保存…", .{ .size = 12, .color = r.text_muted });
    } else if (e.problem) |problem| {
        ui.text(c, problem.code.message(), .{ .size = 12, .color = r.danger, .wrap = true });
        if (problem.trace) |trace| ui.textf(c, .{ .size = 11, .wrap = true }, "{s} · TraceId: {s}", .{ @tagName(problem.code), &trace });
    }
}

pub fn title(c: *ui.Context, r: Roles, label: []const u8) void {
    const node: u32 = @intCast(c.nodes.items.len);
    ui.text(c, label, .{ .size = 14, .weight = .semibold, .color = r.text_default });
    ui.access.describe(c, node, .{ .role = .static_text, .label = label, .header = true });
}

pub fn fieldGroup(c: *ui.Context, r: Roles, label: []const u8) ui.Div {
    ui.key(c, label);
    const group = ui.div(c).column().wFull().gap(label_gap);
    ui.text(c, label, .{ .size = 12, .color = r.text_muted });
    return group;
}
pub fn surface(c: *ui.Context, r: Roles) ui.Div {
    return settings.surface(c, r);
}

pub fn footer(c: *ui.Context) ui.Div {
    return ui.div(c).row().wFull().itemsCenter().gap(space.xs);
}

pub fn action(c: *ui.Context, r: Roles, label: []const u8, variant: kit.Variant, busy: bool) ui.Interaction {
    ui.key(c, label);
    const node: u32 = @intCast(c.nodes.items.len);
    const pressed = compact(c, label, "", .{ .variant = variant, .disabled = busy });
    const style = &c.node(node).style;
    style.radius = field_corner;
    style.shadow = null;
    if (variant == .default and !pressed.hovered) style.background = r.workspace_bg;
    return pressed;
}

pub fn escape(c: *ui.Context) bool {
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) return true;
    if (c.input.key != .escape) return false;
    c.input.key = null;
    return true;
}
