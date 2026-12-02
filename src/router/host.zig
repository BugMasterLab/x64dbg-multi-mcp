const std = @import("std");
const win = std.os.windows;
const instances = @import("../instances.zig");

pub fn executableArch(path: []const u8) !instances.Arch {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.ExpectedAbsoluteExecutablePath;
    const file = try std.fs.openFileAbsolute(path, .{});
    defer file.close();
    var dos: [64]u8 = undefined;
    if (try file.preadAll(&dos, 0) != dos.len or !std.mem.eql(u8, dos[0..2], "MZ"))
        return error.InvalidPE;
    const offset = std.mem.readInt(u32, dos[60..64], .little);
    var header: [26]u8 = undefined;
    if (offset < dos.len or try file.preadAll(&header, offset) != header.len or
        !std.mem.eql(u8, header[0..4], "PE\x00\x00")) return error.InvalidPE;
    const flags = std.mem.readInt(u16, header[22..24], .little);
    if (flags & 0x0002 == 0 or flags & 0x2000 != 0) return error.ExpectedExecutableImage;
    const magic = std.mem.readInt(u16, header[24..26], .little);
    return switch (std.mem.readInt(u16, header[4..6], .little)) {
        0x14c => if (magic == 0x10b) .x32 else error.InvalidPE,
        0x8664 => if (magic == 0x20b) .x64 else error.InvalidPE,
        else => error.UnsupportedPEArchitecture,
    };
}

const StartupInfoEx = extern struct { startup: win.STARTUPINFOW, attributes: *anyopaque };
extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) win.BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) win.BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
extern "user32" fn CreateDesktopW(win.LPCWSTR, ?win.LPCWSTR, ?*anyopaque, u32, u32, ?*win.SECURITY_ATTRIBUTES) callconv(.winapi) ?win.HANDLE;
extern "user32" fn CloseDesktop(win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
const desktop_createwindow = 0x0002;
const handle_list = 0x00020002;
const extended_startup_info_present = 0x00080000;
const create_no_window = 0x08000000;

pub const Host = struct {
    process: win.HANDLE,
    desktop: win.HANDLE,
    stdin: std.fs.File,
    pid: u32,

    pub fn exited(self: Host) bool {
        return win.kernel32.WaitForSingleObject(self.process, 0) == win.WAIT_OBJECT_0;
    }

    pub fn requestExit(self: Host) void {
        if (!self.exited()) self.stdin.writeAll("exit\n") catch {};
        self.stdin.close();
    }

    pub fn exitDeadline() u64 {
        return GetTickCount64() + 3000;
    }

    pub fn finishClose(self: Host, deadline: u64) void {
        defer _ = CloseDesktop(self.desktop);
        defer win.CloseHandle(self.process);
        const remaining: u32 = @intCast(deadline -| GetTickCount64());
        if (win.kernel32.WaitForSingleObject(self.process, remaining) != win.WAIT_OBJECT_0) {
            win.TerminateProcess(self.process, 1) catch return;
            win.WaitForSingleObject(self.process, win.INFINITE) catch {};
        }
    }

    pub fn close(self: Host) void {
        self.requestExit();
        self.finishClose(exitDeadline());
    }

    pub fn launch(a: std.mem.Allocator, exe: []const u8, user_dir: []const u8, target: []const u8, log: std.fs.File) !Host {
        // All three arguments are canonical Windows file/directory names with no
        // trailing separator. A quote cannot be part of any such name.
        const exe_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, exe);
        const cmd = try std.fmt.allocPrint(a, "\"{s}\" -userdir \"{s}\" \"{s}\"", .{ exe, user_dir, target });
        const cmd_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, cmd);
        const cwd_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, std.fs.path.dirname(target).?);
        // A Qt window or a console created by the debuggee can ignore SW_HIDE.
        // Use the unique session directory name and keep the desktop alive until the host exits.
        const desktop_name = try std.fmt.allocPrint(a, "x64dbg-mcp-{s}", .{std.fs.path.basename(user_dir)});
        const desktop_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, desktop_name);
        const desktop = CreateDesktopW(desktop_w.ptr, null, null, 0, desktop_createwindow, null) orelse
            return error.HeadlessDesktopUnavailable;
        errdefer _ = CloseDesktop(desktop);

        var child_in: win.HANDLE = undefined;
        var parent_in: win.HANDLE = undefined;
        try win.CreatePipe(&child_in, &parent_in, &.{
            .nLength = @sizeOf(win.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = null,
            .bInheritHandle = 1,
        });
        defer win.CloseHandle(child_in);
        errdefer win.CloseHandle(parent_in);
        try win.SetHandleInformation(parent_in, win.HANDLE_FLAG_INHERIT, 0);
        try win.SetHandleInformation(log.handle, win.HANDLE_FLAG_INHERIT, win.HANDLE_FLAG_INHERIT);

        // Limit inheritance to this worker's pipe and log, including when two
        // clients open the same executable concurrently.
        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        if (size == 0) return error.HandleListSetupFailed;
        const storage = try a.alignedAlloc(u8, @alignOf(usize), size);
        if (InitializeProcThreadAttributeList(storage.ptr, 1, 0, &size) == 0) return error.HandleListSetupFailed;
        defer DeleteProcThreadAttributeList(storage.ptr);
        const handles = [_]win.HANDLE{ child_in, log.handle };
        if (UpdateProcThreadAttribute(storage.ptr, 0, handle_list, @ptrCast(&handles), @sizeOf(@TypeOf(handles)), null, null) == 0)
            return error.HandleListSetupFailed;
        var si = StartupInfoEx{ .startup = std.mem.zeroes(win.STARTUPINFOW), .attributes = storage.ptr };
        si.startup.cb = @sizeOf(StartupInfoEx);
        si.startup.lpDesktop = desktop_w.ptr;
        si.startup.dwFlags = win.STARTF_USESTDHANDLES | win.STARTF_USESHOWWINDOW;
        si.startup.hStdInput = child_in;
        si.startup.hStdOutput = log.handle;
        si.startup.hStdError = log.handle;
        var pi: win.PROCESS_INFORMATION = undefined;
        try win.CreateProcessW(exe_w.ptr, cmd_w.ptr, null, null, 1, extended_startup_info_present | create_no_window, null, cwd_w.ptr, &si.startup, &pi);
        win.CloseHandle(pi.hThread);
        return .{ .process = pi.hProcess, .desktop = desktop, .stdin = .{ .handle = parent_in }, .pid = pi.dwProcessId };
    }
};
