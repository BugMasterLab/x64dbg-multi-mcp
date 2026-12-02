const std = @import("std");
const win = std.os.windows;

pub const Mode = enum { gui, headless };
pub const Arch = enum { x32, x64 };
pub const State = enum { NO_TARGET, LOADING, PAUSED, RUNNING };

pub const Request = struct {
    token: []const u8,
    op: enum { status, call },
    instance_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: std.json.Value = .null,
};

// One immutable registration per listener. The suffix of the public instance ID
// changes on target transitions, so the router can find the host without scanning.
pub const Record = struct {
    key: []const u8,
    token: []const u8,
    host_pid: u32,
    created: u64,
    port: u16,
    mode: Mode,
    arch: Arch,
};

pub const Status = struct {
    instance_id: []const u8,
    host_pid: u32,
    target_pid: ?u32,
    path: ?[]const u8,
    mode: Mode,
    arch: Arch,
    state: State,
    owned: bool = false,
    log_path: ?[]const u8 = null,
};

pub fn randomHex(comptime n: usize) [2 * n]u8 {
    var bytes: [n]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn validKey(key: []const u8) bool {
    if (key.len != 24 or std.mem.allEqual(u8, key, '0')) return false;
    for (key) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

pub fn keyFromId(id: []const u8) ![]const u8 {
    const split = std.mem.indexOfScalar(u8, id, '.') orelse return error.InvalidInstanceId;
    if (!validKey(id[0..split])) return error.InvalidInstanceId;
    const suffix = id[split + 1 ..];
    if (suffix.len == 0 or (suffix.len > 1 and suffix[0] == '0')) return error.InvalidInstanceId;
    for (suffix) |c| if (!std.ascii.isDigit(c)) return error.InvalidInstanceId;
    _ = std.fmt.parseUnsigned(u64, suffix, 10) catch return error.InvalidInstanceId;
    return id[0..split];
}

pub fn stateDir(a: std.mem.Allocator) ![]u8 {
    const local = try std.process.getEnvVarOwned(a, "LOCALAPPDATA");
    defer a.free(local);
    if (!std.fs.path.isAbsolute(local)) return error.InvalidLocalAppData;
    return std.fs.path.join(a, &.{ local, "x64dbg-multi-mcp" });
}

pub fn registryDir(a: std.mem.Allocator, root: []const u8) !std.fs.Dir {
    const path = try std.fs.path.join(a, &.{ root, "instances" });
    defer a.free(path);
    return std.fs.cwd().makeOpenPath(path, .{ .iterate = true });
}

pub fn filename(key: []const u8, buf: *[29]u8) []const u8 {
    std.debug.assert(validKey(key));
    return std.fmt.bufPrint(buf, "{s}.json", .{key}) catch unreachable;
}

pub fn publish(dir: std.fs.Dir, record: Record) !void {
    var buf: [29]u8 = undefined;
    var af = try dir.atomicFile(filename(record.key, &buf), .{});
    defer af.deinit();
    try std.json.stringify(record, .{}, af.file.writer());
    try af.finish();
}

pub fn read(a: std.mem.Allocator, dir: std.fs.Dir, key: []const u8) !Record {
    if (!validKey(key)) return error.InvalidInstanceId;
    var buf: [29]u8 = undefined;
    const bytes = try dir.readFileAlloc(a, filename(key, &buf), 4096);
    const r = try std.json.parseFromSliceLeaky(Record, a, bytes, .{});
    if (!std.mem.eql(u8, key, r.key) or r.token.len != 64 or r.port == 0 or r.host_pid == 0)
        return error.InvalidRegistration;
    for (r.token) |c| if (!std.ascii.isHex(c)) return error.InvalidRegistration;
    return r;
}

extern "kernel32" fn GetProcessTimes(win.HANDLE, *win.FILETIME, *win.FILETIME, *win.FILETIME, *win.FILETIME) callconv(.winapi) win.BOOL;
extern "kernel32" fn OpenProcess(u32, win.BOOL, u32) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn QueryFullProcessImageNameW(win.HANDLE, u32, [*]u16, *u32) callconv(.winapi) win.BOOL;

pub fn processImagePath(a: std.mem.Allocator, pid: u32) ![]const u8 {
    const process = OpenProcess(0x1000, 0, pid) orelse return error.ProcessQueryFailed;
    defer win.CloseHandle(process);
    var path: [win.PATH_MAX_WIDE]u16 = undefined;
    var size: u32 = path.len;
    if (QueryFullProcessImageNameW(process, 0, &path, &size) == 0) return error.ProcessQueryFailed;
    return std.unicode.wtf16LeToWtf8Alloc(a, path[0..size]);
}

const FileId = extern struct { volume: u64, id: [16]u8 };
extern "kernel32" fn GetFileInformationByHandleEx(win.HANDLE, win.FILE_INFO_BY_HANDLE_CLASS, *FileId, u32) callconv(.winapi) win.BOOL;

pub fn sameFile(left: std.fs.File, right: std.fs.File) !bool {
    var a: FileId = undefined;
    var b: FileId = undefined;
    if (GetFileInformationByHandleEx(left.handle, .FileIdInfo, &a, @sizeOf(FileId)) == 0 or
        GetFileInformationByHandleEx(right.handle, .FileIdInfo, &b, @sizeOf(FileId)) == 0)
        return error.FileIdentityUnavailable;
    return a.volume == b.volume and std.mem.eql(u8, &a.id, &b.id);
}

pub fn processCreation(handle: win.HANDLE) !u64 {
    var start: win.FILETIME = undefined;
    var exit: win.FILETIME = undefined;
    var kernel: win.FILETIME = undefined;
    var user: win.FILETIME = undefined;
    if (GetProcessTimes(handle, &start, &exit, &kernel, &user) == 0) return error.ProcessQueryFailed;
    return (@as(u64, start.dwHighDateTime) << 32) | start.dwLowDateTime;
}

pub fn dead(r: Record) bool {
    const handle = OpenProcess(0x1000 | 0x100000, 0, r.host_pid) orelse
        return win.kernel32.GetLastError() == .INVALID_PARAMETER;
    defer win.CloseHandle(handle);
    return win.kernel32.WaitForSingleObject(handle, 0) == 0 or
        (processCreation(handle) catch return false) != r.created;
}

pub fn socketTimeout(socket: win.ws2_32.SOCKET, ms: u32) !void {
    const ws = win.ws2_32;
    for ([_]i32{ ws.SO.RCVTIMEO, ws.SO.SNDTIMEO }) |option| {
        if (ws.setsockopt(socket, ws.SOL.SOCKET, option, @ptrCast(&ms), @sizeOf(u32)) != 0)
            return error.SocketTimeoutSetupFailed;
    }
}

// Each connection carries one newline-delimited request and one reply.
pub fn readLine(a: std.mem.Allocator, socket: win.ws2_32.SOCKET, max: usize, timeout_ms: u32, cancel: *const std.atomic.Value(bool)) ![]u8 {
    var data = std.ArrayList(u8).init(a);
    errdefer data.deinit();
    var buf: [4096]u8 = undefined;
    var clock = try std.time.Timer.start();
    var fds = [_]win.ws2_32.pollfd{.{ .fd = socket, .events = win.ws2_32.POLL.IN, .revents = 0 }};
    while (true) {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (clock.read() / std.time.ns_per_ms >= timeout_ms) return error.InstanceTimedOut;
        const ready = win.ws2_32.WSAPoll(&fds, 1, 100);
        if (ready < 0) return error.InstanceDisconnected;
        if (ready == 0) continue;
        const n = win.ws2_32.recv(socket, &buf, buf.len, 0);
        if (n <= 0) return error.InstanceDisconnected;
        const chunk = buf[0..@intCast(n)];
        const end = std.mem.indexOfScalar(u8, chunk, '\n');
        const bytes = chunk[0 .. end orelse chunk.len];
        if (data.items.len + bytes.len > max) return error.MessageTooLarge;
        try data.appendSlice(bytes);
        if (end != null) return data.toOwnedSlice();
    }
}

pub fn sendLine(socket: win.ws2_32.SOCKET, line: []const u8) !void {
    for ([_][]const u8{ line, "\n" }) |bytes| {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = win.ws2_32.send(socket, bytes[pos..].ptr, @intCast(bytes.len - pos), 0);
            if (n <= 0) return error.InstanceDisconnected;
            pos += @intCast(n);
        }
    }
}

test "instance IDs have one canonical filename and an unsigned target generation" {
    const key = "cd0123456789ab0987654321";
    try std.testing.expectEqualStrings(key, try keyFromId(key ++ ".0"));
    try std.testing.expectEqualStrings(key, try keyFromId(key ++ ".18446744073709551615"));
    for ([_][]const u8{ key, key ++ ".01", key ++ ".", key ++ ".+1", key ++ ".-1", key ++ ".1.2", key ++ ".18446744073709551616", "../1.0", "000000000000000000000000.0" }) |bad| {
        try std.testing.expectError(error.InvalidInstanceId, keyFromId(bad));
    }
}

test "a live host PID with a different creation time is a stale registration" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var r = Record{
        .key = "cd0123456789ab0987654321",
        .token = "0" ** 64,
        .host_pid = win.GetCurrentProcessId(),
        .created = try processCreation(win.GetCurrentProcess()),
        .port = 1,
        .mode = .headless,
        .arch = .x64,
    };
    try std.testing.expect(!dead(r));
    r.created ^= 1;
    try std.testing.expect(dead(r));
}

test "Windows file identity distinguishes separate files from another open of the same file" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try tmp.dir.createFile("sample", .{ .read = true });
    defer first.close();
    const alias = try tmp.dir.openFile(".\\sample", .{});
    defer alias.close();
    const other = try tmp.dir.createFile("other", .{ .read = true });
    defer other.close();
    try std.testing.expect(try sameFile(first, alias));
    try std.testing.expect(!try sameFile(first, other));
}
