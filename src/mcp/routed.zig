const std = @import("std");

const Tool = struct { name: []const u8, description: []const u8, properties: []const u8 = "{}", required: []const []const u8 = &.{}, read_only: bool = true };
pub const tools = [_]Tool{
    .{ .name = "GetDebugState", .description = "Read the target PID, execution state and current instruction address." },
    .{ .name = "GetCurrentAddress", .description = "Read the current instruction address and label." },
    .{ .name = "GetAllRegisters", .description = "Read general-purpose registers of the paused thread." },
    .{ .name = "GetEventLog", .description = "Read recent debugger events.", .properties = "{\"count\":{\"type\":\"integer\",\"minimum\":1}}" },
    .{ .name = "WaitForEvent", .description = "Wait for and consume pending events in this instance.", .properties = timeout_properties, .read_only = false },
    .{ .name = "WaitForPause", .description = "Wait until this target pauses or exits.", .properties = timeout_properties },
    .{ .name = "Disassemble", .description = "Read instructions at the current IP or a numeric address.", .properties = disassemble_properties },
    .{ .name = "StepInto", .description = "Step one instruction in this instance.", .read_only = false },
    .{ .name = "StepOver", .description = "Step over one instruction in this instance.", .read_only = false },
    .{ .name = "SetBreakpoint", .description = "Set a software breakpoint in this instance.", .properties = target_properties, .required = &.{"target"}, .read_only = false },
    .{ .name = "ListBreakpoints", .description = "List software, hardware and memory breakpoints in this instance." },
    .{ .name = "DeleteBreakpoint", .description = "Remove the breakpoint at the selected target in this instance.", .properties = target_properties, .required = &.{"target"}, .read_only = false },
    .{ .name = "run", .description = "Resume this instance and wait for its next pause or exit (default 30 seconds).", .properties = timeout_properties, .read_only = false },
};
const disassemble_properties =
    \\{"address":{"type":["integer","string"],"description":"Numeric address, hexadecimal string, or cip (default)."},"count":{"type":"integer","minimum":1,"maximum":100}}
;
const target_properties =
    \\{"target":{"type":["integer","string"],"description":"Numeric address, hexadecimal string, cip, or module:export (for example app:main)."}}
;
const timeout_properties = "{\"timeoutMs\":{\"type\":\"integer\",\"minimum\":100,\"maximum\":120000}}";

pub fn find(name: []const u8) ?Tool {
    for (tools) |t| if (std.mem.eql(u8, name, t.name)) return t;
    return null;
}

pub fn numericAddress(comptime T: type, value: std.json.Value) ?T {
    if (value == .integer) return std.math.cast(T, value.integer);
    if (value != .string) return null;
    const digits = if (std.ascii.startsWithIgnoreCase(value.string, "0x")) value.string[2..] else value.string;
    if (digits.len == 0 or digits.len > 16) return null;
    for (digits) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseUnsigned(T, digits, 16) catch null;
}

pub fn symbolicTarget(value: std.json.Value) bool {
    if (value != .string or value.string.len > 254) return false;
    const s = value.string;
    if (std.mem.eql(u8, s, "cip")) return true;
    const i = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (i == 0 or i + 1 == s.len) return false;
    for (s, 0..) |c, index| {
        if (index != i and !std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_.@$?-", c) == null) return false;
    }
    return true;
}

pub fn validArgs(name: []const u8, args: std.json.Value) bool {
    const tool = find(name) orelse return false;
    if (args != .object) return false;
    for (tool.required) |field| if (!args.object.contains(field)) return false;
    var it = args.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "instance_id")) {
            if (v != .string) return false;
        } else if (std.mem.eql(u8, key, "address") and std.mem.eql(u8, name, "Disassemble")) {
            if (v == .string and std.mem.eql(u8, v.string, "cip")) continue;
            if (numericAddress(u64, v) == null) return false;
        } else if (std.mem.eql(u8, key, "target") and (std.mem.eql(u8, name, "SetBreakpoint") or std.mem.eql(u8, name, "DeleteBreakpoint"))) {
            if (numericAddress(u64, v) == null and !symbolicTarget(v)) return false;
        } else if (std.mem.eql(u8, key, "count") and
            (std.mem.eql(u8, name, "GetEventLog") or std.mem.eql(u8, name, "Disassemble")))
        {
            if (v != .integer or v.integer < 1 or (std.mem.eql(u8, name, "Disassemble") and v.integer > 100)) return false;
        } else if (std.mem.eql(u8, key, "timeoutMs") and
            (std.mem.eql(u8, name, "WaitForPause") or std.mem.eql(u8, name, "WaitForEvent") or std.mem.eql(u8, name, "run")))
        {
            if (v != .integer or v.integer < 100 or v.integer > 120000) return false;
        } else return false;
    }
    return true;
}

test "routed argument schemas constrain addresses, counts and timeouts" {
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ "Disassemble", "{\"address\":\"cip\",\"count\":100}", true },
        .{ "Disassemble", "{\"address\":\"0x7FFF\"}", true },
        .{ "Disassemble", "{\"address\":4096}", true },
        .{ "Disassemble", "{\"address\":-1}", false },
        .{ "Disassemble", "{\"address\":\"cip+1\"}", false },
        .{ "Disassemble", "{\"count\":101}", false },
        .{ "WaitForEvent", "{\"timeoutMs\":120000}", true },
        .{ "WaitForPause", "{\"timeoutMs\":120001}", false },
        .{ "GetDebugState", "{\"instance_id\":1}", false },
        .{ "StepInto", "{\"count\":2}", false },
        .{ "UnknownTool", "{}", false },
        .{ "SetBreakpoint", "{}", false },
        .{ "SetBreakpoint", "{\"target\":\"fixture:qa_tick\"}", true },
        .{ "SetBreakpoint", "{\"target\":\"0x1234;run\"}", false },
        .{ "DeleteBreakpoint", "{\"target\":12}", true },
        .{ "DeleteBreakpoint", "{\"target\":\"fixture:\"}", false },
        .{ "ListBreakpoints", "{\"target\":12}", false },
        .{ "run", "{\"timeoutMs\":100}", true },
    }) |case| {
        const args = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case[1], .{});
        defer args.deinit();
        try std.testing.expectEqual(case[2], validArgs(case[0], args.value));
    }
    try std.testing.expectEqual(@as(?u32, null), numericAddress(u32, .{ .string = "0x100000000" }));
    try std.testing.expectEqual(@as(?u64, 0xcf), numericAddress(u64, .{ .string = "cf" }));
}
