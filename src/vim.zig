// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! Optional Vim modal editing layer (`vim_mode = true`).
//!
//! Operates directly on `Editor` without touching the terminal, so every
//! motion, operator, count, text object and visual selection can be tested
//! automatically. App-level actions (clipboard sync, search prompt, ex command
//! line, undo/redo messages) are returned as `Outcome` values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const Key = vaxis.Key;
const editor_mod = @import("editor.zig");
const Editor = editor_mod.Editor;
const Pos = editor_mod.Pos;
const Range = editor_mod.Range;
const text = @import("text.zig");

pub const Mode = enum {
    normal,
    insert,
    visual,
    visual_line,
};

pub const Op = enum {
    none,
    delete,
    change,
    yank,
    indent,
    dedent,
    comment,
};

pub const Sub = enum {
    none,
    g_prefix,
    z_prefix,
    replace_char,
    find_f,
    find_F,
    find_t,
    find_T,
    text_obj_in,
    text_obj_around,
};

pub const YankInfo = struct {
    text: []u8,
    is_line: bool,
    cut: bool,
    enter_insert: bool = false,
    flash_line: ?usize = null,
};

pub const LineSpan = struct {
    first: usize,
    last: usize,
};

pub const Outcome = union(enum) {
    handled,
    pass_through,
    yank: YankInfo,
    paste: struct { after: bool, count: usize },
    undo,
    redo,
    toggle_comment: LineSpan,
    open_search,
    search_next: bool,
    search_word,
    open_ex,
    save_quit,
    force_quit,
    locked_edit,
};

pub const max_count: usize = 9999;

pub const State = struct {
    mode: Mode = .normal,
    op: Op = .none,
    sub: Sub = .none,
    count1: usize = 0,
    count2: usize = 0,
    /// Anchor position where `v` or `V` was pressed.
    visual_origin: Pos = .{},
    /// True if Visual mode was entered from an existing mouse/Ctrl+A selection.
    from_editor_sel: bool = false,

    pub fn clearPending(self: *State) void {
        self.op = .none;
        self.sub = .none;
        self.count1 = 0;
        self.count2 = 0;
    }

    pub fn hasPending(self: *const State) bool {
        return self.op != .none or self.sub != .none or self.count1 > 0 or self.count2 > 0;
    }

    pub fn hasPendingOp(self: *const State) bool {
        return self.op != .none or self.sub == .replace_char;
    }

    pub fn resetToNormal(self: *State, ed: *Editor) void {
        self.mode = .normal;
        self.clearPending();
        self.from_editor_sel = false;
        ed.endGroup();
        ed.clearSelection();
    }

    pub fn onTabSwitch(self: *State, ed: *Editor) void {
        self.clearPending();
        self.from_editor_sel = false;
        ed.endGroup();
        if (ed.selection() != null) {
            self.mode = .visual;
            self.from_editor_sel = true;
        } else {
            self.mode = .normal;
        }
    }

    pub fn enterFromEditorSelection(self: *State, ed: *const Editor) void {
        self.clearPending();
        if (ed.selection() != null) {
            self.mode = .visual;
            self.from_editor_sel = true;
        } else if (self.mode == .visual or self.mode == .visual_line) {
            self.mode = .normal;
            self.from_editor_sel = false;
        }
    }

    /// Formats the active count / operator sequence for the status bar (`showcmd`).
    pub fn pendingLabel(self: *const State, buf: *[16]u8) []const u8 {
        var len: usize = 0;
        if (self.count1 > 0) {
            const s = std.fmt.bufPrint(buf[len..], "{d}", .{self.count1}) catch "";
            len += s.len;
        }
        const op_s: []const u8 = switch (self.op) {
            .none => "",
            .delete => "d",
            .change => "c",
            .yank => "y",
            .indent => ">",
            .dedent => "<",
            .comment => "gc",
        };
        if (len + op_s.len <= buf.len) {
            @memcpy(buf[len..][0..op_s.len], op_s);
            len += op_s.len;
        }
        if (self.count2 > 0) {
            const s = std.fmt.bufPrint(buf[len..], "{d}", .{self.count2}) catch "";
            len += s.len;
        }
        const sub_s: []const u8 = switch (self.sub) {
            .none => "",
            .g_prefix => "g",
            .z_prefix => "Z",
            .replace_char => "r",
            .find_f => "f",
            .find_F => "F",
            .find_t => "t",
            .find_T => "T",
            .text_obj_in => "i",
            .text_obj_around => "a",
        };
        if (len + sub_s.len <= buf.len) {
            @memcpy(buf[len..][0..sub_s.len], sub_s);
            len += sub_s.len;
        }
        return buf[0..len];
    }

    /// The highlighted range on screen while in Vim mode.
    pub fn visualRange(self: *const State, ed: *const Editor) ?Range {
        return switch (self.mode) {
            .normal, .insert => ed.selection(),
            .visual => blk: {
                if (self.from_editor_sel) break :blk ed.selection();
                const origin = clampPos(ed, self.visual_origin);
                const cur = clampPos(ed, ed.cursor);
                const lo = Pos.min(origin, cur);
                const hi = Pos.max(origin, cur);
                const hi_line = ed.buf.line(hi.line);
                const end_col = if (hi.col < hi_line.len) text.nextBoundary(hi_line, hi.col) else hi.col;
                const end: Pos = .{ .line = hi.line, .col = end_col };
                if (lo.eql(end)) break :blk null;
                break :blk .{ .start = lo, .end = end };
            },
            .visual_line => blk: {
                const count = ed.buf.lineCount();
                const l0 = @min(self.visual_origin.line, count - 1);
                const l1 = @min(ed.cursor.line, count - 1);
                const first = @min(l0, l1);
                const last = @max(l0, l1);
                const end: Pos = if (last + 1 < count)
                    .{ .line = last + 1, .col = 0 }
                else
                    .{ .line = last, .col = ed.buf.line(last).len };
                break :blk .{ .start = .{ .line = first, .col = 0 }, .end = end };
            },
        };
    }

    fn effectiveCount(self: *const State) usize {
        const a = if (self.count1 == 0) 1 else self.count1;
        const b = if (self.count2 == 0) 1 else self.count2;
        return @min(a *| b, max_count);
    }

    fn hasExplicitCount(self: *const State) bool {
        return self.count1 > 0 or self.count2 > 0;
    }

    fn pushDigit(self: *State, d: usize) void {
        if (self.op == .none) {
            self.count1 = @min(self.count1 *| 10 +| d, max_count);
        } else {
            self.count2 = @min(self.count2 *| 10 +| d, max_count);
        }
    }

    /// Processes a key event in Vim mode. `locked` means the buffer is read-only.
    pub fn handleKey(
        self: *State,
        gpa: Allocator,
        ed: *Editor,
        key: Key,
        page_lines: usize,
        locked: bool,
    ) editor_mod.Error!Outcome {
        const cp = key.codepoint;

        // ── Insert mode ──
        if (self.mode == .insert) {
            if (cp == Key.escape and !key.mods.ctrl and !key.mods.alt) {
                self.mode = .normal;
                self.clearPending();
                self.from_editor_sel = false;
                ed.endGroup();
                ed.clearSelection();
                // Classic Vim feel: stepping back onto the last typed grapheme.
                if (ed.cursor.col > 0) {
                    const l = ed.buf.line(ed.cursor.line);
                    ed.setCursor(.{ .line = ed.cursor.line, .col = text.prevBoundary(l, ed.cursor.col) }, false);
                }
                return .handled;
            }
            return .pass_through;
        }

        // ── Escape in Normal / Visual ──
        if (cp == Key.escape and !key.mods.ctrl and !key.mods.alt) {
            if (self.hasPending()) {
                self.clearPending();
                return .handled;
            }
            if (self.mode == .visual or self.mode == .visual_line) {
                self.mode = .normal;
                self.from_editor_sel = false;
                ed.clearSelection();
                return .handled;
            }
            ed.clearSelection();
            return .handled;
        }

        // ── Ctrl chords handled directly in Normal / Visual ──
        if (key.mods.ctrl and !key.mods.alt) {
            const half: isize = @intCast(@max(page_lines / 2, 1));
            if (cp == 'r' or cp == 'R') {
                if (self.mode == .normal) {
                    self.clearPending();
                    if (locked) return .locked_edit;
                    return .redo;
                }
            } else if (cp == 'd' or cp == 'D') {
                const n: isize = @intCast(self.effectiveCount());
                self.clearPending();
                self.breakEditorSel(ed);
                ed.moveLines(half * n, false);
                return .handled;
            } else if (cp == 'u' or cp == 'U') {
                const n: isize = @intCast(self.effectiveCount());
                self.clearPending();
                self.breakEditorSel(ed);
                ed.moveLines(-half * n, false);
                return .handled;
            }
            return .pass_through;
        }
        if (key.mods.alt or key.mods.super) return .pass_through;

        // ── Sub-state handlers (r<ch>, f/F/t/T<ch>, i/a<obj>, g<ch>, Z<ch>) ──
        switch (self.sub) {
            .replace_char => {
                self.clearPending();
                if (locked) return .locked_edit;
                var ubuf: [4]u8 = undefined;
                const txt = keyUtf8(key, &ubuf) orelse return .handled;
                if (txt.len == 0 or txt[0] < 0x20) return .handled;
                try ed.replaceChar(txt);
                return .handled;
            },
            .find_f, .find_F, .find_t, .find_T => {
                const kind = self.sub;
                self.sub = .none;
                var ubuf: [4]u8 = undefined;
                const txt = keyUtf8(key, &ubuf) orelse {
                    self.clearPending();
                    return .handled;
                };
                if (txt.len == 0) {
                    self.clearPending();
                    return .handled;
                }
                const n = self.effectiveCount();
                const forward = kind == .find_f or kind == .find_t;
                const till = kind == .find_t or kind == .find_T;
                const hit = findCharOnLine(ed.buf.line(ed.cursor.line), ed.cursor.col, txt, forward, till, n);
                if (hit) |col| {
                    const target: Pos = .{ .line = ed.cursor.line, .col = col };
                    return try self.finishMotion(gpa, ed, target, forward, false, locked);
                }
                self.clearPending();
                return .handled;
            },
            .text_obj_in, .text_obj_around => {
                const inner = self.sub == .text_obj_in;
                self.sub = .none;
                const ch = charOf(key) orelse {
                    self.clearPending();
                    return .handled;
                };
                const range = findTextObject(ed, ch, inner);
                if (range) |r| {
                    if (self.mode == .visual or self.mode == .visual_line) {
                        self.mode = .visual;
                        self.from_editor_sel = false;
                        self.visual_origin = r.start;
                        const last_col = if (r.end.col > 0) text.prevBoundary(ed.buf.line(r.end.line), r.end.col) else 0;
                        ed.setCursor(.{ .line = r.end.line, .col = last_col }, false);
                        self.clearPending();
                        return .handled;
                    }
                    const op = self.op;
                    self.clearPending();
                    return try self.applyRangeOp(gpa, ed, op, r, false, locked);
                }
                self.clearPending();
                return .handled;
            },
            .z_prefix => {
                self.clearPending();
                const ch = charOf(key) orelse return .handled;
                if (ch == 'Z') return .save_quit;
                if (ch == 'Q') return .force_quit;
                return .handled;
            },
            .g_prefix => {
                self.sub = .none;
                const ch = charOf(key) orelse {
                    self.clearPending();
                    return .handled;
                };
                if (ch == 'g') {
                    const target_line: usize = if (self.hasExplicitCount())
                        @min(self.effectiveCount() -| 1, ed.buf.lineCount() - 1)
                    else
                        0;
                    const target: Pos = .{ .line = target_line, .col = text.indentLen(ed.buf.line(target_line)) };
                    return try self.finishMotion(gpa, ed, target, false, true, locked);
                }
                if (ch == 'c') {
                    if (self.mode == .visual or self.mode == .visual_line) {
                        if (locked) {
                            self.clearPending();
                            return .locked_edit;
                        }
                        const span = self.visualLineSpan(ed);
                        self.resetToNormal(ed);
                        return .{ .toggle_comment = span };
                    }
                    if (self.op == .none) {
                        self.op = .comment;
                        return .handled;
                    }
                }
                self.clearPending();
                return .handled;
            },
            .none => {},
        }

        // ── Count digits (1..9 always, 0 when a count is already started) ──
        if (charOf(key)) |ch| {
            if (ch >= '1' and ch <= '9') {
                self.pushDigit(ch - '0');
                return .handled;
            }
            if (ch == '0' and ((self.op == .none and self.count1 > 0) or (self.op != .none and self.count2 > 0))) {
                self.pushDigit(0);
                return .handled;
            }
        }

        // ── Visual / Visual-Line immediate operators ──
        if (self.mode == .visual or self.mode == .visual_line) {
            if (charOf(key)) |ch| {
                switch (ch) {
                    'v' => {
                        self.clearPending();
                        if (self.mode == .visual) {
                            self.resetToNormal(ed);
                        } else {
                            self.mode = .visual;
                            self.from_editor_sel = false;
                        }
                        return .handled;
                    },
                    'V' => {
                        self.clearPending();
                        if (self.mode == .visual_line) {
                            self.resetToNormal(ed);
                        } else {
                            self.mode = .visual_line;
                            self.from_editor_sel = false;
                            ed.clearSelection();
                        }
                        return .handled;
                    },
                    'o', 'O' => {
                        self.clearPending();
                        if (!self.from_editor_sel) {
                            const old = ed.cursor;
                            ed.setCursor(self.visual_origin, false);
                            self.visual_origin = old;
                        }
                        return .handled;
                    },
                    'd', 'x' => return try self.finishVisualOp(gpa, ed, .delete, locked),
                    'c', 's' => return try self.finishVisualOp(gpa, ed, .change, locked),
                    'y' => return try self.finishVisualOp(gpa, ed, .yank, locked),
                    '>' => return try self.finishVisualOp(gpa, ed, .indent, locked),
                    '<' => return try self.finishVisualOp(gpa, ed, .dedent, locked),
                    '~' => {
                        self.clearPending();
                        if (locked) return .locked_edit;
                        if (self.visualRange(ed)) |r| {
                            try ed.toggleCaseRange(r.start, r.end);
                        }
                        self.resetToNormal(ed);
                        return .handled;
                    },
                    'i' => {
                        self.sub = .text_obj_in;
                        return .handled;
                    },
                    'a' => {
                        self.sub = .text_obj_around;
                        return .handled;
                    },
                    else => {},
                }
            }
        }

        // ── Operator-pending doubled shortcuts & text-object prefixes ──
        if (self.op != .none) {
            if (charOf(key)) |ch| {
                if ((self.op == .delete and ch == 'd') or
                    (self.op == .change and ch == 'c') or
                    (self.op == .yank and ch == 'y') or
                    (self.op == .indent and ch == '>') or
                    (self.op == .dedent and ch == '<') or
                    (self.op == .comment and ch == 'c'))
                {
                    const n = self.effectiveCount();
                    const first = ed.cursor.line;
                    const last = @min(first + n - 1, ed.buf.lineCount() - 1);
                    const op = self.op;
                    self.clearPending();
                    return try self.applyLineOp(gpa, ed, op, first, last, locked);
                }
                if ((self.op == .delete or self.op == .change or self.op == .yank) and (ch == 'i' or ch == 'a')) {
                    self.sub = if (ch == 'i') .text_obj_in else .text_obj_around;
                    return .handled;
                }
            }
        }

        // ── Motions (shared across Normal, Visual, and Operator-pending) ──
        if (try self.tryMotion(gpa, ed, key, page_lines, locked)) |out| return out;

        // If an operator was pending and the key wasn't a valid motion, cancel it.
        if (self.op != .none) {
            self.clearPending();
            return .handled;
        }

        // ── Normal-mode-only commands (not active in Visual mode) ──
        if (self.mode != .normal) return .handled;

        const ch = charOf(key) orelse return .handled;
        const n = self.effectiveCount();
        switch (ch) {
            // Mode transitions into Insert
            'i' => {
                self.clearPending();
                if (locked) return .locked_edit;
                ed.clearSelection();
                ed.beginGroup();
                self.mode = .insert;
                return .handled;
            },
            'I' => {
                self.clearPending();
                if (locked) return .locked_edit;
                ed.clearSelection();
                ed.setCursor(.{ .line = ed.cursor.line, .col = text.indentLen(ed.buf.line(ed.cursor.line)) }, false);
                ed.beginGroup();
                self.mode = .insert;
                return .handled;
            },
            'a' => {
                self.clearPending();
                if (locked) return .locked_edit;
                ed.clearSelection();
                const l = ed.buf.line(ed.cursor.line);
                if (ed.cursor.col < l.len) {
                    ed.setCursor(.{ .line = ed.cursor.line, .col = text.nextBoundary(l, ed.cursor.col) }, false);
                }
                ed.beginGroup();
                self.mode = .insert;
                return .handled;
            },
            'A' => {
                self.clearPending();
                if (locked) return .locked_edit;
                ed.clearSelection();
                ed.moveEnd(false);
                ed.beginGroup();
                self.mode = .insert;
                return .handled;
            },
            'o' => {
                self.clearPending();
                if (locked) return .locked_edit;
                ed.clearSelection();
                ed.moveEnd(false);
                ed.beginGroup();
                errdefer ed.endGroup();
                try ed.newline();
                self.mode = .insert;
                return .handled;
            },
            'O' => {
                self.clearPending();
                if (locked) return .locked_edit;
                ed.beginGroup();
                errdefer ed.endGroup();
                try ed.openLineAbove();
                self.mode = .insert;
                return .handled;
            },

            // Visual modes
            'v' => {
                self.clearPending();
                ed.clearSelection();
                self.visual_origin = ed.cursor;
                self.from_editor_sel = false;
                self.mode = .visual;
                return .handled;
            },
            'V' => {
                self.clearPending();
                ed.clearSelection();
                self.visual_origin = ed.cursor;
                self.from_editor_sel = false;
                self.mode = .visual_line;
                return .handled;
            },

            // Operators (wait for motion or doubled key)
            'd' => {
                self.op = .delete;
                return .handled;
            },
            'c' => {
                self.op = .change;
                return .handled;
            },
            'y' => {
                self.op = .yank;
                return .handled;
            },
            '>' => {
                self.op = .indent;
                return .handled;
            },
            '<' => {
                self.op = .dedent;
                return .handled;
            },
            'Z' => {
                self.sub = .z_prefix;
                return .handled;
            },

            // Single-key Normal edits
            'x' => {
                self.clearPending();
                if (locked) return .locked_edit;
                const l = ed.buf.line(ed.cursor.line);
                if (l.len == 0) return .handled;
                var start_col = ed.cursor.col;
                if (start_col >= l.len) start_col = text.prevBoundary(l, l.len);
                var end_col = start_col;
                var k: usize = 0;
                while (k < n and end_col < l.len) : (k += 1) {
                    end_col = text.nextBoundary(l, end_col);
                }
                const cut = (try ed.deleteRange(gpa, .{ .line = ed.cursor.line, .col = start_col }, .{ .line = ed.cursor.line, .col = end_col })) orelse return .handled;
                return .{ .yank = .{ .text = cut, .is_line = false, .cut = true } };
            },
            'X' => {
                self.clearPending();
                if (locked) return .locked_edit;
                if (ed.cursor.col == 0) return .handled;
                const l = ed.buf.line(ed.cursor.line);
                var start_col = ed.cursor.col;
                var k: usize = 0;
                while (k < n and start_col > 0) : (k += 1) {
                    start_col = text.prevBoundary(l, start_col);
                }
                const cut = (try ed.deleteRange(gpa, .{ .line = ed.cursor.line, .col = start_col }, ed.cursor)) orelse return .handled;
                return .{ .yank = .{ .text = cut, .is_line = false, .cut = true } };
            },
            's' => {
                self.clearPending();
                if (locked) return .locked_edit;
                const l = ed.buf.line(ed.cursor.line);
                var end_col = ed.cursor.col;
                var k: usize = 0;
                while (k < n and end_col < l.len) : (k += 1) {
                    end_col = text.nextBoundary(l, end_col);
                }
                ed.beginGroup();
                errdefer ed.endGroup();
                const cut = try ed.deleteRange(gpa, ed.cursor, .{ .line = ed.cursor.line, .col = end_col });
                self.mode = .insert;
                if (cut) |c| return .{ .yank = .{ .text = c, .is_line = false, .cut = true, .enter_insert = true } };
                return .handled;
            },
            'S' => {
                self.clearPending();
                if (locked) return .locked_edit;
                const first = ed.cursor.line;
                const last = @min(first + n - 1, ed.buf.lineCount() - 1);
                ed.beginGroup();
                errdefer ed.endGroup();
                const cut = try ed.changeLineRange(gpa, first, last);
                self.mode = .insert;
                return .{ .yank = .{ .text = cut, .is_line = true, .cut = true, .enter_insert = true } };
            },
            'D' => {
                self.clearPending();
                if (locked) return .locked_edit;
                const line = ed.cursor.line;
                const end: Pos = .{ .line = line, .col = ed.buf.line(line).len };
                const cut = (try ed.deleteRange(gpa, ed.cursor, end)) orelse return .handled;
                return .{ .yank = .{ .text = cut, .is_line = false, .cut = true } };
            },
            'C' => {
                self.clearPending();
                if (locked) return .locked_edit;
                const line = ed.cursor.line;
                const end: Pos = .{ .line = line, .col = ed.buf.line(line).len };
                ed.beginGroup();
                errdefer ed.endGroup();
                const cut = try ed.deleteRange(gpa, ed.cursor, end);
                self.mode = .insert;
                if (cut) |c| return .{ .yank = .{ .text = c, .is_line = false, .cut = true, .enter_insert = true } };
                return .handled;
            },
            'Y' => {
                self.clearPending();
                const first = ed.cursor.line;
                const last = @min(first + n - 1, ed.buf.lineCount() - 1);
                const txt = try ed.copyLineRange(gpa, first, last);
                return .{ .yank = .{ .text = txt, .is_line = true, .cut = false, .flash_line = first } };
            },
            'r' => {
                self.sub = .replace_char;
                return .handled;
            },
            'J' => {
                self.clearPending();
                if (locked) return .locked_edit;
                try ed.joinLines(if (n > 1) n - 1 else 1);
                return .handled;
            },
            '~' => {
                self.clearPending();
                if (locked) return .locked_edit;
                const l = ed.buf.line(ed.cursor.line);
                if (ed.cursor.col < l.len) {
                    var end_col = ed.cursor.col;
                    var k: usize = 0;
                    while (k < n and end_col < l.len) : (k += 1) {
                        end_col = text.nextBoundary(l, end_col);
                    }
                    try ed.toggleCaseRange(ed.cursor, .{ .line = ed.cursor.line, .col = end_col });
                    const after_l = ed.buf.line(ed.cursor.line);
                    ed.setCursor(.{ .line = ed.cursor.line, .col = @min(end_col, after_l.len) }, false);
                }
                return .handled;
            },
            'p' => {
                self.clearPending();
                if (locked) return .locked_edit;
                return .{ .paste = .{ .after = true, .count = n } };
            },
            'P' => {
                self.clearPending();
                if (locked) return .locked_edit;
                return .{ .paste = .{ .after = false, .count = n } };
            },
            'u' => {
                self.clearPending();
                if (locked) return .locked_edit;
                return .undo;
            },
            '/' => {
                self.clearPending();
                return .open_search;
            },
            'n' => {
                self.clearPending();
                return .{ .search_next = true };
            },
            'N' => {
                self.clearPending();
                return .{ .search_next = false };
            },
            '*' => {
                self.clearPending();
                return .search_word;
            },
            ':' => {
                self.clearPending();
                return .open_ex;
            },
            else => return .handled,
        }
    }

    fn tryMotion(
        self: *State,
        gpa: Allocator,
        ed: *Editor,
        key: Key,
        page_lines: usize,
        locked: bool,
    ) editor_mod.Error!?Outcome {
        const cp = key.codepoint;
        const n = self.effectiveCount();

        if (cp == Key.left or cp == Key.backspace or isChar(key, 'h')) {
            const l = ed.buf.line(ed.cursor.line);
            var col = ed.cursor.col;
            var k: usize = 0;
            while (k < n and col > 0) : (k += 1) col = text.prevBoundary(l, col);
            return try self.finishMotion(gpa, ed, .{ .line = ed.cursor.line, .col = col }, false, false, locked);
        }
        if (cp == Key.right or cp == Key.space or isChar(key, 'l')) {
            const l = ed.buf.line(ed.cursor.line);
            var col = ed.cursor.col;
            var k: usize = 0;
            while (k < n and col < l.len) : (k += 1) col = text.nextBoundary(l, col);
            return try self.finishMotion(gpa, ed, .{ .line = ed.cursor.line, .col = col }, false, false, locked);
        }
        if (cp == Key.down or isChar(key, 'j')) {
            if (self.op != .none) {
                const first = ed.cursor.line;
                const last = @min(first + n, ed.buf.lineCount() - 1);
                const op = self.op;
                self.clearPending();
                return try self.applyLineOp(gpa, ed, op, first, last, locked);
            }
            self.clearPending();
            self.breakEditorSel(ed);
            ed.moveLines(@intCast(n), false);
            return .handled;
        }
        if (cp == Key.up or isChar(key, 'k')) {
            if (self.op != .none) {
                const last = ed.cursor.line;
                const first = last -| n;
                const op = self.op;
                self.clearPending();
                return try self.applyLineOp(gpa, ed, op, first, last, locked);
            }
            self.clearPending();
            self.breakEditorSel(ed);
            ed.moveLines(-@as(isize, @intCast(n)), false);
            return .handled;
        }
        if (cp == Key.page_down) {
            self.clearPending();
            self.breakEditorSel(ed);
            ed.moveLines(@intCast(@max(page_lines, 1) * n), false);
            return .handled;
        }
        if (cp == Key.page_up) {
            self.clearPending();
            self.breakEditorSel(ed);
            ed.moveLines(-@as(isize, @intCast(@max(page_lines, 1) * n)), false);
            return .handled;
        }
        if (cp == Key.home or isChar(key, '0')) {
            return try self.finishMotion(gpa, ed, .{ .line = ed.cursor.line, .col = 0 }, false, false, locked);
        }
        if (isChar(key, '^') or isChar(key, '_')) {
            const col = text.indentLen(ed.buf.line(ed.cursor.line));
            return try self.finishMotion(gpa, ed, .{ .line = ed.cursor.line, .col = col }, false, false, locked);
        }
        if (cp == Key.end or isChar(key, '$')) {
            const target_line = @min(ed.cursor.line + (n - 1), ed.buf.lineCount() - 1);
            const target: Pos = .{ .line = target_line, .col = ed.buf.line(target_line).len };
            return try self.finishMotion(gpa, ed, target, false, false, locked);
        }
        if (isChar(key, 'w')) {
            // Classic Vim `cw`: change stops at end of word without eating trailing spaces.
            if (self.op == .change) {
                const target = wordEndPos(ed, ed.cursor, n);
                return try self.finishMotion(gpa, ed, target, true, false, locked);
            }
            const target = wordForwardPos(ed, ed.cursor, n, self.op != .none);
            return try self.finishMotion(gpa, ed, target, false, false, locked);
        }
        if (isChar(key, 'b')) {
            const target = wordBackPos(ed, ed.cursor, n);
            return try self.finishMotion(gpa, ed, target, false, false, locked);
        }
        if (isChar(key, 'e')) {
            const target = wordEndPos(ed, ed.cursor, n);
            return try self.finishMotion(gpa, ed, target, true, false, locked);
        }
        if (isChar(key, 'G')) {
            const target_line: usize = if (self.hasExplicitCount())
                @min(n - 1, ed.buf.lineCount() - 1)
            else
                ed.buf.lineCount() - 1;
            const target: Pos = .{ .line = target_line, .col = text.indentLen(ed.buf.line(target_line)) };
            return try self.finishMotion(gpa, ed, target, false, true, locked);
        }
        if (isChar(key, 'g')) {
            self.sub = .g_prefix;
            return .handled;
        }
        if (isChar(key, '%')) {
            if (ed.matchingBracket(ed.cursor, 5000)) |hit| {
                const incl = Pos.min(ed.cursor, hit).eql(ed.cursor);
                return try self.finishMotion(gpa, ed, hit, incl, false, locked);
            }
            self.clearPending();
            return .handled;
        }
        if (isChar(key, '{')) {
            const target = paragraphPos(ed, ed.cursor.line, false, n);
            return try self.finishMotion(gpa, ed, target, false, true, locked);
        }
        if (isChar(key, '}')) {
            const target = paragraphPos(ed, ed.cursor.line, true, n);
            return try self.finishMotion(gpa, ed, target, false, true, locked);
        }
        if (isChar(key, 'f')) {
            self.sub = .find_f;
            return .handled;
        }
        if (isChar(key, 'F')) {
            self.sub = .find_F;
            return .handled;
        }
        if (isChar(key, 't')) {
            self.sub = .find_t;
            return .handled;
        }
        if (isChar(key, 'T')) {
            self.sub = .find_T;
            return .handled;
        }
        return null;
    }

    fn breakEditorSel(self: *State, ed: *Editor) void {
        if (self.from_editor_sel) {
            if (ed.selection()) |sel| {
                self.visual_origin = if (sel.start.eql(ed.cursor)) sel.end else sel.start;
            } else {
                self.visual_origin = ed.cursor;
            }
            self.from_editor_sel = false;
            ed.clearSelection();
        }
    }

    fn finishMotion(
        self: *State,
        gpa: Allocator,
        ed: *Editor,
        target: Pos,
        inclusive_end: bool,
        linewise: bool,
        locked: bool,
    ) editor_mod.Error!Outcome {
        if (self.op == .none) {
            self.clearPending();
            self.breakEditorSel(ed);
            ed.setCursor(target, false);
            return .handled;
        }
        const op = self.op;
        const start_pos = ed.cursor;
        self.clearPending();

        if (linewise or op == .indent or op == .dedent or op == .comment) {
            const first = @min(start_pos.line, target.line);
            const last = @max(start_pos.line, target.line);
            return try self.applyLineOp(gpa, ed, op, first, last, locked);
        }
        const lo = Pos.min(start_pos, target);
        var hi = Pos.max(start_pos, target);
        if (inclusive_end) {
            const l = ed.buf.line(hi.line);
            if (hi.col < l.len) hi.col = text.nextBoundary(l, hi.col);
        }
        return try self.applyRangeOp(gpa, ed, op, .{ .start = lo, .end = hi }, false, locked);
    }

    fn visualLineSpan(self: *const State, ed: *const Editor) LineSpan {
        if (self.mode == .visual_line) {
            const count = ed.buf.lineCount();
            const l0 = @min(self.visual_origin.line, count - 1);
            const l1 = @min(ed.cursor.line, count - 1);
            return .{ .first = @min(l0, l1), .last = @max(l0, l1) };
        }
        if (self.visualRange(ed)) |r| {
            var last = r.end.line;
            if (r.end.col == 0 and last > r.start.line) last -= 1;
            return .{ .first = r.start.line, .last = last };
        }
        return .{ .first = ed.cursor.line, .last = ed.cursor.line };
    }

    fn finishVisualOp(self: *State, gpa: Allocator, ed: *Editor, op: Op, locked: bool) editor_mod.Error!Outcome {
        const is_line = self.mode == .visual_line;
        const span = self.visualLineSpan(ed);
        const maybe_r = self.visualRange(ed);
        self.clearPending();
        self.from_editor_sel = false;
        ed.clearSelection();
        self.mode = .normal;

        if (is_line or op == .indent or op == .dedent) {
            return try self.applyLineOp(gpa, ed, op, span.first, span.last, locked);
        }
        const r = maybe_r orelse return .handled;
        return try self.applyRangeOp(gpa, ed, op, r, false, locked);
    }

    fn applyLineOp(
        self: *State,
        gpa: Allocator,
        ed: *Editor,
        op: Op,
        first: usize,
        last: usize,
        locked: bool,
    ) editor_mod.Error!Outcome {
        if (op != .yank and locked) return .locked_edit;
        switch (op) {
            .delete => {
                const txt = (try ed.cutLineRange(gpa, first, last)) orelse return .handled;
                return .{ .yank = .{ .text = txt, .is_line = true, .cut = true } };
            },
            .change => {
                ed.beginGroup();
                errdefer ed.endGroup();
                const txt = try ed.changeLineRange(gpa, first, last);
                self.mode = .insert;
                return .{ .yank = .{ .text = txt, .is_line = true, .cut = true, .enter_insert = true } };
            },
            .yank => {
                const txt = try ed.copyLineRange(gpa, first, last);
                return .{ .yank = .{ .text = txt, .is_line = true, .cut = false, .flash_line = first } };
            },
            .indent => {
                try ed.indentLineRange(first, last, true);
                return .handled;
            },
            .dedent => {
                try ed.indentLineRange(first, last, false);
                return .handled;
            },
            .comment => return .{ .toggle_comment = .{ .first = first, .last = last } },
            .none => return .handled,
        }
    }

    fn applyRangeOp(
        self: *State,
        gpa: Allocator,
        ed: *Editor,
        op: Op,
        r: Range,
        is_line: bool,
        locked: bool,
    ) editor_mod.Error!Outcome {
        if (op != .yank and locked) return .locked_edit;
        switch (op) {
            .delete => {
                const txt = (try ed.deleteRange(gpa, r.start, r.end)) orelse return .handled;
                return .{ .yank = .{ .text = txt, .is_line = is_line, .cut = true } };
            },
            .change => {
                ed.beginGroup();
                errdefer ed.endGroup();
                const txt = try ed.deleteRange(gpa, r.start, r.end);
                self.mode = .insert;
                if (txt) |t| return .{ .yank = .{ .text = t, .is_line = is_line, .cut = true, .enter_insert = true } };
                return .handled;
            },
            .yank => {
                if (r.start.eql(r.end)) return .handled;
                const txt = try ed.buf.copyRange(gpa, r.start, r.end);
                ed.setCursor(r.start, false);
                return .{ .yank = .{ .text = txt, .is_line = is_line, .cut = false, .flash_line = r.start.line } };
            },
            .indent, .dedent => {
                var last = r.end.line;
                if (r.end.col == 0 and last > r.start.line) last -= 1;
                try ed.indentLineRange(r.start.line, last, op == .indent);
                return .handled;
            },
            .comment => {
                var last = r.end.line;
                if (r.end.col == 0 and last > r.start.line) last -= 1;
                return .{ .toggle_comment = .{ .first = r.start.line, .last = last } };
            },
            .none => return .handled,
        }
    }
};

// ───────────── Helpers: keys, motions, text objects ─────────────

fn keyUtf8(key: Key, buf: *[4]u8) ?[]const u8 {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return null;
    if (key.text) |t| {
        if (t.len > 0) return t;
    }
    if (key.codepoint >= 0x20 and key.codepoint <= 0x10FFFF) {
        var cp = key.codepoint;
        if (key.mods.shift and cp >= 'a' and cp <= 'z') cp -= 32;
        const n = std.unicode.utf8Encode(cp, buf) catch return null;
        return buf[0..n];
    }
    return null;
}

fn charOf(key: Key) ?u8 {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return null;
    if (key.text) |t| {
        if (t.len == 1 and t[0] >= 0x20 and t[0] < 0x7f) return t[0];
    }
    if (key.codepoint >= 0x20 and key.codepoint < 0x7f) {
        const ch: u8 = @intCast(key.codepoint);
        if (key.mods.shift and ch >= 'a' and ch <= 'z') return ch - 32;
        return ch;
    }
    return null;
}

fn isChar(key: Key, want: u8) bool {
    return if (charOf(key)) |c| c == want else false;
}

fn clampPos(ed: *const Editor, p: Pos) Pos {
    var q = ed.buf.clamp(p);
    q.col = text.snap(ed.buf.line(q.line), q.col);
    return q;
}

/// Vim `w`: start of next word. When `for_op` is true, stops at end of the
/// current line if the next word is on a following line (so `dw` on the last
/// word of a line doesn't pull up the next line).
fn wordForwardPos(ed: *const Editor, start: Pos, count: usize, for_op: bool) Pos {
    var p = start;
    const total = ed.buf.lineCount();
    var step: usize = 0;
    while (step < count) : (step += 1) {
        var l = ed.buf.line(p.line);
        if (p.col >= l.len) {
            if (p.line + 1 >= total) break;
            p = .{ .line = p.line + 1, .col = text.indentLen(ed.buf.line(p.line + 1)) };
            continue;
        }
        const first_next = text.nextBoundary(l, p.col);
        const cls = text.classOf(l[p.col..first_next]);
        if (cls != .space) {
            while (p.col < l.len) {
                const nxt = text.nextBoundary(l, p.col);
                if (text.classOf(l[p.col..nxt]) != cls) break;
                p.col = nxt;
            }
        }
        // Skip trailing whitespace.
        while (p.col < l.len) {
            const nxt = text.nextBoundary(l, p.col);
            if (text.classOf(l[p.col..nxt]) != .space) break;
            p.col = nxt;
        }
        if (p.col >= l.len and p.line + 1 < total and !(for_op and step + 1 == count)) {
            p.line += 1;
            l = ed.buf.line(p.line);
            p.col = text.indentLen(l);
        }
    }
    return p;
}

/// Vim `b`: start of previous word.
fn wordBackPos(ed: *const Editor, start: Pos, count: usize) Pos {
    var p = start;
    var step: usize = 0;
    while (step < count) : (step += 1) {
        var l = ed.buf.line(p.line);
        while (p.col == 0) {
            if (p.line == 0) return p;
            p.line -= 1;
            l = ed.buf.line(p.line);
            p.col = l.len;
            if (l.len == 0) break;
        }
        if (p.col == 0) continue;
        // Skip whitespace backwards.
        while (p.col > 0) {
            const prv = text.prevBoundary(l, p.col);
            if (text.classOf(l[prv..p.col]) != .space) break;
            p.col = prv;
        }
        if (p.col == 0) {
            if (p.line == 0) return p;
            continue;
        }
        const cls = text.classOf(l[text.prevBoundary(l, p.col)..p.col]);
        while (p.col > 0) {
            const prv = text.prevBoundary(l, p.col);
            if (text.classOf(l[prv..p.col]) != cls) break;
            p.col = prv;
        }
    }
    return p;
}

/// Vim `e`: last grapheme of current or next word.
fn wordEndPos(ed: *const Editor, start: Pos, count: usize) Pos {
    var p = start;
    const total = ed.buf.lineCount();
    var step: usize = 0;
    while (step < count) : (step += 1) {
        var l = ed.buf.line(p.line);
        if (p.col < l.len) {
            p.col = text.nextBoundary(l, p.col);
        }
        // Skip whitespace (and empty lines) to find the next word.
        while (true) {
            l = ed.buf.line(p.line);
            while (p.col < l.len) {
                const nxt = text.nextBoundary(l, p.col);
                if (text.classOf(l[p.col..nxt]) != .space) break;
                p.col = nxt;
            }
            if (p.col < l.len) break;
            if (p.line + 1 >= total) return .{ .line = p.line, .col = if (l.len > 0) text.prevBoundary(l, l.len) else 0 };
            p.line += 1;
            p.col = 0;
        }
        const cls = text.classOf(l[p.col..text.nextBoundary(l, p.col)]);
        var last = p.col;
        while (p.col < l.len) {
            const nxt = text.nextBoundary(l, p.col);
            if (text.classOf(l[p.col..nxt]) != cls) break;
            last = p.col;
            p.col = nxt;
        }
        p.col = last;
    }
    return p;
}

fn paragraphPos(ed: *const Editor, start_line: usize, forward: bool, count: usize) Pos {
    const total = ed.buf.lineCount();
    var line = start_line;
    var step: usize = 0;
    while (step < count) : (step += 1) {
        if (forward) {
            while (line + 1 < total and isBlankLine(ed.buf.line(line))) line += 1;
            while (line + 1 < total and !isBlankLine(ed.buf.line(line))) line += 1;
            if (line + 1 >= total) return .{ .line = total - 1, .col = 0 };
        } else {
            if (line == 0) return .{ .line = 0, .col = 0 };
            line -= 1;
            while (line > 0 and isBlankLine(ed.buf.line(line))) line -= 1;
            while (line > 0 and !isBlankLine(ed.buf.line(line))) line -= 1;
            if (!isBlankLine(ed.buf.line(line)) and line == 0) return .{ .line = 0, .col = 0 };
        }
    }
    return .{ .line = line, .col = 0 };
}

fn isBlankLine(l: []const u8) bool {
    return text.indentLen(l) == l.len;
}

fn findCharOnLine(l: []const u8, start_col: usize, target: []const u8, forward: bool, till: bool, count: usize) ?usize {
    const col = start_col;
    var found: usize = 0;
    if (forward) {
        var i = if (col < l.len) text.nextBoundary(l, col) else return null;
        while (i < l.len) {
            const nxt = text.nextBoundary(l, i);
            if (std.mem.eql(u8, l[i..nxt], target)) {
                found += 1;
                if (found == count) {
                    return if (till) text.prevBoundary(l, i) else i;
                }
            }
            i = nxt;
        }
    } else {
        var i = col;
        while (i > 0) {
            const prv = text.prevBoundary(l, i);
            if (std.mem.eql(u8, l[prv..i], target)) {
                found += 1;
                if (found == count) {
                    return if (till) i else prv;
                }
            }
            i = prv;
        }
    }
    return null;
}

fn findTextObject(ed: *const Editor, ch: u8, inner: bool) ?Range {
    const line = ed.cursor.line;
    const l = ed.buf.line(line);

    if (ch == 'w') {
        if (l.len == 0) return null;
        var col = ed.cursor.col;
        if (col >= l.len) col = text.prevBoundary(l, l.len);
        const cls = text.classOf(l[col..text.nextBoundary(l, col)]);
        var start = col;
        while (start > 0) {
            const prv = text.prevBoundary(l, start);
            if (text.classOf(l[prv..start]) != cls) break;
            start = prv;
        }
        var end = col;
        while (end < l.len) {
            const nxt = text.nextBoundary(l, end);
            if (text.classOf(l[end..nxt]) != cls) break;
            end = nxt;
        }
        if (!inner and cls != .space) {
            var after = end;
            while (after < l.len) {
                const nxt = text.nextBoundary(l, after);
                if (text.classOf(l[after..nxt]) != .space) break;
                after = nxt;
            }
            if (after > end) {
                end = after;
            } else {
                while (start > 0) {
                    const prv = text.prevBoundary(l, start);
                    if (text.classOf(l[prv..start]) != .space) break;
                    start = prv;
                }
            }
        }
        return .{ .start = .{ .line = line, .col = start }, .end = .{ .line = line, .col = end } };
    }

    if (ch == '"' or ch == '\'' or ch == '`') {
        return findQuoteObject(l, line, ed.cursor.col, ch, inner);
    }

    const pair: ?[2]u8 = switch (ch) {
        '(', ')', 'b' => .{ '(', ')' },
        '[', ']' => .{ '[', ']' },
        '{', '}', 'B' => .{ '{', '}' },
        '<', '>' => .{ '<', '>' },
        else => null,
    };
    if (pair) |p| return findPairObject(ed, p[0], p[1], inner);
    return null;
}

fn findQuoteObject(l: []const u8, line: usize, cur_col: usize, q: u8, inner: bool) ?Range {
    // Scan quote pairs on the current line: prefer the pair enclosing cursor,
    // otherwise the next pair to the right (just like Vim's `ci"`).
    var open_pos: ?usize = null;
    var i: usize = 0;
    while (i < l.len) : (i += 1) {
        if (l[i] == '\\' and i + 1 < l.len) {
            i += 1;
            continue;
        }
        if (l[i] != q) continue;
        if (open_pos) |op| {
            if (cur_col <= i) {
                const s = if (inner) op + 1 else op;
                const e = if (inner) i else i + 1;
                return .{ .start = .{ .line = line, .col = s }, .end = .{ .line = line, .col = e } };
            }
            open_pos = null;
        } else {
            open_pos = i;
        }
    }
    return null;
}

fn findPairObject(ed: *const Editor, open: u8, close: u8, inner: bool) ?Range {
    // Find enclosing `open` walking backwards (up to 500 lines), then matching `close` forwards.
    const max_scan: usize = 500;
    const total = ed.buf.lineCount();
    const min_line = ed.cursor.line -| max_scan;
    const max_line = @min(ed.cursor.line + max_scan, total - 1);

    var open_pos: ?Pos = null;
    const cur_l = ed.buf.line(ed.cursor.line);
    if (ed.cursor.col < cur_l.len and cur_l[ed.cursor.col] == open) {
        open_pos = ed.cursor;
    } else {
        var depth: usize = 0;
        var ln: usize = ed.cursor.line;
        var col: usize = @min(ed.cursor.col, cur_l.len);
        // If cursor sits right on `close`, start scanning before it.
        while (true) {
            const l = ed.buf.line(ln);
            var j = col;
            while (j > 0) {
                j -= 1;
                if (l[j] == close) {
                    depth += 1;
                } else if (l[j] == open) {
                    if (depth == 0) {
                        open_pos = .{ .line = ln, .col = j };
                        break;
                    }
                    depth -= 1;
                }
            }
            if (open_pos != null or ln == min_line) break;
            ln -= 1;
            col = ed.buf.line(ln).len;
        }
    }
    const op = open_pos orelse return null;

    // Now scan forward from `op` for the matching `close`.
    var depth: usize = 0;
    var ln = op.line;
    var start_c = op.col + 1;
    while (ln <= max_line) : (ln += 1) {
        const l = ed.buf.line(ln);
        var j = start_c;
        while (j < l.len) : (j += 1) {
            if (l[j] == open) {
                depth += 1;
            } else if (l[j] == close) {
                if (depth == 0) {
                    const s: Pos = if (inner) .{ .line = op.line, .col = op.col + 1 } else op;
                    const e: Pos = if (inner) .{ .line = ln, .col = j } else .{ .line = ln, .col = j + 1 };
                    return .{ .start = s, .end = e };
                }
                depth -= 1;
            }
        }
        start_c = 0;
    }
    return null;
}

// ───────────── Unit Tests ─────────────

const testing = std.testing;

fn makeEd(src: []const u8) !Editor {
    var ed = try Editor.init(testing.allocator);
    errdefer ed.deinit();
    if (src.len > 0) {
        try ed.insertText(src);
        ed.markSaved();
        ed.setCursor(.{}, false);
    }
    return ed;
}

fn kchar(ch: u8) Key {
    return .{ .codepoint = ch };
}

fn feed(st: *State, ed: *Editor, seq: []const u8) !void {
    for (seq) |ch| {
        const s = [_]u8{ch};
        const out = try st.handleKey(testing.allocator, ed, .{ .codepoint = ch, .text = &s }, 20, false);
        switch (out) {
            .yank => |y| testing.allocator.free(y.text),
            .pass_through => try ed.typeText(&s),
            else => {},
        }
    }
}

fn fullText(ed: *const Editor) ![]u8 {
    return ed.buf.copyRange(testing.allocator, .{}, ed.buf.endPos());
}

test "hjkl stays on current line and counts work" {
    var ed = try makeEd("abcd\nefgh\nijkl\nmnop");
    defer ed.deinit();
    var st: State = .{};

    try feed(&st, &ed, "hhhh");
    try testing.expectEqual(Pos{ .line = 0, .col = 0 }, ed.cursor);
    try feed(&st, &ed, "2l");
    try testing.expectEqual(Pos{ .line = 0, .col = 2 }, ed.cursor);
    try feed(&st, &ed, "10l");
    try testing.expectEqual(Pos{ .line = 0, .col = 4 }, ed.cursor);
    try feed(&st, &ed, "2j");
    try testing.expectEqual(@as(usize, 2), ed.cursor.line);
    try feed(&st, &ed, "k0");
    try testing.expectEqual(Pos{ .line = 1, .col = 0 }, ed.cursor);
    try feed(&st, &ed, "$");
    try testing.expectEqual(Pos{ .line = 1, .col = 4 }, ed.cursor);
    try feed(&st, &ed, "G");
    try testing.expectEqual(@as(usize, 3), ed.cursor.line);
    try feed(&st, &ed, "gg");
    try testing.expectEqual(@as(usize, 0), ed.cursor.line);
    try feed(&st, &ed, "3G");
    try testing.expectEqual(@as(usize, 2), ed.cursor.line);
}

test "word motions: w, b, e, dw vs cw" {
    var ed = try makeEd("one two three");
    defer ed.deinit();
    var st: State = .{};

    try feed(&st, &ed, "w");
    try testing.expectEqual(Pos{ .line = 0, .col = 4 }, ed.cursor);
    try feed(&st, &ed, "e");
    try testing.expectEqual(Pos{ .line = 0, .col = 6 }, ed.cursor);
    try feed(&st, &ed, "b");
    try testing.expectEqual(Pos{ .line = 0, .col = 4 }, ed.cursor);

    // `dw` removes the trailing space too.
    try feed(&st, &ed, "dw");
    const after_dw = try fullText(&ed);
    defer testing.allocator.free(after_dw);
    try testing.expectEqualStrings("one three", after_dw);

    // `cw` keeps the space before the next word and enters Insert mode.
    try feed(&st, &ed, "0cw");
    try testing.expectEqual(Mode.insert, st.mode);
    const after_cw = try fullText(&ed);
    defer testing.allocator.free(after_cw);
    try testing.expectEqualStrings(" three", after_cw);
}

test "dd, count-dd, EOF dd and >> / <<" {
    var ed = try makeEd("first\nsecond\nthird\nfourth");
    defer ed.deinit();
    var st: State = .{};

    try feed(&st, &ed, "2dd");
    const s1 = try fullText(&ed);
    defer testing.allocator.free(s1);
    try testing.expectEqualStrings("third\nfourth", s1);

    // Delete last line cleanly without leaving an empty trailing line.
    try feed(&st, &ed, "Gdd");
    const s2 = try fullText(&ed);
    defer testing.allocator.free(s2);
    try testing.expectEqualStrings("third", s2);

    // Indent and outdent.
    try feed(&st, &ed, ">>");
    try testing.expectEqualStrings("    third", ed.buf.line(0));
    try feed(&st, &ed, "<<");
    try testing.expectEqualStrings("third", ed.buf.line(0));
}

test "visual and visual-line modes with inclusive endpoints" {
    var ed = try makeEd("alpha\nbeta\ngamma");
    defer ed.deinit();
    var st: State = .{};

    // `v` + `l` + `l` + `d` deletes 3 chars ('a', 'l', 'p').
    try feed(&st, &ed, "vlld");
    try testing.expectEqual(Mode.normal, st.mode);
    try testing.expectEqualStrings("ha", ed.buf.line(0));

    // Visual moving backwards (`o` swap too).
    try feed(&st, &ed, "j$vh");
    try testing.expectEqual(Mode.visual, st.mode);
    try feed(&st, &ed, "d");
    try testing.expectEqualStrings("bet", ed.buf.line(1));

    // Visual Line: `V` + `j` + `>` indents two full lines.
    try feed(&st, &ed, "ggVj>");
    try testing.expectEqual(Mode.normal, st.mode);
    try testing.expectEqualStrings("    ha", ed.buf.line(0));
    try testing.expectEqualStrings("    bet", ed.buf.line(1));
    try testing.expectEqualStrings("gamma", ed.buf.line(2));
}

test "text objects: ciw, di\", ci(" {
    var ed = try makeEd("say(\"hello world\")");
    defer ed.deinit();
    var st: State = .{};

    // `di"` finds the quote pair on the line even from col 0.
    try feed(&st, &ed, "di\"");
    try testing.expectEqualStrings("say(\"\")", ed.buf.line(0));

    // `ci(` replaces inside parentheses and switches to Insert mode.
    try feed(&st, &ed, "ci(");
    try testing.expectEqual(Mode.insert, st.mode);
    try testing.expectEqualStrings("say()", ed.buf.line(0));
    try ed.typeText("ok");
    _ = try st.handleKey(testing.allocator, &ed, .{ .codepoint = Key.escape }, 20, false);
    try testing.expectEqual(Mode.normal, st.mode);
    try testing.expectEqualStrings("say(ok)", ed.buf.line(0));

    // `ciw` on "ok".
    try feed(&st, &ed, "ciw");
    try testing.expectEqual(Mode.insert, st.mode);
    try testing.expectEqualStrings("say()", ed.buf.line(0));
}

test "single-key edits: x, r, J, ~, O, o and Esc from insert" {
    var ed = try makeEd("  foo\n  bar");
    defer ed.deinit();
    var st: State = .{};

    // `x` never joins lines at end of line.
    try feed(&st, &ed, "$x");
    try testing.expectEqualStrings("  fo", ed.buf.line(0));
    try testing.expectEqual(@as(usize, 2), ed.buf.lineCount());

    // `J` joins with single space.
    try feed(&st, &ed, "J");
    try testing.expectEqual(@as(usize, 1), ed.buf.lineCount());
    try testing.expectEqualStrings("  fo bar", ed.buf.line(0));

    // `^` + `r` + `X` replaces 'f' with 'X'.
    try feed(&st, &ed, "^rX");
    try testing.expectEqualStrings("  Xo bar", ed.buf.line(0));

    // `~` flips case of 'X' -> 'x'.
    try feed(&st, &ed, "~");
    try testing.expectEqualStrings("  xo bar", ed.buf.line(0));

    // `O` opens indented line above in Insert mode.
    try feed(&st, &ed, "O");
    try testing.expectEqual(Mode.insert, st.mode);
    try testing.expectEqual(Pos{ .line = 0, .col = 2 }, ed.cursor);
    try ed.typeText("top");
    _ = try st.handleKey(testing.allocator, &ed, .{ .codepoint = Key.escape }, 20, false);
    try testing.expectEqual(Mode.normal, st.mode);
    try testing.expectEqualStrings("  top", ed.buf.line(0));
    try testing.expectEqualStrings("  xo bar", ed.buf.line(1));
}

test "f/t find on line, % bracket jump, and locked buffer" {
    var ed = try makeEd("fn f(a, b) {}");
    defer ed.deinit();
    var st: State = .{};

    try feed(&st, &ed, "f(");
    try testing.expectEqual(@as(usize, 4), ed.cursor.col);
    try feed(&st, &ed, "%");
    try testing.expectEqual(@as(usize, 9), ed.cursor.col);
    try feed(&st, &ed, "0dt(");
    try testing.expectEqualStrings("(a, b) {}", ed.buf.line(0));

    // Locked buffer refuses edits cleanly.
    const out = try st.handleKey(testing.allocator, &ed, kchar('i'), 20, true);
    try testing.expectEqual(Outcome.locked_edit, out);
    try testing.expectEqual(Mode.normal, st.mode);
}

test "change + insert typing undoes and redoes as a single step" {
    var ed = try makeEd("second \"old\" line");
    defer ed.deinit();
    var st: State = .{};

    try feed(&st, &ed, "ci\"NEW");
    _ = try st.handleKey(testing.allocator, &ed, .{ .codepoint = Key.escape }, 20, false);
    try testing.expectEqual(Mode.normal, st.mode);
    try testing.expectEqualStrings("second \"NEW\" line", ed.buf.line(0));

    try testing.expect(try ed.undo());
    try testing.expectEqualStrings("second \"old\" line", ed.buf.line(0));

    try testing.expect(try ed.redo());
    try testing.expectEqualStrings("second \"NEW\" line", ed.buf.line(0));
}
