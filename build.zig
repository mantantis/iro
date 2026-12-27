// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

const std = @import("std");
const builtin = @import("builtin");

// iro is pinned to exactly one Zig release series. Zig regularly breaks
// existing code between versions, so upgrades happen deliberately.
comptime {
    const v = builtin.zig_version;
    if (v.major != 0 or v.minor != 17) {
        @compileError("iro requires Zig 0.17.x (found: " ++ builtin.zig_version_string ++ ")");
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    // Stability rule: iro is always built in safe mode. Memory errors then end in a
    // controlled abort instead of silent data corruption.
    const optimize = b.option(
        std.lang.Optimize,
        "optimize",
        "Build mode (default: safe)",
    ) orelse .safe;

    const lua_src = b.option(
        []const u8,
        "lua-src",
        "Build and link Lua 5.4 statically from this source directory",
    );

    const strip_bin = b.option(
        bool,
        "strip",
        "Strip debug symbols from the installed binary",
    ) orelse false;

    const lua_static: ?*std.Build.Step.Compile = if (lua_src) |dir| blk: {
        const lua_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        lua_mod.addIncludePath(.{ .cwd_relative = dir });
        lua_mod.addCSourceFiles(.{
            .root = .{ .cwd_relative = dir },
            .files = &lua_c_files,
            .flags = &.{
                "-std=gnu99",
                "-DLUA_USE_POSIX",
                "-fno-sanitize=undefined",
            },
        });
        break :blk b.addLibrary(.{
            .name = "lua5.4",
            .linkage = .static,
            .root_module = lua_mod,
        });
    } else null;

    const vaxis_dep = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const vaxis_mod = vaxis_dep.module("vaxis");

    // The core: text buffer, editor logic, file access. Knows nothing about the
    // terminal and can therefore be tested fully automatically.
    const core = b.addModule("iro", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis_mod },
        },
    });
    core.link_libc = true;
    if (lua_static) |lib| {
        core.linkLibrary(lib);
    } else {
        core.linkSystemLibrary("lua5.4", .{});
    }

    const exe = b.addExecutable(.{
        .name = "iro",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_bin,
            .imports = &.{
                .{ .name = "iro", .module = core },
                .{ .name = "vaxis", .module = vaxis_mod },
            },
        }),
    });
    exe.root_module.link_libc = true;
    if (lua_static) |lib| {
        exe.root_module.linkLibrary(lib);
    } else {
        exe.root_module.linkSystemLibrary("lua5.4", .{});
    }
    b.installArtifact(exe);

    const run_step = b.step("run", "Run iro");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const core_tests = b.addTest(.{ .root_module = core });
    const run_core_tests = b.addRunArtifact(core_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_core_tests.step);
}

/// Lua 5.4 core and standard library sources (matching upstream Makefile's
/// CORE_O + LIB_O, without the standalone CLI `lua.c`/`luac.c`).
const lua_c_files = [_][]const u8{
    "lapi.c",     "lcode.c",    "lctype.c",  "ldebug.c",   "ldo.c",
    "ldump.c",    "lfunc.c",    "lgc.c",     "llex.c",     "lmem.c",
    "lobject.c",  "lopcodes.c", "lparser.c", "lstate.c",   "lstring.c",
    "ltable.c",   "ltm.c",      "lundump.c", "lvm.c",      "lzio.c",
    "lauxlib.c",  "lbaselib.c", "lcorolib.c", "ldblib.c",  "liolib.c",
    "lmathlib.c", "loadlib.c",  "loslib.c",  "lstrlib.c",  "ltablib.c",
    "lutf8lib.c", "linit.c",
};
