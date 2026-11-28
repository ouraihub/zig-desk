//! Owns the HWND hook, semantic snapshot and UI-thread action dispatch.
const Provider = @import("provider.zig").Provider;
const std = @import("std");
const native = @import("nanoui");
const abi = @import("abi.zig");
const ui = native.ui;
const a = std.heap.smp_allocator;

pub const Key = struct { id: u64 = 0, role: ui.access.Role = .group, password: bool = false };
const Node = struct {
    key: Key,
    label: []const u8,
    value: []const u8 = "",
    rect: abi.Rect,
    enabled: bool = true,
    focusable: bool = false,
};
const Action = struct { key: Key, kind: enum { focus, invoke } };
pub const root_key: Key = .{};
const subclass_id = 1;
var next_instance: std.atomic.Value(u32) = .init(1);

pub const Bridge = struct {
    refs: std.atomic.Value(u32) = .init(1),
    lock: std.os.windows.SRWLOCK = .{},
    arena: std.heap.ArenaAllocator = .init(a),
    surface: *native.Surface, // owner thread only, valid until WM_DESTROY
    hwnd: ?abi.Hwnd,
    instance: u32,
    message: u32,
    title: []const u8,
    password_label: []const u8,
    nodes: []const Node = &.{},
    bounds: abi.Rect = .{},
    focus: u64 = 0,
    pending: ?Action = null,
    posted: bool = false,

    pub fn lockSnapshot(b: *Bridge) void {
        abi.AcquireSRWLockExclusive(&b.lock);
    }

    pub fn unlockSnapshot(b: *Bridge) void {
        abi.ReleaseSRWLockExclusive(&b.lock);
    }

    pub fn release(b: *Bridge) void {
        if (b.refs.fetchSub(1, .acq_rel) != 1) return;
        b.arena.deinit();
        a.free(b.title);
        a.free(b.password_label);
        a.destroy(b);
    }

    pub fn index(b: *Bridge, key: Key) ?usize {
        for (b.nodes, 0..) |n, i| if (std.meta.eql(n.key, key)) return i;
        return null;
    }

    pub fn lookup(b: *Bridge, key: Key) ?Node {
        if (b.hwnd == null) return null;
        if (key.id == 0) return .{ .key = key, .label = b.title, .rect = b.bounds };
        return b.nodes[b.index(key) orelse return null];
    }

    fn capture(b: *Bridge, s: *native.Surface, h: abi.Hwnd) !void {
        var origin: abi.Point = .{};
        if (abi.ClientToScreen(h, &origin) == 0) return error.NoScreenOrigin;
        var elements: std.ArrayList(ui.access.Element) = .empty;
        const alloc = b.arena.allocator();
        try ui.access.tree(&s.ctx, alloc, &elements);
        const nodes = try alloc.alloc(Node, elements.items.len);
        for (elements.items, nodes) |e, *n| {
            const password = e.role == .text_field and std.mem.eql(u8, e.label, b.password_label);
            n.* = .{
                .key = .{ .id = e.id, .role = e.role, .password = password },
                .label = try alloc.dupe(u8, e.label),
                .value = if (e.role == .text_field and !password)
                    try alloc.dupe(u8, e.value)
                else
                    "",
                .rect = screenRect(e.rect, s.scale, origin),
                .enabled = e.enabled,
                .focusable = std.mem.indexOfScalar(u64, s.ctx.last_focusable_ids.items, e.id) != null,
            };
        }
        b.nodes = nodes;
        b.bounds = screenRect(.{ .x = 0, .y = 0, .w = s.size.w, .h = s.size.h }, s.scale, origin);
        b.focus = if (s.ctx.input.window_active) s.ctx.focus else 0;
    }

    fn refresh(ctx: ?*anyopaque, s: *native.Surface) bool {
        const b: *Bridge = @ptrCast(@alignCast(ctx orelse return false));
        b.lockSnapshot();
        defer b.unlockSnapshot();
        const h = b.hwnd orelse return false;
        b.nodes = &.{};
        b.focus = 0;
        b.bounds = .{};
        _ = b.arena.reset(.retain_capacity);
        b.capture(s, h) catch |err| {
            std.log.warn("probe.ui_accessibility.snapshot_failed: {t}", .{err});
        };
        if (b.pending != null and !b.posted) {
            b.posted = abi.PostMessageW(h, b.message, b.instance, 0) != 0;
            if (!b.posted) b.pending = null;
        }
        return false;
    }

    pub fn queue(b: *Bridge, action: Action) abi.Hr {
        b.lockSnapshot();
        defer b.unlockSnapshot();
        const h = b.hwnd orelse return abi.unavailable;
        const n = b.lookup(action.key) orelse return abi.unavailable;
        if (!n.enabled) return abi.disabled;
        switch (action.kind) {
            .focus => if (!n.focusable) return abi.unsupported,
            .invoke => if (n.key.role != .button) return abi.unsupported,
        }
        if (b.pending != null) return abi.busy;
        if (abi.PostMessageW(h, b.message, b.instance, 0) == 0) return abi.unavailable;
        b.posted = true;
        b.pending = action;
        return 0;
    }

    fn takeAction(b: *Bridge) ?Action {
        b.lockSnapshot();
        defer b.unlockSnapshot();
        b.posted = false;
        if (b.surface.in_frame) return null; // refresh will post again after the frame
        const action = b.pending orelse return null;
        b.pending = null;
        const n = b.lookup(action.key) orelse return null;
        return if (n.enabled) action else null;
    }
};

fn screenRect(rect: ui.Rect, scale: f32, origin: abi.Point) abi.Rect {
    return .{
        .x = @as(f64, @floatFromInt(origin.x)) + @as(f64, rect.x) * scale,
        .y = @as(f64, @floatFromInt(origin.y)) + @as(f64, rect.y) * scale,
        .w = @as(f64, rect.w) * scale,
        .h = @as(f64, rect.h) * scale,
    };
}

/// Installs before showing the window. WM_DESTROY releases the HWND's reference.
pub fn attach(s: *native.Surface, title: []const u8, password_label: []const u8) !void {
    const hwnd: abi.Hwnd = @ptrCast(s.nativeHandle() orelse return error.MissingHwnd);
    if (s.after_frame != null) return error.SurfaceHookInUse;
    const message = abi.RegisterWindowMessageW(std.unicode.utf8ToUtf16LeStringLiteral(
        "ZigDesk.Probe.Accessibility.Action",
    ));
    if (message == 0) return error.RegisterAccessibilityMessage;
    const b = try a.create(Bridge);
    errdefer a.destroy(b);
    const name = try a.dupe(u8, title);
    errdefer a.free(name);
    const password = try a.dupe(u8, password_label);
    errdefer a.free(password);
    b.* = .{
        .surface = s,
        .hwnd = hwnd,
        .instance = next_instance.fetchAdd(1, .monotonic),
        .message = message,
        .title = name,
        .password_label = password,
    };
    if (abi.SetWindowSubclass(hwnd, onMessage, subclass_id, @intFromPtr(b)) == 0)
        return error.InstallAccessibilitySubclass;
    s.after_frame_ctx = b;
    s.after_frame = Bridge.refresh;
    _ = Bridge.refresh(b, s);
}

fn onMessage(
    h: abi.Hwnd,
    msg: u32,
    wp: usize,
    lp: isize,
    _: usize,
    data: usize,
) callconv(.winapi) isize {
    const b: *Bridge = @ptrFromInt(data);
    if (msg == abi.wm_getobject and @as(i32, @truncate(lp)) == abi.root_object) {
        const p = Provider.create(b, root_key) orelse return 0;
        defer p.release();
        return abi.UiaReturnRawElementProvider(h, wp, lp, &p.simple);
    }
    if (msg == b.message and wp == b.instance) {
        if (b.takeAction()) |action| {
            const s = b.surface;
            switch (action.kind) {
                .invoke => s.ctx.a11yPress(action.key.id),
                .focus => s.ctx.focus = action.key.id,
            }
            s.frame();
            if (action.kind == .focus and s.window.isVisible()) _ = abi.SetFocus(h);
        }
        return 0;
    }
    if (msg == abi.wm_destroy) {
        b.lockSnapshot();
        b.hwnd = null;
        b.pending = null;
        b.unlockSnapshot();
        b.surface.after_frame = null;
        b.surface.after_frame_ctx = null;
        _ = abi.RemoveWindowSubclass(h, onMessage, subclass_id);
        _ = abi.UiaReturnRawElementProvider(h, 0, 0, null);
        b.release();
    }
    return abi.DefSubclassProc(h, msg, wp, lp);
}
