const std = @import("std");
const win = std.os.windows;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

extern "user32" fn GetThreadDesktop(u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn GetUserObjectInformationW(win.HANDLE, i32, [*]u16, u32, *u32) callconv(.winapi) win.BOOL;
extern "user32" fn CreateWindowExW(u32, win.LPCWSTR, win.LPCWSTR, u32, i32, i32, i32, i32, ?win.HWND, ?win.HANDLE, ?win.HINSTANCE, ?*anyopaque) callconv(.winapi) ?win.HWND;
extern "user32" fn ShowWindow(win.HWND, i32) callconv(.winapi) win.BOOL;
extern "kernel32" fn DebugBreak() callconv(.winapi) void;

pub fn main() void {
    const desktop = GetThreadDesktop(win.GetCurrentThreadId()) orelse return;
    var name: [256]u16 = undefined;
    var bytes: u32 = 0;
    if (GetUserObjectInformationW(desktop, 2, &name, @sizeOf(@TypeOf(name)), &bytes) == 0) return;
    // A regression must fail the test without opening a window on the user's desktop.
    if (!std.mem.startsWith(u16, std.mem.sliceTo(&name, 0), wide("x64dbg-mcp-"))) return;
    const window = CreateWindowExW(0, wide("STATIC"), wide("x64dbg window test"), 0x00CF0000, 40, 40, 240, 100, null, null, null, null) orelse return;
    // The first ShowWindow can consume the inherited startup show state.
    const show_no_activate = 4;
    _ = ShowWindow(window, show_no_activate);
    _ = ShowWindow(window, show_no_activate);
    DebugBreak();
}
