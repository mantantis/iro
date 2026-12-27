// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! System health check (`iro --health` and the "Health check" card in the
//! command palette): inspects `init.lua`, terminal support and optional helper
//! tools in `PATH` without spawning subprocesses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const fileio = @import("fileio.zig");
const Lang = @import("lang.zig").Lang;
const text = @import("text.zig");

pub const Status = enum { ok, missing, err };

pub const Row = struct {
    heading: bool = false,
    status: Status = .ok,
    name: []const u8,
    detail: []const u8 = "",
};

/// Checks whether `bin` exists as an executable file in any directory of
/// `path_env` (`PATH`, colon-separated).
pub fn hasExecutable(io: Io, path_env: ?[]const u8, bin: []const u8) bool {
    const p = path_env orelse return false;
    const cwd = Io.Dir.cwd();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var it = std.mem.splitScalar(u8, p, ':');
    while (it.next()) |dir_s| {
        if (dir_s.len == 0) continue;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir_s, bin }) catch continue;
        if (cwd.statFile(io, full, .{})) |st| {
            if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return true;
        } else |_| {}
    }
    return false;
}

fn configPathFromEnv(env: *const std.process.Environ.Map, buf: []u8) ?[]const u8 {
    return if (env.get("XDG_CONFIG_HOME")) |x|
        std.fmt.bufPrint(buf, "{s}/iro/init.lua", .{x}) catch null
    else if (env.get("HOME")) |h|
        std.fmt.bufPrint(buf, "{s}/.config/iro/init.lua", .{h}) catch null
    else
        null;
}

/// Gathers all health rows for the UI card or `--health` CLI output.
pub fn collect(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    l: Lang,
    kitty_gfx: ?bool,
) Allocator.Error![]const Row {
    var list: std.ArrayList(Row) = .empty;
    const en = l == .en;

    try list.append(arena, .{ .heading = true, .name = if (en) "Environment" else "Umgebung" });

    var cfg_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (configPathFromEnv(env, &cfg_buf)) |cfg_path| {
        if (Io.Dir.cwd().readFileAlloc(io, cfg_path, arena, .limited(4 * 1024 * 1024))) |raw| {
            var parsed = try config.Config.loadFromSlice(arena, raw);
            parsed.lang = l;
            if (parsed.errText()) |msg| {
                try list.append(arena, .{
                    .status = .err,
                    .name = "init.lua",
                    .detail = text.cleanName(arena, msg),
                });
            } else {
                try list.append(arena, .{
                    .status = .ok,
                    .name = "init.lua",
                    .detail = if (en) "loaded, no errors" else "geladen, fehlerfrei",
                });
            }
        } else |e| switch (e) {
            error.FileNotFound => try list.append(arena, .{
                .status = .missing,
                .name = "init.lua",
                .detail = if (en) "not created yet (defaults active)" else "noch nicht angelegt (Standardwerte)",
            }),
            error.OutOfMemory => return error.OutOfMemory,
            else => try list.append(arena, .{
                .status = .err,
                .name = "init.lua",
                .detail = @errorName(e),
            }),
        }
    } else {
        try list.append(arena, .{
            .status = .missing,
            .name = "init.lua",
            .detail = if (en) "no HOME / XDG_CONFIG_HOME" else "kein HOME / XDG_CONFIG_HOME",
        });
    }

    const raw_term = env.get("TERM") orelse "dumb";
    const term = text.cleanName(arena, raw_term);
    const in_mux = std.mem.indexOf(u8, raw_term, "tmux") != null or std.mem.indexOf(u8, raw_term, "screen") != null;
    const is_kitty = kitty_gfx orelse (!std.mem.eql(u8, raw_term, "dumb") and !in_mux and
        (std.mem.eql(u8, raw_term, "xterm-kitty") or env.get("KITTY_WINDOW_ID") != null));
    try list.append(arena, .{
        .status = .ok,
        .name = "Terminal",
        .detail = try std.fmt.allocPrint(arena, "{s} ({s})", .{
            term,
            if (is_kitty) "kitty" else if (en) "plain mode" else "schlichter Modus",
        }),
    });

    const path_env = env.get("PATH");
    try list.append(arena, .{ .heading = true, .name = if (en) "Optional helpers" else "Optionale Werkzeuge" });

    const HelperSpec = struct { bin: []const u8, de: []const u8, en: []const u8 };
    const helpers = [_]HelperSpec{
        .{ .bin = "git", .de = "Git-Spalte & Projektwurzel", .en = "git gutter & project root" },
        .{ .bin = "wl-paste", .de = "Wayland-Zwischenablage", .en = "Wayland clipboard" },
        .{ .bin = "gio", .de = "Papierkorb im Dateibaum", .en = "trash in the file tree" },
        .{ .bin = "zoxide", .de = "Ordnersprung (Alt+Z)", .en = "folder jumps (Alt+Z)" },
    };
    for (helpers) |h| {
        const ok = hasExecutable(io, path_env, h.bin);
        try list.append(arena, .{
            .status = if (ok) .ok else .missing,
            .name = h.bin,
            .detail = if (en) h.en else h.de,
        });
    }

    try list.append(arena, .{ .heading = true, .name = "Config Guard" });
    try list.append(arena, .{
        .status = .ok,
        .name = "JSON / JSONC",
        .detail = if (en) "built-in" else "eingebaut",
    });
    try list.append(arena, .{
        .status = .ok,
        .name = "Lua",
        .detail = if (en) "built-in" else "eingebaut",
    });

    const guards = [_]HelperSpec{
        .{ .bin = "sh", .de = "POSIX-Shell-Skripte", .en = "POSIX shell scripts" },
        .{ .bin = "bash", .de = "Bash-Skripte", .en = "Bash scripts" },
        .{ .bin = "findmnt", .de = "fstab", .en = "fstab" },
        .{ .bin = "visudo", .de = "sudoers", .en = "sudoers" },
        .{ .bin = "sshd", .de = "sshd_config", .en = "sshd_config" },
        .{ .bin = "systemd-analyze", .de = "systemd-Units", .en = "systemd units" },
    };
    for (guards) |g| {
        const ok = hasExecutable(io, path_env, g.bin);
        try list.append(arena, .{
            .status = if (ok) .ok else .missing,
            .name = g.bin,
            .detail = if (en) g.en else g.de,
        });
    }

    const has_hyprctl = hasExecutable(io, path_env, "hyprctl");
    const hypr_live = env.get("HYPRLAND_INSTANCE_SIGNATURE") != null;
    try list.append(arena, .{
        .status = if (has_hyprctl) .ok else .missing,
        .name = "hyprctl",
        .detail = if (has_hyprctl and hypr_live)
            (if (en) "Hyprland (session active)" else "Hyprland (Sitzung aktiv)")
        else
            "Hyprland",
    });

    return list.items;
}

/// Plain-text report for `iro --health`.
pub fn formatText(arena: Allocator, rows: []const Row, version: []const u8, l: Lang) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const en = l == .en;
    try out.print(arena, "iro {s} — {s}\n", .{ version, if (en) "Health check" else "Systemcheck" });
    for (rows) |r| {
        if (r.heading) {
            try out.print(arena, "\n{s}:\n", .{r.name});
            continue;
        }
        const mark = switch (r.status) {
            .ok => "✓",
            .missing => "–",
            .err => "✗",
        };
        try out.print(arena, "  {s} {s:<18} {s}\n", .{ mark, r.name, r.detail });
    }
    return out.items;
}

const testing = std.testing;

test "health check finds executables in PATH and reports broken init.lua" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "cfg/iro");
    try fileio.writeAtomic(io, tmp.dir, "bin/git", "#!/bin/sh\n");
    {
        var f = try tmp.dir.openFile(io, "bin/git", .{ .mode = .read_write });
        defer f.close(io);
        try f.setPermissions(io, .executable_file);
    }
    // Non-executable file must not count as an installed tool.
    try fileio.writeAtomic(io, tmp.dir, "bin/zoxide", "not executable\n");

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const bin_dir = try std.fmt.allocPrint(arena, "{s}/bin", .{root});
    const cfg_dir = try std.fmt.allocPrint(arena, "{s}/cfg", .{root});

    try testing.expect(hasExecutable(io, bin_dir, "git"));
    try testing.expect(!hasExecutable(io, bin_dir, "zoxide"));
    try testing.expect(!hasExecutable(io, bin_dir, "wl-paste"));

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", bin_dir);
    try env.put("XDG_CONFIG_HOME", cfg_dir);
    try env.put("TERM", "xterm-kitty");

    const clean_rows = try collect(arena, io, &env, .en, true);
    const clean_txt = try formatText(arena, clean_rows, "0.3.0", .en);
    try testing.expect(std.mem.indexOf(u8, clean_txt, "✓ git") != null);
    try testing.expect(std.mem.indexOf(u8, clean_txt, "✓ Lua") != null);
    try testing.expect(std.mem.indexOf(u8, clean_txt, "– zoxide") != null);
    try testing.expect(std.mem.indexOf(u8, clean_txt, "not created yet") != null);

    // Now write a broken init.lua and ensure it surfaces as an error.
    try fileio.writeAtomic(io, tmp.dir, "cfg/iro/init.lua", "tab_width = \"oops\"\n");
    const err_rows = try collect(arena, io, &env, .de, false);
    const err_txt = try formatText(arena, err_rows, "0.3.0", .de);
    try testing.expect(std.mem.indexOf(u8, err_txt, "✗ init.lua") != null);
}
