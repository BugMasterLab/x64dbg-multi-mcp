const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const package = std.zon.parse.fromSlice(struct { version: []const u8 }, b.allocator, @embedFile("build.zig.zon"), null, .{
        .ignore_unknown_fields = true,
    }) catch @panic("Invalid package manifest");
    const version = std.SemanticVersion.parse(package.version) catch @panic("Invalid package version");
    const package_info = b.addOptions();
    package_info.addOption([]const u8, "version", package.version);
    package_info.addOption(i32, "major", @intCast(version.major));

    // ── x32 plugin (.dp32) ──────────────────────────────────────────
    const x32_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86,
            .os_tag = .windows,
            .abi = .gnu,
        }),
        .optimize = optimize,
    });
    x32_mod.addOptions("package_info", package_info);
    x32_mod.linkSystemLibrary("kernel32", .{});
    x32_mod.linkSystemLibrary("ws2_32", .{});
    x32_mod.linkSystemLibrary("user32", .{});

    const x32 = b.addLibrary(.{
        .name = "x64dbg-MCP-Server",
        .root_module = x32_mod,
        .linkage = .dynamic,
    });

    const install_x32 = b.addInstallArtifact(x32, .{
        .dest_dir = .{ .override = .{ .custom = "x32/plugins" } },
        .dest_sub_path = "x64dbg-MCP-Server.dp32",
        .implib_dir = .disabled,
        .pdb_dir = .disabled,
    });

    // ── x64 plugin (.dp64) ──────────────────────────────────────────
    const x64_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .windows,
            .abi = .gnu,
        }),
        .optimize = optimize,
    });
    x64_mod.addOptions("package_info", package_info);
    x64_mod.linkSystemLibrary("kernel32", .{});
    x64_mod.linkSystemLibrary("ws2_32", .{});
    x64_mod.linkSystemLibrary("user32", .{});

    const x64 = b.addLibrary(.{
        .name = "x64dbg-MCP-Server",
        .root_module = x64_mod,
        .linkage = .dynamic,
    });

    const install_x64 = b.addInstallArtifact(x64, .{
        .dest_dir = .{ .override = .{ .custom = "x64/plugins" } },
        .dest_sub_path = "x64dbg-MCP-Server.dp64",
        .implib_dir = .disabled,
        .pdb_dir = .disabled,
    });

    b.default_step.dependOn(&install_x32.step);
    b.default_step.dependOn(&install_x64.step);

    const router = b.addExecutable(.{
        .name = "x64dbg-mcp-router",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/router.zig"),
            .target = x64_mod.resolved_target.?,
            .optimize = optimize,
        }),
    });
    router.root_module.addOptions("package_info", package_info);
    router.root_module.linkSystemLibrary("user32", .{});
    // A desktop MCP client supplies pipes and may launch us without a console.
    router.subsystem = .Windows;
    const install_router = b.addInstallArtifact(router, .{
        .dest_dir = .{ .override = .prefix },
        .pdb_dir = .disabled,
    });
    b.default_step.dependOn(&install_router.step);

    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{ "src/mcp/json.zig", "src/mcp/routed.zig", "src/instances.zig" }) |file| {
        const unit_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(file),
            .target = b.graph.host,
            .optimize = optimize,
        }) });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    const integration = b.step("test-integration", "Exercise x32/x64 headless and GUI hosts on Windows");
    if (b.option([]const u8, "x64dbg-dir", "Path to the extracted x64dbg release")) |runtime| {
        const run = b.addSystemCommand(&.{"python"});
        run.addFileArg(b.path("tests/headless_integration.py"));
        run.addArgs(&.{ "--runtime", runtime, "--dist", b.getInstallPath(.prefix, ""), "--zig", b.graph.zig_exe });
        run.step.dependOn(b.getInstallStep());
        integration.dependOn(&run.step);
    } else integration.dependOn(&b.addFail("Pass -Dx64dbg-dir=<release directory containing x32 and x64>").step);
}
