//! Search credential UI. The host owns persistence, decryption and the clipboard.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const Secret = @import("zig_kit_support").secrets.Secret;
const compact = @import("../models/controls.zig").compact;
const accentSwitch = @import("../models/controls.zig").accentSwitch;
const key_ui = @import("../models/key_dialog.zig");
const preview = @import("../models/key_preview.zig");
const db = @import("store").search_store;
pub const Key = db.Key;

const max_key_bytes = 4096;
const mask = "********";
const reveal_seconds = 15;
const dialog_width = 520;
const vertical_chrome = 168;

pub const Draft = struct { key: []const u8, label: ?[]const u8 };
pub const Edit = struct { id: []const u8, key: ?[]const u8, label: ?[]const u8 };
pub const Toggle = struct { id: []const u8, enabled: bool };

/// Row IDs borrow the current snapshot. Add/edit data stays valid until the host
/// resolves the write with finishDraft; remove IDs stay valid until finishRemove.
pub const Intent = union(enum) {
    add: Draft,
    edit: Edit,
    toggle: Toggle,
    remove: []const u8,
    prefer: []const u8,
    copy: []const u8,
    reveal: []const u8,
    close,
};
const Id = db.Id;
const Mode = union(enum) { list, edit: Id, confirm: Id };
const Reveal = struct {
    id: Id,
    focus: u64,
    secret: ?*Secret = null,
    until: ?f64 = null,
};
pub const State = struct {
    is_open: bool = false,
    mode: Mode = .list,
    pending: enum { none, draft, remove } = .none,
    label: ui.TextBuffer = .{},
    secret: ui.TextBuffer = .{},
    revealed: ?Reveal = null,
    previous_focus: u64 = 0,
    action_focus: u64 = 0,
    restore_focus: ?u64 = null,
    initial_focus: bool = false,
    scroll_focus: u64 = 0,

    pub fn open(s: *State, c: *ui.Context) void {
        if (s.is_open) return;
        s.hide();
        s.clearDraft();
        s.previous_focus = c.focus;
        s.is_open = true;
        s.initial_focus = true;
        c.changed = true;
    }

    /// Do not call while a host callback still borrows the draft.
    pub fn close(s: *State, c: *ui.Context) void {
        if (!s.is_open) return;
        c.focus = s.previous_focus;
        c.changed = true;
        s.reset();
    }

    /// Wipe UI state independently of a Context, e.g. when leaving settings.
    pub fn reset(s: *State) void {
        s.hide();
        s.clearDraft();
        s.* = .{ .label = s.label, .secret = s.secret };
    }

    pub fn deinit(s: *State) void {
        s.reset();
        s.secret.deinit();
        s.label.deinit();
    }

    pub fn clearDraft(s: *State) void {
        std.crypto.secureZero(u8, s.secret.buf.allocatedSlice());
        s.secret.clear();
        s.secret.want_focus = false;
        s.label.clear();
        s.label.want_focus = false;
        s.mode = .list;
        if (s.pending == .draft) s.pending = .none;
    }

    pub fn finishDraft(s: *State, success: bool) void {
        if (s.pending != .draft) return;
        s.pending = .none;
        if (success) s.clearDraft();
        s.initial_focus = success;
        if (!success) s.secret.focus();
    }

    pub fn finishRemove(s: *State, success: bool) void {
        if (s.pending != .remove) return;
        s.pending = .none;
        if (success) s.mode = .list;
        s.initial_focus = true;
    }

    /// Transfer ownership. A response after blur, close or hide is discarded.
    pub fn setRevealed(s: *State, id: []const u8, secret: *Secret) void {
        if (s.revealed) |*value| {
            if (std.mem.eql(u8, &value.id, id)) {
                if (value.secret) |old| old.deinit();
                value.secret = secret;
                value.until = null;
                return;
            }
        }
        secret.deinit();
    }

    pub fn hide(s: *State) void {
        if (s.revealed) |value| if (value.secret) |secret| secret.deinit();
        s.revealed = null;
    }

    fn visible(s: *const State, id: []const u8) ?*const Secret {
        const value = s.revealed orelse return null;
        if (std.mem.eql(u8, &value.id, id)) return value.secret;
        return null;
    }

    fn syncReveal(s: *State, c: *ui.Context, rows: []const Key) void {
        const value = if (s.revealed) |*value| value else return;
        const until = value.until orelse c.time + reveal_seconds;
        if (!c.input.window_active or !c.window_focused or c.focus != value.focus or
            (c.input.pressed and c.hot != value.focus) or c.time >= until or
            !contains(rows, &value.id))
        {
            s.hide();
            c.changed = true;
        } else if (value.secret != null) {
            value.until = until;
            c.frameIn(@floatCast(until - c.time));
        }
    }

    fn reveal(s: *State, c: *ui.Context, id: []const u8, focus: u64) ?Intent {
        const was_requested = if (s.revealed) |value| std.mem.eql(u8, &value.id, id) else false;
        s.hide();
        c.changed = true;
        if (was_requested) return null;
        s.revealed = .{ .id = id[0..@sizeOf(Id)].*, .focus = focus };
        return .{ .reveal = id };
    }

    fn edit(s: *State, c: *ui.Context, id: []const u8, label: ?[]const u8, focus: u64) void {
        s.hide();
        s.clearDraft();
        s.mode = .{ .edit = id[0..@sizeOf(Id)].* };
        s.action_focus = focus;
        s.initial_focus = false;
        s.label.set(label orelse "");
        s.label.focus();
        c.changed = true;
    }

    fn confirm(s: *State, c: *ui.Context, id: []const u8, focus: u64) void {
        s.hide();
        s.clearDraft();
        s.mode = .{ .confirm = id[0..@sizeOf(Id)].* };
        s.action_focus = focus;
        s.initial_focus = true;
        c.changed = true;
    }

    fn cancel(s: *State, c: *ui.Context) void {
        s.clearDraft();
        s.initial_focus = s.action_focus == 0 or s.action_focus == s.previous_focus;
        if (!s.initial_focus) s.restore_focus = s.action_focus;
        s.action_focus = 0;
        c.changed = true;
    }
};
/// Prefer the explicitly selected enabled key, then the first enabled key,
/// then the first stored key for display only (it may be disabled).
pub fn primary(rows: []const Key, preferred: ?[]const u8) ?Key {
    var first: ?Key = null;
    for (rows) |row| {
        if (!row.enabled) continue;
        if (preferred) |id| if (std.mem.eql(u8, row.id, id)) return row;
        if (first == null) first = row;
    }
    if (first) |row| return row;
    return if (rows.len == 0) null else rows[0];
}
/// Read-only saved key summary, with edit/manage opening the separate overlay.
pub fn drawPrimary(c: *ui.Context, r: Roles, s: *State, rows: []const Key, preferred: ?[]const u8, busy: bool) ?Intent {
    if (busy) s.hide() else if (!s.is_open) s.syncReveal(c, rows);
    const row = ui.div(c).row().wFull().itemsCenter().gap(space.xs);
    defer row.end();
    var intent: ?Intent = null;
    {
        const field = ui.div(c).row().grow().minW(0).h(32).px(space.xs).itemsCenter()
            .gap(space.xxs).rounded(space.xs).border(r.border_muted).clip();
        defer field.end();
        if (primary(rows, preferred)) |saved| {
            ui.key(c, saved.id);
            const controls = ui.div(c).row().grow().minW(0).itemsCenter().gap(space.xxs);
            defer controls.end();
            savedValue(c, r, saved, if (s.is_open) null else s.visible(saved.id));
            if (rows.len > 1)
                ui.textf(c, .{ .size = 12, .color = r.text_muted }, "+{d}", .{rows.len - 1});
            intent = viewActions(c, r, s, saved.id, s.is_open or busy);
            const edit = key_ui.actionIcon(c, "pencil", "编辑密钥", s.is_open or busy);
            if (edit.clicked) {
                s.open(c);
                s.edit(c, saved.id, saved.label, edit.id);
            }
        } else metadata(c, r, "尚未保存密钥");
    }
    if (!busy and key_ui.trigger(c, r).clicked) s.open(c);
    return intent;
}
/// Call outside the settings body, with input and focus restricted to the overlay.
pub fn draw(c: *ui.Context, r: Roles, s: *State, rows: []const Key, preferred: ?[]const u8, status: []const u8) ?Intent {
    if (!s.is_open) return null;
    s.syncReveal(c, rows);
    if (s.pending == .none) switch (s.mode) {
        .list => {},
        .edit, .confirm => |id| if (!contains(rows, &id)) {
            s.clearDraft();
            s.initial_focus = true;
        },
    };
    // Escape during composition belongs to the input method, not the modal.
    const marked = composing(c, s.label.last_id) or composing(c, s.secret.last_id);
    if (!marked and s.pending == .none and @import("../models/route_dialog.zig").escape(c)) switch (s.mode) {
        .list => {
            s.close(c);
            return .close;
        },
        else => s.cancel(c),
    };
    if (s.restore_focus) |id| {
        c.focus = id;
        s.restore_focus = null;
    }
    const is_confirm = s.mode == .confirm;
    ui.key(c, "search-key-shade");
    const shade = ui.div(c).fixed().size(c.size.w, c.size.h).layer(10).bg(ui.Color.black.alpha(0.5));
    _ = shade.interaction();
    shade.end();
    const width = @min(dialog_width, c.size.w - 2 * space.sm);
    ui.key(c, "search-key-manager");
    const panel = ui.div(c).fixed().offset((c.size.w - width) / 2, c.title_bar_height + space.lg)
        .layer(11).column().w(width).p(space.md).gap(space.sm).rounded(space.xs)
        .bg(r.elevated_bg).border(r.border_muted);
    defer panel.end();
    _ = panel.interaction();
    @import("../models/route_dialog.zig").title(c, r, if (is_confirm) "删除 API 密钥" else "API 密钥管理");
    if (status.len != 0) metadata(c, r, status);
    if (is_confirm) return confirmation(c, r, s);
    const busy = s.pending != .none;
    var intent: ?Intent = null;
    {
        const scroll = ui.scrollBox(c, .{
            .width = .fill,
            .max_height = @max(64, c.size.h - vertical_chrome),
            .gap = space.xs,
            .padding = .{ .right = space.sm },
            .scrollbar = .{ .overlay = r.border_strong },
        }, "key-list");
        defer ui.end(c);
        const first_focus = c.focusable_ids.items.len;
        const editing = s.mode == .edit;
        if (editing) {
            if (s.label.want_focus) ui.setScrollOffset(c, scroll, .y, 0);
            intent = form(c, r, s, rows.len, busy);
        }
        var enabled: usize = 0;
        for (rows) |row| {
            enabled += @intFromBool(row.enabled);
            ui.key(c, row.id);
            if (savedRow(c, r, s, row, preferred, busy or intent != null)) |action| intent = action;
        }
        if (rows.len == 0) metadata(c, r, "尚未保存密钥");
        if (!editing and s.mode == .list and intent == null) intent = form(c, r, s, rows.len, busy);
        ui.textf(c, .{ .size = 12, .color = r.text_muted }, "{d}/{d} 已启用", .{ enabled, rows.len });
        if (s.scroll_focus != c.focus and
            std.mem.indexOfScalar(u64, c.focusable_ids.items[first_focus..], c.focus) != null)
        {
            if (c.rects.get(scroll)) |box| if (c.rects.get(c.focus)) |target| {
                const dy = @min(0, target.y - box.y) + @max(0, target.y + target.h - box.y - box.h);
                if (dy != 0) ui.setScrollOffset(c, scroll, .y, ui.scrollOffset(c, scroll, .y) + dy);
            };
        }
        s.scroll_focus = c.focus;
    }
    const footer = ui.div(c).row().wFull().justifyEnd();
    defer footer.end();
    const close = compact(c, "关闭", "关闭密钥管理", .{ .disabled = busy or s.pending != .none });
    takeFocus(s, c, close.id, busy);
    if (close.clicked) {
        s.close(c);
        return .close;
    }
    return intent;
}

fn confirmation(c: *ui.Context, r: Roles, s: *State) ?Intent {
    metadata(c, r, "将删除此密钥；其它密钥和服务商设置保持不变。此操作不可撤销。");
    const footer = ui.div(c).row().wFull().justifyEnd().gap(space.xs);
    defer footer.end();
    const busy = s.pending != .none;
    const cancel = compact(c, "取消", "取消删除", .{ .disabled = busy });
    const remove = compact(c, "删除", "确认删除", .{ .variant = .danger, .disabled = busy });
    takeFocus(s, c, cancel.id, busy);
    if (cancel.clicked) {
        s.cancel(c);
    } else if (remove.clicked) {
        s.pending = .remove;
        c.changed = true;
        return .{ .remove = &s.mode.confirm };
    }
    return null;
}

fn savedRow(c: *ui.Context, r: Roles, s: *State, row: Key, preferred: ?[]const u8, busy: bool) ?Intent {
    const picked = if (preferred) |id| std.mem.eql(u8, row.id, id) else false;
    const card = ui.div(c).row().wFull().itemsCenter().gap(space.xxs).p(space.xs)
        .rounded(space.xs).border(r.border_muted);
    defer card.end();
    savedValue(c, r, row, s.visible(row.id));
    const view_intent = viewActions(c, r, s, row.id, busy);
    const prefer = compact(c, "", if (picked) "首选密钥" else "设为首选密钥", .{
        .icon = if (picked) "star.fill" else "star",
        .tooltip = if (picked) "首选密钥" else "设为首选密钥",
        .variant = .ghost,
        .size = .xs,
        .selected = picked,
        .disabled = busy or !row.enabled,
    });
    if (prefer.clicked and !picked) return .{ .prefer = row.id };
    const edit = key_ui.actionIcon(c, "pencil", "编辑密钥", busy);
    if (edit.clicked) s.edit(c, row.id, row.label, edit.id);
    const remove = key_ui.actionIcon(c, "trash", "删除密钥", busy);
    if (remove.clicked) s.confirm(c, row.id, remove.id);
    if (accentSwitch(c, if (row.enabled) "停用密钥" else "启用密钥", row.enabled, busy))
        return .{ .toggle = .{ .id = row.id, .enabled = !row.enabled } };
    return view_intent;
}

fn savedValue(c: *ui.Context, r: Roles, row: Key, revealed: ?*const Secret) void {
    const value = ui.div(c).column().grow().minW(0).clip();
    defer value.end();
    if (row.label) |label| {
        ui.text(c, label, .{ .size = 12, .color = r.text_subtle, .truncate = .ellipsis });
    }
    if (revealed) |secret| {
        preview.draw(c, secret.borrow(), r.text_default);
    } else {
        ui.text(c, mask, .{ .size = 12, .mono = true, .color = r.text_default });
    }
}

fn viewActions(c: *ui.Context, r: Roles, s: *State, id: []const u8, busy: bool) ?Intent {
    // Mirror the model visibility control's wrapper in the masked state for stable focus.
    ui.key(c, "visibility");
    const eye = if (s.visible(id) != null and !busy) key_ui.visibilityIcon(c, r, true) else blk: {
        const holder = ui.div(c).row();
        defer holder.end();
        break :blk key_ui.actionIcon(c, "eye.slash", "显示密钥", busy);
    };
    const copy = key_ui.actionIcon(c, "doc.on.doc", "复制密钥", busy);
    if (eye.clicked) return s.reveal(c, id, eye.id);
    if (copy.clicked) return .{ .copy = id };
    return null;
}

fn form(c: *ui.Context, r: Roles, s: *State, count: usize, busy: bool) ?Intent {
    const editing = s.mode == .edit;
    const box = ui.div(c).column().wFull().p(space.xs).gap(space.xs)
        .rounded(space.xs).border(r.border_muted);
    defer box.end();
    if (busy or (!editing and count >= db.max_keys)) {
        metadata(c, r, if (busy) "正在保存密钥…" else "每个服务商最多 16 个密钥。");
        return null;
    }
    const was_composing = composing(c, s.label.last_id) or composing(c, s.secret.last_id);
    ui.key(c, "key-label");
    const label_result = ui.textField(c, &s.label, .{
        .placeholder = "密钥标签（可选）",
        .width = .fill,
        .size = 12,
    });
    const result = password(c, s, r, editing) orelse return null;
    const key = std.mem.trim(u8, s.secret.text(), " \t\r\n");
    const label = std.mem.trim(u8, s.label.text(), " \t\r\n");
    const actions = ui.div(c).row().wFull().justifyEnd().gap(space.xs);
    defer actions.end();
    if (editing and compact(c, "取消修改", "", .{ .variant = .ghost }).clicked) {
        s.cancel(c);
        return null;
    }
    const disabled = (!editing and key.len == 0) or composing(c, s.secret.last_id) or
        composing(c, s.label.last_id);
    const save = compact(c, if (editing) "保存" else "添加 API 密钥", "", .{
        .variant = .primary,
        .disabled = disabled,
    });
    const submitted = !was_composing and (result.submitted or label_result.submitted);
    if (disabled or !(save.clicked or submitted)) return null;
    s.hide();
    s.pending = .draft;
    c.changed = true;
    const optional_label = if (label.len == 0) null else label;
    if (editing) return .{ .edit = .{
        .id = &s.mode.edit,
        .key = if (key.len == 0) null else key,
        .label = optional_label,
    } };
    return .{ .add = .{ .key = key, .label = optional_label } };
}

fn password(c: *ui.Context, s: *State, r: Roles, editing: bool) ?ui.TextFieldResult {
    const buffer = &s.secret;
    // Keep the allocation fixed while it contains plaintext (see model Draft.password).
    buffer.buf.ensureTotalCapacityPrecise(std.heap.c_allocator, max_key_bytes) catch {
        ui.text(c, "无法打开密钥输入框", .{ .size = 12, .color = r.danger });
        return null;
    };
    const chars = c.input.chars;
    const ops = c.input.ops;
    var incoming = chars.len;
    for (ops) |op| incoming +|= switch (op) {
        .insert => |text| text.len,
        .set_marked => |part| part.text.len,
        else => 0,
    };
    const too_long = incoming > max_key_bytes - buffer.text().len;
    if (too_long) {
        c.input.chars = "";
        c.input.ops = &.{};
    }
    ui.key(c, "key-password");
    const result = ui.textField(c, buffer, .{
        .placeholder = if (editing) "新 API 密钥（留空则保留原密钥）" else "API 密钥",
        .width = .fill,
        .size = 12,
        .password = true,
    });
    if (too_long) {
        c.input.chars = chars;
        c.input.ops = ops;
        if (result.focused) metadata(c, r, "密钥最多 4096 字节。");
    }
    if (c.focused_text) |*focused| {
        if (focused.id == buffer.last_id) {
            if (focused.text.ptr != buffer.text().ptr)
                std.crypto.secureZero(u8, @constCast(focused.text));
            focused.text = "";
            focused.caret = 0;
            focused.anchor = 0;
            focused.marked = null;
        }
    }
    if (c.edits.getPtr(buffer.last_id)) |entry|
        for (&entry.undo.snaps) |snapshot|
            std.crypto.secureZero(u8, snapshot.bytes);
    std.crypto.secureZero(u8, buffer.buf.allocatedSlice()[buffer.text().len..]);
    return if (too_long) .{ .focused = result.focused } else result;
}

fn composing(c: *ui.Context, id: u64) bool {
    const entry = c.edits.getPtr(id) orelse return false;
    return c.focus == id and entry.marked != null;
}

fn takeFocus(s: *State, c: *ui.Context, id: u64, busy: bool) void {
    if (!s.initial_focus or busy) return;
    s.initial_focus = false;
    c.focus = id;
    c.changed = true;
}
fn contains(rows: []const Key, id: []const u8) bool {
    for (rows) |row| if (std.mem.eql(u8, row.id, id)) return true;
    return false;
}
fn metadata(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .size = 12, .color = r.text_muted, .wrap = true });
}
