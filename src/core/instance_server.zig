const std = @import("std");
const win = std.os.windows;
const ws = win.ws2_32;
const instances = @import("../instances.zig");
const routed = @import("../mcp/routed.zig");
const tools = @import("../mcp/tools.zig");
const bridge = @import("bridge.zig");
const mcp = @import("mcp_server.zig");
const main = @import("../main.zig");

const heap = std.heap.page_allocator;
const AtomicBool = std.atomic.Value(bool);
var stopping = AtomicBool.init(false);
var listener: std.net.Server = undefined;
var registry: std.fs.Dir = undefined;
var listener_thread: ?std.Thread = null;
var key: [24]u8 = undefined;
var token: [64]u8 = undefined;
var record: instances.Record = undefined;
var target_lock: std.Thread.Mutex = .{};
var generation: u64 = 0;
var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var path_len: usize = 0;
var first_pause = false;
var pause_count: u64 = 0;
var tool_lock: std.Thread.Mutex = .{};
threadlocal var request_generation: ?u64 = null;
threadlocal var request_socket: ?ws.SOCKET = null;

pub fn changeTarget(path: []const u8) void {
    target_lock.lock();
    defer target_lock.unlock();
    generation += 1;
    path_len = @min(path.len, path_buf.len);
    @memcpy(path_buf[0..path_len], path[0..path_len]);
    first_pause = false;
    main.clearEvents();
    mcp.clearPending();
}

pub fn observePause() void {
    target_lock.lock();
    defer target_lock.unlock();
    first_pause = true;
    pause_count += 1;
}

pub fn pauseCount() u64 {
    target_lock.lock();
    defer target_lock.unlock();
    return pause_count;
}

pub fn targetGeneration() u64 {
    target_lock.lock();
    defer target_lock.unlock();
    return generation;
}

pub fn ended(expected: u64) bool {
    target_lock.lock();
    defer target_lock.unlock();
    return generation == expected +% 1 and path_len == 0;
}

pub fn copyTargetPath(buf: []u8) ?[]const u8 {
    target_lock.lock();
    defer target_lock.unlock();
    if (path_len == 0 or path_len > buf.len) return null;
    @memcpy(buf[0..path_len], path_buf[0..path_len]);
    return buf[0..path_len];
}

pub fn drainPending(out: []u8) usize {
    target_lock.lock();
    defer target_lock.unlock();
    if (request_generation) |expected| {
        if (expected != generation) return 0;
    }
    return mcp.pendingDrainToBuffer(out);
}

pub fn cancelled() bool {
    const expected = request_generation orelse return false;
    if (stopping.load(.acquire)) return true;
    if (request_socket) |socket| {
        var fds = [_]ws.pollfd{.{ .fd = socket, .events = ws.POLL.IN, .revents = 0 }};
        // The requester has already sent the complete request. A readable
        // socket now means it closed the connection or violated the framing.
        if (ws.WSAPoll(&fds, 1, 0) != 0) return true;
    }
    target_lock.lock();
    defer target_lock.unlock();
    return expected != generation;
}

pub fn start() !void {
    if (listener_thread != null) return;
    const root = try instances.stateDir(heap);
    defer heap.free(root);
    registry = try instances.registryDir(heap, root);
    errdefer registry.close();
    listener = try std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0).listen(.{});
    errdefer listener.deinit();
    key = instances.randomHex(12);
    token = instances.randomHex(32);
    record = .{
        .key = &key,
        .token = &token,
        .host_pid = win.GetCurrentProcessId(),
        .created = try instances.processCreation(win.GetCurrentProcess()),
        .port = listener.listen_address.getPort(),
        .mode = if (bridge.isHeadless()) .headless else .gui,
        .arch = if (@sizeOf(usize) == 8) .x64 else .x32,
    };
    try instances.publish(registry, record);
    errdefer unpublish();
    stopping.store(false, .release);
    listener_thread = try std.Thread.spawn(.{}, listen, .{});
}

fn unpublish() void {
    var buf: [29]u8 = undefined;
    registry.deleteFile(instances.filename(&key, &buf)) catch {};
}

pub fn stop() void {
    const thread = listener_thread orelse return;
    stopping.store(true, .release);
    unpublish();
    thread.join();
    listener_thread = null;
    listener.deinit();
    registry.close();
}

const Worker = struct {
    thread: ?std.Thread = null,
    done: AtomicBool = AtomicBool.init(true),

    fn serve(self: *Worker, stream: std.net.Stream) void {
        defer self.done.store(true, .release);
        defer stream.close();
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const a = arena.allocator();
        instances.socketTimeout(stream.handle, 1500) catch return;
        const line = instances.readLine(a, stream.handle, 16384, 2000, &stopping) catch return;
        request_socket = stream.handle;
        defer request_socket = null;
        const response = dispatch(a, line) catch |err|
            std.json.stringifyAlloc(a, .{ .@"error" = @errorName(err) }, .{}) catch return;
        instances.sendLine(stream.handle, response) catch {};
    }
};

fn listen() void {
    var workers = [_]Worker{.{}} ** 8;
    defer for (&workers) |*worker| {
        if (worker.thread) |thread| thread.join();
    };
    var fds = [_]ws.pollfd{.{ .fd = listener.stream.handle, .events = ws.POLL.IN, .revents = 0 }};
    while (!stopping.load(.acquire)) {
        if (ws.WSAPoll(&fds, 1, 100) <= 0) continue;
        const conn = listener.accept() catch continue;
        for (&workers) |*worker| {
            if (!worker.done.load(.acquire)) continue;
            if (worker.thread) |old| old.join();
            worker.done.store(false, .release);
            worker.thread = std.Thread.spawn(.{}, Worker.serve, .{ worker, conn.stream }) catch blk: {
                conn.stream.close();
                worker.done.store(true, .release);
                break :blk null;
            };
            break;
        } else conn.stream.close();
    }
}

fn dispatch(a: std.mem.Allocator, line: []const u8) ![]const u8 {
    var req = try std.json.parseFromSliceLeaky(instances.Request, a, line, .{});
    if (req.token.len != token.len or !std.crypto.timing_safe.eql([64]u8, token, req.token[0..64].*))
        return error.Unauthorized;
    if (req.op == .status) return std.json.stringifyAlloc(a, try status(a), .{});
    const id = req.instance_id orelse return error.MissingInstanceId;
    const name = req.name orelse return error.MissingToolName;
    if (!routed.validArgs(name, req.arguments)) return error.InvalidToolOrArguments;
    for ([_][]const u8{ "address", "target" }) |field| {
        const address = req.arguments.object.get(field) orelse continue;
        if (routed.symbolicTarget(address)) continue;
        const numeric = routed.numericAddress(usize, address) orelse return error.AddressOutsideTargetArchitecture;
        try req.arguments.object.put(field, .{ .string = try std.fmt.allocPrint(a, "0x{X}", .{numeric}) });
    }
    if (std.mem.eql(u8, name, "run") and !req.arguments.object.contains("timeoutMs"))
        try req.arguments.object.put("timeoutMs", .{ .integer = 30000 });
    const waiting = std.mem.eql(u8, name, "WaitForEvent") or std.mem.eql(u8, name, "WaitForPause");
    if (!waiting and !tool_lock.tryLock()) return error.InstanceBusy;
    defer if (!waiting) tool_lock.unlock();
    target_lock.lock();
    const selected = generation;
    target_lock.unlock();
    var buf: [48]u8 = undefined;
    const current_id = try std.fmt.bufPrint(&buf, "{s}.{d}", .{ key, selected });
    if (!std.mem.eql(u8, id, current_id)) return error.StaleInstanceId;
    request_generation = selected;
    defer request_generation = null;
    if (cancelled()) return error.StaleInstanceId;
    for (&tools.tools) |*tool| {
        if (!std.mem.eql(u8, name, tool.name)) continue;
        if (tool.debug_only and !bridge.isDebugging()) return error.NoActiveTarget;
        const out = try a.alloc(u8, 65536);
        const result = tool.handler(req.arguments, out);
        if (cancelled() and !(std.mem.eql(u8, name, "run") and ended(selected) and
            std.mem.startsWith(u8, result.text, "TARGET_EXITED"))) return error.StaleInstanceId;
        return std.json.stringifyAlloc(a, .{
            .content = .{.{ .type = "text", .text = result.text }},
            .isError = result.is_error,
        }, .{});
    }
    return error.UnknownTool;
}

fn status(a: std.mem.Allocator) !instances.Status {
    target_lock.lock();
    const selected = generation;
    const paused = first_pause;
    const path: ?[]const u8 = blk: {
        defer target_lock.unlock();
        break :blk if (path_len == 0) null else try a.dupe(u8, path_buf[0..path_len]);
    };
    // Debug engine calls can run concurrently with callbacks delivering a
    // target transition. Never hold the callback lock while entering the SDK.
    var s = instances.Status{
        .instance_id = try std.fmt.allocPrint(a, "{s}.{d}", .{ key, selected }),
        .host_pid = record.host_pid,
        .target_pid = null,
        .path = path,
        .mode = record.mode,
        .arch = record.arch,
        .state = if (path == null) .NO_TARGET else .LOADING,
    };
    if (path != null and bridge.isDebugging()) {
        const pid = bridge.DbgGetProcessId();
        if (pid != 0) {
            s.target_pid = pid;
            // Headless sessions open executables. Use the process image's Win32
            // path even when the engine callback uses a device or short name.
            if (record.mode == .headless) s.path = instances.processImagePath(a, pid) catch path;
            if (bridge.isRunning()) s.state = .RUNNING else if (paused) s.state = .PAUSED;
        }
    }
    target_lock.lock();
    defer target_lock.unlock();
    if (selected != generation) return error.TargetChanged;
    return s;
}
