// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! Config Guard: checks known system and dotfile configs before saving so
//! a typo in fstab, sudoers, sshd_config, systemd units, shell scripts, JSON or
//! Lua is caught before it hits disk. For Hyprland configs, waits for the reload
//! that saving triggers and then queries `hyprctl configerrors`.
//!
//! If the matching checker program is not installed (or times out), iro stays
//! quiet and saves normally.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const fileio = @import("fileio.zig");
const Lang = @import("lang.zig").Lang;
const text = @import("text.zig");

pub const Checker = enum {
    fstab,
    sudoers,
    sshd,
    systemd,
    bash,
    sh,
    json,
    jsonc,
    lua,

    pub fn toolName(self: Checker) []const u8 {
        return switch (self) {
            .fstab => "findmnt",
            .sudoers => "visudo",
            .sshd => "sshd",
            .systemd => "systemd-analyze",
            .bash => "bash",
            .sh => "sh",
            .json => "JSON",
            .jsonc => "JSONC",
            .lua => "Lua",
        };
    }
};

pub const Problem = struct {
    tool: []const u8,
    detail: []u8,

    pub fn deinit(self: Problem, gpa: Allocator) void {
        gpa.free(self.detail);
    }
};

/// Which pre-save checker (if any) applies to `path` and its contents.
pub fn detect(path: []const u8, content: []const u8) ?Checker {
    const base = std.fs.path.basename(path);
    if (base.len == 0) return null;

    if (std.mem.eql(u8, base, "fstab") or std.mem.endsWith(u8, base, ".fstab")) return .fstab;

    // `visudo` lets the editor work on `sudoers.tmp`.
    if (std.mem.eql(u8, base, "sudoers") or std.mem.eql(u8, base, "sudoers.tmp")) return .sudoers;
    if (std.mem.indexOf(u8, path, "/sudoers.d/") != null) {
        if (!std.mem.startsWith(u8, base, ".") and !std.mem.endsWith(u8, base, "~") and
            !std.ascii.eqlIgnoreCase(base, "README"))
        {
            return .sudoers;
        }
    }

    if (std.mem.eql(u8, base, "sshd_config")) return .sshd;
    if (std.mem.indexOf(u8, path, "/sshd_config.d/") != null and std.mem.endsWith(u8, base, ".conf")) {
        return .sshd;
    }

    const unit_exts = [_][]const u8{
        ".service", ".socket", ".timer", ".mount", ".automount", ".path", ".target", ".slice",
    };
    for (unit_exts) |ext| {
        if (std.mem.endsWith(u8, base, ext) and base.len > ext.len) return .systemd;
    }

    if (isJsonc(path)) return .jsonc;
    if (std.mem.endsWith(u8, base, ".json")) return .json;

    // For scripts, an explicit shebang overrides the extension so we never run
    // `sh -n` on a zsh, fish or Python file.
    if (shebangChecker(content)) |kind| return kind;
    if (std.mem.startsWith(u8, content, "#!")) return null;
    if (std.mem.endsWith(u8, base, ".lua")) return .lua;
    if (std.mem.endsWith(u8, base, ".bash")) return .bash;
    if (std.mem.endsWith(u8, base, ".sh")) return .sh;
    return null;
}

/// With `sudoedit`, the editor only sees a copy in /var/tmp whose name hides
/// the original (`fstab.hrXpcOpD`, `pacman2n5oOGbU.conf`, and the folder is
/// lost entirely). If iro runs under `sudoedit` or `sudo -e`, this returns the
/// original path from its command line, written into `out`, so the right
/// checker applies. `null`: not a sudoedit copy.
pub fn sudoeditOriginal(io: Io, path: []const u8, out: []u8) ?[]const u8 {
    if (@import("builtin").os.tag != .linux) return null;
    if (!std.mem.startsWith(u8, path, "/var/tmp/")) return null;
    const copy = std.fs.path.basename(path);
    // The editor may sit below a monitor process; look a few levels up.
    var pid: i32 = std.os.linux.getppid();
    for (0..4) |_| {
        if (pid <= 1) return null;
        var name_buf: [64]u8 = undefined;
        var buf: [8192]u8 = undefined;
        const cmd_path = std.fmt.bufPrint(&name_buf, "/proc/{d}/cmdline", .{pid}) catch return null;
        const cmdline = Io.Dir.cwd().readFile(io, cmd_path, &buf) catch return null;
        if (originalFromCmdline(cmdline, copy)) |orig| {
            // Only the name and folder matter for detection, so a relative
            // argument is enough once it starts with a slash.
            const sep: []const u8 = if (std.mem.startsWith(u8, orig, "/")) "" else "/";
            return std.fmt.bufPrint(out, "{s}{s}", .{ sep, orig }) catch null;
        }
        const stat_path = std.fmt.bufPrint(&name_buf, "/proc/{d}/stat", .{pid}) catch return null;
        const stat = Io.Dir.cwd().readFile(io, stat_path, &buf) catch return null;
        pid = parentFromStat(stat) orelse return null;
    }
    return null;
}

/// The argument of a `sudoedit` / `sudo -e` command line (NUL-separated)
/// whose temporary copy is called `copy`.
fn originalFromCmdline(cmdline: []const u8, copy: []const u8) ?[]const u8 {
    var args = std.mem.tokenizeScalar(u8, cmdline, 0);
    const prog = std.fs.path.basename(args.next() orelse return null);
    var editing = std.mem.eql(u8, prog, "sudoedit");
    if (!editing and !std.mem.eql(u8, prog, "sudo")) return null;
    var found: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--edit")) editing = true;
        if (arg[0] == '-') continue;
        if (found == null and isSudoeditCopy(std.fs.path.basename(arg), copy)) found = arg;
    }
    return if (editing) found else null;
}

/// Does sudoedit name the copy of a file called `orig` like `copy`? It adds
/// eight random characters: before the last dot if there is one
/// (`pacman.conf` → `pacmanXXXXXXXX.conf`), otherwise after a dot
/// (`fstab` → `fstab.XXXXXXXX`).
fn isSudoeditCopy(orig: []const u8, copy: []const u8) bool {
    if (orig.len == 0) return false;
    if (std.mem.lastIndexOfScalar(u8, orig, '.')) |dot| {
        const stem = orig[0..dot];
        const ext = orig[dot..];
        return copy.len == orig.len + 8 and std.mem.startsWith(u8, copy, stem) and std.mem.endsWith(u8, copy, ext);
    }
    return copy.len == orig.len + 9 and std.mem.startsWith(u8, copy, orig) and copy[orig.len] == '.';
}

/// Parent PID from the content of /proc/<pid>/stat ("pid (comm) state ppid …").
fn parentFromStat(stat: []const u8) ?i32 {
    // The program name may contain spaces and parentheses; it ends at the last ')'.
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    _ = fields.next() orelse return null; // state
    return std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch null;
}

/// Does `path` look like a Hyprland config file? Checked after saving via
/// `hyprctl configerrors`. Current Hyprland reads Lua (`hyprland.lua` and the
/// files it requires); older versions read `hyprland.conf`. The other Hypr
/// tools (hyprlock, hypridle, …) keep their own *.conf files in the same
/// folder. Hyprland never reads those, so its error list says nothing about them.
pub fn isHyprConfig(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "/hypr/") == null) return false;
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".lua")) return true;
    if (!std.mem.endsWith(u8, base, ".conf")) return false;
    const other_tools = [_][]const u8{ "hyprlock", "hypridle", "hyprpaper", "hyprsunset", "hyprtoolkit", "xdph" };
    for (other_tools) |tool| {
        if (std.mem.startsWith(u8, base, tool)) return false;
        var seg_buf: [32]u8 = undefined;
        const seg = std.fmt.bufPrint(&seg_buf, "/{s}/", .{tool}) catch unreachable;
        if (std.mem.indexOf(u8, path, seg) != null) return false;
    }
    return true;
}

fn shebangChecker(content: []const u8) ?Checker {
    if (!std.mem.startsWith(u8, content, "#!")) return null;
    const line = std.mem.trim(u8, std.mem.sliceTo(content[2..], '\n'), " \t\r");
    var tok = std.mem.tokenizeAny(u8, line, " \t");
    const first = tok.next() orelse return null;
    const prog = std.fs.path.basename(first);
    const target = if (std.mem.eql(u8, prog, "env")) blk: {
        // Skip optional flags like `env -S`.
        while (tok.next()) |arg| {
            if (arg.len > 0 and arg[0] != '-') break :blk std.fs.path.basename(arg);
        }
        return null;
    } else prog;
    if (std.mem.eql(u8, target, "bash")) return .bash;
    if (std.mem.eql(u8, target, "sh") or std.mem.eql(u8, target, "dash")) return .sh;
    if (std.mem.eql(u8, target, "lua") or std.mem.startsWith(u8, target, "lua5")) return .lua;
    return null;
}

/// Validates `content` before it is written to `path`. Returns `null` when the
/// file is valid, no checker applies, or the external checker is unavailable.
pub fn checkPreSave(gpa: Allocator, io: Io, path: []const u8, content: []const u8, l: Lang) Allocator.Error!?Problem {
    const kind = detect(path, content) orelse return null;
    if (kind == .json or kind == .jsonc) return checkJson(gpa, content, l, kind);
    if (kind == .lua) return checkLua(gpa, content, l);
    return checkExternal(gpa, io, kind, path, content, l);
}

/// Hyprland's event socket, opened before a config is saved, so the reload
/// that this save triggers can be waited for. A fixed pause is not enough:
/// the reload takes 30–60 ms, more on a busy system, and reading the errors
/// too early shows the state from before saving.
pub const HyprWatch = struct {
    fd: std.c.fd_t,

    /// How long to wait for the reload. If Hyprland does not load the saved
    /// file at all (or autoreload is off), no reload comes and iro stays quiet.
    pub const timeout_ms: i64 = 500;

    /// `runtime_dir` and `signature` are `XDG_RUNTIME_DIR` and
    /// `HYPRLAND_INSTANCE_SIGNATURE`. `null`: no socket to listen on.
    pub fn open(runtime_dir: []const u8, signature: []const u8) ?HyprWatch {
        var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
        // One byte stays 0 as the terminator.
        _ = std.fmt.bufPrint(addr.path[0 .. addr.path.len - 1], "{s}/hypr/{s}/.socket2.sock", .{ runtime_dir, signature }) catch return null;
        const rc = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
        if (rc < 0) return null;
        if (std.c.connect(rc, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) {
            _ = std.c.close(rc);
            return null;
        }
        return .{ .fd = rc };
    }

    pub fn close(self: HyprWatch) void {
        _ = std.c.close(self.fd);
    }

    /// Waits up to `ms` for Hyprland's `configreloaded` event. Other events
    /// (windows, workspaces) are skipped.
    pub fn waitReload(self: HyprWatch, io: Io, ms: i64) bool {
        const end = Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(ms));
        var line: [32]u8 = undefined;
        var len: usize = 0;
        var buf: [4096]u8 = undefined;
        while (true) {
            const left = Io.Timestamp.now(io, .awake).durationTo(end).toMilliseconds();
            if (left <= 0) return false;
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, @intCast(@min(left, 1000))) catch return false;
            if (ready == 0) continue;
            const n = std.c.read(self.fd, &buf, buf.len);
            if (n <= 0) return false;
            for (buf[0..@intCast(n)]) |c| {
                if (c == '\n') {
                    if (std.mem.startsWith(u8, line[0..len], "configreloaded>>")) return true;
                    len = 0;
                } else if (len < line.len) {
                    line[len] = c;
                    len += 1;
                }
            }
        }
    }
};

/// Hyprland's current config errors (`hyprctl configerrors`), `null` if
/// `hyprctl` is unavailable or fails.
pub fn hyprErrors(gpa: Allocator, io: Io) ?[]u8 {
    const result = fileio.runHelper(
        gpa,
        io,
        &.{ "hyprctl", "configerrors" },
        .limited(64 * 1024),
        .limited(16 * 1024),
    ) catch return null;
    gpa.free(result.stderr);
    if (!(result.term == .exited and result.term.exited == 0)) {
        gpa.free(result.stdout);
        return null;
    }
    return result.stdout;
}

pub const HyprError = struct {
    line: []u8,
    /// Not there before saving, so most likely caused by this save.
    new: bool,
};

/// The error to show after saving: the first one that is new compared to
/// `before`, otherwise the first one that was already there.
pub fn pickHyprError(gpa: Allocator, before: []const u8, after: []const u8) Allocator.Error!?HyprError {
    var old: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, after, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.ascii.eqlIgnoreCase(line, "ok")) continue;
        if (!hasLine(before, line)) return .{ .line = try cleanSummary(gpa, line, ""), .new = true };
        if (old == null) old = line;
    }
    const line = old orelse return null;
    return .{ .line = try cleanSummary(gpa, line, ""), .new = false };
}

fn hasLine(text_: []const u8, wanted: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, text_, '\n');
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), wanted)) return true;
    }
    return false;
}

fn checkLua(gpa: Allocator, content: []const u8, l: Lang) Allocator.Error!?Problem {
    const raw = (try config.checkLuaSyntax(gpa, content)) orelse return null;
    defer gpa.free(raw);
    const formatted = try formatLuaError(gpa, raw, l);
    defer gpa.free(formatted);
    return .{ .tool = Checker.lua.toolName(), .detail = try cleanSummary(gpa, formatted, "") };
}

/// Turns Lua's `"@:<line>: <msg>"` into `"Line <line>: <msg>"` / `"Zeile <line>: <msg>"`.
fn formatLuaError(gpa: Allocator, raw: []const u8, l: Lang) Allocator.Error![]u8 {
    if (std.mem.startsWith(u8, raw, "@:")) {
        const rest = raw[2..];
        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
            const line = rest[0..colon];
            const msg = std.mem.trimStart(u8, rest[colon + 1 ..], " ");
            if (line.len > 0 and std.ascii.isDigit(line[0])) {
                return if (l == .en)
                    std.fmt.allocPrint(gpa, "Line {s}: {s}", .{ line, msg })
                else
                    std.fmt.allocPrint(gpa, "Zeile {s}: {s}", .{ line, msg });
            }
        }
    }
    return gpa.dupe(u8, raw);
}

fn checkJson(gpa: Allocator, content: []const u8, l: Lang, kind: Checker) Allocator.Error!?Problem {
    var body = content;
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) body = body[3..];
    var plain: ?[]u8 = null;
    defer if (plain) |b| gpa.free(b);
    if (kind == .jsonc) {
        var open_at: usize = 0;
        plain = stripJsonc(gpa, body, &open_at) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnclosedComment => return try jsonProblem(gpa, kind, body, open_at, l, "comment not closed", "Kommentar nicht geschlossen"),
        };
        body = plain.?;
        // An empty settings file (or one with only comments) is fine there.
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return null;
    }
    var scanner = std.json.Scanner.initCompleteInput(gpa, body);
    defer scanner.deinit();
    while (true) {
        const tok = scanner.next() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const pos = @min(scanner.cursor, body.len);
            return try jsonProblem(gpa, kind, body, pos, l, @errorName(err), @errorName(err));
        };
        if (tok == .end_of_document) return null;
    }
}

fn jsonProblem(gpa: Allocator, kind: Checker, body: []const u8, pos: usize, l: Lang, why_en: []const u8, why_de: []const u8) Allocator.Error!Problem {
    const line = 1 + std.mem.count(u8, body[0..pos], "\n");
    const msg = if (l == .en)
        try std.fmt.allocPrint(gpa, "Line {d}: syntax error ({s})", .{ line, why_en })
    else
        try std.fmt.allocPrint(gpa, "Zeile {d}: Syntaxfehler ({s})", .{ line, why_de });
    return .{ .tool = kind.toolName(), .detail = msg };
}

/// Files read as JSON with comments (`//`, `/* */`) and trailing commas:
/// VS Code and its forks, TypeScript, Zed, Waybar, fastfetch, dev containers.
fn isJsonc(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".jsonc")) return true;
    // Waybar's default config has no extension.
    if (std.mem.eql(u8, base, "config") and std.mem.indexOf(u8, path, "/waybar/") != null) return true;
    if (!std.mem.endsWith(u8, base, ".json")) return false;
    const names = [_][]const u8{ "tsconfig", "jsconfig", ".eslintrc", "devcontainer", ".devcontainer", "language-configuration" };
    for (names) |n| {
        if (std.mem.startsWith(u8, base, n)) return true;
    }
    const dirs = [_][]const u8{ "/.vscode/", "/Code/User/", "/Code - OSS/User/", "/VSCodium/User/", "/Cursor/User/", "/zed/", "/waybar/", "/fastfetch/" };
    for (dirs) |d| {
        if (std.mem.indexOf(u8, path, d) != null) return true;
    }
    return false;
}

/// Turns JSONC into plain JSON with the same layout: comments and trailing
/// commas become spaces, line breaks stay, so line numbers still match.
/// `open_at`: where a block comment starts that is never closed.
fn stripJsonc(gpa: Allocator, src: []const u8, open_at: *usize) error{ OutOfMemory, UnclosedComment }![]u8 {
    const out = try gpa.dupe(u8, src);
    errdefer gpa.free(out);
    // A comma that is trailing if the next real character closes the list.
    var comma: ?usize = null;
    var i: usize = 0;
    while (i < out.len) {
        const c = out[i];
        if (c == '"') {
            comma = null;
            i += 1;
            while (i < out.len and out[i] != '"') : (i += 1) {
                if (out[i] == '\\') i += 1;
            }
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, out, i + 2, "*/") orelse {
                open_at.* = i;
                return error.UnclosedComment;
            };
            for (out[i .. close + 2]) |*b| {
                if (b.* != '\n') b.* = ' ';
            }
            i = close + 2;
            continue;
        }
        switch (c) {
            ',' => comma = i,
            ']', '}' => {
                if (comma) |at| out[at] = ' ';
                comma = null;
            },
            ' ', '\t', '\r', '\n' => {},
            else => comma = null,
        }
        i += 1;
    }
    return out;
}

fn checkExternal(gpa: Allocator, io: Io, kind: Checker, path: []const u8, content: []const u8, l: Lang) Allocator.Error!?Problem {
    const cwd = Io.Dir.cwd();
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    var dir_buf: [128]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "/tmp/iro-check-{x}", .{std.mem.readInt(u64, &rnd, .little)}) catch return null;
    cwd.createDir(io, dir_path, fileio.private_dir) catch return null;
    defer cwd.deleteDir(io, dir_path) catch {};

    const raw_base = std.fs.path.basename(path);
    const safe_base = if (isSafeFileName(raw_base)) raw_base else "check.tmp";
    var file_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&file_buf, "{s}/{s}", .{ dir_path, safe_base }) catch return null;
    var f = cwd.createFile(io, tmp_path, .{ .exclusive = true, .permissions = fileio.private_file }) catch return null;
    // Registered before writing, so a failed write leaves no copy behind.
    defer cwd.deleteFile(io, tmp_path) catch {};
    {
        defer f.close(io);
        f.writeStreamingAll(io, content) catch return null;
    }

    const argv: []const []const u8 = switch (kind) {
        .fstab => &.{ "findmnt", "--verify", "--tab-file", tmp_path },
        .sudoers => &.{ "visudo", "-cf", tmp_path },
        .sshd => &.{ "sshd", "-t", "-f", tmp_path },
        .systemd => &.{ "systemd-analyze", "verify", "--recursive-errors=no", tmp_path },
        .bash => &.{ "bash", "-n", tmp_path },
        .sh => &.{ "sh", "-n", tmp_path },
        .json, .jsonc, .lua => unreachable,
    };

    // findmnt runs in the C locale so its findings can be told apart below.
    // The child gets only this variable; the program is still found via
    // iro's own PATH.
    var c_locale: std.process.Environ.Map = .init(gpa);
    defer c_locale.deinit();
    if (kind == .fstab) try c_locale.put("LC_ALL", "C");
    const env: ?*const std.process.Environ.Map = if (kind == .fstab) &c_locale else null;

    var result = runCheck(gpa, io, argv, env) orelse return null;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    // systemd before v250 (Ubuntu 22.04, Debian 11) does not know
    // `--recursive-errors` and rejects every unit. Ask again without it.
    if (kind == .systemd and !passed(result) and std.mem.indexOf(u8, result.stderr, "--recursive-errors") != null) {
        const retry = runCheck(gpa, io, &.{ "systemd-analyze", "verify", tmp_path }, null) orelse return null;
        gpa.free(result.stdout);
        gpa.free(result.stderr);
        result = retry;
    }

    if (passed(result)) return null;

    // `findmnt --verify` calls a mount point that does not exist yet an error,
    // but systemd creates missing mount point directories when mounting.
    // Everything else it reports as `[E]` counts; parse errors only appear
    // on stderr, next to the summary.
    if (kind == .fstab) {
        const picked = fstabError(result.stdout) orelse
            (fstabParseError(result.stderr) orelse return null);
        return .{ .tool = kind.toolName(), .detail = try cleanSummary(gpa, picked, dir_path) };
    }

    // Running `sshd -t` as a non-root user (e.g. under sudoedit) cannot read
    // `/etc/ssh/ssh_host_*_key`. Syntax errors are reported before host keys,
    // so if only host-key errors appear, the config itself is fine.
    if (kind == .sshd and onlySshdHostKeyError(result.stderr, result.stdout)) return null;

    const picked = pickErrorLine(kind, result.stderr, result.stdout);
    const detail = if (picked.len > 0)
        try cleanSummary(gpa, picked, dir_path)
    else
        try gpa.dupe(u8, if (l == .en) "check failed" else "Prüfung fehlgeschlagen");
    return .{ .tool = kind.toolName(), .detail = detail };
}

fn runCheck(gpa: Allocator, io: Io, argv: []const []const u8, env: ?*const std.process.Environ.Map) ?std.process.RunResult {
    return fileio.runBoundedEnv(gpa, io, argv, .limited(64 * 1024), .limited(64 * 1024), fileio.helper_timeout_ms, env) catch null;
}

fn passed(result: std.process.RunResult) bool {
    return result.term == .exited and result.term.exited == 0;
}

/// The first `[E]` finding of `findmnt --verify` (C locale), leaving out
/// missing mount points. Output comes in blocks: the mount point unindented,
/// its findings indented below. A relative "mount point" is never valid (it
/// is what a garbled line turns into), so its error always counts.
fn fstabError(stdout: []const u8) ?[]const u8 {
    var target: []const u8 = "";
    var it = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (raw[0] != ' ' and raw[0] != '\t') {
            target = line;
            continue;
        }
        if (!std.mem.startsWith(u8, line, "[E]")) continue;
        if (std.mem.startsWith(u8, target, "/") and
            std.mem.indexOf(u8, line, "unreachable on boot required target") != null) continue;
        return line;
    }
    return null;
}

/// A line from findmnt's stderr other than the summary
/// ("1 parse error, 0 errors, 0 warnings"), which starts with a number.
fn fstabParseError(stderr: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, stderr, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and !std.ascii.isDigit(line[0])) return line;
    }
    return null;
}

fn isSafeFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > 120) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c < 0x20 or c == '/' or c == 0x7f) return false;
    }
    return true;
}

fn onlySshdHostKeyError(stderr: []const u8, stdout: []const u8) bool {
    var saw_hostkey = false;
    for ([_][]const u8{ stderr, stdout }) |buf| {
        var it = std.mem.tokenizeScalar(u8, buf, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            if (std.mem.indexOf(u8, line, "no hostkeys available") != null or
                std.mem.indexOf(u8, line, "Could not load host key") != null or
                std.mem.indexOf(u8, line, "Unable to load host key") != null or
                std.mem.indexOf(u8, line, "Permission denied") != null)
            {
                saw_hostkey = true;
            } else {
                return false;
            }
        }
    }
    return saw_hostkey;
}

fn pickErrorLine(kind: Checker, stderr: []const u8, stdout: []const u8) []const u8 {
    if (kind == .sudoers) {
        // `visudo` may warn about `/etc/sudo.conf` before the real syntax line.
        for ([_][]const u8{ stderr, stdout }) |buf| {
            var it = std.mem.tokenizeScalar(u8, buf, '\n');
            while (it.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0) continue;
                if (std.mem.indexOf(u8, line, "/etc/sudo.conf") != null) continue;
                return line;
            }
        }
    }
    for ([_][]const u8{ stderr, stdout }) |buf| {
        var it = std.mem.tokenizeScalar(u8, buf, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len > 0) return line;
        }
    }
    return "";
}

/// Strips the temporary directory prefix and keeps the summary compact and safe
/// for the status line.
fn cleanSummary(gpa: Allocator, raw: []const u8, tmp_dir: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var prefix_buf: [140]u8 = undefined;
    const prefix = if (tmp_dir.len > 0)
        std.fmt.bufPrint(&prefix_buf, "{s}/", .{tmp_dir}) catch ""
    else
        "";
    var i: usize = 0;
    while (i < raw.len and out.items.len < 120) {
        if (prefix.len > 0 and std.mem.startsWith(u8, raw[i..], prefix)) {
            i += prefix.len;
            continue;
        }
        const c = raw[i];
        i += 1;
        if (c == '\r' or c == '\n' or c == '\t') {
            try out.append(gpa, ' ');
        } else if (c >= 0x20 and c != 0x7f) {
            try out.append(gpa, c);
        }
    }
    while (out.items.len > 0 and !std.unicode.utf8ValidateSlice(out.items)) {
        out.items.len -= 1;
    }
    // The checker repeats lines of the file; they must not turn the prompt
    // around (reading direction) or hide anything.
    out.items.len = text.neutralize(out.items).len;
    return out.toOwnedSlice(gpa);
}

// ───────────── Tests ─────────────

const testing = std.testing;

test "detect matches known configs and respects shebangs" {
    try testing.expectEqual(@as(?Checker, .fstab), detect("/etc/fstab", ""));
    try testing.expectEqual(@as(?Checker, .sudoers), detect("/etc/sudoers", ""));
    try testing.expectEqual(@as(?Checker, .sudoers), detect("/etc/sudoers.d/wheel", ""));
    try testing.expectEqual(@as(?Checker, null), detect("/etc/sudoers.d/README", ""));
    try testing.expectEqual(@as(?Checker, .sshd), detect("/etc/ssh/sshd_config", ""));
    try testing.expectEqual(@as(?Checker, .sshd), detect("/etc/ssh/sshd_config.d/10-local.conf", ""));
    try testing.expectEqual(@as(?Checker, .systemd), detect("/etc/systemd/system/backup.service", ""));
    try testing.expectEqual(@as(?Checker, .systemd), detect("/home/u/.config/systemd/user/sync.timer", ""));
    try testing.expectEqual(@as(?Checker, .json), detect("/home/u/settings.json", ""));
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/settings.jsonc", ""));
    try testing.expectEqual(@as(?Checker, .lua), detect("/home/u/.config/hypr/hyprland.lua", ""));
    try testing.expectEqual(@as(?Checker, .lua), detect("/home/u/.config/iro/init.lua", ""));
    try testing.expectEqual(@as(?Checker, .lua), detect("/home/u/script", "#!/usr/bin/env lua\nprint(1)\n"));
    try testing.expectEqual(@as(?Checker, .lua), detect("/home/u/script", "#!/usr/bin/lua5.4\nprint(1)\n"));
    try testing.expectEqual(@as(?Checker, null), detect("/home/u/script", "#!/usr/bin/env luajit\nprint(1)\n"));
    try testing.expectEqual(@as(?Checker, .sh), detect("/home/u/run.sh", "echo hi\n"));
    try testing.expectEqual(@as(?Checker, .bash), detect("/home/u/run.sh", "#!/usr/bin/env bash\necho hi\n"));
    try testing.expectEqual(@as(?Checker, null), detect("/home/u/run.sh", "#!/usr/bin/env zsh\necho hi\n"));
    try testing.expectEqual(@as(?Checker, null), detect("/home/u/notes.txt", "hello\n"));
    try testing.expect(isHyprConfig("/home/u/.config/hypr/hyprland.conf"));
    try testing.expect(!isHyprConfig("/home/u/.config/kitty/kitty.conf"));
}

test "sudoedit copies are traced back to the original" {
    // Names as sudo 1.9 really creates them.
    try testing.expect(isSudoeditCopy("fstab", "fstab.hrXpcOpD"));
    try testing.expect(isSudoeditCopy("sshd_config", "sshd_config.zsJtpBm9"));
    try testing.expect(isSudoeditCopy("pacman.conf", "pacman2n5oOGbU.conf"));
    try testing.expect(isSudoeditCopy(".bashrc", "Ab3dEf7h.bashrc"));
    try testing.expect(!isSudoeditCopy("fstab", "fstab.bak"));
    try testing.expect(!isSudoeditCopy("hosts", "fstab.hrXpcOpD"));

    try testing.expectEqualStrings("/etc/fstab", originalFromCmdline("sudoedit\x00/etc/fstab\x00", "fstab.hrXpcOpD").?);
    try testing.expectEqualStrings(
        "/etc/sudoers.d/10-wheel",
        originalFromCmdline("sudo\x00-u\x00root\x00-e\x00/etc/hosts\x00/etc/sudoers.d/10-wheel\x00", "10-wheel.Qx81LmZp").?,
    );
    // Plain sudo running something else is not an edit.
    try testing.expect(originalFromCmdline("sudo\x00cat\x00/etc/fstab\x00", "fstab.hrXpcOpD") == null);
    try testing.expect(originalFromCmdline("bash\x00/etc/fstab\x00", "fstab.hrXpcOpD") == null);

    try testing.expectEqual(@as(?i32, 4711), parentFromStat("1234 (iro (a) b) S 4711 1234 1234 0"));

    // With the original path, the right checker applies.
    try testing.expectEqual(@as(?Checker, .sudoers), detect("/etc/sudoers.d/10-wheel", ""));
    try testing.expectEqual(@as(?Checker, .sudoers), detect("/etc/sudoers.tmp", ""));
}

test "checker output cannot reverse or hide text in the prompt" {
    const s = try cleanSummary(testing.allocator, "line 3: \u{202E}lin.exe\u{202C}\tbad", "");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("line 3: ?lin.exe? bad", s);
}

test "Hyprland check covers Lua configs and skips the other Hypr tools" {
    try testing.expect(isHyprConfig("/home/u/.config/hypr/hyprland.lua"));
    try testing.expect(isHyprConfig("/home/u/.config/hypr/custom/keybinds.lua"));
    try testing.expect(isHyprConfig("/home/u/.config/hypr/hyprland.conf"));
    try testing.expect(isHyprConfig("/home/u/.config/hypr/monitors.conf"));
    try testing.expect(!isHyprConfig("/home/u/.config/hypr/hyprlock.conf"));
    try testing.expect(!isHyprConfig("/home/u/.config/hypr/hypridle.conf"));
    try testing.expect(!isHyprConfig("/home/u/.config/hypr/hyprpaper.conf"));
    try testing.expect(!isHyprConfig("/home/u/.config/hypr/hyprlock/colors.conf"));
    try testing.expect(!isHyprConfig("/home/u/.config/nvim/init.lua"));
    try testing.expect(!isHyprConfig("/home/u/.config/hypr/README.md"));
}

test "JSON Config Guard catches syntax errors with line numbers" {
    const gpa = testing.allocator;
    try testing.expect((try checkPreSave(gpa, testing.io, "ok.json", "{\"a\": [1, 2]}\n", .en)) == null);

    const bad = (try checkPreSave(gpa, testing.io, "bad.json", "{\n  \"a\": 1,\n  \"b\": }\n", .en)).?;
    defer bad.deinit(gpa);
    try testing.expectEqualStrings("JSON", bad.tool);
    try testing.expect(std.mem.indexOf(u8, bad.detail, "Line 3") != null);
}

test "Lua Config Guard checks syntax without running code and preserves shebang line numbers" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Valid Lua passes, including code that would fail or have side effects if executed.
    try testing.expect((try checkPreSave(gpa, io, "init.lua", "os.execute('rm -rf /')\nlocal x = 1 + 2\n", .en)) == null);
    try testing.expect((try checkPreSave(gpa, io, "empty.lua", "", .en)) == null);
    try testing.expect((try checkPreSave(gpa, io, "tool", "#!/usr/bin/env lua\nlocal x = 42\nreturn x\n", .en)) == null);

    // Syntax error reports the exact line number in EN and DE.
    const bad_en = (try checkPreSave(gpa, io, "hyprland.lua", "local a = 1\nlocal b = 2\nif a then\n", .en)).?;
    defer bad_en.deinit(gpa);
    try testing.expectEqualStrings("Lua", bad_en.tool);
    try testing.expect(std.mem.startsWith(u8, bad_en.detail, "Line 4: "));

    const bad_de = (try checkPreSave(gpa, io, "tool", "#!/usr/bin/env lua\nlocal ok = true\nlocal bad =\n", .de)).?;
    defer bad_de.deinit(gpa);
    try testing.expectEqualStrings("Lua", bad_de.tool);
    try testing.expect(std.mem.startsWith(u8, bad_de.detail, "Zeile 4: "));

    // Bytecode is rejected (text-only mode).
    const bc = (try checkPreSave(gpa, io, "evil.lua", "\x1bLua\x54\x00", .en)).?;
    defer bc.deinit(gpa);
    try testing.expectEqualStrings("Lua", bc.tool);
}

test "shell Config Guard catches broken bash/sh syntax" {
    const gpa = testing.allocator;
    try testing.expect((try checkPreSave(gpa, testing.io, "ok.sh", "#!/bin/sh\nif true; then echo hi; fi\n", .de)) == null);

    const bad = (try checkPreSave(gpa, testing.io, "bad.sh", "#!/usr/bin/env bash\nif true; then echo hi\n", .de)).?;
    defer bad.deinit(gpa);
    try testing.expectEqualStrings("bash", bad.tool);
    try testing.expect(std.mem.indexOf(u8, bad.detail, "iro-check-") == null);
}

test "fstab and sshd Config Guard catches real errors and ignores non-root hostkey warnings" {
    const gpa = testing.allocator;
    const io = testing.io;

    // fstab: valid tmpfs passes, garbage fails.
    try testing.expect((try checkPreSave(gpa, io, "/etc/fstab", "tmpfs /tmp tmpfs defaults 0 0\n", .en)) == null);
    if (try checkPreSave(gpa, io, "/etc/fstab", "broken line here\n", .en)) |p| {
        defer p.deinit(gpa);
        try testing.expectEqualStrings("findmnt", p.tool);
    }

    // sshd: valid config must not fail just because host keys are root-only;
    // a bogus directive must be caught.
    try testing.expect((try checkPreSave(gpa, io, "/etc/ssh/sshd_config", "Port 22\n", .en)) == null);
    if (try checkPreSave(gpa, io, "/etc/ssh/sshd_config", "Port 22\nBogusOption yes\n", .en)) |p| {
        defer p.deinit(gpa);
        try testing.expectEqualStrings("sshd", p.tool);
        try testing.expect(std.mem.indexOf(u8, p.detail, "BogusOption") != null);
    }
}

test "JSONC files allow comments and trailing commas, plain JSON does not" {
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/proj/tsconfig.json", ""));
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/proj/tsconfig.build.json", ""));
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/proj/.vscode/launch.json", ""));
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/.config/Code/User/settings.json", ""));
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/.config/waybar/config", ""));
    try testing.expectEqual(@as(?Checker, .jsonc), detect("/home/u/.config/waybar/modules.json", ""));
    try testing.expectEqual(@as(?Checker, .json), detect("/home/u/proj/package.json", ""));
    try testing.expectEqual(@as(?Checker, null), detect("/home/u/.config/kitty/config", ""));

    const gpa = testing.allocator;
    const io = testing.io;
    const settings =
        \\// VS Code settings
        \\{
        \\  /* font */ "editor.fontSize": 14,
        \\  "url": "https://example.org/*not a comment*/",
        \\  "list": [1, 2, 3,],
        \\  "quote": "a \" // still a string",
        \\}
        \\
    ;
    try testing.expect((try checkPreSave(gpa, io, "/p/.vscode/settings.json", settings, .en)) == null);
    try testing.expect((try checkPreSave(gpa, io, "/p/tsconfig.json", "// only a comment\n", .en)) == null);

    // The same text as plain JSON is still an error.
    const strict = (try checkPreSave(gpa, io, "/p/package.json", settings, .en)).?;
    defer strict.deinit(gpa);
    try testing.expectEqualStrings("JSON", strict.tool);

    // Real mistakes are caught, with the right line despite the comments.
    const bad = (try checkPreSave(gpa, io, "/p/tsconfig.json", "{\n  /* a\n  b */\n  \"x\": 1\n  \"y\": 2\n}\n", .en)).?;
    defer bad.deinit(gpa);
    try testing.expectEqualStrings("JSONC", bad.tool);
    try testing.expect(std.mem.indexOf(u8, bad.detail, "Line 5") != null);

    const double = (try checkPreSave(gpa, io, "/p/tsconfig.json", "[1,,]\n", .en)).?;
    defer double.deinit(gpa);

    const open = (try checkPreSave(gpa, io, "/p/x.jsonc", "{\n\"a\": 1 /* oops\n}\n", .de)).?;
    defer open.deinit(gpa);
    try testing.expectEqualStrings("Zeile 2: Syntaxfehler (Kommentar nicht geschlossen)", open.detail);
}

test "fstab: a mount point that does not exist yet is no error, garbage is" {
    const missing =
        \\
        \\0 parse errors, 1 error, 0 warnings
        \\/mnt/backup
        \\   [E] unreachable on boot required target: No such file or directory
        \\
    ;
    try testing.expect(fstabError(missing) == null);
    const garbled =
        \\0 parse errors, 1 error, 3 warnings
        \\line
        \\   [E] unreachable on boot required target: No such file or directory
        \\   [W] unreachable source: broken: No such file or directory
        \\
    ;
    try testing.expectEqualStrings("[E] unreachable on boot required target: No such file or directory", fstabError(garbled).?);
    const other =
        \\/mnt/backup
        \\   [E] unreachable on boot required target: No such file or directory
        \\/data
        \\   [E] target specified more than once
        \\
    ;
    try testing.expectEqualStrings("[E] target specified more than once", fstabError(other).?);
    try testing.expect(fstabParseError("\n0 parse errors, 1 error, 0 warnings\n") == null);
    try testing.expectEqualStrings(
        "findmnt: fstab: parse error at line 1 -- ignored",
        fstabParseError("findmnt: fstab: parse error at line 1 -- ignored\n\n1 parse error, 0 errors, 0 warnings\n").?,
    );

    // With the real findmnt, if installed.
    const gpa = testing.allocator;
    try testing.expect((try checkPreSave(gpa, testing.io, "/etc/fstab", "tmpfs /mnt/iro-does-not-exist tmpfs defaults 0 0\n", .de)) == null);
    if (try checkPreSave(gpa, testing.io, "/etc/fstab", "/dev/sda1 /mnt\n", .de)) |p| {
        defer p.deinit(gpa);
        try testing.expect(std.mem.indexOf(u8, p.detail, "parse error at line 1") != null);
        try testing.expect(std.mem.indexOf(u8, p.detail, "iro-check-") == null);
    } else if (findmntInstalled()) return error.TestExpectedProblem;
}

fn findmntInstalled() bool {
    const r = fileio.runHelper(testing.allocator, testing.io, &.{ "findmnt", "--version" }, .limited(4096), .limited(4096)) catch return false;
    testing.allocator.free(r.stdout);
    testing.allocator.free(r.stderr);
    return true;
}

test "Hyprland: wait for the reload event, also when it arrives in pieces" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "hypr/sig");
    var runtime_buf: [64]u8 = undefined;
    const runtime = try std.fmt.bufPrint(&runtime_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    // A stand-in for Hyprland's event socket.
    var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
    _ = try std.fmt.bufPrint(&addr.path, "{s}/hypr/sig/.socket2.sock", .{runtime});
    const server = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    try testing.expect(server >= 0);
    defer _ = std.c.close(server);
    try testing.expectEqual(@as(c_int, 0), std.c.bind(server, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)));
    try testing.expectEqual(@as(c_int, 0), std.c.listen(server, 4));

    try testing.expect(HyprWatch.open(runtime, "other-sig") == null);

    const watch = HyprWatch.open(runtime, "sig").?;
    defer watch.close();
    const peer = std.c.accept(server, null, null);
    try testing.expect(peer >= 0);
    defer _ = std.c.close(peer);

    // Other events only: no reload within the time limit.
    const noise = "activewindow>>kitty,iro\nworkspace>>2\n";
    _ = std.c.write(peer, noise, noise.len);
    try testing.expect(!watch.waitReload(io, 60));

    // The event split across two writes.
    _ = std.c.write(peer, "openwindow>>a,b,c,d\nconfigrel", 29);
    _ = std.c.write(peer, "oaded>>\n", 8);
    try testing.expect(watch.waitReload(io, 1000));
}

test "Hyprland: only errors new since saving hold up save and quit" {
    const gpa = testing.allocator;
    try testing.expect((try pickHyprError(gpa, "\n\n", "\n\n")) == null);
    try testing.expect((try pickHyprError(gpa, "", "ok\n")) == null);

    const before = "Config error in file custom/rules.lua at line 3: unknown rule\n";
    const kept = (try pickHyprError(gpa, before, before)).?;
    defer gpa.free(kept.line);
    try testing.expect(!kept.new);
    try testing.expectEqualStrings("Config error in file custom/rules.lua at line 3: unknown rule", kept.line);

    const after = before ++ "Config error in file custom/keybinds.lua at line 9: bad key\n";
    const fresh = (try pickHyprError(gpa, before, after)).?;
    defer gpa.free(fresh.line);
    try testing.expect(fresh.new);
    try testing.expectEqualStrings("Config error in file custom/keybinds.lua at line 9: bad key", fresh.line);
}
