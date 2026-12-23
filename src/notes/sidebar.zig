//! Notes library navigation and sidebar controls. File actions are dispatched by Page.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const Palette = design.yoru.Palette;
const compact = @import("../models/controls.zig").compact;
const Icon = @import("icons.zig").Icon;
const catalog = @import("library.zig");
const Library = catalog.Library;
const path = std.fs.path;
const note_menu = @import("note_menu.zig");

pub const Intent = union(enum) {
    new,
    open,
    create_folder,
    open_entry: usize,
    toggle_favorite: usize,
    toggle_draft_favorite,
    note_action: note_menu.Action,
};

pub const Sidebar = struct {
    folder_name: ui.TextBuffer = .{},
    query: ui.TextBuffer = .{},
    folder: ?usize = null,
    creating: bool = false,
    searching: bool = false,
    favorites_only: bool = false,
    descending: bool = false,
    sort_open: bool = false,
    reset_scroll: bool = false,
    context_open: bool = false,
    context_index: ?usize = null,
    context_anchor: ui.Rect = .{},
    rename_open: bool = false,
    rename_box: u64 = 0,
    rename_input: ui.TextBuffer = .{},

    pub fn deinit(s: *Sidebar) void {
        s.folder_name.deinit();
        s.query.deinit();
        s.rename_input.deinit();
        s.* = .{};
    }

    pub fn dismissNoteMenu(s: *Sidebar) void {
        s.context_open = false;
        s.rename_open = false;
    }

    pub fn resetFilters(s: *Sidebar) void {
        s.searching = false;
        s.query.clear();
        s.favorites_only = false;
        s.reset_scroll = true;
    }

    pub fn ownsFocus(s: *const Sidebar, id: u64) bool {
        return id != 0 and ((s.creating and s.folder_name.last_id == id) or
            (s.searching and s.query.last_id == id) or
            (s.rename_open and s.rename_input.last_id == id));
    }

    pub fn renameOutside(s: *const Sidebar, c: *ui.Context) ?note_menu.Action {
        if (!s.rename_open or !c.input.released or c.input.button != .left or
            c.active == s.rename_input.last_id or s.composing(c)) return null;
        const rect = c.rects.get(s.rename_box) orelse return null;
        if (rect.contains(c.input.mouse)) return null;
        return .{ .kind = .rename, .index = s.context_index };
    }

    pub fn draw(
        s: *Sidebar,
        c: *ui.Context,
        roles: Roles,
        palette: *const Palette,
        width: f32,
        blocked: bool,
        library: *const Library,
        title: ?[]const u8,
        active_path: ?[]const u8,
        draft_favorite: bool,
        draft_folder: ?usize,
    ) ?Intent {
        ui.key(c, "notes-sidebar");
        const sidebar = ui.div(c).column().w(width).hFull().clip();
        defer sidebar.end();
        const enabled = !blocked and !s.composing(c);
        var intent: ?Intent = s.toolbar(c, roles, enabled);
        ui.div(c).wFull().h(1).bg(palette.hairline).end();
        if (s.creating and s.folderForm(c, roles, blocked, enabled)) intent = .create_folder;
        if (s.searching) {
            ui.key(c, "notes-search-row");
            const row = ui.div(c).row().wFull().px(8).py(4);
            defer row.end();
            if (field(c, roles, &s.query, "搜索笔记", "搜索笔记…", blocked).changed) s.reset_scroll = true;
        }
        if (s.list(c, roles, palette, blocked, enabled, library, title, active_path, draft_favorite, draft_folder)) |next|
            intent = next;
        if (!enabled) s.context_open = false;
        if (s.context_open) {
            const entry = if (s.context_index) |i| library.entries.items[i] else null;
            const favorite = if (entry) |saved| saved.favorite else draft_favorite;
            const has_path = if (entry) |saved| note_menu.supportsExternal(saved.path) else if (active_path) |file|
                note_menu.supportsExternal(file)
            else
                false;
            if (note_menu.draw(c, &s.context_open, s.context_anchor, has_path, favorite)) |kind| {
                if (kind == .rename) {
                    s.rename_input.set(if (entry) |saved| saved.title orelse path.basename(saved.path) else title.?);
                    s.rename_input.want_selection = .{ 0, s.rename_input.text().len };
                    s.rename_input.focus();
                    s.rename_open = true;
                } else intent = .{ .note_action = .{ .kind = kind, .index = s.context_index } };
            }
        }
        if (enabled) {
            ui.key(c, "notes-footer");
            const footer = ui.div(c).row().wFull().h(48).px(12).itemsCenter();
            defer footer.end();
            ui.key(c, "notes-import");
            const button = ui.div(c).row().h(28).maxW(@max(0, width - 24)).px(4).gap(8)
                .itemsCenter().rounded(6).border(palette.hairline).clip().control();
            defer button.end();
            if (clicked(buttonHit(c, roles, button, "导入笔记", true, false))) intent = .open;
            Icon.new_note.draw(c, 13, palette.ink_soft);
            ui.text(c, "从此处导入 .md 文件", .{ .size = 12, .color = palette.ink_soft, .truncate = .ellipsis });
        }
        return intent;
    }

    fn toolbar(s: *Sidebar, c: *ui.Context, roles: Roles, enabled: bool) ?Intent {
        if (!enabled) s.sort_open = false;
        ui.key(c, "notes-sidebar-toolbar");
        const bar = ui.div(c).row().wFull().h(43).center().gap(2);
        const new_note = iconButton(c, roles, .new_note, "新建文件", enabled, false);
        if (clicked(iconButton(c, roles, .new_folder, "新建文件夹", enabled, s.creating))) {
            if (s.creating) s.cancelFolder(c) else {
                s.creating = true;
                s.folder_name.focus();
            }
        }
        const sort = iconButton(c, roles, .sort, "排序", enabled, s.sort_open);
        if (clicked(sort)) s.sort_open = !s.sort_open;
        if (clicked(iconButton(c, roles, .star, if (s.favorites_only) "显示全部笔记" else "显示收藏的笔记", enabled, s.favorites_only))) {
            s.favorites_only = !s.favorites_only;
            s.reset_scroll = true;
        }
        if (clicked(iconButton(c, roles, .search, "搜索", enabled, s.searching))) {
            s.searching = !s.searching;
            if (s.searching) s.query.focus() else s.query.clear();
            s.reset_scroll = true;
        }
        bar.end();
        if (s.sort_open) {
            const items = [_]kit.MenuItem{
                .{ .label = "文件名升序", .checked = !s.descending },
                .{ .label = "文件名降序", .checked = s.descending },
            };
            if (kit.menu(c, "notes-sort-menu", &s.sort_open, sort.?.rect, &items, .{ .width = 126, .placement = .bottom_end })) |choice| {
                s.descending = choice == 1;
                s.reset_scroll = true;
            }
        }
        return if (clicked(new_note)) .new else null;
    }

    fn composing(s: *const Sidebar, c: *ui.Context) bool {
        if ((s.creating and hasMarked(c, &s.folder_name)) or (s.searching and hasMarked(c, &s.query)) or
            (s.rename_open and hasMarked(c, &s.rename_input))) return true;
        if (!s.ownsFocus(c.focus)) return false;
        for (c.input.opsFor(c.focus)) |op| if (op == .set_marked and op.set_marked.text.len != 0) return true;
        return false;
    }

    fn cancelFolder(s: *Sidebar, c: *ui.Context) void {
        if (c.focus == s.folder_name.last_id) c.focus = 0;
        s.folder_name.clear();
        s.creating = false;
    }

    fn folderForm(s: *Sidebar, c: *ui.Context, roles: Roles, blocked: bool, enabled: bool) bool {
        ui.key(c, "notes-folder-form");
        const row = ui.div(c).row().wFull().px(8).py(4).gap(3).itemsCenter();
        defer row.end();
        const result = field(c, roles, &s.folder_name, "文件夹名称", "文件夹名称", blocked);
        const live = enabled and !s.composing(c);
        const ready = live and s.folder_name.text().len != 0;
        const create = formButton(c, "创建", .primary, ready);
        if (formButton(c, "取消", .ghost, live)) {
            s.cancelFolder(c);
            return false;
        }
        return ready and (create or result.submitted);
    }

    fn renameField(s: *Sidebar, c: *ui.Context, palette: *const Palette, blocked: bool, enabled: bool) bool {
        const id = s.rename_input.last_id;
        if (enabled and id != 0 and c.focus == id) {
            const cancel = c.input.key == .escape or c.shortcut(.{ .key = ui.Shortcut.escape }) or
                for (c.input.opsFor(id)) |op| {
                    if (op == .command and op.command == .cancel) break true;
                } else false;
            if (cancel) {
                c.input.key = null;
                c.focus = 0;
                s.rename_open = false;
                c.changed = true;
                return false;
            }
        }
        ui.key(c, "notes-inline-rename");
        const box = ui.div(c).row().grow().minW(0).h(22).px(4)
            .itemsCenter().rounded(4).bg(palette.paper).clip();
        defer box.end();
        s.rename_box = box.id();
        if (blocked) {
            ui.text(c, s.rename_input.text(), .{ .size = 12, .truncate = .ellipsis });
            return false;
        }
        const result = ui.textField(c, &s.rename_input, .{
            .label = "笔记名称",
            .width = .fill,
            .bare = true,
            .size = 12,
        });
        return enabled and result.submitted and !s.composing(c);
    }

    fn list(
        s: *Sidebar,
        c: *ui.Context,
        roles: Roles,
        palette: *const Palette,
        blocked: bool,
        enabled: bool,
        library: *const Library,
        title: ?[]const u8,
        active_path: ?[]const u8,
        draft_favorite: bool,
        draft_folder: ?usize,
    ) ?Intent {
        var rename_visible = false;
        defer if (!rename_visible) {
            s.rename_open = false;
        };
        const query = if (s.searching) s.query.text() else "";
        const filtered = query.len != 0 or s.favorites_only;
        const current = s.folder;
        if (!filtered) if (current) |i| {
            ui.key(c, "notes-parent-folder");
            const back = ui.div(c).row().wFull().h(30).px(12).gap(6).itemsCenter().rounded(5).clip().control();
            defer back.end();
            if (clicked(buttonHit(c, roles, back, "返回上级", enabled, false))) {
                s.navigate(c, parentFolder(library, library.entries.items[i].path));
            }
            ui.icon(c, "chevron.left", .{ .size = 12, .color = palette.ink_soft });
            ui.text(c, "返回上级", .{ .size = 12, .color = palette.ink });
            ui.text(c, path.basename(library.entries.items[i].path), .{ .size = 12, .color = palette.ink_soft, .truncate = .ellipsis });
        };

        const active = if (active_path) |file| library.find(file) else null;
        const a = c.alloc();
        var rows: std.ArrayList(Row) = .empty;
        if (active == null) if (title) |name| {
            const visible = filtered or if (active_path) |file| inFolder(library, file, current) else draft_folder == current;
            if (visible and matches(query, s.favorites_only, name, active_path == null and draft_favorite)) {
                rows.append(a, .{ .index = null, .name = name }) catch return empty(c, palette, "无法显示笔记列表");
            }
        };
        for (library.entries.items, 0..) |entry, i| {
            if (filtered) {
                if (entry.folder) continue;
            } else if (!inFolder(library, entry.path, current)) continue;
            const filename = path.basename(entry.path);
            const name = entry.title orelse filename;
            if (!matches(query, s.favorites_only, name, entry.favorite) and
                !matches(query, s.favorites_only, filename, entry.favorite)) continue;
            rows.append(a, .{ .index = i, .name = name, .folder = entry.folder }) catch return empty(c, palette, "无法显示笔记列表");
        }
        if (rows.items.len == 0) {
            s.reset_scroll = true;
            return empty(c, palette, if (filtered) "没有匹配的笔记" else "暂无笔记");
        }
        const scroll = ui.scrollBox(c, .{ .width = .fill, .height = .fill, .scrollbar = .{ .overlay = roles.border_strong } }, "notes-library-list");
        defer ui.end(c);
        if (s.reset_scroll) {
            if (ui.scrollOffset(c, scroll, .y) != 0) ui.setScrollOffset(c, scroll, .y, 0);
            s.reset_scroll = false;
        }
        std.mem.sort(Row, rows.items, s.descending, Row.less);
        var intent: ?Intent = null;
        for (rows.items) |row| {
            if (row.index) |i| ui.keyInt(c, i) else ui.key(c, "notes-current-unlisted");
            const selected = if (row.index) |i| !row.folder and active == i else true;
            const item = ui.div(c).row().wFull().h(30).px(8).gap(2).itemsCenter().rounded(5).clip();
            defer item.end();
            if (s.rename_open and !row.folder and row.index == s.context_index) {
                rename_visible = true;
                _ = item.bg(palette.chrome_hover).pl(12).gap(6);
                ui.icon(c, "doc.text", .{ .size = 14, .color = palette.accent });
                if (s.renameField(c, palette, blocked, enabled))
                    intent = .{ .note_action = .{ .kind = .rename, .index = row.index } };
                continue;
            }
            if (selected) _ = item.bg(palette.chrome_hover);
            {
                ui.key(c, "notes-entry-name");
                const name = ui.div(c).row().grow().minW(0).hFull().px(4).gap(6).itemsCenter().rounded(5).clip().control();
                defer name.end();
                const hit = buttonHit(c, roles, name, row.name, enabled, selected);
                if (!row.folder and !s.rename_open) if (hit) |event| {
                    if (event.secondary_clicked or (event.focused and c.input.shift and c.input.key == .f10)) {
                        s.sort_open = false;
                        s.context_index = row.index;
                        s.context_anchor = if (event.secondary_clicked)
                            .{ .x = c.input.mouse.x, .y = c.input.mouse.y, .w = 1, .h = 1 }
                        else
                            event.rect orelse .{};
                        s.context_open = true;
                        c.changed = true;
                    }
                };
                if (clicked(hit)) if (row.index) |i| {
                    if (row.folder) s.navigate(c, i) else if (!selected) intent = .{ .open_entry = i };
                };
                ui.icon(c, if (row.folder) "folder" else "doc.text", .{ .size = 14, .color = if (selected) palette.accent else palette.ink_soft });
                ui.text(c, row.name, .{ .size = 12, .color = palette.ink, .truncate = .ellipsis });
            }
            if (!row.folder and (row.index != null or active_path == null)) {
                const favorite = if (row.index) |i| library.entries.items[i].favorite else draft_favorite;
                const label = if (favorite) "取消收藏" else "收藏";
                ui.key(c, "notes-entry-favorite");
                const star = ui.div(c).size(23, 23).center().rounded(5).control().tooltip(label, .{});
                defer star.end();
                const hit = buttonHit(c, roles, star, c.print("{s} {s}", .{ label, row.name }), enabled, favorite);
                ui.icon(c, if (favorite) "star.fill" else "star", .{ .size = 13, .color = if (favorite) roles.accent else roles.text_muted });
                if (clicked(hit)) intent = if (row.index) |i| .{ .toggle_favorite = i } else .toggle_draft_favorite;
            }
        }
        return intent;
    }

    fn navigate(s: *Sidebar, c: *ui.Context, folder: ?usize) void {
        s.cancelFolder(c);
        s.folder = folder;
        s.dismissNoteMenu();
        s.reset_scroll = true;
    }
};

const Row = struct {
    index: ?usize,
    name: []const u8,
    folder: bool = false,

    fn less(descending: bool, a: Row, b: Row) bool {
        if (a.folder != b.folder) return a.folder;
        const order: std.math.Order = if (descending) .gt else .lt;
        return std.ascii.orderIgnoreCase(a.name, b.name) == order;
    }
};

fn inFolder(library: *const Library, file: []const u8, folder: ?usize) bool {
    if (folder) |i| return catalog.samePath(path.dirname(file) orelse return false, library.entries.items[i].path);
    return parentFolder(library, file) == null;
}

fn parentFolder(library: *const Library, file: []const u8) ?usize {
    const base = library.base orelse return null;
    const parent = path.dirname(file) orelse return null;
    if (parent.len <= base.len or !path.isSep(parent[base.len]) or !catalog.samePath(parent[0..base.len], base)) return null;
    const i = library.find(parent) orelse return null;
    return if (library.entries.items[i].folder) i else null;
}

fn matches(query: []const u8, favorites_only: bool, name: []const u8, favorite: bool) bool {
    return (!favorites_only or favorite) and (query.len == 0 or std.ascii.findIgnoreCase(name, query) != null);
}

fn empty(c: *ui.Context, palette: *const Palette, text: []const u8) ?Intent {
    const message = ui.div(c).column().wFull().grow().center();
    defer message.end();
    ui.text(c, text, .{ .size = 12, .color = palette.ink_soft });
    return null;
}

fn field(c: *ui.Context, roles: Roles, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8, blocked: bool) ui.TextFieldResult {
    const box = ui.div(c).row().grow().minW(0).h(26).px(5).itemsCenter().rounded(5).border(roles.border_muted).clip();
    defer box.end();
    if (blocked) {
        const value = buffer.text();
        ui.access.describe(c, box.index, .{ .role = .text_field, .label = label, .value = value, .enabled = false });
        ui.text(c, if (value.len == 0) placeholder else value, .{ .size = 12, .color = roles.text_muted, .truncate = .ellipsis });
        return .{};
    }
    const result = ui.textField(c, buffer, .{ .label = label, .placeholder = placeholder, .width = .fill, .bare = true, .size = 12 });
    if (result.focused) _ = box.border(roles.accent);
    return result;
}

fn hasMarked(c: *ui.Context, buffer: *const ui.TextBuffer) bool {
    const edit = c.edits.getPtr(buffer.last_id) orelse return false;
    return edit.marked != null;
}

fn formButton(c: *ui.Context, label: []const u8, variant: @FieldType(kit.ButtonOptions, "variant"), enabled: bool) bool {
    ui.key(c, label);
    const index: u32 = @intCast(c.nodes.items.len);
    const hit = compact(c, label, label, .{ .variant = variant, .size = .xs, .disabled = !enabled });
    if (!enabled) c.node(index).interactive = false;
    return enabled and hit.clicked;
}

fn clicked(hit: ?ui.Interaction) bool {
    return if (hit) |event| event.clicked else false;
}

fn iconButton(c: *ui.Context, roles: Roles, icon: Icon, label: []const u8, enabled: bool, selected: bool) ?ui.Interaction {
    ui.key(c, @tagName(icon));
    const box = ui.div(c).size(26, 28).center().rounded(5).control().tooltip(label, .{});
    defer box.end();
    const hit = buttonHit(c, roles, box, label, enabled, selected);
    icon.draw(c, 16, if (selected) roles.accent else roles.text_muted);
    return hit;
}

fn buttonHit(c: *ui.Context, roles: Roles, box: ui.Div, label: []const u8, enabled: bool, selected: bool) ?ui.Interaction {
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .enabled = enabled, .selected = selected });
    if (selected) _ = box.bg(roles.control_hover);
    if (!enabled) return null;
    const hit = c.interact(box.index, .{ .focusable = true });
    if (hit.hovered) _ = box.bg(roles.control_hover);
    if (hit.focus_visible) _ = box.border(roles.accent);
    if (hit.clicked) c.changed = true;
    return hit;
}
