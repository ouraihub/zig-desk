//! Provider creation form; writes and file selection are host intents.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const creation = @import("store").model_catalog.creation;
const avatar = @import("provider_avatar.zig");
const route = @import("route_dialog.zig");
const Editor = @import("editor.zig").Editor;
const Draft = @import("draft.zig").Draft;
const compact = @import("controls.zig").compact;
const presets = @import("store").model_catalog.presets;

const width = 576;
const avatar_size = 76;
const form_gap = 18;
const vertical_chrome = 152;
const trim_chars = " \t\r\n";
const preset_label = "从预设创建（可选）";

pub const State = struct {
    trigger: u64,
    allocator: std.mem.Allocator,
    choice: creation.Avatar = .initial,
    search: ui.TextBuffer = .{},
    picker_open: bool = false,
    protocol_open: bool = false,
    more_open: bool = false,
    preset_open: bool = false,
    selected_preset: ?presets.Preset = null,

    fn applyPreset(s: *State, d: *Draft, preset: presets.Preset) error{OutOfMemory}!void {
        const address = std.mem.trim(u8, d.secondary.text(), trim_chars);
        const previous = if (s.selected_preset) |old| old.base_url else "";
        if (address.len == 0 or std.mem.eql(u8, address, previous)) {
            if (d.secondary.replace(0, d.secondary.text().len, preset.base_url) != preset.base_url.len)
                return error.OutOfMemory;
            d.secondary.want_caret = preset.base_url.len;
        }
        d.protocol = preset.protocol;
        s.selected_preset = preset;
    }

    pub fn setAvatar(s: *State, choice: creation.Avatar) void {
        if (s.choice == .image) s.allocator.free(s.choice.image);
        s.choice = choice;
    }

    pub fn deinit(s: *State) void {
        s.setAvatar(.initial);
        s.search.deinit();
    }

    pub fn form(s: *const State, d: *const Draft) creation.Form {
        return .{
            .name = std.mem.trim(u8, d.name.text(), trim_chars),
            .base_url = std.mem.trim(u8, d.secondary.text(), trim_chars),
            .secret = d.keyText(),
            .protocol = d.protocol,
            .avatar = s.choice,
        };
    }
};

pub fn draw(e: *Editor, c: *ui.Context, r: Roles) ?Editor.Intent {
    const s = if (e.provider_dialog) |*state| state else return null;
    const d = if (e.draft) |*draft| draft else return null;
    const busy = e.pending != null;
    if (route.escape(c)) {
        if (!busy) {
            if (s.picker_open or s.protocol_open or s.preset_open) {
                s.picker_open = false;
                s.protocol_open = false;
                s.preset_open = false;
            } else {
                e.dismissProvider();
                c.changed = true;
                return null;
            }
            c.changed = true;
        }
        c.input.shortcut = null;
        c.input.key = null;
    }
    var open = true;
    const dialog = kit.dialog(c, c.print("provider-create-{d}", .{e.generation}), &open, .{
        .title = "添加自定义提供商",
        .width = width,
        .overlay_closable = false,
        .close_button = !busy,
        .ok = "",
        .cancel = "",
    }) orelse return null;
    defer _ = dialog.end();
    if (!open) {
        e.dismissProvider();
        return null;
    }
    const entry = s.form(d);
    var avatar_trigger: ui.Interaction = undefined;
    var protocol_trigger: ui.Interaction = undefined;
    var preset_trigger: ?ui.Interaction = null;
    var pick_file = false;
    {
        const body = ui.scrollBox(c, .{
            .width = .fill,
            .max_height = @max(120, c.size.h - vertical_chrome),
            .gap = form_gap,
            .scrollbar = .{ .overlay = r.border_strong },
        }, "provider-form");
        defer ui.end(c);
        {
            const section = ui.div(c).column().wFull().itemsCenter().gap(space.xs).py(space.xxs);
            defer section.end();
            avatar.draw(c, r, entry.name, s.choice, avatar_size);
            const actions = ui.div(c).row().gap(space.xxs).itemsCenter();
            defer actions.end();
            pick_file = compact(c, "图片上传", "", .{ .disabled = busy }).clicked;
            avatar_trigger = compact(c, "内置头像", "", .{
                .disabled = busy,
                .selected = s.picker_open,
            });
            if (avatar_trigger.clicked) {
                s.picker_open = !s.picker_open;
                s.protocol_open = false;
                s.preset_open = false;
                if (s.picker_open) s.search.focus();
                c.changed = true;
            }
            if (compact(c, "重置头像", "", .{ .disabled = busy or s.choice == .initial }).clicked) {
                s.setAvatar(.initial);
                c.changed = true;
            }
        }
        field(c, "提供商名称", "例如 OpenAI", &d.name, true, busy);
        {
            const group = kit.field(c, "API 密钥", .{});
            _ = group.box.wFull();
            defer group.end();
            if (!busy) _ = d.password(c, .{ .placeholder = "输入 API 密钥（可选）", .width = .fill });
        }
        {
            const box = ui.div(c).column().wFull().gap(space.xs);
            defer box.end();
            ui.text(c, "端点设置", .{ .size = 14, .weight = .semibold, .color = r.text_default });
            protocol_trigger = route.protocol(c, r, d.protocol, &s.protocol_open, busy);
            if (protocol_trigger.clicked) {
                s.picker_open = false;
                s.preset_open = false;
            }
            field(c, "API 地址", "Base URL：https://example.com", &d.secondary, false, busy);
            if (entry.base_url.len != 0) route.requestLine(c, r, entry.base_url, d.protocol, false);
            if (entry.secret.len != 0 and entry.base_url.len == 0) {
                ui.text(c, "填写 API 地址后才能保存密钥。", .{ .size = 12, .color = r.danger });
            }
        }
        preset_trigger = moreSettings(c, r, s, body, busy);
    }
    route.notice(e, c, r);
    {
        const actions = ui.div(c).row().wFull().justifyEnd().gap(space.xs);
        defer actions.end();
        if (compact(c, "取消", "", .{ .disabled = busy }).clicked) {
            e.dismissProvider();
            c.changed = true;
            return null;
        }
        const missing = entry.name.len == 0 or (entry.secret.len != 0 and entry.base_url.len == 0);
        if (compact(c, "添加", "", .{ .variant = .primary, .disabled = busy or missing }).clicked) {
            c.changed = true;
            return .create_provider;
        }
    }
    if (pick_file) {
        s.picker_open = false;
        s.protocol_open = false;
        s.preset_open = false;
        c.changed = true;
        return .pick_provider_image;
    }
    if (!busy) {
        route.protocolList(c, &d.protocol, &s.protocol_open, protocol_trigger);
        if (avatar.picker(c, r, &s.picker_open, &s.search, avatar_trigger)) |id| {
            s.setAvatar(.{ .builtin = id });
        }
        if (preset_trigger) |trigger| {
            if (pickPreset(c, s, trigger)) |preset| {
                s.applyPreset(d, preset) catch {
                    e.problem = .{ .code = .memory };
                    return null;
                };
                e.problem = null;
            }
        }
    }
    return null;
}

fn field(c: *ui.Context, label: []const u8, placeholder: []const u8, value: *ui.TextBuffer, required: bool, busy: bool) void {
    ui.key(c, label);
    const group = kit.field(c, label, .{ .required = required });
    _ = group.box.wFull();
    defer group.end();
    if (busy) {
        ui.text(c, value.text(), .{ .wrap = true });
    } else {
        _ = ui.textField(c, value, .{ .placeholder = placeholder, .width = .fill, .size = 13 });
    }
}

fn moreSettings(c: *ui.Context, r: Roles, s: *State, body: u64, busy: bool) ?ui.Interaction {
    const section = ui.div(c).column().wFull().gap(space.xs);
    defer section.end();
    ui.div(c).wFull().h(design.tokens.layout.border).bg(r.border_muted).end();
    const node: u32 = @intCast(c.nodes.items.len);
    const more = compact(c, "更多设置", "", .{
        .variant = .ghost,
        .full_width = true,
        .icon_after = if (s.more_open) "chevron.up" else "chevron.down",
        .selected = s.more_open,
        .disabled = busy,
    });
    c.node(node).style.justify = .space_between;
    if (more.clicked) {
        s.more_open = !s.more_open;
        s.preset_open = false;
        if (s.more_open) ui.scrollToEnd(c, body);
    }
    if (!s.more_open) return null;
    ui.text(c, preset_label, .{ .size = 13, .color = r.text_default });
    ui.text(c, "按预设建立独立服务商，API 地址和密钥可单独配置。", .{
        .size = 12,
        .color = r.text_muted,
        .wrap = true,
    });
    const select_node: u32 = @intCast(c.nodes.items.len);
    const select = compact(c, if (s.selected_preset) |preset| preset.name else "选择服务商预设…", preset_label, .{
        .full_width = true,
        .icon_after = "chevron.down",
        .disabled = busy,
        .selected = s.preset_open,
    });
    c.node(select_node).style.justify = .space_between;
    if (select.clicked) {
        s.preset_open = !s.preset_open;
        s.picker_open = false;
        s.protocol_open = false;
    }
    return select;
}

fn pickPreset(c: *ui.Context, s: *State, trigger: ui.Interaction) ?presets.Preset {
    if (!s.preset_open) return null;
    const anchor = trigger.rect orelse return null;
    const popup = kit.popover(c, "provider-preset-list", &s.preset_open, anchor, .{
        .width = anchor.w,
        .padding = space.xxs,
    }) orelse return null;
    defer popup.end();
    if (!s.preset_open) return null;
    for (presets.builtins) |preset| {
        ui.key(c, preset.id);
        const selected = if (s.selected_preset) |p| std.mem.eql(u8, p.id, preset.id) else false;
        if (compact(c, preset.name, "", .{
            .full_width = true,
            .variant = .ghost,
            .selected = selected,
        }).clicked) {
            s.preset_open = false;
            c.focus = trigger.id;
            return preset;
        }
    }
    return null;
}
