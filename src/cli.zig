// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! Start positions on the command line.
//!
//! Two common ways to ask an editor for a line:
//! * `iro +42 file` or `iro +42,7 file`, as nano and vim take it. Tools such
//!   as `less` (key `v`) call `$EDITOR +LINE file`.
//! * `iro file:42` or `iro file:42:7`, the way compilers, linters and `rg`
//!   print locations. A trailing colon (`file:42:7:`) is accepted, so a
//!   location copied out of an error message works as is.
//!
//! Line and column are 1-based; the column counts characters. This module only
//! reads the text. Whether `file:42` means a position or a file that really is
//! called `file:42` is decided by the caller, who can look at the disk.

const std = @import("std");
const text = @import("text.zig");

/// A position asked for on the command line, both values 1-based.
pub const Target = struct {
    line: usize,
    col: usize = 1,
};

/// A path with a position suffix, split apart.
pub const Located = struct {
    path: []const u8,
    target: Target,
};

/// Reads `+LINE` or `+LINE,COLUMN`. Anything else, including a bare `+`, is
/// not a position and gives `null`, so such an argument stays a file name.
pub fn parsePlus(arg: []const u8) ?Target {
    if (arg.len < 2 or arg[0] != '+') return null;
    const rest = arg[1..];
    if (std.mem.indexOfScalar(u8, rest, ',')) |comma| {
        const line = number(rest[0..comma]) orelse return null;
        const col = number(rest[comma + 1 ..]) orelse return null;
        return .{ .line = line, .col = col };
    }
    return .{ .line = number(rest) orelse return null };
}

/// Splits `path:LINE` or `path:LINE:COLUMN` (with an optional trailing colon)
/// into the path and the position. `null` if there is no such suffix or
/// nothing would be left of the path.
pub fn splitLocation(arg: []const u8) ?Located {
    var s = arg;
    if (s.len > 0 and s[s.len - 1] == ':') s = s[0 .. s.len - 1];
    const last_colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return null;
    const last = number(s[last_colon + 1 ..]) orelse return null;
    const head = s[0..last_colon];
    if (std.mem.lastIndexOfScalar(u8, head, ':')) |prev_colon| {
        if (number(head[prev_colon + 1 ..])) |line| {
            const path = head[0..prev_colon];
            if (path.len == 0) return null;
            return .{ .path = path, .target = .{ .line = line, .col = last } };
        }
    }
    if (head.len == 0) return null;
    return .{ .path = head, .target = .{ .line = last } };
}

/// Byte offset in `line` for the 1-based character column `col`. Columns past
/// the end land at the end of the line.
pub fn byteCol(line: []const u8, col: usize) usize {
    var pos: usize = 0;
    var left = col -| 1;
    while (left > 0 and pos < line.len) : (left -= 1) pos = text.nextBoundary(line, pos);
    return pos;
}

/// Digits only, no sign, no spaces. Values too large to fit saturate, since
/// the editor clamps them to the end of the file anyway. 0 counts as 1.
fn number(s: []const u8) ?usize {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(usize, s, 10) catch std.math.maxInt(usize);
    return @max(n, 1);
}

const testing = std.testing;

test "plus form: line, line and column" {
    try testing.expectEqual(Target{ .line = 42 }, parsePlus("+42").?);
    try testing.expectEqual(Target{ .line = 42, .col = 7 }, parsePlus("+42,7").?);
    try testing.expectEqual(Target{ .line = 1 }, parsePlus("+0").?);
    try testing.expectEqual(Target{ .line = std.math.maxInt(usize) }, parsePlus("+99999999999999999999999").?);
}

test "plus form: everything else stays a file name" {
    try testing.expect(parsePlus("+") == null);
    try testing.expect(parsePlus("42") == null);
    try testing.expect(parsePlus("+abc") == null);
    try testing.expect(parsePlus("+4x") == null);
    try testing.expect(parsePlus("+-3") == null);
    try testing.expect(parsePlus("+42,") == null);
    try testing.expect(parsePlus("+,7") == null);
    try testing.expect(parsePlus("+1,2,3") == null);
    try testing.expect(parsePlus("+ 4") == null);
}

test "location suffix: line, line and column, trailing colon" {
    const a = splitLocation("src/main.zig:42").?;
    try testing.expectEqualStrings("src/main.zig", a.path);
    try testing.expectEqual(Target{ .line = 42 }, a.target);

    const b = splitLocation("src/main.zig:42:7").?;
    try testing.expectEqualStrings("src/main.zig", b.path);
    try testing.expectEqual(Target{ .line = 42, .col = 7 }, b.target);

    const c = splitLocation("src/main.zig:42:7:").?;
    try testing.expectEqualStrings("src/main.zig", c.path);
    try testing.expectEqual(Target{ .line = 42, .col = 7 }, c.target);

    const d = splitLocation("a:b:3").?;
    try testing.expectEqualStrings("a:b", d.path);
    try testing.expectEqual(Target{ .line = 3 }, d.target);

    const e = splitLocation("ünïcödé.txt:5").?;
    try testing.expectEqualStrings("ünïcödé.txt", e.path);
}

test "location suffix: no position" {
    try testing.expect(splitLocation("plain.txt") == null);
    try testing.expect(splitLocation("note:todo") == null);
    try testing.expect(splitLocation("file:") == null);
    try testing.expect(splitLocation(":42") == null);
    try testing.expect(splitLocation(":42:7") == null);
    try testing.expect(splitLocation("file:4x") == null);
}

test "character column to byte offset" {
    try testing.expectEqual(@as(usize, 0), byteCol("hello", 1));
    try testing.expectEqual(@as(usize, 0), byteCol("hello", 0));
    try testing.expectEqual(@as(usize, 4), byteCol("hello", 5));
    try testing.expectEqual(@as(usize, 5), byteCol("hello", 99));
    // "ä" is two bytes: column 3 starts after "aä".
    try testing.expectEqual(@as(usize, 3), byteCol("aäb", 3));
    try testing.expectEqual(@as(usize, 0), byteCol("", 7));
}
