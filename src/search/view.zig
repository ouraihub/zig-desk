//! LumaDesk order: provider cards, advanced preferences, manual tools and results.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const R = design.theme.Roles;
const space = design.tokens.space;
const db = @import("store").search_store;
const protocol = db.protocol;
const state = @import("controller.zig");
const State = state.State;
const Intent = state.Intent;
const compact = @import("../models/controls.zig").compact;
const key_ui = @import("../models/key_dialog.zig");
const Draft = @import("../models/draft.zig").Draft;
const keys = @import("keys.zig");
const settings = @import("../settings_controls.zig");

pub fn draw(s: *State, c: *ui.Context, r: R, width: f32, allocator: ?std.mem.Allocator) ?Intent {
    design.pageHeading(c, r, "网络搜索", "");
    const a = allocator orelse {
        note(c, r, "未打开应用数据目录，无法配置网络搜索。");
        return null;
    };
    if (s.pending != null) return null;
    const snap = if (s.snapshot) |*value| value else {
        if (s.notice) |n| {
            notice(c, r, n);
            return if (compact(c, "重新加载网络搜索", "", .{}).clicked) .load else null;
        }
        return .load;
    };
    if (provider(s, c, r, width, a, snap.config(snap.default_search), &protocol.search_providers)) |i| return i;
    if (provider(s, c, r, width, a, snap.config(snap.default_fetch), &protocol.fetch_providers)) |i| return i;
    if (advanced(s, c, r)) |i| return i;
    return tools(s, c, r);
}

pub fn dialog(s: *State, c: *ui.Context, r: R) ?Intent {
    const p = s.modal orelse return null;
    const snap = if (s.snapshot) |*value| value else return null;
    const cfg = snap.config(p);
    const card = s.cards.getPtr(p);
    const status = if (card.notice) |n| noticeText(c, n) else "";
    if (keys.draw(c, r, &card.manager, cfg.keys, preferred(cfg), status)) |action| {
        if (action == .close) {
            s.modal = null;
            s.restore_focus = c.focus;
            return null;
        }
        return .{ .key = .{ .provider = p, .action = action } };
    }
    return null;
}

fn preferred(cfg: *const db.Config) ?[]const u8 {
    return if (cfg.preferred_key_id != null) &cfg.preferred_key_id.? else null;
}
fn frame(c: *ui.Context, r: R) ui.Div {
    return ui.div(c).column().wFull().gap(settings.section_gap).p(settings.card_padding)
        .rounded(settings.card_radius).border(r.border_muted).bg(r.elevated_bg);
}

fn provider(s: *State, c: *ui.Context, r: R, width: f32, a: std.mem.Allocator, cfg: *const db.Config, choices: []const db.Provider) ?Intent {
    const p = cfg.provider;
    const info = p.info();
    const card = s.cards.getPtr(p);
    const busy = s.job != null;
    ui.key(c, if (info.fetch) "fetch-provider" else "search-provider");
    const box = frame(c, r);
    defer box.end();
    var pick: ui.Interaction = undefined;
    {
        const header = ui.div(c).wFull().gap(space.xs);
        if (width >= settings.toolbar_wrap) _ = header.row() else _ = header.column();
        defer header.end();
        {
            const intro = ui.div(c).column().grow().minW(0).gap(space.xxs);
            defer intro.end();
            heading(c, r, if (info.fetch) "读取网页" else "网页搜索");
            const row = ui.div(c).row().wFull().itemsCenter().gap(space.xxs);
            defer row.end();
            const description = ui.div(c).column().grow().minW(0);
            note(c, r, info.description);
            description.end();
            if (compact(c, "官网", c.print("{s} 官方网站", .{info.name}), .{ .variant = .ghost }).clicked)
                return .{ .open = info.website };
        }
        pick = compact(c, info.name, if (info.fetch) "读取网页服务商" else "网页搜索服务商", .{
            .icon_after = "chevron.down",
            .disabled = busy,
        });
        if (pick.clicked) card.menu = !card.menu;
    }
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = r.border_muted }, .none, null);
    if (p == .direct) {
        note(c, r, "无需配置密钥或基础地址。检测请求 https://example.com。");
        if (checkButton(c, p, busy or !s.available)) return .{ .check = p };
    } else {
        {
            const caption = ui.div(c).row().itemsCenter().gap(space.xxs);
            defer caption.end();
            settings.heading(c, r, if (p == .searxng) "密码（可选）" else "API 密钥");
            if (info.key_site) |url| if (compact(c, "获取密钥", "", .{ .variant = .ghost }).clicked)
                return .{ .open = url };
        }
        const check_disabled = busy or !s.available;
        if (cfg.keys.len != 0) {
            const row = ui.div(c).row().wFull().itemsCenter().gap(space.xs);
            defer row.end();
            const summary = ui.div(c).column().grow().minW(0);
            const action = keys.drawPrimary(c, r, &card.manager, cfg.keys, preferred(cfg), busy);
            summary.end();
            if (action) |intent| return .{ .key = .{ .provider = p, .action = intent } };
            if (checkButton(c, p, check_disabled)) return .{ .check = p };
        } else if (!busy and !card.manager.is_open) {
            if (card.first_key == null) card.first_key = Draft.init(.{ .kind = .key }, a) catch {
                note(c, r, "无法准备密钥输入，请打开密钥管理重试。");
                return null;
            };
            const draft = &card.first_key.?;
            if (!c.input.window_active) draft.clearSecret();
            const row = ui.div(c).row().wFull().itemsCenter().gap(space.xxs);
            defer row.end();
            const input = ui.div(c).column().grow().minW(0);
            const surface = @import("../models/route_dialog.zig").surface(c, r);
            const edited = draft.password(c, .{ .placeholder = "新密钥", .width = .fill, .bare = true, .size = 12 });
            surface.end();
            input.end();
            if (compact(c, "加密保存", "", .{ .disabled = draft.keyText().len == 0 }).clicked or
                (edited.submitted and draft.keyText().len != 0)) return .{ .first_key = p };
            if (key_ui.trigger(c, r).clicked) card.manager.open(c);
            if (checkButton(c, p, check_disabled)) return .{ .check = p };
        }
        if (card.manager.is_open) s.modal = p;
        note(c, r, "密钥使用方式：失败时轮换。仅在 HTTP 401/403/429 时换下一个已启用密钥，不跨服务商重试。");
        if (p == .searxng) field(c, r, "SearXNG 用户名", &card.username, busy, false);
        settings.heading(c, r, "基础地址");
        {
            const row = ui.div(c).row().wFull().itemsCenter().gap(space.xxs);
            defer row.end();
            const input = ui.div(c).column().grow().minW(0);
            edit(c, r, "基础地址", &card.endpoint, busy, false);
            input.end();
            if (compact(c, "", "复制基础地址", .{ .icon = "doc.on.doc", .disabled = busy }).clicked)
                return .{ .copy = card.endpoint.text() };
        }
        if (compact(c, "保存", "保存", .{ .variant = .primary, .disabled = busy }).clicked)
            return .{ .save = p };
    }
    if (card.notice) |n| notice(c, r, n);
    if (s.job) |job| if (job.check and job.input.provider == p) {
        note(c, r, "正在检测…");
        if (compact(c, "取消检测", "", .{ .variant = .ghost }).clicked) return .cancel;
    };
    if (busy) card.menu = false;
    if (card.menu and @import("../models/route_dialog.zig").escape(c)) {
        card.menu = false;
        c.focus = pick.id;
    }
    if (kit.popover(c, "provider-options", &card.menu, pick.rect, .{ .width = 156 })) |popup| {
        defer popup.end();
        if (card.menu) for (choices) |choice| {
            ui.key(c, choice.info().id);
            if (compact(c, choice.info().name, "", .{ .variant = .ghost, .full_width = true, .selected = choice == p }).clicked) {
                card.menu = false;
                c.focus = pick.id;
                c.changed = true;
                if (choice != p) return .{ .choose = choice };
            }
        };
    }
    return null;
}

fn checkButton(c: *ui.Context, p: db.Provider, disabled: bool) bool {
    return compact(c, "检测", c.print("检测 · {s}", .{p.info().name}), .{ .disabled = disabled }).clicked;
}

fn advanced(s: *State, c: *ui.Context, r: R) ?Intent {
    ui.key(c, "search-advanced");
    const box = frame(c, r);
    defer box.end();
    if (compact(c, "高级设置", "", .{ .icon = if (s.advanced) "chevron.down" else "chevron.right", .variant = .ghost }).clicked)
        s.advanced = !s.advanced;
    if (!s.advanced) return null;
    const busy = s.job != null;
    field(c, r, "搜索结果数", &s.result_limit, busy, false);
    heading(c, r, "正文压缩");
    {
        const row = ui.div(c).row().gap(space.xs);
        defer row.end();
        if (compact(c, "不截断", "", .{ .selected = s.compression == .none, .disabled = busy }).clicked)
            s.compression = .none;
        if (compact(c, "截断", "", .{ .selected = s.compression == .cutoff, .disabled = busy }).clicked)
            s.compression = .cutoff;
    }
    if (s.compression == .cutoff) field(c, r, "搜索截断长度", &s.cutoff, busy, false);
    field(c, r, "搜索黑名单", &s.blacklist, busy, true);
    return if (compact(c, "保存高级设置", "", .{ .variant = .primary, .disabled = busy }).clicked) .preferences else null;
}

fn tools(s: *State, c: *ui.Context, r: R) ?Intent {
    ui.key(c, "search-tools");
    const box = frame(c, r);
    defer box.end();
    const busy = s.job != null;
    if (!s.available) note(c, r, "网络传输不可用；仍可保存设置。");
    for ([_]db.Kind{ .search, .fetch }) |kind| {
        const read = kind == .fetch;
        const buffer = if (read) &s.target else &s.query;
        const label = if (read) "网页地址" else "搜索词";
        heading(c, r, label);
        const row = ui.div(c).row().itemsCenter().wFull().gap(space.xs);
        defer row.end();
        const input = ui.div(c).grow().minW(0).column();
        edit(c, r, label, buffer, busy, false);
        input.end();
        if (compact(c, if (read) "读取网页" else "搜索", "", .{
            .variant = .primary,
            .disabled = busy or !s.available or buffer.text().len == 0,
        }).clicked) return .{ .run = kind };
    }
    if (busy) {
        note(c, r, "请求进行中…");
        if (compact(c, "取消请求", "", .{ .variant = .ghost }).clicked) return .cancel;
    }
    if (s.notice) |n| notice(c, r, n);
    if (s.result) |res| switch (res) {
        .search => |result| {
            if (result.hits.len == 0) note(c, r, "没有匹配结果。");
            for (result.hits, 0..) |hit, i| {
                ui.key(c, c.print("hit-{d}", .{i}));
                if (link(c, r, hit.title, hit.url)) return .{ .open = hit.url };
                note(c, r, hit.snippet);
            }
        },
        .page => |page| {
            heading(c, r, page.title);
            if (link(c, r, page.url, page.url)) return .{ .open = page.url };
            ui.scroll(c, .{ .width = .fill, .max_height = 320 });
            defer ui.end(c);
            ui.text(c, page.body, .{ .wrap = true, .color = r.text_default });
        },
        .http_status => unreachable,
    };
    return null;
}

fn link(c: *ui.Context, r: R, title: []const u8, url: []const u8) bool {
    const box = ui.div(c).column().wFull().control();
    defer box.end();
    const hit = c.interact(box.index, .{ .focusable = true });
    ui.access.describe(c, box.index, .{ .role = .link, .label = title, .hint = url });
    if (hit.focused) _ = box.border(r.accent);
    ui.text(c, title, .{ .wrap = true, .color = r.accent });
    return hit.clicked;
}

fn field(c: *ui.Context, r: R, label: []const u8, buffer: *ui.TextBuffer, busy: bool, multiline: bool) void {
    settings.heading(c, r, label);
    edit(c, r, label, buffer, busy, multiline);
}

fn edit(c: *ui.Context, r: R, label: []const u8, buffer: *ui.TextBuffer, busy: bool, multiline: bool) void {
    if (busy) return settings.note(c, r, buffer.text());
    ui.key(c, label);
    if (multiline) {
        _ = ui.textField(c, buffer, .{ .placeholder = label, .width = .fill, .multiline = true, .max_lines = 5 });
        return;
    }
    const box = settings.surface(c, r);
    defer box.end();
    _ = ui.textField(c, buffer, .{ .placeholder = label, .width = .fill, .bare = true });
}
fn heading(c: *ui.Context, r: R, text: []const u8) void {
    settings.heading(c, r, text);
}

fn note(c: *ui.Context, r: R, text: []const u8) void {
    settings.note(c, r, text);
}

fn noticeText(c: *ui.Context, n: state.Notice) []const u8 {
    return switch (n.result) {
        .saved => "已保存。",
        .checked => "检测成功。",
        .opened => "请求完成。",
        .cancelled => "已取消。",
        .timeout => "请求超时。",
        .unavailable => "无法执行此操作。",
        .status => |code| c.print("服务商返回 HTTP {d}。", .{code}),
        .failed => |code| switch (code) {
            .invalid_catalog_input => "输入无效，请检查地址、搜索词或高级设置。",
            .no_enabled_key => "没有可用密钥。请添加或启用密钥。",
            .storage_read_failed => "无法读取网络搜索设置。",
            .storage_write_failed => "无法保存网络搜索设置。",
            .secret_unavailable => "无法读取或保护密钥。",
            .clipboard_unavailable => "无法复制密钥。",
            .response_limit => "服务商响应超过大小限制。",
            .response_invalid => "服务商未返回可用结果。",
            else => "网络请求失败。",
        },
    };
}

fn notice(c: *ui.Context, r: R, n: state.Notice) void {
    const text = noticeText(c, n);
    const bad = switch (n.result) {
        .failed, .status, .timeout, .unavailable => true,
        else => false,
    };
    ui.text(c, text, .{ .size = 12, .wrap = true, .color = if (bad) r.danger else r.text_muted });
    if (bad) if (n.trace) |trace| ui.textf(c, .{ .size = 11, .wrap = true }, "TraceId: {s}", .{&trace});
}
