//! Add keyboard focus to the pinned NanoUI button without replacing it.
const ui = @import("zig_kit_design").native.ui;
const kit = @import("zig_kit_design").native.kit;

pub fn button(c: *ui.Context, title: []const u8, options: ui.ButtonOptions) ui.Interaction {
    const node: u32 = @intCast(c.nodes.items.len);
    var result = ui.button(c, title, options);
    if (!options.disabled) {
        const focus = c.interact(node, .{ .focusable = true });
        result.clicked = result.clicked or focus.clicked;
        result.focused = focus.focused;
        if (focus.focused) {
            c.node(node).style.border = c.theme.accent;
            c.node(node).style.border_width = 2;
        }
    }
    return result;
}

pub fn compact(c: *ui.Context, title: []const u8, label: []const u8, options: kit.ButtonOptions) ui.Interaction {
    var opts = options;
    if (opts.size == .md) opts.size = .sm;
    const node: u32 = @intCast(c.nodes.items.len);
    var result = kit.button(c, title, opts);
    if (!opts.disabled) {
        const hit = c.interact(node, .{ .focusable = true });
        result.clicked = result.clicked or hit.clicked;
        result.focused = hit.focused;
        if (hit.focused) c.node(node).style.border = c.theme.accent;
    }
    ui.access.describe(c, node, .{
        .role = .button,
        .label = if (label.len != 0) label else title,
        .enabled = !opts.disabled,
        .selected = opts.selected,
        .hint = opts.tooltip,
    });
    return result;
}

pub fn accentSwitch(c: *ui.Context, label: []const u8, checked: bool, disabled: bool) bool {
    const node: u32 = @intCast(c.nodes.items.len);
    const semantic = c.a11y_items.items.len;
    var value = checked;
    const pressed = blk: {
        // NanoUI draws the on-track with success. Override it only for this switch.
        const success = c.theme.success;
        defer c.theme.success = success;
        c.theme.success = c.theme.accent;
        break :blk ui.toggle(c, "", &value);
    };
    if (c.a11y_items.items.len > semantic) {
        const item = &c.a11y_items.items[semantic];
        item.label = label;
        item.enabled = !disabled;
        item.selected = checked;
    }
    if (disabled) {
        c.node(node).interactive = false;
        return false;
    }
    const hit = c.interact(node, .{ .focusable = true });
    if (hit.focused) c.node(node).style.border = c.theme.accent;
    return pressed or hit.clicked;
}
