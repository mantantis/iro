// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Mausmann. Additional terms (GPLv3 section 7) apply, see NOTICE.md.

//! iro in the terminal: drawing the screen, receiving keys and mouse input.
//!
//! The actual work on the text is done by the core (`src/editor.zig`). This
//! file only translates: key in, command to the core, picture out.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const iro = @import("iro");

const Editor = iro.Editor;
const Pos = iro.Pos;
const text = iro.text;
const fileio = iro.fileio;
const syntax = iro.syntax;
const Tree = iro.tree.Tree;
const config = iro.config;
const Lang = iro.lang.Lang;
const Cmd = config.Cmd;
const Key = vaxis.Key;
const draw_mod = @import("draw.zig");

pub const version = "0.5.0";
pub const logo_png = @embedFile("logo.png");

/// If iro crashes, the terminal is reset first. Otherwise an unusable window
/// would be left behind.
pub const panic = vaxis.Panic;

const Event = union(enum) {
    key_press: Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    /// The terminal's answer to a query for one of its colours.
    color_report: vaxis.Color.Report,
    paste_start,
    paste_end,
    /// Fires two seconds after a change the recovery file doesn't know yet.
    tick,
    /// Fires every ten seconds: has the wallpaper (and with it the terminal
    /// palette) changed?
    color_tick,
    /// The terminal window has the focus again: did another program change a
    /// file in the meantime?
    focus_in,
    /// The file index has found something new (comes from a worker thread).
    index_progress,
    /// SIGTERM or SIGHUP, or the terminal is gone: back up and leave.
    terminate,
};

const Loop = vaxis.Loop(Event);

pub const PromptKind = enum { search, save_as, open, goto_line, tree_new_file, tree_new_dir, tree_rename, confirm_quit, confirm_close, confirm_overwrite, confirm_guard, confirm_convert_utf8, confirm_trash, recover, confirm_replace_file, replace_find, replace_with, confirm_each, vim_cmd };

pub const Prompt = struct {
    kind: PromptKind,
    input: std.ArrayList(u8) = .empty,
};

pub fn toVaxisColor(c: config.ColorSpec) vaxis.Color {
    return switch (c) {
        .default => .default,
        .index => |i| .{ .index = i },
        .rgb => |rgb| .{ .rgb = rgb },
    };
}

/// One row in the search box: a command, an open tab, a file or a folder.
pub const PaletteItem = struct {
    name: []const u8,
    key: []const u8 = "",
    score: i32 = 0,
    /// Position in the unfiltered list; breaks ties between equal scores.
    order: u32 = 0,
    action: union(enum) {
        cmd: Cmd,
        tab: usize,
        /// Path relative to the search folder.
        file: []const u8,
        /// Full path of a folder.
        dir: []const u8,
        /// An earlier version of the current file.
        version: iro.history.Version,
        /// A matching line: position in the job's list.
        hit: usize,
    },
};

/// The search box can show five things: commands (Ctrl+P), files below the
/// tree's folder (Ctrl+O), folders from zoxide (Alt+Z), earlier versions of
/// the current file (Alt+R) or matching lines across the project (Alt+F).
pub const PaletteMode = enum { commands, files, dirs, versions, grep };

pub const Palette = struct {
    mode: PaletteMode,
    input: std.ArrayList(u8) = .empty,
    selected: usize = 0,
    top: usize = 0,
    /// Everything the box offers lives here until it closes.
    arena: std.heap.ArenaAllocator,
    all: []PaletteItem = &.{},
    /// What matches the current query, best first.
    shown: std.ArrayList(PaletteItem) = .empty,
    /// Has the query changed since `shown` was computed?
    stale: bool = true,
    /// Folder the file search runs under.
    base: []const u8 = "",
    /// Are entries missing because a limit kicked in?
    truncated: bool = false,

    // ── file search only ──
    /// The index being searched (owned by the app, not the box).
    idx: ?*iro.index.Index = null,
    /// Which search scopes exist (project/folder, home) and which one applies.
    scopes: [2]Scope = undefined,
    n_scopes: usize = 0,
    scope: usize = 0,
    /// All matches for query `hits_query`, computed over `hits_n` entries.
    hits: std.ArrayList(iro.search.Hit) = .empty,
    hits_query: std.ArrayList(u8) = .empty,
    hits_n: usize = std.math.maxInt(usize),
    hits_idx: ?*iro.index.Index = null,
    /// Are only approximate matches on top (typo forgiven)?
    typo: bool = false,
    /// Recently opened (relative to the search scope) and folder of the current
    /// file.
    recent_rel: []const []const u8 = &.{},
    near: []const u8 = "",
    /// Folder of the current file (or of the tree), full path.
    here: []const u8 = "",
    last_rank: ?Io.Timestamp = null,

    // ── project search only ──
    /// What is searched: file list and unsaved text, as of opening the box.
    project: ?*iro.grep.Project = null,
    /// The search for the current query.
    job: ?*iro.grep.Job = null,
    /// The one before it. Its matches stay visible until the current one has
    /// something to show, so the list does not flicker while typing.
    old_job: ?*iro.grep.Job = null,
    /// `shown` was built from this many matches of `shown_job`.
    shown_job: ?*iro.grep.Job = null,
    /// The query was filled in, not typed: the first key replaces it.
    prefilled: bool = false,
    /// Reopened: select this match again as soon as it is there.
    want_sel: usize = 0,
    /// Enter came before the first match: open it when it arrives.
    enter_pending: bool = false,
    /// Why the regex cannot be used, empty if it can.
    pattern_err: []const u8 = "",
};

/// One search scope of the file search.
pub const Scope = struct {
    root: []const u8,
    kind: enum { project, folder, home },
};

/// An open file with everything that belongs to it. Every tab is a `Doc`.
pub const Doc = struct {
    ed: Editor,
    meta: fileio.Meta = .{},
    /// Full path of the file. `null`: not named yet.
    path: ?[]u8 = null,
    /// Fixed name for a tab without a file (the help page).
    title: ?[]const u8 = null,
    /// Read-only: nothing in it can be changed (the help page, --view, etc.).
    read_only: bool = false,
    /// Explicitly opened read-only via `-v` / `--view`.
    view_only: bool = false,

    top_line: usize = 0,
    /// With soft wrap: the view starts this many rows into `top_line`. Only
    /// needed for a line taller than the screen, otherwise 0.
    top_seg: usize = 0,
    left_col: usize = 0,
    /// Should the view follow the cursor? Not while scrolling with the mouse
    /// wheel.
    follow: bool = true,
    /// Opened at a line from the command line: light it up once on show.
    start_flash: bool = false,

    /// Language for syntax colours. `null`: no colours.
    lang: ?*const syntax.Lang = null,
    /// State at the start of each line (inside a block comment? inside a long
    /// string?).
    syn_states: std.ArrayList(syntax.State) = .empty,
    /// This many entries of `syn_states` are still valid.
    syn_valid: usize = 0,

    swap_path: ?[]u8 = null,
    swapped_rev: u64 = 0,
    /// Random identifier for the backup while the file has no name.
    scratch_id: u64 = 0,
    /// Back up to RAM only while unnamed: text piped in may be a secret
    /// (`pass show | iro -`).
    ram_backup: bool = false,

    /// The file as it is in the last git commit (`null`: not in git).
    git_raw: ?[]u8 = null,
    /// Its lines; they point into `git_raw`.
    git_base: ?[][]const u8 = null,
    /// Mark per line for the git gutter, matching text revision `git_rev`.
    git_marks: std.ArrayList(iro.gitdiff.Mark) = .empty,
    git_rev: u64 = std.math.maxInt(u64),
    /// Content of a recovery file found, while the question is pending.
    recover_text: ?[]u8 = null,
    /// Has it been checked whether anything is left over from a crash? Until
    /// then nobody may touch the recovery file.
    recover_checked: bool = false,
    /// Lock on the file while this tab has it open, so a second iro notices.
    /// It is an `flock`: if iro dies, the kernel lets go by itself.
    lock_fd: ?std.os.linux.fd_t = null,
    lock_path: ?[:0]u8 = null,
    /// Another iro already has this file open (its PID, 0 if unknown). This
    /// tab is then read-only and leaves the other one's backup alone.
    foreign: ?u32 = null,
    /// Disk state of an outside change already reported for this tab, so the
    /// warning comes once and not on every return to iro.
    outside_seen: @FieldType(fileio.Meta, "disk") = null,
    /// The file has vanished from disk, and iro has said so.
    gone_noted: bool = false,

    /// Takes ownership of `ed` and `path`. If creation fails, both still belong to the caller.
    fn create(gpa: Allocator, ed: Editor, meta: fileio.Meta, path: ?[]u8) Allocator.Error!*Doc {
        const self = try gpa.create(Doc);
        self.* = .{ .ed = ed, .meta = meta, .path = path, .read_only = meta.encoding != .utf8 };
        return self;
    }

    fn destroy(self: *Doc, gpa: Allocator) void {
        self.unlock(gpa);
        self.ed.deinit();
        if (self.path) |p| gpa.free(p);
        self.syn_states.deinit(gpa);
        if (self.swap_path) |p| gpa.free(p);
        if (self.recover_text) |t| gpa.free(t);
        if (self.git_base) |b| gpa.free(b);
        if (self.git_raw) |r| gpa.free(r);
        self.git_marks.deinit(gpa);
        gpa.destroy(self);
    }

    fn unlock(self: *Doc, gpa: Allocator) void {
        const linux = std.os.linux;
        const fd = self.lock_fd orelse return;
        // Remove the file before letting go: whoever opens it next creates a
        // fresh one instead of locking a file that is about to vanish.
        if (self.lock_path) |p| {
            _ = linux.unlink(p.ptr);
            gpa.free(p);
        }
        _ = linux.close(fd);
        self.lock_fd = null;
        self.lock_path = null;
    }

    pub fn name(self: *const Doc, lang: iro.lang.Lang) []const u8 {
        if (self.path) |p| return std.fs.path.basename(p);
        return self.title orelse (if (lang == .en) "untitled" else "unbenannt");
    }

    /// Empty, unnamed, untouched: such a tab may be replaced when opening a
    /// file.
    pub fn pristine(self: *const Doc) bool {
        return self.path == null and !self.ed.isModified() and
            self.ed.buf.lineCount() == 1 and self.ed.buf.line(0).len == 0;
    }
};

pub const TabSpan = struct { x0: u16, x1: u16, index: usize };

pub const scroll_margin = 3;
const wheel_lines = 3;

pub const App = struct {
    gpa: Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,

    /// All open files, in tab order.
    docs: std.ArrayList(*Doc) = .empty,
    cur: usize = 0,
    /// The file in the front tab. Always points to `docs.items[cur]`.
    d: *Doc,
    /// Hint bar above the status line: shows which keys do something right now.
    /// F1 toggles it, and the choice is remembered.
    hints_on: bool = true,
    /// Height of the hint bar at the last draw (0 or 1).
    hints_h: usize = 0,
    /// Height of the tab bar at the last draw: 1 as soon as more than one file is open.
    tabs_h: usize = 0,
    /// Where each tab sits in the bar, for mouse clicks. Valid until the next draw.
    tab_spans: []const TabSpan = &.{},

    /// Dimensions of the text area at the last draw, for mouse and page-wise
    /// scrolling.
    text_h: usize = 1,
    text_w: usize = 1,
    gutter_w: usize = 4,

    prompt: ?Prompt = null,
    /// iro came back into focus while a prompt was open. The files are looked
    /// at once it closes: reloading under an open prompt (replace one by one,
    /// a question about this very text) would leave it pointing at old text.
    outside_pending: bool = false,
    /// The command palette, while it is open.
    palette: ?Palette = null,
    /// Where the palette list was last drawn, for mouse clicks.
    pal_box: struct { x0: u16 = 0, x1: u16 = 0, y0: u16 = 0, y1: u16 = 0, x: u16 = 0, y: u16 = 0, w: u16 = 0, rows: u16 = 0 } = .{},
    search_origin: Pos = .{},
    last_search: std.ArrayList(u8) = .empty,
    /// Interpret the search / replace pattern as a POSIX Extended Regex (`Alt+R`).
    search_regex: bool = false,
    /// Last project search: query, folder, and which match was opened. The list
    /// keeps its order, so going through it one by one works.
    grep_query: std.ArrayList(u8) = .empty,
    grep_sel: usize = 0,
    grep_root: ?[]u8 = null,
    /// Abandoned searches whose workers have not all left yet.
    grep_retired: std.ArrayList(*iro.grep.Job) = .empty,
    /// What is still pending after a successful save.
    after_save: enum { stay, quit, close } = .stay,
    /// Did the last save succeed?
    save_ok: bool = false,
    should_quit: bool = false,
    /// "Save as" onto an existing file: the path, while the confirmation is
    /// pending.
    pending_save_as: ?[]u8 = null,
    /// Config Guard warning while waiting for confirmation to save anyway.
    guard_tool: []const u8 = "",
    guard_err: ?[]u8 = null,
    /// Whether the save that the Config Guard question interrupted had
    /// already been allowed to overwrite a changed file or convert to UTF-8.
    guard_overwrite: bool = false,
    guard_convert_utf8: bool = false,
    /// Save flags carried across the UTF-8 conversion and overwrite prompts.
    convert_overwrite: bool = false,
    overwrite_convert_utf8: bool = false,
    /// Find and replace: what is searched for, what it is replaced with and how
    /// many replacements so far.
    replace_needle: std.ArrayList(u8) = .empty,
    replace_with: std.ArrayList(u8) = .empty,
    replace_count: usize = 0,
    replace_pos: Pos = .{},
    replace_match: ?iro.regex.Match = null,
    replace_match_line: usize = 0,

    /// The file tree on the left. Only read when first shown.
    tree: ?Tree = null,
    tree_visible: bool = false,
    /// Where do keys go: to the text or to the tree?
    focus: enum { text, tree } = .text,
    /// Width of the tree including the separator at the last draw. 0: not
    /// visible.
    tree_w: usize = 0,
    tree_top: usize = 0,
    /// Should the tree follow the selection? Not while scrolling with the mouse
    /// wheel.
    tree_follow: bool = true,
    /// Is the cursor currently resting on the `↑ folder` header row of the tree?
    tree_on_header: bool = false,
    /// What the open tree prompt is about: the folder where something new is
    /// created, or the entry being renamed or trashed.
    tree_target: ?[]u8 = null,
    /// If iro was started with a folder, it is the root of the tree.
    start_dir: ?[]u8 = null,
    /// Blade (text only) or Forge (tree, minimap, git). Alt+G switches.
    gear: config.Gear = .forge,
    /// Startup with a gear from the command line: nothing shifts it yet.
    gear_held: bool = false,
    /// UI language, and the system's for `language = "auto"`.
    lang: Lang = .de,
    sys_lang: Lang = .de,
    /// State of the optional Vim modal editing mode (`cfg.vim_mode`).
    vim: iro.vim.State = .{},

    msg_buf: [240]u8 = undefined,
    msg_len: usize = 0,
    msg_bad: bool = false,

    clipboard: std.ArrayList(u8) = .empty,
    /// Does `clipboard` hold a whole line (Ctrl+C/X without a selection)? Then
    /// Ctrl+V inserts it as its own line above the current one.
    clip_is_line: bool = false,
    pasting: bool = false,
    paste_buf: std.ArrayList(u8) = .empty,

    dragging: bool = false,
    /// Is the scrollbar or the minimap currently being dragged?
    scroll_drag: bool = false,
    scroll_w: usize = 0,
    minimap_w: usize = 0,
    minimap_forced: bool = false,
    minimap_drag: bool = false,
    flash_line: ?usize = null,
    flash_frames: u8 = 0,
    tree_anim_w: usize = 0,
    /// Word completion (Ctrl+Space / Alt+Space).
    comp_open: bool = false,
    comp_sel: usize = 0,
    comp_prefix_len: usize = 0,
    /// Split view (Alt+V): a second viewport next to the active one.
    split_on: bool = false,
    split_right_active: bool = false,
    /// The tab shown in the other half of the split view. A pointer, not a
    /// position: opening and closing tabs shifts the positions of the others.
    /// `null` (or a tab that is gone): the front tab.
    split_other: ?*Doc = null,
    split_other_top: usize = 0,
    split_other_seg: usize = 0,
    split_x: usize = 0,
    split_div_col: usize = 0,
    /// Underline search matches in the text until Esc clears them.
    show_hits: bool = false,
    /// Main menu (Esc/F10): open? Which entry is selected?
    menu_open: bool = false,
    menu_sel: usize = 0,
    /// Where the menu entries were last drawn, for the mouse: row of entry 0,
    /// left and right edge of the card.
    menu_box: struct { x0: u16 = 0, x1: u16 = 0, y0: u16 = 0, y1: u16 = 0, first_row: u16 = 0 } = .{},
    /// About (F9) while the card is open, including the decryption clocks.
    about: ?iro.about.Reveal = null,
    /// Settings page: open? Selected entry, first visible row, is it waiting
    /// for a new key?
    settings_open: bool = false,
    set_sel: usize = 0,
    set_top: usize = 0,
    set_capture: bool = false,
    /// Health check card (command palette → Health check).
    health_open: bool = false,
    health_top: usize = 0,
    /// Where card and list were last drawn, for the mouse.
    set_box: struct { x0: u16 = 0, x1: u16 = 0, y0: u16 = 0, y1: u16 = 0, list_y: u16 = 0, list_h: u16 = 0 } = .{},
    /// What was chosen on the settings page (= content of gewaehlt.lua).
    chosen: iro.settings.Chosen = .{},
    /// File indexes per search scope, so the next Ctrl+O shows results at once.
    /// Most recently used first.
    indexes: [3]?*iro.index.Index = @splat(null),
    /// Is a background refresh running? It replaces the old index of the same
    /// root once it has finished.
    refresh: ?*iro.index.Index = null,
    /// Recently opened files (full paths), newest first.
    recent: std.ArrayList([]u8) = .empty,
    /// Remembered cursor positions per file (`~/.local/state/iro/positions`).
    positions: iro.positions.PosLog = .{},
    loop: ?*Loop = null,
    /// Explicitly chosen search folder (folder at start, zoxide jump).
    search_dir: ?[]u8 = null,
    /// Terminal colours, if the terminal reveals them. iro computes the cursor
    /// line, selection and indent guides from them.
    term_bg: ?[3]u8 = null,
    term_fg: ?[3]u8 = null,
    accent_rgb: ?[3]u8 = null,
    /// Is the recovery timer running? Only while there is something to back up.
    swap_armed: bool = false,
    last_click: ?struct { at: Io.Timestamp, pos: Pos, count: u8 } = null,

    cfg: config.Config = .{},
    logo_img: ?vaxis.Image = null,
    showing_logo: bool = false,
    frame: std.heap.ArenaAllocator,

    fn deinit(self: *App) void {
        const gpa = self.gpa;
        for (self.docs.items) |doc| doc.destroy(gpa);
        self.docs.deinit(gpa);
        if (self.prompt) |*p| p.input.deinit(gpa);
        self.closePalette();
        self.last_search.deinit(gpa);
        self.replace_needle.deinit(gpa);
        self.replace_with.deinit(gpa);
        if (self.pending_save_as) |p| gpa.free(p);
        if (self.guard_err) |e| gpa.free(e);
        self.clipboard.deinit(gpa);
        self.paste_buf.deinit(gpa);
        if (self.tree) |*t| t.deinit();
        if (self.start_dir) |d| gpa.free(d);
        if (self.tree_target) |t| gpa.free(t);
        if (self.about) |*a| a.deinit(gpa);
        self.chosen.deinit(gpa);
        self.stopIndexes();
        for (self.recent.items) |r| gpa.free(r);
        self.recent.deinit(gpa);
        self.positions.deinit(gpa);
        if (self.search_dir) |d| gpa.free(d);
        self.grep_query.deinit(gpa);
        if (self.grep_root) |r| gpa.free(r);
        self.grep_retired.deinit(gpa);
        self.cfg.deinit(gpa);
        self.frame.deinit();
    }

    /// Stops all file index and project search workers. Runs before the event loop shuts down,
    /// because the workers report progress into it.
    fn stopIndexes(self: *App) void {
        if (self.palette) |*p| {
            p.idx = null;
            p.hits_idx = null;
            self.dropGrep(p);
        }
        for (self.grep_retired.items) |job| job.deinit();
        self.grep_retired.clearRetainingCapacity();
        for (&self.indexes) |*slot| if (slot.*) |idx| {
            idx.deinit();
            slot.* = null;
        };
        if (self.refresh) |r| r.deinit();
        self.refresh = null;
    }

    /// Colour of normal text (for most themes: the terminal's).
    pub fn textColor(self: *const App) vaxis.Color {
        return toVaxisColor(self.cfg.theme.text);
    }

    pub fn accentColor(self: *const App) vaxis.Color {
        return toVaxisColor(self.cfg.theme.akzent);
    }

    pub fn pinkColor(self: *const App) vaxis.Color {
        return toVaxisColor(self.cfg.theme.tasten);
    }

    pub fn warnColor(self: *const App) vaxis.Color {
        return toVaxisColor(self.cfg.theme.warnung);
    }

    pub fn badColor(self: *const App) vaxis.Color {
        return toVaxisColor(self.cfg.theme.fehler);
    }

    /// Formatted text in the UI language, in `arena`.
    fn pickFmt(self: *const App, arena: Allocator, comptime de: []const u8, comptime en: []const u8, args: anytype) []const u8 {
        return (if (self.lang == .en) std.fmt.allocPrint(arena, en, args) else std.fmt.allocPrint(arena, de, args)) catch "";
    }

    /// How long ago, for a span in nanoseconds: "vor 12 Min." / "12 min ago".
    fn agoText(self: *const App, arena: Allocator, ns: i96) []const u8 {
        const s: u64 = @intCast(@max(@divTrunc(ns, std.time.ns_per_s), 0));
        if (s < 60) return self.pick("gerade eben", "just now");
        const m = s / 60;
        if (m < 60) return self.pickFmt(arena, "vor {d} Min.", "{d} min ago", .{m});
        const h = m / 60;
        if (h < 24) return self.pickFmt(arena, "vor {d} Std.", "{d} h ago", .{h});
        const days = h / 24;
        if (days == 1) return self.pick("vor 1 Tag", "1 day ago");
        return self.pickFmt(arena, "vor {d} Tagen", "{d} days ago", .{days});
    }

    /// Short text in the UI language.
    fn pick(self: *const App, de: []const u8, en: []const u8) []const u8 {
        return if (self.lang == .en) en else de;
    }

    fn sayOom(self: *App) void {
        self.say(true, "Zu wenig Speicher", "Not enough memory", .{});
    }

    /// "Yes" in a prompt: J in German, Y in English. Only the letter currently
    /// shown counts.
    fn yes(self: *const App, key: vaxis.Key) bool {
        return letter(key, if (self.lang == .en) 'y' else 'j');
    }

    /// "Discard": V in German, D in English.
    fn discard(self: *const App, key: vaxis.Key) bool {
        return letter(key, if (self.lang == .en) 'd' else 'v');
    }

    /// "Cancel": A in German, C in English.
    fn cancel(self: *const App, key: vaxis.Key) bool {
        return letter(key, if (self.lang == .en) 'c' else 'a');
    }

    /// A letter answering a question. The questions show it in capitals, so
    /// Shift and Caps Lock count as well; with Ctrl, Alt or Super it is a
    /// shortcut, not an answer.
    fn letter(key: vaxis.Key, c: u8) bool {
        const m = key.mods;
        if (m.ctrl or m.alt or m.super or m.hyper or m.meta) return false;
        const upper: u21 = std.ascii.toUpper(c);
        if (key.codepoint == c or key.codepoint == upper) return true;
        if (key.shifted_codepoint) |s| if (s == upper) return true;
        if (key.text) |txt| return txt.len == 1 and std.ascii.toLower(txt[0]) == c;
        return false;
    }

    /// Message in the UI language. The compiler checks both versions.
    fn say(self: *App, is_bad: bool, comptime de: []const u8, comptime en: []const u8, args: anytype) void {
        switch (self.lang) {
            .de => self.setMsg(is_bad, de, args),
            .en => self.setMsg(is_bad, en, args),
        }
    }

    /// Like `say`, but into a buffer (for messages that appear later).
    fn tr(self: *const App, buf: []u8, comptime de: []const u8, comptime en: []const u8, args: anytype) []const u8 {
        return switch (self.lang) {
            .de => std.fmt.bufPrint(buf, de, args),
            .en => std.fmt.bufPrint(buf, en, args),
        } catch "";
    }

    fn setMsg(self: *App, is_bad: bool, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..self.msg_buf.len];
        self.msg_len = out.len;
        // Don't cut in the middle of a character.
        while (self.msg_len > 0 and !std.unicode.utf8ValidateSlice(self.msg_buf[0..self.msg_len])) self.msg_len -= 1;
        // Messages contain file names and output of other programs. Control
        // characters, reversed reading direction and invisible characters have
        // no place in the status line.
        self.msg_len = text.neutralize(self.msg_buf[0..self.msg_len]).len;
        self.msg_bad = is_bad;
    }

    pub fn fileName(self: *const App) []const u8 {
        return self.d.name(self.lang);
    }

    // ───────────── Syntax colours ─────────────

    fn detectLang(self: *App) void {
        if (self.d.path == null and self.d.title != null) return;
        const buf = &self.d.ed.buf;
        var lang = syntax.detect(self.d.path orelse "", buf.line(0));
        if (lang == null and self.d.path == null) {
            // Piped input has no file name: inspect the first lines for a diff
            // header (`git show`), systemd section (`systemctl cat`) or JSON.
            const limit = @min(buf.lineCount(), 32);
            var i: usize = 0;
            while (i < limit) : (i += 1) {
                const l = buf.line(i);
                if (std.mem.startsWith(u8, l, "diff --git ")) {
                    lang = syntax.detect("", l);
                    break;
                }
                const trimmed = std.mem.trim(u8, l, " \t");
                if (trimmed.len > 0 and i > 0) {
                    lang = syntax.detect("", trimmed);
                    if (lang != null) break;
                }
            }
        }
        self.d.lang = lang;
        self.d.syn_valid = 0;
    }

    /// Makes sure the line-start state is computed up to `upto`. Computation
    /// starts at the first changed line only.
    pub fn syncSyntax(self: *App, upto: usize, arena: Allocator) void {
        const lang = self.d.lang orelse return;
        const ed = &self.d.ed;
        const none = std.math.maxInt(usize);
        if (ed.dirty_from != none) {
            self.d.syn_valid = @min(self.d.syn_valid, ed.dirty_from + 1);
            ed.dirty_from = none;
        }
        const need = @min(upto + 1, ed.buf.lineCount());
        if (self.d.syn_states.items.len < need) {
            self.d.syn_states.resize(self.gpa, need) catch {
                self.d.lang = null; // better no colours than wrong ones
                return;
            };
        }
        const states = self.d.syn_states.items;
        if (self.d.syn_valid == 0) {
            states[0] = syntax.normal_state;
            self.d.syn_valid = 1;
        }
        while (self.d.syn_valid < need) : (self.d.syn_valid += 1) {
            const l = ed.buf.line(self.d.syn_valid - 1);
            const scratch = arena.alloc(syntax.Kind, l.len) catch {
                self.d.lang = null;
                return;
            };
            states[self.d.syn_valid] = syntax.highlightLine(lang, l, states[self.d.syn_valid - 1], scratch);
        }
    }

    pub fn kindStyle(self: *const App, kind: syntax.Kind) vaxis.Style {
        const t = self.cfg.theme;
        return switch (kind) {
            .normal => .{ .fg = toVaxisColor(t.text) },
            .comment => .{ .fg = toVaxisColor(t.kommentar), .italic = true },
            .string => .{ .fg = toVaxisColor(t.zeichenkette) },
            .number => .{ .fg = toVaxisColor(t.zahl) },
            .keyword => .{ .fg = toVaxisColor(t.befehlswort) },
            .key => .{ .fg = toVaxisColor(t.schluessel) },
            .heading => .{ .fg = toVaxisColor(t.ueberschrift), .bold = true },
            .added => .{ .fg = toVaxisColor(t.git_neu) },
            .removed => .{ .fg = toVaxisColor(t.git_weg) },
        };
    }

    // ───────────── Colours from the terminal ─────────────

    /// Asks the terminal for its background, foreground and accent colours. The
    /// answers arrive as events. Terminals that don't support this simply stay
    /// silent; the plain look remains.
    fn queryColors(self: *App) void {
        const w = self.tty.writer();
        self.vx.queryColor(w, .bg) catch {};
        self.vx.queryColor(w, .fg) catch {};
        switch (self.cfg.theme.akzent) {
            .index => |i| self.vx.queryColor(w, .{ .index = i }) catch {},
            else => {},
        }
    }

    /// Stores a colour answer. Returns whether anything changed.
    fn onColorReport(self: *App, r: vaxis.Color.Report) bool {
        const slot: *?[3]u8 = switch (r.kind) {
            .bg => &self.term_bg,
            .fg => &self.term_fg,
            .index => |i| blk: {
                switch (self.cfg.theme.akzent) {
                    .index => |a| if (a == i) break :blk &self.accent_rgb,
                    else => {},
                }
                return false;
            },
            .cursor => return false,
        };
        if (slot.*) |old| {
            if (std.mem.eql(u8, &old, &r.value)) return false;
        }
        slot.* = r.value;
        return true;
    }

    /// Blends two colours: `percent` percent of `b` into `a`.
    pub fn mix(a: [3]u8, b: [3]u8, percent: u32) vaxis.Color {
        var out: [3]u8 = undefined;
        for (&out, a, b) |*o, x, y| {
            o.* = @intCast((@as(u32, x) * (100 - percent) + @as(u32, y) * percent) / 100);
        }
        return .{ .rgb = out };
    }

    pub fn accentRgb(self: *const App) ?[3]u8 {
        return switch (self.cfg.theme.akzent) {
            .rgb => |c| c,
            .index => self.accent_rgb,
            .default => self.term_fg,
        };
    }

    /// Background of the cursor line: a touch lighter (or darker) than the
    /// background. `null`: no highlight.
    pub fn cursorLineBg(self: *const App) ?vaxis.Color {
        return switch (self.cfg.theme.cursorzeile) {
            .off => null,
            .color => |c| toVaxisColor(c),
            .auto => mix(self.term_bg orelse return null, self.term_fg orelse return null, 18),
        };
    }

    /// Background of selected text. `null`: invert colours as before.
    pub fn selectionBg(self: *const App) ?vaxis.Color {
        return switch (self.cfg.theme.auswahl) {
            .off => null,
            .color => |c| toVaxisColor(c),
            .auto => mix(self.term_bg orelse return null, self.accentRgb() orelse return null, 36),
        };
    }

    /// Style for everything subtle: indent guides, scrollbar, minimap.
    pub fn faintStyle(self: *const App) vaxis.Style {
        const bg = self.term_bg orelse return .{ .dim = true };
        const fg = self.term_fg orelse return .{ .dim = true };
        return .{ .fg = mix(bg, fg, 28) };
    }

    /// What is currently being searched for (for underlining all matches).
    pub fn activeNeedle(self: *const App) []const u8 {
        if (self.prompt) |p| switch (p.kind) {
            .search, .replace_find => return p.input.items,
            .replace_with, .confirm_each => return self.replace_needle.items,
            else => {},
        };
        return if (self.show_hits) self.last_search.items else "";
    }

    // ───────────── Git gutter ─────────────

    /// Fetches the file as it is in the last commit. Only git's object store is
    /// read (`cat-file`), so no filters or hooks of the repository run. Without
    /// git or without a commit there is simply no gutter.
    fn loadGitBase(self: *App, d: *Doc) void {
        self.loadGitBaseMode(d, false);
    }

    fn loadGitBaseMode(self: *App, d: *Doc, force: bool) void {
        const gpa = self.gpa;
        if (d.git_base) |b| gpa.free(b);
        if (d.git_raw) |r| gpa.free(r);
        d.git_base = null;
        d.git_raw = null;
        d.git_marks.clearRetainingCapacity();
        d.git_rev = std.math.maxInt(u64);
        if (!force and !self.gitWanted()) return;
        const path = d.path orelse return;
        const dir = std.fs.path.dirname(path) orelse return;
        const spec = std.fmt.allocPrint(gpa, "HEAD:./{s}", .{std.fs.path.basename(path)}) catch return;
        defer gpa.free(spec);
        const result = fileio.runHelper(
            gpa,
            self.io,
            &.{ "git", "--no-optional-locks", "-C", dir, "cat-file", "blob", spec },
            .limited(8 * 1024 * 1024),
            .limited(64 * 1024),
        ) catch return;
        gpa.free(result.stderr);
        const ok = result.term == .exited and result.term.exited == 0 and std.unicode.utf8ValidateSlice(result.stdout);
        if (!ok) return gpa.free(result.stdout);
        d.git_base = iro.gitdiff.splitLines(gpa, result.stdout) catch return gpa.free(result.stdout);
        d.git_raw = result.stdout;
    }

    /// Alt+N / Alt+P: jump to the next or previous git diff hunk in the file.
    fn jumpGitChange(self: *App, forward: bool) void {
        if (self.d.path == null) {
            return self.say(false, "Keine Git-Historie für diese Datei", "No git history for this file", .{});
        }
        if (self.d.git_base == null) {
            _ = self.upshiftToForge();
            self.msg_len = 0;
            if (self.d.git_base == null) self.loadGitBaseMode(self.d, true);
        }
        if (self.d.git_base == null) {
            return self.say(false, "Keine Git-Historie für diese Datei", "No git history for this file", .{});
        }
        self.syncGit(self.frame.allocator());
        const jump = (if (forward)
            iro.gitdiff.nextHunk(self.d.git_marks.items, self.d.ed.cursor.line)
        else
            iro.gitdiff.prevHunk(self.d.git_marks.items, self.d.ed.cursor.line)) orelse {
            return self.say(false, "Keine Änderungen seit dem letzten Commit", "No changes since the last commit", .{});
        };
        const line = @min(jump.line, self.d.ed.buf.lineCount() - 1);
        self.d.ed.setCursor(.{ .line = line, .col = text.indentLen(self.d.ed.buf.line(line)) }, false);
        self.d.follow = true;
        self.triggerFlash(line);
        if (jump.wrapped and jump.total > 1) {
            if (forward) {
                self.say(false, "Git-Änderung {d}/{d} (von vorn)", "Git change {d}/{d} (wrapped)", .{ jump.index, jump.total });
            } else {
                self.say(false, "Git-Änderung {d}/{d} (von hinten)", "Git change {d}/{d} (wrapped)", .{ jump.index, jump.total });
            }
        } else {
            self.say(false, "Git-Änderung {d}/{d}", "Git change {d}/{d}", .{ jump.index, jump.total });
        }
    }

    /// The git gutter exists only in Forge. Blade skips the git call.
    fn gitWanted(self: *const App) bool {
        return self.cfg.git_gutter and self.gear == .forge;
    }

    /// Recomputes the git gutter marks when the text has changed.
    pub fn syncGit(self: *App, arena: Allocator) void {
        const d = self.d;
        const base = d.git_base orelse return d.git_marks.clearRetainingCapacity();
        const n = d.ed.buf.lineCount();
        const rev = d.ed.revision();
        if (d.git_rev == rev and d.git_marks.items.len == n) return;
        d.git_rev = rev;
        d.git_marks.clearRetainingCapacity();
        // For huge files the comparison would be too expensive on every
        // keystroke.
        if (n > 100_000) return;
        const lines = arena.alloc([]const u8, n) catch return;
        for (lines, 0..) |*l, i| l.* = d.ed.buf.line(i);
        d.git_marks.resize(self.gpa, n) catch return;
        iro.gitdiff.marks(self.gpa, base, lines, d.git_marks.items) catch d.git_marks.clearRetainingCapacity();
    }

    // ───────────── Animations (0 W when idle) ─────────────

    fn triggerFlash(self: *App, line: usize) void {
        if (!self.cfg.animations or self.term_bg == null) return;
        self.flash_line = line;
        self.flash_frames = 6;
    }

    fn isAnimating(self: *const App) bool {
        if (!self.cfg.animations) return false;
        if (self.about) |*a| if (!a.done()) return true;
        return self.flash_frames > 0 or self.tree_anim_w > 0;
    }

    fn stepAnimation(self: *App) void {
        if (self.about) |*a| a.step();
        if (self.flash_frames > 0) {
            self.flash_frames -= 1;
            if (self.flash_frames == 0) self.flash_line = null;
        }
        if (self.tree_anim_w > 0) {
            const w = self.vx.window().width;
            if (!self.tree_visible or !self.cfg.animations or w < 50) {
                self.tree_anim_w = 0;
            } else {
                const target = std.math.clamp(w / 4, 22, 34);
                self.tree_anim_w += 6;
                if (self.tree_anim_w >= target) self.tree_anim_w = 0;
            }
        }
    }

    // ───────────── Settings (Lua) ─────────────

    fn configPath(self: *App, buf: []u8) ?[]const u8 {
        return if (self.env.get("XDG_CONFIG_HOME")) |x|
            std.fmt.bufPrint(buf, "{s}/iro/init.lua", .{x}) catch null
        else if (self.env.get("HOME")) |h|
            std.fmt.bufPrint(buf, "{s}/.config/iro/init.lua", .{h}) catch null
        else
            null;
    }

    /// The file the settings page writes to: next to init.lua.
    fn chosenPath(self: *App, buf: []u8) ?[]const u8 {
        var tmp: [Io.Dir.max_path_bytes]u8 = undefined;
        const init_path = self.configPath(&tmp) orelse return null;
        const dir = std.fs.path.dirname(init_path) orelse return null;
        return std.fmt.bufPrint(buf, "{s}/gewaehlt.lua", .{dir}) catch null;
    }

    /// Is `path` our own init.lua? Also via detours such as a symlink.
    fn isConfigFile(self: *App, path: []const u8) bool {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const cfg_path = self.configPath(&buf) orelse return false;
        if (std.mem.eql(u8, cfg_path, path)) return true;
        var real: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().realPathFile(self.io, cfg_path, &real) catch return false;
        return std.mem.eql(u8, real[0..n], path);
    }

    fn configureEditor(self: *const App, ed: *Editor) void {
        ed.tab_width = self.cfg.tab_width;
        if (self.cfg.soft_tabs) |s| ed.soft_tabs = s;
    }

    fn applyConfig(self: *App) void {
        self.lang = self.cfg.language orelse self.sys_lang;
        self.cfg.lang = self.lang;
        if (self.cfg.hints_on) |h| self.hints_on = h;
        for (self.docs.items) |doc| {
            self.configureEditor(&doc.ed);
            // The git gutter may have been switched on or off in the config.
            if (self.gitWanted() != (doc.git_base != null)) self.loadGitBase(doc);
        }
        self.accent_rgb = null;
        self.minimap_forced = false;
        self.closeComp();
        if (!self.cfg.animations) {
            self.flash_frames = 0;
            self.flash_line = null;
            self.tree_anim_w = 0;
        }
        if (!self.cfg.vim_mode) {
            self.vim = .{};
            for (self.docs.items) |doc| doc.ed.endGroup();
        }
        if (self.tree) |*t| {
            if (t.show_hidden != self.cfg.show_hidden) {
                t.show_hidden = self.cfg.show_hidden;
                t.refresh(self.io) catch {};
            }
        }
    }

    /// Reads gewaehlt.lua (clicks on the settings page) and init.lua (by hand)
    /// and stacks them; init.lua wins.
    fn loadConfig(self: *App, announce: bool) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = self.configPath(&buf) orelse {
            if (announce) self.say(true, "Kein Config-Ordner gefunden", "No config folder found", .{});
            return;
        };
        const cwd = Io.Dir.cwd();
        const limit: Io.Limit = .limited(1024 * 1024);
        const raw: ?[]u8 = cwd.readFileAlloc(self.io, path, self.gpa, limit) catch |err| switch (err) {
            error.FileNotFound => null,
            else => {
                self.say(true, "init.lua nicht lesbar ({s})", "init.lua not readable ({s})", .{@errorName(err)});
                return;
            },
        };
        defer if (raw) |r| self.gpa.free(r);
        var cbuf: [Io.Dir.max_path_bytes]u8 = undefined;
        const chosen_raw: ?[]u8 = if (self.chosenPath(&cbuf)) |cp|
            cwd.readFileAlloc(self.io, cp, self.gpa, limit) catch null
        else
            null;
        defer if (chosen_raw) |r| self.gpa.free(r);

        // The page remembers what was chosen even without Lua.
        if (iro.settings.Chosen.parse(self.gpa, chosen_raw orelse "")) |c| {
            self.chosen.deinit(self.gpa);
            self.chosen = c;
        } else |_| {}

        if (raw == null and chosen_raw == null) {
            if (announce) {
                var old = self.cfg;
                self.cfg = .{};
                old.deinit(self.gpa);
                self.applyConfig();
                self.say(false, "Standardeinstellungen aktiv (keine init.lua)", "Default settings active (no init.lua)", .{});
            }
            return;
        }

        var next = config.Config.loadLayered(self.gpa, chosen_raw, raw) catch {
            return self.say(true, "Zu wenig Speicher für init.lua", "Not enough memory for init.lua", .{});
        };
        // On a syntax or runtime error while reloading, the working settings are kept
        // so the mistake can be fixed in peace.
        if (announce and next.fatal_lua) {
            defer next.deinit(self.gpa);
            next.lang = self.lang;
            if (next.errText()) |m| self.setMsg(true, "{s}: {s}", .{ next.err_src, m });
            return;
        }
        var old = self.cfg;
        self.cfg = next;
        old.deinit(self.gpa);
        self.applyConfig();
        if (self.cfg.errText()) |m| {
            self.setMsg(true, "{s}: {s}", .{ self.cfg.err_src, m });
        } else if (announce) {
            self.say(false, "Einstellungen neu geladen", "Settings reloaded", .{});
        }
    }

    fn openConfigFile(self: *App) void {
        self.openConfigAtLine(0);
    }

    fn openConfigAtLine(self: *App, line_1based: u32) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = self.configPath(&buf) orelse return self.say(true, "Kein Config-Ordner gefunden", "No config folder found", .{});
        const cwd = Io.Dir.cwd();
        if (cwd.access(self.io, path, .{})) |_| {} else |_| {
            if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(self.io, dir) catch {};
            fileio.writeAtomic(self.io, cwd, path, config.defaultInitLua(self.lang)) catch |err| {
                return self.say(true, "Konnte init.lua nicht anlegen ({s})", "Could not create init.lua ({s})", .{@errorName(err)});
            };
        }
        const owned = self.gpa.dupe(u8, path) catch return self.sayOom();
        self.openPath(owned, false);
        if (line_1based > 0) {
            if (self.d.path) |dp| {
                if (samePath(self.io, dp, path)) {
                    self.d.ed.setCursor(.{ .line = line_1based - 1, .col = 0 }, false);
                    self.d.follow = true;
                    self.triggerFlash(self.d.ed.cursor.line);
                }
            }
        }
    }

    // ───────────── Help page ─────────────

    fn sayViewOnly(self: *App) void {
        self.say(false, "Nur zum Lesen (--view)", "Read-only (--view)", .{});
    }

    fn encodingReadOnly(self: *const App) bool {
        return self.d.read_only and !self.d.view_only and self.d.foreign == null and self.d.meta.encoding != .utf8;
    }

    fn sayEncodingReadOnly(self: *App) void {
        const enc = self.d.meta.encoding.label();
        self.say(true, "Nur zum Lesen ({s}, kein UTF-8). {s} wandelt in UTF-8 um.", "Read-only ({s}, not UTF-8). {s} converts to UTF-8.", .{ enc, self.cfg.keyLabel(.save) });
    }

    /// Blocks saving for tabs that must never be written (help page, `--view`,
    /// another iro holds the lock). Non-UTF-8 files may still be saved after
    /// explicit confirmation to convert to UTF-8.
    fn saveLocked(self: *App) bool {
        if (self.encodingReadOnly()) return false;
        return self.locked();
    }

    /// Is the front tab read-only? Then the status line says so right away, so
    /// nobody wonders why nothing happens.
    fn locked(self: *App) bool {
        if (!self.d.read_only) return false;
        if (self.d.foreign != null) {
            self.sayForeign();
            return true;
        }
        if (self.d.view_only) {
            self.sayViewOnly();
            return true;
        }
        if (self.d.meta.encoding != .utf8) {
            self.sayEncodingReadOnly();
            return true;
        }
        self.say(false, "Die Hilfe ist nur zum Lesen. {s} schließt sie.", "The help is read-only. {s} closes it.", .{self.cfg.keyLabel(.close_tab)});
        return true;
    }

    /// Opens the help as its own tab. The text is built fresh from the current
    /// key bindings, so it always shows what actually applies.
    fn openHelp(self: *App) void {
        const gpa = self.gpa;
        for (self.docs.items, 0..) |doc, i| {
            if (doc.title != null and doc.path == null) {
                self.switchTo(i);
                self.focus = .text;
                return;
            }
        }
        const txt = iro.help.generate(self.frame.allocator(), &self.cfg) catch return self.sayOom();
        const buf = iro.Buffer.fromBytes(gpa, txt) catch return self.sayOom();
        var ed = Editor.fromBuffer(gpa, buf);
        self.configureEditor(&ed);
        const doc = Doc.create(gpa, ed, .{}, null) catch {
            ed.deinit();
            return self.sayOom();
        };
        doc.title = self.pick("Hilfe", "Help");
        doc.read_only = true;
        self.addDoc(doc) catch {
            doc.destroy(gpa);
            return self.sayOom();
        };
        // Headings and quotes get colours like in a Markdown file.
        self.d.lang = syntax.detect("hilfe.md", "");
        self.d.syn_valid = 0;
        self.focus = .text;
        self.say(false, "{s} schließt die Hilfe wieder", "{s} closes the help again", .{self.cfg.keyLabel(.close_tab)});
    }

    // ───────────── Recovery file ─────────────

    const swap_magic = "IRO-WIEDERHERSTELLUNG 1\n";

    /// iro's folder for everything it remembers: `sub` inside it, full path.
    /// `null`: the system doesn't say where such things belong.
    fn statePath(self: *App, buf: []u8, sub: []const u8) ?[]const u8 {
        return if (self.env.get("XDG_STATE_HOME")) |x|
            std.fmt.bufPrint(buf, "{s}/iro/{s}", .{ x, sub }) catch null
        else if (self.env.get("HOME")) |h|
            std.fmt.bufPrint(buf, "{s}/.local/state/iro/{s}", .{ h, sub }) catch null
        else
            null;
    }

    /// Recovery files of secrets: a folder in RAM that only the user can
    /// read and that is cleared at logout. `null`: there is none.
    fn runtimeSwapDir(self: *App, buf: []u8) ?[]const u8 {
        const run = self.env.get("XDG_RUNTIME_DIR") orelse return null;
        if (!std.fs.path.isAbsolute(run)) return null;
        return std.fmt.bufPrint(buf, "{s}/iro/swap", .{run}) catch null;
    }

    /// Reads at start whether the hint bar was switched off.
    fn loadHintsChoice(self: *App) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const file = self.statePath(&buf, "hinweise") orelse return;
        var content: [16]u8 = undefined;
        const got = Io.Dir.cwd().readFile(self.io, file, &content) catch return;
        if (std.mem.startsWith(u8, got, "aus")) self.hints_on = false;
    }

    /// F1: hint bar off or on. iro remembers the choice in its state folder.
    fn toggleHints(self: *App) void {
        self.hints_on = !self.hints_on;
        self.setMsg(false, "{s}", .{if (self.hints_on) self.pick("Hinweise an", "Hints on") else self.pick("Hinweise aus, F1 holt sie zurück", "Hints off, F1 brings them back")});
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const file = self.statePath(&buf, "hinweise") orelse return;
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, std.fs.path.dirname(file) orelse return) catch return;
        fileio.writeAtomic(self.io, cwd, file, if (self.hints_on) "an\n" else "aus\n") catch {};
    }

    /// Determines where the recovery file for the current file lives.
    fn initSwapPath(self: *App) !void {
        if (self.d.swap_path) |p| {
            self.gpa.free(p);
            self.d.swap_path = null;
        }
        // Secrets (keys, tokens, owner-only files, sudoedit copies) never get a
        // recovery file on disk. Theirs lives in RAM ($XDG_RUNTIME_DIR), which
        // survives a crash of iro but is gone after logout. Without such a
        // folder they get none.
        const secret = if (self.d.path) |p| iro.history.isSecret(self.io, p) else self.d.ram_backup;
        var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const swap_dir = if (secret) self.runtimeSwapDir(&dir_buf) else self.statePath(&dir_buf, "swap");
        defer if (self.d.path != null) self.lockDoc(self.d);
        const state_dir = swap_dir orelse return;
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, state_dir) catch return;
        // Backups contain the content of open files, protected ones included.
        // The folder is therefore owner-only.
        cwd.setFilePermissions(self.io, state_dir, fileio.private_dir, .{}) catch {};
        if (self.d.path) |path| {
            self.d.swap_path = try std.fmt.allocPrint(self.gpa, "{s}/{x:0>16}.swap", .{ state_dir, std.hash.Wyhash.hash(0, path) });
        } else {
            // Even a file without a name is backed up. The name records which
            // iro has it open, so a second one leaves it alone.
            if (self.d.scratch_id == 0) {
                var rnd: [8]u8 = undefined;
                self.io.random(&rnd);
                self.d.scratch_id = std.mem.readInt(u64, &rnd, .little) | 1;
            }
            self.d.swap_path = try std.fmt.allocPrint(self.gpa, "{s}/" ++ scratch_prefix ++ "{d}-{x:0>16}.swap", .{ state_dir, std.os.linux.getpid(), self.d.scratch_id });
        }
    }

    /// Takes the lock for `d`'s file (and lets go of an earlier one). If
    /// another iro holds it, the tab becomes read-only.
    fn lockDoc(self: *App, d: *Doc) void {
        const linux = std.os.linux;
        d.unlock(self.gpa);
        d.foreign = null;
        const file = d.path orelse return;
        if (d.view_only) {
            d.read_only = true;
            return;
        }
        d.read_only = d.meta.encoding != .utf8;
        var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const state_dir = self.statePath(&dir_buf, "swap") orelse return;
        // The lock belongs to the real file, so a second name for it (a
        // symlink) finds the same lock.
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const key = if (Io.Dir.cwd().realPathFile(self.io, file, &real_buf)) |n| real_buf[0..n] else |_| file;
        const path = std.fmt.allocPrintSentinel(self.gpa, "{s}/{x:0>16}.lock", .{ state_dir, std.hash.Wyhash.hash(0, key) }, 0) catch return;
        var fd: linux.fd_t = undefined;
        var result: linux.E = .AGAIN;
        // The iro letting go removes the lock file before closing it. Whoever
        // opened it just before may then lock a file that no longer has a
        // name, while a third iro creates and locks a fresh one. So after
        // locking, check that the file locked is still the one under the name.
        for (0..8) |_| {
            const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
            if (linux.errno(rc) != .SUCCESS) return self.gpa.free(path);
            fd = @intCast(rc);
            result = linux.errno(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB));
            if (result != .SUCCESS or fileio.sameFile(fd, path.ptr)) break;
            _ = linux.close(fd);
        } else return self.gpa.free(path);
        switch (result) {
            .SUCCESS => {
                // The PID is only for the message in the other iro.
                var buf: [16]u8 = undefined;
                const pid = std.fmt.bufPrint(&buf, "{d}\n", .{linux.getpid()}) catch unreachable;
                _ = linux.ftruncate(fd, 0);
                _ = linux.pwrite(fd, pid.ptr, pid.len, 0);
                d.lock_fd = fd;
                d.lock_path = path;
            },
            .AGAIN => {
                var buf: [16]u8 = undefined;
                const n = linux.pread(fd, &buf, buf.len, 0);
                const got = if (linux.errno(n) == .SUCCESS) buf[0..n] else buf[0..0];
                d.foreign = std.fmt.parseInt(u32, std.mem.trim(u8, got, " \n"), 10) catch 0;
                d.read_only = true;
                _ = linux.close(fd);
                self.gpa.free(path);
            },
            // A file system without locks: carry on as before.
            else => {
                _ = linux.close(fd);
                self.gpa.free(path);
            },
        }
    }

    fn sayForeign(self: *App) void {
        const pid = self.d.foreign orelse return;
        const name = self.d.name(self.lang);
        if (pid != 0) {
            self.say(true, "Nur zum Lesen: {s} ist schon in iro PID {d} offen", "Read-only: {s} is already open in iro PID {d}", .{ name, pid });
        } else {
            self.say(true, "Nur zum Lesen: {s} ist schon in einem anderen iro offen", "Read-only: {s} is already open in another iro", .{name});
        }
    }

    const scratch_prefix = "unbenannt-";

    /// At start, recovers unnamed files a previous iro had open when it crashed
    /// or vanished with its window.
    fn recoverScratch(self: *App) usize {
        var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var count: usize = 0;
        if (self.statePath(&dir_buf, "swap")) |dir| count += self.recoverScratchIn(dir, false);
        if (self.runtimeSwapDir(&dir_buf)) |dir| count += self.recoverScratchIn(dir, true);
        return count;
    }

    /// Recovers the unnamed files backed up in `state_dir`. Those found in RAM
    /// are backed up there again.
    fn recoverScratchIn(self: *App, state_dir: []const u8, in_ram: bool) usize {
        const gpa = self.gpa;
        var dir = Io.Dir.cwd().openDir(self.io, state_dir, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| {
            if (!std.mem.startsWith(u8, e.name, scratch_prefix) or !std.mem.endsWith(u8, e.name, ".swap")) continue;
            if (names.items.len >= 20) break;
            const owned = gpa.dupe(u8, e.name) catch break;
            names.append(gpa, owned) catch {
                gpa.free(owned);
                break;
            };
        }
        std.mem.sortUnstable([]u8, names.items, {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);

        var count: usize = 0;
        for (names.items) |name| {
            // Does the backup belong to an iro that is still running? Then
            // hands off.
            const rest = name[scratch_prefix.len..];
            const dash = std.mem.indexOfScalar(u8, rest, '-') orelse continue;
            const pid = std.fmt.parseInt(u32, rest[0..dash], 10) catch continue;
            if (self.iroAlive(pid)) continue;

            const raw = dir.readFileAlloc(self.io, name, gpa, .limited(fileio.max_file_size + 8192)) catch continue;
            defer gpa.free(raw);
            if (!std.mem.startsWith(u8, raw, swap_magic ++ "\n")) continue;
            var loaded = fileio.decode(gpa, raw[swap_magic.len + 1 ..]) catch continue;
            const body = loaded.buf.toBytes(gpa, "\n") catch {
                loaded.buf.deinit();
                continue;
            };
            loaded.buf.deinit();
            defer gpa.free(body);

            var ed = Editor.init(gpa) catch continue;
            self.configureEditor(&ed);
            ed.insertText(body) catch {
                ed.deinit();
                continue;
            };
            ed.setCursor(.{}, false);
            const doc = Doc.create(gpa, ed, loaded.meta, null) catch {
                ed.deinit();
                continue;
            };
            doc.recover_checked = true;
            doc.ram_backup = in_ram;
            self.addDoc(doc) catch {
                doc.destroy(gpa);
                continue;
            };
            // Only once the new backup is in place may the old one go.
            doc.swapped_rev = std.math.maxInt(u64);
            self.writeSwap(doc);
            if (doc.swapped_rev != std.math.maxInt(u64)) dir.deleteFile(self.io, name) catch {};
            count += 1;
        }
        return count;
    }

    /// Is an iro (still) running under this process ID?
    fn iroAlive(self: *App, pid: u32) bool {
        if (pid == std.os.linux.getpid()) return true;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/comm", .{pid}) catch return true;
        var buf: [64]u8 = undefined;
        const got = Io.Dir.cwd().readFile(self.io, path, &buf) catch return false;
        return std.mem.eql(u8, std.mem.trim(u8, got, " \n"), "iro");
    }

    /// Does `d` hold a change its recovery file doesn't know yet?
    fn swapDue(d: *const Doc) bool {
        // The backup of a file another iro has open belongs to that one.
        if (d.swap_path == null or d.foreign != null) return false;
        // As long as an old backup has not been offered or the question about
        // it has not been answered, it stays untouched.
        if (!d.recover_checked or d.recover_text != null) return false;
        return d.ed.revision() != d.swapped_rev;
    }

    fn writeSwap(self: *App, d: *Doc) void {
        if (!swapDue(d)) return;
        const swap = d.swap_path.?;
        const rev = d.ed.revision();
        if (!d.ed.isModified()) return self.removeSwap(d);

        const body = fileio.encode(self.gpa, &d.ed.buf, d.meta) catch return;
        defer self.gpa.free(body);
        const all = std.mem.concat(self.gpa, u8, &.{ swap_magic, d.path orelse "", "\n", body }) catch return;
        defer self.gpa.free(all);
        const cwd = Io.Dir.cwd();
        fileio.writeAtomicMode(self.io, cwd, swap, all, fileio.private_file) catch return;
        // Backups from older iro versions were world-readable.
        cwd.setFilePermissions(self.io, swap, fileio.private_file, .{}) catch {};
        d.swapped_rev = rev;
    }

    /// Brings every recovery file up to date, for leaving without asking.
    /// Unsaved changes come back as a recovery offer on the next start.
    fn backupAll(self: *App) void {
        for (self.docs.items) |doc| self.writeSwap(doc);
    }

    fn removeSwap(self: *App, d: *Doc) void {
        const swap = d.swap_path orelse return;
        if (!d.recover_checked or d.foreign != null) return;
        Io.Dir.cwd().deleteFile(self.io, swap) catch {};
        d.swapped_rev = d.ed.revision();
    }

    /// Checks at start whether anything is left over from an earlier crash.
    fn checkRecovery(self: *App) void {
        const swap = self.d.swap_path orelse return;
        // Unnamed files are recovered by `recoverScratch` at start.
        const own_path = self.d.path orelse return;
        // A backup of a file another iro has open is that one's live work, not
        // something left over from a crash.
        if (self.d.foreign != null) return;
        const cwd = Io.Dir.cwd();
        const raw = cwd.readFileAlloc(self.io, swap, self.gpa, .limited(fileio.max_file_size + 8192)) catch return;
        defer self.gpa.free(raw);
        if (!std.mem.startsWith(u8, raw, swap_magic)) return;
        const after_magic = raw[swap_magic.len..];
        const nl = std.mem.indexOfScalar(u8, after_magic, '\n') orelse return;
        if (!std.mem.eql(u8, after_magic[0..nl], own_path)) return;
        const body = after_magic[nl + 1 ..];

        // If the same content is already on disk, the backup is obsolete.
        const current = fileio.encode(self.gpa, &self.d.ed.buf, self.d.meta) catch return;
        defer self.gpa.free(current);
        if (std.mem.eql(u8, body, current)) return self.removeSwap(self.d);

        var loaded = fileio.decode(self.gpa, body) catch return;
        defer loaded.buf.deinit();
        self.d.recover_text = loaded.buf.toBytes(self.gpa, "\n") catch return;
        self.prompt = .{ .kind = .recover };
    }

    // ───────────── Saving ─────────────

    const SaveOpts = struct {
        /// The user agreed to overwrite what is on disk (changed elsewhere, or
        /// an existing file chosen in "Save as").
        overwrite: bool = false,
        /// The user saw the Config Guard warning and saves anyway.
        guard_ok: bool = false,
        /// The user explicitly agreed to convert a non-UTF-8 file to UTF-8.
        convert_utf8: bool = false,
    };

    fn save(self: *App, opts: SaveOpts) void {
        self.save_ok = false;
        if (self.d.meta.encoding != .utf8 and !opts.convert_utf8) {
            self.openPrompt(.confirm_convert_utf8, "");
            self.convert_overwrite = opts.overwrite;
            return;
        }
        const path = self.d.path orelse return self.openPrompt(.save_as, "");
        const cwd = Io.Dir.cwd();
        if (!opts.overwrite and fileio.changedOnDisk(self.io, cwd, path, self.d.meta)) {
            self.openPrompt(.confirm_overwrite, "");
            self.overwrite_convert_utf8 = opts.convert_utf8;
            return;
        }
        if (!opts.guard_ok and self.cfg.config_guard) {
            const draft = fileio.encode(self.gpa, &self.d.ed.buf, self.d.meta) catch null;
            defer if (draft) |b| self.gpa.free(b);
            // Under sudoedit the file is a copy in /var/tmp; check it as what
            // it really is.
            var orig_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const check_path = iro.guard.sudoeditOriginal(self.io, path, &orig_buf) orelse path;
            if (draft) |bytes| {
                if (iro.guard.checkPreSave(self.gpa, self.io, check_path, bytes, self.lang) catch null) |prob| {
                    self.openPrompt(.confirm_guard, "");
                    self.guard_overwrite = opts.overwrite;
                    self.guard_convert_utf8 = opts.convert_utf8;
                    self.guard_tool = prob.tool;
                    self.guard_err = prob.detail;
                    return;
                }
            }
        }
        // The state on disk goes into the history before it is overwritten.
        // Saving an untouched tab changes nothing on disk, unless it overwrites
        // someone else's edit or converts a non-UTF-8 file, which is worth
        // keeping too.
        if (self.cfg.history and (self.d.ed.isModified() or opts.overwrite or opts.convert_utf8)) {
            var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            if (self.statePath(&root_buf, "history")) |root| iro.history.keep(self.gpa, self.io, root, path) catch {};
        }
        // For a Hyprland config: listen for the reload before writing, and
        // remember which errors were there already.
        var hypr: ?HyprCheck = if (self.cfg.config_guard and iro.guard.isHyprConfig(path)) self.watchHyprland() else null;
        defer if (hypr) |*h| h.deinit(self.gpa);
        fileio.save(self.gpa, self.io, cwd, path, &self.d.ed.buf, &self.d.meta) catch |err| {
            self.after_save = .stay;
            return self.say(true, "Speichern fehlgeschlagen: {s}", "Saving failed: {s}", .{@errorName(err)});
        };
        const converted = self.d.meta.encoding != .utf8;
        if (converted) {
            self.d.meta.encoding = .utf8;
            self.d.read_only = self.d.foreign != null;
        }
        self.save_ok = true;
        self.d.ed.markSaved();
        self.rememberRecent(path);
        // Maybe something was committed elsewhere in the meantime.
        self.loadGitBase(self.d);
        self.removeSwap(self.d);
        const n = self.d.ed.buf.lineCount();
        if (converted) {
            self.say(false, "Als UTF-8 gespeichert: {s} (jetzt bearbeitbar)", "Saved as UTF-8: {s} (now editable)", .{self.fileName()});
        } else {
            self.say(false, "Gespeichert: {s} ({d} {s})", "Saved: {s} ({d} {s})", .{ self.fileName(), n, if (self.lang == .en) (if (n == 1) "line" else "lines") else (if (n == 1) "Zeile" else "Zeilen") });
        }
        // Saving your init.lua should take effect immediately, without hunting
        // for "Reload settings". An error in it stays a message, and the
        // running settings stay as they are.
        if (self.isConfigFile(path)) {
            self.loadConfig(true);
            if (!self.msg_bad) self.say(false, "Gespeichert und sofort übernommen: {s}", "Saved and applied right away: {s}", .{self.fileName()});
        }
        if (hypr) |h| {
            // Only a reload caused by this save tells something about it. An
            // error that was there before is shown, but does not hold up
            // "save and quit".
            if (h.watch.waitReload(self.io, iro.guard.HyprWatch.timeout_ms)) {
                if (iro.guard.hyprErrors(self.gpa, self.io)) |after| {
                    defer self.gpa.free(after);
                    if (iro.guard.pickHyprError(self.gpa, h.before, after) catch null) |e| {
                        defer self.gpa.free(e.line);
                        if (e.new) {
                            self.after_save = .stay;
                            self.say(true, "Hyprland: {s} ({s} holt alte Version)", "Hyprland: {s} ({s} restores previous)", .{ e.line, self.cfg.keyLabel(.history) });
                        } else {
                            self.say(true, "Hyprland meldet weiterhin: {s}", "Hyprland still reports: {s}", .{e.line});
                        }
                    }
                }
            }
        }
        self.rememberPosition(self.d);
        const after = self.after_save;
        self.after_save = .stay;
        switch (after) {
            .stay => self.triggerFlash(self.d.ed.cursor.line),
            // Maybe another tab with changes is still waiting.
            .quit => self.requestQuit(),
            .close => self.closeCurrent(),
        }
    }

    const HyprCheck = struct {
        watch: iro.guard.HyprWatch,
        /// Hyprland's errors before saving.
        before: []u8,

        fn deinit(self: *HyprCheck, gpa: Allocator) void {
            self.watch.close();
            gpa.free(self.before);
        }
    };

    /// `null`: not running under Hyprland, or it cannot be asked.
    fn watchHyprland(self: *App) ?HyprCheck {
        const sig = self.env.get("HYPRLAND_INSTANCE_SIGNATURE") orelse return null;
        const runtime = self.env.get("XDG_RUNTIME_DIR") orelse return null;
        const watch = iro.guard.HyprWatch.open(runtime, sig) orelse return null;
        const before = iro.guard.hyprErrors(self.gpa, self.io) orelse {
            watch.close();
            return null;
        };
        return .{ .watch = watch, .before = before };
    }

    /// "Save as": gives the file its new name and saves. If saving fails, everything stays
    /// with the old name. From here on `new_path` belongs to iro.
    fn saveAs(self: *App, new_path: []u8) void {
        const gpa = self.gpa;
        const d = self.d;
        const old_path = d.path;
        const old_swap = d.swap_path;
        const old_disk = d.meta.disk;
        const old_encoding = d.meta.encoding;
        const old_read_only = d.read_only;
        d.swap_path = null;
        d.path = new_path;
        d.meta.disk = null;
        self.initSwapPath() catch {};
        // Another iro has the target open: writing into it would destroy its
        // work, so nothing is saved.
        const foreign = d.foreign;
        if (foreign == null) self.save(.{ .overwrite = true, .convert_utf8 = true });
        // If the Config Guard asks first, the tab keeps its new name; the
        // answer then saves under it (or not).
        const guard_asks = if (self.prompt) |p| p.kind == .confirm_guard else false;
        if (foreign != null or (!self.save_ok and !guard_asks)) {
            // Back to square one; the error message from `save` stays.
            if (d.swap_path) |p| gpa.free(p);
            d.swap_path = old_swap;
            d.path = old_path;
            d.meta.disk = old_disk;
            d.meta.encoding = old_encoding;
            self.lockDoc(d);
            // A tab without a file has no lock to decide; it keeps what it
            // was (the help stays read-only, an unnamed text stays editable).
            if (old_path == null) d.read_only = old_read_only;
            if (foreign) |pid| {
                const name = std.fs.path.basename(new_path);
                if (pid != 0) {
                    self.say(true, "Nicht gespeichert: {s} ist schon in iro PID {d} offen", "Not saved: {s} is already open in iro PID {d}", .{ name, pid });
                } else {
                    self.say(true, "Nicht gespeichert: {s} ist schon in einem anderen iro offen", "Not saved: {s} is already open in another iro", .{name});
                }
            }
            gpa.free(new_path);
            return;
        }
        // The backup under the old name is obsolete. If it stayed, iro would wrongly offer
        // it the next time the old file is opened. (After `save`, `d` may already be
        // closed, so only touch locals.)
        if (old_swap) |p| {
            Io.Dir.cwd().deleteFile(self.io, p) catch {};
            gpa.free(p);
        }
        if (old_path) |p| gpa.free(p);
        for (self.docs.items) |doc| {
            if (doc != d) continue;
            const keep = self.d;
            self.d = d;
            self.detectLang();
            self.d = keep;
            break;
        }
        self.updateTitle();
        // The new file should show up in the tree too.
        if (self.tree) |*t| t.refresh(self.io) catch {};
    }

    // ───────────── Switching files ─────────────

    fn updateTitle(self: *App) void {
        var title_buf: [300]u8 = undefined;
        // The name is sent to the terminal as a command. Control characters in
        // it could smuggle in commands of their own, so they go.
        const clean = text.cleanName(self.frame.allocator(), self.fileName());
        const title = std.fmt.bufPrint(&title_buf, "iro – {s}", .{clean}) catch "iro";
        self.vx.setTitle(self.tty.writer(), title) catch {};
    }

    /// What's due after every tab switch.
    fn activate(self: *App) void {
        self.d = self.docs.items[self.cur];
        self.dragging = false;
        self.scroll_drag = false;
        self.minimap_drag = false;
        self.flash_frames = 0;
        self.flash_line = null;
        self.flashStartTarget();
        self.closeComp();
        self.last_click = null;
        self.closePrompt();
        if (self.cfg.vim_mode) self.vim.onTabSwitch(&self.d.ed);
        if (self.d.swap_path == null) self.initSwapPath() catch {};
        if (!self.d.recover_checked) {
            self.d.recover_checked = true;
            self.checkRecovery();
        }
        // Coming back to a tab is a good moment to look at its file again.
        const outside = self.checkOutside(self.d);
        if (outside != .none) {
            self.sayOutside(outside, self.d);
        } else if (self.d.foreign != null) {
            self.sayForeign();
        } else if (self.d.view_only) {
            self.sayViewOnly();
        } else if (self.d.meta.encoding != .utf8) {
            self.sayEncodingReadOnly();
        }
        self.updateTitle();
    }

    /// A tab opened at a command-line line lights that line up the first time
    /// it is shown, once the terminal colors are known.
    fn flashStartTarget(self: *App) void {
        if (!self.d.start_flash or self.term_bg == null) return;
        self.d.start_flash = false;
        self.triggerFlash(self.d.ed.cursor.line);
    }

    fn switchTo(self: *App, index: usize) void {
        if (index >= self.docs.items.len) return;
        self.cur = index;
        self.msg_len = 0;
        self.activate();
    }

    /// One tab forward (`step` = 1) or back (-1), wrapping around at the ends.
    fn cycleTab(self: *App, step: isize) void {
        const n: isize = @intCast(self.docs.items.len);
        if (n < 2) return self.say(false, "Nur eine Datei offen", "Only one file open", .{});
        const next = @mod(@as(isize, @intCast(self.cur)) + step, n);
        self.switchTo(@intCast(next));
    }

    /// Appends a file as a tab after the current one and brings it to the
    /// front. An empty, untouched tab is replaced instead.
    fn addDoc(self: *App, doc: *Doc) Allocator.Error!void {
        if (self.d.pristine()) {
            const old = self.d;
            self.docs.items[self.cur] = doc;
            if (self.split_other == old) self.split_other = doc;
            old.destroy(self.gpa);
        } else {
            try self.docs.insert(self.gpa, self.cur + 1, doc);
            self.cur += 1;
        }
        self.d = doc;
        self.initSwapPath() catch {};
        self.detectLang();
        self.loadGitBase(doc);
        self.msg_len = 0;
        self.activate();
        if (self.docs.items.len > 1 and doc.title == null) {
            _ = self.upshiftToForge();
        }
    }

    /// Ctrl+N: new, empty tab.
    fn newTab(self: *App) void {
        if (self.d.pristine()) return;
        var ed = Editor.init(self.gpa) catch return self.sayOom();
        self.configureEditor(&ed);
        const doc = Doc.create(self.gpa, ed, .{}, null) catch {
            ed.deinit();
            return self.sayOom();
        };
        self.addDoc(doc) catch {
            doc.destroy(self.gpa);
            return self.sayOom();
        };
        self.focus = .text;
    }

    /// Opens a file in a tab. If it is already open, just switches there. With
    /// `allow_new` the file may not exist yet. If loading fails, everything stays
    /// as it was. From here on `path` belongs to iro.
    fn openPath(self: *App, path: []u8, allow_new: bool) void {
        const gpa = self.gpa;
        // A symlink and its target are the same file: switch to the tab that
        // has it, instead of opening it a second time under another name. The
        // tab keeps the name it was opened under.
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real: []const u8 = if (Io.Dir.cwd().realPathFile(self.io, path, &real_buf)) |n| real_buf[0..n] else |_| path;
        for (self.docs.items, 0..) |doc, i| {
            const other = doc.path orelse continue;
            if (std.mem.eql(u8, other, path) or self.sameRealPath(other, real)) {
                gpa.free(path);
                self.switchTo(i);
                self.focus = .text;
                return;
            }
        }
        const name = std.fs.path.basename(path);
        var is_new = false;
        var meta: fileio.Meta = .{};
        var ed: Editor = undefined;
        if (fileio.load(gpa, self.io, Io.Dir.cwd(), path)) |loaded| {
            ed = Editor.fromBuffer(gpa, loaded.buf);
            meta = loaded.meta;
        } else |err| {
            if (err == error.FileNotFound and allow_new) {
                is_new = true;
                ed = Editor.init(gpa) catch {
                    gpa.free(path);
                    return self.sayOom();
                };
            } else {
                defer gpa.free(path);
                return switch (err) {
                    error.BinaryFile => self.say(true, "{s} ist eine Binärdatei, bleibt zu", "{s} is a binary file, leaving it closed", .{name}),
                    error.FileTooBig => self.say(true, "{s} ist größer als 256 MB", "{s} is larger than 256 MB", .{name}),
                    error.IsDir => self.say(true, "{s} ist ein Ordner", "{s} is a folder", .{name}),
                    error.FileNotFound => self.say(true, "{s} gibt es nicht", "{s} does not exist", .{name}),
                    error.AccessDenied, error.PermissionDenied => self.say(true, "Keine Leserechte für {s}", "No read permission for {s}", .{name}),
                    else => self.say(true, "{s} lässt sich nicht öffnen ({s})", "{s} cannot be opened ({s})", .{ name, @errorName(err) }),
                };
            }
        }
        self.configureEditor(&ed);
        const doc = Doc.create(gpa, ed, meta, path) catch {
            ed.deinit();
            gpa.free(path);
            return self.sayOom();
        };
        self.addDoc(doc) catch {
            doc.destroy(gpa);
            return self.sayOom();
        };
        self.focus = .text;
        if (!is_new) {
            self.rememberRecent(doc.path.?);
            self.restorePosition(doc);
        }
        if (is_new and self.prompt == null and self.msg_len == 0) self.say(false, "Neue Datei", "New file", .{});
    }

    /// Does `path` lead to the file `real` (an already resolved path)?
    fn sameRealPath(self: *App, path: []const u8, real: []const u8) bool {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().realPathFile(self.io, path, &buf) catch return false;
        return std.mem.eql(u8, buf[0..n], real);
    }

    /// Ctrl+W: close the tab, asking first if there are unsaved changes.
    fn requestClose(self: *App) void {
        if (self.d.ed.isModified()) return self.openPrompt(.confirm_close, "");
        self.closeCurrent();
    }

    /// Closes the front tab without asking. The last tab becomes an empty,
    /// unnamed file; iro stays open.
    fn closeCurrent(self: *App) void {
        const gpa = self.gpa;
        self.rememberPosition(self.d);
        self.removeSwap(self.d);
        if (self.docs.items.len == 1) {
            var ed = Editor.init(gpa) catch return self.sayOom();
            self.configureEditor(&ed);
            const fresh = Doc.create(gpa, ed, .{}, null) catch {
                ed.deinit();
                return self.sayOom();
            };
            if (self.split_other == self.d) self.split_other = null;
            self.d.destroy(gpa);
            self.docs.items[0] = fresh;
        } else {
            const old = self.docs.orderedRemove(self.cur);
            if (self.split_other == old) self.split_other = null;
            old.destroy(gpa);
            if (self.cur >= self.docs.items.len) self.cur = self.docs.items.len - 1;
        }
        self.msg_len = 0;
        self.activate();
    }

    /// Expands "~/…" to the path in the home directory.
    fn expandHome(self: *App, arena: Allocator, input: []const u8) []const u8 {
        if (!std.mem.startsWith(u8, input, "~/")) return input;
        const home = self.env.get("HOME") orelse return input;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ home, input[1..] }) catch input;
    }

    // ───────────── File tree ─────────────

    fn treeFailed(self: *App, err: anyerror) void {
        switch (err) {
            error.AccessDenied, error.PermissionDenied => self.say(true, "Keine Leserechte für diesen Ordner", "No read permission for this folder", .{}),
            error.FileNotFound => self.say(true, "Den Ordner gibt es nicht (mehr)", "This folder does not exist (any more)", .{}),
            else => self.say(true, "Ordner lässt sich nicht lesen ({s})", "Folder cannot be read ({s})", .{@errorName(err)}),
        }
    }

    /// Reads the tree the first time. The root is the folder of the open file,
    /// or without a file, the folder iro was started in.
    fn ensureTree(self: *App) bool {
        if (self.tree != null) return true;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root: []const u8 = if (self.start_dir) |d|
            d
        else if (self.d.path) |p|
            std.fs.path.dirname(p) orelse "/"
        else blk: {
            const n = Io.Dir.cwd().realPath(self.io, &buf) catch |err| {
                self.treeFailed(err);
                return false;
            };
            break :blk buf[0..n];
        };
        var t = Tree.init(self.gpa, self.io, root) catch |err| {
            self.treeFailed(err);
            return false;
        };
        if (!self.cfg.show_hidden) {
            t.show_hidden = false;
            t.refresh(self.io) catch {};
        }
        self.tree = t;
        return true;
    }

    /// Alt+G: switch to the other gear. Forge brings in the tree (sliding, if
    /// animations are on), Blade clears away everything but the text. The
    /// cursor stays in the text and the keys stay the same.
    fn shiftGear(self: *App, to: config.Gear) void {
        self.gear = to;
        self.minimap_forced = false;
        for (self.docs.items) |doc| {
            if (self.gitWanted() != (doc.git_base != null)) self.loadGitBase(doc);
        }
        switch (to) {
            .forge => {
                if (!self.tree_visible) self.toggleTree();
                self.focus = .text;
            },
            .blade => {
                self.tree_visible = false;
                self.tree_anim_w = 0;
                self.focus = .text;
            },
        }
        self.setMsg(false, "{s}", .{switch (to) {
            .blade => "Blade · Get in. Cut. Get out.",
            .forge => "Forge · Heat up. Hammer. Ship it.",
        }});
    }

    /// Automatic transmission: when a project feature (file tree, second tab,
    /// split view, file search) is used in Blade, iro shifts up to Forge on its
    /// own. It never shifts down automatically.
    fn upshiftToForge(self: *App) bool {
        if (self.gear == .forge or !self.cfg.auto_gear or self.gear_held) return false;
        self.gear = .forge;
        self.minimap_forced = false;
        for (self.docs.items) |doc| {
            if (self.gitWanted() != (doc.git_base != null)) self.loadGitBase(doc);
        }
        if (self.msg_len == 0) {
            const k = self.cfg.keyLabel(.gear);
            if (k.len > 0) {
                self.say(false, "Forge — {s} zurück", "Forge — {s} back", .{k});
            } else {
                self.setMsg(false, "Forge · Heat up. Hammer. Ship it.", .{});
            }
        }
        return true;
    }

    /// Ctrl+B: show the tree and jump into it. Already inside: hide the tree.
    fn toggleTree(self: *App) void {
        self.msg_len = 0;
        self.flipTree();
    }

    /// `toggleTree` without clearing the status line. At startup it may hold
    /// a warning that has to be seen (init.lua error, file open in another
    /// iro, restored text).
    fn flipTree(self: *App) void {
        if (self.tree_visible and self.focus == .tree) {
            self.tree_visible = false;
            self.tree_anim_w = 0;
            self.focus = .text;
            return;
        }
        const existed = self.tree != null;
        if (!self.ensureTree()) return;
        _ = self.upshiftToForge();
        const t = &self.tree.?;
        const opening = !self.tree_visible;
        // Reread when showing it again; something may have changed outside.
        if (existed and !self.tree_visible) t.refresh(self.io) catch {};
        if (!self.tree_visible) {
            if (self.d.path) |p| _ = t.selectPath(p);
        }
        self.tree_visible = true;
        if (opening and self.cfg.animations and self.term_bg != null) {
            self.tree_anim_w = 10;
        }
        self.focus = .tree;
        self.tree_follow = true;
    }

    /// Enter or click on an entry: toggle a folder, open a file.
    fn treeActivate(self: *App, index: usize) void {
        const t = &self.tree.?;
        if (index >= t.entries.items.len) return;
        if (t.entries.items[index].is_dir) {
            t.toggle(self.io, index) catch |err| self.treeFailed(err);
            return;
        }
        const path = t.pathOf(self.gpa, index) catch return self.sayOom();
        self.openPath(path, false);
    }

    fn treeUp(self: *App) void {
        const t = &self.tree.?;
        t.goUp(self.io) catch |err| return self.treeFailed(err);
        self.tree_top = 0;
        self.tree_follow = true;
        self.tree_on_header = false;
    }

    // ───────────── Managing files in the tree ─────────────

    /// Is `path` exactly there or anywhere below?
    fn pathUnder(path: []const u8, base: []const u8) bool {
        if (!std.mem.startsWith(u8, path, base)) return false;
        // "/" (or a path ending in a slash) contains everything below it.
        if (base.len > 0 and base[base.len - 1] == '/') return true;
        return path.len == base.len or path[base.len] == '/';
    }

    /// Asks one of the four tree prompts: new file, new folder, rename, move to
    /// trash. Remembers what it is about.
    fn treeAsk(self: *App, kind: PromptKind) void {
        if (!self.ensureTree()) return;
        const gpa = self.gpa;
        const t = &self.tree.?;
        const has_sel = !self.tree_on_header and t.selected < t.entries.items.len;

        var target: []u8 = undefined;
        var initial: []const u8 = "";
        switch (kind) {
            .tree_new_file, .tree_new_dir => {
                // New items are created in the selected folder, otherwise next to the
                // selected file.
                const dir_index: ?usize = if (!has_sel)
                    null
                else if (t.entries.items[t.selected].is_dir)
                    t.selected
                else
                    t.parentOf(t.selected);
                target = (if (dir_index) |i| t.pathOf(gpa, i) else gpa.dupe(u8, t.root)) catch return self.sayOom();
            },
            else => {
                if (!has_sel) return self.say(false, "Im Baum ist nichts ausgewählt", "Nothing is selected in the tree", .{});
                target = t.pathOf(gpa, t.selected) catch return self.sayOom();
                if (kind == .tree_rename) initial = t.entries.items[t.selected].name;
            },
        }
        // First the input line (copies the name), then remember the target.
        self.openPrompt(kind, initial);
        if (self.tree_target) |old| gpa.free(old);
        self.tree_target = target;
    }

    /// Validates a typed name and builds the full path in `dir`. `null`: the
    /// name won't do; the message is already shown.
    fn treeNewPath(self: *App, dir: []const u8, typed: []const u8) ?[]u8 {
        const name = std.mem.trim(u8, typed, " ");
        if (name.len == 0) return null;
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
            self.say(true, "Nur ein Name, kein Pfad", "Just a name, no path", .{});
            return null;
        }
        return std.fs.path.join(self.gpa, &.{ dir, name }) catch {
            self.sayOom();
            return null;
        };
    }

    /// After a change on disk: reread the tree, expand the folder and select
    /// the entry.
    fn treeReveal(self: *App, dir: []const u8, path: []const u8) void {
        const t = &self.tree.?;
        t.refresh(self.io) catch {};
        if (t.selectPath(dir)) t.expand(self.io, t.selected) catch {};
        _ = t.selectPath(path);
        self.tree_follow = true;
        self.tree_on_header = false;
    }

    /// Enter in "New file" or "New folder".
    fn treeCreate(self: *App, make_dir: bool, typed: []const u8) void {
        const dir = self.tree_target orelse return;
        const path = self.treeNewPath(dir, typed) orelse return;
        const cwd = Io.Dir.cwd();
        const name = std.fs.path.basename(path);
        if (make_dir) {
            cwd.createDir(self.io, path, .default_dir) catch |err| {
                defer self.gpa.free(path);
                return switch (err) {
                    error.PathAlreadyExists => self.say(true, "{s} gibt es schon", "{s} already exists", .{name}),
                    error.AccessDenied, error.PermissionDenied => self.say(true, "Keine Schreibrechte in diesem Ordner", "No write permission in this folder", .{}),
                    else => self.say(true, "Ordner lässt sich nicht anlegen ({s})", "Folder cannot be created ({s})", .{@errorName(err)}),
                };
            };
        } else {
            // Never overwrite an existing file.
            const file = cwd.createFile(self.io, path, .{ .exclusive = true }) catch |err| {
                defer self.gpa.free(path);
                return switch (err) {
                    error.PathAlreadyExists => self.say(true, "{s} gibt es schon", "{s} already exists", .{name}),
                    error.AccessDenied, error.PermissionDenied => self.say(true, "Keine Schreibrechte in diesem Ordner", "No write permission in this folder", .{}),
                    else => self.say(true, "Datei lässt sich nicht anlegen ({s})", "File cannot be created ({s})", .{@errorName(err)}),
                };
            };
            file.close(self.io);
        }
        self.closePrompt();
        self.treeReveal(dir, path);
        if (make_dir) {
            self.say(false, "Ordner {s} angelegt", "Folder {s} created", .{name});
            self.gpa.free(path);
        } else {
            // The new file goes straight into a tab. From here on `path` belongs to
            // the tab.
            self.openPath(path, false);
        }
    }

    /// Enter in "Rename". Open tabs of the file (or of files in the renamed
    /// folder) move along.
    fn treeRename(self: *App, typed: []const u8) void {
        const gpa = self.gpa;
        const old = self.tree_target orelse return;
        const dir = std.fs.path.dirname(old) orelse "/";
        const new = self.treeNewPath(dir, typed) orelse return;
        defer gpa.free(new);
        if (std.mem.eql(u8, old, new)) return self.closePrompt();

        const cwd = Io.Dir.cwd();
        // Renaming would silently replace an existing target. That must not happen.
        if (cwd.access(self.io, new, .{})) |_| {
            return self.say(true, "{s} gibt es schon", "{s} already exists", .{std.fs.path.basename(new)});
        } else |_| {}
        Io.Dir.rename(cwd, old, cwd, new, self.io) catch |err| {
            return switch (err) {
                error.AccessDenied, error.PermissionDenied => self.say(true, "Keine Schreibrechte in diesem Ordner", "No write permission in this folder", .{}),
                else => self.say(true, "Umbenennen fehlgeschlagen ({s})", "Renaming failed ({s})", .{@errorName(err)}),
            };
        };
        self.closePrompt();

        const current = self.d;
        for (self.docs.items) |doc| {
            const p = doc.path orelse continue;
            if (!pathUnder(p, old)) continue;
            const moved = std.mem.concat(gpa, u8, &.{ new, p[old.len..] }) catch continue;
            // The backup is tied to the path: remove the old one, create a new one
            // under the new name.
            self.removeSwap(doc);
            gpa.free(p);
            doc.path = moved;
            self.d = doc;
            self.initSwapPath() catch {};
            self.detectLang();
            doc.swapped_rev = std.math.maxInt(u64);
        }
        self.d = current;
        self.updateTitle();
        self.treeReveal(dir, new);
        self.say(false, "Umbenannt in {s}", "Renamed to {s}", .{std.fs.path.basename(new)});
    }

    /// [Y]es at the trash prompt. The trash is the system's, the same as in
    /// the file manager; everything can be restored from there.
    fn treeTrash(self: *App) void {
        const gpa = self.gpa;
        const path = self.tree_target orelse return;
        const name = std.fs.path.basename(path);
        const result = fileio.runHelper(
            gpa,
            self.io,
            &.{ "gio", "trash", "--", path },
            .limited(64 * 1024),
            .limited(64 * 1024),
        ) catch |err| return switch (err) {
            error.Timeout => self.say(true, "Papierkorb antwortet nicht (Zeitüberschreitung)", "Trash is not responding (timed out)", .{}),
            else => self.say(true, "Papierkorb nicht erreichbar: gio fehlt (Paket glib2)", "Trash not available: gio is missing (package glib2)", .{}),
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        if (!(result.term == .exited and result.term.exited == 0)) {
            // gio knows best what went wrong (e.g. a drive without trash).
            const why = std.mem.trim(u8, std.mem.sliceTo(result.stderr, '\n'), " ");
            return self.say(true, "Nicht im Papierkorb: {s}", "Not moved to trash: {s}", .{if (why.len > 0) why else self.pick("gio trash schlug fehl", "gio trash failed")});
        }

        // Close tabs of the trashed file. Tabs with unsaved changes stay open
        // so nothing is lost.
        const current = self.d;
        var kept: usize = 0;
        var i: usize = 0;
        while (i < self.docs.items.len) {
            const doc = self.docs.items[i];
            const hit = if (doc.path) |p| pathUnder(p, path) else false;
            if (!hit) {
                i += 1;
            } else if (doc.ed.isModified()) {
                kept += 1;
                i += 1;
            } else {
                self.cur = i;
                self.d = doc;
                self.closeCurrent();
                i = 0;
                kept = 0;
            }
        }
        for (self.docs.items, 0..) |doc, idx| {
            if (doc == current) {
                self.cur = idx;
                break;
            }
        }
        self.cur = @min(self.cur, self.docs.items.len - 1);
        self.activate();
        self.tree.?.refresh(self.io) catch {};
        if (kept > 0) {
            self.say(false, "{s} liegt im Papierkorb. Tab mit ungespeicherten Änderungen bleibt offen.", "{s} is in the trash. The tab with unsaved changes stays open.", .{name});
        } else {
            self.say(false, "{s} liegt im Papierkorb", "{s} is in the trash", .{name});
        }
    }

    fn treeKey(self: *App, key: Key) void {
        const t = &self.tree.?;
        const cp = key.codepoint;
        const n = t.entries.items.len;
        const page: isize = @intCast(@max(self.text_h, 3) - 2);
        self.msg_len = 0;
        self.tree_follow = true;

        switch (cp) {
            Key.up => {
                if (!self.tree_on_header and (n == 0 or t.selected == 0)) {
                    if (!std.mem.eql(u8, t.root, "/")) {
                        self.tree_on_header = true;
                        self.tree_top = 0;
                    }
                } else if (!self.tree_on_header) {
                    t.moveSelection(-1);
                }
            },
            Key.down => {
                if (self.tree_on_header) {
                    if (n > 0) {
                        self.tree_on_header = false;
                        t.selected = 0;
                    }
                } else {
                    t.moveSelection(1);
                }
            },
            Key.page_up => {
                if (!self.tree_on_header) t.moveSelection(-page);
            },
            Key.page_down => {
                if (self.tree_on_header) {
                    if (n > 0) {
                        self.tree_on_header = false;
                        t.selected = @min(n - 1, @as(usize, @intCast(page)) -| 1);
                    }
                } else {
                    t.moveSelection(page);
                }
            },
            Key.home => {
                self.tree_on_header = false;
                t.selected = 0;
            },
            Key.end => {
                self.tree_on_header = false;
                t.selected = n -| 1;
            },
            Key.enter => if (self.tree_on_header) self.treeUp() else self.treeActivate(t.selected),
            Key.right => {
                if (self.tree_on_header) {
                    if (n > 0) {
                        self.tree_on_header = false;
                        t.selected = 0;
                    }
                } else if (n > 0) {
                    const e = t.entries.items[t.selected];
                    if (e.is_dir and !e.expanded) {
                        t.expand(self.io, t.selected) catch |err| self.treeFailed(err);
                    } else if (e.is_dir) {
                        // Already open: step into the folder, if it contains
                        // anything.
                        if (t.selected + 1 < n and t.entries.items[t.selected + 1].depth > e.depth) t.selected += 1;
                    }
                }
            },
            Key.left => {
                if (self.tree_on_header or n == 0) {
                    self.treeUp();
                } else {
                    const e = t.entries.items[t.selected];
                    if (e.is_dir and e.expanded) {
                        t.collapse(t.selected);
                    } else if (t.parentOf(t.selected)) |parent| {
                        t.selected = parent;
                    } else {
                        self.treeUp();
                    }
                }
            },
            Key.backspace, '-' => self.treeUp(),
            Key.escape => self.focus = .text,
            else => if (self.cfg.vim_mode and !key.mods.ctrl and !key.mods.alt and !key.mods.super) {
                switch (cp) {
                    'k' => self.treeKey(.{ .codepoint = Key.up }),
                    'j' => self.treeKey(.{ .codepoint = Key.down }),
                    'h' => self.treeKey(.{ .codepoint = Key.left }),
                    'l' => self.treeKey(.{ .codepoint = Key.right }),
                    else => {},
                }
            },
        }
    }

    /// Quit. Every tab with unsaved changes is brought to the front and asked
    /// about individually.
    fn requestQuit(self: *App) void {
        if (!self.d.ed.isModified()) {
            for (self.docs.items, 0..) |doc, i| {
                if (doc.ed.isModified()) {
                    self.switchTo(i);
                    break;
                }
            }
        }
        if (self.d.ed.isModified()) return self.openPrompt(.confirm_quit, "");
        for (self.docs.items) |doc| self.removeSwap(doc);
        self.should_quit = true;
    }

    // ───────────── Clipboard ─────────────

    fn copy(self: *App, cut: bool) void {
        const gpa = self.gpa;
        // Without a selection, the whole line under the cursor is meant.
        const whole_line = self.d.ed.selection() == null;
        const maybe: iro.editor.Error!?[]u8 = if (!whole_line)
            (if (cut) self.d.ed.cut(gpa) else self.d.ed.selectedText(gpa))
        else if (cut)
            self.d.ed.cutLine(gpa)
        else if (self.d.ed.lineText(gpa)) |t| t else |e| e;
        const txt = (maybe catch return self.sayOom()) orelse return;
        defer gpa.free(txt);
        self.clip_is_line = whole_line;
        if (whole_line) {
            self.setMsg(false, "{s}", .{if (cut) self.pick("Zeile ausgeschnitten", "Line cut") else self.pick("Zeile kopiert", "Line copied")});
            if (!cut) self.triggerFlash(self.d.ed.cursor.line);
        }
        self.clipboard.clearRetainingCapacity();
        self.clipboard.appendSlice(gpa, txt) catch {};
        // Also to the system clipboard (via the terminal).
        self.vx.copyToSystemClipboard(self.tty.writer(), txt, gpa) catch {};
    }

    /// Puts the selection into the system's primary selection (paste with
    /// middle click, in iro and any other program). The regular clipboard for
    /// Ctrl+V stays untouched, so selected text can still be replaced by
    /// pasting.
    fn copyPrimary(self: *App) void {
        const gpa = self.gpa;
        const txt = (self.d.ed.selectedText(gpa) catch return) orelse return;
        defer gpa.free(txt);
        if (txt.len > 1024 * 1024) return;
        const enc = std.base64.standard.Encoder;
        const buf = gpa.alloc(u8, enc.calcSize(txt.len)) catch return;
        defer gpa.free(buf);
        self.tty.writer().print("\x1b]52;p;{s}\x1b\\", .{enc.encode(buf, txt)}) catch {};
    }

    fn paste(self: *App, primary: bool) void {
        // Ask the system first (Wayland), otherwise use our own clipboard.
        const argv: []const []const u8 = if (primary)
            &.{ "wl-paste", "--primary", "--no-newline" }
        else
            &.{ "wl-paste", "--no-newline" };
        const result = fileio.runHelper(
            self.gpa,
            self.io,
            argv,
            .limited(64 * 1024 * 1024),
            .limited(64 * 1024),
        ) catch null;
        if (result) |r| {
            defer self.gpa.free(r.stdout);
            defer self.gpa.free(r.stderr);
            if (r.term == .exited and r.term.exited == 0 and r.stdout.len > 0) {
                // If the content comes from our own line cut, it is pasted back
                // as a whole line. Anything else goes to the cursor. The line
                // ending may get lost on the way, so the comparison ignores it,
                // and our own copy is inserted.
                const mine = self.clipboard.items;
                if (!primary and self.clip_is_line and
                    std.mem.eql(u8, std.mem.trimEnd(u8, r.stdout, "\n"), std.mem.trimEnd(u8, mine, "\n")))
                {
                    self.lineStart();
                    return self.insertPasted(mine);
                }
                return self.insertPasted(r.stdout);
            }
        }
        if (!primary and self.clipboard.items.len > 0) {
            self.lineStart();
            self.insertPasted(self.clipboard.items);
        }
    }

    /// Before pasting a whole line: cursor to the start of the line, so the
    /// line lands above instead of splitting the current one.
    fn lineStart(self: *App) void {
        if (!self.clip_is_line or self.d.ed.selection() != null) return;
        self.d.ed.setCursor(.{ .line = self.d.ed.cursor.line, .col = 0 }, false);
    }

    /// The terminal has delivered the whole pasted text. It goes where typing
    /// would go: into the open input line, or into the text. Menus, the
    /// settings page and the about card take no text, and with the focus in
    /// the file tree it must not land in the file behind it either.
    fn finishPaste(self: *App) void {
        self.pasting = false;
        self.paste_buf.items.len = text.unifyLineBreaks(self.paste_buf.items).len;
        const txt = self.paste_buf.items;
        if (txt.len == 0) return;
        if (self.about != null or self.settings_open or self.menu_open or self.health_open) return;
        // In an input line, take only the first line.
        const first = std.mem.sliceTo(txt, '\n');
        if (self.palette) |*p| {
            if (p.prefilled) p.input.clearRetainingCapacity();
            p.prefilled = false;
            p.enter_pending = false;
            p.input.appendSlice(self.gpa, first) catch {};
            p.selected = 0;
            p.stale = true;
        } else if (self.prompt) |*p| {
            p.input.appendSlice(self.gpa, first) catch {};
            if (p.kind == .search or p.kind == .replace_find) self.runSearch(true, true);
        } else if (self.focus == .tree) {
            self.say(true, "Einfügen geht nur im Text ({s} wechselt dorthin)", "Pasting only works in the text ({s} goes there)", .{"Esc"});
        } else {
            self.closeComp();
            if (self.cfg.vim_mode and (self.vim.mode == .visual or self.vim.mode == .visual_line)) {
                if (self.vim.visualRange(&self.d.ed)) |r| self.d.ed.selectRange(r);
                self.vim.mode = .normal;
                self.vim.from_editor_sel = false;
                self.vim.clearPending();
            }
            self.insertPasted(txt);
            self.d.follow = true;
        }
    }

    fn insertPasted(self: *App, txt: []const u8) void {
        if (self.locked()) return;
        self.d.ed.insertText(txt) catch |err| switch (err) {
            error.InvalidUtf8 => self.say(true, "Einfügen abgelehnt: Inhalt ist kein gültiger Text", "Paste refused: the content is not valid text", .{}),
            error.OutOfMemory => self.sayOom(),
        };
    }

    // ───────────── Command palette ─────────────

    /// Opens the search box and fills it according to its kind.
    fn openPalette(self: *App, mode: PaletteMode) void {
        self.closePalette();
        self.msg_len = 0;
        var pal: Palette = .{ .mode = mode, .arena = .init(self.gpa) };
        const arena = pal.arena.allocator();
        var list: std.ArrayList(PaletteItem) = .empty;

        switch (mode) {
            .commands => {
                for (config.cmd_specs) |spec| {
                    if (!spec.in_palette) continue;
                    var k = self.cfg.keyLabel(spec.cmd);
                    if (spec.cmd == .open_path and k.len == 0) {
                        const open_k = self.cfg.keyLabel(.open);
                        if (open_k.len > 0) k = std.fmt.allocPrint(arena, "{s}, Tab", .{open_k}) catch "";
                    }
                    list.append(arena, .{ .name = spec.name.in(self.lang), .key = k, .action = .{ .cmd = spec.cmd } }) catch break;
                }
                if (self.docs.items.len > 1) {
                    for (self.docs.items, 0..) |doc, i| {
                        const name = self.pickFmt(arena, "Gehe zu Tab: {s}", "Go to tab: {s}", .{doc.name(self.lang)});
                        const key = if (i < 9) std.fmt.allocPrint(arena, "Alt+{d}", .{i + 1}) catch "" else "";
                        list.append(arena, .{ .name = name, .key = key, .action = .{ .tab = i } }) catch break;
                    }
                }
            },
            .files => {
                if (!self.ensureTree()) return pal.arena.deinit();
                self.fileScopes(&pal, arena) catch return pal.arena.deinit();
                _ = self.upshiftToForge();
                self.palette = pal;
                self.enterScope(0);
                return;
            },
            .dirs => {
                const result = fileio.runHelper(
                    self.gpa,
                    self.io,
                    &.{ "zoxide", "query", "--list" },
                    .limited(4 * 1024 * 1024),
                    .limited(64 * 1024),
                ) catch {
                    pal.arena.deinit();
                    return self.say(true, "zoxide ist nicht installiert oder antwortet nicht", "zoxide is not installed or not responding", .{});
                };
                defer self.gpa.free(result.stdout);
                defer self.gpa.free(result.stderr);
                const home = self.env.get("HOME") orelse "";
                var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
                while (lines.next()) |line| {
                    if (!std.unicode.utf8ValidateSlice(line)) continue;
                    const dir = arena.dupe(u8, line) catch break;
                    // For display, the home directory is shortened to "~".
                    const name = if (home.len > 1 and std.mem.startsWith(u8, dir, home) and (dir.len == home.len or dir[home.len] == '/'))
                        std.fmt.allocPrint(arena, "~{s}", .{dir[home.len..]}) catch dir
                    else
                        dir;
                    list.append(arena, .{ .name = name, .action = .{ .dir = dir } }) catch break;
                }
                if (list.items.len == 0) {
                    pal.arena.deinit();
                    return self.say(false, "zoxide kennt noch keine Ordner", "zoxide does not know any folders yet", .{});
                }
            },
            .versions => if (!self.fillVersions(&list, arena)) return pal.arena.deinit(),
            .grep => return self.openGrep(pal),
        }
        for (list.items, 0..) |*item, i| item.order = @intCast(i);
        pal.all = list.items;
        self.palette = pal;
    }

    /// Alt+R: earlier versions of the current file, newest first, each with
    /// how long ago it was written and how much differs from the text now.
    fn fillVersions(self: *App, list: *std.ArrayList(PaletteItem), arena: Allocator) bool {
        const path = self.d.path orelse {
            self.say(false, "Erst speichern: ohne Dateinamen gibt es keine Versionen", "Save first: without a file name there are no versions", .{});
            return false;
        };
        var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = self.statePath(&root_buf, "history") orelse return false;
        const versions = iro.history.list(arena, self.io, root, path) catch return false;
        if (versions.len == 0) {
            if (self.cfg.history) {
                self.say(false, "Von {s} gibt es noch keine früheren Versionen", "There are no earlier versions of {s} yet", .{self.d.name(self.lang)});
            } else {
                self.say(false, "Frühere Versionen sind ausgeschaltet (history = false)", "Earlier versions are switched off (history = false)", .{});
            }
            return false;
        }
        const now_text = self.d.ed.buf.toBytes(arena, "\n") catch return false;
        const now_lines = iro.gitdiff.splitLines(arena, now_text) catch return false;
        const now_ns = Io.Timestamp.now(self.io, .real).nanoseconds;
        for (versions) |v| {
            const raw = iro.history.read(arena, self.io, root, path, v) catch continue;
            const old_lines = iro.gitdiff.splitLines(arena, raw) catch continue;
            const marks = arena.alloc(iro.gitdiff.Mark, now_lines.len) catch continue;
            iro.gitdiff.marks(arena, old_lines, now_lines, marks) catch continue;
            var differ: usize = 0;
            for (marks) |m| {
                if (m != .none) differ += 1;
            }
            const ago = self.agoText(arena, now_ns - v.written_ns);
            const name = if (differ == 0)
                self.pickFmt(arena, "{s} · wie jetzt", "{s} · same as now", .{ago})
            else if (differ == 1)
                self.pickFmt(arena, "{s} · 1 Zeile anders", "{s} · 1 line differs", .{ago})
            else
                self.pickFmt(arena, "{s} · {d} Zeilen anders", "{s} · {d} lines differ", .{ ago, differ });
            list.append(arena, .{ .name = name, .action = .{ .version = v } }) catch break;
        }
        return list.items.len > 0;
    }

    /// Replaces the text with an earlier version, as one step that Ctrl+Z
    /// takes back. Nothing reaches the disk until the next save.
    fn restoreVersion(self: *App, v: iro.history.Version) void {
        if (self.locked()) return;
        const gpa = self.gpa;
        const path = self.d.path orelse return;
        var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = self.statePath(&root_buf, "history") orelse return;
        const raw = iro.history.read(gpa, self.io, root, path, v) catch |err| {
            return self.say(true, "Version lässt sich nicht lesen ({s})", "Cannot read that version ({s})", .{@errorName(err)});
        };
        defer gpa.free(raw);
        var loaded = fileio.decode(gpa, raw) catch {
            return self.say(true, "Diese Version ist eine Binärdatei", "That version is binary data", .{});
        };
        defer loaded.buf.deinit();
        const txt = loaded.buf.toBytes(gpa, "\n") catch return self.sayOom();
        defer gpa.free(txt);

        const line = self.d.ed.cursor.line;
        self.d.ed.replaceText(txt) catch |err| switch (err) {
            error.InvalidUtf8 => return self.say(true, "Diese Version ist kein Text in UTF-8", "That version is not UTF-8 text", .{}),
            error.OutOfMemory => return self.sayOom(),
        };
        self.d.ed.setCursor(.{ .line = @min(line, self.d.ed.buf.lineCount() - 1) }, false);
        self.d.follow = true;
        const ago = self.agoText(self.frame.allocator(), Io.Timestamp.now(self.io, .real).nanoseconds - v.written_ns);
        self.say(false, "Stand von {s} zurückgeholt. {s} behält ihn, {s} nimmt ihn zurück.", "Brought back the state from {s}. {s} keeps it, {s} takes it back.", .{ ago, self.cfg.keyLabel(.save), self.cfg.keyLabel(.undo) });
    }

    // ───────────── Changes from outside ─────────────

    const Outside = enum { none, reloaded, conflict, gone, unreadable };
    const Reload = enum { same, replaced, failed };

    /// Has another program changed or removed `d`'s file? An untouched tab
    /// takes the new content as one undo step. A tab with unsaved work is
    /// left alone and only reported, once per change.
    fn checkOutside(self: *App, d: *Doc) Outside {
        const path = d.path orelse return .none;
        const known = d.meta.disk orelse return .none; // not on disk yet
        const now = fileio.diskState(self.io, Io.Dir.cwd(), path) orelse {
            if (d.gone_noted) return .none;
            d.gone_noted = true;
            return .gone;
        };
        d.gone_noted = false;
        if (std.meta.eql(now, known)) return .none;
        if (d.outside_seen) |seen| if (std.meta.eql(seen, now)) return .none;
        if (d.ed.isModified()) {
            d.outside_seen = now;
            return .conflict;
        }
        return switch (self.reloadDoc(d)) {
            .same => .none,
            .replaced => .reloaded,
            .failed => blk: {
                d.outside_seen = now;
                break :blk .unreadable;
            },
        };
    }

    /// Back in iro: looks at every tab's file once and says what matters most.
    /// Returns whether anything is worth a redraw.
    fn checkAllOutside(self: *App) bool {
        var reloaded: usize = 0;
        var last: ?*Doc = null;
        var alert: ?struct { kind: Outside, doc: *Doc } = null;
        for (self.docs.items) |d| {
            switch (self.checkOutside(d)) {
                .none => {},
                .reloaded => {
                    reloaded += 1;
                    last = d;
                },
                else => |k| if (alert == null or k == .conflict) {
                    alert = .{ .kind = k, .doc = d };
                },
            }
        }
        if (alert) |a| {
            self.sayOutside(a.kind, a.doc);
        } else if (reloaded == 1) {
            self.sayOutside(.reloaded, last.?);
        } else if (reloaded > 1) {
            self.say(false, "{d} Dateien von außen geändert, neu geladen", "{d} files changed outside iro, reloaded", .{reloaded});
        }
        return alert != null or reloaded > 0;
    }

    fn sayOutside(self: *App, kind: Outside, d: *Doc) void {
        const name = d.name(self.lang);
        switch (kind) {
            .none => {},
            .reloaded => if (d == self.d) {
                self.say(false, "{s} von außen geändert, neu geladen · {s} holt den alten Stand", "{s} changed outside iro, reloaded · {s} brings back the old text", .{ name, self.cfg.keyLabel(.undo) });
            } else {
                self.say(false, "{s} von außen geändert, neu geladen", "{s} changed outside iro, reloaded", .{name});
            },
            .conflict => self.say(true, "Achtung: {s} wurde auch von außen geändert. Beim Speichern fragt iro nach.", "Careful: {s} was also changed outside iro. iro asks when you save.", .{name}),
            .gone => self.say(true, "{s} gibt es nicht mehr auf der Platte. {s} legt die Datei neu an.", "{s} is gone from disk. {s} writes it again.", .{ name, self.cfg.keyLabel(.save) }),
            .unreadable => self.say(true, "{s} wurde von außen geändert, lässt sich aber nicht neu laden", "{s} changed outside iro but cannot be reloaded", .{name}),
        }
    }

    /// Replaces the text of `d` with the file on disk, as one undo step: Ctrl+Z
    /// brings back what was there before. Afterwards the tab counts as saved.
    fn reloadDoc(self: *App, d: *Doc) Reload {
        const gpa = self.gpa;
        const path = d.path orelse return .failed;
        var loaded = fileio.load(gpa, self.io, Io.Dir.cwd(), path) catch return .failed;
        defer loaded.buf.deinit();
        const txt = loaded.buf.toBytes(gpa, "\n") catch return .failed;
        defer gpa.free(txt);
        const mine = d.ed.buf.toBytes(gpa, "\n") catch return .failed;
        defer gpa.free(mine);

        d.outside_seen = null;
        if (std.mem.eql(u8, txt, mine)) {
            // Only the time stamp moved (touch, a save without changes).
            d.meta = loaded.meta;
            d.read_only = d.view_only or d.foreign != null or d.meta.encoding != .utf8;
            d.ed.markSaved();
            return .same;
        }
        const at = d.ed.cursor;
        d.ed.replaceText(txt) catch return .failed;
        d.ed.setCursor(at, false);
        d.ed.markSaved();
        d.meta = loaded.meta;
        d.read_only = d.view_only or d.foreign != null or d.meta.encoding != .utf8;
        self.loadGitBase(d);
        return .replaced;
    }

    /// "[L]oad" at the overwrite question: the file on disk wins. The unsaved
    /// text goes into the history first and stays one Ctrl+Z away anyway.
    fn loadOverMine(self: *App) void {
        const gpa = self.gpa;
        const d = self.d;
        const path = d.path orelse return;
        var kept = false;
        if (self.cfg.history) {
            var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            if (self.statePath(&root_buf, "history")) |root| {
                if (fileio.encode(gpa, &d.ed.buf, d.meta)) |bytes| {
                    defer gpa.free(bytes);
                    kept = iro.history.keepBytes(gpa, self.io, root, path, bytes) catch false;
                } else |_| {}
            }
        }
        switch (self.reloadDoc(d)) {
            .failed => self.say(true, "{s} lässt sich nicht laden", "{s} cannot be loaded", .{d.name(self.lang)}),
            .same => self.say(false, "Auf der Platte steht dasselbe wie bei dir", "The disk holds the same text as you", .{}),
            .replaced => if (kept) {
                self.say(false, "Neu geladen. Dein Stand: {s} oder {s}", "Reloaded. Your text: {s} or {s}", .{ self.cfg.keyLabel(.undo), self.cfg.keyLabel(.history) });
            } else {
                self.say(false, "Neu geladen. {s} holt deinen Stand zurück", "Reloaded. {s} brings your text back", .{self.cfg.keyLabel(.undo)});
            },
        }
    }

    // ───────────── File search: index, scopes, recent list ─────────────

    /// Which search scopes exist. First the project (git root), otherwise an
    /// explicitly chosen folder, then always the whole home.
    fn fileScopes(self: *App, pal: *Palette, arena: Allocator) !void {
        const home = self.env.get("HOME") orelse "/";
        const tree_root = self.tree.?.root;
        const file_dir: ?[]const u8 = if (self.d.path) |path| std.fs.path.dirname(path) else null;
        // An explicitly chosen folder (at start, via zoxide) applies as long as
        // the current file isn't elsewhere. Otherwise the folder of the current
        // file counts, or without a file, the tree's. If the file lies below
        // the tree's folder, the broader tree applies.
        const base: []const u8 = if (self.search_dir) |sd|
            (if (file_dir) |fd| (if (pathUnder(fd, sd)) sd else fd) else sd)
        else if (file_dir) |fd|
            (if (pathUnder(fd, tree_root)) tree_root else fd)
        else
            tree_root;
        const explicit = if (self.search_dir) |sd| std.mem.eql(u8, base, sd) else false;
        pal.near = "";
        pal.n_scopes = 0;
        if (iro.index.gitRoot(self.io, base)) |git| {
            pal.scopes[0] = .{ .root = try arena.dupe(u8, git), .kind = .project };
            pal.n_scopes = 1;
        } else if (explicit or !pathUnder(base, home)) {
            pal.scopes[0] = .{ .root = try arena.dupe(u8, base), .kind = .folder };
            pal.n_scopes = 1;
        }
        if (pal.n_scopes == 0 or !std.mem.eql(u8, pal.scopes[0].root, home)) {
            pal.scopes[pal.n_scopes] = .{ .root = try arena.dupe(u8, home), .kind = .home };
            pal.n_scopes += 1;
        }
        // For the proximity bonus: where is the current file?
        pal.here = try arena.dupe(u8, base);
    }

    /// Activate search scope `i`: fetch (or start) the index, convert the
    /// recent list and proximity to it.
    fn enterScope(self: *App, i: usize) void {
        const p = &(self.palette orelse return);
        if (p.n_scopes == 0) return;
        p.scope = i;
        const sc = p.scopes[i];
        const arena = p.arena.allocator();
        const here = p.here;
        const root = sc.root;
        p.idx = self.indexFor(root);
        p.hits_n = std.math.maxInt(usize);
        p.selected = 0;
        p.top = 0;
        p.stale = true;
        // Paths relative to the search scope.
        const prefix_len = std.mem.trimEnd(u8, root, "/").len + 1;
        var rel: std.ArrayList([]const u8) = .empty;
        for (self.recent.items) |r| {
            if (pathUnder(r, root) and r.len > prefix_len) rel.append(arena, r[prefix_len..]) catch break;
        }
        p.recent_rel = rel.items;
        p.near = if (pathUnder(here, root) and here.len > prefix_len) here[prefix_len..] else "";
        // Files are opened relative to the root of the search scope.
        p.base = root;
    }

    /// Fetch the index for `root` from the cache. If it is finished, a refresh
    /// starts in the background; if there is none, one is built.
    fn indexFor(self: *App, root: []const u8) ?*iro.index.Index {
        var found: ?usize = null;
        for (self.indexes, 0..) |slot, k| {
            if (slot) |idx| if (std.mem.eql(u8, idx.root, root)) {
                found = k;
            };
        }
        const notify: ?iro.index.Notify = if (self.loop) |l| .{ .ctx = l, .func = notifyIndex } else null;
        if (found) |k| {
            const idx = self.indexes[k].?;
            // Move to the front.
            var j = k;
            while (j > 0) : (j -= 1) self.indexes[j] = self.indexes[j - 1];
            self.indexes[0] = idx;
            if (idx.finished and self.refresh == null) {
                self.refresh = iro.index.Index.start(self.gpa, self.io, root, .{}, notify) catch null;
            }
            return idx;
        }
        const idx = iro.index.Index.start(self.gpa, self.io, root, .{}, notify) catch {
            self.say(true, "Zu wenig Speicher für die Dateisuche", "Not enough memory for the file search", .{});
            return null;
        };
        if (self.indexes[self.indexes.len - 1]) |old| old.deinit();
        var j: usize = self.indexes.len - 1;
        while (j > 0) : (j -= 1) self.indexes[j] = self.indexes[j - 1];
        self.indexes[0] = idx;
        return idx;
    }

    fn notifyIndex(ctx: *anyopaque) void {
        const loop: *Loop = @ptrCast(@alignCast(ctx));
        // Never block: if the mailbox is full, the next notification will come.
        _ = loop.tryPostEvent(.index_progress) catch {};
    }

    /// The index has reported: collect results, swap in a finished refresh.
    fn onIndexProgress(self: *App) void {
        var changed = false;
        for (self.indexes) |slot| if (slot) |idx| {
            if (idx.poll()) changed = true;
        };
        if (self.refresh) |r| {
            _ = r.poll();
            if (r.finished) {
                self.refresh = null;
                var replaced = false;
                for (&self.indexes) |*slot| if (slot.*) |old| if (std.mem.eql(u8, old.root, r.root)) {
                    if (self.palette) |*p| if (p.idx == old) {
                        p.idx = r;
                        p.hits_n = std.math.maxInt(usize);
                    };
                    old.deinit();
                    slot.* = r;
                    replaced = true;
                    changed = true;
                    break;
                };
                if (!replaced) r.deinit();
            }
        }
        if (changed) if (self.palette) |*p| {
            p.stale = true;
        };
    }

    /// File search matches as entries for the box. Recomputed only when the
    /// query or the index has changed; if the query just grew longer, only the
    /// previous matches qualify.
    fn fileItems(self: *App, p: *Palette) []PaletteItem {
        const idx = p.idx orelse return &.{};
        _ = idx.poll();
        const entries = idx.entries.items;
        const q = p.input.items;
        const same_idx = p.hits_idx == idx;
        const grown = entries.len != p.hits_n;
        const q_same = std.mem.eql(u8, q, p.hits_query.items);
        if (!p.stale and same_idx and !grown and q_same) return p.shown.items;
        // Don't recompute everything for every chunk while indexing.
        if (same_idx and grown and q_same and !idx.finished) {
            if (p.last_rank) |t| if (t.durationTo(Io.Timestamp.now(self.io, .awake)).toMilliseconds() < 120) return p.shown.items;
        }
        var narrow = same_idx and !grown and !p.typo and p.hits_query.items.len > 0 and
            q.len > p.hits_query.items.len and std.mem.startsWith(u8, q, p.hits_query.items);
        var subset: std.ArrayList(u32) = .empty;
        defer subset.deinit(self.gpa);
        if (narrow) {
            // Out of memory: rank the whole index instead.
            if (subset.ensureTotalCapacity(self.gpa, p.hits.items.len)) {
                for (p.hits.items) |h| subset.appendAssumeCapacity(h.index);
            } else |_| narrow = false;
        }
        p.typo = iro.search.rank(self.gpa, self.io, entries, .{
            .needle = q,
            .recent = p.recent_rel,
            .near = p.near,
        }, if (narrow) subset.items else null, &p.hits) catch false;
        p.hits_query.clearRetainingCapacity();
        p.hits_query.appendSlice(self.gpa, q) catch {};
        p.hits_n = entries.len;
        p.hits_idx = idx;
        p.last_rank = Io.Timestamp.now(self.io, .awake);
        p.stale = false;

        p.shown.clearRetainingCapacity();
        for (p.hits.items[0..@min(p.hits.items.len, 500)]) |h| {
            const path = entries[h.index].path;
            p.shown.append(self.gpa, .{ .name = path, .score = h.score, .action = .{ .file = path } }) catch break;
        }
        return p.shown.items;
    }

    // ───────────── Project search ─────────────

    /// Alt+F: search across all files of the project. Takes over `opened`.
    fn openGrep(self: *App, opened: Palette) void {
        var pal = opened;
        const arena = pal.arena.allocator();
        if (!self.ensureTree()) return pal.arena.deinit();
        self.fileScopes(&pal, arena) catch return pal.arena.deinit();
        // Project or chosen folder. Outside of both the folder of the current
        // file, never the whole home.
        const sc = pal.scopes[0];
        const git = sc.kind == .project;
        pal.base = if (sc.kind == .home) pal.here else sc.root;
        const root = std.mem.trimEnd(u8, pal.base, "/");

        // The current file even if git ignores it, other tabs if unsaved.
        var tabs: std.ArrayList(iro.grep.Tab) = .empty;
        grepTab(&tabs, arena, root, self.d) catch return self.grepOom(&pal);
        for (self.docs.items) |doc| {
            if (doc != self.d and doc.ed.isModified()) grepTab(&tabs, arena, root, doc) catch return self.grepOom(&pal);
        }
        pal.project = iro.grep.Project.create(std.heap.smp_allocator, self.io, root, git, tabs.items) catch return self.grepOom(&pal);

        // Start with the selection, otherwise with the last search.
        const picked: ?[]u8 = if (self.d.ed.selection()) |s|
            (if (s.start.line == s.end.line) self.d.ed.selectedText(self.gpa) catch null else null)
        else
            null;
        defer if (picked) |t| self.gpa.free(t);
        const query = picked orelse self.grep_query.items;
        pal.input.appendSlice(self.gpa, query) catch {};
        pal.prefilled = query.len > 0;
        if (std.mem.eql(u8, query, self.grep_query.items)) if (self.grep_root) |r| {
            if (std.mem.eql(u8, r, pal.base)) pal.want_sel = self.grep_sel;
        };
        _ = self.upshiftToForge();
        self.palette = pal;
    }

    fn grepOom(self: *App, pal: *Palette) void {
        pal.arena.deinit();
        self.sayOom();
    }

    /// Adds an open file to what is searched, with its text if it is unsaved.
    fn grepTab(tabs: *std.ArrayList(iro.grep.Tab), arena: Allocator, root: []const u8, doc: *const Doc) !void {
        const path = doc.path orelse return;
        if (!pathUnder(path, if (root.len == 0) "/" else root) or path.len <= root.len + 1) return;
        if (!std.unicode.utf8ValidateSlice(path)) return;
        try tabs.append(arena, .{
            .path = path[root.len + 1 ..],
            .text = if (doc.ed.isModified()) try doc.ed.buf.toBytes(arena, "\n") else null,
        });
    }

    /// Lets go of a search without waiting for its workers.
    fn retireJob(self: *App, job: *iro.grep.Job) void {
        job.abandon();
        if (job.idle()) return job.deinit();
        self.grep_retired.append(self.gpa, job) catch job.deinit();
    }

    fn reapJobs(self: *App) void {
        var i: usize = 0;
        while (i < self.grep_retired.items.len) {
            const job = self.grep_retired.items[i];
            if (!job.idle()) {
                i += 1;
                continue;
            }
            _ = self.grep_retired.swapRemove(i);
            job.deinit();
        }
    }

    fn dropGrep(self: *App, p: *Palette) void {
        if (p.project) |project| project.cancel.store(true, .release);
        if (p.job) |j| self.retireJob(j);
        if (p.old_job) |j| self.retireJob(j);
        if (p.project) |project| project.release();
        p.job = null;
        p.old_job = null;
        p.shown_job = null;
        p.project = null;
    }

    /// The search whose matches the box shows right now.
    pub fn grepShown(p: *const Palette) ?*iro.grep.Job {
        const job = p.job orelse return null;
        if (job.hits.items.len == 0 and !job.finished) if (p.old_job) |old| return old;
        return job;
    }

    /// Matching lines as entries for the box. Starts a new search whenever the
    /// query no longer is the one being searched for.
    fn grepItems(self: *App, p: *Palette) []PaletteItem {
        const q = p.input.items;
        const same = if (p.job) |j| std.mem.eql(u8, j.query, q) and j.is_regex == self.search_regex else false;
        if (!same and (p.job != null or p.stale)) {
            self.restartGrep(p);
        }
        p.stale = false;
        if (p.job) |j| _ = j.poll();
        const show = grepShown(p);
        if (show != p.old_job) if (p.old_job) |old| {
            p.old_job = null;
            if (p.shown_job == old) p.shown_job = null;
            self.retireJob(old);
        };
        if (show != p.shown_job or show == null) p.shown.clearRetainingCapacity();
        p.shown_job = show;
        const job = show orelse return &.{};
        for (job.hits.items[p.shown.items.len..], p.shown.items.len..) |h, i| {
            p.shown.append(self.gpa, .{ .name = h.snippet, .action = .{ .hit = i } }) catch break;
        }
        if (p.want_sel > 0 and show == p.job) {
            if (p.want_sel < p.shown.items.len) {
                p.selected = p.want_sel;
                p.want_sel = 0;
            } else if (job.finished) {
                p.selected = p.shown.items.len -| 1;
                p.want_sel = 0;
            }
        }
        return p.shown.items;
    }

    fn restartGrep(self: *App, p: *Palette) void {
        const q = p.input.items;
        // Keep whichever list is on screen until the new search has matches.
        const show = grepShown(p);
        if (p.job) |j| if (j != show) self.retireJob(j);
        if (p.old_job) |j| if (j != show) self.retireJob(j);
        p.job = null;
        p.old_job = null;
        p.pattern_err = "";
        var usable = q.len >= iro.grep.min_query;
        if (usable and self.search_regex) {
            var err_buf: [128]u8 = undefined;
            var err_len: usize = 0;
            if (iro.regex.Regex.compileSmart(self.gpa, q, &err_buf, &err_len)) |compiled| {
                var re = compiled;
                re.deinit();
            } else |_| {
                usable = false;
                p.pattern_err = p.arena.allocator().dupe(u8, if (err_len > 0) err_buf[0..err_len] else "?") catch "?";
            }
        }
        if (usable) {
            const notify: ?iro.index.Notify = if (self.loop) |l| .{ .ctx = l, .func = notifyIndex } else null;
            p.job = iro.grep.Job.start(p.project.?, q, self.search_regex, .{}, notify) catch blk: {
                self.sayOom();
                break :blk null;
            };
        }
        if (p.job != null) {
            p.old_job = show;
            if (show) |j| j.abandon();
        } else if (show) |j| {
            p.shown_job = null;
            self.retireJob(j);
        }
    }

    /// Enter came before there was a match. Open the first one now, if any.
    fn grepEnterPending(self: *App) void {
        const p = &(self.palette orelse return);
        if (!p.enter_pending) return;
        const items = self.paletteItems();
        const job = p.job orelse return;
        if (grepShown(p) != job) return;
        if (items.len > 0) return self.runPaletteItem(items[@min(p.selected, items.len - 1)]);
        if (job.finished) p.enter_pending = false;
    }

    /// Opens the file of a match with the cursor on it. F3 goes on from there.
    fn openHit(self: *App, i: usize) void {
        const gpa = self.gpa;
        const p = &self.palette.?;
        const job = grepShown(p) orelse return;
        const h = job.hits.items[i];
        const line = h.line;
        const col = h.col;
        const path = std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.trimEnd(u8, p.base, "/"), h.path }) catch return self.sayOom();
        const want = gpa.dupe(u8, path) catch {
            gpa.free(path);
            return self.sayOom();
        };
        defer gpa.free(want);
        self.last_search.clearRetainingCapacity();
        self.last_search.appendSlice(gpa, job.query) catch {};
        self.rememberGrep(p, i);
        self.closePalette();
        self.openPath(path, false);
        // Could not be opened: the message says why, the cursor stays put.
        const now = self.d.path orelse return;
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real: []const u8 = if (Io.Dir.cwd().realPathFile(self.io, want, &real_buf)) |n| real_buf[0..n] else |_| want;
        if (!std.mem.eql(u8, now, want) and !self.sameRealPath(now, real)) return;
        // A selection taken along as the query must not leave Vim in Visual.
        if (self.cfg.vim_mode) self.vim.resetToNormal(&self.d.ed);
        const buf = &self.d.ed.buf;
        const target = @min(line, buf.lineCount() - 1);
        self.d.ed.setCursor(.{ .line = target, .col = text.snap(buf.line(target), @min(col, buf.line(target).len)) }, false);
        self.d.follow = true;
        self.show_hits = true;
        self.triggerFlash(target);
    }

    fn rememberGrep(self: *App, p: *const Palette, sel: usize) void {
        self.grep_query.clearRetainingCapacity();
        self.grep_query.appendSlice(self.gpa, p.input.items) catch {};
        self.grep_sel = sel;
        if (self.grep_root) |r| self.gpa.free(r);
        self.grep_root = self.gpa.dupe(u8, p.base) catch null;
    }

    /// Remembers an opened file (newest first, at most 100) and writes the list
    /// to ~/.local/state/iro/zuletzt.
    fn rememberRecent(self: *App, path: []const u8) void {
        if (self.recent.items.len > 0 and std.mem.eql(u8, self.recent.items[0], path)) return;
        const gpa = self.gpa;
        for (self.recent.items, 0..) |r, i| {
            if (std.mem.eql(u8, r, path)) {
                const keep = self.recent.orderedRemove(i);
                self.recent.insert(gpa, 0, keep) catch gpa.free(keep);
                return self.saveRecent();
            }
        }
        const copy_path = gpa.dupe(u8, path) catch return;
        self.recent.insert(gpa, 0, copy_path) catch return gpa.free(copy_path);
        while (self.recent.items.len > 100) gpa.free(self.recent.pop().?);
        self.saveRecent();
    }

    fn saveRecent(self: *App) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const file = self.statePath(&buf, "zuletzt") orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        for (self.recent.items) |r| {
            out.appendSlice(self.gpa, r) catch return;
            out.append(self.gpa, '\n') catch return;
        }
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, std.fs.path.dirname(file) orelse return) catch return;
        fileio.writeAtomicMode(self.io, cwd, file, out.items, fileio.private_file) catch {};
    }

    fn loadRecent(self: *App) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const file = self.statePath(&buf, "zuletzt") orelse return;
        const raw = Io.Dir.cwd().readFileAlloc(self.io, file, self.gpa, .limited(256 * 1024)) catch return;
        defer self.gpa.free(raw);
        var lines = std.mem.tokenizeScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (self.recent.items.len >= 100) break;
            if (line.len == 0 or line[0] != '/' or !std.unicode.utf8ValidateSlice(line)) continue;
            const copy_line = self.gpa.dupe(u8, line) catch return;
            self.recent.append(self.gpa, copy_line) catch return self.gpa.free(copy_line);
        }
    }

    fn loadPositions(self: *App) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const file = self.statePath(&buf, "positions") orelse return;
        const raw = Io.Dir.cwd().readFileAlloc(self.io, file, self.gpa, .limited(256 * 1024)) catch return;
        defer self.gpa.free(raw);
        self.positions.parse(self.gpa, raw);
    }

    fn savePositions(self: *App) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const file = self.statePath(&buf, "positions") orelse return;
        const out = self.positions.format(self.gpa) catch return;
        defer self.gpa.free(out);
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, std.fs.path.dirname(file) orelse return) catch return;
        fileio.writeAtomicMode(self.io, cwd, file, out, fileio.private_file) catch {};
    }

    fn recordDocPosition(self: *App, doc: *const Doc) bool {
        if (!self.cfg.remember_position or doc.title != null or doc.meta.disk == null) return false;
        const path = doc.path orelse return false;
        const c = doc.ed.cursor;
        const col1 = iro.positions.charCol1(doc.ed.buf.line(c.line), c.col);
        return self.positions.record(self.gpa, path, c.line + 1, col1) catch false;
    }

    fn rememberPosition(self: *App, doc: *const Doc) void {
        if (self.recordDocPosition(doc)) self.savePositions();
    }

    fn saveAllPositions(self: *App) void {
        var changed = false;
        for (self.docs.items) |doc| {
            if (self.recordDocPosition(doc)) changed = true;
        }
        if (changed) self.savePositions();
    }

    fn restorePosition(self: *App, doc: *Doc) void {
        if (!self.cfg.remember_position or doc.title != null or doc.meta.disk == null or doc.start_flash) return;
        const path = doc.path orelse return;
        const saved = self.positions.lookup(path) orelse return;
        const buf = &doc.ed.buf;
        const line = @min(saved.line - 1, buf.lineCount() - 1);
        const col = iro.cli.byteCol(buf.line(line), saved.col);
        doc.ed.setCursor(.{ .line = line, .col = col }, false);
        doc.follow = true;
    }

    fn closePalette(self: *App) void {
        if (self.palette) |*p| {
            if (p.mode == .grep) {
                if (p.input.items.len > 0 and !std.mem.eql(u8, p.input.items, self.grep_query.items)) self.rememberGrep(p, 0);
                self.dropGrep(p);
            }
            p.input.deinit(self.gpa);
            p.shown.deinit(self.gpa);
            p.hits.deinit(self.gpa);
            p.hits_query.deinit(self.gpa);
            p.arena.deinit();
        }
        self.palette = null;
    }

    /// What the box shows for the current query, best first. Without a query
    /// everything appears in its original order. Recomputed only when the query
    /// has changed.
    pub fn paletteItems(self: *App) []PaletteItem {
        const p = &(self.palette orelse return &.{});
        if (p.mode == .files) return self.fileItems(p);
        if (p.mode == .grep) return self.grepItems(p);
        if (!p.stale) return p.shown.items;
        p.shown.clearRetainingCapacity();
        for (p.all) |item| {
            const maybe = if (p.mode == .commands)
                iro.fuzzy.score(p.input.items, item.name)
            else
                iro.fuzzy.scorePath(p.input.items, item.name);
            const sc = maybe orelse continue;
            var scored = item;
            scored.score = sc;
            p.shown.append(self.gpa, scored) catch break;
        }
        std.mem.sortUnstable(PaletteItem, p.shown.items, {}, struct {
            fn better(_: void, a: PaletteItem, b: PaletteItem) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.order < b.order;
            }
        }.better);
        p.stale = false;
        return p.shown.items;
    }

    /// Enter in the search box: run the selected entry.
    fn runPaletteItem(self: *App, item: PaletteItem) void {
        const gpa = self.gpa;
        switch (item.action) {
            .cmd => |c| {
                self.closePalette();
                self.runCommand(c);
            },
            .tab => |i| {
                self.closePalette();
                self.switchTo(i);
            },
            .file => |rel| {
                // The path lives in the box's memory, so copy it first.
                const path = std.fs.path.join(gpa, &.{ self.palette.?.base, rel }) catch return;
                self.closePalette();
                self.openPath(path, false);
            },
            .dir => |d| {
                const dir = gpa.dupe(u8, d) catch return;
                defer gpa.free(dir);
                self.closePalette();
                if (!self.ensureTree()) return;
                self.tree.?.setRoot(self.io, dir) catch |err| return self.treeFailed(err);
                self.tree_top = 0;
                if (self.search_dir) |old| gpa.free(old);
                self.search_dir = gpa.dupe(u8, dir) catch null;
                // Jumping into a folder usually means wanting a file there.
                self.openPalette(.files);
            },
            .version => |v| {
                const name = gpa.dupe(u8, v.name) catch return self.sayOom();
                defer gpa.free(name);
                self.closePalette();
                self.restoreVersion(.{ .name = name, .written_ns = v.written_ns });
            },
            .hit => |i| self.openHit(i),
        }
    }

    /// Switch from the search box to the input line to type a path.
    fn paletteToPathPrompt(self: *App, initial: []const u8) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const start = if (initial.len > 0)
            initial
        else
            std.fmt.bufPrint(&buf, "{s}/", .{std.mem.trimEnd(u8, self.palette.?.base, "/")}) catch "";
        // First open the input line (copies the text), then close the box.
        self.openPrompt(.open, start);
        self.closePalette();
    }

    fn paletteKey(self: *App, key: Key) void {
        const cp = key.codepoint;
        const p = &self.palette.?;
        const items = self.paletteItems();
        const page: usize = @max(self.pal_box.rows, 1);

        if (cp == Key.escape or key.matches('p', .{ .ctrl = true })) return self.closePalette();
        if (cp == Key.enter) {
            // Typed faster than searched: what is on screen still belongs to
            // the previous query, so wait for the first real match.
            if (p.mode == .grep) if (p.job) |job| if (job.hits.items.len == 0) {
                p.enter_pending = !job.finished;
                return;
            };
            if (p.selected >= items.len) return;
            return self.runPaletteItem(items[p.selected]);
        }
        p.enter_pending = false;
        if (p.mode == .grep) {
            p.want_sel = 0;
            if (key.matches('r', .{ .alt = true }) or key.matches('R', .{ .alt = true })) {
                self.search_regex = !self.search_regex;
                p.selected = 0;
                p.stale = true;
                return;
            }
        }
        // In file search, Tab leads to the input line for full paths.
        if (cp == Key.tab and p.mode == .files) return self.paletteToPathPrompt("");
        // Ctrl+O again: switch the search scope (project ↔ whole home).
        if (p.mode == .files) if (self.cfg.matchKey(key, false)) |c| if (c == .open) {
            return self.enterScope((p.scope + 1) % @max(p.n_scopes, 1));
        };
        switch (cp) {
            Key.up => p.selected -|= 1,
            Key.down => p.selected += 1,
            Key.page_up => p.selected -|= page,
            Key.page_down => p.selected += page,
            Key.home => p.selected = 0,
            Key.end => p.selected = items.len,
            Key.backspace => {
                if (key.mods.ctrl or p.prefilled) {
                    p.input.clearRetainingCapacity();
                    p.prefilled = false;
                } else {
                    p.input.items.len = text.prevBoundary(p.input.items, p.input.items.len);
                }
                p.selected = 0;
                p.stale = true;
            },
            else => {
                if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
                const t = key.text orelse return;
                // Starting with "/" or "~" means typing a path, not searching.
                if (p.mode == .files and p.input.items.len == 0 and (t[0] == '/' or t[0] == '~')) {
                    return self.paletteToPathPrompt(t);
                }
                if (p.prefilled) p.input.clearRetainingCapacity();
                p.prefilled = false;
                p.input.appendSlice(self.gpa, t) catch return;
                p.selected = 0;
                p.stale = true;
            },
        }
        // The selection stays within the list, even if it just got shorter.
        p.selected = @min(p.selected, self.paletteItems().len -| 1);
    }

    /// Runs a command, whether by key or from the command palette.
    fn runCommand(self: *App, cmd: Cmd) void {
        const ed = &self.d.ed;
        self.msg_len = 0;
        self.d.follow = true;
        switch (cmd) {
            .save, .save_as => {
                if (self.saveLocked()) return;
            },
            .undo, .redo, .cut, .paste, .replace, .comment, .duplicate_line, .line_up, .line_down => {
                if (self.locked()) return;
            },
            else => {},
        }
        switch (cmd) {
            .palette => self.openPalette(.commands),
            .save => self.save(.{}),
            .save_as => self.openPrompt(.save_as, self.d.path orelse ""),
            .history => self.openPalette(.versions),
            .open => self.openPalette(.files),
            .open_path => self.openOpenPrompt(),
            .jump_dir => self.openPalette(.dirs),
            .grep => self.openPalette(.grep),
            .new_tab => self.newTab(),
            .close_tab => self.requestClose(),
            .next_tab => self.cycleTab(1),
            .prev_tab => self.cycleTab(-1),
            .search => self.openSearch(),
            .search_next => {
                self.show_hits = true;
                self.runSearch(true, false);
            },
            .goto_line => self.openPrompt(.goto_line, ""),
            .matching_bracket => {
                if (ed.bracketPair(50_000)) |pair| {
                    ed.setCursor(pair[1], false);
                    self.d.follow = true;
                } else {
                    self.say(false, "Keine passende Klammer am Cursor", "No matching bracket at the cursor", .{});
                }
            },
            .next_change => self.jumpGitChange(true),
            .prev_change => self.jumpGitChange(false),
            .replace => {
                self.search_origin = if (ed.selection()) |sel| sel.start else ed.cursor;
                self.openReplace();
            },
            .comment => {
                const lang = self.d.lang orelse return self.say(false, "Für diese Datei kennt iro kein Kommentarzeichen", "iro knows no comment marker for this file", .{});
                if (lang.line_comments.len == 0) {
                    const bc = lang.block_comment orelse return self.say(false, "{s} hat keine Kommentare", "{s} has no comments", .{lang.name});
                    const done = ed.toggleBlockComment(bc.open, bc.close) catch return self.sayOom();
                    if (!done) return self.say(false, "Hier steht schon {s}, Blockkommentare lassen sich nicht verschachteln", "This already contains {s}, block comments cannot be nested", .{bc.close});
                    return;
                }
                ed.toggleComment(lang.line_comments[0]) catch return self.sayOom();
            },
            .duplicate_line => {
                ed.duplicateLine() catch return self.sayOom();
                self.triggerFlash(ed.cursor.line);
            },
            .line_up => if (ed.moveLine(true) catch return self.sayOom()) {
                self.triggerFlash(ed.cursor.line);
            },
            .line_down => if (ed.moveLine(false) catch return self.sayOom()) {
                self.triggerFlash(ed.cursor.line);
            },
            .undo => {
                const did = ed.undo() catch return self.sayOom();
                if (!did) self.say(false, "Nichts rückgängig zu machen", "Nothing to undo", .{});
            },
            .redo => {
                const did = ed.redo() catch return self.sayOom();
                if (!did) self.say(false, "Nichts zu wiederholen", "Nothing to redo", .{});
            },
            .select_all => {
                ed.selectAll();
                if (self.cfg.vim_mode and self.vim.mode != .insert) self.vim.enterFromEditorSelection(ed);
            },
            .copy => self.copy(false),
            .cut => self.copy(true),
            .paste => self.paste(false),
            .doc_start => ed.moveDocStart(false),
            .doc_end => ed.moveDocEnd(false),
            .tree => self.toggleTree(),
            .tree_here => {
                const path = self.d.path orelse return self.say(false, "Diese Datei hat noch keinen Ordner", "This file has no folder yet", .{});
                const dir = std.fs.path.dirname(path) orelse "/";
                if (!self.ensureTree()) return;
                _ = self.upshiftToForge();
                const t = &self.tree.?;
                if (!std.mem.eql(u8, t.root, dir)) t.setRoot(self.io, dir) catch |err| return self.treeFailed(err);
                _ = t.selectPath(path);
                self.tree_visible = true;
                self.focus = .tree;
                self.tree_follow = true;
                self.tree_on_header = false;
            },
            .tree_up => {
                if (!self.ensureTree()) return;
                _ = self.upshiftToForge();
                self.tree_visible = true;
                self.focus = .tree;
                self.treeUp();
            },
            .tree_hidden => {
                if (!self.ensureTree()) return;
                const t = &self.tree.?;
                t.toggleHidden(self.io) catch |err| return self.treeFailed(err);
                self.setMsg(false, "{s}", .{if (t.show_hidden) self.pick("Punkt-Dateien sichtbar", "Dotfiles shown") else self.pick("Punkt-Dateien ausgeblendet", "Dotfiles hidden")});
            },
            .tree_refresh => {
                if (!self.ensureTree()) return;
                self.tree.?.refresh(self.io) catch |err| return self.treeFailed(err);
                self.say(false, "Dateibaum neu gelesen", "File tree reloaded", .{});
            },
            .tree_new_file, .tree_new_dir, .tree_rename, .tree_trash => {
                // The tree must be visible, otherwise nobody knows what this is
                // about.
                if (!self.ensureTree()) return;
                _ = self.upshiftToForge();
                self.tree_visible = true;
                self.focus = .tree;
                self.treeAsk(switch (cmd) {
                    .tree_new_file => .tree_new_file,
                    .tree_new_dir => .tree_new_dir,
                    .tree_rename => .tree_rename,
                    else => .confirm_trash,
                });
            },
            .minimap => {
                // What is visible gets toggled. In Blade the minimap is off
                // even if the config enables it.
                const shown = self.cfg.minimap and (self.gear == .forge or self.minimap_forced);
                self.cfg.minimap = !shown;
                self.minimap_forced = !shown;
                self.setMsg(false, "{s}", .{if (self.cfg.minimap) self.pick("Minimap eingeblendet", "Minimap shown") else self.pick("Minimap ausgeblendet", "Minimap hidden")});
            },
            .gear => self.shiftGear(if (self.gear == .blade) .forge else .blade),
            .vim_mode => {
                self.cfg.vim_mode = !self.cfg.vim_mode;
                self.vim.resetToNormal(&self.d.ed);
                self.setMsg(false, "{s}", .{if (self.cfg.vim_mode) self.pick("Vim-Modus eingeschaltet (Menü: F10)", "Vim mode on (menu: F10)") else self.pick("Vim-Modus ausgeschaltet", "Vim mode off")});
            },
            .complete => self.startComplete(),
            .wrap => {
                self.cfg.wrap = !self.cfg.wrap;
                self.d.left_col = 0;
                self.setMsg(false, "{s}", .{if (self.cfg.wrap) self.pick("Zeilenumbruch eingeschaltet", "Soft wrap on") else self.pick("Zeilenumbruch ausgeschaltet", "Soft wrap off")});
            },
            .split => self.toggleSplit(),
            .hints => self.toggleHints(),
            .settings => self.openSettings(),
            .open_config => self.openConfigFile(),
            .reload_config => self.loadConfig(true),
            .health => self.openHealth(),
            .help => self.openHelp(),
            .menu => self.openMenu(),
            .about => self.openAbout(),
            .quit => self.requestQuit(),
        }
    }

    // ───────────── Main menu and About ─────────────

    /// Is a card (palette, menu, About) currently covering the text?
    pub fn overlayOpen(self: *const App) bool {
        return self.palette != null or self.menu_open or self.about != null or self.settings_open or self.health_open;
    }

    fn openMenu(self: *App) void {
        self.closeComp();
        self.focus = .text;
        self.menu_open = true;
        self.menu_sel = iro.menu.first();
    }

    fn closeMenu(self: *App) void {
        self.menu_open = false;
    }

    /// Close first, then run. That way the command itself can open a card or a
    /// prompt.
    fn runMenuItem(self: *App, index: usize) void {
        if (!iro.menu.isItem(index)) return;
        self.closeMenu();
        self.runCommand(iro.menu.entries[index].cmd.?);
    }

    fn menuKey(self: *App, key: Key) void {
        const cp = key.codepoint;
        const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        switch (cp) {
            Key.escape, Key.f10 => return self.closeMenu(),
            Key.up => self.menu_sel = iro.menu.move(self.menu_sel, -1),
            Key.down => self.menu_sel = iro.menu.move(self.menu_sel, 1),
            Key.tab => self.menu_sel = iro.menu.move(self.menu_sel, if (key.mods.shift) -1 else 1),
            Key.home, Key.page_up => self.menu_sel = iro.menu.first(),
            Key.end, Key.page_down => self.menu_sel = iro.menu.last(),
            Key.enter, Key.space => if (plain) self.runMenuItem(self.menu_sel),
            else => {
                if (plain) {
                    if (iro.menu.byHotkey(cp, self.lang)) |i| return self.runMenuItem(i);
                }
                // Pressing Ctrl+S with the menu open means saving.
                if (self.cfg.matchKey(key, false)) |cmd| {
                    self.closeMenu();
                    if (cmd != .menu) self.runCommand(cmd);
                }
            },
        }
    }

    // ───────────── Settings page ─────────────

    fn openSettings(self: *App) void {
        self.closeComp();
        self.closeMenu();
        self.focus = .text;
        self.settings_open = true;
        self.set_capture = false;
        if (!iro.settings.selectable(self.set_sel)) self.set_sel = iro.settings.first();
    }

    fn closeSettings(self: *App) void {
        self.settings_open = false;
        self.set_capture = false;
    }

    /// Is the setting in init.lua? Then do nothing, just explain.
    fn settingPinned(self: *App, item: iro.settings.Item) bool {
        const pinned = if (item.cmd) |c| self.cfg.keyPinned(c) else self.cfg.isPinned(item.lua);
        if (pinned) {
            const pl = if (item.cmd) |c| self.cfg.keyPinLine(c) else self.cfg.pinLine(item.lua);
            if (pl > 0) {
                self.say(false, "„{s}“ legt deine init.lua fest (Zeile {d}) — O springt direkt hin", "\"{s}\" is set in your init.lua (line {d}) — press O to jump there", .{ item.label.in(self.lang), pl });
            } else {
                self.say(false, "„{s}“ legt deine init.lua fest — O öffnet sie", "\"{s}\" is set in your init.lua — press O to open it", .{item.label.in(self.lang)});
            }
        }
        return pinned;
    }

    /// Write the choices to gewaehlt.lua and reload everything immediately.
    fn commitChosen(self: *App, what: []const u8) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = self.chosenPath(&buf) orelse return self.say(true, "Kein Config-Ordner gefunden", "No config folder found", .{});
        const txt = self.chosen.render(self.gpa, self.lang) catch return self.sayOom();
        defer self.gpa.free(txt);
        const cwd = Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(self.io, dir) catch {};
        fileio.writeAtomic(self.io, cwd, path, txt) catch |err| {
            return self.say(true, "gewaehlt.lua nicht geschrieben ({s})", "gewaehlt.lua not written ({s})", .{@errorName(err)});
        };
        self.loadConfig(true);
        if (!self.msg_bad) self.setMsg(false, "{s}", .{what});
    }

    /// An entry was pressed or changed with ←/→.
    fn changeSetting(self: *App, index: usize, dir: isize) void {
        if (!iro.settings.selectable(index)) return;
        const item = iro.settings.items[index];
        const gpa = self.gpa;
        if (item.kind == .open_init) {
            self.closeSettings();
            return self.openConfigFile();
        }
        if (self.settingPinned(item)) return;
        var msg_buf: [160]u8 = undefined;
        switch (item.kind) {
            .toggle => {
                const now = !(self.cfg.boolPtr(item.lua) orelse return).*;
                var defaults: config.Config = .{};
                if (now == (defaults.boolPtr(item.lua) orelse return).*) {
                    self.chosen.unset(gpa, item.lua, false);
                } else self.chosen.set(gpa, item.lua, if (now) "true" else "false") catch return self.sayOom();
                self.commitChosen(self.tr(&msg_buf, "{s}: {s}", "{s}: {s}", .{ item.label.in(self.lang), if (now) (if (self.lang == .en) "on" else "an") else (if (self.lang == .en) "off" else "aus") }));
            },
            .theme => {
                const picked = iro.settings.cycleThemeWithCustom(self.cfg.theme_name, self.cfg.custom_themes.items, dir);
                var name_buf: [48]u8 = undefined;
                const nlen = @min(picked.len, name_buf.len);
                @memcpy(name_buf[0..nlen], picked[0..nlen]);
                const name = name_buf[0..nlen];
                if (std.mem.eql(u8, name, "terminal")) {
                    self.chosen.unset(gpa, item.lua, false);
                } else {
                    var lit_buf: [64]u8 = undefined;
                    const lit = std.fmt.bufPrint(&lit_buf, "\"{s}\"", .{name}) catch return;
                    self.chosen.set(gpa, item.lua, lit) catch return self.sayOom();
                }
                self.commitChosen(self.tr(&msg_buf, "Farbsatz: {s}", "Color scheme: {s}", .{name}));
            },
            .tab_width => {
                const cur: isize = @intCast(self.cfg.tab_width);
                const now: usize = @intCast(@mod(cur - 1 + dir, 16) + 1);
                if (now == 4) {
                    self.chosen.unset(gpa, item.lua, false);
                } else {
                    const lit = std.fmt.bufPrint(&msg_buf, "{d}", .{now}) catch return;
                    self.chosen.set(gpa, item.lua, lit) catch return self.sayOom();
                }
                self.commitChosen(self.tr(&msg_buf, "Tab-Breite: {d}", "Tab width: {d}", .{now}));
            },
            .indent => {
                const now = iro.settings.cycleIndent(self.cfg.soft_tabs, dir);
                if (now) |v| {
                    self.chosen.set(gpa, item.lua, if (v) "true" else "false") catch return self.sayOom();
                } else self.chosen.unset(gpa, item.lua, false);
                // "Automatic" only takes effect again for freshly opened files.
                self.commitChosen(self.tr(&msg_buf, "Einrücken mit: {s}", "Indent with: {s}", .{iro.settings.indentName(now, self.lang)}));
            },
            .gear => {
                const now = iro.settings.cycleGear(self.cfg.gear, dir);
                if (now) |g| {
                    self.chosen.set(gpa, item.lua, iro.settings.gearLua(g)) catch return self.sayOom();
                } else self.chosen.unset(gpa, item.lua, false);
                // Applies from the next start; Alt+G switches right now.
                self.commitChosen(self.tr(&msg_buf, "Gear beim Start: {s} (jetzt wechseln: {s})", "Gear at startup: {s} (switch now: {s})", .{ iro.settings.gearName(now, self.lang), self.cfg.keyLabel(.gear) }));
            },
            .language => {
                const now = iro.settings.cycleLanguage(self.cfg.language, dir);
                if (now) |l| {
                    self.chosen.set(gpa, item.lua, iro.settings.languageLua(l)) catch return self.sayOom();
                } else self.chosen.unset(gpa, item.lua, false);
                // The message already in the new language, which applies
                // immediately.
                const will = now orelse self.sys_lang;
                const name = iro.settings.languageName(now, will);
                self.commitChosen(switch (will) {
                    .de => std.fmt.bufPrint(&msg_buf, "Sprache: {s}", .{name}) catch "",
                    .en => std.fmt.bufPrint(&msg_buf, "Language: {s}", .{name}) catch "",
                });
            },
            .key => {
                self.set_capture = true;
                self.say(false, "Drück die neue Taste für „{s}“ (Entf: keine Taste, Esc: abbrechen)", "Press the new key for \"{s}\" (Del: no key, Esc: cancel)", .{item.label.in(self.lang)});
            },
            .header, .open_init => {},
        }
    }

    /// Del: back to the default.
    fn resetSetting(self: *App, index: usize) void {
        if (!iro.settings.selectable(index)) return;
        const item = iro.settings.items[index];
        if (item.kind == .open_init) return;
        if (self.settingPinned(item)) return;
        const is_key = item.kind == .key;
        if (!self.chosen.has(item.lua, is_key)) return self.say(false, "„{s}“ steht schon auf der Vorgabe", "\"{s}\" is already at its default", .{item.label.in(self.lang)});
        self.chosen.unset(self.gpa, item.lua, is_key);
        var msg_buf: [160]u8 = undefined;
        self.commitChosen(self.tr(&msg_buf, "„{s}“ wieder auf der Vorgabe", "\"{s}\" back to its default", .{item.label.in(self.lang)}));
    }

    /// New key for a command. Empty `label`: no key.
    fn assignKey(self: *App, cmd: Cmd, label: []const u8) void {
        const gpa = self.gpa;
        const idx = @intFromEnum(cmd);
        const spec = config.cmd_specs[idx];
        var msg_buf: [200]u8 = undefined;
        const name = spec.name.in(self.lang);
        var msg: []const u8 = self.tr(&msg_buf, "„{s}“: keine Taste", "\"{s}\": no key", .{name});
        if (label.len > 0) {
            const kb = (config.KeyBind.parse(gpa, label) catch null) orelse return self.say(true, "Diese Taste kann iro nicht belegen", "iro can't bind this key", .{});
            defer kb.deinit(gpa);
            const shown = kb.labelIn(self.lang);
            msg = self.tr(&msg_buf, "„{s}“: {s}", "\"{s}\": {s}", .{ name, shown });
            // Who has the key already? A default makes way by itself, a chosen
            // binding is cleared, one from init.lua stays (then this key is not
            // available).
            for (config.cmd_specs, 0..) |other, j| {
                if (j == idx) continue;
                const ob = self.cfg.slots[j].bind orelse continue;
                if (!ob.eqlKey(kb)) continue;
                const a = spec.scope;
                const b = other.scope;
                if (!(a == .global or b == .global or a == b)) continue;
                if (self.cfg.pinned_keys[j]) {
                    return self.say(true, "{s} belegt deine init.lua schon für „{s}“", "Your init.lua already uses {s} for \"{s}\"", .{ shown, other.name.in(self.lang) });
                }
                if (self.chosen.has(other.lua_key, true)) self.chosen.setKey(gpa, other.lua_key, "") catch {};
                msg = self.tr(&msg_buf, "„{s}“: {s} (vorher bei „{s}“)", "\"{s}\": {s} (was on \"{s}\")", .{ name, shown, other.name.in(self.lang) });
            }
        }
        if (std.mem.eql(u8, label, spec.default_key)) {
            self.chosen.unset(gpa, spec.lua_key, true);
        } else self.chosen.setKey(gpa, spec.lua_key, label) catch return self.sayOom();
        self.commitChosen(msg);
    }

    fn settingsKey(self: *App, key: Key) void {
        const cp = key.codepoint;
        const S = iro.settings;
        if (self.set_capture) {
            self.set_capture = false;
            const cmd = S.items[self.set_sel].cmd orelse return;
            if (cp == Key.escape and !key.mods.ctrl and !key.mods.alt) return self.say(false, "Abgebrochen, die Taste bleibt", "Cancelled, the key stays", .{});
            if ((cp == Key.delete or cp == Key.backspace) and !key.mods.ctrl and !key.mods.alt and !key.mods.shift) return self.assignKey(cmd, "");
            const label = (config.labelForKey(self.gpa, key) catch null) orelse
                return self.say(true, "Diese Taste kann iro nicht belegen", "iro can't bind this key", .{});
            defer self.gpa.free(label);
            return self.assignKey(cmd, label);
        }
        switch (cp) {
            Key.escape => return self.closeSettings(),
            Key.up => self.set_sel = S.move(self.set_sel, -1),
            Key.down => self.set_sel = S.move(self.set_sel, 1),
            Key.tab => self.set_sel = S.move(self.set_sel, if (key.mods.shift) -1 else 1),
            Key.page_up => self.set_sel = S.move(self.set_sel, -10),
            Key.page_down => self.set_sel = S.move(self.set_sel, 10),
            Key.home => self.set_sel = S.first(),
            Key.end => self.set_sel = S.last(),
            Key.enter, Key.space => self.changeSetting(self.set_sel, 1),
            Key.right => self.changeSetting(self.set_sel, 1),
            Key.left => self.changeSetting(self.set_sel, -1),
            Key.delete, Key.backspace => self.resetSetting(self.set_sel),
            'o', 'O' => if (!key.mods.ctrl and !key.mods.alt and !key.mods.super) {
                const item = S.items[self.set_sel];
                const pl = if (item.cmd) |c| self.cfg.keyPinLine(c) else if (item.lua.len > 0) self.cfg.pinLine(item.lua) else 0;
                self.closeSettings();
                self.openConfigAtLine(pl);
            },
            else => {
                if (self.cfg.matchKey(key, false)) |cmd| switch (cmd) {
                    .quit, .save, .settings, .menu => {
                        self.closeSettings();
                        if (cmd != .settings) self.runCommand(cmd);
                    },
                    else => {},
                };
            },
        }
    }

    fn openAbout(self: *App) void {
        self.closeComp();
        self.closeMenu();
        if (self.about) |*a| a.deinit(self.gpa);
        self.about = null;
        var tmp = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp.deinit();
        const ls = iro.about.lines(tmp.allocator(), version, self.lang) catch return self.sayOom();
        const now = Io.Timestamp.now(self.io, .awake);
        const seed: u64 = @truncate(@as(u96, @bitCast(@as(i96, now.nanoseconds))));
        self.about = iro.about.Reveal.init(self.gpa, iro.about.charCount(ls), seed, self.cfg.animations) catch
            return self.sayOom();
    }

    fn closeAbout(self: *App) void {
        if (self.about) |*a| a.deinit(self.gpa);
        self.about = null;
    }

    /// The first key during the reveal shows everything at once, the next one
    /// closes. If you just want to watch, wait.
    fn aboutPoke(self: *App) void {
        const a = &(self.about orelse return);
        if (a.done()) self.closeAbout() else a.finish();
    }

    fn openHealth(self: *App) void {
        self.closeComp();
        self.closeMenu();
        self.closeSettings();
        self.focus = .text;
        self.health_open = true;
        self.health_top = 0;
    }

    fn closeHealth(self: *App) void {
        self.health_open = false;
    }

    fn healthKey(self: *App, key: Key) void {
        const cp = key.codepoint;
        switch (cp) {
            Key.escape, Key.enter, Key.space, 'q', 'Q' => self.closeHealth(),
            Key.up => self.health_top -|= 1,
            Key.down => self.health_top +|= 1,
            Key.page_up => self.health_top -|= 6,
            Key.page_down => self.health_top +|= 6,
            Key.home => self.health_top = 0,
            else => {
                if (self.cfg.matchKey(key, false)) |cmd| switch (cmd) {
                    .quit, .health, .menu => {
                        self.closeHealth();
                        if (cmd != .health) self.runCommand(cmd);
                    },
                    else => {},
                };
            },
        }
    }

    // ───────────── Input line ─────────────

    fn openPrompt(self: *App, kind: PromptKind, initial: []const u8) void {
        self.closePrompt();
        var p: Prompt = .{ .kind = kind };
        p.input.appendSlice(self.gpa, initial) catch {};
        self.prompt = p;
        self.msg_len = 0;
    }

    fn closePrompt(self: *App) void {
        if (self.prompt) |*p| p.input.deinit(self.gpa);
        self.prompt = null;
        if (self.pending_save_as) |p| self.gpa.free(p);
        self.pending_save_as = null;
        if (self.guard_err) |e| self.gpa.free(e);
        self.guard_err = null;
        self.guard_tool = "";
        self.guard_overwrite = false;
        self.guard_convert_utf8 = false;
        self.convert_overwrite = false;
        self.overwrite_convert_utf8 = false;
    }

    // ───────────── Find and replace ─────────────

    fn openReplace(self: *App) void {
        var initial: []const u8 = self.last_search.items;
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.gpa.free(o);
        if (self.d.ed.selection()) |s| {
            if (s.start.line == s.end.line) {
                owned = self.d.ed.selectedText(self.gpa) catch null;
                if (owned) |o| initial = o;
            }
        }
        self.openPrompt(.replace_find, initial);
    }

    /// Compiles a search/replace regex pattern, showing a readable error in the
    /// status bar instead of crashing when the syntax is invalid.
    fn compileSearchRegex(self: *App, pattern: []const u8) ?iro.regex.Regex {
        var err_buf: [128]u8 = undefined;
        var err_len: usize = 0;
        return iro.regex.Regex.compileSmart(self.gpa, pattern, &err_buf, &err_len) catch |err| {
            switch (err) {
                error.PatternHasNewline => self.say(true, "Muster darf keinen Zeilenumbruch enthalten", "Pattern cannot contain a newline", .{}),
                error.OutOfMemory => self.sayOom(),
                error.InvalidPattern => {
                    const detail = if (err_len > 0) err_buf[0..err_len] else self.pick("ungültige Syntax", "invalid syntax");
                    self.say(true, "Ungültiges Muster: {s}", "Invalid regex: {s}", .{detail});
                },
            }
            return null;
        };
    }

    /// Advances `pos` past a zero-length regex match during step-by-step
    /// replacement. Returns `null` past the end of the file.
    fn advanceAfterEmpty(ed: *const Editor, pos: Pos) ?Pos {
        const line = ed.buf.line(pos.line);
        if (pos.col < line.len) return .{ .line = pos.line, .col = text.nextBoundary(line, pos.col) };
        if (pos.line + 1 < ed.buf.lineCount()) return .{ .line = pos.line + 1, .col = 0 };
        return null;
    }

    /// Jumps to the next match from `replace_pos` and asks whether to replace
    /// it. If there are none left, the round is over.
    fn replaceNext(self: *App) void {
        const ed = &self.d.ed;
        self.replace_match = null;
        if (self.search_regex) {
            var re = self.compileSearchRegex(self.replace_needle.items) orelse return self.replaceDone();
            defer re.deinit();
            const hit = ed.findRegexForward(&re, self.replace_pos) orelse return self.replaceDone();
            self.replace_match = hit.match;
            self.replace_match_line = hit.range.start.line;
            if (hit.range.start.eql(hit.range.end)) {
                ed.setCursor(hit.range.start, false);
            } else {
                ed.selectRange(hit.range);
            }
            self.d.follow = true;
            return self.openPrompt(.confirm_each, "");
        }
        const hit = ed.findForward(self.replace_needle.items, self.replace_pos) orelse return self.replaceDone();
        ed.selectRange(hit);
        self.d.follow = true;
        self.openPrompt(.confirm_each, "");
    }

    fn replaceDone(self: *App) void {
        self.closePrompt();
        self.d.ed.clearSelection();
        if (self.replace_count == 0) {
            self.say(false, "Nichts ersetzt", "Nothing replaced", .{});
        } else if (self.replace_count == 1) {
            self.say(false, "1 Stelle ersetzt", "1 match replaced", .{});
        } else {
            self.say(false, "{d} Stellen ersetzt", "{d} matches replaced", .{self.replace_count});
        }
    }

    /// Ctrl+O: input line for opening, prefilled with the folder of the current file.
    fn openOpenPrompt(self: *App) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var initial: []const u8 = "";
        if (self.d.path) |p| {
            if (std.fs.path.dirname(p)) |dir| {
                initial = std.fmt.bufPrint(&buf, "{s}/", .{std.mem.trimEnd(u8, dir, "/")}) catch "";
            }
        }
        self.openPrompt(.open, initial);
    }

    fn openSearch(self: *App) void {
        self.search_origin = if (self.d.ed.selection()) |s| s.start else self.d.ed.cursor;
        var initial: []const u8 = self.last_search.items;
        // If part of a line is selected, it becomes the search term.
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.gpa.free(o);
        if (self.d.ed.selection()) |s| {
            if (s.start.line == s.end.line) {
                owned = self.d.ed.selectedText(self.gpa) catch null;
                if (owned) |o| initial = o;
            }
        }
        self.openPrompt(.search, initial);
    }

    fn runSearch(self: *App, forward: bool, from_origin: bool) void {
        const needle = if (self.prompt) |p| p.input.items else self.last_search.items;
        if (needle.len == 0) return;
        if (from_origin) self.d.ed.setCursor(self.search_origin, false);
        if (self.search_regex) {
            var re = self.compileSearchRegex(needle) orelse {
                self.d.ed.clearSelection();
                return;
            };
            defer re.deinit();
            if (self.d.ed.findRegexAndSelect(&re, forward, !from_origin)) {
                self.msg_len = 0;
            } else {
                self.say(true, "Nicht gefunden: {s}", "Not found: {s}", .{needle});
            }
            self.d.follow = true;
            return;
        }
        if (self.d.ed.findAndSelect(needle, forward)) {
            self.msg_len = 0;
        } else {
            self.say(true, "Nicht gefunden: {s}", "Not found: {s}", .{needle});
        }
        self.d.follow = true;
    }

    fn rememberSearch(self: *App) void {
        const p = self.prompt orelse return;
        self.show_hits = true;
        self.last_search.clearRetainingCapacity();
        self.last_search.appendSlice(self.gpa, p.input.items) catch {};
    }

    /// Tab in the path input line: completes the typed name as far as it is
    /// unambiguous. With several matches they are shown next to it.
    fn completePrompt(self: *App) void {
        const gpa = self.gpa;
        const p = &self.prompt.?;
        const input = p.input.items;
        const cut = if (std.mem.lastIndexOfScalar(u8, input, '/')) |i| i + 1 else 0;
        const shown_dir = input[0..cut];
        const prefix = input[cut..];
        const real_dir = if (shown_dir.len == 0) "." else self.expandHome(self.frame.allocator(), shown_dir);

        var found = iro.finder.complete(gpa, self.io, real_dir, prefix) catch
            return self.say(true, "Diesen Ordner gibt es nicht", "This folder does not exist", .{});
        defer found.deinit(gpa);
        if (found.names.len == 0) return self.say(true, "Nichts, was so anfängt", "Nothing starts like that", .{});

        // Leave the folder part as typed (including "~").
        const dir_copy = gpa.dupe(u8, shown_dir) catch return;
        defer gpa.free(dir_copy);
        p.input.clearRetainingCapacity();
        p.input.appendSlice(gpa, dir_copy) catch return;
        p.input.appendSlice(gpa, found.common) catch return;
        if (found.names.len == 1) return;

        // Several options: show as many as fit on the line.
        var buf: [200]u8 = undefined;
        var len: usize = 0;
        var listed: usize = 0;
        for (found.names) |n| {
            if (len + n.len + 2 > buf.len) break;
            @memcpy(buf[len..][0..n.len], n);
            len += n.len;
            buf[len] = ' ';
            buf[len + 1] = ' ';
            len += 2;
            listed += 1;
        }
        if (listed < found.names.len) {
            self.say(false, "{s}… ({d} insgesamt)", "{s}… ({d} in total)", .{ buf[0..len], found.names.len });
        } else {
            self.setMsg(false, "{s}", .{buf[0..len]});
        }
    }

    fn promptKey(self: *App, key: Key) void {
        const kind = self.prompt.?.kind;
        const cp = key.codepoint;

        switch (kind) {
            .confirm_quit, .confirm_close => {
                const quit = kind == .confirm_quit;
                if (letter(key, 's') or self.yes(key)) {
                    self.closePrompt();
                    self.after_save = if (quit) .quit else .close;
                    self.save(.{});
                } else if (self.discard(key) or letter(key, 'n')) {
                    self.closePrompt();
                    if (quit and self.docs.items.len == 1) {
                        self.removeSwap(self.d);
                        self.should_quit = true;
                    } else {
                        // Tab gone; when quitting, continue with the next one.
                        self.closeCurrent();
                        if (quit) self.requestQuit();
                    }
                } else if (cp == Key.escape or self.cancel(key)) {
                    self.closePrompt();
                }
                return;
            },
            .confirm_trash => {
                if (self.yes(key)) {
                    self.closePrompt();
                    self.treeTrash();
                } else if (cp == Key.escape or letter(key, 'n') or self.cancel(key)) {
                    self.closePrompt();
                }
                return;
            },
            .confirm_overwrite => {
                if (self.yes(key)) {
                    const convert_utf8 = self.overwrite_convert_utf8;
                    self.closePrompt();
                    // Overwriting is agreed; the Config Guard still has its say.
                    self.save(.{ .overwrite = true, .convert_utf8 = convert_utf8 });
                } else if (letter(key, 'l')) {
                    self.closePrompt();
                    self.after_save = .stay;
                    self.loadOverMine();
                } else if (cp == Key.escape or letter(key, 'n')) {
                    self.closePrompt();
                    self.after_save = .stay;
                }
                return;
            },
            .confirm_guard => {
                if (self.yes(key)) {
                    const overwrite = self.guard_overwrite;
                    const convert_utf8 = self.guard_convert_utf8;
                    self.closePrompt();
                    self.save(.{ .overwrite = overwrite, .guard_ok = true, .convert_utf8 = convert_utf8 });
                } else if (cp == Key.escape or letter(key, 'n') or self.cancel(key)) {
                    self.closePrompt();
                    self.after_save = .stay;
                }
                return;
            },
            .confirm_convert_utf8 => {
                if (self.yes(key)) {
                    const overwrite = self.convert_overwrite;
                    self.closePrompt();
                    if (self.d.path == null) {
                        self.d.meta.encoding = .utf8;
                        self.d.read_only = false;
                        self.openPrompt(.save_as, "");
                    } else {
                        self.save(.{ .overwrite = overwrite, .convert_utf8 = true });
                    }
                } else if (cp == Key.escape or letter(key, 'n') or self.cancel(key)) {
                    self.closePrompt();
                    self.after_save = .stay;
                }
                return;
            },
            .recover => {
                if (letter(key, if (self.lang == .en) 'r' else 'w') or self.yes(key)) {
                    self.closePrompt();
                    if (self.d.recover_text) |t| {
                        // One undo step that brings back the text from disk with
                        // nothing selected, so the next key can't replace it all.
                        self.d.ed.replaceText(t) catch return self.sayOom();
                        self.d.ed.setCursor(.{}, false);
                        self.d.follow = true;
                        self.gpa.free(t);
                        self.d.recover_text = null;
                        self.say(false, "Wiederhergestellt. Mit {s} übernehmen, mit {s} verwerfen.", "Restored. {s} keeps it, {s} throws it away.", .{ self.cfg.keyLabel(.save), self.cfg.keyLabel(.undo) });
                    }
                } else if (self.discard(key) or letter(key, 'n')) {
                    self.closePrompt();
                    if (self.d.recover_text) |t| self.gpa.free(t);
                    self.d.recover_text = null;
                    self.removeSwap(self.d);
                }
                return;
            },
            .confirm_replace_file => {
                if (self.yes(key)) {
                    const path = self.pending_save_as orelse return self.closePrompt();
                    self.pending_save_as = null;
                    self.closePrompt();
                    self.saveAs(path);
                } else if (cp == Key.escape or letter(key, 'n') or self.cancel(key)) {
                    self.closePrompt();
                    self.after_save = .stay;
                }
                return;
            },
            .confirm_each => {
                const ed = &self.d.ed;
                if (self.yes(key) or cp == Key.enter) {
                    if (self.search_regex) {
                        if (self.replace_match) |m| {
                            const line = ed.buf.line(self.replace_match_line);
                            const expanded = iro.regex.expandReplacement(self.gpa, line, m, self.replace_with.items) catch {
                                self.sayOom();
                                return self.replaceDone();
                            };
                            defer self.gpa.free(expanded);
                            const empty = m.start == m.end;
                            if (empty) ed.setCursor(.{ .line = self.replace_match_line, .col = m.start }, false);
                            self.insertPasted(expanded);
                            self.replace_count += 1;
                            if (empty) {
                                self.replace_pos = advanceAfterEmpty(ed, ed.cursor) orelse return self.replaceDone();
                            } else {
                                self.replace_pos = ed.cursor;
                            }
                            return self.replaceNext();
                        }
                    }
                    self.insertPasted(self.replace_with.items);
                    self.replace_count += 1;
                    self.replace_pos = ed.cursor;
                    self.replaceNext();
                } else if (letter(key, 'n')) {
                    if (ed.selection()) |sel| {
                        ed.setCursor(sel.end, false);
                        self.replace_pos = sel.end;
                    } else {
                        self.replace_pos = advanceAfterEmpty(ed, ed.cursor) orelse return self.replaceDone();
                    }
                    self.replaceNext();
                } else if (letter(key, 'a')) {
                    const from = if (ed.selection()) |sel| sel.start else ed.cursor;
                    ed.clearSelection();
                    const n: usize = if (self.search_regex) blk: {
                        var re = self.compileSearchRegex(self.replace_needle.items) orelse break :blk 0;
                        defer re.deinit();
                        break :blk ed.replaceRegexFrom(&re, self.replace_with.items, from) catch 0;
                    } else ed.replaceFrom(self.replace_needle.items, self.replace_with.items, from) catch 0;
                    self.replace_count += n;
                    self.replaceDone();
                } else if (cp == Key.escape) {
                    self.replaceDone();
                }
                return;
            },
            .search, .save_as, .open, .goto_line, .tree_new_file, .tree_new_dir, .tree_rename, .replace_find, .replace_with, .vim_cmd => {},
        }

        const p = &self.prompt.?;
        if (cp == Key.escape) {
            if (kind == .search or kind == .replace_find) self.rememberSearch();
            self.after_save = .stay;
            return self.closePrompt();
        }
        if (cp == Key.enter) {
            switch (kind) {
                .search => {
                    self.rememberSearch();
                    if (self.cfg.vim_mode and self.vim.mode != .insert) {
                        self.closePrompt();
                        if (self.d.ed.selection()) |sel| self.d.ed.setCursor(sel.start, false);
                    } else {
                        self.runSearch(!key.mods.shift, false);
                    }
                },
                .tree_new_file => self.treeCreate(false, p.input.items),
                .tree_new_dir => self.treeCreate(true, p.input.items),
                .tree_rename => self.treeRename(p.input.items),
                .open => {
                    if (p.input.items.len == 0) return;
                    const typed = self.expandHome(self.frame.allocator(), p.input.items);
                    const resolved = resolvePath(self.gpa, self.io, typed) catch
                        return self.say(true, "Ungültiger Pfad", "Invalid path", .{});
                    self.closePrompt();
                    self.openPath(resolved, true);
                },
                .save_as => {
                    if (p.input.items.len == 0) return;
                    const typed = self.expandHome(self.frame.allocator(), p.input.items);
                    const resolved = resolvePath(self.gpa, self.io, typed) catch
                        return self.say(true, "Ungültiger Pfad", "Invalid path", .{});
                    for (self.docs.items) |doc| {
                        const other = doc.path orelse continue;
                        if (doc != self.d and samePath(self.io, other, resolved)) {
                            self.gpa.free(resolved);
                            return self.say(true, "Diese Datei ist schon in einem anderen Tab offen", "This file is already open in another tab", .{});
                        }
                    }
                    const same = if (self.d.path) |old| samePath(self.io, old, resolved) else false;
                    if (same) {
                        self.gpa.free(resolved);
                        self.closePrompt();
                        return self.save(.{ .overwrite = true });
                    }
                    // If something is already there, it is never silently
                    // replaced.
                    if (Io.Dir.cwd().access(self.io, resolved, .{})) |_| {
                        self.openPrompt(.confirm_replace_file, "");
                        self.pending_save_as = resolved;
                        return;
                    } else |_| {}
                    self.closePrompt();
                    self.saveAs(resolved);
                },
                .replace_find => {
                    if (p.input.items.len == 0) return;
                    if (self.search_regex) {
                        var re = self.compileSearchRegex(p.input.items) orelse return;
                        re.deinit();
                    }
                    self.replace_needle.clearRetainingCapacity();
                    self.replace_needle.appendSlice(self.gpa, p.input.items) catch return;
                    self.rememberSearch();
                    self.openPrompt(.replace_with, self.replace_with.items);
                },
                .replace_with => {
                    self.replace_with.clearRetainingCapacity();
                    self.replace_with.appendSlice(self.gpa, p.input.items) catch return;
                    self.closePrompt();
                    self.replace_count = 0;
                    // A selected match under the cursor counts too.
                    if (self.d.ed.selection()) |sel| self.d.ed.setCursor(sel.start, false);
                    self.replace_pos = self.d.ed.cursor;
                    self.replaceNext();
                },
                .goto_line => {
                    const n = std.fmt.parseInt(usize, std.mem.trim(u8, p.input.items, " "), 10) catch 0;
                    self.closePrompt();
                    if (n > 0) {
                        self.d.ed.setCursor(.{ .line = n - 1, .col = 0 }, false);
                        self.d.follow = true;
                        self.triggerFlash(self.d.ed.cursor.line);
                    }
                },
                .vim_cmd => {
                    const cmd_copy = self.gpa.dupe(u8, p.input.items) catch return self.sayOom();
                    defer self.gpa.free(cmd_copy);
                    self.closePrompt();
                    self.executeVimEx(cmd_copy);
                },
                else => {},
            }
            return;
        }
        if ((kind == .search or kind == .replace_find) and (key.matches('r', .{ .alt = true }) or key.matches('R', .{ .alt = true }))) {
            self.search_regex = !self.search_regex;
            self.msg_len = 0;
            if (p.input.items.len > 0) self.runSearch(true, true);
            return;
        }
        if ((kind == .search or kind == .replace_find) and (cp == Key.down or cp == Key.f3 or cp == Key.up)) {
            self.rememberSearch();
            const forward = cp == Key.down or (cp == Key.f3 and !key.mods.shift);
            return self.runSearch(forward, false);
        }
        // Suggestions from the last completion disappear when you keep typing.
        if (kind != .search) self.msg_len = 0;
        if (cp == Key.tab and (kind == .open or kind == .save_as)) return self.completePrompt();
        if (cp == Key.tab and kind == .vim_cmd) return self.completeVimEx();
        if (cp == Key.backspace) {
            if (kind == .vim_cmd and p.input.items.len == 0) return self.closePrompt();
            if (key.mods.ctrl) {
                p.input.clearRetainingCapacity();
            } else {
                p.input.items.len = text.prevBoundary(p.input.items, p.input.items.len);
            }
        } else if (key.text) |t| {
            if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
            if (kind == .goto_line and !std.ascii.isDigit(t[0])) return;
            p.input.appendSlice(self.gpa, t) catch return;
        } else return;

        // Search updates while typing.
        if (kind == .search or kind == .replace_find) self.runSearch(true, true);
    }

    // ───────────── Completion and split view ─────────────

    pub fn closeComp(self: *App) void {
        self.comp_open = false;
        self.comp_sel = 0;
        self.comp_prefix_len = 0;
    }

    fn compPrefix(self: *const App) []const u8 {
        const ed = &self.d.ed;
        const l = ed.buf.line(ed.cursor.line);
        const allow_dash = if (self.d.lang) |lang| lang.dash_words else false;
        return iro.complete.wordPrefix(l, ed.cursor.col, allow_dash);
    }

    pub fn compItems(self: *App, arena: Allocator) []iro.complete.Candidate {
        const ed = &self.d.ed;
        const allow_dash = if (self.d.lang) |lang| lang.dash_words else false;
        const prefix = self.compPrefix();
        const keywords = if (self.d.lang) |lang| lang.keywords else &.{};
        return iro.complete.collect(arena, &ed.buf, ed.cursor, prefix, keywords, allow_dash, 8) catch &.{};
    }

    fn startComplete(self: *App) void {
        if (self.locked()) return;
        const prefix = self.compPrefix();
        if (prefix.len == 0) return self.say(false, "Tippe erst den Anfang eines Wortes", "Type the start of a word first", .{});
        const items = self.compItems(self.frame.allocator());
        if (items.len == 0) {
            self.closeComp();
            return self.say(false, "Keine passende Ergänzung gefunden", "No matching completion found", .{});
        }
        if (items.len == 1) {
            self.closeComp();
            self.d.ed.typeText(items[0].word[prefix.len..]) catch {};
            return;
        }
        self.comp_open = true;
        self.comp_sel = 0;
        self.comp_prefix_len = prefix.len;
    }

    fn acceptComplete(self: *App) void {
        const items = self.compItems(self.frame.allocator());
        const prefix = self.compPrefix();
        const idx = @min(self.comp_sel, items.len -| 1);
        self.closeComp();
        if (idx < items.len and items[idx].word.len > prefix.len) {
            self.d.ed.typeText(items[idx].word[prefix.len..]) catch {};
        }
    }

    fn refreshComp(self: *App) void {
        const prefix = self.compPrefix();
        if (prefix.len == 0 or self.compItems(self.frame.allocator()).len == 0) {
            self.closeComp();
        } else {
            self.comp_sel = 0;
            self.comp_prefix_len = prefix.len;
        }
    }

    fn toggleSplit(self: *App) void {
        self.split_on = !self.split_on;
        self.split_right_active = false;
        const other = self.docs.items[if (self.docs.items.len > 1) (self.cur + 1) % self.docs.items.len else self.cur];
        self.split_other = other;
        self.split_other_top = other.top_line;
        self.split_other_seg = other.top_seg;
        if (self.split_on and self.upshiftToForge()) {
            const k = self.cfg.keyLabel(.gear);
            if (k.len > 0) {
                self.say(false, "Ansicht geteilt · Forge — {s} zurück", "View split · Forge — {s} back", .{k});
            } else {
                self.say(false, "Ansicht geteilt · Forge", "View split · Forge", .{});
            }
            return;
        }
        self.setMsg(false, "{s}", .{if (self.split_on) self.pick("Ansicht geteilt (Alt+Links/Rechts wechselt die Seite)", "View split (Alt+Left/Right switches sides)") else self.pick("Geteilte Ansicht geschlossen", "Split view closed")});
    }

    /// Position of the tab in the other half of the split view.
    pub fn splitOtherIndex(self: *const App) usize {
        if (self.split_other) |other| {
            for (self.docs.items, 0..) |doc, i| {
                if (doc == other) return i;
            }
        }
        return self.cur;
    }

    pub fn switchSplitSide(self: *App, to_right: bool) void {
        if (!self.split_on or self.split_right_active == to_right) return;
        const old_doc = self.d;
        const old_top = self.d.top_line;
        const old_seg = self.d.top_seg;
        const next_doc = self.splitOtherIndex();
        const next_top = self.split_other_top;
        const next_seg = self.split_other_seg;
        self.split_other = old_doc;
        self.split_other_top = old_top;
        self.split_other_seg = old_seg;
        self.split_right_active = to_right;
        self.cur = next_doc;
        self.activate();
        self.d.top_line = @min(next_top, self.d.ed.buf.lineCount() - 1);
        self.d.top_seg = next_seg; // draw keeps it inside the line
        self.d.follow = false;
        self.focus = .text;
        self.setMsg(false, "{s}", .{if (to_right) self.pick("Rechte Ansicht", "Right view") else self.pick("Linke Ansicht", "Left view")});
    }

    // ───────────── Keys ─────────────

    fn handleKey(self: *App, key: Key) void {
        const cp = key.codepoint;

        if (self.pasting) {
            // Pasted text arrives as a sequence of keys. We collect it and
            // insert it in one piece at the end (one undo step).
            const gpa = self.gpa;
            // The terminal sends CR as Enter and LF as Ctrl+J. Kept as they
            // are and turned into line breaks at the end, so CRLF becomes one.
            if (cp == Key.enter) {
                self.paste_buf.append(gpa, '\r') catch {};
            } else if (cp == 'j' and key.mods.ctrl) {
                self.paste_buf.append(gpa, '\n') catch {};
            } else if (cp == Key.tab) {
                self.paste_buf.append(gpa, '\t') catch {};
            } else if (key.text) |t| {
                self.paste_buf.appendSlice(gpa, t) catch {};
            }
            return;
        }

        if (self.about != null) return self.aboutPoke();
        if (self.health_open) return self.healthKey(key);
        if (self.settings_open) return self.settingsKey(key);
        if (self.menu_open) return self.menuKey(key);
        if (self.palette != null) return self.paletteKey(key);
        if (self.prompt != null) return self.promptKey(key);

        if (self.comp_open) {
            if (cp == Key.down or (cp == Key.tab and !key.mods.shift) or (cp == 'n' and key.mods.ctrl)) {
                self.comp_sel += 1;
                return;
            }
            if (cp == Key.up or (cp == Key.tab and key.mods.shift) or (cp == 'p' and key.mods.ctrl)) {
                self.comp_sel -|= 1;
                return;
            }
            if (cp == Key.enter) return self.acceptComplete();
            if (cp == Key.escape) return self.closeComp();
        }

        // Some terminals send Ctrl+Space as NUL (0) or Ctrl+@ instead of Key.space+ctrl.
        if (self.focus == .text and (cp == 0 or (cp == '@' and key.mods.ctrl) or (cp == Key.space and (key.mods.ctrl or key.mods.alt)))) {
            return self.runCommand(.complete);
        }

        if (self.split_on and key.mods.alt and !key.mods.ctrl and !key.mods.shift) {
            if (cp == Key.left) return self.switchSplitSide(false);
            if (cp == Key.right) return self.switchSplitSide(true);
        }

        // In Vim mode, Normal/Visual own Esc, Ctrl+R (Redo) and Ctrl+D/Ctrl+U
        // (half-page scroll) before global shortcut matching.
        if (self.cfg.vim_mode and self.focus == .text) {
            const vim_takes_ctrl = self.vim.mode != .insert and key.mods.ctrl and !key.mods.alt and
                (cp == 'd' or cp == 'D' or cp == 'u' or cp == 'U' or (self.vim.mode == .normal and (cp == 'r' or cp == 'R')));
            const vim_takes_esc = cp == Key.escape and !key.mods.ctrl and !key.mods.alt;
            if (vim_takes_ctrl or vim_takes_esc) {
                self.closeComp();
                return self.handleVimKey(key);
            }
        }

        if (self.cfg.matchKey(key, self.focus == .tree)) |cmd| {
            self.closeComp();
            return self.runCommand(cmd);
        }

        if (key.mods.alt and !key.mods.ctrl and key.codepoint >= '1' and key.codepoint <= '9') {
            self.closeComp();
            const index: usize = key.codepoint - '1';
            if (index < self.docs.items.len) self.switchTo(index);
            return;
        }
        if (self.focus == .tree) return self.treeKey(key);

        if (self.cfg.vim_mode and self.vim.mode != .insert) {
            return self.handleVimKey(key);
        }

        self.msg_len = 0;
        self.d.follow = true;
        const ed = &self.d.ed;
        const shift = key.mods.shift;
        const ctrl = key.mods.ctrl;
        const page: isize = @intCast(@max(self.text_h, 2) - 1);

        const edits = switch (cp) {
            Key.enter, Key.tab, Key.backspace, Key.delete => true,
            Key.left, Key.right, Key.up, Key.down, Key.page_up, Key.page_down, Key.home, Key.end, Key.escape, Key.f3 => false,
            else => key.text != null and !ctrl and !key.mods.alt and !key.mods.super,
        };
        if (edits and self.locked()) return;

        const result: iro.editor.Error!void = blk: {
            switch (cp) {
                Key.left => {
                    self.closeComp();
                    if (ctrl) ed.moveWordLeft(shift) else ed.moveLeft(shift);
                },
                Key.right => {
                    self.closeComp();
                    if (ctrl) ed.moveWordRight(shift) else ed.moveRight(shift);
                },
                Key.up => ed.moveLines(-1, shift),
                Key.down => ed.moveLines(1, shift),
                Key.page_up => ed.moveLines(-page, shift),
                Key.page_down => ed.moveLines(page, shift),
                Key.home => if (ctrl) ed.moveDocStart(shift) else ed.moveHome(shift),
                Key.end => if (ctrl) ed.moveDocEnd(shift) else ed.moveEnd(shift),
                Key.enter => break :blk ed.newline(),
                // Tab indents several selected lines instead of replacing them.
                // Shift+Tab removes one level of indentation.
                Key.tab => break :blk if (shift) ed.dedentLines() else if (ed.selectionSpansLines()) ed.indentLines() else ed.tab(),
                Key.backspace => break :blk if (ctrl) ed.deleteWordBack() else ed.backspace(),
                Key.delete => break :blk if (ctrl) ed.deleteWordForward() else ed.deleteForward(),
                Key.escape => {
                    // If there is nothing to cancel, the main menu opens.
                    if (self.cfg.esc_menu and ed.selection() == null and !self.show_hits and !self.comp_open) {
                        return self.openMenu();
                    }
                    ed.clearSelection();
                    self.show_hits = false;
                },
                Key.f3 => if (shift) self.runSearch(false, false),
                else => {
                    if (ctrl or key.mods.alt or key.mods.super) return;
                    if (key.text) |t| break :blk ed.typeText(t);
                },
            }
            if (self.comp_open) self.closeComp();
            return;
        };
        result catch |err| switch (err) {
            error.OutOfMemory => self.say(true, "Zu wenig Speicher, Befehl nicht ausgeführt", "Not enough memory, command not run", .{}),
            error.InvalidUtf8 => {},
        };
        if (self.comp_open) self.refreshComp();
    }

    // ───────────── Vim modal editing ─────────────

    fn handleVimKey(self: *App, key: Key) void {
        self.msg_len = 0;
        self.d.follow = true;
        const ed = &self.d.ed;
        const page = @max(self.text_h, 2) - 1;
        const was_normal_esc = key.codepoint == Key.escape and !key.mods.ctrl and !key.mods.alt and
            self.vim.mode == .normal and !self.vim.hasPending();

        const out = self.vim.handleKey(self.gpa, ed, key, page, self.d.read_only) catch |err| {
            switch (err) {
                error.OutOfMemory => self.sayOom(),
                error.InvalidUtf8 => {},
            }
            return;
        };

        if (was_normal_esc) self.show_hits = false;

        switch (out) {
            .handled, .pass_through => {},
            .locked_edit => _ = self.locked(),
            .yank => |y| {
                defer self.gpa.free(y.text);
                self.clip_is_line = y.is_line;
                self.clipboard.clearRetainingCapacity();
                self.clipboard.appendSlice(self.gpa, y.text) catch {};
                self.vx.copyToSystemClipboard(self.tty.writer(), y.text, self.gpa) catch {};
                if (y.flash_line) |ln| self.triggerFlash(ln);
                if (!y.cut) {
                    self.setMsg(false, "{s}", .{if (y.is_line) self.pick("Zeile(n) kopiert", "Line(s) yanked") else self.pick("Kopiert", "Yanked")});
                }
            },
            .paste => |p| self.pasteVim(p.after, p.count),
            .undo => self.runCommand(.undo),
            .redo => self.runCommand(.redo),
            .toggle_comment => |span| {
                const last_col = ed.buf.line(span.last).len;
                ed.selectRange(.{ .start = .{ .line = span.first, .col = 0 }, .end = .{ .line = span.last, .col = last_col } });
                self.runCommand(.comment);
                ed.clearSelection();
                ed.setCursor(.{ .line = span.first, .col = text.indentLen(ed.buf.line(span.first)) }, false);
            },
            .open_search => {
                self.search_origin = ed.cursor;
                self.openPrompt(.search, "");
            },
            .search_next => |forward| {
                self.show_hits = true;
                self.runSearch(forward, false);
                if (ed.selection()) |sel| ed.setCursor(sel.start, false);
            },
            .search_word => {
                const pos = ed.cursor;
                ed.selectWordAt(pos);
                if (ed.selectedText(self.gpa) catch null) |w| {
                    defer self.gpa.free(w);
                    const trimmed = std.mem.trim(u8, w, " \t");
                    if (trimmed.len > 0) {
                        self.search_regex = false;
                        self.last_search.clearRetainingCapacity();
                        self.last_search.appendSlice(self.gpa, trimmed) catch {};
                        self.show_hits = true;
                        self.runSearch(true, false);
                        if (ed.selection()) |sel| ed.setCursor(sel.start, false);
                        return;
                    }
                }
                ed.setCursor(pos, false);
            },
            .open_ex => self.openPrompt(.vim_cmd, ""),
            .save_quit => self.vimSaveAndQuit(true),
            .force_quit => self.vimForceQuit(false),
        }
    }

    fn pasteVim(self: *App, after: bool, count: usize) void {
        if (self.locked()) return;
        const gpa = self.gpa;
        var owned: ?[]u8 = null;
        defer if (owned) |o| gpa.free(o);

        var txt: []const u8 = self.clipboard.items;
        var is_line = self.clip_is_line;

        const result = fileio.runHelper(
            gpa,
            self.io,
            &.{ "wl-paste", "--no-newline" },
            .limited(64 * 1024 * 1024),
            .limited(64 * 1024),
        ) catch null;
        if (result) |r| {
            defer gpa.free(r.stderr);
            if (r.term == .exited and r.term.exited == 0 and r.stdout.len > 0) {
                const mine = self.clipboard.items;
                if (self.clip_is_line and
                    std.mem.eql(u8, std.mem.trimEnd(u8, r.stdout, "\n"), std.mem.trimEnd(u8, mine, "\n")))
                {
                    gpa.free(r.stdout);
                    txt = mine;
                    is_line = true;
                } else {
                    owned = r.stdout;
                    txt = r.stdout;
                    is_line = false;
                }
            } else {
                gpa.free(r.stdout);
            }
        }
        if (txt.len == 0) return;

        const repeats = @min(@max(count, 1), 100);
        const ed = &self.d.ed;
        var k: usize = 0;
        while (k < repeats) : (k += 1) {
            if (is_line) {
                ed.pasteLines(txt, after) catch |err| switch (err) {
                    error.InvalidUtf8 => return self.say(true, "Einfügen abgelehnt: Inhalt ist kein gültiger Text", "Paste refused: the content is not valid text", .{}),
                    error.OutOfMemory => return self.sayOom(),
                };
            } else {
                if (after and k == 0) {
                    const l = ed.buf.line(ed.cursor.line);
                    if (ed.cursor.col < l.len) {
                        ed.setCursor(.{ .line = ed.cursor.line, .col = text.nextBoundary(l, ed.cursor.col) }, false);
                    }
                }
                self.insertPasted(txt);
            }
        }
        if (!is_line and ed.cursor.col > 0) {
            const l = ed.buf.line(ed.cursor.line);
            ed.setCursor(.{ .line = ed.cursor.line, .col = text.prevBoundary(l, ed.cursor.col) }, false);
        }
        self.d.follow = true;
    }

    fn vimSaveAndQuit(self: *App, skip_if_clean: bool) void {
        const last_tab = self.docs.items.len == 1;
        if (skip_if_clean and !self.d.ed.isModified() and self.d.path != null) {
            if (last_tab) {
                self.removeSwap(self.d);
                self.should_quit = true;
            } else {
                self.closeCurrent();
            }
            return;
        }
        if (self.saveLocked()) return;
        self.after_save = if (last_tab) .quit else .close;
        self.save(.{});
    }

    fn vimForceQuit(self: *App, all: bool) void {
        if (all or self.docs.items.len == 1) {
            for (self.docs.items) |doc| self.removeSwap(doc);
            self.should_quit = true;
        } else {
            self.closeCurrent();
        }
    }

    fn completeVimEx(self: *App) void {
        const p = &self.prompt.?;
        const raw = p.input.items;
        const prefixes = [_][]const u8{ "edit ", "e ", "write ", "w " };
        var matched: ?[]const u8 = null;
        for (prefixes) |pre| {
            if (std.mem.startsWith(u8, raw, pre)) {
                matched = pre;
                break;
            }
        }
        const pre = matched orelse return;
        const arg = raw[pre.len..];
        const cut = if (std.mem.lastIndexOfScalar(u8, arg, '/')) |i| i + 1 else 0;
        const shown_dir = arg[0..cut];
        const stem = arg[cut..];
        const real_dir = if (shown_dir.len == 0) "." else self.expandHome(self.frame.allocator(), shown_dir);
        var found = iro.finder.complete(self.gpa, self.io, real_dir, stem) catch
            return self.say(true, "Diesen Ordner gibt es nicht", "This folder does not exist", .{});
        defer found.deinit(self.gpa);
        if (found.names.len == 0) return self.say(true, "Nichts, was so anfängt", "Nothing starts like that", .{});
        const dir_copy = self.gpa.dupe(u8, shown_dir) catch return;
        defer self.gpa.free(dir_copy);
        p.input.clearRetainingCapacity();
        p.input.appendSlice(self.gpa, pre) catch return;
        p.input.appendSlice(self.gpa, dir_copy) catch return;
        p.input.appendSlice(self.gpa, found.common) catch return;
    }

    fn executeVimEx(self: *App, raw: []const u8) void {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) return;

        // Line jump: `:42`, `:$`, `:0`
        if (std.mem.eql(u8, trimmed, "$")) {
            const last = self.d.ed.buf.lineCount() - 1;
            self.d.ed.setCursor(.{ .line = last, .col = text.indentLen(self.d.ed.buf.line(last)) }, false);
            self.d.follow = true;
            self.triggerFlash(last);
            return;
        }
        if (std.fmt.parseInt(usize, trimmed, 10)) |num| {
            const target = if (num == 0) 0 else @min(num - 1, self.d.ed.buf.lineCount() - 1);
            self.d.ed.setCursor(.{ .line = target, .col = text.indentLen(self.d.ed.buf.line(target)) }, false);
            self.d.follow = true;
            self.triggerFlash(target);
            return;
        } else |_| {}

        const sp = std.mem.indexOfAny(u8, trimmed, " \t");
        const verb = if (sp) |i| trimmed[0..i] else trimmed;
        const arg = if (sp) |i| std.mem.trim(u8, trimmed[i + 1 ..], " \t") else "";

        if (std.mem.eql(u8, verb, "w") or std.mem.eql(u8, verb, "write")) {
            if (arg.len == 0) {
                if (self.saveLocked()) return;
                self.save(.{});
            } else {
                if (self.saveLocked()) return;
                const typed = self.expandHome(self.frame.allocator(), arg);
                const resolved = resolvePath(self.gpa, self.io, typed) catch
                    return self.say(true, "Ungültiger Pfad", "Invalid path", .{});
                for (self.docs.items) |doc| {
                    const other = doc.path orelse continue;
                    if (doc != self.d and samePath(self.io, other, resolved)) {
                        self.gpa.free(resolved);
                        return self.say(true, "Diese Datei ist schon in einem anderen Tab offen", "This file is already open in another tab", .{});
                    }
                }
                const same = if (self.d.path) |old| samePath(self.io, old, resolved) else false;
                if (same) {
                    self.gpa.free(resolved);
                    return self.save(.{ .overwrite = true });
                }
                if (Io.Dir.cwd().access(self.io, resolved, .{})) |_| {
                    self.openPrompt(.confirm_replace_file, "");
                    self.pending_save_as = resolved;
                    return;
                } else |_| {}
                self.saveAs(resolved);
            }
            return;
        }
        if (std.mem.eql(u8, verb, "q") or std.mem.eql(u8, verb, "quit")) {
            if (self.split_on) {
                self.toggleSplit();
                return;
            }
            if (self.d.ed.isModified()) {
                return self.say(true, "Ungespeicherte Änderungen (:wq speichert, :q! verwirft)", "Unsaved changes (:wq saves, :q! discards)", .{});
            }
            if (self.docs.items.len > 1) {
                self.closeCurrent();
            } else {
                self.requestQuit();
            }
            return;
        }
        if (std.mem.eql(u8, verb, "q!") or std.mem.eql(u8, verb, "quit!")) {
            return self.vimForceQuit(false);
        }
        if (std.mem.eql(u8, verb, "qa") or std.mem.eql(u8, verb, "qall")) {
            return self.requestQuit();
        }
        if (std.mem.eql(u8, verb, "qa!") or std.mem.eql(u8, verb, "qall!")) {
            return self.vimForceQuit(true);
        }
        if (std.mem.eql(u8, verb, "wq") or std.mem.eql(u8, verb, "wq!")) {
            return self.vimSaveAndQuit(false);
        }
        if (std.mem.eql(u8, verb, "x") or std.mem.eql(u8, verb, "xit")) {
            return self.vimSaveAndQuit(true);
        }
        if (std.mem.eql(u8, verb, "wqa") or std.mem.eql(u8, verb, "xa")) {
            const start_idx = self.cur;
            for (self.docs.items, 0..) |doc, i| {
                if (!doc.ed.isModified()) continue;
                self.switchTo(i);
                if (self.locked()) return;
                self.save(.{});
                if (!self.save_ok) return;
            }
            self.switchTo(@min(start_idx, self.docs.items.len - 1));
            self.requestQuit();
            return;
        }
        if (std.mem.eql(u8, verb, "e") or std.mem.eql(u8, verb, "edit")) {
            if (arg.len == 0) {
                if (self.d.ed.isModified()) {
                    return self.say(true, "Ungespeicherte Änderungen (:e! lädt trotzdem neu)", "Unsaved changes (:e! reloads anyway)", .{});
                }
                if (self.d.path != null) self.loadOverMine();
                return;
            }
            const typed = self.expandHome(self.frame.allocator(), arg);
            const resolved = resolvePath(self.gpa, self.io, typed) catch
                return self.say(true, "Ungültiger Pfad", "Invalid path", .{});
            self.openPath(resolved, true);
            return;
        }
        if (std.mem.eql(u8, verb, "e!") or std.mem.eql(u8, verb, "edit!")) {
            if (self.d.path != null) self.loadOverMine();
            return;
        }
        if (std.mem.eql(u8, verb, "bn") or std.mem.eql(u8, verb, "bnext") or std.mem.eql(u8, verb, "tabn")) {
            return self.cycleTab(1);
        }
        if (std.mem.eql(u8, verb, "bp") or std.mem.eql(u8, verb, "bprev") or std.mem.eql(u8, verb, "tabp")) {
            return self.cycleTab(-1);
        }
        if (std.mem.eql(u8, verb, "bd") or std.mem.eql(u8, verb, "bdelete")) {
            return self.requestClose();
        }
        if (std.mem.eql(u8, verb, "bd!") or std.mem.eql(u8, verb, "bdelete!")) {
            return self.closeCurrent();
        }
        if (std.mem.eql(u8, verb, "tabnew") or std.mem.eql(u8, verb, "enew")) {
            return self.newTab();
        }
        if (std.mem.eql(u8, verb, "vs") or std.mem.eql(u8, verb, "vsplit")) {
            return self.toggleSplit();
        }
        if (std.mem.eql(u8, verb, "noh") or std.mem.eql(u8, verb, "nohlsearch")) {
            self.show_hits = false;
            return;
        }
        if (std.mem.eql(u8, verb, "h") or std.mem.eql(u8, verb, "help")) {
            return self.openHelp();
        }
        if (std.mem.eql(u8, verb, "grep")) {
            self.openPalette(.grep);
            if (arg.len > 0) if (self.palette) |*p| {
                p.input.clearRetainingCapacity();
                p.input.appendSlice(self.gpa, arg) catch {};
                p.prefilled = false;
                p.want_sel = 0;
            };
            return;
        }
        if (std.mem.eql(u8, verb, "menu")) {
            return self.openMenu();
        }
        if (std.mem.eql(u8, verb, "set")) {
            if (std.mem.eql(u8, arg, "wrap")) {
                self.cfg.wrap = true;
                self.d.left_col = 0;
                return self.say(false, "Zeilenumbruch eingeschaltet", "Soft wrap on", .{});
            }
            if (std.mem.eql(u8, arg, "nowrap")) {
                self.cfg.wrap = false;
                return self.say(false, "Zeilenumbruch ausgeschaltet", "Soft wrap off", .{});
            }
            if (std.mem.eql(u8, arg, "wrap!")) {
                return self.runCommand(.wrap);
            }
        }
        self.say(true, "Unbekannter Vim-Befehl: :{s}", "Unknown Vim command: :{s}", .{trimmed});
    }

    // ───────────── Mouse ─────────────

    /// Converts a screen cell into a text position.
    fn posAt(self: *const App, col: i32, row: i32) Pos {
        const r: usize = @intCast(std.math.clamp(row, 0, @as(i32, @intCast(self.text_h)) - 1));
        const x: usize = @intCast(@max(col - @as(i32, @intCast(self.split_x + self.gutter_w)), 0));
        if (self.cfg.wrap and self.text_w >= 8) {
            var row_acc: usize = 0;
            var line = self.d.top_line;
            // The top line may be shown from a later row on.
            var skip = self.d.top_seg;
            const total = self.d.ed.buf.lineCount();
            while (line < total) : (line += 1) {
                const l = self.d.ed.buf.line(line);
                const rows = draw_mod.docRows(self, line) -| skip;
                if (r < row_acc + rows) {
                    return .{ .line = line, .col = text.wrapColAt(l, self.d.ed.tab_width, self.text_w, r - row_acc + skip, x) };
                }
                row_acc += rows;
                skip = 0;
            }
            const last = total - 1;
            return .{ .line = last, .col = self.d.ed.buf.line(last).len };
        }
        const line = @min(self.d.top_line + r, self.d.ed.buf.lineCount() - 1);
        const l = self.d.ed.buf.line(line);
        return .{ .line = line, .col = text.colAtDisplay(l, x + self.d.left_col, self.d.ed.tab_width) };
    }

    fn handleMouse(self: *App, raw: vaxis.Mouse) void {
        if (self.prompt != null and self.palette == null) return;
        var m = self.vx.translateMouse(raw);
        const ed = &self.d.ed;

        // About: a click acts like a key.
        if (self.about != null) {
            if (m.type == .press and (m.button == .left or m.button == .right)) self.aboutPoke();
            return;
        }
        if (self.health_open) {
            switch (m.button) {
                .wheel_up => self.health_top -|= 3,
                .wheel_down => self.health_top +|= 3,
                else => if (m.type == .press and (m.button == .left or m.button == .right)) self.closeHealth(),
            }
            return;
        }

        // Settings page: hover selects, click toggles (right click: backwards),
        // wheel scrolls, clicking outside closes.
        if (self.settings_open) {
            const b = self.set_box;
            const in_card = m.col >= b.x0 and m.col < b.x1 and m.row >= b.y0 and m.row < b.y1;
            const in_list = in_card and m.row >= b.list_y and m.row < b.list_y + b.list_h;
            const idx: usize = if (in_list) self.set_top + @as(usize, @intCast(m.row - @as(i32, b.list_y))) else 0;
            switch (m.button) {
                .wheel_up, .wheel_down => {
                    const v = iro.settings.scroll(self.set_sel, self.set_top, if (m.button == .wheel_up) -3 else 3, b.list_h);
                    self.set_sel = v.sel;
                    self.set_top = v.top;
                },
                else => {
                    if (m.type == .press and self.set_capture) {
                        self.set_capture = false;
                        return self.say(false, "Abgebrochen, die Taste bleibt", "Cancelled, the key stays", .{});
                    }
                    if (in_list and iro.settings.selectable(idx)) {
                        if (m.type == .motion) self.set_sel = idx;
                        if (m.type == .press and (m.button == .left or m.button == .right)) {
                            self.set_sel = idx;
                            return self.changeSetting(idx, if (m.button == .right) -1 else 1);
                        }
                    }
                    if (m.type == .press and !in_card) self.closeSettings();
                },
            }
            return;
        }

        // Main menu: hover selects, click runs, clicking outside closes.
        if (self.menu_open) {
            const b = self.menu_box;
            const in_card = m.col >= b.x0 and m.col < b.x1 and m.row >= b.y0 and m.row < b.y1;
            const idx: ?usize = if (in_card and m.row >= b.first_row and m.row < b.first_row + iro.menu.entries.len)
                @intCast(m.row - @as(i32, b.first_row))
            else
                null;
            switch (m.button) {
                .wheel_up => self.menu_sel = iro.menu.move(self.menu_sel, -1),
                .wheel_down => self.menu_sel = iro.menu.move(self.menu_sel, 1),
                else => {
                    if (idx) |i| if (iro.menu.isItem(i)) {
                        if (m.type == .motion) self.menu_sel = i;
                        if (m.type == .press and m.button == .left) return self.runMenuItem(i);
                    };
                    if (m.type == .press and !in_card) self.closeMenu();
                },
            }
            return;
        }

        // Open palette: hover selects, clicking an entry runs it, clicking
        // outside the card closes it, the wheel moves the selection.
        if (self.palette) |*p| {
            const box = self.pal_box;
            const in_card = m.col >= box.x0 and m.col < box.x1 and m.row >= box.y0 and m.row < box.y1;
            const in_list = m.col >= box.x and m.col < box.x + box.w and m.row >= box.y and m.row < box.y + box.rows;
            switch (m.button) {
                .wheel_up => p.selected -|= 1,
                .wheel_down => p.selected = @min(p.selected + 1, self.paletteItems().len -| 1),
                else => {
                    if (in_list) {
                        const target = p.top + @as(usize, @intCast(m.row - @as(i32, box.y)));
                        if (m.type == .motion) p.selected = target;
                        if (m.type == .press and m.button == .left) {
                            p.selected = target;
                            return self.paletteKey(.{ .codepoint = Key.enter });
                        }
                    } else if (m.type == .press and !in_card) {
                        self.closePalette();
                    }
                },
            }
            return;
        }

        // Tab bar: left click brings the tab to the front, middle click closes it.
        if (m.row >= 0 and m.row < self.tabs_h) {
            if (m.type != .press or (m.button != .left and m.button != .middle)) return;
            for (self.tab_spans) |span| {
                if (m.col >= span.x0 and m.col < span.x1) {
                    self.switchTo(span.index);
                    if (m.button == .middle) self.requestClose();
                    break;
                }
            }
            return;
        }
        // From here on, rows count below the tab bar.
        m.row -= @intCast(self.tabs_h);
        const in_tree = self.tree_w > 0 and m.col >= 0 and m.col < self.tree_w and m.row >= 0 and m.row < self.text_h;

        if (in_tree) {
            const t = &self.tree.?;
            switch (m.button) {
                .wheel_up => {
                    self.tree_top -|= wheel_lines;
                    self.tree_follow = false;
                    return;
                },
                .wheel_down => {
                    self.tree_top += wheel_lines;
                    self.tree_follow = false;
                    return;
                },
                else => {},
            }
            // Dragging and releasing belong to a selection in the text and
            // continue below. Only a fresh click means the tree.
            if (m.type == .press) {
                if (m.button != .left) return;
                self.dragging = false;
                self.focus = .tree;
                self.msg_len = 0;
                self.tree_follow = true;
                // The top row is the folder name: clicking it goes up one level.
                if (m.row == 0) return self.treeUp();
                const index = self.tree_top + @as(usize, @intCast(m.row)) - 1;
                if (index < t.entries.items.len) {
                    self.tree_on_header = false;
                    t.selected = index;
                    self.treeActivate(index);
                }
                return;
            }
        }

        switch (m.button) {
            .wheel_up, .wheel_down => {
                const up = m.button == .wheel_up;
                if (self.cfg.wrap and self.text_w >= 8) {
                    // By rows, or a line taller than the screen is skipped.
                    draw_mod.scrollRows(self, if (up) -wheel_lines else wheel_lines);
                } else if (up) {
                    self.d.top_line -|= wheel_lines;
                } else {
                    self.d.top_line = @min(self.d.top_line + wheel_lines, ed.buf.lineCount() -| 1);
                }
                self.d.follow = false;
                return;
            },
            else => {},
        }

        const in_text = m.row >= 0 and m.row < self.text_h;
        if (m.type == .release) {
            self.scroll_drag = false;
            self.minimap_drag = false;
        }
        if (self.split_div_col > 0 and in_text and m.type == .press and m.button == .left and m.col >= @as(i32, @intCast(self.tree_w))) {
            const div: i32 = @intCast(self.split_div_col);
            if (self.split_right_active and m.col < div) {
                self.switchSplitSide(false);
                return;
            }
            if (!self.split_right_active and m.col > div) {
                self.switchSplitSide(true);
                return;
            }
            if (m.col == div) return;
        }
        // Minimap: click centres the viewport on that spot, dragging scrolls along.
        const map_col: i32 = @intCast(self.split_x + self.gutter_w + self.text_w);
        const map_end: i32 = map_col + @as(i32, @intCast(self.minimap_w));
        const on_map = self.minimap_w > 0 and in_text and m.col >= map_col and m.col < map_end and m.type == .press and m.button == .left;
        if (on_map or (self.minimap_drag and m.type == .drag)) {
            self.minimap_drag = true;
            self.dragging = false;
            self.scroll_drag = false;
            const r: usize = @intCast(std.math.clamp(m.row, 0, @as(i32, @intCast(self.text_h)) - 1));
            self.d.top_line = iro.minimap.targetTopLine(r, self.text_h, ed.buf.lineCount());
            self.d.top_seg = 0;
            self.d.follow = false;
            return;
        }
        // Scrollbar: click jumps there, dragging scrolls along.
        const bar_col: i32 = map_end;
        const on_bar = self.scroll_w > 0 and in_text and m.col == bar_col and m.type == .press and m.button == .left;
        if (on_bar or (self.scroll_drag and m.type == .drag)) {
            self.scroll_drag = true;
            self.dragging = false;
            const r: usize = @intCast(std.math.clamp(m.row, 0, @as(i32, @intCast(self.text_h)) - 1));
            const n = ed.buf.lineCount();
            self.d.top_line = @min(r * n / @max(self.text_h, 1), n -| 1);
            self.d.top_seg = 0;
            self.d.follow = false;
            return;
        }
        switch (m.type) {
            .press => {
                if (!in_text) return;
                if (m.button == .middle) {
                    // Middle click pastes the primary selection at the click
                    // position.
                    self.focus = .text;
                    ed.setCursor(self.posAt(m.col, m.row), false);
                    self.paste(true);
                    self.d.follow = true;
                    return;
                }
                if (m.button != .left) return;
                self.focus = .text;
                const p = self.posAt(m.col, m.row);
                const now = Io.Timestamp.now(self.io, .awake);
                var count: u8 = 1;
                if (self.last_click) |lc| {
                    const ms = lc.at.durationTo(now).toMilliseconds();
                    if (ms < 400 and lc.pos.eql(p)) count = if (lc.count >= 3) 1 else lc.count + 1;
                }
                self.last_click = .{ .at = now, .pos = p, .count = count };
                switch (count) {
                    1 => {
                        ed.setCursor(p, m.mods.shift);
                        self.dragging = true;
                    },
                    2 => {
                        ed.selectWordAt(p);
                        self.copyPrimary();
                    },
                    else => {
                        ed.selectLineAt(p);
                        self.copyPrimary();
                    },
                }
                self.msg_len = 0;
                self.d.follow = true;
                if (self.cfg.vim_mode and self.vim.mode != .insert) {
                    self.vim.enterFromEditorSelection(ed);
                }
            },
            .drag => {
                if (!self.dragging) return;
                ed.setCursor(self.posAt(m.col, m.row), true);
                self.d.follow = true;
                if (self.cfg.vim_mode and self.vim.mode != .insert) {
                    self.vim.enterFromEditorSelection(ed);
                }
            },
            .release => {
                // Mouse released: copy the fresh selection right away.
                if (self.dragging) self.copyPrimary();
                self.dragging = false;
                if (self.cfg.vim_mode and self.vim.mode != .insert) {
                    self.vim.enterFromEditorSelection(ed);
                }
            },
            .motion => {},
        }
    }
};

/// Turns a path argument into a full path, even if the file doesn't exist yet.
/// `arg` as an absolute path under the name it was given: a symlink stays a
/// symlink, so the tab shows its name and Config Guard sees the usual path
/// (the same as files opened with Ctrl+O or from the tree). Only a path with
/// ".." is resolved for real, because to the kernel "link/../x" is a
/// different file than it looks like on paper.
/// A file named on the command line, with the position to start at.
const FileArg = struct {
    name: []const u8,
    target: ?iro.cli.Target = null,
    /// Given after `--`: never read as `file:42`.
    literal: bool = false,
    /// `-`: the text comes from standard input.
    stdin: bool = false,
};

/// Puts the cursor of a freshly opened file at a command-line position. Lines
/// and columns past the end land on the last line or at the end of the line.
fn moveToTarget(doc: *Doc, t: iro.cli.Target) void {
    const buf = &doc.ed.buf;
    const line = @min(t.line - 1, buf.lineCount() - 1);
    doc.ed.setCursor(.{ .line = line, .col = iro.cli.byteCol(buf.line(line), t.col) }, false);
    doc.follow = true;
    doc.start_flash = true;
}

/// `iro -`: text piped in becomes an unnamed tab. It counts as unsaved, so
/// quitting asks and a crash does not lose it.
fn loadStdin(gpa: Allocator, io: Io, l: Lang) !*Doc {
    const in = Io.File.stdin();
    if (in.isTty(io) catch false) failL(l, "nichts zum Lesen für -. Beispiel: journalctl -b | iro -", "nothing piped in for -. Example: journalctl -b | iro -", .{});
    const loaded = fileio.loadStream(gpa, io, in) catch |err| switch (err) {
        error.BinaryFile => failL(l, "Die Eingabe sind Binärdaten, kein lesbarer Text.", "The input is binary data, not readable text.", .{}),
        error.FileTooBig => failL(l, "Die Eingabe ist größer als 256 MB.", "The input is larger than 256 MB.", .{}),
        else => failL(l, "Die Eingabe lässt sich nicht lesen ({s}).", "The input cannot be read ({s}).", .{@errorName(err)}),
    };
    var ed = Editor.fromBuffer(gpa, loaded.buf);
    const empty = ed.buf.lineCount() == 1 and ed.buf.line(0).len == 0;
    if (!empty) ed.markUnsaved();
    const doc = Doc.create(gpa, ed, loaded.meta, null) catch |err| {
        ed.deinit();
        return err;
    };
    doc.ram_backup = true;
    // Back it up right away, not only after the first keystroke.
    doc.swapped_rev = std.math.maxInt(u64);
    return doc;
}

fn resolvePath(gpa: Allocator, io: Io, arg: []const u8) ![]u8 {
    const cwd = Io.Dir.cwd();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var parts = std.mem.tokenizeScalar(u8, arg, '/');
    const up = while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) break true;
    } else false;
    if (up) if (cwd.realPathFile(io, arg, &buf)) |n| return gpa.dupe(u8, buf[0..n]) else |_| {};
    if (std.fs.path.isAbsolute(arg)) return std.fs.path.resolveAlloc(gpa, &.{arg});
    const n = try cwd.realPath(io, &buf);
    return std.fs.path.resolveAlloc(gpa, &.{ buf[0..n], arg });
}

/// Do `a` and `b` lead to the same file (the same name, or a symlink and its
/// target)?
fn samePath(io: Io, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var buf_a: [Io.Dir.max_path_bytes]u8 = undefined;
    var buf_b: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = Io.Dir.cwd();
    const na = cwd.realPathFile(io, a, &buf_a) catch return false;
    const nb = cwd.realPathFile(io, b, &buf_b) catch return false;
    return std.mem.eql(u8, buf_a[0..na], buf_b[0..nb]);
}

fn notifyTerminate(ctx: *anyopaque) void {
    const loop: *Loop = @ptrCast(@alignCast(ctx));
    loop.postEvent(.terminate) catch {};
}

/// Sends the finished frame to the terminal.
fn present(vx: *vaxis.Vaxis, writer: *Io.Writer) !void {
    try vx.render(writer);
    try writer.flush();
}

fn colorTicker(loop: *Loop, io: Io) void {
    while (true) {
        io.sleep(.fromSeconds(10), .awake) catch return;
        loop.postEvent(.color_tick) catch return;
    }
}

fn swapTimer(loop: *Loop, io: Io) void {
    io.sleep(.fromSeconds(2), .awake) catch return;
    loop.postEvent(.tick) catch {};
}

/// Starts the recovery timer once a tab holds a change its recovery file
/// doesn't know yet. With nothing unsaved, there is nothing to wake up for.
fn armSwapTimer(app: *App, timers: *Io.Group, loop: *Loop, io: Io) void {
    if (app.swap_armed) return;
    for (app.docs.items) |doc| {
        if (!App.swapDue(doc)) continue;
        timers.concurrent(io, swapTimer, .{ loop, io }) catch {
            // No thread to wait with: back up right away instead.
            for (app.docs.items) |d| app.writeSwap(d);
            return;
        };
        app.swap_armed = true;
        return;
    }
}

const usage_de =
    \\iro (色 · Instant · Riced · Operator) – Terminal-Editor von Mausmann
    \\
    \\Aufruf:  iro [+ZEILE[,SPALTE]] [DATEI ...] [ORDNER]
    \\         iro DATEI:ZEILE[:SPALTE]   (so, wie Compiler Fehler melden)
    \\         iro -- DATEI               (danach nur noch Dateinamen)
    \\         BEFEHL | iro -             (Text aus einer Pipe, ungespeichert)
    \\
    \\  Strg+S  speichern          Strg+Z  rückgängig
    \\  Strg+Q  beenden            Strg+Y  wiederholen
    \\  Strg+F  suchen (F3 weiter) Strg+G  gehe zu Zeile (Alt+B: Gegenklammer)
    \\  Alt+N/P nächste / vorherige Git-Änderung
    \\  Strg+C/X/V  kopieren, ausschneiden, einfügen
    \\              (ohne Markierung: die ganze Zeile)
    \\  Strg+A  alles markieren    Shift+Pfeile  markieren
    \\  Strg+R  suchen und ersetzen (Alt+R im Suchfeld: Regex .*, \1…\9)
    \\  Strg+K  Kommentar ein/aus      Strg+D  Zeile verdoppeln
    \\  Alt+Hoch/Runter  Zeile verschieben
    \\  Tab / Shift+Tab  markierte Zeilen ein- und ausrücken
    \\  F12     speichern unter neuem Namen
    \\  Strg+B  Dateibaum holen, nochmal: Baum weg (Esc: zurück zum Text)
    \\          im Baum: Rücktaste eine Ebene höher, N neue Datei, O neuer Ordner,
    \\          F2 umbenennen, Entf in den Papierkorb (wie im Dateimanager)
    \\
    \\  Strg+P  Befehlspalette: alle Befehle zum Suchen und Auswählen
    \\  Alt+H   Hilfe: alle Tasten und Zeichen kurz erklärt
    \\  Esc/F10 Hauptmenü (Esc nur, wenn nichts aufzuheben ist)
    \\  F9      Über iro
    \\  F1      Hinweisleiste aus/ein (die Wahl wird gemerkt)
    \\  Alt+G   Gear wechseln: Blade (nur Text) ⇄ Forge (Baum, Minimap, Git)
    \\  Alt+M   Minimap rechts aus/ein
    \\  Alt+W   Zeilenumbruch (Soft-Wrap) ein/aus
    \\  Alt+V   Ansicht teilen (Alt+Links/Rechts wechselt die Seite)
    \\  Strg+Leer / Alt+Leer  Wort vervollständigen
    \\
    \\  Strg+O  Datei suchen und öffnen (Tab oder "/": Pfad eintippen,
    \\          dort ergänzt Tab den angefangenen Namen)
    \\  Alt+Z   in einen Ordner aus zoxide springen
    \\
    \\  Tabs:   Strg+N neu     Strg+W schließen
    \\          Strg+Bild auf/ab wechseln        Alt+1…9 direkt
    \\
    \\  -v, --view nur zum Lesen öffnen (keine Änderungen, kein Lock)
    \\  --blade    in Blade starten (sonst: Datei → Blade, Ordner → Forge)
    \\  --forge    in Forge starten
    \\  --health   Systemcheck: Config, Terminal und optionale Werkzeuge prüfen
    \\  --version  Version anzeigen
    \\  --help     diese Hilfe
    \\
    \\Copyright (C) 2026 Mausmann · Lizenz: GNU GPL v3+ (siehe LICENSE)
    \\
;

const usage_en =
    \\iro (色 · Instant · Riced · Operator) – terminal editor by Mausmann
    \\
    \\Usage:  iro [+LINE[,COLUMN]] [FILE ...] [FOLDER]
    \\        iro FILE:LINE[:COLUMN]   (the way compilers report errors)
    \\        iro -- FILE              (only file names after this)
    \\        COMMAND | iro -          (text from a pipe, unsaved)
    \\
    \\  Ctrl+S  save               Ctrl+Z  undo
    \\  Ctrl+Q  quit               Ctrl+Y  redo
    \\  Ctrl+F  find (F3 next)     Ctrl+G  go to line (Alt+B: matching bracket)
    \\  Alt+N/P next / previous git change
    \\  Ctrl+C/X/V  copy, cut, paste
    \\              (without a selection: the whole line)
    \\  Ctrl+A  select all         Shift+Arrows  select
    \\  Ctrl+R  find and replace (Alt+R in the prompt: regex .*, \1…\9)
    \\  Ctrl+K  toggle comment         Ctrl+D  duplicate line
    \\  Alt+Up/Down  move line
    \\  Tab / Shift+Tab  indent / outdent selected lines
    \\  F12     save under a new name
    \\  Ctrl+B  show the file tree, again: hide it (Esc: back to the text)
    \\          in the tree: Backspace up a folder, N new file, O new folder,
    \\          F2 rename, Del moves to the trash (same as your file manager)
    \\
    \\  Ctrl+P  command palette: every command, searchable
    \\  Alt+H   help: every key and mark explained
    \\  Esc/F10 main menu (Esc only when there's nothing to cancel)
    \\  F9      about iro
    \\  F1      hint bar on/off (remembered)
    \\  Alt+G   switch gear: Blade (just text) ⇄ Forge (tree, minimap, git)
    \\  Alt+M   minimap on/off
    \\  Alt+W   soft wrap on/off
    \\  Alt+V   split view (Alt+Left/Right switches sides)
    \\  Ctrl+Space / Alt+Space  complete word
    \\
    \\  Ctrl+O  find and open a file (Tab or "/": type a path,
    \\          where Tab completes the name)
    \\  Alt+Z   jump to a folder from zoxide
    \\
    \\  Tabs:   Ctrl+N new     Ctrl+W close
    \\          Ctrl+PgUp/PgDn switch          Alt+1…9 direct
    \\
    \\  -v, --view open read-only (no edits, no file lock)
    \\  --blade    start in Blade (otherwise: file → Blade, folder → Forge)
    \\  --forge    start in Forge
    \\  --health   health check: inspect config, terminal and optional helpers
    \\  --version  show the version
    \\  --help     this help
    \\
    \\Copyright (C) 2026 Mausmann · License: GNU GPL v3+ (see LICENSE)
    \\
;

/// Which gear at start if neither the command line nor the config says: opening
/// a single file means a quick edit (Blade). Several files, a folder or nothing
/// at all mean a project (Forge).
fn autoGear(file_count: usize, has_dir: bool) config.Gear {
    return if (file_count == 1 and !has_dir) .blade else .forge;
}

test "gear at start" {
    try std.testing.expectEqual(config.Gear.blade, autoGear(1, false));
    try std.testing.expectEqual(config.Gear.forge, autoGear(2, false));
    try std.testing.expectEqual(config.Gear.forge, autoGear(1, true));
    try std.testing.expectEqual(config.Gear.forge, autoGear(0, false));
}

/// `iro --search-probe FOLDER [WORD]`: indexes FOLDER like the file search and
/// reports how long it takes, how many files there are and what would rank
/// first for WORD, then how long the project search takes for it. For measuring
/// whether both are fast enough.
fn searchProbe(gpa: Allocator, io: Io, args: []const [:0]const u8) !void {
    const dir_arg = if (args.len > 2) args[2] else ".";
    const root = try resolvePath(gpa, io, dir_arg);
    defer gpa.free(root);
    const idx = try iro.index.Index.start(gpa, io, root, .{}, null);
    defer idx.deinit();
    idx.wait();
    std.debug.print("{d} files indexed in {d} ms{s} ({s})\n", .{ idx.entries.items.len, idx.took_ms, if (idx.truncated) ", TRUNCATED" else "", root });
    if (args.len < 4) return;
    const needle = args[3];
    var hits: std.ArrayList(SearchHit) = .empty;
    defer hits.deinit(gpa);
    const t0 = Io.Timestamp.now(io, .awake);
    const typo = try iro.search.rank(gpa, io, idx.entries.items, .{ .needle = needle }, null, &hits);
    const ms = t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    std.debug.print("\"{s}\": {d} matches in {d} ms{s}\n", .{ needle, hits.items.len, ms, if (typo) " (approximate, typo forgiven)" else "" });
    for (hits.items[0..@min(hits.items.len, 12)]) |h| {
        std.debug.print("  {d:>5}  {s}\n", .{ h.score, idx.entries.items[h.index].path });
    }
    // The same word in the contents, as plain text and as a regex.
    if (needle.len < iro.grep.min_query) return;
    const project = try iro.grep.Project.create(std.heap.smp_allocator, io, root, iro.index.gitRoot(io, root) != null, &.{});
    defer project.release();
    for ([_]bool{ false, false, true }, [_][]const u8{ "contents, listing files", "contents", "contents, regex" }) |is_regex, what| {
        const t1 = Io.Timestamp.now(io, .awake);
        const job = iro.grep.Job.start(project, needle, is_regex, .{ .limit = std.math.maxInt(u32) }, null) catch return;
        defer job.deinit();
        job.wait();
        const took = t1.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        std.debug.print("{s}: {d} lines in {d} of {d} files, {d} ms{s}\n", .{ what, job.hits.items.len, job.files, project.paths.len, took, if (job.truncated) ", INCOMPLETE" else "" });
    }
}

const SearchHit = iro.search.Hit;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("iro: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn writeStdout(io: Io, bytes: []const u8) !void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => return err,
    };
}

/// Errors before start, in the system language (init.lua has not been read
/// yet).
fn failL(l: Lang, comptime de: []const u8, comptime en: []const u8, args: anytype) noreturn {
    if (l == .en) fail(en, args) else fail(de, args);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    const sys_lang = iro.lang.fromLocale(env.get("LC_ALL"), env.get("LC_MESSAGES"), env.get("LANG"));
    var file_args: std.ArrayList(FileArg) = .empty;
    defer file_args.deinit(gpa);
    var cli_gear: ?config.Gear = null;
    var cli_view = false;
    // `+LINE[,COLUMN]` applies to the next file, as in nano and vim.
    var pending_target: ?iro.cli.Target = null;
    // After `--`, every argument is a file name, even `+42` or `--help`.
    var names_only = false;
    for (args[1..]) |a| {
        if (names_only) {
            try file_args.append(gpa, .{ .name = a, .target = pending_target, .literal = true });
            pending_target = null;
        } else if (std.mem.eql(u8, a, "--")) {
            names_only = true;
        } else if (std.mem.eql(u8, a, "-")) {
            try file_args.append(gpa, .{ .name = a, .target = pending_target, .stdin = true });
            pending_target = null;
        } else if (iro.cli.parsePlus(a)) |t| {
            pending_target = t;
        } else if (std.mem.eql(u8, a, "--version")) {
            const line = try std.fmt.allocPrint(init.arena.allocator(), "iro {s} (色 · Instant · Riced · Operator) — {s} Mausmann (GPL-3.0-or-later)\n", .{ version, if (sys_lang == .en) "by" else "von" });
            try writeStdout(io, line);
            return;
        } else if (std.mem.eql(u8, a, "--search-probe")) {
            return searchProbe(gpa, io, args);
        } else if (std.mem.eql(u8, a, "--health")) {
            const rows = try iro.health.collect(init.arena.allocator(), io, env, sys_lang, null);
            const txt = try iro.health.formatText(init.arena.allocator(), rows, version, sys_lang);
            try writeStdout(io, txt);
            return;
        } else if (std.mem.eql(u8, a, "--blade")) {
            cli_gear = .blade;
        } else if (std.mem.eql(u8, a, "--forge")) {
            cli_gear = .forge;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--view")) {
            cli_view = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try writeStdout(io, if (sys_lang == .en) usage_en else usage_de);
            return;
        } else {
            try file_args.append(gpa, .{ .name = a, .target = pending_target });
            pending_target = null;
        }
    }

    // Load files before switching the terminal over, so error messages land
    // readably in the shell. Every file becomes a tab.
    var docs: std.ArrayList(*Doc) = .empty;
    var first_is_new = false;
    var start_dir: ?[]u8 = null;
    var stdin_read = false;
    for (file_args.items) |file_arg| {
        if (file_arg.stdin) {
            // A second `-` finds nothing left to read.
            if (stdin_read) continue;
            stdin_read = true;
            const doc = try loadStdin(gpa, io, sys_lang);
            if (cli_view) {
                doc.view_only = true;
                doc.read_only = true;
                doc.ed.markSaved();
            }
            try docs.append(gpa, doc);
            if (file_arg.target) |t| moveToTarget(doc, t);
            continue;
        }
        var arg = file_arg.name;
        var target = file_arg.target;
        // `file:42:7` is a position only if no file of exactly that name
        // exists but the shorter name does. A new file never gets split.
        if (!file_arg.literal) if (iro.cli.splitLocation(arg)) |loc| {
            const cwd = Io.Dir.cwd();
            const whole_exists = if (cwd.access(io, arg, .{})) |_| true else |_| false;
            if (!whole_exists) if (cwd.access(io, loc.path, .{})) |_| {
                arg = loc.path;
                target = loc.target;
            } else |_| {};
        };
        const path = try resolvePath(gpa, io, arg);
        var twice: ?*Doc = null;
        for (docs.items) |doc| {
            if (doc.path) |dp| if (samePath(io, dp, path)) {
                twice = doc;
            };
        }
        if (twice) |doc| {
            gpa.free(path);
            if (target) |t| moveToTarget(doc, t);
            continue;
        }
        if (fileio.load(gpa, io, Io.Dir.cwd(), path)) |loaded| {
            const doc = try Doc.create(gpa, Editor.fromBuffer(gpa, loaded.buf), loaded.meta, path);
            if (cli_view) {
                doc.view_only = true;
                doc.read_only = true;
            }
            try docs.append(gpa, doc);
            if (target) |t| moveToTarget(doc, t);
        } else |err| switch (err) {
            error.FileNotFound => {
                if (docs.items.len == 0) first_is_new = true;
                try docs.append(gpa, try Doc.create(gpa, try Editor.init(gpa), .{}, path));
            },
            error.BinaryFile => failL(sys_lang, "{s} ist eine Binärdatei und kein lesbarer Text. iro öffnet sie nicht, um nichts zu beschädigen.", "{s} is a binary file, not readable text. iro won't open it so nothing gets damaged.", .{arg}),
            error.FileTooBig => failL(sys_lang, "{s} ist größer als 256 MB.", "{s} is larger than 256 MB.", .{arg}),
            // A folder becomes the root of the file tree.
            error.IsDir => {
                if (start_dir) |old| gpa.free(old);
                start_dir = path;
            },
            error.AccessDenied, error.PermissionDenied => failL(sys_lang, "keine Leserechte für {s}.", "no read permission for {s}.", .{arg}),
            else => failL(sys_lang, "{s} lässt sich nicht öffnen ({s}).", "{s} cannot be opened ({s}).", .{ arg, @errorName(err) }),
        }
    }
    if (docs.items.len == 0) try docs.append(gpa, try Doc.create(gpa, try Editor.init(gpa), .{}, null));

    var tty_buf: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buf);
    defer tty.deinit();
    const writer = tty.writer();

    var vx = try vaxis.init(io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, writer);

    var app: App = .{
        .gpa = gpa,
        .io = io,
        .env = init.environ_map,
        .vx = &vx,
        .tty = &tty,
        .docs = docs,
        .d = docs.items[0],
        .start_dir = start_dir,
        .frame = .init(gpa),
    };
    defer app.deinit();
    app.loadHintsChoice();
    app.sys_lang = sys_lang;
    app.applyConfig(); // in case there is no init.lua at all
    app.loadConfig(false);
    // Command line beats config, config beats "auto". Auto: single file → Blade.
    app.gear = cli_gear orelse app.cfg.gear orelse autoGear(file_args.items.len, start_dir != null);
    // A gear asked for on the command line holds through startup: the tree
    // for a folder or restored tabs do not shift it. Later actions may.
    app.gear_held = cli_gear != null;
    for (app.docs.items) |doc| {
        app.d = doc;
        app.initSwapPath() catch {};
        app.detectLang();
        app.loadGitBase(doc);
    }
    // The recovery question comes as soon as a tab is brought to the front. For
    // the first one, that's now.
    app.d = app.docs.items[0];
    // Unnamed files from a crashed session come back as tabs of their own.
    // They take the place of an empty first tab, never of a file or piped text.
    const keep_first = !app.d.pristine();
    const restored = app.recoverScratch();
    if (keep_first or restored == 0) {
        app.cur = 0;
        app.activate(); // also asks about a backup of the first file
    }
    if (restored == 1 and app.prompt == null) {
        app.say(false, "Ungespeicherter Text aus der letzten Sitzung ist wieder da", "Unsaved text from your last session is back", .{});
    } else if (restored > 1 and app.prompt == null) {
        app.say(false, "{d} ungespeicherte Texte aus der letzten Sitzung sind wieder da", "{d} unsaved texts from your last session are back", .{restored});
    }
    if (first_is_new and app.prompt == null and app.msg_len == 0) app.say(false, "Neue Datei", "New file", .{});
    if (start_dir != null) {
        app.flipTree();
    } else if (app.cfg.tree_on_start and app.gear == .forge) {
        app.flipTree();
        app.focus = .text;
    }
    app.gear_held = false;

    var loop: Loop = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();
    // Terminals that report size changes themselves (kitty, foot, ghostty)
    // need no signal; for all others SIGWINCH is the only way to notice a
    // resize. Once the terminal reports in-band, vaxis ignores the signal.
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    app.loop = &loop;
    // Deferred after `loop.stop`, so it ends before the loop does.
    iro.signals.start(io, .{ .ctx = &loop, .func = notifyTerminate }) catch {};
    defer iro.signals.stop(io);
    // Deferred after `loop.stop`, so it runs before it.
    defer {
        app.stopIndexes();
        app.loop = null;
    }
    if (app.start_dir) |d| app.search_dir = gpa.dupe(u8, d) catch null;
    app.loadRecent();
    app.loadPositions();
    for (app.docs.items) |doc| if (doc.path) |path| {
        if (doc.meta.disk != null) app.rememberRecent(path);
        app.restorePosition(doc);
    };

    try vx.enterAltScreen(writer);
    // Tell kitty that an editor is running here. kitty.conf can use this to
    // release keys that kitty would otherwise grab (map --when-focus-on
    // var:in_editor ...). Other terminals ignore it.
    try writer.writeAll("\x1b]1337;SetUserVar=in_editor=MQ==\x07");
    defer {
        writer.writeAll("\x1b]1337;SetUserVar=in_editor\x07") catch {};
        writer.flush() catch {};
    }
    try vx.setMouseMode(writer, true);
    try vx.setBracketedPaste(writer, true);
    try writer.flush();
    try vx.queryTerminal(writer, .fromSeconds(1));
    app.queryColors();
    app.flashStartTarget();
    if (vx.caps.kitty_graphics) {
        app.logo_img = vx.loadImage(gpa, writer, .{ .mem = logo_png }) catch null;
    }
    defer if (app.logo_img) |img| {
        vx.freeImage(writer, img.id);
        writer.flush() catch {};
    };
    app.updateTitle();

    var color_task = try io.concurrent(colorTicker, .{ &loop, io });
    defer color_task.cancel(io);
    var swap_timers: Io.Group = .init;
    defer swap_timers.cancel(io);

    while (!app.should_quit) {
        armSwapTimer(&app, &swap_timers, &loop, io);
        const event = if (app.isAnimating()) blk: {
            if (loop.tryEvent() catch @as(?Event, .terminate)) |ev| break :blk ev;
            io.sleep(.fromMilliseconds(16), .awake) catch {};
            app.stepAnimation();
            draw_mod.draw(&app);
            present(&vx, writer) catch {
                app.backupAll();
                break;
            };
            continue;
        } else loop.nextEvent() catch .terminate;
        switch (event) {
            .key_press => |key| app.handleKey(key),
            .mouse => |m| app.handleMouse(m),
            .winsize => |ws| try vx.resize(gpa, writer, ws),
            .color_report => |r| {
                if (!app.onColorReport(r)) continue;
            },
            .paste_start => {
                app.pasting = true;
                app.paste_buf.clearRetainingCapacity();
            },
            .paste_end => app.finishPaste(),
            .index_progress => {
                app.onIndexProgress();
                app.reapJobs();
                // Only redraw if a search is open (or was, until this moment).
                if (app.palette == null) continue;
                app.grepEnterPending();
            },
            .tick => {
                app.swap_armed = false;
                for (app.docs.items) |doc| app.writeSwap(doc);
                continue; // nothing changes on screen
            },
            .color_tick => {
                app.queryColors();
                continue;
            },
            .focus_in => {
                if (app.prompt != null) {
                    app.outside_pending = true;
                    continue;
                }
                if (!app.checkAllOutside()) continue;
            },
            .terminate => {
                app.backupAll();
                break;
            },
        }
        // The prompt that held back the check has just closed.
        if (app.outside_pending and app.prompt == null) {
            app.outside_pending = false;
            _ = app.checkAllOutside();
        }
        draw_mod.draw(&app);
        // A terminal that can no longer be written to is gone.
        present(&vx, writer) catch {
            app.backupAll();
            break;
        };
    }
    app.saveAllPositions();
}
