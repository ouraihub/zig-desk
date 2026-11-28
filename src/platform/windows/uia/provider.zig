//! COM provider interfaces backed by the HWND bridge's owned snapshot.
const std = @import("std");
const abi = @import("abi.zig");
const bridge = @import("bridge.zig");
const Bridge = bridge.Bridge;
const Key = bridge.Key;
const root_key = bridge.root_key;
const a = std.heap.smp_allocator;

pub const Provider = struct {
    simple: abi.Interface = .{ .table = &simple_vt },
    fragment: abi.Interface = .{ .table = &fragment_vt },
    root: abi.Interface = .{ .table = &root_vt },
    invoke: abi.Interface = .{ .table = &invoke_vt },
    value: abi.Interface = .{ .table = &value_vt },
    refs: std.atomic.Value(u32) = .init(1),
    bridge: *Bridge,
    key: Key,

    pub fn create(b: *Bridge, key: Key) ?*Provider {
        const p = a.create(Provider) catch return null;
        p.* = .{ .bridge = b, .key = key };
        _ = b.refs.fetchAdd(1, .monotonic);
        return p;
    }

    pub fn release(p: *Provider) void {
        if (p.refs.fetchSub(1, .acq_rel) != 1) return;
        p.bridge.release();
        a.destroy(p);
    }

    fn forInterface(comptime field: []const u8) abi.Unknown {
        return struct {
            fn query(
                i: *abi.Interface,
                id: *const abi.Guid,
                out: *?*abi.Interface,
            ) callconv(.winapi) abi.Hr {
                const p: *Provider = @fieldParentPtr(field, i);
                out.* = null;
                const ids = abi;
                const target = if (std.meta.eql(id.*, ids.unknown_id) or std.meta.eql(id.*, ids.simple_id))
                    &p.simple
                else if (std.meta.eql(id.*, ids.fragment_id))
                    &p.fragment
                else if (p.key.id == 0 and std.meta.eql(id.*, ids.root_id))
                    &p.root
                else if (p.key.role == .button and std.meta.eql(id.*, ids.invoke_id))
                    &p.invoke
                else if (p.key.role == .text_field and !p.key.password and
                    std.meta.eql(id.*, ids.value_id))
                    &p.value
                else
                    return ids.no_interface;
                _ = p.refs.fetchAdd(1, .monotonic);
                out.* = target;
                return 0;
            }
            fn retain(i: *abi.Interface) callconv(.winapi) u32 {
                const p: *Provider = @fieldParentPtr(field, i);
                return p.refs.fetchAdd(1, .monotonic) + 1;
            }
            fn drop(i: *abi.Interface) callconv(.winapi) u32 {
                const p: *Provider = @fieldParentPtr(field, i);
                const remain = p.refs.fetchSub(1, .acq_rel) - 1;
                if (remain == 0) {
                    p.bridge.release();
                    a.destroy(p);
                }
                return remain;
            }

            const methods: abi.Unknown = .{ .query = query, .retain = retain, .release = drop };
        }.methods;
    }

    fn giveFragment(b: *Bridge, key: Key, out: *?*abi.Interface) abi.Hr {
        const p = create(b, key) orelse return abi.no_memory;
        out.* = &p.fragment;
        return 0;
    }
};

const simple_vt: abi.Simple = .{
    .unknown = Provider.forInterface("simple"),
    .options = options,
    .pattern = pattern,
    .property = property,
    .host = host,
};
const fragment_vt: abi.Fragment = .{
    .unknown = Provider.forInterface("fragment"),
    .navigate = navigate,
    .runtime_id = runtimeId,
    .bounds = boundingRect,
    .embedded = embedded,
    .set_focus = setFocus,
    .root = fragmentRoot,
};
const root_vt: abi.Root = .{
    .unknown = Provider.forInterface("root"),
    .element_at = elementAt,
    .focus = getFocus,
};
const invoke_vt: abi.Invoke = .{ .unknown = Provider.forInterface("invoke"), .invoke = invoke };
const value_vt: abi.Value = .{
    .unknown = Provider.forInterface("value"),
    .set = setValue,
    .get = getValue,
    .read_only = isReadOnly,
};

fn options(_: *abi.Interface, out: *i32) callconv(.winapi) abi.Hr {
    out.* = abi.server_side_provider;
    return 0;
}

fn pattern(i: *abi.Interface, id: i32, out: *?*abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("simple", i);
    out.* = null;
    const b = p.bridge;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    _ = b.lookup(p.key) orelse return abi.unavailable;
    const target = switch (@as(abi.Pattern, @fromBackingInt(@intCast(id)))) {
        .invoke => if (p.key.role == .button) &p.invoke else return 0,
        .value => if (p.key.role == .text_field and !p.key.password) &p.value else return 0,
        else => return 0,
    };
    _ = p.refs.fetchAdd(1, .monotonic);
    out.* = target;
    return 0;
}

fn bstr(text: []const u8) ?abi.Bstr {
    const wide = std.unicode.utf8ToUtf16LeAlloc(a, text) catch return null;
    defer a.free(wide);
    return abi.SysAllocStringLen(wide.ptr, std.math.cast(u32, wide.len) orelse return null);
}

fn property(i: *abi.Interface, id: i32, out: *abi.Variant) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("simple", i);
    const b = p.bridge;
    out.* = .{};
    b.lockSnapshot();
    defer b.unlockSnapshot();
    const n = b.lookup(p.key) orelse return abi.unavailable;
    const prop: abi.Property = @fromBackingInt(@intCast(id));
    switch (prop) {
        .control_type => {
            const kind: abi.ControlType = if (p.key.id == 0) .window else switch (p.key.role) {
                .button => .button,
                .text_field => .edit,
                .static_text => .text,
                else => .group,
            };
            out.tag = .int32;
            out.data.int = @backingInt(kind);
        },
        .name => {
            const name = bstr(n.label) orelse return abi.no_memory;
            out.tag = .bstr;
            out.data.string = name;
        },
        .has_keyboard_focus,
        .keyboard_focusable,
        .enabled,
        .control_element,
        .content_element,
        .password,
        => {
            const yes = switch (prop) {
                .has_keyboard_focus => b.focus != 0 and b.focus == p.key.id,
                .keyboard_focusable => n.focusable,
                .enabled => n.enabled,
                .password => p.key.password,
                else => true,
            };
            out.tag = .boolean;
            out.data.boolean = if (yes) abi.variant_true else 0;
        },
        else => {},
    }
    return 0;
}

fn host(i: *abi.Interface, out: *?*abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("simple", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    const h = b.hwnd;
    b.unlockSnapshot();
    if (h == null) return abi.unavailable;
    return if (p.key.id == 0) abi.UiaHostProviderFromHwnd(h.?, out) else 0;
}

fn navigate(i: *abi.Interface, dir: i32, out: *?*abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("fragment", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    if (b.hwnd == null) return abi.unavailable;
    const direction: abi.Direction = @fromBackingInt(@intCast(dir));
    const key = if (p.key.id == 0) switch (direction) {
        .first_child => if (b.nodes.len > 0) b.nodes[0].key else return 0,
        .last_child => if (b.nodes.len > 0) b.nodes[b.nodes.len - 1].key else return 0,
        else => return 0,
    } else blk: {
        const n = b.index(p.key) orelse return abi.unavailable;
        break :blk switch (direction) {
            .parent => root_key,
            .next_sibling => if (n + 1 < b.nodes.len) b.nodes[n + 1].key else return 0,
            .previous_sibling => if (n > 0) b.nodes[n - 1].key else return 0,
            else => return 0,
        };
    };
    return Provider.giveFragment(b, key, out);
}

fn runtimeId(i: *abi.Interface, out: *?*abi.Array) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("fragment", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    _ = b.lookup(p.key) orelse return abi.unavailable;
    if (p.key.id == 0) return 0;
    const parts = [_]i32{
        abi.append_runtime_id,
        @bitCast(b.instance),
        @bitCast(@as(u32, @truncate(p.key.id))),
        @bitCast(@as(u32, @truncate(p.key.id >> @bitSizeOf(u32)))),
        @backingInt(p.key.role),
    };
    const array = abi.SafeArrayCreateVector(@backingInt(abi.VariantType.int32), 0, parts.len) orelse
        return abi.no_memory;
    for (parts, 0..) |part, idx| {
        const hr = abi.SafeArrayPutElement(array, &@as(i32, @intCast(idx)), &part);
        if (hr < 0) {
            _ = abi.SafeArrayDestroy(array);
            return hr;
        }
    }
    out.* = array;
    return 0;
}

fn boundingRect(i: *abi.Interface, out: *abi.Rect) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("fragment", i);
    const b = p.bridge;
    out.* = .{};
    b.lockSnapshot();
    defer b.unlockSnapshot();
    out.* = (b.lookup(p.key) orelse return abi.unavailable).rect;
    return 0;
}

fn embedded(_: *abi.Interface, out: *?*abi.Array) callconv(.winapi) abi.Hr {
    out.* = null;
    return 0;
}

fn setFocus(i: *abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("fragment", i);
    return p.bridge.queue(.{ .key = p.key, .kind = .focus });
}

fn fragmentRoot(i: *abi.Interface, out: *?*abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("fragment", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    _ = b.lookup(p.key) orelse return abi.unavailable;
    const root = Provider.create(b, root_key) orelse return abi.no_memory;
    out.* = &root.root;
    return 0;
}

fn elementAt(i: *abi.Interface, x: f64, y: f64, out: *?*abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("root", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    if (b.hwnd == null) return abi.unavailable;
    var idx = b.nodes.len;
    while (idx > 0) {
        idx -= 1;
        const n = b.nodes[idx];
        if (contains(n.rect, x, y)) return Provider.giveFragment(b, n.key, out);
    }
    return if (contains(b.bounds, x, y)) Provider.giveFragment(b, root_key, out) else 0;
}

fn contains(r: abi.Rect, x: f64, y: f64) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

fn getFocus(i: *abi.Interface, out: *?*abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("root", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    if (b.hwnd == null) return abi.unavailable;
    if (b.focus != 0) for (b.nodes) |n| {
        if (n.key.id == b.focus) return Provider.giveFragment(b, n.key, out);
    };
    return 0;
}

fn invoke(i: *abi.Interface) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("invoke", i);
    return p.bridge.queue(.{ .key = p.key, .kind = .invoke });
}

fn setValue(_: *abi.Interface, _: [*:0]const u16) callconv(.winapi) abi.Hr {
    return abi.unsupported;
}

fn isReadOnly(i: *abi.Interface, out: *i32) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("value", i);
    const b = p.bridge;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    _ = b.lookup(p.key) orelse return abi.unavailable;
    out.* = 1;
    return 0;
}

fn getValue(i: *abi.Interface, out: *?abi.Bstr) callconv(.winapi) abi.Hr {
    const p: *Provider = @fieldParentPtr("value", i);
    const b = p.bridge;
    out.* = null;
    b.lockSnapshot();
    defer b.unlockSnapshot();
    const n = b.lookup(p.key) orelse return abi.unavailable;
    if (p.key.password) return abi.unsupported;
    out.* = bstr(n.value) orelse return abi.no_memory;
    return 0;
}
