//! Windows SDK UI Automation provider ABI; used only on Windows x64.
const std = @import("std");
const w = std.os.windows;
pub const Hwnd = w.HWND;
pub const Guid = w.GUID;
pub const Hr = i32;
pub const unavailable: Hr = @bitCast(@as(u32, 0x80040201));
pub const disabled: Hr = @bitCast(@as(u32, 0x80040200));
pub const unsupported: Hr = @bitCast(@as(u32, 0x80040204));
pub const no_interface: Hr = @bitCast(@as(u32, 0x80004002));
pub const no_memory: Hr = @bitCast(@as(u32, 0x8007000e));
pub const busy: Hr = @bitCast(@as(u32, 0x800700aa));
pub const unknown_id = Guid.parse("{00000000-0000-0000-c000-000000000046}");
pub const simple_id = Guid.parse("{d6dd68d1-86fd-4332-8666-9abedea2d24c}");
pub const fragment_id = Guid.parse("{f7063da8-8359-439c-9297-bbc5299a7d87}");
pub const root_id = Guid.parse("{620ce2a5-ab8f-40a9-86cb-de3c75599b58}");
pub const invoke_id = Guid.parse("{54fcb24b-e18e-47a2-b4d3-eccbe77599a2}");
pub const value_id = Guid.parse("{c7935180-6fb3-4201-b174-7df73adbf64a}");

// Windows SDK: winuser.h, uiautomationcore.h, uiautomationclient.h and wtypes.h.
pub const wm_getobject = 0x003d;
pub const wm_destroy = 0x0002;
pub const root_object = -25;
pub const server_side_provider = 0x2;
pub const append_runtime_id = 3;
pub const variant_true: i16 = -1;
pub const VariantType = enum(u16) { empty = 0, int32 = 3, bstr = 8, boolean = 11, _ };
pub const Pattern = enum(i32) { invoke = 10000, value = 10002, _ };
pub const Property = enum(i32) {
    control_type = 30003,
    name = 30005,
    has_keyboard_focus = 30008,
    keyboard_focusable = 30009,
    enabled = 30010,
    control_element = 30016,
    content_element = 30017,
    password = 30019,
    _,
};
pub const ControlType = enum(i32) {
    button = 50000,
    edit = 50004,
    text = 50020,
    group = 50026,
    window = 50032,
};
pub const Direction = enum(i32) { parent, next_sibling, previous_sibling, first_child, last_child, _ };

pub const Interface = extern struct { table: *const anyopaque };
pub const Unknown = extern struct {
    query: *const fn (*Interface, *const Guid, *?*Interface) callconv(.winapi) Hr,
    retain: *const fn (*Interface) callconv(.winapi) u32,
    release: *const fn (*Interface) callconv(.winapi) u32,
};
pub const Simple = extern struct {
    unknown: Unknown,
    options: *const fn (*Interface, *i32) callconv(.winapi) Hr,
    pattern: *const fn (*Interface, i32, *?*Interface) callconv(.winapi) Hr,
    property: *const fn (*Interface, i32, *Variant) callconv(.winapi) Hr,
    host: *const fn (*Interface, *?*Interface) callconv(.winapi) Hr,
};
pub const Fragment = extern struct {
    unknown: Unknown,
    navigate: *const fn (*Interface, i32, *?*Interface) callconv(.winapi) Hr,
    runtime_id: *const fn (*Interface, *?*Array) callconv(.winapi) Hr,
    bounds: *const fn (*Interface, *Rect) callconv(.winapi) Hr,
    embedded: *const fn (*Interface, *?*Array) callconv(.winapi) Hr,
    set_focus: *const fn (*Interface) callconv(.winapi) Hr,
    root: *const fn (*Interface, *?*Interface) callconv(.winapi) Hr,
};
pub const Root = extern struct {
    unknown: Unknown,
    element_at: *const fn (*Interface, f64, f64, *?*Interface) callconv(.winapi) Hr,
    focus: *const fn (*Interface, *?*Interface) callconv(.winapi) Hr,
};
pub const Invoke = extern struct {
    unknown: Unknown,
    invoke: *const fn (*Interface) callconv(.winapi) Hr,
};
pub const Value = extern struct {
    unknown: Unknown,
    set: *const fn (*Interface, [*:0]const u16) callconv(.winapi) Hr,
    get: *const fn (*Interface, *?Bstr) callconv(.winapi) Hr,
    read_only: *const fn (*Interface, *i32) callconv(.winapi) Hr,
};

pub const Rect = extern struct { x: f64 = 0, y: f64 = 0, w: f64 = 0, h: f64 = 0 };
pub const Point = extern struct { x: i32 = 0, y: i32 = 0 };
pub const Array = opaque {};
pub const Bstr = [*]u16;
pub const Variant = extern struct {
    tag: VariantType = .empty,
    reserved: [3]u16 = @splat(0),
    data: extern union { int: i32, boolean: i16, string: Bstr, storage: [2]usize } = .{
        .storage = @splat(0),
    },
};

pub const Subclass = *const fn (Hwnd, u32, usize, isize, usize, usize) callconv(.winapi) isize;
pub extern "comctl32" fn SetWindowSubclass(Hwnd, Subclass, usize, usize) callconv(.winapi) i32;
pub extern "comctl32" fn RemoveWindowSubclass(Hwnd, Subclass, usize) callconv(.winapi) i32;
pub extern "comctl32" fn DefSubclassProc(Hwnd, u32, usize, isize) callconv(.winapi) isize;
pub extern "user32" fn ClientToScreen(Hwnd, *Point) callconv(.winapi) i32;
pub extern "user32" fn PostMessageW(Hwnd, u32, usize, isize) callconv(.winapi) i32;
pub extern "user32" fn RegisterWindowMessageW([*:0]const u16) callconv(.winapi) u32;
pub extern "user32" fn SetFocus(Hwnd) callconv(.winapi) ?Hwnd;
pub extern "kernel32" fn AcquireSRWLockExclusive(*w.SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*w.SRWLOCK) callconv(.winapi) void;
pub extern "uiautomationcore" fn UiaReturnRawElementProvider(
    Hwnd,
    usize,
    isize,
    ?*Interface,
) callconv(.winapi) isize;
pub extern "uiautomationcore" fn UiaHostProviderFromHwnd(Hwnd, *?*Interface) callconv(.winapi) Hr;
pub extern "oleaut32" fn SysAllocStringLen([*]const u16, u32) callconv(.winapi) ?Bstr;
pub extern "oleaut32" fn SafeArrayCreateVector(u16, i32, u32) callconv(.winapi) ?*Array;
pub extern "oleaut32" fn SafeArrayPutElement(*Array, *const i32, *const i32) callconv(.winapi) Hr;
pub extern "oleaut32" fn SafeArrayDestroy(*Array) callconv(.winapi) Hr;
