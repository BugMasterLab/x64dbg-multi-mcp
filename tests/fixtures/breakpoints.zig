const std = @import("std");

const test_exception = 0xE0424242;
extern "kernel32" fn RaiseException(u32, u32, u32, ?[*]const usize) callconv(.winapi) void;
extern "kernel32" fn AddVectoredExceptionHandler(u32, *const fn (*const ExceptionPointers) callconv(.winapi) i32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

const ExceptionPointers = extern struct {
    record: *const extern struct { code: u32 },
};

fn handleException(info: *const ExceptionPointers) callconv(.winapi) i32 {
    return if (info.record.code == test_exception) -1 else 0;
}

// A dedicated page keeps a page watchpoint independent of bookkeeping writes.
export var qa_page: [4096]u8 align(4096) linksection(".qadata") = .{1} ++ .{0} ** 4095;
export var qa_iteration: u32 = 0;
export var qa_total: u32 = 0;
export var qa_worker_tid: u32 = 0;
export const qa_text = "XDBG_QA_MARKER_2026".*;

export fn qa_tick() callconv(.c) void {
    const cell: *volatile u8 = &qa_page[0];
    cell.* +%= 1;
}

export fn qa_after() callconv(.c) void {
    const total: *volatile u32 = &qa_total;
    total.* +%= 1;
}

// Distinct instruction boundaries for the bulk-delete regression.
export fn qa_bulk() callconv(.c) void {
    const total: *volatile u32 = &qa_total;
    inline for (1..161) |value| total.* +%= value;
}

var worker_ready: std.Thread.ResetEvent = .{};

fn idleWorker() void {
    qa_worker_tid = std.Thread.getCurrentId();
    worker_ready.set();
    Sleep(std.os.windows.INFINITE);
}

pub fn main() void {
    _ = AddVectoredExceptionHandler(1, handleException);
    const worker = std.Thread.spawn(.{}, idleWorker, .{}) catch return;
    worker.detach();
    // Windows delivers the thread creation debug event before this worker
    // executes. Wait for that point before the first qa_tick breakpoint.
    worker_ready.wait();
    const iteration: *volatile u32 = &qa_iteration;
    while (iteration.* < 160) {
        iteration.* += 1;
        @call(.never_inline, qa_tick, .{});
        @call(.never_inline, qa_after, .{});
        if (iteration.* == 80) RaiseException(test_exception, 0, 0, null);
        Sleep(15);
    }
    @call(.never_inline, qa_bulk, .{});
    std.mem.doNotOptimizeAway(&qa_text);
}
