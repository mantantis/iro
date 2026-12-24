// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! Line-wise POSIX Extended Regular Expressions backed by libc (`regcomp` /
//! `regexec`). Zero extra dependencies.
//!
//! Matches never span across lines. Backreferences `\1`..`\9` (plus `\0` for
//! the whole match and `\\` for a literal backslash) are expanded on
//! replacement.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");

/// Group 0 is the full match; 1..9 are parenthesised capture groups `\1`..`\9`.
pub const max_groups = 10;

pub const Group = struct {
    start: usize,
    end: usize,
};

pub const Match = struct {
    start: usize,
    end: usize,
    groups: [max_groups]?Group = @splat(null),
};

pub const CompileError = Allocator.Error || error{ InvalidPattern, PatternHasNewline };

// Opaque, over-sized and pointer-aligned storage for libc `regex_t`
// (64 bytes on glibc x86_64, 56 bytes on musl x86_64).
const RegexBuf = extern struct {
    raw: [16]usize = @splat(0),
};

// POSIX `regoff_t` is `int` on glibc (without `_REGEX_LARGE_OFFSETS`) and
// `ssize_t` on musl.
const RegOff = if (builtin.abi.isMusl()) isize else c_int;

const RegMatch = extern struct {
    rm_so: RegOff,
    rm_eo: RegOff,
};

const REG_EXTENDED: c_int = 1;
const REG_ICASE: c_int = 2;
const REG_NOTBOL: c_int = 1;
const LC_CTYPE: c_int = 0;

extern "c" fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
extern "c" fn regcomp(preg: *RegexBuf, pattern: [*:0]const u8, cflags: c_int) c_int;
extern "c" fn regexec(preg: *const RegexBuf, string: [*:0]const u8, nmatch: usize, pmatch: [*]RegMatch, eflags: c_int) c_int;
extern "c" fn regerror(errcode: c_int, preg: ?*const RegexBuf, errbuf: [*]u8, errbuf_size: usize) usize;
extern "c" fn regfree(preg: *RegexBuf) void;

var locale_ready: std.atomic.Value(bool) = .init(false);

fn ensureUtf8Locale() void {
    if (locale_ready.load(.acquire)) return;
    // Set only LC_CTYPE so `.` and `[...]` respect multi-byte UTF-8 characters
    // and REG_ICASE folds non-ASCII letters, while LC_NUMERIC stays "C".
    if (setlocale(LC_CTYPE, "C.UTF-8") == null) {
        _ = setlocale(LC_CTYPE, "");
    }
    locale_ready.store(true, .release);
}

/// Same smart-case rule as literal search: any ASCII uppercase letter in the
/// pattern makes matching case-sensitive.
pub fn isCaseSensitive(pattern: []const u8) bool {
    for (pattern) |b| {
        if (std.ascii.isUpper(b)) return true;
    }
    return false;
}

fn snapDown(line: []const u8, idx: usize) usize {
    var i = @min(idx, line.len);
    while (i > 0 and i < line.len and (line[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

fn snapUp(line: []const u8, idx: usize) usize {
    var i = @min(idx, line.len);
    while (i < line.len and (line[i] & 0xC0) == 0x80) i += 1;
    return i;
}

pub const Regex = struct {
    buf: RegexBuf,

    /// Compiles a POSIX Extended Regular Expression. When `err_buf` is given
    /// and compilation fails, libc's error description is written into it and
    /// its byte length stored in `err_len`.
    pub fn compile(
        gpa: Allocator,
        pattern: []const u8,
        case_sensitive: bool,
        err_buf: ?[]u8,
        err_len: ?*usize,
    ) CompileError!Regex {
        if (err_len) |l| l.* = 0;
        if (pattern.len == 0) return error.InvalidPattern;
        if (std.mem.indexOfAny(u8, pattern, "\r\n\x00") != null) return error.PatternHasNewline;

        ensureUtf8Locale();
        const pat_z = try gpa.dupeSentinel(u8, pattern, 0);
        defer gpa.free(pat_z);

        var re: Regex = .{ .buf = .{} };
        var cflags: c_int = REG_EXTENDED;
        if (!case_sensitive) cflags |= REG_ICASE;

        const rc = regcomp(&re.buf, pat_z.ptr, cflags);
        if (rc != 0) {
            if (err_buf) |eb| {
                if (eb.len > 0) {
                    _ = regerror(rc, &re.buf, eb.ptr, eb.len);
                    eb[eb.len - 1] = 0;
                    if (err_len) |l| l.* = std.mem.sliceTo(eb, 0).len;
                }
            }
            return error.InvalidPattern;
        }
        return re;
    }

    pub fn compileSmart(gpa: Allocator, pattern: []const u8, err_buf: ?[]u8, err_len: ?*usize) CompileError!Regex {
        return compile(gpa, pattern, isCaseSensitive(pattern), err_buf, err_len);
    }

    pub fn deinit(self: *Regex) void {
        regfree(&self.buf);
    }

    /// Runs `regexec` starting at `offset` inside a NUL-terminated line of
    /// length `line_len`.
    fn execAt(self: *const Regex, line: []const u8, line_z: [*:0]const u8, offset: usize) ?Match {
        if (offset > line.len) return null;
        var raw: [max_groups]RegMatch = undefined;
        const eflags: c_int = if (offset > 0) REG_NOTBOL else 0;
        if (regexec(&self.buf, line_z + offset, max_groups, &raw, eflags) != 0) return null;
        if (raw[0].rm_so < 0 or raw[0].rm_eo < raw[0].rm_so) return null;

        const s0 = snapDown(line, offset + @as(usize, @intCast(raw[0].rm_so)));
        const e0 = snapUp(line, offset + @as(usize, @intCast(raw[0].rm_eo)));
        var m: Match = .{ .start = s0, .end = e0 };
        for (raw, 0..) |rm, idx| {
            if (rm.rm_so >= 0 and rm.rm_eo >= rm.rm_so) {
                const gs = snapDown(line, offset + @as(usize, @intCast(rm.rm_so)));
                const ge = snapUp(line, offset + @as(usize, @intCast(rm.rm_eo)));
                if (gs <= ge and ge <= line.len) m.groups[idx] = .{ .start = gs, .end = ge };
            }
        }
        return m;
    }

    const LineZ = struct {
        slice: []const u8,
        ptr: [*:0]const u8,
        owned: ?[:0]u8 = null,

        fn init(gpa: Allocator, line: []const u8, stack: *[4096]u8) ?LineZ {
            // Stop at any embedded NUL so `regexec` never reads past `slice`.
            const eff_len = std.mem.indexOfScalar(u8, line, 0) orelse line.len;
            const eff = line[0..eff_len];
            if (eff_len < stack.len) {
                @memcpy(stack[0..eff_len], eff);
                stack[eff_len] = 0;
                return .{ .slice = eff, .ptr = @ptrCast(stack) };
            }
            const owned = gpa.dupeSentinel(u8, eff, 0) catch return null;
            return .{ .slice = eff, .ptr = owned.ptr, .owned = owned };
        }

        fn deinit(self: *LineZ, gpa: Allocator) void {
            if (self.owned) |o| gpa.free(o);
        }
    };

    /// Next byte offset after `m` so repeated scans always make progress, even
    /// on zero-length matches (`^`, `$`, `a*`).
    fn nextOffset(line: []const u8, m: Match) ?usize {
        if (m.end > m.start) return m.end;
        if (m.end >= line.len) return null;
        return text.nextBoundary(line, m.end);
    }

    /// First match on `line` whose start is `>= min_col`.
    pub fn findFirstFrom(self: *const Regex, gpa: Allocator, line: []const u8, min_col: usize) ?Match {
        var stack: [4096]u8 = undefined;
        var lz = LineZ.init(gpa, line, &stack) orelse return null;
        defer lz.deinit(gpa);
        if (min_col > lz.slice.len) return null;
        return self.execAt(lz.slice, lz.ptr, min_col);
    }

    /// First match on `line` whose start is `< max_col`.
    pub fn findFirstBefore(self: *const Regex, gpa: Allocator, line: []const u8, max_col: usize) ?Match {
        if (max_col == 0) return null;
        var stack: [4096]u8 = undefined;
        var lz = LineZ.init(gpa, line, &stack) orelse return null;
        defer lz.deinit(gpa);
        const m = self.execAt(lz.slice, lz.ptr, 0) orelse return null;
        return if (m.start < max_col) m else null;
    }

    /// Last match on `line` whose start is `< max_col`.
    pub fn findLastBefore(self: *const Regex, gpa: Allocator, line: []const u8, max_col: usize) ?Match {
        if (max_col == 0) return null;
        var stack: [4096]u8 = undefined;
        var lz = LineZ.init(gpa, line, &stack) orelse return null;
        defer lz.deinit(gpa);
        var best: ?Match = null;
        var off: usize = 0;
        while (self.execAt(lz.slice, lz.ptr, off)) |m| {
            if (m.start >= max_col) break;
            best = m;
            off = nextOffset(lz.slice, m) orelse break;
            if (off >= max_col) break;
        }
        return best;
    }

    /// Last match on `line` whose start is `>= min_col`.
    pub fn findLastFrom(self: *const Regex, gpa: Allocator, line: []const u8, min_col: usize) ?Match {
        var stack: [4096]u8 = undefined;
        var lz = LineZ.init(gpa, line, &stack) orelse return null;
        defer lz.deinit(gpa);
        if (min_col > lz.slice.len) return null;
        var best: ?Match = null;
        var off: usize = min_col;
        while (self.execAt(lz.slice, lz.ptr, off)) |m| {
            best = m;
            off = nextOffset(lz.slice, m) orelse break;
        }
        return best;
    }

    /// Marks every matched byte in `hits` (must have `hits.len == line.len`).
    /// Returns whether at least one non-empty span was marked.
    pub fn markLine(self: *const Regex, gpa: Allocator, line: []const u8, hits: []bool) bool {
        var stack: [4096]u8 = undefined;
        var lz = LineZ.init(gpa, line, &stack) orelse return false;
        defer lz.deinit(gpa);
        var any = false;
        var off: usize = 0;
        while (self.execAt(lz.slice, lz.ptr, off)) |m| {
            if (m.end > m.start) {
                @memset(hits[m.start..m.end], true);
                any = true;
            }
            off = nextOffset(lz.slice, m) orelse break;
        }
        return any;
    }
};

/// Expands a replacement template using the capture groups of `m` on `line`.
/// `\1`..`\9` expand to capture groups (empty when unmatched), `\0` expands to
/// the full match, and `\\` yields a literal backslash. Other `\x` sequences
/// are kept verbatim.
pub fn expandReplacement(gpa: Allocator, line: []const u8, m: Match, template: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '\\' and i + 1 < template.len) {
            const next = template[i + 1];
            if (next == '\\') {
                try out.append(gpa, '\\');
                i += 2;
                continue;
            }
            if (next >= '0' and next <= '9') {
                const idx: usize = next - '0';
                if (m.groups[idx]) |g| {
                    try out.appendSlice(gpa, line[g.start..g.end]);
                }
                i += 2;
                continue;
            }
        }
        try out.append(gpa, template[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

// ───────────────────────────── Tests ─────────────────────────────

const testing = std.testing;

test "compile validates syntax and reports errors" {
    var err_buf: [128]u8 = undefined;
    var err_len: usize = 0;
    try testing.expectError(error.InvalidPattern, Regex.compileSmart(testing.allocator, "", &err_buf, &err_len));
    try testing.expectError(error.InvalidPattern, Regex.compileSmart(testing.allocator, "[unclosed", &err_buf, &err_len));
    try testing.expect(err_len > 0);
    try testing.expectError(error.InvalidPattern, Regex.compileSmart(testing.allocator, "(unclosed", &err_buf, &err_len));
    try testing.expectError(error.PatternHasNewline, Regex.compileSmart(testing.allocator, "a\nb", &err_buf, &err_len));
}

test "smart case, UTF-8 characters and anchors" {
    var re = try Regex.compileSmart(testing.allocator, "gr.ße", null, null);
    defer re.deinit();
    const m = re.findFirstFrom(testing.allocator, "die Größe hier", 0).?;
    try testing.expectEqualStrings("Größe", "die Größe hier"[m.start..m.end]);

    // Uppercase in pattern enables case sensitivity.
    var exact = try Regex.compileSmart(testing.allocator, "Alpha", null, null);
    defer exact.deinit();
    try testing.expect(exact.findFirstFrom(testing.allocator, "alpha", 0) == null);
    try testing.expect(exact.findFirstFrom(testing.allocator, "Alpha", 0) != null);

    // `^` only matches at column 0, not when searching from later in the line.
    var bol = try Regex.compileSmart(testing.allocator, "^foo", null, null);
    defer bol.deinit();
    try testing.expect(bol.findFirstFrom(testing.allocator, "foo foo", 0) != null);
    try testing.expect(bol.findFirstFrom(testing.allocator, "foo foo", 4) == null);
}

test "capture groups and backreference expansion" {
    var re = try Regex.compileSmart(testing.allocator, "([a-z]+)_([0-9]+)", null, null);
    defer re.deinit();
    const line = "id=foo_42 end";
    const m = re.findFirstFrom(testing.allocator, line, 0).?;
    try testing.expectEqualStrings("foo_42", line[m.start..m.end]);

    const swapped = try expandReplacement(testing.allocator, line, m, "\\2-\\1 [\\0] \\\\1 \\5 \\x\\");
    defer testing.allocator.free(swapped);
    try testing.expectEqualStrings("42-foo [foo_42] \\1  \\x\\", swapped);
}

test "findLastBefore, zero-length matches and long lines" {
    var re = try Regex.compileSmart(testing.allocator, "[0-9]+", null, null);
    defer re.deinit();
    const line = "a 11 b 22 c 33";
    const m1 = re.findLastBefore(testing.allocator, line, line.len).?;
    try testing.expectEqualStrings("33", line[m1.start..m1.end]);
    const m2 = re.findLastBefore(testing.allocator, line, m1.start).?;
    try testing.expectEqualStrings("22", line[m2.start..m2.end]);
    const m3 = re.findLastBefore(testing.allocator, line, 3);
    try testing.expectEqualStrings("11", line[m3.?.start..m3.?.end]);

    // Zero-length pattern terminates cleanly in markLine and findLastFrom.
    var empty_re = try Regex.compileSmart(testing.allocator, "a*", null, null);
    defer empty_re.deinit();
    var hits: [4]bool = @splat(false);
    _ = empty_re.markLine(testing.allocator, "baba", &hits);
    try testing.expect(!hits[0] and hits[1] and !hits[2] and hits[3]);
    try testing.expect(empty_re.findLastFrom(testing.allocator, "baba", 0) != null);

    // Line longer than the 4 KiB stack buffer uses the heap path cleanly.
    const big = try testing.allocator.alloc(u8, 5000);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    @memcpy(big[4990..4995], "98765");
    const bm = re.findFirstFrom(testing.allocator, big, 0).?;
    try testing.expectEqual(@as(usize, 4990), bm.start);
    try testing.expectEqual(@as(usize, 4995), bm.end);
}
