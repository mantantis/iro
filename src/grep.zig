// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! Search across file contents (Alt+F).
//!
//! A `Project` is a snapshot of what to search: the files below a folder plus
//! the unsaved text of open tabs. It is built once each time the search opens.
//! In a git repository git lists the files, so `.gitignore` applies; anywhere
//! else the file index does.
//!
//! A `Job` searches one project for one query with several workers. The UI
//! never waits for it: it collects matches with `poll` and drops the job as
//! soon as the query changes. Matches always arrive in the same order (file by
//! file, top to bottom) no matter which worker is faster, so the list only
//! ever grows at the end.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fileio = @import("fileio.zig");
const finder = @import("finder.zig");
const index = @import("index.zig");
const regex = @import("regex.zig");

/// Larger files are generated data or logs; they are skipped and counted.
pub const max_file_size = 16 * 1024 * 1024;
/// Shorter queries match nearly everything.
pub const min_query = 2;
/// With a regex, only this much of a line is searched. Longer lines are
/// minified code, where libc's matcher would take seconds.
const max_regex_line = 64 * 1024;
const max_snippet = 240;

/// One matching line.
pub const Hit = struct {
    /// Relative to the root of the project.
    path: []const u8,
    /// Zero-based line, and the match in it as bytes.
    line: usize,
    col: usize,
    len: usize,
    /// The line for display, without indentation and shortened if necessary.
    snippet: []const u8,
    /// The match within `snippet`.
    snip_start: usize,
    snip_end: usize,
};

/// An open tab. It is searched even if git ignores the file, and with its
/// unsaved text if it has any.
pub const Tab = struct {
    path: []const u8,
    /// `null`: nothing unsaved, read it from disk.
    text: ?[]const u8 = null,
};

pub const Project = struct {
    alloc: Allocator,
    io: Io,
    /// Owns everything below. Written by the UI before the first job starts,
    /// then only by the one worker building the list.
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    git: bool,
    tabs: []const Tab,
    /// How many jobs plus the UI still use it. Only the UI thread counts.
    refs: usize = 1,
    cancel: std.atomic.Value(bool) = .init(false),

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    state: enum { idle, building, ready } = .idle,
    paths: []const []const u8 = &.{},
    /// The list is incomplete (out of memory or too many files).
    truncated: bool = false,

    /// `alloc` must be thread-safe. `tabs` is copied.
    pub fn create(alloc: Allocator, io: Io, root: []const u8, git: bool, tabs: []const Tab) Allocator.Error!*Project {
        const self = try alloc.create(Project);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .io = io, .arena = .init(alloc), .root = undefined, .git = git, .tabs = &.{} };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.root = try arena.dupe(u8, std.mem.trimEnd(u8, root, "/"));
        const own = try arena.alloc(Tab, tabs.len);
        for (own, tabs) |*o, t| o.* = .{
            .path = try arena.dupe(u8, t.path),
            .text = if (t.text) |x| try arena.dupe(u8, x) else null,
        };
        self.tabs = own;
        return self;
    }

    pub fn retain(self: *Project) *Project {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *Project) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        self.arena.deinit();
        self.alloc.destroy(self);
    }

    /// The first worker builds the file list, the others wait for it.
    fn ensure(self: *Project) void {
        self.mutex.lockUncancelable(self.io);
        while (self.state == .building) self.cond.waitUncancelable(self.io, &self.mutex);
        if (self.state == .ready) return self.mutex.unlock(self.io);
        self.state = .building;
        self.mutex.unlock(self.io);

        self.build() catch {
            self.truncated = true;
        };

        self.mutex.lockUncancelable(self.io);
        self.state = .ready;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn build(self: *Project) Allocator.Error!void {
        const arena = self.arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        if (!self.git or !try self.gitFiles(&list)) try self.walk(&list);
        for (self.tabs) |t| try list.append(arena, t.path);
        std.mem.sortUnstable([]const u8, list.items, {}, less);
        // Open tabs are listed twice, and during a merge conflict git names a
        // file once per version.
        var n: usize = 0;
        for (list.items) |p| {
            if (n > 0 and std.mem.eql(u8, list.items[n - 1], p)) continue;
            list.items[n] = p;
            n += 1;
        }
        self.paths = try arena.dupe([]const u8, list.items[0..n]);
    }

    /// Tracked files plus new ones that `.gitignore` does not cover. `false`:
    /// git is missing, too slow or refuses (foreign owner).
    fn gitFiles(self: *Project, list: *std.ArrayList([]const u8)) Allocator.Error!bool {
        const arena = self.arena.allocator();
        const result = fileio.runHelper(
            self.alloc,
            self.io,
            // `core.fsmonitor` could name a program for git to run, and this
            // repository may be a stranger's.
            &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", self.root, "ls-files", "-z", "--cached", "--others", "--exclude-standard" },
            .limited(64 * 1024 * 1024),
            .limited(64 * 1024),
        ) catch return false;
        defer self.alloc.free(result.stdout);
        defer self.alloc.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return false;
        const raw = try arena.dupe(u8, result.stdout);
        var it = std.mem.tokenizeScalar(u8, raw, 0);
        while (it.next()) |p| {
            if (inJunk(p) or !std.unicode.utf8ValidateSlice(p)) continue;
            try list.append(arena, p);
        }
        return true;
    }

    fn walk(self: *Project, list: *std.ArrayList([]const u8)) Allocator.Error!void {
        const arena = self.arena.allocator();
        const root = if (self.root.len == 0) "/" else self.root;
        const idx = index.Index.start(self.alloc, self.io, root, .{ .backing = self.alloc }, null) catch return error.OutOfMemory;
        defer idx.deinit();
        while (!idx.finished) {
            if (self.cancel.load(.acquire)) return;
            _ = idx.poll();
            if (!idx.finished) self.io.sleep(.fromMilliseconds(4), .awake) catch return;
        }
        if (idx.truncated) self.truncated = true;
        try list.ensureUnusedCapacity(arena, idx.entries.items.len);
        for (idx.entries.items) |e| list.appendAssumeCapacity(try arena.dupe(u8, e.path));
    }

    /// The unsaved text of `path`, if it is open and has any.
    fn unsaved(self: *const Project, path: []const u8) ?[]const u8 {
        for (self.tabs) |t| {
            if (std.mem.eql(u8, t.path, path)) return t.text;
        }
        return null;
    }

    /// Hidden files last, otherwise by path.
    fn less(_: void, a: []const u8, b: []const u8) bool {
        const ha = isHidden(a);
        if (ha != isHidden(b)) return !ha;
        return std.mem.lessThan(u8, a, b);
    }
};

fn isHidden(path: []const u8) bool {
    return path[0] == '.' or std.mem.find(u8, path, "/.") != null;
}

/// Same folders the file search leaves out, even if they are in git (vendored
/// packages).
fn inJunk(path: []const u8) bool {
    var rest = path;
    while (std.mem.findScalar(u8, rest, '/')) |i| {
        if (finder.isJunk(rest[0..i])) return true;
        rest = rest[i + 1 ..];
    }
    return false;
}

pub const Options = struct {
    /// Stop after this many matching lines.
    limit: usize = 1000,
    /// Workers. 0: as many as cores, at most 8.
    workers: usize = 0,
};

pub const Job = struct {
    project: *Project,
    query: []const u8,
    is_regex: bool,

    /// What the UI has collected so far. Owned by the UI alone.
    hits: std.ArrayList(Hit) = .empty,
    /// In how many files `hits` lie.
    files: usize = 0,
    finished: bool = false,
    /// More matches exist than are shown, or the file list is incomplete.
    truncated: bool = false,
    /// Files left out for their size.
    skipped: usize = 0,

    alloc: Allocator,
    limit: usize,
    notify: ?index.Notify,
    group: Io.Group = .init,
    stop: std.atomic.Value(bool) = .init(false),
    next: std.atomic.Value(usize) = .init(0),
    too_big: std.atomic.Value(usize) = .init(0),
    /// Matches live in the arena of the worker that found them.
    arenas: []std.heap.ArenaAllocator,

    mutex: Io.Mutex = .init,
    /// One per file, in the order of the result list.
    slots: ?[]Slot = null,
    /// All slots before this one are done, with this many matches in them.
    ready: usize = 0,
    ready_hits: usize = 0,
    /// Slots the UI has already collected.
    taken: usize = 0,
    running: usize = 0,
    failed: bool = false,
    last_notify: ?Io.Timestamp = null,

    const Slot = struct { done: bool = false, hits: []const Hit = &.{} };

    /// Starts searching in the background. A regex must have been compiled
    /// successfully once before (see `regex.Regex.compileSmart`).
    pub fn start(project: *Project, query: []const u8, is_regex: bool, opts: Options, notify: ?index.Notify) Allocator.Error!*Job {
        const alloc = project.alloc;
        const io = project.io;
        const n_workers = if (opts.workers > 0) opts.workers else std.math.clamp(std.Thread.getCpuCount() catch 2, 2, 8);
        const self = try alloc.create(Job);
        errdefer alloc.destroy(self);
        const own_query = try alloc.dupe(u8, query);
        errdefer alloc.free(own_query);
        const arenas = try alloc.alloc(std.heap.ArenaAllocator, n_workers);
        for (arenas) |*a| a.* = .init(alloc);
        self.* = .{
            .project = project.retain(),
            .query = own_query,
            .is_regex = is_regex,
            .alloc = alloc,
            .limit = opts.limit,
            .notify = notify,
            .arenas = arenas,
        };
        for (0..n_workers) |w| {
            self.mutex.lockUncancelable(io);
            self.running += 1;
            self.mutex.unlock(io);
            self.group.concurrent(io, worker, .{ self, w }) catch {
                self.mutex.lockUncancelable(io);
                self.running -= 1;
                self.mutex.unlock(io);
                // No thread at all available: do it here and now.
                if (w == 0) {
                    self.running = 1;
                    worker(self, 0) catch {};
                }
                break;
            };
        }
        return self;
    }

    /// Tells the workers to stop, without waiting for them.
    pub fn abandon(self: *Job) void {
        self.stop.store(true, .release);
    }

    /// Have all workers left? Then `deinit` returns immediately.
    pub fn idle(self: *Job) bool {
        self.mutex.lockUncancelable(self.project.io);
        defer self.mutex.unlock(self.project.io);
        return self.running == 0;
    }

    pub fn deinit(self: *Job) void {
        self.abandon();
        self.group.await(self.project.io) catch {};
        const alloc = self.alloc;
        for (self.arenas) |*a| a.deinit();
        alloc.free(self.arenas);
        if (self.slots) |s| alloc.free(s);
        self.hits.deinit(alloc);
        alloc.free(self.query);
        self.project.release();
        alloc.destroy(self);
    }

    /// Collects new matches. `true` if anything has changed.
    pub fn poll(self: *Job) bool {
        if (self.finished) return false;
        const io = self.project.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const before = self.hits.items.len;
        if (self.slots) |slots| while (self.taken < self.ready) {
            const found = slots[self.taken].hits;
            const room = self.limit - self.hits.items.len;
            const take = found[0..@min(found.len, room)];
            self.hits.appendSlice(self.alloc, take) catch {
                self.failed = true;
                break;
            };
            if (take.len > 0) self.files += 1;
            if (take.len < found.len) self.truncated = true;
            self.taken += 1;
        };
        if (self.running == 0) {
            self.finished = true;
            const total = if (self.slots) |s| s.len else 0;
            if (self.failed or self.project.truncated or self.ready < total) self.truncated = true;
            self.skipped = self.too_big.load(.monotonic);
        }
        return self.hits.items.len > before or self.finished;
    }

    /// Blocks until everything has been searched (for tests and the probe).
    pub fn wait(self: *Job) void {
        self.group.await(self.project.io) catch {};
        _ = self.poll();
    }

    fn worker(self: *Job, w: usize) Io.Cancelable!void {
        const io = self.project.io;
        // The job may be gone as soon as the last worker has signed off.
        const notify = self.notify;
        self.work(w) catch {
            self.mutex.lockUncancelable(io);
            self.failed = true;
            self.mutex.unlock(io);
        };
        self.mutex.lockUncancelable(io);
        self.running -= 1;
        const last = self.running == 0;
        self.mutex.unlock(io);
        if (last) if (notify) |n| n.func(n.ctx);
    }

    fn work(self: *Job, w: usize) !void {
        const project = self.project;
        const io = project.io;
        project.ensure();
        if (self.stop.load(.acquire)) return;
        const total = project.paths.len;
        const slots = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.slots == null) {
                const s = try self.alloc.alloc(Slot, total);
                @memset(s, .{});
                self.slots = s;
            }
            break :blk self.slots.?;
        };
        // One regex per worker: libc serialises matching on a shared one.
        var re: ?regex.Regex = if (self.is_regex) try regex.Regex.compileSmart(self.alloc, self.query, null, null) else null;
        defer if (re) |*r| r.deinit();
        const matcher: Matcher = .{
            .query = self.query,
            .exact = regex.isCaseSensitive(self.query),
            .re = if (re) |*r| r else null,
            .gpa = self.alloc,
        };

        while (!self.stop.load(.acquire)) {
            const t = self.next.fetchAdd(1, .monotonic);
            if (t >= total) return;
            const found = try self.searchFile(self.arenas[w].allocator(), project.paths[t], matcher);
            // Aborted in the middle: the result is incomplete, so it must not
            // count as done.
            const cut_short = self.stop.load(.acquire);

            self.mutex.lockUncancelable(io);
            const before = self.ready_hits;
            if (!cut_short) {
                slots[t] = .{ .done = true, .hits = found };
                while (self.ready < total and slots[self.ready].done) : (self.ready += 1) {
                    self.ready_hits += slots[self.ready].hits.len;
                }
                if (self.ready_hits >= self.limit) self.stop.store(true, .release);
            }
            var ping = false;
            if (self.ready_hits > before) {
                // The first matches at once, then at most every 40 ms.
                const now = Io.Timestamp.now(io, .awake);
                ping = if (self.last_notify) |l| l.durationTo(now).toMilliseconds() >= 40 else true;
                if (ping) self.last_notify = now;
            }
            self.mutex.unlock(io);
            if (ping) if (self.notify) |n| n.func(n.ctx);
        }
    }

    fn searchFile(self: *Job, arena: Allocator, path: []const u8, m: Matcher) Allocator.Error![]const Hit {
        const io = self.project.io;
        if (self.project.unsaved(path)) |t| return scan(arena, path, t, m, self.limit, &self.stop);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.project.root, path }) catch return &.{};
        // Regular files only: reading a named pipe would block forever, and
        // what a symlink points to is searched where it really lies.
        const st = Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch return &.{};
        if (st.kind != .file or st.size == 0) return &.{};
        if (st.size > max_file_size) {
            _ = self.too_big.fetchAdd(1, .monotonic);
            return &.{};
        }
        const raw = Io.Dir.cwd().readFileAlloc(io, full, self.alloc, .limited(max_file_size + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        defer self.alloc.free(raw);
        if (std.mem.findScalar(u8, raw[0..@min(raw.len, 8192)], 0) != null) return &.{};
        const bom = "\xEF\xBB\xBF";
        const content = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
        if (std.unicode.utf8ValidateSlice(content)) return scan(arena, path, content, m, self.limit, &self.stop);
        // Decode old encodings the way opening the file does, so columns match.
        const legacy = fileio.decodeLegacy(self.alloc, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BinaryFile => return &.{},
        };
        defer self.alloc.free(legacy.bytes);
        return scan(arena, path, legacy.bytes, m, self.limit, &self.stop);
    }
};

const Matcher = struct {
    query: []const u8,
    exact: bool,
    re: ?*const regex.Regex,
    gpa: Allocator,

    /// Next match at or after byte `from`, for plain text.
    fn next(self: Matcher, content: []const u8, from: usize) ?usize {
        return if (self.exact)
            std.mem.findPos(u8, content, from, self.query)
        else
            std.ascii.findIgnoreCasePos(content, from, self.query);
    }
};

/// Finds the matching lines in `content`, at most `limit`. Everything returned
/// except `path` lives in `arena`.
fn scan(arena: Allocator, path: []const u8, content: []const u8, m: Matcher, limit: usize, stop: *const std.atomic.Value(bool)) Allocator.Error![]const Hit {
    var out: std.ArrayList(Hit) = .empty;
    // The newline at the very end does not start another line.
    const body = if (std.mem.endsWith(u8, content, "\n")) content[0 .. content.len - 1] else content;
    var line: usize = 0;
    var start: usize = 0;
    if (m.re) |re| {
        while (true) {
            const end = std.mem.findScalarPos(u8, body, start, '\n') orelse body.len;
            const l = stripCr(body[start..end]);
            if (re.findFirstFrom(m.gpa, l[0..cutAt(l, max_regex_line)], 0)) |hit| {
                try out.append(arena, try makeHit(arena, path, line, l, hit.start, hit.end - hit.start));
                if (out.items.len >= limit) break;
            }
            if (end == body.len) break;
            start = end + 1;
            line += 1;
            if (line % 256 == 0 and stop.load(.monotonic)) break;
        }
        return out.items;
    }
    // Plain text: search the whole file at once and only work out the line
    // where something matched.
    var from: usize = 0;
    while (m.next(body, from)) |at| {
        line += std.mem.countScalar(u8, body[start..at], '\n');
        if (std.mem.findScalarLast(u8, body[start..at], '\n')) |i| start += i + 1;
        const end = std.mem.findScalarPos(u8, body, at, '\n') orelse body.len;
        try out.append(arena, try makeHit(arena, path, line, stripCr(body[start..end]), at - start, m.query.len));
        if (out.items.len >= limit or end == body.len or stop.load(.monotonic)) break;
        from = end + 1;
        start = from;
        line += 1;
    }
    return out.items;
}

fn stripCr(l: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, l, "\r")) l[0 .. l.len - 1] else l;
}

/// Largest cut at or below `max` that does not split a character.
fn cutAt(l: []const u8, max: usize) usize {
    if (l.len <= max) return l.len;
    var i = max;
    while (i > 0 and l[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

fn makeHit(arena: Allocator, path: []const u8, line: usize, l: []const u8, col: usize, len: usize) Allocator.Error!Hit {
    const dots = "…";
    var from: usize = 0;
    while (from < col and (l[from] == ' ' or l[from] == '\t')) from += 1;
    // Far to the right: skip ahead so the match itself is visible.
    const ahead = col - from > 48;
    if (ahead) from = cutAt(l, col - 32);
    const to = from + cutAt(l[from..], max_snippet);
    const head: []const u8 = if (ahead) dots else "";
    const snippet = try std.mem.concat(arena, u8, &.{ head, l[from..to] });
    const s = head.len + (@min(col, to) - from);
    return .{
        .path = path,
        .line = line,
        .col = col,
        .len = len,
        .snippet = snippet,
        .snip_start = s,
        .snip_end = head.len + (@min(col + len, to) - from),
    };
}

// ───────────── Tests ─────────────

const testing = std.testing;
const never: std.atomic.Value(bool) = .init(false);

fn plain(query: []const u8) Matcher {
    return .{ .query = query, .exact = regex.isCaseSensitive(query), .re = null, .gpa = testing.allocator };
}

fn rep(alloc: Allocator, s: []const u8, n: usize) ![]u8 {
    const out = try alloc.alloc(u8, s.len * n);
    for (out, 0..) |*b, i| b.* = s[i % s.len];
    return out;
}

test "scan: one hit per line, right line and column, smart case" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "foo foo\n\n  Foo bär\r\nnix\nende foo\n";
    const hits = try scan(arena, "a", src, plain("foo"), 100, &never);
    try testing.expectEqual(@as(usize, 3), hits.len);
    try testing.expectEqual(@as(usize, 0), hits[0].line);
    try testing.expectEqual(@as(usize, 2), hits[1].line);
    try testing.expectEqual(@as(usize, 2), hits[1].col);
    try testing.expectEqualStrings("Foo bär", hits[1].snippet);
    try testing.expectEqual(@as(usize, 4), hits[2].line);
    try testing.expectEqual(@as(usize, 5), hits[2].col);
    const exact = try scan(arena, "a", src, plain("Foo"), 100, &never);
    try testing.expectEqual(@as(usize, 1), exact.len);
    const capped = try scan(arena, "a", src, plain("foo"), 2, &never);
    try testing.expectEqual(@as(usize, 2), capped.len);
    try testing.expectEqual(@as(usize, 0), (try scan(arena, "a", "", plain("foo"), 9, &never)).len);
}

test "scan: regex works per line and agrees with plain search" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var re = try regex.Regex.compileSmart(testing.allocator, "^fn [a-z]+", null, null);
    defer re.deinit();
    var m = plain("^fn [a-z]+");
    m.re = &re;
    const hits = try scan(arena, "a", "x\nfn eins()\r\n  fn zwei()\nfn drei()", m, 100, &never);
    try testing.expectEqual(@as(usize, 2), hits.len);
    try testing.expectEqual(@as(usize, 1), hits[0].line);
    try testing.expectEqual(@as(usize, 7), hits[0].len);
    try testing.expectEqual(@as(usize, 3), hits[1].line);
}

test "snippet: long lines keep the match visible and never split a character" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..4) |shift| {
        const l = try std.mem.concat(arena, u8, &.{ "abcd"[0..shift], try rep(arena, "ä", 300), "NADEL", try rep(arena, "ü", 300) });
        const h = (try scan(arena, "a", l, plain("NADEL"), 9, &never))[0];
        try testing.expect(std.unicode.utf8ValidateSlice(h.snippet));
        try testing.expect(h.snippet.len <= max_snippet + 3);
        try testing.expectEqualStrings("NADEL", h.snippet[h.snip_start..h.snip_end]);
        try testing.expectEqualStrings("NADEL", l[h.col..][0..h.len]);
    }
    // A match longer than the snippet.
    const long = try scan(arena, "a", try rep(arena, "x", 900), plain(try rep(arena, "x", 800)), 9, &never);
    try testing.expectEqual(@as(usize, max_snippet), long[0].snip_end);
}

test "junk folders inside a repository stay out" {
    try testing.expect(inJunk("zig-pkg/vaxis/src/a.zig"));
    try testing.expect(inJunk("web/node_modules/x.js"));
    try testing.expect(!inJunk("src/target"));
    try testing.expect(!inJunk("target"));
}

fn testRoot(tmp: *std.testing.TmpDir, buf: *[Io.Dir.max_path_bytes]u8) ![]const u8 {
    return buf[0..try tmp.dir.realPath(testing.io, buf)];
}

test "job: fixed order, unsaved text wins over disk, odd files are skipped" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, ".cfg");
    var name: [32]u8 = undefined;
    for (0..60) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "sub/f{d:0>2}.txt", .{i}), .data = "eins\nnadel\nnadel zwei\n" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".cfg/x", .data = "nadel" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin", .data = "nadel\x00nadel" });
    try tmp.dir.writeFile(io, .{ .sub_path = "latin", .data = "gr\xFC\xDFe nadel" });
    try tmp.dir.writeFile(io, .{ .sub_path = "offen.txt", .data = "nadel auf platte" });
    tmp.dir.symLink(io, "sub/f00.txt", "link", .{}) catch {};
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRoot(&tmp, &buf);

    const project = try Project.create(testing.allocator, io, root, false, &.{.{ .path = "offen.txt", .text = "neu\nneu nadel" }});
    defer project.release();
    for (0..5) |_| {
        const job = try Job.start(project, "nadel", false, .{ .workers = 4 }, null);
        defer job.deinit();
        job.wait();
        try testing.expect(job.finished and !job.truncated);
        const hits = job.hits.items;
        try testing.expectEqual(@as(usize, 123), hits.len);
        try testing.expectEqual(@as(usize, 63), job.files);
        try testing.expectEqualStrings("latin", hits[0].path);
        try testing.expectEqualStrings("grüße nadel", hits[0].snippet);
        try testing.expectEqualStrings("offen.txt", hits[1].path);
        try testing.expectEqual(@as(usize, 1), hits[1].line);
        try testing.expectEqualStrings("sub/f00.txt", hits[2].path);
        try testing.expectEqualStrings("sub/f59.txt", hits[121].path);
        try testing.expectEqualStrings(".cfg/x", hits[122].path);
    }
}

test "job: the limit gives the first matches in order and is reported" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [32]u8 = undefined;
    for (0..40) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "f{d:0>2}", .{i}), .data = "xx\nxx\nxx\n" });
    }
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const project = try Project.create(testing.allocator, io, try testRoot(&tmp, &buf), false, &.{});
    defer project.release();
    for (0..10) |_| {
        const job = try Job.start(project, "xx", false, .{ .workers = 6, .limit = 10 }, null);
        defer job.deinit();
        job.wait();
        try testing.expect(job.truncated);
        try testing.expectEqual(@as(usize, 10), job.hits.items.len);
        try testing.expectEqualStrings("f00", job.hits.items[0].path);
        try testing.expectEqualStrings("f03", job.hits.items[9].path);
    }
}

test "job: git lists the files, .gitignore applies" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRoot(&tmp, &buf);
    const r = fileio.runHelper(testing.allocator, io, &.{ "git", "-C", root, "init", "-q" }, .limited(4096), .limited(4096)) catch return error.SkipZigTest;
    testing.allocator.free(r.stdout);
    testing.allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
    try tmp.dir.createDirPath(io, "node_modules");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "neu.txt", .data = "nadel" });
    try tmp.dir.writeFile(io, .{ .sub_path = "laut.log", .data = "nadel" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/x.js", .data = "nadel" });
    const project = try Project.create(testing.allocator, io, root, true, &.{});
    defer project.release();
    const job = try Job.start(project, "nadel", false, .{}, null);
    defer job.deinit();
    job.wait();
    try testing.expectEqual(@as(usize, 1), job.hits.items.len);
    try testing.expectEqualStrings("neu.txt", job.hits.items[0].path);
}

test "job: abandoning at any moment leaks nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try rep(testing.allocator, "abc\n", 200);
    defer testing.allocator.free(data);
    var name: [32]u8 = undefined;
    for (0..80) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "f{d}", .{i}), .data = data });
    }
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRoot(&tmp, &buf);
    for (0..20) |i| {
        const project = try Project.create(testing.allocator, io, root, false, &.{});
        const job = try Job.start(project, "abc", i % 2 == 0, .{}, null);
        project.cancel.store(i % 3 == 0, .release);
        project.release();
        io.sleep(.fromMilliseconds(@intCast(i % 5)), .awake) catch {};
        _ = job.poll();
        job.abandon();
        job.deinit();
    }
}
