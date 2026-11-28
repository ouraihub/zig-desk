//! Small Windows SDK client projection for the hidden-window regression.
const std = @import("std");
const Guid = std.os.windows.GUID;
const Hwnd = std.os.windows.HWND;
const Interface = extern struct { table: [*]const *const anyopaque };
const Hr = i32;
const inproc_server = 1;
const apartment_threaded = 2;
const automation_class = Guid.parse("{ff48dba4-60ef-4201-aa87-54103eef594e}");
const automation_id = Guid.parse("{30cbe57d-d9d0-452a-ab13-7ac5ac4825ee}");
const Variant = extern struct {
    tag: enum(u16) { empty = 0, int32 = 3, bstr = 8, boolean = 11, _ } = .empty,
    reserved: [3]u16 = @splat(0),
    data: extern union { int: i32, boolean: i16, string: [*]const u16, storage: [2]usize } = .{
        .storage = @splat(0),
    },
};
const Property = enum(i32) {
    control_type = 30003,
    name = 30005,
    has_focus = 30008,
    enabled = 30010,
    password = 30019,
    value_pattern_available = 30043,
    value = 30045,
};
const button_control_type = 50000;
const edit_control_type = 50004;
const invoke_pattern = 10000;
// Slots counted from IUnknown in uiautomationclient.h.
const slot = struct {
    const release = 2;
    const element_from_handle = 6;
    const raw_view_walker = 16;
    const first_child = 4;
    const next_sibling = 6;
    const current_property = 10;
    const current_pattern = 16;
    const invoke = 3;
};

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) Hr;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(
    *const Guid,
    ?*Interface,
    u32,
    *const Guid,
    *?*Interface,
) callconv(.winapi) Hr;
extern "oleaut32" fn SysStringLen([*]const u16) callconv(.winapi) u32;
extern "oleaut32" fn VariantClear(*Variant) callconv(.winapi) Hr;

fn method(i: *Interface, comptime n: usize, comptime T: type) T {
    return @ptrCast(i.table[n]);
}
fn release(i: *Interface) void {
    _ = method(i, slot.release, *const fn (*Interface) callconv(.winapi) u32)(i);
}
fn check(hr: Hr) !void {
    if (hr >= 0) return;
    std.debug.print("UIA HRESULT: 0x{x}\n", .{@as(u32, @bitCast(hr))});
    return error.UiaCallFailed;
}
fn property(i: *Interface, id: Property) !Variant {
    var v: Variant = .{};
    const get = method(i, slot.current_property, *const fn (
        *Interface,
        i32,
        *Variant,
    ) callconv(.winapi) Hr);
    try check(get(i, @backingInt(id), &v));
    return v;
}
fn expectBool(i: *Interface, id: Property, expected: bool) !void {
    var v = try property(i, id);
    defer _ = VariantClear(&v);
    try std.testing.expectEqual(.boolean, v.tag);
    try std.testing.expectEqual(expected, v.data.boolean != 0);
}
fn expectType(i: *Interface, expected: i32) !void {
    var v = try property(i, .control_type);
    defer _ = VariantClear(&v);
    try std.testing.expectEqual(.int32, v.tag);
    try std.testing.expectEqual(expected, v.data.int);
}

pub const Client = struct {
    automation: *Interface,
    walker: *Interface,
    root: *Interface,

    pub fn init(hwnd: Hwnd) !Client {
        try check(CoInitializeEx(null, apartment_threaded));
        errdefer CoUninitialize();
        var out: ?*Interface = null;
        try check(CoCreateInstance(&automation_class, null, inproc_server, &automation_id, &out));
        const automation = out orelse return error.NoAutomationClient;
        errdefer release(automation);
        out = null;
        const walker_get = method(automation, slot.raw_view_walker, *const fn (
            *Interface,
            *?*Interface,
        ) callconv(.winapi) Hr);
        try check(walker_get(automation, &out));
        const walker = out orelse return error.NoRawViewWalker;
        errdefer release(walker);
        out = null;
        const root_get = method(automation, slot.element_from_handle, *const fn (
            *Interface,
            Hwnd,
            *?*Interface,
        ) callconv(.winapi) Hr);
        try check(root_get(automation, hwnd, &out));
        return .{ .automation = automation, .walker = walker, .root = out orelse
            return error.NoRootElement };
    }

    pub fn deinit(c: Client) void {
        release(c.root);
        release(c.walker);
        release(c.automation);
        CoUninitialize();
    }

    fn find(c: Client, comptime name: []const u8) !*Interface {
        const step_type = *const fn (*Interface, *Interface, *?*Interface) callconv(.winapi) Hr;
        var next: ?*Interface = null;
        try check(method(c.walker, slot.first_child, step_type)(c.walker, c.root, &next));
        const wide = std.unicode.utf8ToUtf16LeStringLiteral(name);
        while (next) |node| {
            errdefer release(node);
            var v = try property(node, .name);
            defer _ = VariantClear(&v);
            if (v.tag == .bstr and std.mem.eql(u16, wide, v.data.string[0..SysStringLen(v.data.string)]))
                return node;
            next = null;
            try check(method(c.walker, slot.next_sibling, step_type)(c.walker, node, &next));
            release(node);
        }
        std.debug.print("Missing UIA child: {s}\n", .{name});
        return error.MissingUiaElement;
    }

    pub fn activate(c: Client, comptime name: []const u8) !void {
        const button = try c.find(name);
        defer release(button);
        try expectType(button, button_control_type);
        try expectBool(button, .enabled, true);
        const get = method(button, slot.current_pattern, *const fn (
            *Interface,
            i32,
            *?*Interface,
        ) callconv(.winapi) Hr);
        var out: ?*Interface = null;
        try check(get(button, invoke_pattern, &out));
        const pattern = out orelse return error.NoInvokePattern;
        defer release(pattern);
        try check(method(pattern, slot.invoke, *const fn (*Interface) callconv(.winapi) Hr)(pattern));
    }

    pub fn checkPassword(c: Client, comptime name: []const u8) !void {
        const edit = try c.find(name);
        defer release(edit);
        try expectType(edit, edit_control_type);
        try expectBool(edit, .password, true);
        try expectBool(edit, .value_pattern_available, false);
        var value = try property(edit, .value);
        defer _ = VariantClear(&value);
        if (value.tag == .bstr) try std.testing.expectEqual(@as(u32, 0), SysStringLen(value.data.string));
    }

    pub fn checkValue(c: Client, comptime name: []const u8, comptime expected: []const u8) !void {
        const edit = try c.find(name);
        defer release(edit);
        try expectType(edit, edit_control_type);
        try expectBool(edit, .value_pattern_available, true);
        var v = try property(edit, .value);
        defer _ = VariantClear(&v);
        try std.testing.expectEqual(.bstr, v.tag);
        try std.testing.expectEqualSlices(
            u16,
            std.unicode.utf8ToUtf16LeStringLiteral(expected),
            v.data.string[0..SysStringLen(v.data.string)],
        );
    }

    pub fn checkFocus(c: Client, comptime name: []const u8, expected: bool) !void {
        const edit = try c.find(name);
        defer release(edit);
        try expectBool(edit, .has_focus, expected);
    }

    /// Keep a real client reference while the owner destroys its HWND.
    pub fn expectUnavailableAfter(
        c: Client,
        comptime name: []const u8,
        owner: anytype,
        destroy: fn (@TypeOf(owner)) void,
    ) !void {
        const element = try c.find(name);
        defer release(element);
        destroy(owner);
        var out: Variant = .{};
        defer _ = VariantClear(&out);
        const get = method(element, slot.current_property, *const fn (
            *Interface,
            i32,
            *Variant,
        ) callconv(.winapi) Hr);
        const element_not_available: Hr = @bitCast(@as(u32, 0x80040201));
        try std.testing.expectEqual(element_not_available, get(element, @backingInt(Property.name), &out));
    }
};
