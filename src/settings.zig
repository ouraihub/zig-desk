//! Searchable settings navigation and host-owned draft controls.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const tokens = design.tokens;
const locale = @import("locale.zig");
const appearance_view = @import("appearance/appearance_view.zig");
const ModelEditor = @import("models/editor.zig").Editor;
const search = @import("search/controller.zig");
const Roles = design.theme.Roles;

const Page = enum { models, search, mcp, usage, appearance, logs };
const Item = struct { page: Page, title: locale.Key, icon: NavIcon, keywords: []const u8 };

// Original Lucide vectors from LumaDesk's locked gpui-kit-assets 0.11.0.
const NavIcon = enum {
    arrow_left,
    key_round,
    globe,
    plug,
    scroll_text,
    palette,

    fn draw(icon: NavIcon, c: *ui.Context, color: ui.Color) void {
        _ = ui.svg(c, .{
            .key = @tagName(icon),
            .bytes = switch (icon) {
                .arrow_left => @embedFile("icons/arrow-left.svg"),
                .key_round => @embedFile("icons/key-round.svg"),
                .globe => @embedFile("icons/globe.svg"),
                .plug => @embedFile("icons/plug.svg"),
                .scroll_text => @embedFile("icons/scroll-text.svg"),
                .palette => @embedFile("icons/palette.svg"),
            },
            .size = 14,
            .color = color,
        });
    }
};

const groups = [_]struct { title: locale.Key, items: []const Item }{
    .{ .title = .settings_models, .items = &.{
        .{ .page = .models, .title = .settings_models, .icon = .key_round, .keywords = "provider api 密钥 协议 模型 ai agent" },
        .{ .page = .search, .title = .settings_search, .icon = .globe, .keywords = "search fetch 网页 黑名单 密钥 ai agent" },
        .{ .page = .mcp, .title = .settings_mcp, .icon = .plug, .keywords = "mcp tool server 工具 信任 skills agent" },
        .{ .page = .usage, .title = .settings_usage, .icon = .scroll_text, .keywords = "usage token cost 用量 费用 统计 ai agent" },
    } },
    .{ .title = .settings_appearance, .items = &.{.{
        .page = .appearance,
        .title = .settings_appearance,
        .icon = .palette,
        .keywords = "appearance theme 外观 主题 强调色 密度 背景 浅色 深色 系统 代码 文字 字号 行高 正文 字体 标签页 窗口 自定义 CSS Yoru",
    }} },
    .{ .title = .settings_logs, .items = &.{.{ .page = .logs, .title = .settings_logs, .icon = .scroll_text, .keywords = "logs traceid 日志 诊断 级别 链路 系统" }} },
};

pub const Settings = struct {
    query: ui.TextBuffer = .{},
    selected: Page = .models,
    css: @import("appearance/custom_styles.zig").State = .{},

    pub fn deinit(s: *Settings) void {
        s.query.deinit();
        s.css.input.deinit();
    }

    pub fn reset(s: *Settings) void {
        s.query.clear();
        s.selected = .models;
    }

    pub fn showsModels(s: *const Settings) bool {
        return s.selected == .models;
    }

    pub fn showsSearch(s: *const Settings) bool {
        return s.selected == .search;
    }

    pub fn contentLeft(narrow: bool) f32 {
        return if (narrow) 0 else tokens.layout.settings_sidebar + tokens.layout.border;
    }

    pub const Result = union(enum) { none, leave, retry, discard, style, models: ModelEditor.Intent, search: search.Intent };

    pub fn draw(
        s: *Settings,
        c: *ui.Context,
        appearance: *design.theme.Appearance,
        roles: Roles,
        narrow: bool,
        saves: bool,
        save_failed: bool,
        system_dark: bool,
        model_editor: *ModelEditor,
        search_settings: *search.State,
        model_allocator: ?std.mem.Allocator,
        ui_locale: design.locale.Locale,
    ) Result {
        const panel = ui.div(c).wFull().grow().hFull().bg(roles.workspace_bg);
        if (narrow) _ = panel.column() else _ = panel.row();
        defer panel.end();

        const nav = ui.div(c).column().gap(tokens.space.xxs)
            .px(tokens.space.xs)
            .py(if (narrow) tokens.space.xs else tokens.space.sm).bg(roles.elevated_bg);
        if (narrow) _ = nav.wFull() else _ = nav.w(tokens.layout.settings_sidebar).hFull();
        {
            defer nav.end();
            if (navButton(c, roles, locale.text(ui_locale, .action_back), .arrow_left, false, null)) return .leave;
            const edited = searchField(c, &s.query, roles);
            if (edited.changed) c.changed = true;
            const query = std.mem.trim(u8, s.query.text(), " \t\r\n");
            if (!s.navigation(c, query, narrow, roles, ui_locale)) {
                ui.text(c, locale.text(ui_locale, .settings_no_match), .{ .color = roles.text_subtle, .wrap = true });
            }
        }
        _ = c.leaf(.{
            .width = if (narrow) .fill else .{ .px = tokens.layout.border },
            .height = if (narrow) .{ .px = tokens.layout.border } else .fill,
            .background = roles.border_muted,
        }, .none, null);
        const inset = if (narrow) tokens.space.sm else tokens.space.md;
        const sidebar = contentLeft(narrow);
        const available = c.size.w - sidebar - 2 * inset;
        const limit: f32 = if (s.selected == .appearance) 1120 else tokens.layout.settings_content;
        const width = @max(1, if (s.showsModels()) available else @min(limit, available));
        ui.key(c, @tagName(s.selected));
        ui.scroll(c, .{
            .width = if (narrow) .fill else .auto,
            .height = if (narrow) .auto else .fill,
            .grow = 1,
            .padding = .all(inset),
            .scrollbar = .{ .overlay = roles.border_strong },
        });
        defer ui.end(c);
        const detail = ui.div(c).column().w(width).gap(if (s.selected == .appearance) 8 else tokens.space.lg);
        if (s.selected == .appearance) _ = detail.pt(1);
        defer detail.end();
        if (s.selected == .appearance) {
            if (save_failed) {
                ui.text(c, "外观保存失败。原主题未变更。", .{ .color = roles.danger, .wrap = true });
                const actions = ui.div(c).row().gap(tokens.space.xs);
                defer actions.end();
                if (ui.button(c, "重试保存", .{}).clicked) return .retry;
                if (ui.button(c, "放弃修改", .{ .variant = .ghost }).clicked) return .discard;
            }
            appearance_view.draw(c, appearance, roles, width, system_dark, saves, &s.css);
            if (s.css.request != null) return .style;
        } else if (s.selected == .models) {
            if (model_editor.draw(c, roles, model_allocator, width)) |intent|
                return .{ .models = intent };
        } else if (s.selected == .search) {
            if (@import("search/view.zig").draw(search_settings, c, roles, width, model_allocator)) |intent|
                return .{ .search = intent };
        } else {
            for (groups) |group| {
                for (group.items) |item| {
                    if (item.page == s.selected) {
                        design.pageHeading(c, roles, locale.text(ui_locale, item.title), "此功能尚未接入。");
                        return .none;
                    }
                }
            }
        }
        return .none;
    }
    fn navigation(s: *Settings, c: *ui.Context, query: []const u8, narrow: bool, r: Roles, l: design.locale.Locale) bool {
        if (narrow) return s.narrowNavigation(c, query, r, l);
        var found = false;
        for (groups) |group| {
            var shown = false;
            for (group.items) |item| {
                if (!matches(item, query)) continue;
                if (!shown) {
                    const heading = ui.div(c).h(28).pt(if (found) tokens.space.xxs else 0)
                        .justifyCenter();
                    ui.text(c, locale.text(l, group.title), .{ .size = 12, .color = r.text_subtle });
                    heading.end();
                }
                shown = true;
                found = true;
                s.navItem(c, r, item, null, l);
            }
        }
        return found;
    }

    fn narrowNavigation(s: *Settings, c: *ui.Context, query: []const u8, r: Roles, l: design.locale.Locale) bool {
        var items: [@typeInfo(Page).@"enum".field_names.len]Item = undefined;
        var count: usize = 0;
        for (groups) |group| {
            for (group.items) |item| {
                if (!matches(item, query)) continue;
                items[count] = item;
                count += 1;
            }
        }
        const gap = tokens.space.xxs;
        const available = @max(0, c.size.w - 2 * tokens.space.sm);
        const slots = @floor((available + gap) / (tokens.layout.settings_link + gap));
        const columns: usize = @intFromFloat(@max(1, @min(slots, items.len)));
        var start: usize = 0;
        while (start < count) : (start += columns) {
            const row = ui.div(c).row().gap(gap);
            defer row.end();
            for (items[start..@min(start + columns, count)]) |item|
                s.navItem(c, r, item, tokens.layout.settings_link, l);
        }
        return count > 0;
    }

    fn navItem(s: *Settings, c: *ui.Context, r: Roles, item: Item, width: ?f32, l: design.locale.Locale) void {
        ui.key(c, @tagName(item.page));
        if (navButton(c, r, locale.text(l, item.title), item.icon, item.page == s.selected, width))
            s.selected = item.page;
    }
};

fn searchField(c: *ui.Context, query: *ui.TextBuffer, r: Roles) ui.TextFieldResult {
    const field = ui.div(c).wFull().h(22).px(tokens.space.xs).justifyCenter().rounded(4)
        .border(r.border_muted).bg(r.workspace_bg);
    defer field.end();
    const result = ui.textField(c, query, .{
        .placeholder = "搜索设置",
        .width = .fill,
        .size = 12,
        .line_height = 16,
        .bare = true,
    });
    if (result.focused) _ = field.border(r.accent);
    return result;
}

fn navButton(c: *ui.Context, r: Roles, label: []const u8, icon: NavIcon, selected: bool, width: ?f32) bool {
    var button = ui.div(c).row().h(28).px(tokens.space.xs).gap(tokens.space.xs)
        .itemsCenter().rounded(4).control();
    button = if (width) |w| button.w(w) else button.wFull();
    defer button.end();
    const it = appearance_view.interact(c, button, .button, label, selected, r.accent);
    if (selected) {
        _ = button.bg(r.workspace_bg.mix(r.accent, 0.10));
    } else if (it.hovered) {
        _ = button.bg(r.control_hover);
    }
    icon.draw(c, if (selected) r.accent else r.text_muted);
    ui.text(c, label, .{ .size = 14, .color = if (selected) r.accent else r.text_default });
    return it.clicked;
}

fn matches(item: Item, query: []const u8) bool {
    if (query.len == 0) return true;
    return contains(item.keywords, query);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}
