// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! Per-file cursor position memory (`~/.local/state/iro/positions`).
//!
//! Remembers the last 1-based line and character column for recently edited
//! files so reopening a file lands right where you left off. Ephemeral paths
//! (such as `sudoedit` copies in `/var/tmp` and git commit templates) are
//! skipped, and `(1, 1)` entries are dropped to keep the log compact.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_entries = 200;

pub const Pos = struct {
    /// 1-based line number.
    line: usize,
    /// 1-based UTF-8 character column.
    col: usize,
};

pub const Entry = struct {
    path: []u8,
    line: usize,
    col: usize,
};

pub const PosLog = struct {
    /// Most recently updated entries first.
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *PosLog, gpa: Allocator) void {
        for (self.entries.items) |e| gpa.free(e.path);
        self.entries.deinit(gpa);
        self.* = .{};
    }

    /// Files that should always open at line 1 instead of recalling a previous
    /// cursor position: ephemeral sudoedit copies and git message templates.
    pub fn shouldSkip(path: []const u8) bool {
        if (path.len == 0 or path[0] != '/') return true;
        if (std.mem.indexOfAny(u8, path, "\n\r") != null) return true;
        if (std.mem.startsWith(u8, path, "/var/tmp/")) return true;
        const base = std.fs.path.basename(path);
        const skip_names = [_][]const u8{
            "COMMIT_EDITMSG",
            "MERGE_MSG",
            "SQUASH_MSG",
            "TAG_EDITMSG",
            "git-rebase-todo",
            "ADD_EDIT.patch",
            "EDIT_DESCRIPTION",
        };
        for (skip_names) |name| {
            if (std.mem.eql(u8, base, name)) return true;
        }
        return false;
    }

    /// Returns the remembered 1-based `(line, col)` for `path`, if any.
    pub fn lookup(self: *const PosLog, path: []const u8) ?Pos {
        if (shouldSkip(path)) return null;
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.path, path)) return .{ .line = e.line, .col = e.col };
        }
        return null;
    }

    /// Updates the remembered position for `path`. Returns `true` when the log
    /// actually changed and should be persisted to disk.
    pub fn record(self: *PosLog, gpa: Allocator, path: []const u8, line: usize, col: usize) Allocator.Error!bool {
        if (shouldSkip(path)) return false;

        // Cursor at the very beginning needs no entry; remove any stale one.
        if (line <= 1 and col <= 1) {
            for (self.entries.items, 0..) |e, i| {
                if (std.mem.eql(u8, e.path, path)) {
                    const removed = self.entries.orderedRemove(i);
                    gpa.free(removed.path);
                    return true;
                }
            }
            return false;
        }

        const safe_line = @max(line, 1);
        const safe_col = @max(col, 1);

        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, path)) {
                if (i == 0 and e.line == safe_line and e.col == safe_col) return false;
                var kept = self.entries.orderedRemove(i);
                kept.line = safe_line;
                kept.col = safe_col;
                self.entries.insert(gpa, 0, kept) catch |err| {
                    gpa.free(kept.path);
                    return err;
                };
                return true;
            }
        }

        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        try self.entries.insert(gpa, 0, .{ .path = owned, .line = safe_line, .col = safe_col });
        while (self.entries.items.len > max_entries) {
            const old = self.entries.pop().?;
            gpa.free(old.path);
        }
        return true;
    }

    /// Parses a saved `positions` file (`<line> <col> <path>` per line).
    /// Malformed or duplicate lines are skipped silently.
    pub fn parse(self: *PosLog, gpa: Allocator, raw: []const u8) void {
        var lines = std.mem.tokenizeScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            if (self.entries.items.len >= max_entries) break;
            const line_s = std.mem.trimEnd(u8, raw_line, "\r");
            const sp1 = std.mem.indexOfScalar(u8, line_s, ' ') orelse continue;
            const rest = line_s[sp1 + 1 ..];
            const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
            const ln = std.fmt.parseInt(usize, line_s[0..sp1], 10) catch continue;
            const col = std.fmt.parseInt(usize, rest[0..sp2], 10) catch continue;
            const path = rest[sp2 + 1 ..];
            if (ln == 0 or col == 0 or (ln == 1 and col == 1)) continue;
            if (shouldSkip(path) or !std.unicode.utf8ValidateSlice(path)) continue;
            if (self.lookup(path) != null) continue;
            const owned = gpa.dupe(u8, path) catch return;
            self.entries.append(gpa, .{ .path = owned, .line = ln, .col = col }) catch {
                gpa.free(owned);
                return;
            };
        }
    }

    /// Serializes the log to `<line> <col> <path>\n` lines.
    pub fn format(self: *const PosLog, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (self.entries.items) |e| {
            try out.print(gpa, "{d} {d} {s}\n", .{ e.line, e.col, e.path });
        }
        return out.toOwnedSlice(gpa);
    }
};

/// 1-based UTF-8 character column for byte offset `byte_col` within `line`.
pub fn charCol1(line: []const u8, byte_col: usize) usize {
    const end = @min(byte_col, line.len);
    return 1 + (std.unicode.utf8CountCodepoints(line[0..end]) catch end);
}

// ───────────── Tests ─────────────

const testing = std.testing;

test "record, lookup, format and parse roundtrip including paths with spaces" {
    const gpa = testing.allocator;
    var log: PosLog = .{};
    defer log.deinit(gpa);

    try testing.expect(try log.record(gpa, "/home/u/my notes/hello world.md", 12, 5));
    try testing.expect(try log.record(gpa, "/etc/fstab", 4, 1));
    // Recording the exact same top entry is a no-op.
    try testing.expect(!try log.record(gpa, "/etc/fstab", 4, 1));

    const got = log.lookup("/home/u/my notes/hello world.md").?;
    try testing.expectEqual(@as(usize, 12), got.line);
    try testing.expectEqual(@as(usize, 5), got.col);

    const serialized = try log.format(gpa);
    defer gpa.free(serialized);

    var reloaded: PosLog = .{};
    defer reloaded.deinit(gpa);
    reloaded.parse(gpa, serialized);
    try testing.expectEqual(@as(usize, 2), reloaded.entries.items.len);
    try testing.expectEqualStrings("/etc/fstab", reloaded.entries.items[0].path);
    const got2 = reloaded.lookup("/home/u/my notes/hello world.md").?;
    try testing.expectEqual(@as(usize, 12), got2.line);
    try testing.expectEqual(@as(usize, 5), got2.col);
}

test "line 1 col 1 removes stale entry and skips ephemeral files" {
    const gpa = testing.allocator;
    var log: PosLog = .{};
    defer log.deinit(gpa);

    try testing.expect(try log.record(gpa, "/home/u/a.zig", 40, 3));
    try testing.expect(log.lookup("/home/u/a.zig") != null);
    try testing.expect(try log.record(gpa, "/home/u/a.zig", 1, 1));
    try testing.expect(log.lookup("/home/u/a.zig") == null);
    try testing.expect(!try log.record(gpa, "/home/u/a.zig", 1, 1));

    // Ephemeral files are never stored.
    try testing.expect(!try log.record(gpa, "/var/tmp/fstab.hrXpcOpD", 5, 2));
    try testing.expect(!try log.record(gpa, "/home/u/repo/.git/COMMIT_EDITMSG", 3, 1));
    try testing.expect(!try log.record(gpa, "/home/u/repo/.git/rebase-merge/git-rebase-todo", 2, 1));
    try testing.expect(!try log.record(gpa, "relative/path.txt", 9, 1));
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);
}

test "parse ignores malformed lines and enforces max_entries" {
    const gpa = testing.allocator;
    var log: PosLog = .{};
    defer log.deinit(gpa);

    const messy =
        \\not a number
        \\0 1 /bad/zero
        \\1 1 /at/origin
        \\10 2 relative/no-slash
        \\15 4 /home/u/good.zig
        \\20 9 /home/u/good.zig
        \\
    ;
    log.parse(gpa, messy);
    try testing.expectEqual(@as(usize, 1), log.entries.items.len);
    const p = log.lookup("/home/u/good.zig").?;
    try testing.expectEqual(@as(usize, 15), p.line);
    try testing.expectEqual(@as(usize, 4), p.col);

    // LRU cap stays bounded at max_entries.
    var buf: [64]u8 = undefined;
    for (0..max_entries + 25) |i| {
        const path = try std.fmt.bufPrint(&buf, "/home/u/file-{d}.zig", .{i});
        _ = try log.record(gpa, path, i + 2, 1);
    }
    try testing.expectEqual(@as(usize, max_entries), log.entries.items.len);
    try testing.expect(log.lookup("/home/u/file-0.zig") == null);
    try testing.expect(log.lookup("/home/u/file-224.zig") != null);
}

test "charCol1 counts UTF-8 codepoints" {
    try testing.expectEqual(@as(usize, 1), charCol1("Größe", 0));
    // "Grö" = 4 bytes, 3 codepoints -> column 4.
    try testing.expectEqual(@as(usize, 4), charCol1("Größe", 4));
}
