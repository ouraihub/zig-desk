//! Shared provider badge and built-in avatar palette.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const creation = @import("store").model_catalog.creation;
const label_overrides = .{
    .@"302ai" = "302.AI",
    .abacus = "Abacus.AI",
    .aihubmix = "AiHubMix",
    .anthropic = "Anthropic",
    .azureai = "Azure AI",
    .baidu = "百度 Baidu",
    .cloudflare = "Cloudflare",
    .cohere = "Cohere",
    .deepseek = "DeepSeek",
    .google = "Google",
    .groq = "Groq",
    .mistral = "Mistral",
    .ollama = "Ollama",
    .openai = "OpenAI",
    .openrouter = "OpenRouter",
    .qwen = "通义千问 Qwen",
    .silicon = "硅基流动 SiliconFlow",
    .fireworks = "Fireworks AI",
    .moonshot = "月之暗面 Moonshot",
    .jina = "Jina AI",
};
const labels = blk: {
    var names = std.EnumArray(creation.Builtin, []const u8).initUndefined();
    for (std.enums.values(creation.Builtin)) |id| {
        const key = @tagName(id);
        names.set(id, if (@hasField(@TypeOf(label_overrides), key))
            @field(label_overrides, key)
        else
            key);
    }
    break :blk names;
};
const art = blk: {
    var images: std.EnumArray(creation.Builtin, []const u8) = undefined;
    for (std.enums.values(creation.Builtin)) |id|
        images.set(id, @embedFile("provider_logos/" ++ @tagName(id) ++ ".png"));
    break :blk images;
};

pub fn draw(c: *ui.Context, r: Roles, name: []const u8, avatar: creation.Avatar, size: f32) void {
    const radius = size / 2;
    const box = ui.div(c).size(size, size).center().rounded(radius).clip();
    defer box.end();
    if (avatar != .initial) {
        const bytes, const key = switch (avatar) {
            .builtin => |id| .{ art.get(id), @tagName(id) },
            .image => |bytes| .{ bytes, c.print("provider-avatar-{x}", .{std.hash.Wyhash.hash(0, bytes)}) },
            .initial => unreachable,
        };
        if (ui.imageSize(c, key, bytes)) |dims| {
            const side = @min(dims.w, dims.h);
            const x = (1 - side / dims.w) / 2;
            const y = (1 - side / dims.h) / 2;
            if (ui.image(c, .{ .key = key, .bytes = bytes, .box = .{ .w = size, .h = size }, .part = .{ x, y, 1 - x, 1 - y }, .radius = radius })) return;
        }
    }
    _ = box.bg(r.accent.alpha(0.15));
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    const len = if (trimmed.len != 0) std.unicode.utf8ByteSequenceLength(trimmed[0]) catch 1 else 0;
    ui.text(c, if (len == 0) "P" else trimmed[0..@min(len, trimmed.len)], .{
        .size = @max(12, size / 3),
        .color = r.text_default,
        .weight = .medium,
    });
}

pub fn picker(c: *ui.Context, r: Roles, open: *bool, query: *ui.TextBuffer, anchor: ui.Interaction) ?creation.Builtin {
    if (!open.*) return null;
    const rect = anchor.rect orelse return null;
    const width = @min(368, c.size.w - 2 * space.sm);
    const popup = kit.popover(c, "provider-avatar-picker", open, rect, .{
        .placement = .bottom,
        .width = width,
        .padding = space.sm,
    }) orelse return null;
    defer popup.end();
    if (!open.*) return null;
    ui.key(c, "avatar-search");
    const search = ui.textField(c, query, .{ .width = .fill, .placeholder = "搜索头像", .size = 13 });
    const columns = 5;
    const scrollbar_gutter = 12;
    const cell = @min(50, (width - 2 * space.sm - scrollbar_gutter -
        (columns - 1) * space.xxs) / columns);
    const list = ui.scrollBox(c, .{
        .width = .fill,
        .max_height = @min(228, c.size.h / 2),
        .padding = .{ .right = scrollbar_gutter },
        .gap = space.xxs,
        .scrollbar = .always,
    }, "provider-avatar-grid");
    defer ui.end(c);
    if (search.changed) ui.setScrollOffset(c, list, .y, 0);
    pressScrollThumb(c, list);
    const needle = std.mem.trim(u8, query.text(), " \t");
    var row: ?ui.Div = null;
    defer if (row) |items| items.end();
    var count: usize = 0;
    for (std.enums.values(creation.Builtin)) |id| {
        const label = labels.get(id);
        if (needle.len != 0 and std.ascii.findIgnoreCase(label, needle) == null) continue;
        if (count % columns == 0) {
            if (row) |items| items.end();
            row = ui.div(c).row().gap(space.xxs);
        }
        count += 1;
        ui.key(c, @tagName(id));
        const item_box = ui.div(c).size(cell, cell).center().rounded(cell / 2).border(r.border_muted).control();
        defer item_box.end();
        const hit = c.interact(item_box.index, .{ .focusable = true });
        ui.access.describe(c, item_box.index, .{ .label = label });
        if (hit.hovered or hit.focused) _ = item_box.border(r.accent);
        _ = item_box.tooltip(label, .{});
        draw(c, r, "", .{ .builtin = id }, cell - space.xs);
        if (hit.clicked) {
            open.* = false;
            c.focus = anchor.id;
            c.changed = true;
            return id;
        }
    }
    if (count == 0) ui.text(c, "没有匹配的头像", .{ .size = 13, .color = r.text_subtle });
    return null;
}

fn pressScrollThumb(c: *ui.Context, list: u64) void {
    if (!c.input.pressed or c.input.button != .left or c.scrollbar_drag != null) return;
    const bar = c.scrollbars.get(list) orelse return;
    const m = c.input.mouse;
    // The popover is itself interactive, so the pinned native press handler
    // skips its scrollbar. Hand the press to the native drag in the reserved gutter.
    if (m.x < bar.track_x or m.x > bar.track_x + 10 or
        m.y < bar.track_y or m.y > bar.track_y + bar.track_h) return;
    c.scrollbar_drag = .{
        .id = list,
        .grab_dy = if (m.y >= bar.thumb_y and m.y <= bar.thumb_y + bar.thumb_h)
            m.y - bar.thumb_y
        else
            bar.thumb_h / 2,
    };
    c.active = 0;
    c.changed = true;
}
