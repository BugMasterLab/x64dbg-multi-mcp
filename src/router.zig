const std = @import("std");
const ins = @import("instances.zig");
const routed = @import("mcp/routed.zig");
const json = @import("mcp/json.zig");
const management = @import("router/manager.zig");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const heap = std.heap.page_allocator;
const eql = std.mem.eql;
var output_lock: std.Thread.Mutex = .{};

fn encode(a: Allocator, value: anytype) ![]const u8 {
    return std.json.stringifyAlloc(a, value, .{});
}

fn parse(a: Allocator, data: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, data, .{});
}

fn emit(a: Allocator, message: anytype) !void {
    const bytes = try encode(a, message);
    output_lock.lock();
    defer output_lock.unlock();
    const out = std.io.getStdOut();
    try out.writeAll(bytes);
    try out.writeAll("\n");
}

fn reply(a: Allocator, id: Value, result: anytype) !void {
    try emit(a, .{ .jsonrpc = "2.0", .id = id, .result = result });
}

fn rpcError(a: Allocator, id: Value, code: i32, message: []const u8) !void {
    try emit(a, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
}

fn toolError(a: Allocator, text: []const u8) !Value {
    return parse(a, try encode(a, .{ .content = .{.{ .type = "text", .text = text }}, .isError = true }));
}

fn structured(a: Allocator, value: anytype) !Value {
    const text = try encode(a, value);
    return parse(a, try encode(a, .{ .content = .{.{ .type = "text", .text = text }}, .structuredContent = value }));
}

const Tool = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: struct {
        type: []const u8 = "object",
        properties: Value,
        required: []const []const u8,
        additionalProperties: bool = false,
    },
    annotations: struct { readOnlyHint: bool },
};

fn tool(a: Allocator, name: []const u8, desc: []const u8, props: []const u8, required: []const []const u8, has_id: bool, read_only: bool) !Tool {
    var properties = try parse(a, props);
    if (has_id) try properties.object.put("instance_id", try parse(a,
        \\{"type":"string","description":"Target ID from list_instances. Required when multiple debugger instances are open."}
    ));
    return .{ .name = name, .description = desc, .inputSchema = .{ .properties = properties, .required = required }, .annotations = .{ .readOnlyHint = read_only } };
}

fn toolList(a: Allocator) ![]Tool {
    var list = std.ArrayList(Tool).init(a);
    try list.append(try tool(a, "list_instances", "List reachable local GUI and headless debugger instances, their targets and ownership.", "{}", &.{}, false, true));
    try list.append(try tool(a, "open_headless", "Open a Windows executable in a new isolated headless debugger and wait for its first pause.",
        \\{"path":{"type":"string","description":"Absolute path to an x86 or x64 Windows executable."}}
    , &.{"path"}, false, false));
    try list.append(try tool(a, "close_headless", "Close a headless session created by this router.", "{}", &.{"instance_id"}, true, false));
    for (routed.tools) |t| try list.append(try tool(a, t.name, t.description, t.properties, t.required, true, t.read_only));
    return list.toOwnedSlice();
}

fn runTool(manager: *management.Manager, a: Allocator, name: []const u8, args: Value, cancel: *management.Cancel, log: *?[]const u8) !Value {
    if (args != .object) return error.InvalidArguments;
    manager.reap();
    if (eql(u8, name, "list_instances")) {
        if (args.object.count() != 0) return error.InvalidArguments;
        return structured(a, .{ .instances = try manager.list(a, cancel) });
    }
    if (eql(u8, name, "open_headless")) {
        const path = json.getStringField(args, "path") orelse return error.ExpectedAbsoluteExecutablePath;
        if (args.object.count() != 1) return error.InvalidArguments;
        return structured(a, try manager.open(a, path, cancel, log));
    }
    if (eql(u8, name, "close_headless")) {
        const id = json.getStringField(args, "instance_id") orelse return error.InstanceIdRequired;
        if (args.object.count() != 1) return error.InvalidArguments;
        try manager.close(a, id, cancel);
        return structured(a, .{ .closed = true, .instance_id = id });
    }
    if (!routed.validArgs(name, args)) return error.InvalidToolOrArguments;
    const result = try manager.call(a, name, args, cancel);
    if (json.getStringField(result, "error")) |message| return toolError(a, message);
    if (json.getObjectField(result, "content") == null) return error.InvalidInstanceResponse;
    return result;
}

fn errorText(a: Allocator, err: anyerror, log: ?[]const u8) ![]const u8 {
    const message: []const u8 = switch (err) {
        error.InstanceIdRequired => "Pass instance_id from list_instances.",
        error.NoInstances => "Open a debugger with the plugin installed or call open_headless.",
        error.StaleInstanceId => "Refresh list_instances and select the current target.",
        error.InstanceNotOwned => "Only the router that opened a headless session can close it.",
        error.HeadlessHostMissing, error.InstancePluginMissing => "Check --x64dbg-dir and install the plugin matching the target architecture.",
        error.FirstPauseTimedOut => "The host did not report a paused target within 25 seconds.",
        else => "",
    };
    if (log) |path| return std.fmt.allocPrint(a, "{s}. {s} Host log: {s}", .{ @errorName(err), message, path });
    return if (message.len == 0) @errorName(err) else std.fmt.allocPrint(a, "{s}. {s}", .{ @errorName(err), message });
}

const Slot = struct {
    thread: ?std.Thread = null,
    id_key: ?[]const u8 = null,
    done: management.Cancel = management.Cancel.init(true),
    cancel: management.Cancel = management.Cancel.init(false),
    shutdown_cancel: management.Cancel = management.Cancel.init(false),

    fn join(self: *Slot) void {
        if (self.thread) |t| t.join();
        if (self.id_key) |key| heap.free(key);
        self.thread = null;
        self.id_key = null;
    }

    fn work(self: *Slot, manager: *management.Manager, line: []u8) void {
        defer self.done.store(true, .release);
        defer heap.free(line);
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const a = arena.allocator();
        // The input loop validated the envelope before transferring the line.
        const root = parse(a, line) catch return;
        const id = root.object.get("id").?;
        const params = root.object.get("params").?;
        const name = json.getStringField(params, "name").?;
        const args = params.object.get("arguments") orelse Value{ .object = std.json.ObjectMap.init(a) };
        var log_path: ?[]const u8 = null;
        const result = runTool(manager, a, name, args, &self.cancel, &log_path) catch |err| blk: {
            const reason = if (err == error.Cancelled and self.shutdown_cancel.load(.acquire)) error.ShuttingDown else err;
            break :blk toolError(a, errorText(a, reason, log_path) catch @errorName(reason)) catch return;
        };
        reply(a, id, result) catch {};
    }
};

fn version(params: Value) []const u8 {
    const supported = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
    const requested = json.getStringField(params, "protocolVersion") orelse return supported[0];
    for (supported) |v| if (eql(u8, v, requested)) return v;
    return supported[0];
}

fn handle(manager: *management.Manager, slots: []Slot, a: Allocator, line: []const u8) !void {
    const root = parse(a, line) catch return rpcError(a, .null, -32700, "Parse error");
    const method = json.getStringField(root, "method") orelse return rpcError(a, .null, -32600, "Missing method");
    const protocol = json.getStringField(root, "jsonrpc") orelse "";
    if (!eql(u8, protocol, "2.0")) return rpcError(a, .null, -32600, "Expected JSON-RPC 2.0");
    const params = root.object.get("params") orelse Value.null;
    const id = root.object.get("id") orelse {
        if (eql(u8, method, "notifications/cancelled")) {
            const request_id = json.getObjectField(params, "requestId") orelse return;
            const key = try encode(a, request_id);
            for (slots) |*s| if (s.id_key) |active| {
                if (eql(u8, active, key)) s.cancel.store(true, .release);
            };
        }
        return;
    };
    if (id != .integer and id != .string) return rpcError(a, .null, -32600, "Invalid request ID");
    if (eql(u8, method, "initialize")) return reply(a, id, .{
        .protocolVersion = version(params),
        .capabilities = .{ .tools = struct {}{} },
        .serverInfo = .{ .name = "x64dbg-mcp-router", .version = @import("package_info").version },
    });
    if (eql(u8, method, "ping")) return reply(a, id, struct {}{});
    if (eql(u8, method, "tools/list")) return reply(a, id, .{ .tools = try toolList(a) });
    if (!eql(u8, method, "tools/call")) return rpcError(a, id, -32601, "Method not found");
    if (json.getStringField(params, "name") == null) return rpcError(a, id, -32602, "Missing tool name");
    const key = try encode(a, id);
    var free: ?*Slot = null;
    for (slots) |*s| {
        if (s.done.load(.acquire)) {
            if (free == null) free = s;
        } else if (eql(u8, s.id_key.?, key)) return rpcError(a, id, -32600, "Duplicate active request ID");
    }
    const slot = free orelse return rpcError(a, id, -32000, "Too many active requests");
    slot.join();
    const owned_line = try heap.dupe(u8, line);
    errdefer heap.free(owned_line);
    slot.id_key = try heap.dupe(u8, key);
    slot.cancel.store(false, .release);
    slot.done.store(false, .release);
    slot.thread = std.Thread.spawn(.{}, Slot.work, .{ slot, manager, owned_line }) catch |err| {
        slot.done.store(true, .release);
        return err;
    };
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try std.process.argsAlloc(a);
    const runtime = if (argv.len == 1) try std.fs.selfExeDirPathAlloc(a) else if (argv.len == 3 and eql(u8, argv[1], "--x64dbg-dir"))
        try std.fs.cwd().realpathAlloc(a, argv[2])
    else {
        std.debug.print("Usage: x64dbg-mcp-router.exe [--x64dbg-dir DIR]\n", .{});
        if (argv.len == 2 and eql(u8, argv[1], "--help")) return;
        return error.InvalidArguments;
    };
    var manager = try management.Manager.init(runtime, try ins.stateDir(a));
    defer manager.deinit();
    var slots = [_]Slot{.{}} ** 32;
    defer {
        for (&slots) |*s| {
            if (!s.cancel.load(.acquire)) s.shutdown_cancel.store(true, .release);
            s.cancel.store(true, .release);
        }
        for (&slots) |*s| s.join();
    }
    var input = std.io.bufferedReader(std.io.getStdIn().reader());
    const reader = input.reader();
    while (true) {
        var request = std.heap.ArenaAllocator.init(heap);
        defer request.deinit();
        const tmp = request.allocator();
        const line = reader.readUntilDelimiterOrEofAlloc(tmp, '\n', 1024 * 1024) catch |err| switch (err) {
            error.StreamTooLong => {
                try reader.skipUntilDelimiterOrEof('\n');
                try rpcError(tmp, .null, -32600, "Request exceeds 1 MiB");
                continue;
            },
            error.BrokenPipe => break,
            else => return err,
        } orelse break;
        if (std.mem.trim(u8, line, " \t\r").len != 0) try handle(&manager, &slots, tmp, line);
    }
}
