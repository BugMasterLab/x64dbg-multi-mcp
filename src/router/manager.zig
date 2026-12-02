const std = @import("std");
const ins = @import("../instances.zig");
const host = @import("host.zig");

const Allocator = std.mem.Allocator;
const heap = std.heap.page_allocator;
pub const Cancel = std.atomic.Value(bool);
const Owner = struct { host: host.Host, key: [24]u8, folder: [24]u8 };
const Selection = struct { record: ins.Record, id: []const u8 };

pub const Manager = struct {
    runtime: []const u8,
    root: []const u8,
    sessions: std.fs.Dir,
    owners: std.ArrayList(Owner),
    lock: std.Thread.Mutex = .{},

    pub fn init(runtime: []const u8, root: []const u8) !Manager {
        var base = try std.fs.cwd().makeOpenPath(root, .{});
        defer base.close();
        try base.makePath("logs");
        return .{
            .runtime = runtime,
            .root = root,
            .sessions = try base.makeOpenPath("sessions", .{}),
            .owners = std.ArrayList(Owner).init(heap),
        };
    }

    pub fn deinit(self: *Manager) void {
        for (self.owners.items) |owner| owner.host.requestExit();
        const deadline = host.Host.exitDeadline();
        for (self.owners.items) |owner| {
            owner.host.finishClose(deadline);
            self.cleanupOwner(owner);
        }
        self.owners.deinit();
        self.sessions.close();
    }

    fn cleanupFolder(self: *Manager, folder: [24]u8) void {
        // A relative, generated name below the directory we opened at startup.
        std.debug.assert(ins.validKey(&folder));
        self.sessions.deleteTree(&folder) catch |err|
            std.log.warn("Could not remove session {s}: {s}", .{ folder, @errorName(err) });
    }

    fn release(self: *Manager, owner: Owner) void {
        owner.host.close();
        self.cleanupOwner(owner);
    }

    fn cleanupOwner(self: *Manager, owner: Owner) void {
        self.cleanupFolder(owner.folder);
        var dir = ins.registryDir(heap, self.root) catch return;
        defer dir.close();
        var buf: [29]u8 = undefined;
        dir.deleteFile(ins.filename(&owner.key, &buf)) catch {};
    }

    pub fn reap(self: *Manager) void {
        while (true) {
            self.lock.lock();
            const dead = for (self.owners.items, 0..) |owner, i| {
                if (owner.host.exited()) break self.owners.swapRemove(i);
            } else null;
            self.lock.unlock();
            self.release(dead orelse return);
        }
    }

    fn records(self: *Manager, a: Allocator) ![]ins.Record {
        var dir = try ins.registryDir(a, self.root);
        defer dir.close();
        var found = std.ArrayList(ins.Record).init(a);
        var it = dir.iterate();
        while (try it.next()) |entry| {
            if (entry.kind != .file or entry.name.len != 29 or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const r = ins.read(a, dir, entry.name[0..24]) catch continue;
            if (ins.dead(r)) {
                dir.deleteFile(entry.name) catch {};
                continue;
            }
            try found.append(r);
        }
        return found.toOwnedSlice();
    }

    fn lookup(self: *Manager, a: Allocator, id: []const u8) !ins.Record {
        const key = try ins.keyFromId(id);
        var dir = try ins.registryDir(a, self.root);
        defer dir.close();
        const r = ins.read(a, dir, key) catch |err| switch (err) {
            error.FileNotFound => return error.StaleInstanceId,
            else => return err,
        };
        if (ins.dead(r)) return error.StaleInstanceId;
        return r;
    }

    fn exchange(a: Allocator, r: ins.Record, req: ins.Request, timeout: u32, cancel: *const Cancel) ![]const u8 {
        if (cancel.load(.acquire)) return error.Cancelled;
        const stream = std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, r.port)) catch |err| {
            if (ins.dead(r)) return error.StaleInstanceId;
            return err;
        };
        defer stream.close();
        try ins.socketTimeout(stream.handle, 1500);
        try ins.sendLine(stream.handle, try std.json.stringifyAlloc(a, req, .{}));
        return ins.readLine(a, stream.handle, 512 * 1024, timeout, cancel);
    }

    fn probe(a: Allocator, r: ins.Record, cancel: *const Cancel) !ins.Status {
        const line = try exchange(a, r, .{ .op = .status, .token = r.token }, 1500, cancel);
        const s = try std.json.parseFromSliceLeaky(ins.Status, a, line, .{});
        if (!std.mem.eql(u8, try ins.keyFromId(s.instance_id), r.key) or r.host_pid != s.host_pid or
            r.arch != s.arch or r.mode != s.mode) return error.InstanceIdentityMismatch;
        return s;
    }

    fn logPath(self: *Manager, a: Allocator, folder: [24]u8) ![]const u8 {
        const file = try std.fmt.allocPrint(a, "{s}.log", .{folder});
        return std.fs.path.join(a, &.{ self.root, "logs", file });
    }

    pub fn list(self: *Manager, a: Allocator, cancel: *const Cancel) ![]ins.Status {
        var result = std.ArrayList(ins.Status).init(a);
        for (try self.records(a)) |r| {
            if (cancel.load(.acquire)) return error.Cancelled;
            var s = probe(a, r, cancel) catch |err| switch (err) {
                error.Cancelled => return err,
                else => continue,
            };
            self.lock.lock();
            const folder = for (self.owners.items) |owner| {
                if (std.mem.eql(u8, &owner.key, r.key)) break owner.folder;
            } else null;
            self.lock.unlock();
            s.owned = folder != null;
            s.log_path = if (folder) |f| try self.logPath(a, f) else null;
            try result.append(s);
        }
        std.mem.sort(ins.Status, result.items, {}, struct {
            fn byPid(_: void, a1: ins.Status, b: ins.Status) bool {
                return a1.host_pid < b.host_pid;
            }
        }.byPid);
        return result.toOwnedSlice();
    }

    fn select(self: *Manager, a: Allocator, id: ?[]const u8, cancel: *const Cancel) !Selection {
        if (id) |specified| return .{ .record = try self.lookup(a, specified), .id = specified };
        const hosts = try self.records(a);
        if (hosts.len == 0) return error.NoInstances;
        if (hosts.len != 1) return error.InstanceIdRequired;
        const s = try probe(a, hosts[0], cancel);
        return .{ .record = hosts[0], .id = s.instance_id };
    }

    pub fn call(self: *Manager, a: Allocator, name: []const u8, args: std.json.Value, cancel: *const Cancel) !std.json.Value {
        const requested = args.object.get("instance_id");
        const selection = try self.select(a, if (requested) |id| id.string else null, cancel);
        const timeout: u32 = if (args.object.get("timeoutMs")) |n| @intCast(n.integer) else 30000;
        const line = try exchange(a, selection.record, .{
            .op = .call,
            .token = selection.record.token,
            .instance_id = selection.id,
            .name = name,
            .arguments = args,
        }, timeout + 3000, cancel);
        return std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    }

    pub fn open(self: *Manager, a: Allocator, path: []const u8, cancel: *const Cancel, log_path: *?[]const u8) !ins.Status {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.ExpectedAbsoluteExecutablePath;
        const requested = try std.fs.openFileAbsolute(path, .{});
        defer requested.close();
        const arch = try host.executableArch(requested);
        const target = try std.fs.cwd().realpathAlloc(a, path);
        const exe = try std.fs.path.join(a, &.{ self.runtime, @tagName(arch), "headless.exe" });
        std.fs.cwd().access(exe, .{}) catch return error.HeadlessHostMissing;
        const plugin = try std.fs.path.join(a, &.{ self.runtime, @tagName(arch), "plugins", if (arch == .x64) "x64dbg-MCP-Server.dp64" else "x64dbg-MCP-Server.dp32" });
        std.fs.cwd().access(plugin, .{}) catch return error.InstancePluginMissing;
        const folder = ins.randomHex(12);
        try self.sessions.makeDir(&folder);
        errdefer self.cleanupFolder(folder);
        const user_dir = try self.sessions.realpathAlloc(a, &folder);
        const output = try self.logPath(a, folder);
        const log = try std.fs.createFileAbsolute(output, .{ .exclusive = true });
        defer log.close();
        log_path.* = output;
        const child = try host.Host.launch(a, exe, user_dir, target, log);
        errdefer {
            child.close();
            // A host can publish its listener and then fail before the first
            // pause. Prune its registration even if it needed forced shutdown.
            var cleanup = std.heap.ArenaAllocator.init(heap);
            defer cleanup.deinit();
            _ = self.records(cleanup.allocator()) catch {};
        }
        const created = try ins.processCreation(child.process);
        var clock = try std.time.Timer.start();
        while (clock.read() < 25 * std.time.ns_per_s) {
            if (cancel.load(.acquire)) return error.Cancelled;
            if (child.exited()) return error.HeadlessHostExited;
            var scratch = std.heap.ArenaAllocator.init(heap);
            defer scratch.deinit();
            const tmp = scratch.allocator();
            for (try self.records(tmp)) |r| {
                if (r.host_pid != child.pid or r.created != created or r.arch != arch or r.mode != .headless) continue;
                const s = probe(tmp, r, cancel) catch continue;
                if (s.state != .PAUSED or s.target_pid == null or s.path == null) continue;
                const reported = try std.fs.openFileAbsolute(s.path.?, .{});
                defer reported.close();
                // Some providers do not expose file IDs. An exact canonical
                // path still identifies the usual local or network executable.
                const matches = ins.sameFile(requested, reported) catch std.mem.eql(u8, target, s.path.?);
                if (!matches) {
                    log.writer().print("\nRequested image: {s}\nReported image: {s}\n", .{ target, s.path.? }) catch {};
                    return error.UnexpectedTargetPath;
                }
                var ready = s;
                ready.instance_id = try a.dupe(u8, s.instance_id);
                ready.path = try a.dupe(u8, s.path.?);
                ready.owned = true;
                ready.log_path = output;
                self.lock.lock();
                defer self.lock.unlock();
                if (cancel.load(.acquire)) return error.Cancelled;
                try self.owners.append(.{ .host = child, .key = r.key[0..24].*, .folder = folder });
                return ready;
            }
            std.Thread.sleep(75 * std.time.ns_per_ms);
        }
        return error.FirstPauseTimedOut;
    }

    pub fn close(self: *Manager, a: Allocator, id: []const u8, cancel: *const Cancel) !void {
        const r = try self.lookup(a, id);
        const s = try probe(a, r, cancel);
        if (!std.mem.eql(u8, s.instance_id, id)) return error.StaleInstanceId;
        self.lock.lock();
        const owned = for (self.owners.items, 0..) |owner, i| {
            if (std.mem.eql(u8, &owner.key, r.key)) break self.owners.swapRemove(i);
        } else null;
        self.lock.unlock();
        self.release(owned orelse return error.InstanceNotOwned);
    }
};
