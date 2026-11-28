//! LumaDesk model_settings/view.rs and LumaKit providers/{mod,rail,models}.rs layout.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const store = @import("store");
const catalog = store.model_catalog;
const editor = @import("editor.zig");
const Editor = editor.Editor;
const Draft = @import("draft.zig").Draft;
const compact = @import("controls.zig").compact;
const key_ui = @import("key_dialog.zig");
const key_preview = @import("key_preview.zig");
const Secret = @import("zig_kit_support").secrets.Secret;
const model_list = @import("model_list.zig");
const settings = @import("../settings_controls.zig");
const wide_page = settings.provider_wide;
const rail_width = 208;
const list_row = design.tokens.control.provider_row_height;
const avatar_size = 24;
const inline_search = 160;
const field_gap = settings.field_gap;
const radius = settings.card_radius;
const small_radius = settings.field_radius;
const field_height = settings.field_height;
const icon_size = design.tokens.icon.sm;
const Filter = enum { all, enabled, disabled };
const filter_labels = [_][]const u8{ "全部平台", "已启用", "已停用" };
const first_key_placeholder = "输入 API 密钥，失焦或按 Enter 保存";
const reveal_seconds = 15;

pub const View = struct {
    provider_query: ui.TextBuffer = .{},
    list: model_list.State = .{},
    first_key: ?Draft = null,
    first_key_focused: bool = false,
    first_key_submitted: bool = false,
    revealed_key: ?*Secret = null,
    reveal_until: ?f64 = null,
    key_copied: bool = false,
    filter: Filter = .all,
    filter_open: bool = false,
    provider_menu: ?[]const u8 = null, // Borrowed from the current snapshot.
    route_open: bool = false,

    pub fn deinit(v: *View) void {
        v.reset();
        v.provider_query.deinit();
        v.list.deinit();
    }

    pub fn reset(v: *View) void {
        v.clearRoute();
        v.provider_query.clear();
        v.filter = .all;
        v.filter_open = false;
        v.provider_menu = null;
    }

    pub fn clearRoute(v: *View) void {
        v.clearKey();
        v.list.clear();
        v.route_open = false;
    }

    pub fn clearKey(v: *View) void {
        v.hideKey();
        v.key_copied = false;
        if (v.first_key) |*draft| draft.deinit();
        v.first_key = null;
        v.first_key_focused = false;
        v.first_key_submitted = false;
    }

    pub fn hideKey(v: *View) void {
        if (v.revealed_key) |secret| secret.deinit();
        v.revealed_key = null;
        v.reveal_until = null;
    }

    pub fn draw(v: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, snapshot: catalog.Snapshot, width: f32) ?Editor.Intent {
        const wide = c.size.w > wide_page;
        const detail_width = if (wide) width - rail_width - space.md else width;
        const columns = ui.div(c).wFull().gap(space.md).itemsStart();
        if (wide) _ = columns.row() else _ = columns.column();
        defer columns.end();
        const selected = e.selectedProvider(snapshot);
        v.rail(e, c, r, a, snapshot, selected, if (wide) rail_width else width);
        ui.key(c, if (selected) |provider| provider.id else "no-provider");
        const detail = ui.div(c).column().w(detail_width).gap(space.md);
        defer detail.end();
        const provider = selected orelse {
            empty(c, r, "选择或新建一个服务商，开始配置模型。");
            return null;
        };
        if (header(e, c, r, a, provider)) |intent| return intent;
        const line = e.selectedEndpoint(snapshot, provider) orelse {
            v.routeTitle(e, c, r, a);
            empty(c, r, "尚未配置线路");
            return null;
        };
        ui.key(c, line.id);
        const sections = ui.div(c).column().wFull().gap(space.md);
        defer sections.end();
        if (v.keys(e, c, r, a, snapshot, provider, line)) |intent| return intent;
        {
            const strategy = ui.div(c).column().gap(space.xxs);
            defer strategy.end();
            text(c, "密钥使用方式", r.text_muted);
            ui.text(c, "失败时轮换", .{ .size = 14, .color = r.text_default });
            text(c, "检测仅在 HTTP 401/403/429 时换同线路的下一把已启用密钥。", r.text_subtle);
        }
        if (v.route(e, c, r, a, snapshot, line)) |intent| return intent;
        const model_intent = v.models(e, c, r, a, snapshot, line, detail_width);
        if (v.first_key) |*draft| {
            // Let the click complete before checking blur: it may change the target or open an editor.
            if (v.first_key_focused and c.focus != draft.secret.last_id and !c.input.down) {
                v.first_key_focused = false;
                if (e.activeRoute()) |active| {
                    if (same(active.id, line.id)) return v.submitFirstKey(line.id, false);
                }
            }
        }
        return model_intent;
    }

    fn submitFirstKey(v: *View, endpoint_id: []const u8, explicit: bool) ?Editor.Intent {
        const draft = if (v.first_key) |*key| key else return null;
        if ((!explicit and v.first_key_submitted) or draft.keyText().len == 0) return null;
        v.first_key_submitted = true;
        return .{ .save_first_key = endpoint_id };
    }

    fn rail(v: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, snapshot: catalog.Snapshot, selected: ?catalog.Provider, width: f32) void {
        ui.key(c, "provider-rail");
        const pane = ui.div(c).column().w(width).gap(space.xxs);
        defer pane.end();
        {
            const top = ui.div(c).row().wFull().gap(field_gap).itemsCenter();
            defer top.end();
            search(c, r, &v.provider_query, "搜索模型平台...", width - field_height - field_gap, field_height);
            const filter = compact(c, "", "筛选平台", .{ .icon = "slider.horizontal.3" });
            if (filter.clicked) v.filter_open = !v.filter_open;
            var items: [filter_labels.len]kit.MenuItem = undefined;
            for (filter_labels, 0..) |label, i| items[i] = .{
                .label = label,
                .checked = @backingInt(v.filter) == i,
            };
            if (kit.menu(c, "provider-filter-menu", &v.filter_open, filter.rect, &items, .{ .width = inline_search })) |i| v.filter = @fromBackingInt(@intCast(i));
        }
        var found = false;
        for (snapshot.providers) |provider| {
            if ((v.filter == .enabled and !provider.enabled) or
                (v.filter == .disabled and provider.enabled) or
                !contains(provider.name, v.provider_query.text())) continue;
            found = true;
            ui.key(c, provider.id);
            const row = ui.div(c).row().wFull().h(list_row).itemsCenter().gap(space.xxs).rounded(radius);
            defer row.end();
            const active = if (selected) |p| same(p.id, provider.id) else false;
            if (active) _ = row.bg(r.control_hover);
            {
                ui.key(c, "select");
                const pick = ui.div(c).row().grow().hFull().minW(0).px(space.xs)
                    .itemsCenter().gap(space.xs).rounded(radius).control();
                defer pick.end();
                const hit = c.interact(pick.index, .{ .focusable = true });
                ui.access.describe(c, pick.index, .{ .label = provider.name, .selected = active });
                if (hit.hovered and !active) _ = pick.bg(r.control_bg);
                if (hit.focused) _ = pick.border(r.accent);
                @import("provider_avatar.zig").draw(c, r, provider.name, provider.avatar, avatar_size);
                const label = ui.div(c).row().grow().minW(0).clip().itemsCenter();
                ui.text(c, provider.name, .{ .size = 14, .color = r.text_default });
                label.end();
                if (provider.enabled) {
                    const keyed = for (snapshot.endpoints) |line| {
                        if (same(provider.id, line.provider_id) and snapshot.enabledKey(line.id) != null)
                            break true;
                    } else false;
                    ui.div(c).size(field_gap, field_gap).rounded(field_gap / 2)
                        .bg(if (keyed) r.success else r.accent).end();
                }
                if (hit.clicked and !active) {
                    e.select(a, .provider, provider.id);
                    v.provider_menu = null;
                    c.changed = true;
                }
            }
            ui.key(c, "actions");
            const menu = compact(c, "···", "服务商菜单", .{ .variant = .text });
            var open = if (v.provider_menu) |id| same(id, provider.id) else false;
            const was_open = open;
            if (menu.clicked) {
                open = !open;
                v.provider_menu = if (open) provider.id else null;
            }
            const items = [_]kit.MenuItem{
                .{ .label = "编辑服务商" },
                .{ .label = "删除服务商", .danger = true },
            };
            const count: usize = if (catalog.preset(provider.id) != null) 1 else items.len;
            const action = kit.menu(c, "provider-actions", &open, menu.rect, items[0..count], .{ .width = inline_search });
            if (was_open and !open) v.provider_menu = null;
            if (action) |choice| {
                if (choice == 0) {
                    e.start(.{ .kind = .provider, .id = provider.id, .name = provider.name }, a);
                } else e.confirm(.{ .kind = .provider, .id = provider.id });
            }
        }
        if (!found) text(c, "没有匹配的平台", r.text_subtle);
        const add = compact(c, "新建服务商", "", .{ .icon = "plus", .full_width = true });
        if (add.clicked) e.startProvider(a, add.id);
    }

    fn keys(v: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, snapshot: catalog.Snapshot, provider: catalog.Provider, line: catalog.Endpoint) ?Editor.Intent {
        const block = ui.div(c).column().wFull().gap(field_gap);
        defer block.end();
        {
            const title = ui.div(c).row().gap(space.xs).itemsCenter();
            defer title.end();
            text(c, "API 密钥", r.text_default);
            if (store.modelKeyUrl(provider.id)) |url| {
                if (compact(c, "获取密钥", "", .{ .variant = .link }).clicked)
                    return .{ .open_key_site = url };
            }
        }
        const key = snapshot.primaryKey(line.id);
        {
            const row = ui.div(c).row().wFull().gap(space.xs).itemsCenter();
            defer row.end();
            {
                const value = ui.div(c).row().grow().minW(0).h(field_height).px(space.xs)
                    .itemsCenter().rounded(small_radius).border(r.border_muted).clip();
                defer value.end();
                if (key) |saved| {
                    if (v.savedKey(e, c, r, a, value, snapshot, saved)) |intent| return intent;
                } else if (e.key_dialog == null) {
                    if (v.first_key == null) v.first_key = Draft.init(.{ .kind = .key }, a) catch null;
                    if (v.first_key) |*draft| {
                        const before = c.edits.getPtr(draft.secret.last_id);
                        const was_composing = before != null and before.?.marked != null;
                        const cancelled = c.input.key == .escape or for (c.input.ops) |op| {
                            if (op == .command and op.command == .cancel) break true;
                        } else false;
                        const result = draft.password(c, .{
                            .placeholder = first_key_placeholder,
                            .width = .fill,
                            .bare = true,
                            .size = 12,
                        });
                        if (result.focused) _ = value.border(r.accent);
                        if (result.changed) v.first_key_submitted = false;
                        const after = c.edits.getPtr(draft.secret.last_id);
                        const composing = if (after) |state| state.marked != null else false;
                        if (!result.focused and (was_composing or cancelled))
                            v.first_key_submitted = true;
                        v.first_key_focused = v.first_key_focused or result.focused;
                        if (result.submitted and !composing)
                            if (v.submitFirstKey(line.id, true)) |intent| return intent;
                    } else text(c, "无法打开密钥输入框", r.danger);
                } else text(c, "尚未保存密钥", r.text_subtle);
            }
            const manage = key_ui.trigger(c, r);
            if (manage.clicked) e.showKeys(a, manage.id);
            const dirty = if (v.first_key) |*draft| draft.keyText().len != 0 else false;
            if (@import("detection_view.zig").action(c, e, line.id, dirty)) |intent| return intent;
        }
        @import("detection_view.zig").status(c, e, r);
        return null;
    }

    fn savedKey(v: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, value: ui.Div, snapshot: catalog.Snapshot, saved: catalog.Key) ?Editor.Intent {
        const group = value.interaction();
        const ref: catalog.Ref = .{ .kind = .key, .id = saved.id, .parent = saved.endpoint_id };
        var count: usize = 0;
        for (snapshot.keys) |key| count += @intFromBool(same(key.endpoint_id, saved.endpoint_id));
        if (v.revealed_key != null) {
            const until = v.reveal_until orelse (c.time + reveal_seconds);
            if (!c.input.window_active or e.hasDialog() or c.time >= until) {
                v.hideKey();
            } else {
                v.reveal_until = until;
                c.frameIn(@floatCast(until - c.time));
            }
        }
        const visible = v.revealed_key != null;
        const had_focus = c.focus;
        const target = ui.div(c).row().grow().minW(0).hFull().itemsCenter().gap(space.xxs).clip();
        const pick = c.interact(target.index, .{ .focusable = true });
        ui.access.describe(c, target.index, .{ .label = "打开 API 密钥管理" });
        if (v.revealed_key) |secret| {
            key_preview.draw(c, secret.borrow(), r.text_default);
        } else {
            ui.text(c, saved.masked, .{ .color = r.text_default, .size = 12, .mono = true });
            if (saved.label.len != 0) ui.text(c, saved.label, .{ .color = r.text_subtle, .size = 12, .truncate = .ellipsis });
        }
        if (!visible and count > 1) ui.textf(c, .{ .size = 12, .color = r.text_muted }, "+{d}", .{count - 1});
        target.end();
        const actions = ui.div(c).row().itemsCenter().gap(space.xxs);
        const copy = key_ui.actionIcon(c, if (v.key_copied) "checkmark" else "doc.on.doc", "复制密钥", false);
        const edit = key_ui.actionIcon(c, "pencil", "编辑密钥", false);
        const remove = if (count == 1) key_ui.actionIcon(c, "trash", "删除密钥", false) else null;
        actions.end();
        const eye = key_ui.visibilityIcon(c, r, visible);
        const focused = had_focus == pick.id or copy.focused or edit.focused or eye.focused or
            (if (remove) |hit| hit.focused else false);
        if (!group.hovered and !focused) _ = actions.opacity(0);
        if (focused) _ = value.border(r.accent);
        if (copy.clicked) return .{ .copy_key = ref };
        if (eye.clicked) {
            if (!visible) return .{ .reveal_key = ref };
            v.hideKey();
            c.changed = true;
        }
        if (remove) |hit| {
            if (hit.clicked) {
                e.showKeys(a, hit.id);
                e.confirm(ref);
                c.changed = true;
                return null;
            }
        }
        if (pick.clicked or edit.clicked) {
            e.showKeys(a, if (edit.clicked) edit.id else pick.id);
            if (edit.clicked) key_ui.startEdit(e, c, a, saved);
            c.changed = true;
        }
        return null;
    }

    fn routeTitle(_: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator) void {
        const title = ui.div(c).row().gap(space.xs).itemsCenter();
        defer title.end();
        text(c, "API 地址", r.text_default);
        const add = compact(c, "添加线路", "", .{ .variant = .link });
        if (add.clicked) e.startRoute(null, a, add.id);
    }

    fn route(v: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, snapshot: catalog.Snapshot, line: catalog.Endpoint) ?Editor.Intent {
        const block = ui.div(c).column().wFull().gap(field_gap);
        defer block.end();
        v.routeTitle(e, c, r, a);
        var count: usize = 0;
        for (snapshot.endpoints) |item| if (same(item.provider_id, line.provider_id)) {
            count += 1;
        };
        if (count > 1) {
            if (compact(c, line.name, "切换线路", .{ .icon_after = "chevron.down" }).clicked)
                v.route_open = !v.route_open;
            if (v.route_open) for (snapshot.endpoints) |item| {
                if (!same(item.provider_id, line.provider_id)) continue;
                ui.key(c, item.id);
                if (compact(c, item.name, "", .{ .selected = same(item.id, line.id) }).clicked)
                    e.select(a, .endpoint, item.id);
            };
        }
        {
            const row = ui.div(c).row().gap(space.xs).wFull().itemsCenter();
            defer row.end();
            {
                const value = ui.div(c).row().grow().minW(0).h(field_height).pl(space.xs)
                    .itemsCenter().rounded(small_radius).border(r.border_muted);
                defer value.end();
                const address = ui.div(c).row().grow().minW(0).clip().itemsCenter();
                text(c, line.base_url, r.text_default);
                address.end();
                if (compact(c, "", "复制 API 地址", .{ .variant = .ghost, .icon = "doc.on.doc" }).clicked)
                    return .{ .copy_text = line.base_url };
            }
            const route_settings = compact(c, "", "线路设置", .{ .icon = "slider.horizontal.3" });
            if (route_settings.clicked) e.startRoute(line, a, route_settings.id);
        }
        @import("route_dialog.zig").requestLine(c, r, line.base_url, line.protocol, true);
        return null;
    }

    /// LumaDesk `models_view`: toolbar, then the grouped list (`model_list.zig`).
    fn models(v: *View, e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, snapshot: catalog.Snapshot, line: catalog.Endpoint, width: f32) ?Editor.Intent {
        const pane = ui.div(c).column().wFull().gap(space.xs);
        defer pane.end();
        const wrap = width < 416;
        var intent: ?Editor.Intent = null;
        {
            // LumaKit `models_toolbar` wraps; NanoUI rows do not, so narrow widths use two lines.
            const toolbar = ui.div(c).wFull().gap(space.xxs);
            if (wrap) _ = toolbar.column() else _ = toolbar.row().itemsCenter();
            defer toolbar.end();
            {
                const left = ui.div(c).row().itemsCenter().gap(space.xxs);
                defer left.end();
                model_list.toolbar(c, r, &v.list, snapshot, line.id, wrap);
            }
            if (!wrap) ui.spacer(c);
            const actions = ui.div(c).row().itemsCenter().gap(space.xxs);
            defer actions.end();
            const dirty = if (v.first_key) |*key| key.keyText().len != 0 else false;
            const can_sync = e.detection.available and e.detection.job == null and !dirty and e.draft == null;
            if (compact(c, "同步模型", "", .{
                .icon = "arrow.clockwise",
                .disabled = !can_sync,
                .tooltip = if (!e.detection.available) "检测传输不可用" else if (dirty) "请先保存密钥" else "检测已保存线路并挑选模型",
            }).clicked) intent = .{ .sync = line.id };
            const add = compact(c, "", "手动添加模型", .{ .icon = "plus", .tooltip = "手动添加模型" });
            if (add.clicked) e.startModel(a, add.id, null, null);
        }
        if (model_list.list(e, c, r, a, &v.list, snapshot, line.id)) |next| intent = next;
        return intent;
    }
};

fn header(e: *Editor, c: *ui.Context, r: Roles, a: std.mem.Allocator, provider: catalog.Provider) ?Editor.Intent {
    const row = ui.div(c).row().wFull().h(24).gap(space.xs).itemsCenter();
    defer row.end();
    const title = ui.div(c).row().maxW(208).clip().itemsCenter();
    ui.text(c, provider.name, .{ .size = 16, .weight = .semibold, .color = r.text_default });
    title.end();
    if (compact(c, "", "服务商设置", .{ .icon = "slider.horizontal.3", .size = .xs, .variant = .ghost }).clicked)
        e.start(.{ .kind = .provider, .id = provider.id, .name = provider.name }, a);
    ui.spacer(c);
    const label = if (provider.enabled) "停用服务商" else "启用服务商";
    if (@import("controls.zig").accentSwitch(c, label, provider.enabled, false))
        return editor.toggle(.{ .kind = .provider, .id = provider.id }, provider.enabled);
    return null;
}

fn search(c: *ui.Context, r: Roles, buffer: *ui.TextBuffer, label: []const u8, width: f32, height: f32) void {
    ui.key(c, label);
    const box = ui.div(c).row().size(width, height).px(space.xs).gap(space.xxs).itemsCenter()
        .rounded(small_radius).border(r.border_muted).clip();
    defer box.end();
    ui.icon(c, "magnifyingglass", .{ .size = icon_size, .color = r.text_muted });
    const input = ui.div(c).column().grow().minW(0);
    defer input.end();
    const result = ui.textField(c, buffer, .{ .placeholder = label, .bare = true, .size = 12, .width = .fill });
    if (result.focused) _ = box.border(r.accent);
}

fn empty(c: *ui.Context, r: Roles, label: []const u8) void {
    const box = ui.div(c).row().wFull().py(space.lg).center().rounded(radius)
        .border(r.border_muted).dashed();
    defer box.end();
    ui.text(c, label, .{ .size = 12, .color = r.text_subtle });
}

fn text(c: *ui.Context, value: []const u8, colour: ui.Color) void {
    ui.text(c, value, .{ .size = 12, .color = colour, .wrap = true });
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn contains(value: []const u8, query: []const u8) bool {
    const needle = std.mem.trim(u8, query, " \t");
    if (needle.len > value.len) return false;
    for (0..value.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(value[i..][0..needle.len], needle)) return true;
    }
    return false;
}
