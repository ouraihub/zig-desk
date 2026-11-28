//! Explicit copy of a credential to the Windows clipboard.
const std = @import("std");
const HWND = std.os.windows.HWND;
const moveable = 0x0002;
const unicode_text = 13;

extern "user32" fn GetActiveWindow() callconv(.winapi) ?HWND;
extern "user32" fn OpenClipboard(?HWND) callconv(.winapi) i32;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
extern "user32" fn SetClipboardData(u32, *anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalLock(*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GlobalFree(*anyopaque) callconv(.winapi) ?*anyopaque;

pub fn write(text: []const u8) error{ClipboardUnavailable}!void {
    // OpenClipboard(null) followed by EmptyClipboard leaves no owner and
    if (comptime @import("builtin").os.tag != .windows) return error.ClipboardUnavailable;
    // SetClipboardData fails. Copy only from the active desktop window.
    const window = GetActiveWindow() orelse return error.ClipboardUnavailable;
    const count = std.unicode.calcUtf16LeLen(text) catch return error.ClipboardUnavailable;
    const mem = GlobalAlloc(moveable, (count + 1) * @sizeOf(u16)) orelse
        return error.ClipboardUnavailable;
    errdefer _ = GlobalFree(mem);
    const buf: [*]u16 = @ptrCast(@alignCast(GlobalLock(mem) orelse
        return error.ClipboardUnavailable));
    _ = std.unicode.utf8ToUtf16Le(buf[0..count], text) catch {
        std.crypto.secureZero(u16, buf[0 .. count + 1]);
        _ = GlobalUnlock(mem);
        return error.ClipboardUnavailable;
    };
    buf[count] = 0;
    _ = GlobalUnlock(mem);
    errdefer if (GlobalLock(mem)) |locked| {
        const owned: [*]u16 = @ptrCast(@alignCast(locked));
        std.crypto.secureZero(u16, owned[0 .. count + 1]);
        _ = GlobalUnlock(mem);
    };
    if (OpenClipboard(window) == 0) return error.ClipboardUnavailable;
    defer _ = CloseClipboard();
    if (EmptyClipboard() == 0 or SetClipboardData(unicode_text, mem) == null)
        return error.ClipboardUnavailable;
}
