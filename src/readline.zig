const std = @import("std");
const builtin = @import("builtin");
const state_mod = @import("state.zig");
const sys = @import("sys.zig");
const comp_plugins = @import("comp_plugins.zig");
const exec = @import("exec.zig");

pub const ReadOutcome = union(enum) {
    line: []u8,
    interrupted,
    eof,
};

pub const KeyChar = struct {
    buf: [4]u8 = .{ 0, 0, 0, 0 },
    len: u8 = 0,

    pub fn fromSlice(s: []const u8) KeyChar {
        var kc = KeyChar{};
        const n = @min(s.len, 4);
        @memcpy(kc.buf[0..n], s[0..n]);
        kc.len = @intCast(n);
        return kc;
    }

    pub fn asSlice(self: *const KeyChar) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Key = union(enum) {
    char: KeyChar,
    enter,
    backspace,
    delete,
    shift_delete,
    tab,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    alt_c,
    alt_y,
    alt_dot,
    ctrl_a,
    ctrl_b,
    ctrl_c,
    ctrl_d,
    ctrl_e,
    ctrl_f,
    ctrl_g,
    ctrl_j,
    ctrl_k,
    ctrl_l,
    ctrl_n,
    ctrl_p,
    ctrl_r,
    ctrl_s,
    ctrl_t,
    ctrl_u,
    ctrl_w,
    ctrl_y,
    ctrl_underscore,
    esc,
    resize,
    eof,
    unknown,
};

// ---- UTF-8 & Display Width Helpers ----

inline fn isUtf8Cont(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

inline fn utf8SeqLen(first: u8) usize {
    if ((first & 0x80) == 0) return 1;
    if ((first & 0xE0) == 0xC0) return 2;
    if ((first & 0xF0) == 0xE0) return 3;
    if ((first & 0xF8) == 0xF0) return 4;
    return 1;
}

pub fn floorCharBoundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    var i = pos;
    while (i > 0 and isUtf8Cont(s[i])) : (i -= 1) {}
    return i;
}

pub fn prevCharPos(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var i = @min(pos, s.len) - 1;
    while (i > 0 and isUtf8Cont(s[i])) : (i -= 1) {}
    return i;
}

pub fn nextCharPos(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const step = utf8SeqLen(s[pos]);
    const next = pos + step;
    return if (next > s.len) s.len else next;
}

fn isWordByte(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or
        (b >= '0' and b <= '9') or b == '_' or b >= 128;
}

fn isWideCodepoint(cp: u32) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3040 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF01 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x2FFFF);
}

fn decodeUtf8Char(s: []const u8, pos: usize) struct { cp: u32, len: usize } {
    if (pos >= s.len) return .{ .cp = 0, .len = 0 };
    const slen = std.unicode.utf8ByteSequenceLength(s[pos]) catch return .{ .cp = s[pos], .len = 1 };
    if (pos + slen > s.len) return .{ .cp = s[pos], .len = 1 };
    const cp = std.unicode.utf8Decode(s[pos .. pos + slen]) catch return .{ .cp = s[pos], .len = 1 };
    return .{ .cp = cp, .len = slen };
}

/// Strips `\[`/`\]` readline invisible-width markers (`\x01`/`\x02`) for terminal output.
fn stripPromptMarkers(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |b| {
        if (b != 1 and b != 2) {
            out.append(alloc, b) catch {};
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

/// Estimates terminal column width of a UTF-8 string (skipping `\x01..\x02` and ANSI CSI sequences, counting CJK/emoji as 2).
pub fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    const n = s.len;
    var in_ignore = false;
    while (i < n) {
        const b = s[i];
        if (b == 1) {
            in_ignore = true;
            i += 1;
            continue;
        }
        if (b == 2) {
            in_ignore = false;
            i += 1;
            continue;
        }
        if (in_ignore) {
            i += 1;
            continue;
        }
        if (b == 27 and i + 1 < n and s[i + 1] == '[') {
            i += 2;
            while (i < n) {
                const c = s[i];
                i += 1;
                if (c >= 0x40 and c <= 0x7E) break;
            }
            continue;
        }
        if (b == '\n') {
            w = 0;
            i += 1;
            continue;
        }
        if (b < 128) {
            if (b >= 32 and b != 127) {
                w += 1;
            }
            i += 1;
            continue;
        }
        const dec = decodeUtf8Char(s, i);
        if (dec.len == 0) {
            i += 1;
            continue;
        }
        w += if (isWideCodepoint(dec.cp)) 2 else 1;
        i += dec.len;
    }
    return w;
}

// ---- Multi-line Wrap Layout Math ----

pub const WrapLayout = struct {
    end_row: usize,
    cursor_row: usize,
    cursor_col: usize,
    need_wrap_pad: bool,
};

/// Computes physical wrapped terminal rows and cursor position for a single logical prompt+line.
pub fn computeWrapLayout(total_w: usize, cursor_w: usize, cols: usize) WrapLayout {
    const c = if (cols == 0) 80 else cols;
    const need_wrap_pad = total_w > 0 and (total_w % c) == 0;
    return .{
        .end_row = total_w / c,
        .cursor_row = cursor_w / c,
        .cursor_col = cursor_w % c,
        .need_wrap_pad = need_wrap_pad,
    };
}

// ---- UTF-8 LineBuffer ----

pub const LineBuffer = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,

    pub fn init(alloc: std.mem.Allocator) LineBuffer {
        return .{ .alloc = alloc, .buf = .empty, .cursor = 0 };
    }

    pub fn text(self: *const LineBuffer) []const u8 {
        return self.buf.items;
    }

    pub fn set(self: *LineBuffer, s: []const u8) void {
        self.buf.clearRetainingCapacity();
        self.buf.appendSlice(self.alloc, s) catch {};
        self.cursor = self.buf.items.len;
    }

    pub fn clear(self: *LineBuffer) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
    }

    pub fn insert(self: *LineBuffer, s: []const u8) void {
        if (s.len == 0) return;
        const pos = @min(self.cursor, self.buf.items.len);
        self.buf.insertSlice(self.alloc, pos, s) catch return;
        self.cursor = pos + s.len;
    }

    pub fn replaceRange(self: *LineBuffer, start: usize, end: usize, s: []const u8) void {
        const len = self.buf.items.len;
        const st = @min(start, len);
        const en = @min(@max(end, st), len);
        var next: std.ArrayList(u8) = .empty;
        next.appendSlice(self.alloc, self.buf.items[0..st]) catch return;
        next.appendSlice(self.alloc, s) catch {
            next.deinit(self.alloc);
            return;
        };
        const new_cur = next.items.len;
        next.appendSlice(self.alloc, self.buf.items[en..len]) catch {
            next.deinit(self.alloc);
            return;
        };
        self.buf.deinit(self.alloc);
        self.buf = next;
        self.cursor = new_cur;
    }

    pub fn backspace(self: *LineBuffer) bool {
        if (self.cursor == 0) return false;
        const prev = prevCharPos(self.buf.items, self.cursor);
        self.replaceRange(prev, self.cursor, "");
        self.cursor = prev;
        return true;
    }

    pub fn deleteChar(self: *LineBuffer) bool {
        if (self.cursor >= self.buf.items.len) return false;
        const next = nextCharPos(self.buf.items, self.cursor);
        self.replaceRange(self.cursor, next, "");
        return true;
    }

    pub fn moveLeft(self: *LineBuffer) void {
        self.cursor = prevCharPos(self.buf.items, self.cursor);
    }

    pub fn moveRight(self: *LineBuffer) void {
        self.cursor = nextCharPos(self.buf.items, self.cursor);
    }

    pub fn moveHome(self: *LineBuffer) void {
        self.cursor = 0;
    }

    pub fn moveEnd(self: *LineBuffer) void {
        self.cursor = self.buf.items.len;
    }

    pub fn moveWordLeft(self: *LineBuffer) void {
        var i = self.cursor;
        while (i > 0) {
            const p = prevCharPos(self.buf.items, i);
            if (!isWordByte(self.buf.items[p])) i = p else break;
        }
        while (i > 0) {
            const p = prevCharPos(self.buf.items, i);
            if (isWordByte(self.buf.items[p])) i = p else break;
        }
        self.cursor = i;
    }

    pub fn moveWordRight(self: *LineBuffer) void {
        const n = self.buf.items.len;
        var i = self.cursor;
        while (i < n and !isWordByte(self.buf.items[i])) {
            i = nextCharPos(self.buf.items, i);
        }
        while (i < n and isWordByte(self.buf.items[i])) {
            i = nextCharPos(self.buf.items, i);
        }
        self.cursor = i;
    }

    pub fn killToEnd(self: *LineBuffer, alloc: std.mem.Allocator) []u8 {
        if (self.cursor >= self.buf.items.len) return &.{};
        const killed: []u8 = alloc.dupe(u8, self.buf.items[self.cursor..]) catch &.{};
        self.buf.shrinkRetainingCapacity(self.cursor);
        return killed;
    }

    pub fn killToStart(self: *LineBuffer, alloc: std.mem.Allocator) []u8 {
        if (self.cursor == 0) return &.{};
        const killed: []u8 = alloc.dupe(u8, self.buf.items[0..self.cursor]) catch &.{};
        self.replaceRange(0, self.cursor, "");
        self.cursor = 0;
        return killed;
    }

    pub fn killPrevWord(self: *LineBuffer, alloc: std.mem.Allocator) []u8 {
        if (self.cursor == 0) return &.{};
        var i = self.cursor;
        while (i > 0) {
            const p = prevCharPos(self.buf.items, i);
            const b = self.buf.items[p];
            if (b == ' ' or b == '\t') i = p else break;
        }
        while (i > 0) {
            const p = prevCharPos(self.buf.items, i);
            const b = self.buf.items[p];
            if (b != ' ' and b != '\t') i = p else break;
        }
        const killed: []u8 = alloc.dupe(u8, self.buf.items[i..self.cursor]) catch &.{};
        self.replaceRange(i, self.cursor, "");
        self.cursor = i;
        return killed;
    }

    pub fn transposeChars(self: *LineBuffer) void {
        if (self.buf.items.len < 2 or self.cursor == 0) return;
        const end = if (self.cursor == self.buf.items.len)
            self.cursor
        else
            nextCharPos(self.buf.items, self.cursor);
        const c2_start = prevCharPos(self.buf.items, end);
        if (c2_start == 0) return;
        const c1_start = prevCharPos(self.buf.items, c2_start);
        var next: std.ArrayList(u8) = .empty;
        next.appendSlice(self.alloc, self.buf.items[0..c1_start]) catch return;
        next.appendSlice(self.alloc, self.buf.items[c2_start..end]) catch {
            next.deinit(self.alloc);
            return;
        };
        next.appendSlice(self.alloc, self.buf.items[c1_start..c2_start]) catch {
            next.deinit(self.alloc);
            return;
        };
        next.appendSlice(self.alloc, self.buf.items[end..]) catch {
            next.deinit(self.alloc);
            return;
        };
        self.buf.deinit(self.alloc);
        self.buf = next;
        self.cursor = end;
    }
};

// ---- Editor State (History, Undo, Kill Ring, Ctrl-R Search, Wrap Tracking) ----

const UndoSnapshot = struct {
    text: []u8,
    cursor: usize,
};

const SearchHit = struct {
    hist_idx: usize,
    rank: usize, // 0 = newest unique entry
    score: i32,
};

const StepAction = union(enum) {
    continue_edit,
    accept: []u8,
    interrupt,
    eof,
    clear_screen,
    complete,
    run_shell_cmd: []const u8,
};

const PickerMode = enum {
    none,
    history,
    files,
    dirs,
};

pub const Editor = struct {
    alloc: std.mem.Allocator,
    buf: LineBuffer,
    owned_history: std.ArrayList([]u8) = .empty,
    history_ptr: ?*std.ArrayList([]u8) = null,
    kill_ring: std.ArrayList([]u8) = .empty,
    yank_idx: usize = 0,
    yank_start: usize = 0,
    yank_end: usize = 0,
    last_was_yank: bool = false,
    yank_arg_active: bool = false,
    yank_arg_hist_idx: usize = 0,
    yank_arg_start: usize = 0,
    yank_arg_end: usize = 0,
    undo_stack: std.ArrayList(UndoSnapshot) = .empty,
    hist_idx: usize = 0,
    draft: []u8 = &.{},
    picker_mode: PickerMode = .none,
    picker_items: std.ArrayList([]u8) = .empty,
    deleted_history_cmd: ?[]u8 = null,
    search_query: std.ArrayList(u8) = .empty,
    search_unique: std.ArrayList(usize) = .empty,
    search_results: std.ArrayList(SearchHit) = .empty,
    search_selected: usize = 0,
    search_scroll: usize = 0,
    search_sort_by_score: bool = true,
    search_saved_text: []u8 = &.{},
    search_saved_cursor: usize = 0,
    rendered_cursor_row: usize = 0,
    last_was_tab: bool = false,

    pub fn init(alloc: std.mem.Allocator) Editor {
        return .{
            .alloc = alloc,
            .buf = LineBuffer.init(alloc),
        };
    }

    /// Creates an Editor that shares `hist` directly (zero-copy single source of truth).
    /// Caller must ensure `hist` is allocated with `alloc` and outlives the Editor.
    pub fn initWithHistory(alloc: std.mem.Allocator, hist: *std.ArrayList([]u8)) Editor {
        return .{
            .alloc = alloc,
            .buf = LineBuffer.init(alloc),
            .history_ptr = hist,
        };
    }

    inline fn histMut(self: *Editor) *std.ArrayList([]u8) {
        return self.history_ptr orelse &self.owned_history;
    }

    inline fn histConst(self: *const Editor) *const std.ArrayList([]u8) {
        return self.history_ptr orelse &self.owned_history;
    }

    pub fn onExternalHistoryChanged(self: *Editor) void {
        self.hist_idx = self.histConst().items.len;
        self.yank_arg_active = false;
    }

    fn clearUndoStack(self: *Editor) void {
        for (self.undo_stack.items) |snap| {
            if (snap.text.len > 0) self.alloc.free(snap.text);
        }
        self.undo_stack.clearRetainingCapacity();
    }

    fn pushUndo(self: *Editor) void {
        if (self.undo_stack.items.len >= 200) {
            const oldest = self.undo_stack.orderedRemove(0);
            if (oldest.text.len > 0) self.alloc.free(oldest.text);
        }
        const t: []u8 = if (self.buf.text().len > 0)
            (self.alloc.dupe(u8, self.buf.text()) catch &.{})
        else
            &.{};
        self.undo_stack.append(self.alloc, .{ .text = t, .cursor = self.buf.cursor }) catch {};
    }

    fn doUndo(self: *Editor) void {
        if (self.undo_stack.items.len == 0) return;
        const snap = self.undo_stack.pop().?;
        self.buf.set(snap.text);
        self.buf.cursor = @min(snap.cursor, self.buf.text().len);
        if (snap.text.len > 0) self.alloc.free(snap.text);
        self.last_was_yank = false;
    }

    fn pushKill(self: *Editor, text: []u8) void {
        if (text.len == 0) return;
        if (self.kill_ring.items.len >= 32) {
            const oldest = self.kill_ring.orderedRemove(0);
            if (oldest.len > 0) self.alloc.free(oldest);
        }
        self.kill_ring.append(self.alloc, text) catch {
            self.alloc.free(text);
        };
    }

    fn doYank(self: *Editor) void {
        if (self.kill_ring.items.len == 0) return;
        self.pushUndo();
        const idx = self.kill_ring.items.len - 1;
        const start = self.buf.cursor;
        const entry = self.kill_ring.items[idx];
        self.buf.insert(entry);
        self.yank_idx = idx;
        self.yank_start = start;
        self.yank_end = self.buf.cursor;
        self.last_was_yank = true;
    }

    fn doYankPop(self: *Editor) void {
        if (!self.last_was_yank or self.kill_ring.items.len <= 1) return;
        self.pushUndo();
        const next_idx = if (self.yank_idx == 0) self.kill_ring.items.len - 1 else self.yank_idx - 1;
        const entry = self.kill_ring.items[next_idx];
        self.buf.replaceRange(self.yank_start, self.yank_end, entry);
        self.yank_idx = next_idx;
        self.yank_end = self.buf.cursor;
        self.last_was_yank = true;
    }

    // ---- History Policy & File Persistence ----

    pub const AddHistoryOutcome = struct {
        added: bool,
        mutated: bool,
        removed_before_appended: usize = 0,
    };

    pub fn addHistoryWithPolicy(self: *Editor, line: []const u8, histcontrol: []const u8, max_size: usize) AddHistoryOutcome {
        return self.addHistoryWithPolicyTracked(line, histcontrol, max_size, 0);
    }

    pub fn addHistoryWithPolicyTracked(
        self: *Editor,
        line: []const u8,
        histcontrol: []const u8,
        max_size: usize,
        appended_count: usize,
    ) AddHistoryOutcome {
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) return .{ .added = false, .mutated = false };
        const ignore_space = std.mem.indexOf(u8, histcontrol, "ignorespace") != null or
            std.mem.indexOf(u8, histcontrol, "ignoreboth") != null;
        const ignore_dups = std.mem.indexOf(u8, histcontrol, "ignoredups") != null or
            std.mem.indexOf(u8, histcontrol, "ignoreboth") != null;
        const erase_dups = std.mem.indexOf(u8, histcontrol, "erasedups") != null;

        const hist = self.histMut();
        if (ignore_space and line.len > 0 and line[0] == ' ') return .{ .added = false, .mutated = false };
        if (ignore_dups and hist.items.len > 0 and
            std.mem.eql(u8, hist.items[hist.items.len - 1], line))
        {
            return .{ .added = false, .mutated = false };
        }
        var mutated = false;
        var tracked_appended = @min(appended_count, hist.items.len);
        var removed_before: usize = 0;
        if (erase_dups) {
            var i: usize = 0;
            while (i < hist.items.len) {
                if (std.mem.eql(u8, hist.items[i], line)) {
                    const old = hist.orderedRemove(i);
                    if (old.len > 0) self.alloc.free(old);
                    if (i < tracked_appended) {
                        removed_before += 1;
                        tracked_appended -= 1;
                    }
                    mutated = true;
                } else {
                    i += 1;
                }
            }
        }
        const dup = self.alloc.dupe(u8, line) catch return .{
            .added = false,
            .mutated = mutated,
            .removed_before_appended = removed_before,
        };
        hist.append(self.alloc, dup) catch {
            self.alloc.free(dup);
            return .{
                .added = false,
                .mutated = mutated,
                .removed_before_appended = removed_before,
            };
        };
        if (max_size > 0 and hist.items.len > max_size) {
            const drop_n = hist.items.len - max_size;
            for (hist.items[0..drop_n]) |old| {
                if (old.len > 0) self.alloc.free(old);
            }
            const rem = hist.items.len - drop_n;
            std.mem.copyForwards([]u8, hist.items[0..rem], hist.items[drop_n..]);
            hist.shrinkRetainingCapacity(rem);
            const front_removed = @min(drop_n, tracked_appended);
            removed_before += front_removed;
            mutated = true;
        }
        return .{
            .added = true,
            .mutated = mutated,
            .removed_before_appended = removed_before,
        };
    }

    fn addHistory(self: *Editor, line: []const u8) void {
        _ = self.addHistoryWithPolicy(line, "ignoredups", 1000);
    }

    pub fn historyLen(self: *const Editor) usize {
        return self.histConst().items.len;
    }

    pub const HistoryLoadResult = struct {
        offset: usize,
        ino: u64,
    };

    /// Loads history lines from `path` in O(N) time under sidecar `flock(LOCK_SH)`.
    pub fn loadHistoryFile(self: *Editor, path: []const u8, max_size: usize) HistoryLoadResult {
        if (path.len == 0) return .{ .offset = 0, .ino = 0 };
        const res = sys.readFileFromOffsetLocked(self.alloc, path, 0, 0) orelse return .{ .offset = 0, .ino = 0 };
        defer if (res.data.len > 0) self.alloc.free(res.data);

        const hist = self.histMut();
        var it = std.mem.splitScalar(u8, res.data, '\n');
        while (it.next()) |raw_line| {
            const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
                raw_line[0 .. raw_line.len - 1]
            else
                raw_line;
            if (line.len > 0) {
                const dup = self.alloc.dupe(u8, line) catch continue;
                hist.append(self.alloc, dup) catch self.alloc.free(dup);
            }
        }
        if (max_size > 0 and hist.items.len > max_size) {
            const drop_n = hist.items.len - max_size;
            for (hist.items[0..drop_n]) |old| {
                if (old.len > 0) self.alloc.free(old);
            }
            const rem = hist.items.len - drop_n;
            std.mem.copyForwards([]u8, hist.items[0..rem], hist.items[drop_n..]);
            hist.shrinkRetainingCapacity(rem);
        }
        return .{ .offset = res.new_offset, .ino = res.file_ino };
    }

    pub fn takeDeletedHistoryCmd(self: *Editor) ?[]u8 {
        const d = self.deleted_history_cmd;
        self.deleted_history_cmd = null;
        return d;
    }

    fn freePickerItems(self: *Editor) void {
        for (self.picker_items.items) |it| {
            if (it.len > 0) self.alloc.free(it);
        }
        self.picker_items.clearRetainingCapacity();
    }

    fn closePicker(self: *Editor) void {
        self.picker_mode = .none;
        self.freePickerItems();
        self.search_unique.clearRetainingCapacity();
        self.search_results.clearRetainingCapacity();
    }

    fn setDraft(self: *Editor, s: []const u8) void {
        if (self.draft.len > 0) self.alloc.free(self.draft);
        self.draft = if (s.len > 0) (self.alloc.dupe(u8, s) catch &.{}) else &.{};
    }

    fn setSearchSavedText(self: *Editor, s: []const u8) void {
        if (self.search_saved_text.len > 0) self.alloc.free(self.search_saved_text);
        self.search_saved_text = if (s.len > 0) (self.alloc.dupe(u8, s) catch &.{}) else &.{};
    }

    fn historyPrev(self: *Editor) void {
        const hist = self.histConst();
        if (hist.items.len == 0 or self.hist_idx == 0) return;
        if (self.hist_idx == hist.items.len) {
            self.setDraft(self.buf.text());
        }
        self.hist_idx -= 1;
        self.buf.set(hist.items[self.hist_idx]);
    }

    fn historyNext(self: *Editor) void {
        const hist = self.histConst();
        if (self.hist_idx >= hist.items.len) return;
        self.hist_idx += 1;
        if (self.hist_idx == hist.items.len) {
            self.buf.set(self.draft);
        } else {
            self.buf.set(hist.items[self.hist_idx]);
        }
    }

    fn enterSearchMode(self: *Editor) void {
        self.freePickerItems();
        self.picker_mode = .history;
        self.setSearchSavedText(self.buf.text());
        self.search_saved_cursor = self.buf.cursor;
        // Inherit current command line as initial query (matches fzf --query "$READLINE_LINE")
        self.search_query.clearRetainingCapacity();
        if (self.buf.text().len > 0) {
            self.search_query.appendSlice(self.alloc, self.buf.text()) catch {};
        }
        self.search_sort_by_score = true;
        self.search_selected = 0;
        self.search_scroll = 0;
        self.buildUniqueHistory();
        self.refreshSearchResults();
    }

    fn enterFilePicker(self: *Editor) void {
        self.freePickerItems();
        self.picker_mode = .files;
        self.setSearchSavedText(self.buf.text());
        self.search_saved_cursor = self.buf.cursor;
        self.search_query.clearRetainingCapacity();
        self.search_sort_by_score = true;
        self.search_selected = 0;
        self.search_scroll = 0;
        collectWalkPaths(self.alloc, false, 5000, 8, &self.picker_items);
        self.refreshSearchResults();
    }

    fn enterDirPicker(self: *Editor) void {
        self.freePickerItems();
        self.picker_mode = .dirs;
        self.setSearchSavedText(self.buf.text());
        self.search_saved_cursor = self.buf.cursor;
        self.search_query.clearRetainingCapacity();
        self.search_sort_by_score = true;
        self.search_selected = 0;
        self.search_scroll = 0;
        collectWalkPaths(self.alloc, true, 5000, 8, &self.picker_items);
        self.refreshSearchResults();
    }

    fn buildUniqueHistory(self: *Editor) void {
        self.search_unique.clearRetainingCapacity();
        const hist = self.histConst();
        if (hist.items.len == 0) return;
        var seen = std.StringHashMap(void).init(self.alloc);
        defer seen.deinit();
        var i = hist.items.len;
        while (i > 0) {
            i -= 1;
            const entry = hist.items[i];
            if (entry.len == 0) continue;
            const gop = seen.getOrPut(entry) catch continue;
            if (!gop.found_existing) {
                self.search_unique.append(self.alloc, i) catch break;
            }
        }
    }

    fn pickerItemAt(self: *const Editor, idx: usize) []const u8 {
        return switch (self.picker_mode) {
            .history => self.histConst().items[idx],
            .files, .dirs => self.picker_items.items[idx],
            .none => "",
        };
    }

    fn pickerTotalCount(self: *const Editor) usize {
        return switch (self.picker_mode) {
            .history => self.search_unique.items.len,
            .files, .dirs => self.picker_items.items.len,
            .none => 0,
        };
    }

    fn refreshSearchResults(self: *Editor) void {
        self.search_results.clearRetainingCapacity();
        const query = std.mem.trim(u8, self.search_query.items, " \t");
        const has_query = query.len > 0;
        const hist = self.histConst();
        switch (self.picker_mode) {
            .history => {
                for (self.search_unique.items, 0..) |hidx, rank| {
                    const cmd = hist.items[hidx];
                    if (!has_query) {
                        self.search_results.append(self.alloc, .{ .hist_idx = hidx, .rank = rank, .score = 0 }) catch break;
                    } else if (matchFzfQuery(cmd, query)) |sc| {
                        self.search_results.append(self.alloc, .{ .hist_idx = hidx, .rank = rank, .score = sc }) catch break;
                    }
                }
            },
            .files, .dirs => {
                for (self.picker_items.items, 0..) |path, rank| {
                    if (!has_query) {
                        self.search_results.append(self.alloc, .{ .hist_idx = rank, .rank = rank, .score = 0 }) catch break;
                    } else if (matchFzfQuery(path, query)) |sc| {
                        self.search_results.append(self.alloc, .{ .hist_idx = rank, .rank = rank, .score = sc }) catch break;
                    }
                }
            },
            .none => return,
        }
        if (has_query and self.search_sort_by_score and self.search_results.items.len > 1) {
            std.mem.sort(SearchHit, self.search_results.items, {}, struct {
                fn lt(_: void, a: SearchHit, b: SearchHit) bool {
                    if (a.score != b.score) return a.score > b.score;
                    return a.rank < b.rank; // --scheme=history: newer wins ties
                }
            }.lt);
        }
        self.search_selected = 0;
        self.search_scroll = 0;
    }

    fn selectedSearchCommand(self: *const Editor) ?[]const u8 {
        if (self.search_results.items.len == 0) return null;
        const idx = @min(self.search_selected, self.search_results.items.len - 1);
        return self.pickerItemAt(self.search_results.items[idx].hist_idx);
    }

    fn doYankLastArg(self: *Editor) void {
        const hist = self.histConst();
        if (hist.items.len == 0) return;
        if (self.yank_arg_active) {
            if (self.yank_arg_hist_idx == 0) return;
            self.yank_arg_hist_idx -= 1;
            const arg = lastWordOfLine(hist.items[self.yank_arg_hist_idx]);
            self.buf.replaceRange(self.yank_arg_start, self.yank_arg_end, arg);
            self.yank_arg_end = self.yank_arg_start + arg.len;
            return;
        }
        self.pushUndo();
        const hidx = hist.items.len - 1;
        const arg = lastWordOfLine(hist.items[hidx]);
        const start = self.buf.cursor;
        self.buf.insert(arg);
        self.yank_arg_active = true;
        self.yank_arg_hist_idx = hidx;
        self.yank_arg_start = start;
        self.yank_arg_end = start + arg.len;
    }

    fn runNamedAction(self: *Editor, action: []const u8) StepAction {
        if (action.len >= 2 and action[0] == '"' and action[action.len - 1] == '"') {
            self.pushUndo();
            self.buf.insert(action[1 .. action.len - 1]);
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "beginning-of-line")) {
            self.buf.moveHome();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "end-of-line")) {
            self.buf.moveEnd();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "backward-char")) {
            self.buf.moveLeft();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "forward-char")) {
            self.buf.moveRight();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "backward-word")) {
            self.buf.moveWordLeft();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "forward-word")) {
            self.buf.moveWordRight();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "previous-history")) {
            self.historyPrev();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "next-history")) {
            self.historyNext();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "kill-line")) {
            self.pushUndo();
            self.pushKill(self.buf.killToEnd(self.alloc));
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "unix-line-discard")) {
            self.pushUndo();
            self.pushKill(self.buf.killToStart(self.alloc));
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "unix-word-rubout")) {
            self.pushUndo();
            self.pushKill(self.buf.killPrevWord(self.alloc));
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "yank")) {
            self.doYank();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "yank-pop")) {
            self.doYankPop();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "yank-last-arg")) {
            self.doYankLastArg();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "undo")) {
            self.doUndo();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "transpose-chars")) {
            self.pushUndo();
            self.buf.transposeChars();
            return .continue_edit;
        }
        if (std.mem.eql(u8, action, "clear-screen")) return .clear_screen;
        if (std.mem.eql(u8, action, "complete")) return .complete;
        if (std.mem.eql(u8, action, "reverse-search-history")) {
            self.enterSearchMode();
            return .continue_edit;
        }
        return .continue_edit;
    }

    fn handleSearchKey(
        self: *Editor,
        key: Key,
        _: *const std.StringHashMap([]u8),
        _: *const std.StringHashMap([]u8),
    ) StepAction {
        switch (key) {
            .resize => return .continue_edit,
            // fzf --reverse: top = newest/best, Down/Ctrl-N/Ctrl-J moves down, Up/Ctrl-P/Ctrl-K moves up
            .down, .ctrl_n, .ctrl_j => {
                if (self.search_results.items.len > 0 and self.search_selected + 1 < self.search_results.items.len) {
                    self.search_selected += 1;
                }
                return .continue_edit;
            },
            .up, .ctrl_p, .ctrl_k => {
                if (self.search_selected > 0) {
                    self.search_selected -= 1;
                }
                return .continue_edit;
            },
            // fzf key-bindings.bash: --bind=ctrl-r:toggle-sort (history picker only)
            .ctrl_r => {
                if (self.picker_mode == .history) {
                    self.search_sort_by_score = !self.search_sort_by_score;
                    self.refreshSearchResults();
                }
                return .continue_edit;
            },
            // Delete selected history entry with Shift-Delete (matching fzf key-bindings.bash)
            .shift_delete => {
                if (self.picker_mode == .history and self.search_results.items.len > 0) {
                    const prev_sel = @min(self.search_selected, self.search_results.items.len - 1);
                    const hidx = self.search_results.items[prev_sel].hist_idx;
                    const hist = self.histMut();
                    if (hidx < hist.items.len) {
                        const target = self.alloc.dupe(u8, hist.items[hidx]) catch return .continue_edit;
                        var keep_target = false;
                        defer if (!keep_target) self.alloc.free(target);

                        // Remove all identical duplicates of the deleted entry from history
                        var hi: usize = 0;
                        while (hi < hist.items.len) {
                            if (std.mem.eql(u8, hist.items[hi], target)) {
                                const removed = hist.orderedRemove(hi);
                                if (removed.len > 0) self.alloc.free(removed);
                            } else {
                                hi += 1;
                            }
                        }
                        self.hist_idx = hist.items.len;
                        if (self.deleted_history_cmd) |old| self.alloc.free(old);
                        self.deleted_history_cmd = target;
                        keep_target = true;
                        self.buildUniqueHistory();
                        self.refreshSearchResults();
                        if (self.search_results.items.len > 0) {
                            self.search_selected = @min(prev_sel, self.search_results.items.len - 1);
                        } else {
                            self.search_selected = 0;
                        }
                    }
                }
                return .continue_edit;
            },
            .backspace => {
                if (self.search_query.items.len > 0) {
                    const p = prevCharPos(self.search_query.items, self.search_query.items.len);
                    self.search_query.shrinkRetainingCapacity(p);
                    self.refreshSearchResults();
                }
                return .continue_edit;
            },
            .ctrl_w => {
                if (self.search_query.items.len > 0) {
                    var p = self.search_query.items.len;
                    while (p > 0 and (self.search_query.items[p - 1] == ' ' or self.search_query.items[p - 1] == '\t')) : (p -= 1) {}
                    while (p > 0 and self.search_query.items[p - 1] != ' ' and self.search_query.items[p - 1] != '\t') : (p -= 1) {}
                    self.search_query.shrinkRetainingCapacity(p);
                    self.refreshSearchResults();
                }
                return .continue_edit;
            },
            .ctrl_u => {
                if (self.search_query.items.len > 0) {
                    self.search_query.clearRetainingCapacity();
                    self.refreshSearchResults();
                }
                return .continue_edit;
            },
            .char => |ch| {
                self.search_query.appendSlice(self.alloc, ch.asSlice()) catch {};
                self.refreshSearchResults();
                return .continue_edit;
            },
            // Enter / Tab applies the selection according to picker mode:
            //   history: paste selected command onto command line (does not auto-execute)
            //   files:   insert shell-escaped path at cursor
            //   dirs:    Enter accepts `cd -- <dir>` immediately; Tab pastes it for editing
            .enter, .tab => {
                const mode = self.picker_mode;
                const chosen_opt: ?[]u8 = if (self.selectedSearchCommand()) |c|
                    (self.alloc.dupe(u8, c) catch null)
                else
                    null;
                defer if (chosen_opt) |co| self.alloc.free(co);
                self.closePicker();

                const chosen = chosen_opt orelse {
                    self.buf.set(self.search_saved_text);
                    self.buf.cursor = @min(self.search_saved_cursor, self.buf.text().len);
                    return .continue_edit;
                };

                switch (mode) {
                    .history => {
                        self.pushUndo();
                        self.buf.set(chosen);
                        return .continue_edit;
                    },
                    .files => {
                        self.buf.set(self.search_saved_text);
                        self.buf.cursor = @min(self.search_saved_cursor, self.buf.text().len);
                        self.pushUndo();
                        const has_nl = std.mem.indexOfAny(u8, chosen, "\r\n") != null;
                        const with_prefix: []u8 = if (chosen.len > 0 and chosen[0] == '-')
                            (std.fmt.allocPrint(self.alloc, "./{s}", .{chosen}) catch return .continue_edit)
                        else
                            (self.alloc.dupe(u8, chosen) catch return .continue_edit);
                        defer self.alloc.free(with_prefix);
                        const escaped: []u8 = if (has_nl)
                            quotePosixSingle(self.alloc, with_prefix)
                        else
                            escapeShellPath(self.alloc, with_prefix);
                        defer if (escaped.len > 0) self.alloc.free(escaped);
                        self.buf.insert(escaped);
                        if (self.buf.cursor == self.buf.text().len) {
                            self.buf.insert(" ");
                        }
                        return .continue_edit;
                    },
                    .dirs => {
                        var all_safe = chosen.len > 0;
                        for (chosen) |b| {
                            const ok = (b >= 'A' and b <= 'Z') or
                                (b >= 'a' and b <= 'z') or
                                (b >= '0' and b <= '9') or
                                b == '_' or b == '.' or b == '/' or b == '@' or b == '-';
                            if (!ok) {
                                all_safe = false;
                                break;
                            }
                        }
                        const quoted = if (all_safe)
                            (self.alloc.dupe(u8, chosen) catch return .continue_edit)
                        else
                            quotePosixSingle(self.alloc, chosen);
                        defer if (quoted.len > 0) self.alloc.free(quoted);
                        const cmd = std.fmt.allocPrint(self.alloc, "cd -- {s}", .{quoted}) catch return .continue_edit;
                        if (key == .enter) {
                            self.buf.set(cmd);
                            return .{ .accept = cmd };
                        }
                        defer self.alloc.free(cmd);
                        self.pushUndo();
                        self.buf.set(cmd);
                        return .continue_edit;
                    },
                    .none => return .continue_edit,
                }
            },
            // Cancel: Esc / Ctrl-C / Ctrl-G restores original command line
            .esc, .ctrl_c, .ctrl_g => {
                self.closePicker();
                self.buf.set(self.search_saved_text);
                self.buf.cursor = @min(self.search_saved_cursor, self.buf.text().len);
                return .continue_edit;
            },
            else => return .continue_edit,
        }
    }

    fn handleNormalKey(
        self: *Editor,
        key: Key,
        bindings: *const std.StringHashMap([]u8),
        shell_bindings: *const std.StringHashMap([]u8),
    ) StepAction {
        if (key != .tab) self.last_was_tab = false;
        if (key != .alt_y and key != .ctrl_y and key != .resize) self.last_was_yank = false;
        if (key != .alt_dot and key != .resize) self.yank_arg_active = false;

        // Check `bind -x` shell-command bindings first
        if (shell_bindings.count() > 0) {
            if (keyCanonicalName(key)) |kname| {
                if (shell_bindings.get(kname)) |cmd_v| {
                    return .{ .run_shell_cmd = cmd_v };
                }
            }
        }
        // Check user `bind` keymap
        if (bindings.count() > 0) {
            if (keyCanonicalName(key)) |kname| {
                if (bindings.get(kname)) |action_v| {
                    return self.runNamedAction(action_v);
                }
            }
        }

        switch (key) {
            .resize => return .continue_edit,
            .char => |ch| {
                self.pushUndo();
                self.buf.insert(ch.asSlice());
                return .continue_edit;
            },
            .enter, .ctrl_j => {
                const line: []u8 = if (self.buf.text().len > 0)
                    (self.alloc.dupe(u8, self.buf.text()) catch &.{})
                else
                    &.{};
                return .{ .accept = line };
            },
            .backspace => {
                if (self.buf.cursor > 0) {
                    self.pushUndo();
                    _ = self.buf.backspace();
                }
                return .continue_edit;
            },
            .delete => {
                if (self.buf.cursor < self.buf.text().len) {
                    self.pushUndo();
                    _ = self.buf.deleteChar();
                }
                return .continue_edit;
            },
            .tab => return .complete,
            .left, .ctrl_b => {
                self.buf.moveLeft();
                return .continue_edit;
            },
            .right, .ctrl_f => {
                self.buf.moveRight();
                return .continue_edit;
            },
            .home, .ctrl_a => {
                self.buf.moveHome();
                return .continue_edit;
            },
            .end, .ctrl_e => {
                self.buf.moveEnd();
                return .continue_edit;
            },
            .word_left => {
                self.buf.moveWordLeft();
                return .continue_edit;
            },
            .word_right => {
                self.buf.moveWordRight();
                return .continue_edit;
            },
            .up, .ctrl_p => {
                self.historyPrev();
                return .continue_edit;
            },
            .down, .ctrl_n => {
                self.historyNext();
                return .continue_edit;
            },
            .ctrl_d => {
                if (self.buf.text().len == 0) return .eof;
                self.pushUndo();
                _ = self.buf.deleteChar();
                return .continue_edit;
            },
            .ctrl_c => {
                self.buf.clear();
                return .interrupt;
            },
            .ctrl_k => {
                if (self.buf.cursor < self.buf.text().len) {
                    self.pushUndo();
                    self.pushKill(self.buf.killToEnd(self.alloc));
                }
                return .continue_edit;
            },
            .ctrl_u => {
                if (self.buf.cursor > 0) {
                    self.pushUndo();
                    self.pushKill(self.buf.killToStart(self.alloc));
                }
                return .continue_edit;
            },
            .ctrl_w => {
                if (self.buf.cursor > 0) {
                    self.pushUndo();
                    self.pushKill(self.buf.killPrevWord(self.alloc));
                }
                return .continue_edit;
            },
            .ctrl_y => {
                self.doYank();
                return .continue_edit;
            },
            .alt_y => {
                self.doYankPop();
                return .continue_edit;
            },
            .alt_dot => {
                self.doYankLastArg();
                return .continue_edit;
            },
            .ctrl_underscore => {
                self.doUndo();
                return .continue_edit;
            },
            .shift_delete => return .continue_edit,
            .ctrl_t => {
                self.enterFilePicker();
                return .continue_edit;
            },
            .alt_c => {
                self.enterDirPicker();
                return .continue_edit;
            },
            .ctrl_l => return .clear_screen,
            .ctrl_r, .ctrl_s => {
                self.enterSearchMode();
                return .continue_edit;
            },
            .eof => return .eof,
            .ctrl_g, .esc, .unknown => return .continue_edit,
        }
    }

    fn handleKey(
        self: *Editor,
        key: Key,
        bindings: *const std.StringHashMap([]u8),
        shell_bindings: *const std.StringHashMap([]u8),
    ) StepAction {
        if (self.picker_mode != .none) {
            return self.handleSearchKey(key, bindings, shell_bindings);
        }
        return self.handleNormalKey(key, bindings, shell_bindings);
    }

    fn applyCompletion(self: *Editor, st: *state_mod.ShellState) bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        const ws = findWordStart(self.buf.text(), self.buf.cursor);
        const word = self.buf.text()[ws..self.buf.cursor];
        const comp = collectCompletions(aa, self.buf.text(), self.buf.cursor, word, st);
        const cands = comp.cands;
        const nospace = comp.nospace;
        if (cands.len == 0) return false;

        if (cands.len == 1) {
            self.pushUndo();
            const c0 = cands[0];
            if (!nospace and !std.mem.endsWith(u8, c0, "/") and !std.mem.endsWith(u8, c0, " ") and !std.mem.endsWith(u8, c0, "=")) {
                const repl = std.fmt.allocPrint(aa, "{s} ", .{c0}) catch c0;
                self.buf.replaceRange(ws, self.buf.cursor, repl);
            } else {
                self.buf.replaceRange(ws, self.buf.cursor, c0);
            }
            self.last_was_tab = false;
            return false;
        }

        const lcp = longestCommonPrefix(aa, cands, caseModeOf(st));
        if (lcp.len > word.len or (st.rl_completion_ignore_case and lcp.len == word.len and !std.mem.eql(u8, lcp, word) and !self.last_was_tab)) {
            self.pushUndo();
            self.buf.replaceRange(ws, self.buf.cursor, lcp);
            self.last_was_tab = true;
            return false;
        }

        const cols_i = sys.bbshell_tty_cols();
        const cols: usize = if (cols_i > 0) @intCast(cols_i) else 80;
        var max_w: usize = 1;
        for (cands) |c| {
            const cw = displayWidth(c);
            if (cw > max_w) max_w = cw;
        }
        const col_w = max_w + 2;
        const per_row = if (cols > col_w) cols / col_w else 1;
        sys.writeStdout("\n");
        for (cands, 0..) |c, idx| {
            sys.writeStdout(c);
            const ci = idx + 1;
            if (ci % per_row == 0 or ci == cands.len) {
                sys.writeStdout("\n");
            } else {
                const cw = displayWidth(c);
                const pad = if (col_w > cw) col_w - cw else 1;
                var k: usize = 0;
                while (k < pad) : (k += 1) {
                    sys.writeStdout(" ");
                }
            }
        }
        self.rendered_cursor_row = 0;
        self.last_was_tab = true;
        return true;
    }

    fn persistHistoryDelete(self: *Editor, st: *state_mod.ShellState, deleted_cmd: []const u8) void {
        if (self.history_ptr != &st.history) {
            for (st.history.items) |old| {
                if (old.len > 0) st.alloc.free(old);
            }
            st.history.clearRetainingCapacity();
            for (self.histConst().items) |h| {
                const dup: []u8 = if (h.len > 0) (st.alloc.dupe(u8, h) catch continue) else &.{};
                st.history.append(st.alloc, dup) catch {
                    if (dup.len > 0) st.alloc.free(dup);
                };
            }
        }
        st.history_appended_count = @min(st.history_appended_count, st.history.items.len);
        // Multiline entries are never stored in HISTFILE; avoid unnecessary full atomic rewrite.
        if (std.mem.indexOfScalar(u8, deleted_cmd, '\n') != null) return;

        const hf: []u8 = if (st.getVarAlloc(self.alloc, "HISTFILE")) |h|
            h
        else if (st.getVarAlloc(self.alloc, "HOME")) |home| blk: {
            defer self.alloc.free(home);
            break :blk std.fmt.allocPrint(self.alloc, "{s}/.bbshell_history", .{home}) catch &.{};
        } else &.{};
        defer if (hf.len > 0) self.alloc.free(hf);
        if (hf.len > 0) {
            if (sys.filterDeleteHistoryFileLocked(self.alloc, hf, deleted_cmd)) |res| {
                // Keep preserved concurrent writes visible on next `history -n` by forcing a full replace.
                st.history_file_offset = 0;
                st.history_file_ino = res.file_ino;
                st.history_skip_ranges.clearRetainingCapacity();
                st.history_needs_replace = true;
                st.history_appended_count = st.history.items.len;
            }
        }
    }

    /// Reads one line interactively using the built-in Readline editor.
    pub fn readline(self: *Editor, prompt: []const u8, st: *state_mod.ShellState) ReadOutcome {
        if (sys.bbshell_tty_raw_enter() != 0) {
            return readLineCooked(self.alloc, prompt);
        }
        defer sys.bbshell_tty_raw_leave();

        self.buf.clear();
        self.clearUndoStack();
        self.hist_idx = self.histConst().items.len;
        self.setDraft("");
        self.closePicker();
        if (self.deleted_history_cmd) |d| {
            self.alloc.free(d);
            self.deleted_history_cmd = null;
        }
        self.search_query.clearRetainingCapacity();
        self.rendered_cursor_row = 0;
        self.last_was_yank = false;
        self.last_was_tab = false;

        renderLine(prompt, self);
        while (true) {
            const key = readTtyKey();
            const act = self.handleKey(key, &st.key_bindings, &st.shell_bindings);
            if (self.takeDeletedHistoryCmd()) |del_cmd| {
                defer self.alloc.free(del_cmd);
                self.persistHistoryDelete(st, del_cmd);
            }
            switch (act) {
                .continue_edit => renderLine(prompt, self),
                .clear_screen => {
                    sys.writeStdout("\x1b[2J\x1b[H");
                    self.rendered_cursor_row = 0;
                    renderLine(prompt, self);
                },
                .complete => {
                    _ = self.applyCompletion(st);
                    renderLine(prompt, self);
                },
                .run_shell_cmd => |cmd_ref| {
                    const cmd_str = self.alloc.dupe(u8, cmd_ref) catch continue;
                    defer self.alloc.free(cmd_str);

                    // Clear current prompt line and temporarily restore cooked TTY for interactive widgets (e.g. fzf)
                    var clr: std.ArrayList(u8) = .empty;
                    defer clr.deinit(self.alloc);
                    if (self.rendered_cursor_row > 0) {
                        var nbuf: [32]u8 = undefined;
                        const ns = std.fmt.bufPrint(&nbuf, "\x1b[{d}A", .{self.rendered_cursor_row}) catch "";
                        clr.appendSlice(self.alloc, ns) catch {};
                    }
                    clr.appendSlice(self.alloc, "\r\x1b[J") catch {};
                    _ = sys.writeFd(1, clr.items);
                    sys.bbshell_tty_raw_leave();

                    const saved_status = st.last_status;
                    var pt_buf: [32]u8 = undefined;
                    const pt_str = std.fmt.bufPrint(&pt_buf, "{d}", .{self.buf.cursor}) catch "0";
                    st.setVar("READLINE_LINE", self.buf.text());
                    st.setVar("READLINE_POINT", pt_str);

                    _ = exec.evalStr(st, cmd_str);

                    const new_line_opt = st.getVarAlloc(self.alloc, "READLINE_LINE");
                    defer if (new_line_opt) |nl| self.alloc.free(nl);
                    const new_pt_opt = st.getVarAlloc(self.alloc, "READLINE_POINT");
                    defer if (new_pt_opt) |np| self.alloc.free(np);
                    st.unsetVar("READLINE_LINE");
                    st.unsetVar("READLINE_POINT");
                    st.last_status = saved_status;

                    if (st.history_dirty) {
                        self.onExternalHistoryChanged();
                        st.history_dirty = false;
                    }
                    if (new_line_opt) |new_line| {
                        if (!std.mem.eql(u8, new_line, self.buf.text())) {
                            self.pushUndo();
                            self.buf.set(new_line);
                        }
                    }
                    const new_pt_raw: []const u8 = new_pt_opt orelse "";
                    const pt = if (new_pt_raw.len > 0)
                        parseReadlinePoint(new_pt_raw, self.buf.text().len)
                    else
                        self.buf.text().len;
                    self.buf.cursor = floorCharBoundary(self.buf.text(), pt);

                    if (st.should_exit) {
                        return .eof;
                    }
                    _ = sys.bbshell_tty_raw_enter();
                    self.rendered_cursor_row = 0;
                    renderLine(prompt, self);
                },
                .accept => |line| {
                    self.buf.moveEnd();
                    renderLine(prompt, self);
                    sys.writeStdout("\n");
                    return .{ .line = line };
                },
                .interrupt => {
                    self.buf.moveEnd();
                    renderLine(prompt, self);
                    sys.writeStdout("^C\n");
                    return .interrupted;
                },
                .eof => {
                    sys.writeStdout("\n");
                    return .eof;
                },
            }
        }
    }
};

// ---- Free History File Helpers ----

inline fn fileHelperAlloc() std.mem.Allocator {
    return if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
}

pub fn appendHistoryLineFile(path: []const u8, line: []const u8) ?sys.AppendLockedResult {
    if (path.len == 0 or line.len == 0) return null;
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return null;

    var stack_buf: [4096]u8 = undefined;
    if (line.len + 1 <= stack_buf.len) {
        @memcpy(stack_buf[0..line.len], line);
        stack_buf[line.len] = '\n';
        return sys.appendFileLocked(path, stack_buf[0 .. line.len + 1]);
    }
    const alloc = fileHelperAlloc();
    const payload = alloc.alloc(u8, line.len + 1) catch return null;
    defer alloc.free(payload);
    @memcpy(payload[0..line.len], line);
    payload[line.len] = '\n';
    return sys.appendFileLocked(path, payload);
}

pub fn appendHistorySliceFile(path: []const u8, entries: []const []const u8, from_idx: usize) ?sys.AppendLockedResult {
    if (path.len == 0) return null;
    if (from_idx >= entries.len) return .{ .written = 0, .pre_size = 0, .post_size = 0, .file_ino = 0 };

    const alloc = fileHelperAlloc();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var i = from_idx;
    while (i < entries.len) : (i += 1) {
        if (std.mem.indexOfScalar(u8, entries[i], '\n') == null) {
            out.appendSlice(alloc, entries[i]) catch {};
            out.append(alloc, '\n') catch {};
        }
    }
    if (out.items.len == 0) return .{ .written = 0, .pre_size = 0, .post_size = 0, .file_ino = 0 };
    return sys.appendFileLocked(path, out.items);
}

pub fn writeHistoryFile(path: []const u8, entries: []const []const u8) ?sys.WriteAtomicResult {
    if (path.len == 0) return null;
    const alloc = fileHelperAlloc();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    for (entries) |e| {
        if (std.mem.indexOfScalar(u8, e, '\n') == null) {
            out.appendSlice(alloc, e) catch {};
            out.append(alloc, '\n') catch {};
        }
    }
    return sys.writeFileAtomic(path, out.items);
}

fn lastWordOfLine(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return "";
    var i = trimmed.len;
    while (i > 0) {
        const c = trimmed[i - 1];
        if (c == ' ' or c == '\t') break;
        i -= 1;
    }
    return trimmed[i..];
}

fn keyCanonicalName(key: Key) ?[]const u8 {
    return switch (key) {
        .ctrl_a => "\\C-a",
        .ctrl_b => "\\C-b",
        .ctrl_c => "\\C-c",
        .ctrl_d => "\\C-d",
        .ctrl_e => "\\C-e",
        .ctrl_f => "\\C-f",
        .ctrl_g => "\\C-g",
        .ctrl_k => "\\C-k",
        .ctrl_l => "\\C-l",
        .ctrl_n => "\\C-n",
        .ctrl_p => "\\C-p",
        .ctrl_r => "\\C-r",
        .ctrl_s => "\\C-s",
        .ctrl_t => "\\C-t",
        .ctrl_u => "\\C-u",
        .ctrl_w => "\\C-w",
        .ctrl_y => "\\C-y",
        .ctrl_underscore => "\\C-_",
        .alt_c => "\\ec",
        .alt_y => "\\ey",
        .alt_dot => "\\e.",
        .word_left => "\\eb",
        .word_right => "\\ef",
        else => null,
    };
}

// ---- Tab Completion (Programmable + $VAR + Shell-Escaped Paths + Commands) ----

fn needsShellEscape(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r' or
        b == '\'' or b == '"' or b == '\\' or
        b == '(' or b == ')' or b == '{' or b == '}' or
        b == '&' or b == ';' or b == '|' or
        b == '<' or b == '>' or b == '$' or b == '*' or b == '?' or
        b == '[' or b == ']' or b == '#' or b == '`' or b == '~' or b == '!';
}

/// Safely quotes an arbitrary string as a single POSIX single-quoted token.
/// Fails closed (returns empty slice) on OOM instead of returning an unclosed quote.
pub fn quotePosixSingle(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    out.append(alloc, '\'') catch return &.{};
    for (s) |c| {
        if (c == '\'') {
            out.appendSlice(alloc, "'\\''") catch return &.{};
        } else {
            out.append(alloc, c) catch return &.{};
        }
    }
    out.append(alloc, '\'') catch return &.{};
    return out.toOwnedSlice(alloc) catch &.{};
}

/// Escapes shell metacharacters (including spaces) in an unquoted completion candidate.
pub fn escapeShellPath(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (needsShellEscape(c)) {
            out.append(alloc, '\\') catch {};
        }
        out.append(alloc, c) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

/// Unescapes backslash-escaped characters in a typed path prefix before filesystem matching.
pub fn unescapeShellPath(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            out.append(alloc, s[i + 1]) catch {};
            i += 2;
        } else {
            out.append(alloc, c) catch {};
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

const CaseMode = enum {
    exact,
    ignore_case,
    map_case,
};

fn caseModeOf(st: *const state_mod.ShellState) CaseMode {
    if (!st.rl_completion_ignore_case) return .exact;
    if (st.rl_completion_map_case) return .map_case;
    return .ignore_case;
}

inline fn foldCompByte(b: u8, mode: CaseMode) u8 {
    return switch (mode) {
        .exact => b,
        .ignore_case => if (b >= 'A' and b <= 'Z') b + 32 else b,
        .map_case => if (b >= 'A' and b <= 'Z') b + 32 else if (b == '-') '_' else b,
    };
}

fn startsWithMode(s: []const u8, prefix: []const u8, mode: CaseMode) bool {
    if (mode == .exact) return std.mem.startsWith(u8, s, prefix);
    if (prefix.len > s.len) return false;
    for (prefix, 0..) |pb, i| {
        if (foldCompByte(s[i], mode) != foldCompByte(pb, mode)) return false;
    }
    return true;
}

fn longestCommonPrefix(alloc: std.mem.Allocator, items: []const []const u8, mode: CaseMode) []u8 {
    if (items.len == 0) return &.{};
    var lcp: []const u8 = items[0];
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const other = items[i];
        const lim = @min(lcp.len, other.len);
        var k: usize = 0;
        if (mode == .exact) {
            while (k < lim and lcp[k] == other[k]) : (k += 1) {}
        } else {
            while (k < lim and foldCompByte(lcp[k], mode) == foldCompByte(other[k], mode)) : (k += 1) {}
        }
        const safe = floorCharBoundary(lcp, k);
        lcp = lcp[0..safe];
        if (lcp.len == 0) break;
    }
    return if (lcp.len > 0) (alloc.dupe(u8, lcp) catch &.{}) else &.{};
}

const BUILTIN_NAMES = [_][]const u8{
    "alias",    "bg",      "bind",      "break",
    "builtin",  "cd",      "command",   "compgen",
    "complete", "compopt", "continue",  "declare",
    "dirs",     "echo",    "eval",      "exec",
    "exit",     "export",  "false",     "fc",
    "fg",       "getopts", "hash",      "history",
    "jobs",     "kill",    "let",       "local",
    "mapfile",  "popd",    "printf",    "pushd",
    "pwd",      "read",    "readarray", "readonly",
    "return",   "set",     "shift",     "shopt",
    "source",   "test",    "trap",      "true",
    "type",     "typeset", "umask",     "unalias",
    "unset",    "wait",
};

pub fn builtinNames() []const []const u8 {
    return &BUILTIN_NAMES;
}

/// Finds the start of the current word, treating `\ ` (escaped space) as part of the word.
fn findWordStart(text: []const u8, cursor: usize) usize {
    var i = @min(cursor, text.len);
    while (i > 0) {
        const b = text[i - 1];
        const is_sep = b == ' ' or b == '\t' or b == '|' or b == ';' or
            b == '&' or b == '(' or b == '<' or b == '>';
        if (is_sep) {
            if (i >= 2 and text[i - 2] == '\\') {
                i -= 2;
                continue;
            }
            break;
        }
        i -= 1;
    }
    return i;
}

fn sortStrings(slice: [][]u8) void {
    std.mem.sort([]u8, slice, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}

fn collectVarCompletions(alloc: std.mem.Allocator, word: []const u8, st: *const state_mod.ShellState) [][]u8 {
    const braced = std.mem.startsWith(u8, word, "${");
    const prefix = if (braced) word[2..] else word[1..];
    var seen = std.StringHashMap(void).init(alloc);
    var out: std.ArrayList([]u8) = .empty;

    const specials = [_][]const u8{
        "BASH_REMATCH", "BASH_SOURCE", "BASH_VERSION",
        "FUNCNAME",     "HISTCONTROL", "HISTFILE",
        "HISTSIZE",     "HOME",        "IFS",
        "LINENO",       "OLDPWD",      "OPTIND",
        "PATH",         "PIPESTATUS",  "PS1",
        "PS2",          "PWD",         "RANDOM",
        "SECONDS",
    };

    const mode = caseModeOf(st);
    var it = st.vars.keyIterator();
    while (it.next()) |kp| {
        const k = kp.*;
        if (startsWithMode(k, prefix, mode) and !seen.contains(k)) {
            seen.put(k, {}) catch {};
            const cand = if (braced)
                (std.fmt.allocPrint(alloc, "${{{s}}}", .{k}) catch continue)
            else
                (std.fmt.allocPrint(alloc, "${s}", .{k}) catch continue);
            out.append(alloc, cand) catch {};
        }
    }
    for (specials) |sp| {
        if (startsWithMode(sp, prefix, mode) and !seen.contains(sp)) {
            seen.put(sp, {}) catch {};
            const cand = if (braced)
                (std.fmt.allocPrint(alloc, "${{{s}}}", .{sp}) catch continue)
            else
                (std.fmt.allocPrint(alloc, "${s}", .{sp}) catch continue);
            out.append(alloc, cand) catch {};
        }
    }
    const slice = out.toOwnedSlice(alloc) catch return &.{};
    sortStrings(slice);
    return slice;
}

/// Splits the active command segment of `line` (up to `cursor`) into `(COMP_WORDS, COMP_CWORD)`.
fn tokenizeCompWords(alloc: std.mem.Allocator, line: []const u8, cursor: usize) struct { words: [][]u8, cword: usize } {
    const lim = @min(cursor, line.len);
    var seg_start: usize = 0;
    var k: usize = 0;
    var in_sq = false;
    var in_dq = false;
    while (k < lim) {
        const c = line[k];
        if (in_sq) {
            if (c == '\'') in_sq = false;
        } else if (in_dq) {
            if (c == '\\' and k + 1 < lim) {
                k += 2;
                continue;
            }
            if (c == '"') in_dq = false;
        } else {
            if (c == '\\' and k + 1 < lim) {
                k += 2;
                continue;
            }
            if (c == '\'') in_sq = true else if (c == '"') in_dq = true else if (c == ';' or c == '|' or c == '&') {
                seg_start = k + 1;
            }
        }
        k += 1;
    }

    var words: std.ArrayList([]u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var has_word = false;
    var i = seg_start;
    in_sq = false;
    in_dq = false;
    while (i < lim) {
        const c = line[i];
        if (in_sq) {
            if (c == '\'') in_sq = false else cur.append(alloc, c) catch {};
            has_word = true;
            i += 1;
        } else if (in_dq) {
            if (c == '\\' and i + 1 < lim) {
                cur.append(alloc, line[i + 1]) catch {};
                i += 2;
            } else if (c == '"') {
                in_dq = false;
                i += 1;
            } else {
                cur.append(alloc, c) catch {};
                i += 1;
            }
            has_word = true;
        } else if (c == ' ' or c == '\t') {
            if (has_word) {
                words.append(alloc, cur.toOwnedSlice(alloc) catch &.{}) catch {};
                has_word = false;
            }
            i += 1;
        } else if (c == '\'') {
            in_sq = true;
            has_word = true;
            i += 1;
        } else if (c == '"') {
            in_dq = true;
            has_word = true;
            i += 1;
        } else if (c == '\\' and i + 1 < lim) {
            cur.append(alloc, line[i + 1]) catch {};
            has_word = true;
            i += 2;
        } else {
            cur.append(alloc, c) catch {};
            has_word = true;
            i += 1;
        }
    }
    if (has_word) {
        words.append(alloc, cur.toOwnedSlice(alloc) catch &.{}) catch {};
    } else {
        words.append(alloc, &.{}) catch {};
    }
    const owned = words.toOwnedSlice(alloc) catch return .{ .words = &.{}, .cword = 0 };
    const cword = if (owned.len > 0) owned.len - 1 else 0;
    return .{ .words = owned, .cword = cword };
}

fn collectCompletions(
    alloc: std.mem.Allocator,
    line: []const u8,
    cursor: usize,
    word: []const u8,
    st: *state_mod.ShellState,
) struct { cands: [][]u8, nospace: bool } {
    // 1. Variable name completion ($VAR or ${VAR)
    if (std.mem.startsWith(u8, word, "$") and std.mem.indexOfScalar(u8, word, '/') == null) {
        return .{ .cands = collectVarCompletions(alloc, word, st), .nospace = false };
    }

    const tok = tokenizeCompWords(alloc, line, cursor);
    const words = tok.words;
    const cword = tok.cword;
    const is_cmd_pos = cword == 0;
    const cmd_name: []const u8 = if (words.len > 0) words[0] else "";
    const prev_word: []const u8 = if (cword > 0 and cword - 1 < words.len) words[cword - 1] else "";

    const mode = caseModeOf(st);
    var seen = std.StringHashMap(void).init(alloc);
    var out: std.ArrayList([]u8) = .empty;
    var nospace = false;

    // 2. Programmable completion registered via `complete` (with lazy pluggable loader)
    if (!is_cmd_pos and cmd_name.len > 0) {
        comp_plugins.ensureLoaded(cmd_name, st);
        const lookup_name = comp_plugins.sanitizeCmdName(cmd_name) orelse cmd_name;
        const spec_ptr = st.completions.getPtr(cmd_name) orelse
            st.completions.getPtr(lookup_name) orelse
            st.completions.getPtr("");
        if (spec_ptr) |spec| {
            // Snapshot fields before invoking user function (which may mutate `st.completions`)
            const sp_nospace = spec.nospace;
            const sp_files = spec.files;
            const sp_dirs = spec.dirs;
            const sp_default_fallback = spec.default_fallback;
            const sp_wordlist: ?[]u8 = if (spec.wordlist) |wl| (alloc.dupe(u8, wl) catch null) else null;
            const sp_func_name: ?[]u8 = if (spec.func_name) |fnm| (alloc.dupe(u8, fnm) catch null) else null;

            nospace = sp_nospace;
            st.comp_nospace = sp_nospace;
            if (sp_wordlist) |wl| {
                var wlit = std.mem.splitScalar(u8, wl, ' ');
                while (wlit.next()) |w| {
                    const tw = std.mem.trim(u8, w, " \t\r\n");
                    if (tw.len > 0 and startsWithMode(tw, word, mode) and !seen.contains(tw)) {
                        const dup = alloc.dupe(u8, tw) catch continue;
                        seen.put(dup, {}) catch {};
                        out.append(alloc, dup) catch {};
                    }
                }
            }
            if (sp_func_name) |fname| {
                const req = exec.CompRequest{
                    .func_name = fname,
                    .cmd_name = cmd_name,
                    .cur_word = word,
                    .prev_word = prev_word,
                    .words = words,
                    .cword = cword,
                    .line = line,
                    .point = cursor,
                };
                const results = exec.runCompFunc(alloc, req, st);
                for (results) |r| {
                    if (!seen.contains(r)) {
                        seen.put(r, {}) catch {};
                        out.append(alloc, r) catch {};
                    }
                }
                if (st.comp_nospace) {
                    nospace = true;
                }
            }
            if (sp_files or sp_dirs) {
                for (sys.listDirEntries(alloc, ".")) |ent| {
                    const is_d = std.mem.endsWith(u8, ent, "/");
                    if (sp_dirs and !is_d) continue;
                    if (startsWithMode(ent, word, mode) and !seen.contains(ent)) {
                        seen.put(ent, {}) catch {};
                        out.append(alloc, escapeShellPath(alloc, ent)) catch {};
                    }
                }
            }
            if (out.items.len > 0 or !sp_default_fallback) {
                const slice: [][]u8 = out.toOwnedSlice(alloc) catch &.{};
                sortStrings(slice);
                return .{ .cands = slice, .nospace = nospace };
            }
        } else {
            const ereq = comp_plugins.ExecCompRequest{
                .cmd_name = cmd_name,
                .cur_word = word,
                .prev_word = prev_word,
                .words = words,
                .cword = cword,
                .line = line,
                .point = cursor,
            };
            if (comp_plugins.runExecPlugin(alloc, ereq, st)) |cands| {
                for (cands) |r| {
                    if (startsWithMode(r, word, mode) and !seen.contains(r)) {
                        seen.put(r, {}) catch {};
                        out.append(alloc, r) catch {};
                    }
                }
                if (out.items.len > 0) {
                    const slice: [][]u8 = out.toOwnedSlice(alloc) catch &.{};
                    sortStrings(slice);
                    return .{ .cands = slice, .nospace = false };
                }
            }
        }
    }

    // 3. Command position completion
    if (is_cmd_pos and std.mem.indexOfScalar(u8, word, '/') == null and
        !std.mem.startsWith(u8, word, ".") and !std.mem.startsWith(u8, word, "~"))
    {
        for (builtinNames()) |b| {
            if (startsWithMode(b, word, mode) and !seen.contains(b)) {
                const dup = alloc.dupe(u8, b) catch continue;
                seen.put(dup, {}) catch {};
                out.append(alloc, dup) catch {};
            }
        }
        var fit = st.funcs.keyIterator();
        while (fit.next()) |kp| {
            const k = kp.*;
            if (startsWithMode(k, word, mode) and !seen.contains(k)) {
                const dup = alloc.dupe(u8, k) catch continue;
                seen.put(dup, {}) catch {};
                out.append(alloc, dup) catch {};
            }
        }
        var ait = st.aliases.keyIterator();
        while (ait.next()) |kp| {
            const k = kp.*;
            if (startsWithMode(k, word, mode) and !seen.contains(k)) {
                const dup = alloc.dupe(u8, k) catch continue;
                seen.put(dup, {}) catch {};
                out.append(alloc, dup) catch {};
            }
        }
        if (word.len > 0) {
            if (st.getVarAlloc(alloc, "PATH")) |path_env| {
                var pit = std.mem.splitScalar(u8, path_env, ':');
                while (pit.next()) |dir| {
                    if (dir.len == 0) continue;
                    for (sys.listDirEntries(alloc, dir)) |ent| {
                        if (std.mem.endsWith(u8, ent, "/")) continue;
                        if (startsWithMode(ent, word, mode) and !seen.contains(ent)) {
                            seen.put(ent, {}) catch {};
                            out.append(alloc, ent) catch {};
                        }
                    }
                }
            }
        }
        const slice: [][]u8 = out.toOwnedSlice(alloc) catch &.{};
        sortStrings(slice);
        return .{ .cands = slice, .nospace = false };
    }

    // 4. Path completion with shell-escaping for spaces & metacharacters
    const unesc = unescapeShellPath(alloc, word);
    const slash_pos = std.mem.lastIndexOfScalar(u8, unesc, '/');
    const dir_prefix: []const u8 = if (slash_pos) |sp| unesc[0 .. sp + 1] else "";
    const base_prefix: []const u8 = if (slash_pos) |sp| unesc[sp + 1 ..] else unesc;
    const lookup_dir: []const u8 = if (dir_prefix.len == 0)
        "."
    else if (std.mem.startsWith(u8, dir_prefix, "~/")) blk: {
        const home = st.getVarAlloc(alloc, "HOME") orelse "~";
        break :blk std.fmt.allocPrint(alloc, "{s}{s}", .{ home, dir_prefix[1..] }) catch dir_prefix;
    } else dir_prefix;

    const show_hidden = std.mem.startsWith(u8, base_prefix, ".");
    for (sys.listDirEntries(alloc, lookup_dir)) |ent| {
        if (!show_hidden and std.mem.startsWith(u8, ent, ".")) continue;
        if (startsWithMode(ent, base_prefix, mode)) {
            const raw_cand = std.fmt.allocPrint(alloc, "{s}{s}", .{ dir_prefix, ent }) catch continue;
            out.append(alloc, escapeShellPath(alloc, raw_cand)) catch {};
        }
    }
    const slice: [][]u8 = out.toOwnedSlice(alloc) catch &.{};
    sortStrings(slice);
    return .{ .cands = slice, .nospace = false };
}

// ---- Terminal Raw Key Decoding & Multi-Line Wrap Rendering ----

fn readTtyRawByte() i32 {
    return sys.bbshell_tty_read_byte();
}

fn readByteFd0() ?u8 {
    var b: [1]u8 = .{0};
    const n = sys.readFd(0, &b);
    if (n <= 0) return null;
    return b[0];
}

fn readEscapeKey() Key {
    // Use a short timeout (25ms) so a lone Esc keypress returns .esc immediately
    // while multi-byte arrow/Alt escape sequences (\x1b[A, \x1bb, etc.) still decode cleanly.
    const r1 = sys.bbshell_read_byte_timeout(0, 25);
    if (r1 < 0) return .esc;
    const b1: u8 = @intCast(r1 & 0xFF);
    if (b1 == '[') {
        const r2 = sys.bbshell_read_byte_timeout(0, 25);
        if (r2 < 0) return .esc;
        const b2: u8 = @intCast(r2 & 0xFF);
        switch (b2) {
            'A' => return .up,
            'B' => return .down,
            'C' => return .right,
            'D' => return .left,
            'H' => return .home,
            'F' => return .end,
            '0'...'9' => {
                var seq: [20]u8 = undefined;
                var slen: usize = 0;
                seq[slen] = b2;
                slen += 1;
                while (slen < seq.len) {
                    const rn = readTtyRawByte();
                    if (rn < 0) break;
                    const bn: u8 = @intCast(rn & 0xFF);
                    seq[slen] = bn;
                    slen += 1;
                    if (bn >= 0x40 and bn <= 0x7E) break;
                    if (slen > 16) break;
                }
                const s = seq[0..slen];
                if (std.mem.eql(u8, s, "3~")) return .delete;
                if (std.mem.eql(u8, s, "3;2~")) return .shift_delete;
                if (std.mem.eql(u8, s, "1~") or std.mem.eql(u8, s, "7~")) return .home;
                if (std.mem.eql(u8, s, "4~") or std.mem.eql(u8, s, "8~")) return .end;
                if (std.mem.eql(u8, s, "1;5C") or std.mem.eql(u8, s, "1;3C")) return .word_right;
                if (std.mem.eql(u8, s, "1;5D") or std.mem.eql(u8, s, "1;3D")) return .word_left;
                return .unknown;
            },
            else => return .unknown,
        }
    }
    if (b1 == 'O') {
        const r2 = readTtyRawByte();
        if (r2 < 0) return .esc;
        const b2: u8 = @intCast(r2 & 0xFF);
        return switch (b2) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            else => .unknown,
        };
    }
    if (b1 == 'b' or b1 == 'B') return .word_left;
    if (b1 == 'c' or b1 == 'C') return .alt_c;
    if (b1 == 'f' or b1 == 'F') return .word_right;
    if (b1 == 'y' or b1 == 'Y') return .alt_y;
    if (b1 == '.' or b1 == '_') return .alt_dot;
    if (b1 == 127 or b1 == 8) return .ctrl_w;
    return .esc;
}

fn readTtyKey() Key {
    const r = readTtyRawByte();
    if (r == -2) return .resize;
    if (r < 0) return .eof;
    const b: u8 = @intCast(r & 0xFF);
    if (b == 13) return .enter;
    if (b == 10) return .ctrl_j;
    if (b == 127 or b == 8) return .backspace;
    if (b == 9) return .tab;
    if (b == 1) return .ctrl_a;
    if (b == 2) return .ctrl_b;
    if (b == 3) return .ctrl_c;
    if (b == 4) return .ctrl_d;
    if (b == 5) return .ctrl_e;
    if (b == 6) return .ctrl_f;
    if (b == 7) return .ctrl_g;
    if (b == 11) return .ctrl_k;
    if (b == 12) return .ctrl_l;
    if (b == 14) return .ctrl_n;
    if (b == 16) return .ctrl_p;
    if (b == 18) return .ctrl_r;
    if (b == 19) return .ctrl_s;
    if (b == 20) return .ctrl_t;
    if (b == 21) return .ctrl_u;
    if (b == 23) return .ctrl_w;
    if (b == 24) {
        // Ctrl-X prefix (e.g., Ctrl-X Ctrl-U for undo)
        const r2 = readTtyRawByte();
        if (r2 == 21) return .ctrl_underscore;
        return .unknown;
    }
    if (b == 25) return .ctrl_y;
    if (b == 27) return readEscapeKey();
    if (b == 31) return .ctrl_underscore;
    if (b < 32) return .unknown;

    const seq_len = utf8SeqLen(b);
    var kc = KeyChar{};
    kc.buf[0] = b;
    kc.len = 1;
    var i: usize = 1;
    while (i < seq_len and i < 4) : (i += 1) {
        const rn = readTtyRawByte();
        if (rn < 0) break;
        kc.buf[i] = @intCast(rn & 0xFF);
        kc.len = @intCast(i + 1);
    }
    return .{ .char = kc };
}

/// Collects relative file or directory paths via bounded BFS (skipping `.git/`).
fn collectWalkPaths(
    alloc: std.mem.Allocator,
    dirs_only: bool,
    max_items: usize,
    max_depth: usize,
    out: *std.ArrayList([]u8),
) void {
    const Node = struct { dir: []u8, depth: usize };
    var queue: std.ArrayList(Node) = .empty;
    defer {
        for (queue.items) |n| alloc.free(n.dir);
        queue.deinit(alloc);
    }

    const root = alloc.dupe(u8, ".") catch return;
    queue.append(alloc, .{ .dir = root, .depth = 0 }) catch {
        alloc.free(root);
        return;
    };

    var qidx: usize = 0;
    while (qidx < queue.items.len and out.items.len < max_items) : (qidx += 1) {
        const cur = queue.items[qidx];
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const entries = sys.listDirEntries(arena.allocator(), cur.dir);
        for (entries) |ent| {
            if (out.items.len >= max_items) break;
            const is_dir = ent.len > 0 and ent[ent.len - 1] == '/';
            const clean = if (is_dir) ent[0 .. ent.len - 1] else ent;
            if (is_dir and std.mem.eql(u8, clean, ".git")) continue;

            const rel: []u8 = if (std.mem.eql(u8, cur.dir, "."))
                (alloc.dupe(u8, clean) catch continue)
            else
                (std.fmt.allocPrint(alloc, "{s}/{s}", .{ cur.dir, clean }) catch continue);

            if (dirs_only) {
                if (is_dir) {
                    out.append(alloc, rel) catch {
                        alloc.free(rel);
                        continue;
                    };
                    if (cur.depth + 1 < max_depth and queue.items.len < max_items and !sys.statTest(rel, 7)) {
                        const sub = alloc.dupe(u8, rel) catch continue;
                        queue.append(alloc, .{ .dir = sub, .depth = cur.depth + 1 }) catch alloc.free(sub);
                    }
                } else {
                    alloc.free(rel);
                }
            } else {
                if (is_dir) {
                    if (cur.depth + 1 < max_depth and queue.items.len < max_items and !sys.statTest(rel, 7)) {
                        queue.append(alloc, .{ .dir = rel, .depth = cur.depth + 1 }) catch alloc.free(rel);
                    } else {
                        alloc.free(rel);
                    }
                } else {
                    out.append(alloc, rel) catch alloc.free(rel);
                }
            }
        }
    }
}

/// Sanitizes control chars/newlines (rendering `\n` as ` ↳ `) and truncates `s` to fit within `max_cols`.
fn truncatePreviewLine(alloc: std.mem.Allocator, s: []const u8, max_cols: usize) []u8 {
    if (max_cols == 0) return &.{};
    var out: std.ArrayList(u8) = .empty;
    var used: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b == '\n') {
            if (used + 3 > max_cols) break;
            out.appendSlice(alloc, " ↳ ") catch {};
            used += 3;
            i += 1;
            continue;
        }
        if (b < 32 or b == 127) {
            if (used + 1 > max_cols) break;
            out.append(alloc, ' ') catch {};
            used += 1;
            i += 1;
            continue;
        }
        const nx = nextCharPos(s, i);
        const ch = s[i..nx];
        const cw = displayWidth(ch);
        if (used + cw > max_cols) break;
        out.appendSlice(alloc, ch) catch {};
        used += cw;
        i = nx;
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

// ---- fzf-style Smart-Case / Fuzzy / Extended History Matcher ----

inline fn toLowerAscii(b: u8) u8 {
    return if (b >= 'A' and b <= 'Z') b + 32 else b;
}

inline fn eqCharCase(a: u8, b: u8, case_sensitive: bool) bool {
    return if (case_sensitive) a == b else toLowerAscii(a) == toLowerAscii(b);
}

fn hasUpperAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 'A' and b <= 'Z') return true;
    }
    return false;
}

inline fn isBoundaryDelim(b: u8) bool {
    return b == ' ' or b == '\t' or b == '/' or b == '-' or b == '_' or b == '.' or b == ':' or b == '=';
}

fn indexOfCase(haystack: []const u8, needle: []const u8, case_sensitive: bool) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    if (case_sensitive) return std.mem.indexOf(u8, haystack, needle);
    const first = toLowerAscii(needle[0]);
    const limit = haystack.len - needle.len + 1;
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        if (toLowerAscii(haystack[i]) != first) continue;
        var ok = true;
        var j: usize = 1;
        while (j < needle.len) : (j += 1) {
            if (toLowerAscii(haystack[i + j]) != toLowerAscii(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

fn boundaryBonus(text: []const u8, idx: usize) i32 {
    if (idx == 0) return 16;
    const prev = text[idx - 1];
    if (isBoundaryDelim(prev)) return 12;
    if (prev >= 'a' and prev <= 'z' and text[idx] >= 'A' and text[idx] <= 'Z') return 8;
    return 0;
}

fn fuzzySubseqScore(text: []const u8, needle: []const u8, case_sensitive: bool, mask: ?[]bool) ?i32 {
    if (needle.len == 0) return 0;
    if (needle.len > text.len) return null;

    // Fast path: contiguous match gets high score + boundary bonus
    if (indexOfCase(text, needle, case_sensitive)) |pos| {
        if (mask) |m| {
            const end = @min(pos + needle.len, m.len);
            for (pos..end) |k| m[k] = true;
        }
        const b_bonus = boundaryBonus(text, pos);
        const pos_pen: i32 = @intCast(@min(pos, 64));
        return 120 + b_bonus + @as(i32, @intCast(@min(needle.len, 32))) * 8 - pos_pen;
    }

    // Greedy forward fuzzy subsequence match with word-boundary & consecutive bonuses
    var ti: usize = 0;
    var prev_match: ?usize = null;
    var score: i32 = 40;
    var first_pos: usize = 0;
    for (needle, 0..) |nb, ni| {
        var found: ?usize = null;
        while (ti < text.len) : (ti += 1) {
            if (eqCharCase(text[ti], nb, case_sensitive)) {
                found = ti;
                ti += 1;
                break;
            }
        }
        const mpos = found orelse return null;
        if (ni == 0) first_pos = mpos;
        if (mask) |m| {
            if (mpos < m.len) m[mpos] = true;
        }
        score += boundaryBonus(text, mpos);
        if (prev_match) |pm| {
            if (mpos == pm + 1) {
                score += 12;
            } else {
                const gap: i32 = @intCast(@min(mpos - pm - 1, 20));
                score -= gap;
            }
        }
        prev_match = mpos;
    }
    const start_pen: i32 = @intCast(@min(first_pos, 32));
    return score - start_pen;
}

fn matchSingleToken(text: []const u8, raw_tok: []const u8, mask: ?[]bool) ?i32 {
    if (raw_tok.len == 0) return 0;
    var negated = false;
    var tok = raw_tok;
    if (tok[0] == '!' and tok.len > 1) {
        negated = true;
        tok = tok[1..];
    }

    var exact = false;
    var prefix = false;
    var suffix = false;
    if (tok.len > 1 and tok[0] == '\'') {
        exact = true;
        tok = tok[1..];
    } else if (tok.len > 1 and tok[0] == '^') {
        prefix = true;
        tok = tok[1..];
    }
    if (tok.len > 1 and tok[tok.len - 1] == '$') {
        suffix = true;
        tok = tok[0 .. tok.len - 1];
    }
    if (tok.len == 0) return 0;

    const cs = hasUpperAscii(tok);
    const hit_mask: ?[]bool = if (negated) null else mask;
    var matched_score: ?i32 = null;

    if (prefix and suffix) {
        if (text.len == tok.len and indexOfCase(text, tok, cs) == 0) {
            if (hit_mask) |m| {
                for (0..@min(text.len, m.len)) |k| m[k] = true;
            }
            matched_score = 220;
        }
    } else if (prefix) {
        if (text.len >= tok.len and indexOfCase(text[0..tok.len], tok, cs) == 0) {
            if (hit_mask) |m| {
                for (0..@min(tok.len, m.len)) |k| m[k] = true;
            }
            matched_score = 180 + @as(i32, @intCast(@min(tok.len, 32))) * 6;
        }
    } else if (suffix) {
        if (text.len >= tok.len) {
            const off = text.len - tok.len;
            if (indexOfCase(text[off..], tok, cs) == 0) {
                if (hit_mask) |m| {
                    for (off..@min(text.len, m.len)) |k| m[k] = true;
                }
                matched_score = 160 + @as(i32, @intCast(@min(tok.len, 32))) * 6;
            }
        }
    } else if (exact) {
        if (indexOfCase(text, tok, cs)) |pos| {
            if (hit_mask) |m| {
                for (pos..@min(pos + tok.len, m.len)) |k| m[k] = true;
            }
            matched_score = 150 + boundaryBonus(text, pos);
        }
    } else {
        matched_score = fuzzySubseqScore(text, tok, cs, hit_mask);
    }

    if (negated) {
        return if (matched_score == null) 0 else null;
    }
    return matched_score;
}

/// Evaluates an fzf-compatible space-separated AND query against `text`.
/// Supports smart-case, fuzzy matching, `'exact`, `^prefix`, `suffix$`, and `!negate`.
fn matchFzfQuery(text: []const u8, query: []const u8) ?i32 {
    var total: i32 = 0;
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |tok| {
        const sc = matchSingleToken(text, tok, null) orelse return null;
        total += sc;
    }
    return total;
}

fn fillHighlightMask(text: []const u8, query: []const u8, mask: []bool) void {
    @memset(mask, false);
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |tok| {
        _ = matchSingleToken(text, tok, mask);
    }
}

/// Returns the visible slice of matching history commands for the current search window.
fn collectSearchPreview(alloc: std.mem.Allocator, ed: *const Editor, max_items: usize) [][]const u8 {
    if (ed.search_results.items.len == 0 or max_items == 0) return &.{};
    const total = ed.search_results.items.len;
    var scroll = ed.search_scroll;
    if (ed.search_selected < scroll) scroll = ed.search_selected;
    if (ed.search_selected >= scroll + max_items) scroll = ed.search_selected - max_items + 1;
    const end = @min(scroll + max_items, total);
    const out = alloc.alloc([]const u8, end - scroll) catch return &.{};
    const hist = ed.histConst();
    for (scroll..end, 0..) |idx, k| {
        out[k] = hist.items[ed.search_results.items[idx].hist_idx];
    }
    return out;
}

fn appendHighlightedPreview(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    shown: []const u8,
    query: []const u8,
) void {
    const trimmed = std.mem.trim(u8, query, " \t");
    if (trimmed.len == 0 or shown.len == 0) {
        out.appendSlice(alloc, shown) catch {};
        return;
    }
    const mask = alloc.alloc(bool, shown.len) catch {
        out.appendSlice(alloc, shown) catch {};
        return;
    };
    defer alloc.free(mask);
    fillHighlightMask(shown, trimmed, mask);
    // Clear highlight mask over inserted multiline separator " ↳ " so ANSI codes never color/split it
    const arrow = " ↳ ";
    var si: usize = 0;
    while (si + arrow.len <= shown.len) {
        if (std.mem.eql(u8, shown[si .. si + arrow.len], arrow)) {
            @memset(mask[si .. si + arrow.len], false);
            si += arrow.len;
        } else {
            si += 1;
        }
    }
    var in_hl = false;
    var i: usize = 0;
    while (i < shown.len) {
        const nx = nextCharPos(shown, i);
        var char_hl = false;
        for (i..nx) |k| {
            if (mask[k]) {
                char_hl = true;
                break;
            }
        }
        if (char_hl and !in_hl) {
            out.appendSlice(alloc, "\x1b[1;36m") catch {};
            in_hl = true;
        } else if (!char_hl and in_hl) {
            out.appendSlice(alloc, "\x1b[0m") catch {};
            in_hl = false;
        }
        out.appendSlice(alloc, shown[i..nx]) catch {};
        i = nx;
    }
    if (in_hl) out.appendSlice(alloc, "\x1b[0m") catch {};
}

/// Parses `READLINE_POINT` (decimal or `0x...` hex such as fzf's `0x7fffffff`), clamped to `max_len`.
fn parseReadlinePoint(raw: []const u8, max_len: usize) usize {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return 0;
    if (s[0] == '-') return 0;
    if ((std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) and s.len > 2) {
        var val: usize = 0;
        var i: usize = 2;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            const d: usize = if (c >= '0' and c <= '9')
                c - '0'
            else if (c >= 'a' and c <= 'f')
                (c - 'a') + 10
            else if (c >= 'A' and c <= 'F')
                (c - 'A') + 10
            else
                break;
            if (val >= max_len) return max_len;
            val = val * 16 + d;
        }
        return @min(val, max_len);
    }
    const parsed = std.fmt.parseInt(u64, s, 10) catch return max_len;
    return if (parsed > max_len) max_len else @intCast(parsed);
}

fn appendEscNum(alloc: std.mem.Allocator, out: *std.ArrayList(u8), n: usize, suffix: u8) void {
    var nbuf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&nbuf, "\x1b[{d}{c}", .{ n, suffix }) catch return;
    out.appendSlice(alloc, s) catch {};
}

fn renderLine(prompt: []const u8, ed: *Editor) void {
    var arena = std.heap.ArenaAllocator.init(ed.alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    const cols_i = sys.bbshell_tty_cols();
    const cols: usize = if (cols_i > 0) @intCast(cols_i) else 80;
    var out: std.ArrayList(u8) = .empty;

    // Move back to row 0, col 0 of the current logical input and clear all wrapped lines
    if (ed.rendered_cursor_row > 0) {
        appendEscNum(aa, &out, ed.rendered_cursor_row, 'A');
    }
    out.appendSlice(aa, "\r\x1b[J") catch {};

    // In picker mode (Ctrl-R history / Ctrl-T files / Alt-C dirs), render an fzf --reverse style picker:
    //   Row 0: `<prompt> <query>`
    //   Row 1: `  <matched>/<total> [(score|time)] ────`
    //   Rows 2..: up to 23 matching candidates (scrolling window, highlighted selection)
    if (ed.picker_mode != .none) {
        const query = ed.search_query.items;
        const p_prefix: []const u8 = switch (ed.picker_mode) {
            .history => "\x1b[1;34m> \x1b[0m",
            .files => "\x1b[1;32mfiles> \x1b[0m",
            .dirs => "\x1b[1;35mcd> \x1b[0m",
            .none => "",
        };
        const p_width: usize = switch (ed.picker_mode) {
            .history => 2,
            .files => 7,
            .dirs => 4,
            .none => 0,
        };
        out.appendSlice(aa, p_prefix) catch {};
        out.appendSlice(aa, query) catch {};

        const total_w = p_width + displayWidth(query);
        const lay = computeWrapLayout(total_w, total_w, cols);
        if (lay.need_wrap_pad) {
            out.appendSlice(aa, " \r") catch {};
        }

        const rows_i = sys.bbshell_tty_rows();
        const rows: usize = if (rows_i > 0) @intCast(rows_i) else 24;
        const avail_below = if (rows > lay.end_row + 1) rows - lay.end_row - 1 else 0;
        var extra_rows: usize = 0;

        if (avail_below >= 1) {
            out.appendSlice(aa, "\r\n\x1b[2m") catch {};
            const info: []const u8 = if (ed.picker_mode == .history) blk: {
                const sort_lbl: []const u8 = if (ed.search_sort_by_score) "score" else "time";
                break :blk std.fmt.allocPrint(aa, "  {d}/{d} ({s}) ", .{
                    ed.search_results.items.len,
                    ed.pickerTotalCount(),
                    sort_lbl,
                }) catch "  0/0 ";
            } else std.fmt.allocPrint(aa, "  {d}/{d} ", .{
                ed.search_results.items.len,
                ed.pickerTotalCount(),
            }) catch "  0/0 ";
            out.appendSlice(aa, info) catch {};
            const info_w = displayWidth(info);
            if (cols > info_w + 1) {
                const dash_n = @min(cols - info_w - 1, 60);
                for (0..dash_n) |_| out.appendSlice(aa, "─") catch {};
            }
            out.appendSlice(aa, "\x1b[0m") catch {};
            extra_rows += 1;

            const max_preview = @min(avail_below - 1, 23);
            if (max_preview > 0 and ed.search_results.items.len > 0) {
                if (ed.search_selected < ed.search_scroll) {
                    ed.search_scroll = ed.search_selected;
                } else if (ed.search_selected >= ed.search_scroll + max_preview) {
                    ed.search_scroll = ed.search_selected - max_preview + 1;
                }
                const end = @min(ed.search_scroll + max_preview, ed.search_results.items.len);
                const max_item_cols = if (cols > 4) cols - 4 else 2;
                for (ed.search_scroll..end) |ridx| {
                    const item = ed.pickerItemAt(ed.search_results.items[ridx].hist_idx);
                    out.appendSlice(aa, "\r\n") catch {};
                    const shown = truncatePreviewLine(aa, item, max_item_cols);
                    if (ridx == ed.search_selected) {
                        out.appendSlice(aa, "\x1b[7m> ") catch {};
                        out.appendSlice(aa, shown) catch {};
                        out.appendSlice(aa, "\x1b[0m") catch {};
                    } else {
                        out.appendSlice(aa, "  ") catch {};
                        appendHighlightedPreview(aa, &out, shown, query);
                    }
                    extra_rows += 1;
                }
            }
        }

        const bottom_row = lay.end_row + extra_rows;
        if (bottom_row > lay.cursor_row) {
            appendEscNum(aa, &out, bottom_row - lay.cursor_row, 'A');
        }
        out.append(aa, '\r') catch {};
        if (lay.cursor_col > 0) {
            appendEscNum(aa, &out, lay.cursor_col, 'C');
        }
        ed.rendered_cursor_row = lay.cursor_row;
        _ = sys.writeFd(1, out.items);
        return;
    }

    const stripped = stripPromptMarkers(aa, prompt);
    out.appendSlice(aa, stripped) catch {};
    out.appendSlice(aa, ed.buf.text()) catch {};

    const pw = displayWidth(prompt);
    const total_w = pw + displayWidth(ed.buf.text());
    const cursor_w = pw + displayWidth(ed.buf.text()[0..@min(ed.buf.cursor, ed.buf.text().len)]);
    const lay = computeWrapLayout(total_w, cursor_w, cols);

    // Force wrap past exact right margin so terminal cursor row matches `lay.end_row` consistently
    if (lay.need_wrap_pad) {
        out.appendSlice(aa, " \r") catch {};
    }

    // Move UP from `lay.end_row` to `lay.cursor_row`
    if (lay.end_row > lay.cursor_row) {
        appendEscNum(aa, &out, lay.end_row - lay.cursor_row, 'A');
    }
    out.append(aa, '\r') catch {};
    if (lay.cursor_col > 0) {
        appendEscNum(aa, &out, lay.cursor_col, 'C');
    }

    ed.rendered_cursor_row = lay.cursor_row;
    _ = sys.writeFd(1, out.items);
}

fn readLineCooked(alloc: std.mem.Allocator, prompt: []const u8) ReadOutcome {
    const stripped = stripPromptMarkers(alloc, prompt);
    defer if (stripped.len > 0) alloc.free(stripped);
    sys.writeStdout(stripped);

    var line: std.ArrayList(u8) = .empty;
    var got_any = false;
    while (true) {
        const b = readByteFd0() orelse {
            if (!got_any) {
                line.deinit(alloc);
                return .eof;
            }
            break;
        };
        got_any = true;
        if (b == '\n') break;
        if (b != '\r') line.append(alloc, b) catch {};
    }
    return .{ .line = line.toOwnedSlice(alloc) catch &.{} };
}

// ---- Unit Tests (pure Zig, no TTY needed) ----

fn testChar(s: []const u8) Key {
    return .{ .char = KeyChar.fromSlice(s) };
}

test "readline UTF-8 editing, kill ring Alt-Y, and Undo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var ed = Editor.init(alloc);
    var empty_bind = std.StringHashMap([]u8).init(alloc);
    _ = ed.handleKey(testChar("こ"), &empty_bind, &empty_bind);
    _ = ed.handleKey(testChar("ん"), &empty_bind, &empty_bind);
    _ = ed.handleKey(testChar("に"), &empty_bind, &empty_bind);
    _ = ed.handleKey(testChar("ち"), &empty_bind, &empty_bind);
    _ = ed.handleKey(testChar("は"), &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("こんにちは", ed.buf.text());
    try std.testing.expectEqual(@as(usize, 10), displayWidth(ed.buf.text()));

    _ = ed.handleKey(.left, &empty_bind, &empty_bind);
    _ = ed.handleKey(.left, &empty_bind, &empty_bind);
    _ = ed.handleKey(.backspace, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("こんちは", ed.buf.text());

    _ = ed.handleKey(.ctrl_underscore, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("こんにちは", ed.buf.text());

    ed.buf.set("first");
    _ = ed.handleKey(.ctrl_u, &empty_bind, &empty_bind);
    ed.buf.set("second");
    _ = ed.handleKey(.ctrl_u, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("", ed.buf.text());
    _ = ed.handleKey(.ctrl_y, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("second", ed.buf.text());
    _ = ed.handleKey(.alt_y, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("first", ed.buf.text());
    _ = ed.handleKey(.alt_y, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("second", ed.buf.text());
}

test "readline wrap layout, path escaping, HISTCONTROL, and bind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const l1 = computeWrapLayout(25, 13, 10);
    try std.testing.expect(l1.end_row == 2 and l1.cursor_row == 1 and l1.cursor_col == 3 and !l1.need_wrap_pad);
    const l2 = computeWrapLayout(20, 20, 10);
    try std.testing.expect(l2.end_row == 2 and l2.cursor_row == 2 and l2.cursor_col == 0 and l2.need_wrap_pad);

    try std.testing.expectEqualStrings("my\\ dir/hello\\ world.txt", escapeShellPath(alloc, "my dir/hello world.txt"));
    try std.testing.expectEqualStrings("my dir/hello world.txt", unescapeShellPath(alloc, "my\\ dir/hello\\ world.txt"));
    try std.testing.expectEqual(@as(usize, 4), findWordStart("cat my\\ file", 12));

    var ed = Editor.init(alloc);
    _ = ed.addHistoryWithPolicy(" secret", "ignoreboth", 100);
    try std.testing.expectEqual(@as(usize, 0), ed.historyLen());
    _ = ed.addHistoryWithPolicy("echo 1", "ignoreboth", 100);
    _ = ed.addHistoryWithPolicy("echo 1", "ignoreboth", 100);
    try std.testing.expectEqual(@as(usize, 1), ed.historyLen());
    _ = ed.addHistoryWithPolicy("echo 2", "erasedups", 100);
    _ = ed.addHistoryWithPolicy("echo 1", "erasedups", 100);
    try std.testing.expectEqual(@as(usize, 2), ed.historyLen());
    try std.testing.expectEqualStrings("echo 2", ed.histConst().items[0]);
    try std.testing.expectEqualStrings("echo 1", ed.histConst().items[1]);

    var binds = std.StringHashMap([]u8).init(alloc);
    var empty_shell = std.StringHashMap([]u8).init(alloc);
    try binds.put("\\C-t", try alloc.dupe(u8, "\"hello_macro\""));
    _ = ed.handleKey(.ctrl_t, &binds, &empty_shell);
    try std.testing.expectEqualStrings("hello_macro", ed.buf.text());
}

test "readline history navigation and Ctrl-R reverse search" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var ed = Editor.init(alloc);
    var empty_bind = std.StringHashMap([]u8).init(alloc);
    ed.addHistory("echo first");
    ed.addHistory("git status");
    ed.addHistory("echo second");
    ed.hist_idx = ed.historyLen();

    _ = ed.handleKey(testChar("d"), &empty_bind, &empty_bind);
    _ = ed.handleKey(testChar("r"), &empty_bind, &empty_bind);
    _ = ed.handleKey(.up, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("echo second", ed.buf.text());
    _ = ed.handleKey(.up, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("git status", ed.buf.text());
    _ = ed.handleKey(.down, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("echo second", ed.buf.text());
    _ = ed.handleKey(.down, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("dr", ed.buf.text());

    // fzf-style Ctrl-R: inherits current line as query, fuzzy/AND/smart-case, Down/Up move,
    // Ctrl-R toggles sort, Enter pastes into command line without auto-executing, Esc restores draft
    ed.buf.set("ec");
    _ = ed.handleKey(.ctrl_r, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("ec", ed.search_query.items);
    try std.testing.expectEqualStrings("echo second", ed.selectedSearchCommand().?);
    _ = ed.handleKey(.down, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("echo first", ed.selectedSearchCommand().?);
    _ = ed.handleKey(.up, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("echo second", ed.selectedSearchCommand().?);
    // Enter pastes into line buffer (continue_edit), then second Enter accepts
    const paste_act = ed.handleKey(.enter, &empty_bind, &empty_bind);
    try std.testing.expect(paste_act == .continue_edit);
    try std.testing.expectEqualStrings("echo second", ed.buf.text());
    const act = ed.handleKey(.enter, &empty_bind, &empty_bind);
    try std.testing.expect(act == .accept);

    // Fuzzy + space-separated AND + smart-case + extended operators (^, $, !, ')
    try std.testing.expect(matchFzfQuery("git commit -m 'Fix Bug'", "gc fix") != null);
    try std.testing.expect(matchFzfQuery("git commit -m 'Fix Bug'", "git !push ^git Bug'$") != null);
    try std.testing.expect(matchFzfQuery("git commit -m 'fix bug'", "Bug") == null);
    try std.testing.expect(matchFzfQuery("git push origin main", "git !push") == null);

    ed.buf.set("cat ");
    _ = ed.handleKey(.alt_dot, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("cat second", ed.buf.text());
    _ = ed.handleKey(.alt_dot, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("cat status", ed.buf.text());
    _ = ed.handleKey(.alt_dot, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("cat first", ed.buf.text());

    const t1 = tokenizeCompWords(alloc, "git checkout ma", 15);
    try std.testing.expect(t1.words.len == 3 and std.mem.eql(u8, t1.words[0], "git") and
        std.mem.eql(u8, t1.words[1], "checkout") and std.mem.eql(u8, t1.words[2], "ma") and t1.cword == 2);
    const t2 = tokenizeCompWords(alloc, "echo ok && git log ", 19);
    try std.testing.expect(t2.words.len == 3 and std.mem.eql(u8, t2.words[0], "git") and
        std.mem.eql(u8, t2.words[1], "log") and std.mem.eql(u8, t2.words[2], "") and t2.cword == 2);

    ed.buf.set("keep_me");
    _ = ed.handleKey(.ctrl_r, &empty_bind, &empty_bind);
    _ = ed.handleKey(.ctrl_u, &empty_bind, &empty_bind);
    const prev = collectSearchPreview(alloc, &ed, 6);
    try std.testing.expect(prev.len == 3 and std.mem.eql(u8, prev[0], "echo second") and
        std.mem.eql(u8, prev[1], "git status") and std.mem.eql(u8, prev[2], "echo first"));
    _ = ed.handleKey(.down, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("git status", ed.selectedSearchCommand().?);
    _ = ed.handleKey(.up, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("echo second", ed.selectedSearchCommand().?);
    // Toggle sort with Ctrl-R
    try std.testing.expect(ed.search_sort_by_score);
    _ = ed.handleKey(.ctrl_r, &empty_bind, &empty_bind);
    try std.testing.expect(!ed.search_sort_by_score);
    // Esc restores original line
    _ = ed.handleKey(.esc, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("keep_me", ed.buf.text());

    try std.testing.expectEqual(@as(usize, 12), parseReadlinePoint("0x7fffffff", 12));
    try std.testing.expectEqual(@as(usize, 16), parseReadlinePoint("0x10", 100));
    try std.testing.expectEqual(@as(usize, 5), parseReadlinePoint("5", 12));
    try std.testing.expectEqualStrings("a ↳ b c", truncatePreviewLine(alloc, "a\nb\tcdef", 7));
    try std.testing.expectEqualStrings("a ↳ b", truncatePreviewLine(alloc, "a\nb\tcdef", 5));
    try std.testing.expectEqualStrings("a", truncatePreviewLine(alloc, "a\nb\tcdef", 3));

    var sh_binds = std.StringHashMap([]u8).init(alloc);
    try sh_binds.put("\\C-r", try alloc.dupe(u8, "__fzf_history__"));
    const sh_act = ed.handleKey(.ctrl_r, &empty_bind, &sh_binds);
    try std.testing.expect(sh_act == .run_shell_cmd);

    try std.testing.expect(startsWithMode("Documents/", "doc", .ignore_case));
    try std.testing.expect(!startsWithMode("Documents/", "doc", .exact));
    try std.testing.expect(startsWithMode("my_dir/", "MY-D", .map_case));
    const mix = [_][]const u8{ "README.md", "readme.txt" };
    try std.testing.expectEqualStrings("README.", longestCommonPrefix(alloc, &mix, .ignore_case));
    try std.testing.expectEqualStrings("", longestCommonPrefix(alloc, &mix, .exact));
}

test "readline Shift-Delete, Ctrl-T file picker, Alt-C dir picker, and bind override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var ed = Editor.init(alloc);
    var empty_bind = std.StringHashMap([]u8).init(alloc);
    ed.addHistory("keep_one");
    ed.addHistory("drop_me");
    ed.addHistory("keep_two");
    ed.addHistory("drop_me");

    // Shift-Delete removes all matching duplicates and returns a owned copy of the deleted command
    _ = ed.handleKey(.ctrl_r, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("drop_me", ed.selectedSearchCommand().?);
    _ = ed.handleKey(.shift_delete, &empty_bind, &empty_bind);
    const del_cmd = ed.takeDeletedHistoryCmd() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("drop_me", del_cmd);
    try std.testing.expect(ed.takeDeletedHistoryCmd() == null);
    try std.testing.expectEqual(@as(usize, 2), ed.historyLen());
    try std.testing.expectEqualStrings("keep_two", ed.selectedSearchCommand().?);
    _ = ed.handleKey(.esc, &empty_bind, &empty_bind);

    // File picker selection inserts shell-escaped path at cursor
    ed.buf.set("cat ");
    ed.picker_mode = .files;
    ed.setSearchSavedText(ed.buf.text());
    ed.search_saved_cursor = ed.buf.cursor;
    ed.picker_items.append(alloc, try alloc.dupe(u8, "my dir/hello.txt")) catch {};
    ed.refreshSearchResults();
    const f_act = ed.handleKey(.enter, &empty_bind, &empty_bind);
    try std.testing.expect(f_act == .continue_edit);
    try std.testing.expectEqualStrings("cat my\\ dir/hello.txt ", ed.buf.text());

    // Dir picker Enter accepts `cd -- <quoted>`, Tab pastes for editing
    ed.buf.set("");
    ed.picker_mode = .dirs;
    ed.setSearchSavedText("");
    ed.search_saved_cursor = 0;
    ed.picker_items.append(alloc, try alloc.dupe(u8, "sub dir")) catch {};
    ed.refreshSearchResults();
    const d_tab = ed.handleKey(.tab, &empty_bind, &empty_bind);
    try std.testing.expect(d_tab == .continue_edit);
    try std.testing.expectEqualStrings("cd -- 'sub dir'", ed.buf.text());

    ed.picker_mode = .dirs;
    ed.picker_items.append(alloc, try alloc.dupe(u8, "sub dir")) catch {};
    ed.refreshSearchResults();
    const d_ent = ed.handleKey(.enter, &empty_bind, &empty_bind);
    try std.testing.expect(d_ent == .accept);
    try std.testing.expectEqualStrings("cd -- 'sub dir'", d_ent.accept);

    // User bind "\\C-t" overrides built-in file picker
    var custom_bind = std.StringHashMap([]u8).init(alloc);
    try custom_bind.put("\\C-t", try alloc.dupe(u8, "transpose-chars"));
    ed.buf.set("ab");
    _ = ed.handleKey(.ctrl_t, &custom_bind, &empty_bind);
    try std.testing.expectEqualStrings("ba", ed.buf.text());
    try std.testing.expect(ed.picker_mode == .none);
}

test "readline Shift-Delete middle entry with testing allocator and safe quoting" {
    const alloc = std.testing.allocator;
    var shared_hist: std.ArrayList([]u8) = .empty;
    var ed = Editor.initWithHistory(alloc, &shared_hist);
    defer {
        for (shared_hist.items) |h| alloc.free(h);
        shared_hist.deinit(alloc);
        for (ed.picker_items.items) |it| alloc.free(it);
        ed.picker_items.deinit(alloc);
        if (ed.deleted_history_cmd) |d| alloc.free(d);
        if (ed.search_saved_text.len > 0) alloc.free(ed.search_saved_text);
        if (ed.draft.len > 0) alloc.free(ed.draft);
        ed.search_query.deinit(alloc);
        ed.search_unique.deinit(alloc);
        ed.search_results.deinit(alloc);
        for (ed.undo_stack.items) |u| alloc.free(u.text);
        ed.undo_stack.deinit(alloc);
        ed.buf.buf.deinit(alloc);
    }

    var empty_bind = std.StringHashMap([]u8).init(alloc);
    defer empty_bind.deinit();

    ed.addHistory("first");
    ed.addHistory("middle");
    ed.addHistory("last");
    // Shared history pointer identity: zero copy
    try std.testing.expectEqual(@as(usize, 3), shared_hist.items.len);
    try std.testing.expect(ed.histConst() == &shared_hist);
    _ = ed.handleKey(.ctrl_r, &empty_bind, &empty_bind);
    _ = ed.handleKey(.down, &empty_bind, &empty_bind);
    try std.testing.expectEqualStrings("middle", ed.selectedSearchCommand().?);
    _ = ed.handleKey(.shift_delete, &empty_bind, &empty_bind);
    const del_cmd = ed.takeDeletedHistoryCmd() orelse return error.TestUnexpectedResult;
    defer alloc.free(del_cmd);
    try std.testing.expectEqualStrings("middle", del_cmd);
    try std.testing.expectEqual(@as(usize, 2), shared_hist.items.len);
    _ = ed.handleKey(.esc, &empty_bind, &empty_bind);

    // Single-quote helper escapes embedded quotes safely
    const q = quotePosixSingle(alloc, "it's\nhere");
    defer alloc.free(q);
    try std.testing.expectEqualStrings("'it'\\''s\nhere'", q);

    // Alt-C safely quotes directory names containing newlines
    ed.picker_mode = .dirs;
    ed.setSearchSavedText("");
    ed.search_saved_cursor = 0;
    try ed.picker_items.append(alloc, try alloc.dupe(u8, "bad\nrm -rf /"));
    ed.refreshSearchResults();
    const d_nl = ed.handleKey(.tab, &empty_bind, &empty_bind);
    try std.testing.expect(d_nl == .continue_edit);
    try std.testing.expectEqualStrings("cd -- 'bad\nrm -rf /'", ed.buf.text());

    // Ctrl-T prefixes leading '-' with './' so downstream commands do not treat it as a flag
    ed.buf.set("cat ");
    ed.picker_mode = .files;
    ed.setSearchSavedText(ed.buf.text());
    ed.search_saved_cursor = ed.buf.cursor;
    try ed.picker_items.append(alloc, try alloc.dupe(u8, "-rf"));
    ed.refreshSearchResults();
    const f_dash = ed.handleKey(.enter, &empty_bind, &empty_bind);
    try std.testing.expect(f_dash == .continue_edit);
    try std.testing.expectEqualStrings("cat ./-rf ", ed.buf.text());

    // Ctrl-T prefixes leading '-' with './' even when the filename also contains newlines
    ed.buf.set("cat ");
    ed.picker_mode = .files;
    ed.setSearchSavedText(ed.buf.text());
    ed.search_saved_cursor = ed.buf.cursor;
    try ed.picker_items.append(alloc, try alloc.dupe(u8, "-rf\nfoo"));
    ed.refreshSearchResults();
    const f_dash_nl = ed.handleKey(.enter, &empty_bind, &empty_bind);
    try std.testing.expect(f_dash_nl == .continue_edit);
    try std.testing.expectEqualStrings("cat './-rf\nfoo' ", ed.buf.text());

    // Multiline preview highlight must never split UTF-8 separator " ↳ "
    var hl_out: std.ArrayList(u8) = .empty;
    defer hl_out.deinit(alloc);
    appendHighlightedPreview(alloc, &hl_out, "a ↳ b", "a ↳ b");
    try std.testing.expect(std.mem.indexOf(u8, hl_out.items, " ↳ ") != null);
}
