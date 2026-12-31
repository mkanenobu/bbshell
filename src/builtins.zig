const std = @import("std");
const ast = @import("ast.zig");
const arith = @import("arith.zig");
const floatfmt = @import("floatfmt.zig");
const lexer = @import("lexer.zig");
const pattern = @import("pattern.zig");
const state_mod = @import("state.zig");
const sys = @import("sys.zig");
const exec = @import("exec.zig");

const ShellState = state_mod.ShellState;
const CompSpec = state_mod.CompSpec;
const HashEntry = state_mod.HashEntry;
const Job = state_mod.Job;

// ---- Output & Map Ownership Helpers ----

fn writeOutFmt(alloc: std.mem.Allocator, comptime fmt: []const u8, fmt_args: anytype) void {
    var stack_buf: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, fmt_args)) |s| {
        sys.writeStdout(s);
    } else |_| {
        const s = std.fmt.allocPrint(alloc, fmt, fmt_args) catch return;
        defer alloc.free(s);
        sys.writeStdout(s);
    }
}

fn writeErrFmt(alloc: std.mem.Allocator, comptime fmt: []const u8, fmt_args: anytype) void {
    var stack_buf: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, fmt_args)) |s| {
        sys.writeStderr(s);
    } else |_| {
        const s = std.fmt.allocPrint(alloc, fmt, fmt_args) catch return;
        defer alloc.free(s);
        sys.writeStderr(s);
    }
}

fn putOwnedStrMap(alloc: std.mem.Allocator, map: *std.StringHashMap([]u8), key: []const u8, val: []const u8) void {
    const val_dup: []u8 = if (val.len > 0) (alloc.dupe(u8, val) catch return) else &.{};
    const gop = map.getOrPut(key) catch {
        if (val_dup.len > 0) alloc.free(val_dup);
        return;
    };
    if (gop.found_existing) {
        if (gop.value_ptr.*.len > 0) alloc.free(gop.value_ptr.*);
    } else {
        gop.key_ptr.* = if (key.len > 0) (alloc.dupe(u8, key) catch {
            if (val_dup.len > 0) alloc.free(val_dup);
            return;
        }) else &.{};
    }
    gop.value_ptr.* = val_dup;
}

fn removeOwnedStrMap(alloc: std.mem.Allocator, map: *std.StringHashMap([]u8), key: []const u8) bool {
    if (map.fetchRemove(key)) |kv| {
        if (kv.key.len > 0) alloc.free(kv.key);
        if (kv.value.len > 0) alloc.free(kv.value);
        return true;
    }
    return false;
}

fn clearOwnedStrMap(alloc: std.mem.Allocator, map: *std.StringHashMap([]u8)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.*.len > 0) alloc.free(e.key_ptr.*);
        if (e.value_ptr.*.len > 0) alloc.free(e.value_ptr.*);
    }
    map.clearRetainingCapacity();
}

fn putHashEntry(alloc: std.mem.Allocator, map: *std.StringHashMap(HashEntry), name: []const u8, path: []const u8, hits: u64) void {
    const path_dup: []u8 = if (path.len > 0) (alloc.dupe(u8, path) catch return) else &.{};
    const gop = map.getOrPut(name) catch {
        if (path_dup.len > 0) alloc.free(path_dup);
        return;
    };
    if (gop.found_existing) {
        if (gop.value_ptr.path.len > 0) alloc.free(gop.value_ptr.path);
    } else {
        gop.key_ptr.* = if (name.len > 0) (alloc.dupe(u8, name) catch {
            if (path_dup.len > 0) alloc.free(path_dup);
            return;
        }) else &.{};
    }
    gop.value_ptr.* = .{ .path = path_dup, .hits = hits };
}

fn removeHashEntry(alloc: std.mem.Allocator, map: *std.StringHashMap(HashEntry), name: []const u8) bool {
    if (map.fetchRemove(name)) |kv| {
        if (kv.key.len > 0) alloc.free(kv.key);
        if (kv.value.path.len > 0) alloc.free(kv.value.path);
        return true;
    }
    return false;
}

fn clearHashEntries(alloc: std.mem.Allocator, map: *std.StringHashMap(HashEntry)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.*.len > 0) alloc.free(e.key_ptr.*);
        if (e.value_ptr.path.len > 0) alloc.free(e.value_ptr.path);
    }
    map.clearRetainingCapacity();
}

fn cloneOptStr(alloc: std.mem.Allocator, opt: ?[]u8) ?[]u8 {
    const s = opt orelse return null;
    if (s.len == 0) return &.{};
    return alloc.dupe(u8, s) catch null;
}

fn freeOptStr(alloc: std.mem.Allocator, opt: ?[]u8) void {
    if (opt) |s| {
        if (s.len > 0) alloc.free(s);
    }
}

fn cloneCompSpec(alloc: std.mem.Allocator, src: *const CompSpec) CompSpec {
    var out = CompSpec{
        .wordlist = cloneOptStr(alloc, src.wordlist),
        .func_name = cloneOptStr(alloc, src.func_name),
        .command = cloneOptStr(alloc, src.command),
        .globpat = cloneOptStr(alloc, src.globpat),
        .filterpat = cloneOptStr(alloc, src.filterpat),
        .prefix = cloneOptStr(alloc, src.prefix),
        .suffix = cloneOptStr(alloc, src.suffix),
        .files = src.files,
        .dirs = src.dirs,
        .nospace = src.nospace,
        .default_fallback = src.default_fallback,
    };
    for (src.actions.items) |it| {
        const d: []u8 = if (it.len > 0) (alloc.dupe(u8, it) catch continue) else &.{};
        out.actions.append(alloc, d) catch {};
    }
    out.short_flags.appendSlice(alloc, src.short_flags.items) catch {};
    for (src.options.items) |it| {
        const d: []u8 = if (it.len > 0) (alloc.dupe(u8, it) catch continue) else &.{};
        out.options.append(alloc, d) catch {};
    }
    return out;
}

fn deinitCompSpec(alloc: std.mem.Allocator, spec: *CompSpec) void {
    freeOptStr(alloc, spec.wordlist);
    freeOptStr(alloc, spec.func_name);
    freeOptStr(alloc, spec.command);
    freeOptStr(alloc, spec.globpat);
    freeOptStr(alloc, spec.filterpat);
    freeOptStr(alloc, spec.prefix);
    freeOptStr(alloc, spec.suffix);
    for (spec.actions.items) |it| if (it.len > 0) alloc.free(it);
    spec.actions.deinit(alloc);
    spec.short_flags.deinit(alloc);
    for (spec.options.items) |it| if (it.len > 0) alloc.free(it);
    spec.options.deinit(alloc);
}

fn putCompSpec(alloc: std.mem.Allocator, map: *std.StringHashMap(CompSpec), key: []const u8, spec: *const CompSpec) void {
    var cloned = cloneCompSpec(alloc, spec);
    const gop = map.getOrPut(key) catch {
        deinitCompSpec(alloc, &cloned);
        return;
    };
    if (gop.found_existing) {
        deinitCompSpec(alloc, gop.value_ptr);
    } else {
        gop.key_ptr.* = if (key.len > 0) (alloc.dupe(u8, key) catch {
            deinitCompSpec(alloc, &cloned);
            return;
        }) else &.{};
    }
    gop.value_ptr.* = cloned;
}

fn removeCompSpec(alloc: std.mem.Allocator, map: *std.StringHashMap(CompSpec), key: []const u8) bool {
    if (map.fetchRemove(key)) |kv| {
        var sp = kv.value;
        deinitCompSpec(alloc, &sp);
        if (kv.key.len > 0) alloc.free(kv.key);
        return true;
    }
    return false;
}

fn clearCompSpecs(alloc: std.mem.Allocator, map: *std.StringHashMap(CompSpec)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        deinitCompSpec(alloc, e.value_ptr);
        if (e.key_ptr.*.len > 0) alloc.free(e.key_ptr.*);
    }
    map.clearRetainingCapacity();
}

fn sortStrSlice(slice: [][]const u8) void {
    std.mem.sort([]const u8, slice, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}

fn sortMutStrSlice(slice: [][]u8) void {
    std.mem.sort([]u8, slice, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}

// ---- Shared String / Quoting / IFS / Expansion Helpers ----

fn isValidIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    const b0 = s[0];
    if (!((b0 >= 'a' and b0 <= 'z') or (b0 >= 'A' and b0 <= 'Z') or b0 == '_')) return false;
    for (s[1..]) |b| {
        if (!((b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_')) return false;
    }
    return true;
}

fn utf8CharStep(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const b = s[pos];
    const w: usize = if ((b & 0x80) == 0) 1 else if ((b & 0xE0) == 0xC0) 2 else if ((b & 0xF0) == 0xE0) 3 else if ((b & 0xF8) == 0xF0) 4 else 1;
    const nx = pos + w;
    return if (nx > s.len) s.len else nx;
}

fn isIfsCharSlice(ch: []const u8, ifs: []const u8) bool {
    if (ch.len == 1) {
        return std.mem.indexOfScalar(u8, ifs, ch[0]) != null;
    }
    return std.mem.indexOf(u8, ifs, ch) != null;
}

fn isIfsWsSlice(ch: []const u8, ifs: []const u8) bool {
    if (ch.len != 1) return false;
    const b = ch[0];
    return (b == ' ' or b == '\t' or b == '\n') and isIfsCharSlice(ch, ifs);
}

fn isIfsNonWsSlice(ch: []const u8, ifs: []const u8) bool {
    return isIfsCharSlice(ch, ifs) and !isIfsWsSlice(ch, ifs);
}

fn isIfsChar(b: u8, ifs: []const u8) bool {
    return std.mem.indexOfScalar(u8, ifs, b) != null;
}

fn isIfsWs(b: u8, ifs: []const u8) bool {
    return (b == ' ' or b == '\t' or b == '\n') and isIfsChar(b, ifs);
}

fn isIfsNonWs(b: u8, ifs: []const u8) bool {
    return isIfsChar(b, ifs) and !(b == ' ' or b == '\t' or b == '\n');
}

fn splitIfs(alloc: std.mem.Allocator, s: []const u8, ifs: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (ifs.len == 0) {
        if (s.len > 0) out.append(alloc, s) catch {};
        return out.toOwnedSlice(alloc) catch &.{};
    }
    const n = s.len;
    var i: usize = 0;
    while (i < n) {
        const nx = utf8CharStep(s, i);
        if (!isIfsWsSlice(s[i..nx], ifs)) break;
        i = nx;
    }
    while (i < n) {
        const start = i;
        while (i < n) {
            const nx = utf8CharStep(s, i);
            if (isIfsCharSlice(s[i..nx], ifs)) break;
            i = nx;
        }
        out.append(alloc, s[start..i]) catch {};
        while (i < n) {
            const nx = utf8CharStep(s, i);
            if (!isIfsWsSlice(s[i..nx], ifs)) break;
            i = nx;
        }
        if (i < n) {
            const nx = utf8CharStep(s, i);
            if (isIfsNonWsSlice(s[i..nx], ifs)) {
                i = nx;
                while (i < n) {
                    const nx2 = utf8CharStep(s, i);
                    if (!isIfsWsSlice(s[i..nx2], ifs)) break;
                    i = nx2;
                }
            }
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn expandAssocKey(alloc: std.mem.Allocator, raw: []const u8, st: *ShellState) []u8 {
    const s = std.mem.trim(u8, raw, " \t\n\r");
    if (s.len >= 2 and s[0] == '\'' and s[s.len - 1] == '\'') {
        return alloc.dupe(u8, s[1 .. s.len - 1]) catch &.{};
    }
    const inner = if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"')
        s[1 .. s.len - 1]
    else
        s;
    const parts = lexer.parseHeredocParts(alloc, inner) catch {
        return alloc.dupe(u8, inner) catch &.{};
    };
    st.in_dquote_depth += 1;
    defer st.in_dquote_depth -= 1;
    return exec.expandWordSingle(alloc, .{ .parts = parts }, st);
}

fn shellQuoteValue(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.append(alloc, '\'') catch {};
    for (s) |c| {
        if (c == '\'') {
            out.appendSlice(alloc, "'\\''") catch {};
        } else {
            out.append(alloc, c) catch {};
        }
    }
    out.append(alloc, '\'') catch {};
    return out.toOwnedSlice(alloc) catch &.{};
}

fn printfQuoteValue(alloc: std.mem.Allocator, s: []const u8) []u8 {
    if (s.len == 0) return alloc.dupe(u8, "''") catch &.{};
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        const safe = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == '_' or c == '@' or c == '%' or c == '+' or c == '=' or c == ':' or
            c == ',' or c == '.' or c == '/' or c == '-';
        if (!safe) out.append(alloc, '\\') catch {};
        out.append(alloc, c) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn formatDeclareQuote(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.append(alloc, '"') catch {};
    for (s) |c| {
        if (c == '"' or c == '\\' or c == '$' or c == '`') {
            out.append(alloc, '\\') catch {};
        }
        out.append(alloc, c) catch {};
    }
    out.append(alloc, '"') catch {};
    return out.toOwnedSlice(alloc) catch &.{};
}

fn echoHexDigit(b: u8) ?u8 {
    if (b >= '0' and b <= '9') return b - '0';
    if (b >= 'a' and b <= 'f') return 10 + (b - 'a');
    if (b >= 'A' and b <= 'F') return 10 + (b - 'A');
    return null;
}

fn pushEchoEscaped(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) bool {
    var i: usize = 0;
    const n = s.len;
    while (i < n) {
        const c = s[i];
        if (c == '\\' and i + 1 < n) {
            const nc = s[i + 1];
            i += 2;
            switch (nc) {
                'c' => return true,
                'n' => out.append(alloc, '\n') catch {},
                't' => out.append(alloc, '\t') catch {},
                'r' => out.append(alloc, '\r') catch {},
                '\\' => out.append(alloc, '\\') catch {},
                'a' => out.append(alloc, 7) catch {},
                'b' => out.append(alloc, 8) catch {},
                'e', 'E' => out.append(alloc, 27) catch {},
                'f' => out.append(alloc, 12) catch {},
                'v' => out.append(alloc, 11) catch {},
                'x' => {
                    var v: u8 = 0;
                    var cnt: usize = 0;
                    while (cnt < 2 and i < n) {
                        if (echoHexDigit(s[i])) |d| {
                            v = v * 16 + d;
                            i += 1;
                            cnt += 1;
                        } else break;
                    }
                    if (cnt > 0) {
                        out.append(alloc, v) catch {};
                    } else {
                        out.append(alloc, '\\') catch {};
                        out.append(alloc, 'x') catch {};
                    }
                },
                '0' => {
                    var v: u32 = 0;
                    var cnt: usize = 0;
                    while (cnt < 3 and i < n and s[i] >= '0' and s[i] <= '7') : (cnt += 1) {
                        v = v * 8 + (s[i] - '0');
                        i += 1;
                    }
                    out.append(alloc, @intCast(v & 255)) catch {};
                },
                else => {
                    out.append(alloc, '\\') catch {};
                    out.append(alloc, nc) catch {};
                },
            }
            continue;
        }
        out.append(alloc, c) catch {};
        i += 1;
    }
    return false;
}

// ---- History File Persistence Helpers (shared with history / set -o history) ----

const ReadHistResult = struct {
    new_offset: usize,
    file_ino: u64,
    reset: bool,
    had_data: bool,
};

fn isInSkipRanges(ranges: []const state_mod.SkipRange, start: usize, end: usize) bool {
    for (ranges) |r| {
        if (start >= r.start and end <= r.end) return true;
    }
    return false;
}

fn readHistoryLinesFrom(
    st: *ShellState,
    path: []const u8,
    offset: usize,
    prev_ino: u64,
    max_size: usize,
    replace_on_reset: bool,
    insert_before_unappended: bool,
) ?ReadHistResult {
    if (path.len == 0) return null;
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const force_full = replace_on_reset and st.history_needs_replace;
    const eff_req_off: usize = if (force_full) 0 else offset;
    const eff_req_ino: u64 = if (force_full) 0 else prev_ino;
    const res = sys.readFileFromOffsetLocked(arena.allocator(), path, eff_req_off, eff_req_ino) orelse return null;

    const do_reset = replace_on_reset and (res.reset or force_full);
    const use_skip = !do_reset and !res.reset and replace_on_reset and st.history_skip_ranges.items.len > 0;
    const eff_off: usize = if (do_reset or res.reset) 0 else eff_req_off;

    var new_lines: std.ArrayList([]u8) = .empty;
    defer new_lines.deinit(st.alloc);

    var line_start: usize = 0;
    while (line_start < res.data.len) {
        const nl_rel = std.mem.indexOfScalarPos(u8, res.data, line_start, '\n');
        const line_end = nl_rel orelse res.data.len;
        const next_start = if (nl_rel) |pos| pos + 1 else res.data.len;

        const abs_start = eff_off + line_start;
        const abs_end = eff_off + next_start;
        const in_skip = use_skip and isInSkipRanges(st.history_skip_ranges.items, abs_start, abs_end);

        if (!in_skip) {
            var line = res.data[line_start..line_end];
            if (line.len > 0 and line[line.len - 1] == '\r') {
                line = line[0 .. line.len - 1];
            }
            if (line.len > 0) {
                const dup = st.alloc.dupe(u8, line) catch {
                    line_start = next_start;
                    continue;
                };
                new_lines.append(st.alloc, dup) catch {
                    st.alloc.free(dup);
                    line_start = next_start;
                    continue;
                };
            }
        }
        line_start = next_start;
    }

    const had_data = new_lines.items.len > 0;
    var next_appended = st.history_appended_count;
    if (do_reset) {
        for (st.history.items) |old| {
            if (old.len > 0) st.alloc.free(old);
        }
        st.history.clearRetainingCapacity();
        st.history.appendSlice(st.alloc, new_lines.items) catch {
            for (new_lines.items) |nl| st.alloc.free(nl);
        };
        next_appended = st.history.items.len;
    } else if (insert_before_unappended and st.history_appended_count < st.history.items.len) {
        const ins = @min(st.history_appended_count, st.history.items.len);
        if (st.history.insertSlice(st.alloc, ins, new_lines.items)) {
            next_appended = ins + new_lines.items.len;
        } else |_| {
            for (new_lines.items) |nl| st.alloc.free(nl);
            next_appended = ins;
        }
    } else {
        st.history.appendSlice(st.alloc, new_lines.items) catch {
            for (new_lines.items) |nl| st.alloc.free(nl);
        };
        next_appended = st.history.items.len;
    }

    var drop_n: usize = 0;
    if (max_size > 0 and st.history.items.len > max_size) {
        drop_n = st.history.items.len - max_size;
        for (st.history.items[0..drop_n]) |old| {
            if (old.len > 0) st.alloc.free(old);
        }
        const rem = st.history.items.len - drop_n;
        std.mem.copyForwards([]u8, st.history.items[0..rem], st.history.items[drop_n..]);
        st.history.items.len = rem;
    }
    if (replace_on_reset) {
        st.history_appended_count = next_appended -| drop_n;
    }
    return .{
        .new_offset = res.new_offset,
        .file_ino = res.file_ino,
        .reset = do_reset,
        .had_data = had_data,
    };
}

fn appendHistorySliceFile(alloc: std.mem.Allocator, path: []const u8, entries: []const []u8, from_idx: usize) ?sys.AppendLockedResult {
    if (path.len == 0) return null;
    if (from_idx >= entries.len) return .{ .written = 0, .pre_size = 0, .post_size = 0, .file_ino = 0 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    for (entries[from_idx..]) |e| {
        if (std.mem.indexOfScalar(u8, e, '\n') == null) {
            out.appendSlice(alloc, e) catch {};
            out.append(alloc, '\n') catch {};
        }
    }
    if (out.items.len == 0) return .{ .written = 0, .pre_size = 0, .post_size = 0, .file_ino = 0 };
    return sys.appendFileLocked(path, out.items);
}

fn writeHistoryFile(alloc: std.mem.Allocator, path: []const u8, entries: []const []u8) ?sys.WriteAtomicResult {
    if (path.len == 0) return null;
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

const compgen_builtin_names = [_][]const u8{
    "alias",    "bg",      "bind",    "break",    "builtin", "caller",
    "cd",       "command", "compgen", "complete", "compopt", "continue",
    "declare",  "dirs",    "echo",    "eval",     "exec",    "exit",
    "export",   "false",   "fc",      "fg",       "getopts", "hash",
    "history",  "jobs",    "kill",    "let",      "local",   "mapfile",
    "popd",     "printf",  "pushd",   "pwd",      "read",    "readarray",
    "readonly", "return",  "set",     "shift",    "shopt",   "source",
    "test",     "trap",    "true",    "type",     "typeset", "ulimit",
    "umask",    "unalias", "unset",   "wait",
};

// ---- Builtin Dispatch ----

pub fn isBuiltin(name: []const u8) bool {
    const names = [_][]const u8{
        ":",       ".",       "source",   "true",    "false",    "echo",
        "printf",  "read",    "trap",     "jobs",    "wait",     "fg",
        "bg",      "alias",   "unalias",  "history", "fc",       "declare",
        "typeset", "local",   "readonly", "shopt",   "mapfile",  "readarray",
        "command", "builtin", "type",     "compgen", "complete", "compopt",
        "getopts", "exec",    "bind",     "pushd",   "popd",     "dirs",
        "kill",    "umask",   "hash",     "caller",  "ulimit",   "let",
        "pwd",     "cd",      "export",   "unset",   "set",      "shift",
        "test",    "[",       "exit",     "return",  "break",    "continue",
        "eval",
    };
    for (names) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

pub fn runBuiltin(name: []const u8, args: []const []const u8, decl_assigns: []const ast.Assign, st: *ShellState) i32 {
    if (std.mem.eql(u8, name, ":") or std.mem.eql(u8, name, "true")) return 0;
    if (std.mem.eql(u8, name, "false")) return 1;
    if (std.mem.eql(u8, name, "echo")) return builtinEcho(args, st);
    if (std.mem.eql(u8, name, "printf")) return builtinPrintf(args, st);
    if (std.mem.eql(u8, name, "read")) return builtinRead(args, st);
    if (std.mem.eql(u8, name, "trap")) return builtinTrap(args, st);
    if (std.mem.eql(u8, name, "jobs")) return builtinJobs(st);
    if (std.mem.eql(u8, name, "wait")) return builtinWait(args, st);
    if (std.mem.eql(u8, name, "fg")) return builtinFg(args, st);
    if (std.mem.eql(u8, name, "bg")) return builtinBg(args, st);
    if (std.mem.eql(u8, name, "alias")) return builtinAlias(args, st);
    if (std.mem.eql(u8, name, "unalias")) return builtinUnalias(args, st);
    if (std.mem.eql(u8, name, "history")) return builtinHistory(args, st);
    if (std.mem.eql(u8, name, "fc")) return builtinFc(args, st);
    if (std.mem.eql(u8, name, "shopt")) return builtinShopt(args, st);
    if (std.mem.eql(u8, name, "source") or std.mem.eql(u8, name, ".")) return builtinSource(name, args, st);
    if (std.mem.eql(u8, name, "mapfile") or std.mem.eql(u8, name, "readarray")) return builtinMapfile(args, st);
    if (std.mem.eql(u8, name, "type")) return builtinType(args, st);
    if (std.mem.eql(u8, name, "command")) return builtinCommand(args, st);
    if (std.mem.eql(u8, name, "builtin")) return builtinBuiltin(args, st);
    if (std.mem.eql(u8, name, "compgen")) return builtinCompgen(args, st);
    if (std.mem.eql(u8, name, "complete")) return builtinComplete(args, st);
    if (std.mem.eql(u8, name, "compopt")) return builtinCompopt(args, st);
    if (std.mem.eql(u8, name, "getopts")) return builtinGetopts(args, st);
    if (std.mem.eql(u8, name, "bind")) return builtinBind(args, st);
    if (std.mem.eql(u8, name, "dirs")) return builtinDirs(args, st);
    if (std.mem.eql(u8, name, "pushd")) return builtinPushd(args, st);
    if (std.mem.eql(u8, name, "popd")) return builtinPopd(args, st);
    if (std.mem.eql(u8, name, "kill")) return builtinKill(args, st);
    if (std.mem.eql(u8, name, "umask")) return builtinUmask(args, st);
    if (std.mem.eql(u8, name, "hash")) return builtinHash(args, st);
    if (std.mem.eql(u8, name, "caller")) return builtinCaller(args, st);
    if (std.mem.eql(u8, name, "ulimit")) return builtinUlimit(args, st);
    if (std.mem.eql(u8, name, "let")) return builtinLet(args, st);
    if (std.mem.eql(u8, name, "declare") or std.mem.eql(u8, name, "typeset") or
        std.mem.eql(u8, name, "local") or std.mem.eql(u8, name, "readonly"))
    {
        return builtinDeclare(name, args, decl_assigns, st);
    }
    if (std.mem.eql(u8, name, "pwd")) return builtinPwd(args, st);
    if (std.mem.eql(u8, name, "cd")) return builtinCd(args, st);
    if (std.mem.eql(u8, name, "export")) return builtinExport(args, st);
    if (std.mem.eql(u8, name, "unset")) return builtinUnset(args, st);
    if (std.mem.eql(u8, name, "set")) return builtinSet(args, st);
    if (std.mem.eql(u8, name, "shift")) return builtinShift(args, st);
    if (std.mem.eql(u8, name, "test")) return builtinTest(args, false, st);
    if (std.mem.eql(u8, name, "[")) return builtinTest(args, true, st);
    if (std.mem.eql(u8, name, "exit")) return builtinExit(args, st);
    if (std.mem.eql(u8, name, "return")) return builtinReturn(args, st);
    if (std.mem.eql(u8, name, "break")) return builtinBreak(args, st);
    if (std.mem.eql(u8, name, "continue")) return builtinContinue(args, st);
    if (std.mem.eql(u8, name, "eval")) return builtinEval(args, st);
    if (std.mem.eql(u8, name, "exec")) return builtinExec(args, st);
    return 1;
}

// ---- echo ----

fn builtinEcho(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var newline = true;
    var interp = false;
    var start: usize = 1;
    while (start < args.len) {
        const a = args[start];
        if (a.len >= 2 and a[0] == '-') {
            var valid = true;
            for (a[1..]) |c| {
                if (c != 'n' and c != 'e' and c != 'E') {
                    valid = false;
                    break;
                }
            }
            if (!valid) break;
            for (a[1..]) |c| {
                if (c == 'n') newline = false else if (c == 'e') interp = true else if (c == 'E') interp = false;
            }
            start += 1;
        } else break;
    }

    var out: std.ArrayList(u8) = .empty;
    var stopped = false;
    var i = start;
    while (i < args.len) : (i += 1) {
        if (i > start) out.append(alloc, ' ') catch {};
        if (interp) {
            if (pushEchoEscaped(alloc, &out, args[i])) {
                stopped = true;
                break;
            }
        } else {
            out.appendSlice(alloc, args[i]) catch {};
        }
    }
    if (newline and !stopped) out.append(alloc, '\n') catch {};
    _ = sys.writeFd(1, out.items);
    return 0;
}

// ---- cd / pwd ----

fn resolveLogicalPath(alloc: std.mem.Allocator, base: []const u8, target: []const u8) []u8 {
    var combined: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, target, "/")) {
        combined.appendSlice(alloc, target) catch {};
    } else {
        combined.appendSlice(alloc, base) catch {};
        if (!std.mem.endsWith(u8, base, "/")) combined.append(alloc, '/') catch {};
        combined.appendSlice(alloc, target) catch {};
    }
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, combined.items, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0) parts.items.len -= 1;
        } else {
            parts.append(alloc, seg) catch {};
        }
    }
    if (parts.items.len == 0) return alloc.dupe(u8, "/") catch &.{};
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |p| {
        out.append(alloc, '/') catch {};
        out.appendSlice(alloc, p) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn builtinPwd(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var physical = false;
    var pi: usize = 1;
    while (pi < args.len) : (pi += 1) {
        if (std.mem.eql(u8, args[pi], "-P")) physical = true else if (std.mem.eql(u8, args[pi], "-L")) physical = false;
    }
    const cwd = if (!physical) blk: {
        const p = st.getVarAlloc(alloc, "PWD") orelse "";
        break :blk if (p.len > 0) p else sys.getcwdStr(alloc);
    } else sys.getcwdStr(alloc);
    sys.writeStdout(cwd);
    sys.writeStdout("\n");
    return 0;
}

fn builtinCd(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var physical = false;
    var i: usize = 1;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, a, "-") or !std.mem.startsWith(u8, a, "-")) break;
        var valid = true;
        for (a[1..]) |c| {
            if (c == 'P') physical = true else if (c == 'L') physical = false else if (c != 'e' and c != '@') {
                valid = false;
                break;
            }
        }
        if (!valid) {
            writeErrFmt(alloc, "bbshell: cd: {s}: invalid option\n", .{a});
            return 2;
        }
        i += 1;
    }

    const target: []const u8 = if (i >= args.len)
        (st.getVarAlloc(alloc, "HOME") orelse "")
    else if (std.mem.eql(u8, args[i], "-")) blk: {
        const old = st.getVarAlloc(alloc, "OLDPWD") orelse "";
        if (old.len == 0) {
            sys.writeStderr("bbshell: cd: OLDPWD not set\n");
            return 1;
        }
        sys.writeStdout(old);
        sys.writeStdout("\n");
        break :blk old;
    } else args[i];

    if (target.len == 0) {
        sys.writeStderr("bbshell: cd: HOME not set\n");
        return 1;
    }

    const prev = st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
    var resolved_target: []const u8 = target;
    var print_new_dir = false;

    if (!std.mem.startsWith(u8, target, "/") and !std.mem.startsWith(u8, target, "./") and
        !std.mem.startsWith(u8, target, "../") and !std.mem.eql(u8, target, ".") and !std.mem.eql(u8, target, ".."))
    {
        if (st.getVarAlloc(alloc, "CDPATH")) |cdpath| {
            if (cdpath.len > 0) {
                var it = std.mem.splitScalar(u8, cdpath, ':');
                while (it.next()) |entry| {
                    const cand: []const u8 = if (entry.len == 0)
                        target
                    else if (std.mem.endsWith(u8, entry, "/"))
                        (std.fmt.allocPrint(alloc, "{s}{s}", .{ entry, target }) catch continue)
                    else
                        (std.fmt.allocPrint(alloc, "{s}/{s}", .{ entry, target }) catch continue);
                    if (sys.statTest(cand, 2)) {
                        resolved_target = cand;
                        if (entry.len > 0) print_new_dir = true;
                        break;
                    }
                }
            }
        }
    }

    if (sys.chdir(resolved_target) != 0) {
        writeErrFmt(alloc, "bbshell: cd: {s}: No such file or directory\n", .{target});
        return 1;
    }
    if (prev.len > 0) st.setVar("OLDPWD", prev);
    const now = if (physical) sys.getcwdStr(alloc) else resolveLogicalPath(alloc, prev, resolved_target);
    if (now.len > 0) {
        st.setVar("PWD", now);
        if (print_new_dir) {
            sys.writeStdout(now);
            sys.writeStdout("\n");
        }
    }
    return 0;
}

// ---- export / unset ----

fn builtinExport(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var unexport = false;
    var print_mode = false;
    var i: usize = 1;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-") and args[i].len > 1) {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        for (fl[1..]) |c| {
            if (c == 'n') unexport = true else if (c == 'p') print_mode = true;
        }
        i += 1;
    }

    if (print_mode or (i >= args.len and !unexport)) {
        var names: std.ArrayList([]const u8) = .empty;
        var it = st.exported.keyIterator();
        while (it.next()) |k| names.append(alloc, k.*) catch {};
        sortStrSlice(names.items);
        for (names.items) |n| {
            if (st.getVarAlloc(alloc, n)) |v| {
                const q = formatDeclareQuote(alloc, v);
                writeOutFmt(alloc, "declare -x {s}={s}\n", .{ n, q });
            }
        }
        return 0;
    }

    while (i < args.len) : (i += 1) {
        const a = args[i];
        const eq = std.mem.indexOfScalar(u8, a, '=') orelse a.len;
        if (unexport) {
            const name = if (eq < a.len) a[0..eq] else a;
            if (eq < a.len) st.setVar(name, a[eq + 1 ..]);
            st.unexportVar(name);
        } else if (eq < a.len) {
            const append = eq >= 2 and a[eq - 1] == '+';
            const name = a[0..if (append) eq - 1 else eq];
            const val = a[eq + 1 ..];
            const final_val: []const u8 = if (st.isIntegerVar(name)) blk: {
                const rhs_n = exec.evalArithWord(val, st) catch 0;
                const n: i64 = if (append)
                    (exec.evalArithWord(st.getVarAlloc(alloc, name) orelse "0", st) catch 0) +% rhs_n
                else
                    rhs_n;
                break :blk std.fmt.allocPrint(alloc, "{d}", .{n}) catch "0";
            } else if (append) blk: {
                const cur = st.getVarAlloc(alloc, name) orelse "";
                break :blk std.fmt.allocPrint(alloc, "{s}{s}", .{ cur, val }) catch val;
            } else val;
            st.exportVar(name, final_val);
        } else {
            st.exportVar(a, null);
        }
    }
    return 0;
}

fn builtinUnset(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var rc: i32 = 0;
    var unset_nameref = false;
    var mode_func = false;
    var mode_var = false;
    var i: usize = 1;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, a, "-v")) {
            mode_var = true;
            mode_func = false;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-f")) {
            mode_func = true;
            mode_var = false;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-n")) {
            unset_nameref = true;
            i += 1;
            continue;
        }
        break;
    }

    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (mode_func) {
            if (st.funcs.fetchRemove(a)) |kv| {
                if (kv.key.len > 0) st.alloc.free(kv.key);
            }
            continue;
        }
        if (unset_nameref) {
            if (!st.unsetNamerefItself(a)) rc = 1;
            continue;
        }
        const lb = std.mem.indexOfScalar(u8, a, '[') orelse a.len;
        if (lb < a.len and a.len > lb + 1 and a[a.len - 1] == ']') {
            const name = a[0..lb];
            const sub = a[lb + 1 .. a.len - 1];
            if (st.isAssoc(name)) {
                const key = expandAssocKey(alloc, sub, st);
                if (!st.unsetElem(name, key, null)) rc = 1;
            } else {
                const idx = exec.evalArithWord(sub, st) catch 0;
                if (!st.unsetElem(name, sub, idx)) rc = 1;
            }
        } else if (!mode_var and !st.varIsSet(a) and st.funcs.contains(a)) {
            if (st.funcs.fetchRemove(a)) |kv| {
                if (kv.key.len > 0) st.alloc.free(kv.key);
            }
        } else {
            if (!st.unsetVarChecked(a)) rc = 1;
        }
    }
    return rc;
}

// ---- AST Pretty Formatting (for `declare -f`, `type`) ----

fn formatWordPartPretty(alloc: std.mem.Allocator, out: *std.ArrayList(u8), p: ast.WordPart) void {
    switch (p) {
        .literal => |s| out.appendSlice(alloc, s) catch {},
        .single_quoted => |s| {
            out.append(alloc, '\'') catch {};
            out.appendSlice(alloc, s) catch {};
            out.append(alloc, '\'') catch {};
        },
        .double_quoted => |inner| {
            out.append(alloc, '"') catch {};
            for (inner) |ip| formatWordPartPretty(alloc, out, ip);
            out.append(alloc, '"') catch {};
        },
        .param => |pm| {
            if (pm.subscript == null and pm.op == .plain) {
                out.append(alloc, '$') catch {};
                out.appendSlice(alloc, pm.name) catch {};
            } else {
                out.appendSlice(alloc, "${") catch {};
                out.appendSlice(alloc, pm.name) catch {};
                if (pm.subscript) |sub| {
                    out.append(alloc, '[') catch {};
                    out.appendSlice(alloc, sub) catch {};
                    out.append(alloc, ']') catch {};
                }
                out.append(alloc, '}') catch {};
            }
        },
        .cmd_subst => |body| {
            out.appendSlice(alloc, "$(") catch {};
            out.appendSlice(alloc, body) catch {};
            out.append(alloc, ')') catch {};
        },
        .arith_subst => |expr| {
            out.appendSlice(alloc, "$((") catch {};
            out.appendSlice(alloc, expr) catch {};
            out.appendSlice(alloc, "))") catch {};
        },
        .proc_subst => |ps| {
            out.appendSlice(alloc, if (ps.is_out) ">(" else "<(") catch {};
            out.appendSlice(alloc, ps.body) catch {};
            out.append(alloc, ')') catch {};
        },
    }
}

fn formatWordPretty(alloc: std.mem.Allocator, out: *std.ArrayList(u8), w: ast.Word) void {
    for (w.parts) |p| formatWordPartPretty(alloc, out, p);
}

fn formatRedirPretty(alloc: std.mem.Allocator, out: *std.ArrayList(u8), r: ast.Redir) void {
    if (r.fd_var) |vname| {
        out.append(alloc, '{') catch {};
        out.appendSlice(alloc, vname) catch {};
        out.append(alloc, '}') catch {};
    } else if (r.fd) |fd| {
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{fd}) catch "";
        out.appendSlice(alloc, s) catch {};
    }
    const op_s: []const u8 = switch (r.kind) {
        .read => "< ",
        .write => "> ",
        .clobber => ">| ",
        .append => ">> ",
        .read_write => "<> ",
        .dup_out => ">&",
        .dup_in => "<&",
        .heredoc => "<<",
        .herestring => "<<< ",
        .write_both => "&> ",
        .append_both => "&>> ",
    };
    out.appendSlice(alloc, op_s) catch {};
    formatWordPretty(alloc, out, r.target);
}

fn formatCmdInline(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cmd: *const ast.Cmd, indent: usize) void {
    switch (cmd.*) {
        .empty => out.append(alloc, ':') catch {},
        .simple => |s| {
            var first = true;
            for (s.assigns) |a| {
                if (!first) out.append(alloc, ' ') catch {};
                out.appendSlice(alloc, a.name) catch {};
                out.appendSlice(alloc, if (a.append) "+=" else "=") catch {};
                formatWordPretty(alloc, out, a.value);
                first = false;
            }
            for (s.words) |w| {
                if (!first) out.append(alloc, ' ') catch {};
                formatWordPretty(alloc, out, w);
                first = false;
            }
            for (s.decl_assigns) |da| {
                if (!first) out.append(alloc, ' ') catch {};
                out.appendSlice(alloc, da.name) catch {};
                out.appendSlice(alloc, if (da.append) "+=" else "=") catch {};
                formatWordPretty(alloc, out, da.value);
                first = false;
            }
            for (s.redirs) |r| {
                if (!first) out.append(alloc, ' ') catch {};
                formatRedirPretty(alloc, out, r);
                first = false;
            }
        },
        .pipeline => |pl| {
            if (pl.negated) out.appendSlice(alloc, "! ") catch {};
            for (pl.cmds, 0..) |c, idx| {
                if (idx > 0) out.appendSlice(alloc, " | ") catch {};
                formatCmdInline(alloc, out, c, indent);
            }
        },
        .list => |ls| {
            formatCmdInline(alloc, out, ls.first, indent);
            for (ls.rest) |item| {
                switch (item.op) {
                    .seq => {
                        out.appendSlice(alloc, ";\n") catch {};
                        out.appendNTimes(alloc, ' ', indent) catch {};
                        formatCmdInline(alloc, out, item.cmd, indent);
                    },
                    .and_op => {
                        out.appendSlice(alloc, " && ") catch {};
                        formatCmdInline(alloc, out, item.cmd, indent);
                    },
                    .or_op => {
                        out.appendSlice(alloc, " || ") catch {};
                        formatCmdInline(alloc, out, item.cmd, indent);
                    },
                }
            }
        },
        .group => |g| {
            out.appendSlice(alloc, "{ \n") catch {};
            out.appendNTimes(alloc, ' ', indent + 4) catch {};
            formatCmdInline(alloc, out, g.body, indent + 4);
            out.append(alloc, '\n') catch {};
            out.appendNTimes(alloc, ' ', indent) catch {};
            out.append(alloc, '}') catch {};
            for (g.redirs) |r| {
                out.append(alloc, ' ') catch {};
                formatRedirPretty(alloc, out, r);
            }
        },
        .subshell => |sh| {
            out.appendSlice(alloc, "( ") catch {};
            formatCmdInline(alloc, out, sh.body, indent);
            out.appendSlice(alloc, " )") catch {};
            for (sh.redirs) |r| {
                out.append(alloc, ' ') catch {};
                formatRedirPretty(alloc, out, r);
            }
        },
        .background => |inner| {
            formatCmdInline(alloc, out, inner, indent);
            out.appendSlice(alloc, " &") catch {};
        },
        .arith_cmd => |ac| {
            out.appendSlice(alloc, "(( ") catch {};
            out.appendSlice(alloc, ac.expr) catch {};
            out.appendSlice(alloc, " ))") catch {};
        },
        else => out.append(alloc, ':') catch {},
    }
}

fn formatFuncDef(alloc: std.mem.Allocator, name: []const u8, body: *const ast.Cmd) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(alloc, name) catch {};
    out.appendSlice(alloc, " () \n") catch {};
    switch (body.*) {
        .group => {
            formatCmdInline(alloc, &out, body, 0);
            out.append(alloc, '\n') catch {};
        },
        else => {
            out.appendSlice(alloc, "{ \n    ") catch {};
            formatCmdInline(alloc, &out, body, 4);
            out.appendSlice(alloc, "\n}\n") catch {};
        },
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

// ---- declare / typeset / local / readonly ----

fn needsAssocKeyQuote(k: []const u8) bool {
    if (k.len == 0) return true;
    if (k[0] == '~') return true;
    for (k) |c| {
        switch (c) {
            ' ', '\t', '\n', '\'', '"', '\\', '$', '`', '[', ']', '(', ')', '{', '}', ';', '&', '|', '<', '>', '*', '?', '!' => return true,
            else => {},
        }
    }
    return false;
}

fn printDeclareVar(alloc: std.mem.Allocator, name: []const u8, st: *const ShellState) bool {
    const cell = st.vars.get(name) orelse {
        if (sys.getenvOpt(alloc, name)) |ev| {
            const q = formatDeclareQuote(alloc, ev);
            writeOutFmt(alloc, "declare -x {s}={s}\n", .{ name, q });
            return true;
        }
        writeErrFmt(alloc, "bbshell: declare: {s}: not found\n", .{name});
        return false;
    };

    var flags_buf: [16]u8 = undefined;
    var flen: usize = 0;
    switch (cell.val) {
        .indexed => {
            flags_buf[flen] = 'a';
            flen += 1;
        },
        .assoc => {
            flags_buf[flen] = 'A';
            flen += 1;
        },
        .nameref => {
            flags_buf[flen] = 'n';
            flen += 1;
        },
        .scalar => {},
    }
    if (cell.integer) {
        flags_buf[flen] = 'i';
        flen += 1;
    }
    if (cell.lower) {
        flags_buf[flen] = 'l';
        flen += 1;
    }
    if (cell.upper) {
        flags_buf[flen] = 'u';
        flen += 1;
    }
    if (cell.readonly) {
        flags_buf[flen] = 'r';
        flen += 1;
    }
    if (cell.exported) {
        flags_buf[flen] = 'x';
        flen += 1;
    }

    var flag_full: [18]u8 = undefined;
    const flag_str: []const u8 = if (flen == 0) "--" else blk: {
        flag_full[0] = '-';
        @memcpy(flag_full[1 .. 1 + flen], flags_buf[0..flen]);
        break :blk flag_full[0 .. 1 + flen];
    };

    switch (cell.val) {
        .scalar => |s| {
            const q = formatDeclareQuote(alloc, s);
            writeOutFmt(alloc, "declare {s} {s}={s}\n", .{ flag_str, name, q });
        },
        .nameref => |t| {
            const q = formatDeclareQuote(alloc, t);
            writeOutFmt(alloc, "declare {s} {s}={s}\n", .{ flag_str, name, q });
        },
        .indexed => |arr| {
            var body: std.ArrayList(u8) = .empty;
            body.append(alloc, '(') catch {};
            if (arr.sparse) |m| {
                var keys: std.ArrayList(i64) = .empty;
                var it = m.keyIterator();
                while (it.next()) |k| keys.append(alloc, k.*) catch {};
                std.mem.sort(i64, keys.items, {}, std.sort.asc(i64));
                var first = true;
                for (keys.items) |k| {
                    if (m.get(k)) |v| {
                        if (!first) body.append(alloc, ' ') catch {};
                        var kb: [32]u8 = undefined;
                        const ks = std.fmt.bufPrint(&kb, "[{d}]=", .{k}) catch "";
                        body.appendSlice(alloc, ks) catch {};
                        body.appendSlice(alloc, formatDeclareQuote(alloc, v)) catch {};
                        first = false;
                    }
                }
            } else {
                for (arr.dense.items, 0..) |v, k| {
                    if (k > 0) body.append(alloc, ' ') catch {};
                    var kb: [32]u8 = undefined;
                    const ks = std.fmt.bufPrint(&kb, "[{d}]=", .{k}) catch "";
                    body.appendSlice(alloc, ks) catch {};
                    body.appendSlice(alloc, formatDeclareQuote(alloc, v)) catch {};
                }
            }
            body.append(alloc, ')') catch {};
            writeOutFmt(alloc, "declare {s} {s}={s}\n", .{ flag_str, name, body.items });
        },
        .assoc => |m| {
            var keys: std.ArrayList([]const u8) = .empty;
            var it = m.keyIterator();
            while (it.next()) |k| keys.append(alloc, k.*) catch {};
            sortStrSlice(keys.items);
            var body: std.ArrayList(u8) = .empty;
            body.append(alloc, '(') catch {};
            var first = true;
            for (keys.items) |k| {
                if (m.get(k)) |v| {
                    if (!first) body.append(alloc, ' ') catch {};
                    const kfmt: []const u8 = if (needsAssocKeyQuote(k)) formatDeclareQuote(alloc, k) else k;
                    body.append(alloc, '[') catch {};
                    body.appendSlice(alloc, kfmt) catch {};
                    body.appendSlice(alloc, "]=") catch {};
                    body.appendSlice(alloc, formatDeclareQuote(alloc, v)) catch {};
                    first = false;
                }
            }
            if (!first) body.append(alloc, ' ') catch {};
            body.append(alloc, ')') catch {};
            writeOutFmt(alloc, "declare {s} {s}={s}\n", .{ flag_str, name, body.items });
        },
    }
    return true;
}

fn builtinDeclare(cmd: []const u8, args: []const []const u8, decl_assigns: []const ast.Assign, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const is_local = std.mem.eql(u8, cmd, "local");
    if (is_local and st.scope_stack.items.len == 0) {
        sys.writeStderr("bbshell: local: can only be used in a function\n");
        return 1;
    }

    var flag_indexed = false;
    var flag_assoc = false;
    var flag_nameref = false;
    var flag_readonly = std.mem.eql(u8, cmd, "readonly");
    var flag_export = false;
    var flag_global = false;
    var flag_int = false;
    var flag_lower = false;
    var flag_upper = false;
    var clear_int = false;
    var clear_lower = false;
    var clear_upper = false;
    var clear_export = false;
    var flag_print = false;
    var flag_func_names = false;
    var flag_func_defs = false;

    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and (args[i][0] == '-' or args[i][0] == '+')) {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        const enable = fl[0] == '-';
        for (fl[1..]) |c| {
            if (enable) {
                switch (c) {
                    'a' => flag_indexed = true,
                    'A' => flag_assoc = true,
                    'n' => flag_nameref = true,
                    'r' => flag_readonly = true,
                    'x' => flag_export = true,
                    'g' => flag_global = true,
                    'i' => flag_int = true,
                    'l' => {
                        flag_lower = true;
                        flag_upper = false;
                    },
                    'u' => {
                        flag_upper = true;
                        flag_lower = false;
                    },
                    'p' => flag_print = true,
                    'F' => flag_func_names = true,
                    'f' => flag_func_defs = true,
                    else => {},
                }
            } else {
                switch (c) {
                    'i' => clear_int = true,
                    'l' => clear_lower = true,
                    'u' => clear_upper = true,
                    'x' => clear_export = true,
                    else => {},
                }
            }
        }
        i += 1;
    }

    if (flag_func_names or flag_func_defs) {
        var rc: i32 = 0;
        if (i >= args.len) {
            var names: std.ArrayList([]const u8) = .empty;
            var it = st.funcs.keyIterator();
            while (it.next()) |k| names.append(alloc, k.*) catch {};
            sortStrSlice(names.items);
            for (names.items) |n| {
                if (flag_func_names) {
                    writeOutFmt(alloc, "declare -f {s}\n", .{n});
                } else if (st.funcs.get(n)) |fb| {
                    sys.writeStdout(formatFuncDef(alloc, n, fb));
                }
            }
            return 0;
        }
        while (i < args.len) : (i += 1) {
            const fn_name = args[i];
            if (st.funcs.get(fn_name)) |fb| {
                if (flag_func_names) {
                    writeOutFmt(alloc, "{s}\n", .{fn_name});
                } else {
                    sys.writeStdout(formatFuncDef(alloc, fn_name, fb));
                }
            } else {
                rc = 1;
            }
        }
        return rc;
    }

    if (flag_print or (i >= args.len and decl_assigns.len == 0 and !is_local)) {
        var rc: i32 = 0;
        if (i >= args.len) {
            var names: std.ArrayList([]const u8) = .empty;
            var it = st.vars.iterator();
            while (it.next()) |e| {
                const cell = e.value_ptr.*;
                var keep = true;
                if (flag_indexed and cell.val != .indexed) keep = false;
                if (flag_assoc and cell.val != .assoc) keep = false;
                if (flag_nameref and cell.val != .nameref) keep = false;
                if (flag_int and !cell.integer) keep = false;
                if (flag_lower and !cell.lower) keep = false;
                if (flag_upper and !cell.upper) keep = false;
                if (flag_readonly and !cell.readonly) keep = false;
                if (flag_export and !cell.exported) keep = false;
                if (keep) names.append(alloc, e.key_ptr.*) catch {};
            }
            sortStrSlice(names.items);
            for (names.items) |n| _ = printDeclareVar(alloc, n, st);
            return 0;
        }
        while (i < args.len) : (i += 1) {
            if (!printDeclareVar(alloc, args[i], st)) rc = 1;
        }
        return rc;
    }

    const make_local = (is_local or ((std.mem.eql(u8, cmd, "declare") or std.mem.eql(u8, cmd, "typeset")) and st.scope_stack.items.len > 0)) and !flag_global;
    var rc: i32 = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (is_local and std.mem.eql(u8, arg, "-")) {
            st.saveLocalOpts();
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse arg.len;
        if (eq < arg.len) {
            const append = eq >= 2 and arg[eq - 1] == '+';
            const name = arg[0..if (append) eq - 1 else eq];
            const val = arg[eq + 1 ..];
            if (make_local) st.markLocal(name);
            if (flag_nameref) {
                if (!st.setNameref(name, val)) rc = 1;
                continue;
            }
            if (flag_indexed) {
                _ = st.declareIndexed(name);
            } else if (flag_assoc) {
                _ = st.declareAssoc(name);
            }
            if (clear_int or clear_lower or clear_upper) {
                st.clearVarAttrs(name, .{ .integer = clear_int, .lower = clear_lower, .upper = clear_upper });
            }
            if (flag_int or flag_lower or flag_upper) {
                st.setVarAttrs(name, .{ .integer = flag_int, .lower = flag_lower, .upper = flag_upper });
            }
            const ok = if (flag_int or st.isIntegerVar(name)) blk: {
                const rhs_n = exec.evalArithWord(val, st) catch 0;
                const final_n: i64 = if (append)
                    (exec.evalArithWord(st.getVarAlloc(alloc, name) orelse "0", st) catch 0) +% rhs_n
                else
                    rhs_n;
                const ns = std.fmt.allocPrint(alloc, "{d}", .{final_n}) catch "0";
                break :blk st.setVarChecked(name, ns);
            } else if (append) blk: {
                const cur = st.getVarAlloc(alloc, name) orelse "";
                const comb = std.fmt.allocPrint(alloc, "{s}{s}", .{ cur, val }) catch val;
                break :blk st.setVarChecked(name, comb);
            } else st.setVarChecked(name, val);
            if (!ok) rc = 1;
            if (clear_export) st.unexportVar(name);
            if (flag_export) st.exportVar(name, null);
            if (flag_readonly) st.setReadonly(name);
        } else {
            const lb = std.mem.indexOfScalar(u8, arg, '[') orelse arg.len;
            const name = if ((flag_indexed or flag_assoc) and lb > 0 and lb < arg.len and std.mem.endsWith(u8, arg, "]"))
                arg[0..lb]
            else
                arg;
            if (make_local) {
                st.markLocal(name);
                if (flag_indexed or flag_assoc or (!clear_int and !clear_lower and !clear_upper and !clear_export)) {
                    _ = st.unsetVarChecked(name);
                }
            }
            if (flag_indexed) {
                if (!st.declareIndexed(name)) rc = 1;
            } else if (flag_assoc) {
                if (!st.declareAssoc(name)) rc = 1;
            }
            if (clear_int or clear_lower or clear_upper) {
                st.clearVarAttrs(name, .{ .integer = clear_int, .lower = clear_lower, .upper = clear_upper });
            }
            if (flag_int or flag_lower or flag_upper) {
                st.setVarAttrs(name, .{ .integer = flag_int, .lower = flag_lower, .upper = flag_upper });
            }
            if (clear_export) st.unexportVar(name);
            if (flag_export) st.exportVar(name, null);
            if (flag_readonly) st.setReadonly(name);
        }
    }

    for (decl_assigns) |da| {
        if (make_local) st.markLocal(da.name);
        if (flag_assoc) {
            if (!st.declareAssoc(da.name)) {
                rc = 1;
                continue;
            }
        } else if (flag_indexed) {
            if (!st.declareIndexed(da.name)) {
                rc = 1;
                continue;
            }
        }
        if (clear_int or clear_lower or clear_upper) {
            st.clearVarAttrs(da.name, .{ .integer = clear_int, .lower = clear_lower, .upper = clear_upper });
        }
        if (flag_int or flag_lower or flag_upper) {
            st.setVarAttrs(da.name, .{ .integer = flag_int, .lower = flag_lower, .upper = flag_upper });
        }
        if (!exec.applyAssign(da, st)) rc = 1;
        if (clear_export) st.unexportVar(da.name);
        if (flag_export) st.exportVar(da.name, null);
        if (flag_readonly) st.setReadonly(da.name);
    }

    return rc;
}

// ---- set / shopt ----

fn padOptName(alloc: std.mem.Allocator, name: []const u8, width: usize) []u8 {
    const out_len = @max(name.len, width);
    const out = alloc.alloc(u8, out_len) catch return &.{};
    @memcpy(out[0..name.len], name);
    if (out_len > name.len) @memset(out[name.len..], ' ');
    return out;
}

fn collectSetOptNames(alloc: std.mem.Allocator, st: *const ShellState) [][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const builtins = [_][]const u8{
        "allexport", "errexit", "errtrace", "functrace", "noclobber",
        "noexec",    "noglob",  "nounset",  "pipefail",  "xtrace",
    };
    for (builtins) |b| names.append(alloc, b) catch {};
    var it = st.seto_extra.keyIterator();
    while (it.next()) |k| names.append(alloc, k.*) catch {};
    sortStrSlice(names.items);
    return names.toOwnedSlice(alloc) catch &.{};
}

pub fn getShoptVal(st: *const ShellState, name: []const u8) ?bool {
    if (std.mem.eql(u8, name, "nullglob")) return st.opt_nullglob;
    if (std.mem.eql(u8, name, "dotglob")) return st.opt_dotglob;
    if (std.mem.eql(u8, name, "nocaseglob")) return st.opt_nocaseglob;
    if (std.mem.eql(u8, name, "nocasematch")) return st.opt_nocasematch;
    if (std.mem.eql(u8, name, "lastpipe")) return st.opt_lastpipe;
    if (std.mem.eql(u8, name, "expand_aliases")) return st.opt_expand_aliases;
    if (std.mem.eql(u8, name, "extglob")) return st.opt_extglob;
    if (std.mem.eql(u8, name, "failglob")) return st.opt_failglob;
    return st.shopt_extra.get(name);
}

pub fn setShoptVal(st: *ShellState, name: []const u8, val: bool) bool {
    if (std.mem.eql(u8, name, "nullglob")) {
        st.opt_nullglob = val;
        return true;
    }
    if (std.mem.eql(u8, name, "dotglob")) {
        st.opt_dotglob = val;
        return true;
    }
    if (std.mem.eql(u8, name, "nocaseglob")) {
        st.opt_nocaseglob = val;
        return true;
    }
    if (std.mem.eql(u8, name, "nocasematch")) {
        st.opt_nocasematch = val;
        return true;
    }
    if (std.mem.eql(u8, name, "lastpipe")) {
        st.opt_lastpipe = val;
        return true;
    }
    if (std.mem.eql(u8, name, "expand_aliases")) {
        st.opt_expand_aliases = val;
        return true;
    }
    if (std.mem.eql(u8, name, "extglob")) {
        st.opt_extglob = val;
        return true;
    }
    if (std.mem.eql(u8, name, "failglob")) {
        st.opt_failglob = val;
        return true;
    }
    if (st.shopt_extra.getPtr(name)) |ptr| {
        ptr.* = val;
        return true;
    }
    return false;
}

pub fn getSetOptVal(st: *const ShellState, name: []const u8) ?bool {
    if (std.mem.eql(u8, name, "pipefail")) return st.pipefail;
    if (std.mem.eql(u8, name, "errexit")) return st.errexit;
    if (std.mem.eql(u8, name, "nounset")) return st.nounset;
    if (std.mem.eql(u8, name, "xtrace")) return st.xtrace;
    if (std.mem.eql(u8, name, "errtrace")) return st.errtrace;
    if (std.mem.eql(u8, name, "functrace")) return st.functrace;
    if (std.mem.eql(u8, name, "noexec")) return st.noexec;
    if (std.mem.eql(u8, name, "noclobber")) return st.noclobber;
    if (std.mem.eql(u8, name, "noglob")) return st.noglob;
    if (std.mem.eql(u8, name, "allexport")) return st.allexport;
    return st.seto_extra.get(name);
}

pub fn setSetOptVal(st: *ShellState, name: []const u8, val: bool) bool {
    if (std.mem.eql(u8, name, "pipefail")) {
        st.pipefail = val;
        return true;
    }
    if (std.mem.eql(u8, name, "errexit")) {
        st.errexit = val;
        return true;
    }
    if (std.mem.eql(u8, name, "nounset")) {
        st.nounset = val;
        return true;
    }
    if (std.mem.eql(u8, name, "xtrace")) {
        st.xtrace = val;
        return true;
    }
    if (std.mem.eql(u8, name, "errtrace")) {
        st.errtrace = val;
        return true;
    }
    if (std.mem.eql(u8, name, "functrace")) {
        st.functrace = val;
        return true;
    }
    if (std.mem.eql(u8, name, "noexec")) {
        st.noexec = val;
        return true;
    }
    if (std.mem.eql(u8, name, "noclobber")) {
        st.noclobber = val;
        return true;
    }
    if (std.mem.eql(u8, name, "noglob")) {
        st.noglob = val;
        return true;
    }
    if (std.mem.eql(u8, name, "allexport")) {
        st.allexport = val;
        return true;
    }
    if (std.mem.eql(u8, name, "history")) {
        if (st.seto_extra.getPtr("history")) |p| p.* = val else st.seto_extra.put("history", val) catch {};
        if (val and st.history.items.len == 0) {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            const hf = resolveHistfile(arena.allocator(), st);
            if (hf.len > 0) {
                const hs_raw = st.getVarAlloc(arena.allocator(), "HISTSIZE") orelse "1000";
                const hsz = std.fmt.parseInt(usize, std.mem.trim(u8, hs_raw, " \t\n\r"), 10) catch 1000;
                if (readHistoryLinesFrom(st, hf, 0, 0, hsz, false, false)) |rd| {
                    st.history_file_offset = rd.new_offset;
                    st.history_file_ino = rd.file_ino;
                    st.clearHistorySkip();
                    st.history_appended_count = st.history.items.len;
                    st.history_dirty = true;
                }
            }
        }
        return true;
    }
    if (std.mem.eql(u8, name, "emacs") and val) {
        if (st.seto_extra.getPtr("emacs")) |p| p.* = true;
        if (st.seto_extra.getPtr("vi")) |p| p.* = false;
        return true;
    }
    if (std.mem.eql(u8, name, "vi") and val) {
        if (st.seto_extra.getPtr("vi")) |p| p.* = true;
        if (st.seto_extra.getPtr("emacs")) |p| p.* = false;
        return true;
    }
    if (std.mem.eql(u8, name, "posix")) {
        if (st.seto_extra.getPtr("posix")) |p| p.* = val;
        if (val) {
            st.opt_expand_aliases = true;
        } else if (!st.interactive) {
            st.opt_expand_aliases = false;
        }
        return true;
    }
    if (st.seto_extra.getPtr(name)) |ptr| {
        ptr.* = val;
        return true;
    }
    return false;
}

fn printSetOptions(alloc: std.mem.Allocator, st: *const ShellState, reusable: bool) void {
    const names = collectSetOptNames(alloc, st);
    for (names) |n| {
        const on = getSetOptVal(st, n) orelse false;
        if (reusable) {
            const fl: []const u8 = if (on) "-o" else "+o";
            writeOutFmt(alloc, "set {s} {s}\n", .{ fl, n });
        } else {
            const st_s: []const u8 = if (on) "on" else "off";
            const padded = padOptName(alloc, n, 15);
            writeOutFmt(alloc, "{s}\t{s}\n", .{ padded, st_s });
        }
    }
}

fn builtinSet(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var i: usize = 1;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            st.setPositional(args[i + 1 ..]);
            return 0;
        }
        if (a.len > 1 and (a[0] == '-' or a[0] == '+')) {
            const enable = a[0] == '-';
            for (a[1..]) |c| {
                switch (c) {
                    'e' => st.errexit = enable,
                    'u' => st.nounset = enable,
                    'x' => st.xtrace = enable,
                    'E' => st.errtrace = enable,
                    'T' => st.functrace = enable,
                    'n' => st.noexec = enable,
                    'C' => st.noclobber = enable,
                    'f' => st.noglob = enable,
                    'a' => st.allexport = enable,
                    'o' => {
                        if (i + 1 < args.len) {
                            i += 1;
                            _ = setSetOptVal(st, args[i], enable);
                        } else {
                            printSetOptions(alloc, st, !enable);
                        }
                    },
                    else => {},
                }
            }
            i += 1;
            continue;
        }
        st.setPositional(args[i..]);
        return 0;
    }
    return 0;
}

fn builtinShopt(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var mode_set = false;
    var mode_unset = false;
    var mode_quiet = false;
    var mode_print = false;
    var mode_seto = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        for (fl[1..]) |c| {
            switch (c) {
                's' => mode_set = true,
                'u' => mode_unset = true,
                'q' => mode_quiet = true,
                'p' => mode_print = true,
                'o' => mode_seto = true,
                else => {
                    writeErrFmt(alloc, "bbshell: shopt: {s}: invalid option\n", .{fl});
                    return 2;
                },
            }
        }
        i += 1;
    }
    if (mode_set and mode_unset) {
        sys.writeStderr("bbshell: shopt: cannot set and unset shell options simultaneously\n");
        return 1;
    }

    if (i >= args.len) {
        const names = if (mode_seto) collectSetOptNames(alloc, st) else blk: {
            var ns: std.ArrayList([]const u8) = .empty;
            const core = [_][]const u8{
                "dotglob",  "expand_aliases", "extglob",     "failglob",
                "lastpipe", "nocaseglob",     "nocasematch", "nullglob",
            };
            for (core) |c| ns.append(alloc, c) catch {};
            var it = st.shopt_extra.keyIterator();
            while (it.next()) |k| ns.append(alloc, k.*) catch {};
            sortStrSlice(ns.items);
            break :blk ns.toOwnedSlice(alloc) catch &.{};
        };
        for (names) |n| {
            const on = (if (mode_seto) getSetOptVal(st, n) else getShoptVal(st, n)) orelse false;
            if (mode_set and !on) continue;
            if (mode_unset and on) continue;
            if (mode_quiet) continue;
            if (mode_print) {
                if (mode_seto) {
                    writeOutFmt(alloc, "set {s} {s}\n", .{ if (on) "-o" else "+o", n });
                } else {
                    writeOutFmt(alloc, "shopt {s} {s}\n", .{ if (on) "-s" else "-u", n });
                }
            } else {
                const width: usize = if (mode_seto) 15 else 20;
                const padded = padOptName(alloc, n, width);
                writeOutFmt(alloc, "{s}\t{s}\n", .{ padded, if (on) "on" else "off" });
            }
        }
        return 0;
    }

    var rc: i32 = 0;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (mode_set) {
            const ok = if (mode_seto) setSetOptVal(st, name, true) else setShoptVal(st, name, true);
            if (!ok) {
                writeErrFmt(alloc, "bbshell: shopt: {s}: invalid shell option name\n", .{name});
                rc = 1;
            }
        } else if (mode_unset) {
            const ok = if (mode_seto) setSetOptVal(st, name, false) else setShoptVal(st, name, false);
            if (!ok) {
                writeErrFmt(alloc, "bbshell: shopt: {s}: invalid shell option name\n", .{name});
                rc = 1;
            }
        } else {
            const val_opt = if (mode_seto) getSetOptVal(st, name) else getShoptVal(st, name);
            if (val_opt) |on| {
                if (!mode_quiet) {
                    if (mode_print) {
                        if (mode_seto) {
                            writeOutFmt(alloc, "set {s} {s}\n", .{ if (on) "-o" else "+o", name });
                        } else {
                            writeOutFmt(alloc, "shopt {s} {s}\n", .{ if (on) "-s" else "-u", name });
                        }
                    } else {
                        const width: usize = if (mode_seto) 15 else 20;
                        const padded = padOptName(alloc, name, width);
                        writeOutFmt(alloc, "{s}\t{s}\n", .{ padded, if (on) "on" else "off" });
                    }
                }
                if (!on) rc = 1;
            } else {
                writeErrFmt(alloc, "bbshell: shopt: {s}: invalid shell option name\n", .{name});
                rc = 1;
            }
        }
    }
    return rc;
}

// ---- PATH Lookup Helpers ----

fn findInPath(alloc: std.mem.Allocator, cmd: []const u8, st: *ShellState) ?[]u8 {
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        if (sys.statTest(cmd, 5) and !sys.statTest(cmd, 2)) {
            return alloc.dupe(u8, cmd) catch null;
        }
        return null;
    }
    const path_env = st.getVarAlloc(alloc, "PATH") orelse "";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const base = if (dir.len == 0) "." else dir;
        const full = if (std.mem.endsWith(u8, base, "/"))
            (std.fmt.allocPrint(alloc, "{s}{s}", .{ base, cmd }) catch continue)
        else
            (std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, cmd }) catch continue);
        if (sys.statTest(full, 5) and !sys.statTest(full, 2)) {
            return full;
        }
    }
    return null;
}

fn findAllInPath(alloc: std.mem.Allocator, cmd: []const u8, st: *ShellState) [][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        if (sys.statTest(cmd, 5) and !sys.statTest(cmd, 2)) {
            const d: []u8 = alloc.dupe(u8, cmd) catch &.{};
            out.append(alloc, d) catch {};
        }
        return out.toOwnedSlice(alloc) catch &.{};
    }
    const path_env = st.getVarAlloc(alloc, "PATH") orelse "";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const base = if (dir.len == 0) "." else dir;
        const full = if (std.mem.endsWith(u8, base, "/"))
            (std.fmt.allocPrint(alloc, "{s}{s}", .{ base, cmd }) catch continue)
        else
            (std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, cmd }) catch continue);
        if (sys.statTest(full, 5) and !sys.statTest(full, 2)) {
            out.append(alloc, full) catch {};
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

// ---- source / . ----

fn builtinSource(cmd_name: []const u8, args: []const []const u8, st: *ShellState) i32 {
    if (args.len < 2) {
        var arena = std.heap.ArenaAllocator.init(st.alloc);
        defer arena.deinit();
        writeErrFmt(arena.allocator(), "bbshell: {s}: filename argument required\n", .{cmd_name});
        return 2;
    }
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = args[1];
    const resolved: []const u8 = if (std.mem.indexOfScalar(u8, target, '/') != null)
        target
    else
        (findInPath(alloc, target, st) orelse target);

    const fd = sys.openRedir(resolved, 0);
    if (fd < 0) return 1;
    const content = sys.readAllFd(alloc, fd);
    _ = sys.bbshell_close(fd);

    const has_extra = args.len > 2;
    const saved_pos: [][]u8 = if (has_extra) st.savePositional() else &.{};
    if (has_extra) st.setPositional(args[2..]);

    const src_dup: []u8 = st.alloc.dupe(u8, resolved) catch &.{};
    st.source_stack.append(st.alloc, src_dup) catch {};
    st.syncBashSource();

    const code = exec.evalScriptStreaming(st, content);
    runReturnTrap(st);
    st.should_return = false;

    if (st.source_stack.items.len > 0) {
        const popped = st.source_stack.pop().?;
        if (popped.len > 0) st.alloc.free(popped);
    }
    st.syncBashSource();

    if (has_extra) st.restorePositional(saved_pos);
    return code;
}

pub fn sourceFile(path: []const u8, st: *ShellState) i32 {
    const argv = [_][]const u8{ "source", path };
    return builtinSource("source", &argv, st);
}

// ---- getopts ----

fn builtinGetopts(args: []const []const u8, st: *ShellState) i32 {
    if (args.len < 3) {
        sys.writeStderr("bbshell: getopts: usage: getopts optstring name [arg ...]\n");
        return 2;
    }
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const optspec = args[1];
    const var_name = args[2];
    const silent = optspec.len > 0 and optspec[0] == ':';

    var argv_list: std.ArrayList([]const u8) = .empty;
    if (args.len > 3) {
        for (args[3..]) |a| argv_list.append(alloc, a) catch {};
    } else {
        for (st.positional.items) |p| argv_list.append(alloc, p) catch {};
    }
    const argv = argv_list.items;

    const optind_s = st.getVarAlloc(alloc, "OPTIND") orelse "1";
    var optind = std.fmt.parseInt(usize, std.mem.trim(u8, optind_s, " \t\n\r"), 10) catch 1;
    if (optind == 0) optind = 1;
    const idx = optind - 1;

    if (idx >= argv.len) {
        st.setVar(var_name, "?");
        st.unsetVar("OPTARG");
        return 1;
    }
    const cur = argv[idx];
    if (std.mem.eql(u8, cur, "--")) {
        const next_s = std.fmt.allocPrint(alloc, "{d}", .{optind + 1}) catch "1";
        st.setVar("OPTIND", next_s);
        st.opt_char_pos = 0;
        st.setVar(var_name, "?");
        st.unsetVar("OPTARG");
        return 1;
    }
    if (cur.len < 2 or cur[0] != '-') {
        st.setVar(var_name, "?");
        st.unsetVar("OPTARG");
        return 1;
    }

    const cpos: usize = if (st.opt_char_pos == 0) 1 else @intCast(st.opt_char_pos);
    if (cpos >= cur.len) {
        st.setVar(var_name, "?");
        st.unsetVar("OPTARG");
        return 1;
    }
    const ch = cur[cpos];
    const ch_str = cur[cpos .. cpos + 1];

    const spec_start: usize = if (silent) 1 else 0;
    var found_pos: ?usize = null;
    var si = spec_start;
    while (si < optspec.len) : (si += 1) {
        if (optspec[si] != ':' and optspec[si] == ch) {
            found_pos = si;
            break;
        }
    }

    const fp = found_pos orelse {
        if (cpos + 1 < cur.len) {
            st.opt_char_pos = @intCast(cpos + 1);
        } else {
            const next_s = std.fmt.allocPrint(alloc, "{d}", .{optind + 1}) catch "1";
            st.setVar("OPTIND", next_s);
            st.opt_char_pos = 0;
        }
        st.setVar(var_name, "?");
        if (silent) {
            st.setVar("OPTARG", ch_str);
        } else {
            st.unsetVar("OPTARG");
            writeErrFmt(alloc, "bbshell: illegal option -- {s}\n", .{ch_str});
        }
        return 0;
    };

    const takes_arg = fp + 1 < optspec.len and optspec[fp + 1] == ':';
    if (takes_arg) {
        if (cpos + 1 < cur.len) {
            const arg_val = cur[cpos + 1 ..];
            const next_s = std.fmt.allocPrint(alloc, "{d}", .{optind + 1}) catch "1";
            st.setVar("OPTIND", next_s);
            st.opt_char_pos = 0;
            st.setVar(var_name, ch_str);
            st.setVar("OPTARG", arg_val);
            return 0;
        }
        if (idx + 1 < argv.len) {
            const arg_val = argv[idx + 1];
            const next_s = std.fmt.allocPrint(alloc, "{d}", .{optind + 2}) catch "1";
            st.setVar("OPTIND", next_s);
            st.opt_char_pos = 0;
            st.setVar(var_name, ch_str);
            st.setVar("OPTARG", arg_val);
            return 0;
        }
        const next_s = std.fmt.allocPrint(alloc, "{d}", .{optind + 1}) catch "1";
        st.setVar("OPTIND", next_s);
        st.opt_char_pos = 0;
        if (silent) {
            st.setVar(var_name, ":");
            st.setVar("OPTARG", ch_str);
        } else {
            st.setVar(var_name, "?");
            st.unsetVar("OPTARG");
            writeErrFmt(alloc, "bbshell: option requires an argument -- {s}\n", .{ch_str});
        }
        return 0;
    }

    if (cpos + 1 < cur.len) {
        st.opt_char_pos = @intCast(cpos + 1);
    } else {
        const next_s = std.fmt.allocPrint(alloc, "{d}", .{optind + 1}) catch "1";
        st.setVar("OPTIND", next_s);
        st.opt_char_pos = 0;
    }
    st.setVar(var_name, ch_str);
    st.unsetVar("OPTARG");
    return 0;
}

// ---- mapfile / readarray ----

fn builtinMapfile(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var strip_nl = false;
    var delim: u8 = '\n';
    var origin: ?i64 = null;
    var max_count: ?usize = null;
    var skip_count: usize = 0;
    var read_fd: i32 = 0;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, fl, "-t")) {
            strip_nl = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-d") and i + 1 < args.len) {
            i += 1;
            const ds = args[i];
            delim = if (ds.len == 0) 0 else ds[0];
            i += 1;
        } else if (std.mem.eql(u8, fl, "-O") and i + 1 < args.len) {
            i += 1;
            origin = std.fmt.parseInt(i64, args[i], 10) catch 0;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-u") and i + 1 < args.len) {
            i += 1;
            read_fd = @truncate(std.fmt.parseInt(i64, args[i], 10) catch 0);
            i += 1;
        } else if (std.mem.eql(u8, fl, "-n") and i + 1 < args.len) {
            i += 1;
            const n = std.fmt.parseInt(usize, args[i], 10) catch 0;
            if (n > 0) max_count = n;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-s") and i + 1 < args.len) {
            i += 1;
            skip_count = std.fmt.parseInt(usize, args[i], 10) catch 0;
            i += 1;
        } else {
            i += 1;
        }
    }

    const arr_name = if (i < args.len) args[i] else "MAPFILE";
    var lines: std.ArrayList([]const u8) = .empty;
    var skipped: usize = 0;
    var ch: [1]u8 = undefined;
    while (true) {
        if (max_count) |lim| {
            if (lines.items.len >= lim) break;
        }
        var line: std.ArrayList(u8) = .empty;
        var got_any = false;
        while (true) {
            const n = sys.readFd(read_fd, &ch);
            if (n <= 0) break;
            got_any = true;
            const b = ch[0];
            if (b == delim) {
                if (!strip_nl) line.append(alloc, delim) catch {};
                break;
            }
            line.append(alloc, b) catch {};
        }
        if (!got_any) break;
        if (skipped < skip_count) {
            skipped += 1;
            continue;
        }
        lines.append(alloc, line.toOwnedSlice(alloc) catch &.{}) catch {};
    }

    if (origin) |orig| {
        if (!st.declareIndexed(arr_name)) return 1;
        var idx = orig;
        for (lines.items) |item| {
            if (!st.setIndexedElem(arr_name, idx, item, false)) return 1;
            idx += 1;
        }
        return 0;
    }
    if (!st.setIndexedArray(arr_name, lines.items)) return 1;
    return 0;
}

// ---- type / command / builtin ----

fn describeOneType(
    alloc: std.mem.Allocator,
    name: []const u8,
    brief: bool,
    path_only: bool,
    force_path: bool,
    show_all: bool,
    no_func: bool,
    st: *ShellState,
) bool {
    var found = false;
    const check_aliases = st.interactive or st.opt_expand_aliases;
    if (!force_path) {
        if (check_aliases) {
            if (st.aliases.get(name)) |aval| {
                found = true;
                if (brief) {
                    sys.writeStdout("alias\n");
                } else if (!path_only) {
                    writeOutFmt(alloc, "{s} is aliased to `{s}'\n", .{ name, aval });
                }
                if (!show_all) return true;
            }
        }
        if (exec.isShellKeyword(name)) {
            found = true;
            if (brief) {
                sys.writeStdout("keyword\n");
            } else if (!path_only) {
                writeOutFmt(alloc, "{s} is a shell keyword\n", .{name});
            }
            if (!show_all) return true;
        }
        if (!no_func) {
            if (st.funcs.get(name)) |fbody| {
                found = true;
                if (brief) {
                    sys.writeStdout("function\n");
                } else if (!path_only) {
                    writeOutFmt(alloc, "{s} is a function\n", .{name});
                    sys.writeStdout(formatFuncDef(alloc, name, fbody));
                }
                if (!show_all) return true;
            }
        }
        if (isBuiltin(name)) {
            found = true;
            if (brief) {
                sys.writeStdout("builtin\n");
            } else if (!path_only) {
                writeOutFmt(alloc, "{s} is a shell builtin\n", .{name});
            }
            if (!show_all) return true;
        }
        if (!show_all and std.mem.indexOfScalar(u8, name, '/') == null) {
            if (st.cmd_hash.get(name)) |he| {
                if (brief) {
                    sys.writeStdout("file\n");
                } else if (path_only) {
                    writeOutFmt(alloc, "{s}\n", .{he.path});
                } else {
                    writeOutFmt(alloc, "{s} is hashed ({s})\n", .{ name, he.path });
                }
                return true;
            }
        }
    }
    if (show_all) {
        const paths = findAllInPath(alloc, name, st);
        for (paths) |p| {
            found = true;
            if (brief) {
                sys.writeStdout("file\n");
            } else if (path_only or force_path) {
                writeOutFmt(alloc, "{s}\n", .{p});
            } else {
                writeOutFmt(alloc, "{s} is {s}\n", .{ name, p });
            }
        }
    } else if (findInPath(alloc, name, st)) |p| {
        found = true;
        if (brief) {
            sys.writeStdout("file\n");
        } else if (path_only or force_path) {
            writeOutFmt(alloc, "{s}\n", .{p});
        } else {
            writeOutFmt(alloc, "{s} is {s}\n", .{ name, p });
        }
    }
    return found;
}

fn builtinType(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var brief = false;
    var path_only = false;
    var force_path = false;
    var show_all = false;
    var no_func = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        for (fl[1..]) |c| {
            switch (c) {
                't' => brief = true,
                'p' => path_only = true,
                'P' => force_path = true,
                'a' => show_all = true,
                'f' => no_func = true,
                else => {
                    writeErrFmt(alloc, "bbshell: type: {s}: invalid option\n", .{fl});
                    return 2;
                },
            }
        }
        i += 1;
    }

    var rc: i32 = 0;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (!describeOneType(alloc, name, brief, path_only, force_path, show_all, no_func, st)) {
            if (!brief and !path_only and !force_path) {
                writeErrFmt(alloc, "bbshell: type: {s}: not found\n", .{name});
            }
            rc = 1;
        }
    }
    return rc;
}

fn builtinCommand(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var verify_short = false;
    var verify_long = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        for (fl[1..]) |c| {
            if (c == 'v') {
                verify_short = true;
                verify_long = false;
            } else if (c == 'V') {
                verify_long = true;
                verify_short = false;
            } else if (c == 'p') {}
        }
        i += 1;
    }
    if (i >= args.len) return 0;

    if (verify_long) {
        var rc: i32 = 0;
        while (i < args.len) : (i += 1) {
            const name = args[i];
            if (!describeOneType(alloc, name, false, false, false, false, false, st)) {
                writeErrFmt(alloc, "bbshell: command: {s}: not found\n", .{name});
                rc = 1;
            }
        }
        return rc;
    }
    if (verify_short) {
        var rc: i32 = 0;
        const check_aliases = st.interactive or st.opt_expand_aliases;
        while (i < args.len) : (i += 1) {
            const name = args[i];
            if (check_aliases) {
                if (st.aliases.get(name)) |aval| {
                    writeOutFmt(alloc, "alias {s}='{s}'\n", .{ name, aval });
                    continue;
                }
            }
            if (exec.isShellKeyword(name) or isBuiltin(name) or st.funcs.contains(name)) {
                writeOutFmt(alloc, "{s}\n", .{name});
            } else if (std.mem.indexOfScalar(u8, name, '/') == null and st.cmd_hash.contains(name)) {
                const he = st.cmd_hash.get(name).?;
                writeOutFmt(alloc, "{s}\n", .{he.path});
            } else if (findInPath(alloc, name, st)) |p| {
                writeOutFmt(alloc, "{s}\n", .{p});
            } else {
                rc = 1;
            }
        }
        return rc;
    }

    const sub_args = args[i..];
    if (isBuiltin(sub_args[0])) {
        return runBuiltin(sub_args[0], sub_args, &.{}, st);
    }
    const pid = sys.bbshell_fork();
    if (pid < 0) return 1;
    if (pid == 0) {
        sys.bbshell_reset_child_signals();
        const ec = sys.execArgv(st.alloc, sub_args);
        sys.bbshell_exit_now(ec);
    }
    const status = sys.bbshell_waitpid(pid);
    return if (status < 0) 1 else status;
}

fn builtinBuiltin(args: []const []const u8, st: *ShellState) i32 {
    if (args.len < 2) return 0;
    const sub = args[1..];
    if (!isBuiltin(sub[0])) {
        var arena = std.heap.ArenaAllocator.init(st.alloc);
        defer arena.deinit();
        writeErrFmt(arena.allocator(), "bbshell: builtin: {s}: not a shell builtin\n", .{sub[0]});
        return 1;
    }
    return runBuiltin(sub[0], sub, &.{}, st);
}

// ---- compgen / complete / compopt / runCompFunc ----

fn isValidCompOption(opt: []const u8) bool {
    const valid = [_][]const u8{
        "bashdefault", "default", "dirnames", "filenames",
        "noquote",     "nosort",  "nospace",  "plusdirs",
    };
    for (valid) |v| if (std.mem.eql(u8, opt, v)) return true;
    return false;
}

fn builtinCompgen(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var wordlist: ?[]const u8 = null;
    var filterpat: ?[]const u8 = null;
    var out_var: ?[]const u8 = null;
    var pre_str: []const u8 = "";
    var suf_str: []const u8 = "";
    var want_files = false;
    var want_dirs = false;
    var want_builtins = false;
    var want_vars = false;
    var want_aliases = false;
    var want_funcs = false;
    var want_cmds = false;
    var want_keywords = false;
    var want_shopt = false;
    var want_setopt = false;

    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, fl, "-W") and i + 1 < args.len) {
            wordlist = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, fl, "-P") and i + 1 < args.len) {
            pre_str = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, fl, "-S") and i + 1 < args.len) {
            suf_str = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, fl, "-X") and i + 1 < args.len) {
            filterpat = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, fl, "-V") and i + 1 < args.len) {
            const vn = args[i + 1];
            if (!isValidIdent(vn)) {
                writeErrFmt(alloc, "bbshell: compgen: `{s}': not a valid identifier\n", .{vn});
                return 1;
            }
            out_var = vn;
            i += 2;
        } else if (std.mem.eql(u8, fl, "-o") and i + 1 < args.len) {
            const opt = args[i + 1];
            if (!isValidCompOption(opt)) {
                writeErrFmt(alloc, "bbshell: compgen: {s}: invalid option name\n", .{opt});
                return 2;
            }
            i += 2;
        } else if ((std.mem.eql(u8, fl, "-G") or std.mem.eql(u8, fl, "-F") or std.mem.eql(u8, fl, "-C")) and i + 1 < args.len) {
            i += 2;
        } else if (std.mem.eql(u8, fl, "-f")) {
            want_files = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-d")) {
            want_dirs = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-b")) {
            want_builtins = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-v")) {
            want_vars = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-a")) {
            want_aliases = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-c")) {
            want_cmds = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-k")) {
            want_keywords = true;
            i += 1;
        } else if (std.mem.eql(u8, fl, "-e") or std.mem.eql(u8, fl, "-g") or std.mem.eql(u8, fl, "-j") or
            std.mem.eql(u8, fl, "-s") or std.mem.eql(u8, fl, "-u"))
        {
            i += 1;
        } else if (std.mem.eql(u8, fl, "-A") and i + 1 < args.len) {
            const act = args[i + 1];
            if (std.mem.eql(u8, act, "file")) want_files = true else if (std.mem.eql(u8, act, "directory")) want_dirs = true else if (std.mem.eql(u8, act, "builtin") or std.mem.eql(u8, act, "enabled") or std.mem.eql(u8, act, "helptopic")) want_builtins = true else if (std.mem.eql(u8, act, "variable") or std.mem.eql(u8, act, "export") or std.mem.eql(u8, act, "arrayvar")) want_vars = true else if (std.mem.eql(u8, act, "alias")) want_aliases = true else if (std.mem.eql(u8, act, "function")) want_funcs = true else if (std.mem.eql(u8, act, "command")) want_cmds = true else if (std.mem.eql(u8, act, "keyword")) want_keywords = true else if (std.mem.eql(u8, act, "shopt")) want_shopt = true else if (std.mem.eql(u8, act, "setopt")) want_setopt = true else if (std.mem.eql(u8, act, "binding") or std.mem.eql(u8, act, "disabled") or std.mem.eql(u8, act, "group") or
                std.mem.eql(u8, act, "hostname") or std.mem.eql(u8, act, "job") or std.mem.eql(u8, act, "running") or
                std.mem.eql(u8, act, "service") or std.mem.eql(u8, act, "signal") or std.mem.eql(u8, act, "stopped") or
                std.mem.eql(u8, act, "user"))
            {} else {
                writeErrFmt(alloc, "bbshell: compgen: {s}: invalid action name\n", .{act});
                return 2;
            }
            i += 2;
        } else {
            writeErrFmt(alloc, "bbshell: compgen: {s}: invalid option\n", .{fl});
            return 2;
        }
    }

    const prefix = if (i < args.len) args[i] else "";
    var out: std.ArrayList([]const u8) = .empty;
    const ifs = st.ifsAlloc(alloc);

    if (wordlist) |wl| {
        for (splitIfs(alloc, wl, ifs)) |w| {
            if (std.mem.startsWith(u8, w, prefix)) out.append(alloc, w) catch {};
        }
    }
    if (want_shopt) {
        var ns: std.ArrayList([]const u8) = .empty;
        const core = [_][]const u8{
            "dotglob",  "expand_aliases", "extglob",     "failglob",
            "lastpipe", "nocaseglob",     "nocasematch", "nullglob",
        };
        for (core) |c| ns.append(alloc, c) catch {};
        var it = st.shopt_extra.keyIterator();
        while (it.next()) |k| ns.append(alloc, k.*) catch {};
        sortStrSlice(ns.items);
        for (ns.items) |n| {
            if (std.mem.startsWith(u8, n, prefix)) out.append(alloc, n) catch {};
        }
    }
    if (want_setopt) {
        for (collectSetOptNames(alloc, st)) |n| {
            if (std.mem.startsWith(u8, n, prefix)) out.append(alloc, n) catch {};
        }
    }
    if (want_builtins or want_cmds) {
        for (compgen_builtin_names) |b| {
            if (std.mem.startsWith(u8, b, prefix)) out.append(alloc, b) catch {};
        }
    }
    if (want_aliases or want_cmds) {
        var aks: std.ArrayList([]const u8) = .empty;
        var it = st.aliases.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, prefix)) aks.append(alloc, k.*) catch {};
        }
        sortStrSlice(aks.items);
        for (aks.items) |k| out.append(alloc, k) catch {};
    }
    if (want_funcs or want_cmds) {
        var it = st.funcs.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, prefix)) out.append(alloc, k.*) catch {};
        }
    }
    if (want_keywords or want_cmds) {
        const kws = [_][]const u8{
            "if", "then", "else", "elif", "fi", "for",      "while",  "until",
            "do", "done", "case", "esac", "in", "function", "coproc",
        };
        for (kws) |kw| {
            if (std.mem.startsWith(u8, kw, prefix)) out.append(alloc, kw) catch {};
        }
    }
    if (want_cmds) {
        const path_env = st.getVarAlloc(alloc, "PATH") orelse "";
        var pit = std.mem.splitScalar(u8, path_env, ':');
        while (pit.next()) |dir| {
            if (dir.len == 0) continue;
            for (sys.listDirEntries(alloc, dir)) |ent| {
                if (std.mem.endsWith(u8, ent, "/")) continue;
                if (std.mem.startsWith(u8, ent, prefix)) out.append(alloc, ent) catch {};
            }
        }
    }
    if (want_vars) {
        var it = st.vars.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, prefix)) out.append(alloc, k.*) catch {};
        }
    }
    if (want_files or want_dirs) {
        const slash = std.mem.lastIndexOfScalar(u8, prefix, '/');
        const dir_pre = if (slash) |sp| prefix[0 .. sp + 1] else "";
        const base_pre = if (slash) |sp| prefix[sp + 1 ..] else prefix;
        const lookup = if (dir_pre.len == 0) "." else dir_pre;
        for (sys.listDirEntries(alloc, lookup)) |ent| {
            const is_d = std.mem.endsWith(u8, ent, "/");
            const clean = if (is_d) ent[0 .. ent.len - 1] else ent;
            if (want_dirs and !is_d) continue;
            if (!std.mem.startsWith(u8, base_pre, ".") and std.mem.startsWith(u8, clean, ".")) continue;
            if (std.mem.startsWith(u8, clean, base_pre)) {
                const full = std.fmt.allocPrint(alloc, "{s}{s}", .{ dir_pre, clean }) catch continue;
                out.append(alloc, full) catch {};
            }
        }
    }

    var filtered: std.ArrayList([]const u8) = .empty;
    const mopts: pattern.MatchOpts = .{ .nocase = false, .extglob = st.opt_extglob };
    for (out.items) |item| {
        if (filterpat) |fp| {
            if (std.mem.startsWith(u8, fp, "!")) {
                if (!pattern.matchPatternWith(fp[1..], item, mopts)) continue;
            } else {
                if (pattern.matchPatternWith(fp, item, mopts)) continue;
            }
        }
        const entry = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ pre_str, item, suf_str }) catch continue;
        filtered.append(alloc, entry) catch {};
    }

    if (out_var) |vn| {
        _ = st.setIndexedArray(vn, filtered.items);
        return if (filtered.items.len == 0) 1 else 0;
    }
    if (filtered.items.len == 0) return 1;
    for (filtered.items) |item| {
        sys.writeStdout(item);
        sys.writeStdout("\n");
    }
    return 0;
}

fn pushCompSingleQuoted(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) void {
    out.append(alloc, '\'') catch {};
    for (s) |c| {
        if (c == '\'') out.appendSlice(alloc, "'\\''") catch {} else out.append(alloc, c) catch {};
    }
    out.append(alloc, '\'') catch {};
}

fn formatCompSpec(alloc: std.mem.Allocator, k: []const u8, spec: *const CompSpec) []u8 {
    var line: std.ArrayList(u8) = .empty;
    line.appendSlice(alloc, "complete") catch {};

    const opts: [][]u8 = alloc.dupe([]u8, spec.options.items) catch &.{};
    sortMutStrSlice(opts);
    for (opts) |o| {
        line.appendSlice(alloc, " -o ") catch {};
        line.appendSlice(alloc, o) catch {};
    }

    const flags: []u8 = alloc.dupe(u8, spec.short_flags.items) catch &.{};
    std.mem.sort(u8, flags, {}, std.sort.asc(u8));
    for (flags) |f| {
        line.appendSlice(alloc, " -") catch {};
        line.append(alloc, f) catch {};
    }

    for (spec.actions.items) |act| {
        line.appendSlice(alloc, " -A ") catch {};
        line.appendSlice(alloc, act) catch {};
    }
    if (spec.globpat) |g| {
        line.appendSlice(alloc, " -G ") catch {};
        pushCompSingleQuoted(alloc, &line, g);
    }
    if (spec.wordlist) |w| {
        line.appendSlice(alloc, " -W ") catch {};
        pushCompSingleQuoted(alloc, &line, w);
    }
    if (spec.func_name) |f| {
        line.appendSlice(alloc, " -F ") catch {};
        line.appendSlice(alloc, f) catch {};
    }
    if (spec.command) |c| {
        line.appendSlice(alloc, " -C ") catch {};
        pushCompSingleQuoted(alloc, &line, c);
    }
    if (spec.filterpat) |x| {
        line.appendSlice(alloc, " -X ") catch {};
        pushCompSingleQuoted(alloc, &line, x);
    }
    if (spec.prefix) |p| {
        line.appendSlice(alloc, " -P ") catch {};
        pushCompSingleQuoted(alloc, &line, p);
    }
    if (spec.suffix) |s| {
        line.appendSlice(alloc, " -S ") catch {};
        pushCompSingleQuoted(alloc, &line, s);
    }
    if (k.len == 0) {
        line.appendSlice(alloc, " -D\n") catch {};
    } else if (std.mem.eql(u8, k, "\x01E")) {
        line.appendSlice(alloc, " -E\n") catch {};
    } else {
        line.append(alloc, ' ') catch {};
        line.appendSlice(alloc, k) catch {};
        line.append(alloc, '\n') catch {};
    }
    return line.toOwnedSlice(alloc) catch &.{};
}

fn addUniqueStr(alloc: std.mem.Allocator, list: *std.ArrayList([]u8), s: []const u8) void {
    for (list.items) |x| if (std.mem.eql(u8, x, s)) return;
    const d: []u8 = if (s.len > 0) (alloc.dupe(u8, s) catch return) else &.{};
    list.append(alloc, d) catch {};
}

fn addUniqueU8(alloc: std.mem.Allocator, list: *std.ArrayList(u8), b: u8) void {
    for (list.items) |x| if (x == b) return;
    list.append(alloc, b) catch {};
}

fn printAllCompletions(alloc: std.mem.Allocator, st: *const ShellState) void {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = st.completions.keyIterator();
    while (it.next()) |k| keys.append(alloc, k.*) catch {};
    sortStrSlice(keys.items);
    for (keys.items) |k| {
        if (st.completions.getPtr(k)) |sp| {
            sys.writeStdout(formatCompSpec(alloc, k, sp));
        }
    }
}

fn builtinComplete(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (args.len <= 1) {
        printAllCompletions(alloc, st);
        return 0;
    }

    var spec = CompSpec{};
    var remove_mode = false;
    var print_mode = false;
    var is_default_spec = false;
    var is_empty_spec = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, fl, "-W") or std.mem.eql(u8, fl, "-F") or std.mem.eql(u8, fl, "-o") or
            std.mem.eql(u8, fl, "-A") or std.mem.eql(u8, fl, "-G") or std.mem.eql(u8, fl, "-C") or
            std.mem.eql(u8, fl, "-X") or std.mem.eql(u8, fl, "-P") or std.mem.eql(u8, fl, "-S"))
        {
            if (i + 1 >= args.len) {
                writeErrFmt(alloc, "bbshell: complete: {s}: option requires an argument\n", .{fl});
                return 2;
            }
            const val = args[i + 1];
            const val_dup: []u8 = if (val.len > 0) (alloc.dupe(u8, val) catch &.{}) else &.{};
            if (std.mem.eql(u8, fl, "-W")) spec.wordlist = val_dup else if (std.mem.eql(u8, fl, "-F")) spec.func_name = val_dup else if (std.mem.eql(u8, fl, "-G")) spec.globpat = val_dup else if (std.mem.eql(u8, fl, "-C")) spec.command = val_dup else if (std.mem.eql(u8, fl, "-X")) spec.filterpat = val_dup else if (std.mem.eql(u8, fl, "-P")) spec.prefix = val_dup else if (std.mem.eql(u8, fl, "-S")) spec.suffix = val_dup else if (std.mem.eql(u8, fl, "-A")) {
                if (std.mem.eql(u8, val, "alias")) addUniqueU8(alloc, &spec.short_flags, 'a') else if (std.mem.eql(u8, val, "builtin")) addUniqueU8(alloc, &spec.short_flags, 'b') else if (std.mem.eql(u8, val, "command")) addUniqueU8(alloc, &spec.short_flags, 'c') else if (std.mem.eql(u8, val, "directory")) {
                    addUniqueU8(alloc, &spec.short_flags, 'd');
                    spec.dirs = true;
                } else if (std.mem.eql(u8, val, "export")) addUniqueU8(alloc, &spec.short_flags, 'e') else if (std.mem.eql(u8, val, "file")) {
                    addUniqueU8(alloc, &spec.short_flags, 'f');
                    spec.files = true;
                } else if (std.mem.eql(u8, val, "group")) addUniqueU8(alloc, &spec.short_flags, 'g') else if (std.mem.eql(u8, val, "job")) addUniqueU8(alloc, &spec.short_flags, 'j') else if (std.mem.eql(u8, val, "keyword")) addUniqueU8(alloc, &spec.short_flags, 'k') else if (std.mem.eql(u8, val, "service")) addUniqueU8(alloc, &spec.short_flags, 's') else if (std.mem.eql(u8, val, "user")) addUniqueU8(alloc, &spec.short_flags, 'u') else if (std.mem.eql(u8, val, "variable")) addUniqueU8(alloc, &spec.short_flags, 'v') else if (std.mem.eql(u8, val, "arrayvar") or std.mem.eql(u8, val, "binding") or
                    std.mem.eql(u8, val, "disabled") or std.mem.eql(u8, val, "enabled") or
                    std.mem.eql(u8, val, "function") or std.mem.eql(u8, val, "helptopic") or
                    std.mem.eql(u8, val, "hostname") or std.mem.eql(u8, val, "running") or
                    std.mem.eql(u8, val, "setopt") or std.mem.eql(u8, val, "shopt") or
                    std.mem.eql(u8, val, "signal") or std.mem.eql(u8, val, "stopped"))
                {
                    addUniqueStr(alloc, &spec.actions, val);
                } else {
                    writeErrFmt(alloc, "bbshell: complete: {s}: invalid action name\n", .{val});
                    return 2;
                }
            } else if (std.mem.eql(u8, fl, "-o")) {
                if (isValidCompOption(val)) {
                    addUniqueStr(alloc, &spec.options, val);
                    if (std.mem.eql(u8, val, "nospace")) spec.nospace = true else if (std.mem.eql(u8, val, "default") or std.mem.eql(u8, val, "bashdefault")) spec.default_fallback = true else if (std.mem.eql(u8, val, "dirnames")) spec.dirs = true;
                } else {
                    writeErrFmt(alloc, "bbshell: complete: {s}: invalid option name\n", .{val});
                    return 2;
                }
            }
            i += 2;
            continue;
        }
        for (fl[1..]) |c| {
            switch (c) {
                'a', 'b', 'c', 'd', 'e', 'f', 'g', 'j', 'k', 's', 'u', 'v' => {
                    addUniqueU8(alloc, &spec.short_flags, c);
                    if (c == 'f') spec.files = true;
                    if (c == 'd') spec.dirs = true;
                },
                'r' => remove_mode = true,
                'p' => print_mode = true,
                'D' => is_default_spec = true,
                'E' => is_empty_spec = true,
                'I' => {},
                else => {
                    writeErrFmt(alloc, "bbshell: complete: {s}: invalid option\n", .{fl});
                    return 2;
                },
            }
        }
        i += 1;
    }

    if (print_mode and i >= args.len and !is_default_spec and !is_empty_spec) {
        printAllCompletions(alloc, st);
        return 0;
    }
    if (remove_mode and i >= args.len and !is_default_spec and !is_empty_spec) {
        clearCompSpecs(st.alloc, &st.completions);
        return 0;
    }
    if (is_default_spec or is_empty_spec) {
        const key: []const u8 = if (is_default_spec) "" else "\x01E";
        if (print_mode) {
            if (st.completions.getPtr(key)) |sp| {
                sys.writeStdout(formatCompSpec(alloc, key, sp));
                return 0;
            }
            return 1;
        }
        if (remove_mode) {
            _ = removeCompSpec(st.alloc, &st.completions, key);
        } else {
            putCompSpec(st.alloc, &st.completions, key, &spec);
        }
        return 0;
    }

    var rc: i32 = 0;
    while (i < args.len) : (i += 1) {
        const cmd = args[i];
        if (print_mode) {
            if (st.completions.getPtr(cmd)) |sp| {
                sys.writeStdout(formatCompSpec(alloc, cmd, sp));
            } else {
                rc = 1;
            }
        } else if (remove_mode) {
            if (!removeCompSpec(st.alloc, &st.completions, cmd)) rc = 1;
        } else {
            putCompSpec(st.alloc, &st.completions, cmd, &spec);
        }
    }
    return rc;
}

fn builtinCompopt(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var i: usize = 1;
    while (i < args.len) {
        const a = args[i];
        if ((std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "+o")) and i + 1 < args.len) {
            const enable = std.mem.eql(u8, a, "-o");
            const opt = args[i + 1];
            if (!isValidCompOption(opt)) {
                writeErrFmt(alloc, "bbshell: compopt: {s}: invalid option name\n", .{opt});
                return 2;
            }
            if (std.mem.eql(u8, opt, "nospace")) st.comp_nospace = enable;
            i += 2;
            continue;
        }
        i += 1;
    }
    return 0;
}

pub fn runCompFunc(alloc: std.mem.Allocator, req: exec.CompRequest, st: *ShellState) [][]u8 {
    const saved_status = st.last_status;
    _ = st.setIndexedArray("COMPREPLY", &.{});
    _ = st.setIndexedArray("COMP_WORDS", req.words);
    var buf1: [32]u8 = undefined;
    st.setVar("COMP_CWORD", std.fmt.bufPrint(&buf1, "{d}", .{req.cword}) catch "0");
    st.setVar("COMP_LINE", req.line);
    var buf2: [32]u8 = undefined;
    st.setVar("COMP_POINT", std.fmt.bufPrint(&buf2, "{d}", .{req.point}) catch "0");
    st.setVar("COMP_TYPE", "9");
    st.setVar("COMP_KEY", "9");
    if (!st.varIsSet("COMP_WORDBREAKS")) {
        st.setVar("COMP_WORDBREAKS", " \t\n\"'><=;|&(:");
    }
    if (st.funcs.get(req.func_name)) |fn_body| {
        st.pushScope();
        const fn_dup: []u8 = st.alloc.dupe(u8, req.func_name) catch &.{};
        st.func_stack.append(st.alloc, fn_dup) catch {};
        st.syncFuncname();
        const saved_pos = st.savePositional();
        const new_pos = [_][]const u8{ req.cmd_name, req.cur_word, req.prev_word };
        st.setPositional(&new_pos);
        _ = exec.execCmd(st, fn_body);
        st.should_return = false;
        st.restorePositional(saved_pos);
        if (st.func_stack.items.len > 0) {
            const popped = st.func_stack.pop().?;
            if (popped.len > 0) st.alloc.free(popped);
        }
        st.syncFuncname();
        st.popScope();
    }
    st.last_status = saved_status;
    return st.arrayValues(alloc, "COMPREPLY");
}

// ---- dirs / pushd / popd ----

fn formatDirEntry(alloc: std.mem.Allocator, dir: []const u8, home: []const u8, long_fmt: bool) []const u8 {
    if (!long_fmt and home.len > 0 and (std.mem.eql(u8, dir, home) or
        (dir.len > home.len and std.mem.startsWith(u8, dir, home) and dir[home.len] == '/')))
    {
        if (dir.len == home.len) return "~";
        return std.fmt.allocPrint(alloc, "~{s}", .{dir[home.len..]}) catch dir;
    }
    return dir;
}

fn dirStackAll(alloc: std.mem.Allocator, st: *ShellState) [][]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    const cur = st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
    all.append(alloc, cur) catch {};
    var i = st.dir_stack.items.len;
    while (i > 0) {
        i -= 1;
        all.append(alloc, st.dir_stack.items[i]) catch {};
    }
    return all.toOwnedSlice(alloc) catch &.{};
}

fn parseSignedStackIndex(arg: []const u8, total: usize) ?usize {
    if (arg.len < 2) return null;
    const sign = arg[0];
    if (sign != '+' and sign != '-') return null;
    const num = std.fmt.parseInt(usize, arg[1..], 10) catch return null;
    if (num >= total) return null;
    return if (sign == '+') num else total - 1 - num;
}

fn printDirStackOpts(alloc: std.mem.Allocator, st: *ShellState, per_line: bool, verbose: bool, long_fmt: bool) void {
    const all = dirStackAll(alloc, st);
    const home = st.getVarAlloc(alloc, "HOME") orelse "";
    if (verbose) {
        for (all, 0..) |entry, idx| {
            const d = formatDirEntry(alloc, entry, home, long_fmt);
            writeOutFmt(alloc, " {d}  {s}\n", .{ idx, d });
        }
        return;
    }
    const sep: []const u8 = if (per_line) "\n" else " ";
    for (all, 0..) |entry, idx| {
        if (idx > 0) sys.writeStdout(sep);
        sys.writeStdout(formatDirEntry(alloc, entry, home, long_fmt));
    }
    sys.writeStdout("\n");
}

fn builtinDirs(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var per_line = false;
    var verbose = false;
    var long_fmt = false;
    var clear = false;
    var idx_args: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    var end_opts = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_opts and std.mem.eql(u8, a, "--")) {
            end_opts = true;
            continue;
        }
        if (!end_opts and a.len >= 2 and (a[0] == '+' or a[0] == '-') and a[1] >= '0' and a[1] <= '9') {
            idx_args.append(alloc, a) catch {};
            continue;
        }
        if (!end_opts and a.len > 1 and a[0] == '-') {
            for (a[1..]) |c| {
                switch (c) {
                    'c' => clear = true,
                    'p' => per_line = true,
                    'v' => verbose = true,
                    'l' => long_fmt = true,
                    else => {
                        writeErrFmt(alloc, "bbshell: dirs: {s}: invalid option\n", .{a});
                        return 2;
                    },
                }
            }
            continue;
        }
        writeErrFmt(alloc, "bbshell: dirs: {s}: invalid number\n", .{a});
        return 1;
    }

    if (clear) {
        for (st.dir_stack.items) |d| if (d.len > 0) st.alloc.free(d);
        st.dir_stack.clearRetainingCapacity();
        return 0;
    }
    if (idx_args.items.len > 0) {
        const all = dirStackAll(alloc, st);
        const home = st.getVarAlloc(alloc, "HOME") orelse "";
        for (idx_args.items) |ia| {
            const pos = parseSignedStackIndex(ia, all.len) orelse {
                writeErrFmt(alloc, "bbshell: dirs: {s}: directory stack index out of range\n", .{ia});
                return 1;
            };
            sys.writeStdout(formatDirEntry(alloc, all[pos], home, long_fmt));
            sys.writeStdout("\n");
        }
        return 0;
    }
    printDirStackOpts(alloc, st, per_line, verbose, long_fmt);
    return 0;
}

fn builtinPushd(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var no_cd = false;
    var target_opt: ?[]const u8 = null;
    var i: usize = 1;
    var end_opts = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_opts and std.mem.eql(u8, a, "--")) {
            end_opts = true;
            continue;
        }
        if (!end_opts and std.mem.eql(u8, a, "-n")) {
            no_cd = true;
            continue;
        }
        if (!end_opts and a.len > 1 and a[0] == '-' and !(a[1] >= '0' and a[1] <= '9')) {
            writeErrFmt(alloc, "bbshell: pushd: {s}: invalid option\n", .{a});
            return 2;
        }
        if (target_opt != null) {
            sys.writeStderr("bbshell: pushd: too many arguments\n");
            return 1;
        }
        target_opt = a;
    }

    const cur = st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
    const arg = target_opt orelse {
        if (st.dir_stack.items.len == 0) {
            sys.writeStderr("bbshell: pushd: no other directory\n");
            return 1;
        }
        const top_idx = st.dir_stack.items.len - 1;
        const target = alloc.dupe(u8, st.dir_stack.items[top_idx]) catch "";
        if (!no_cd) {
            if (sys.chdir(target) != 0) {
                writeErrFmt(alloc, "bbshell: pushd: {s}: No such file or directory\n", .{target});
                return 1;
            }
            st.setVar("OLDPWD", cur);
            const now = resolveLogicalPath(alloc, cur, target);
            if (now.len > 0) st.setVar("PWD", now);
        }
        if (st.dir_stack.items[top_idx].len > 0) st.alloc.free(st.dir_stack.items[top_idx]);
        st.dir_stack.items[top_idx] = if (cur.len > 0) (st.alloc.dupe(u8, cur) catch &.{}) else &.{};
        printDirStackOpts(alloc, st, false, false, false);
        return 0;
    };

    if (!end_opts and arg.len >= 2 and (arg[0] == '+' or arg[0] == '-') and arg[1] >= '0' and arg[1] <= '9') {
        const all = dirStackAll(alloc, st);
        const rot = parseSignedStackIndex(arg, all.len) orelse {
            writeErrFmt(alloc, "bbshell: pushd: {s}: directory stack index out of range\n", .{arg});
            return 1;
        };
        if (rot > 0) {
            const new_top = alloc.dupe(u8, all[rot]) catch "";
            if (!no_cd) {
                if (sys.chdir(new_top) != 0) {
                    writeErrFmt(alloc, "bbshell: pushd: {s}: No such file or directory\n", .{new_top});
                    return 1;
                }
                st.setVar("OLDPWD", cur);
                const now = resolveLogicalPath(alloc, cur, new_top);
                if (now.len > 0) st.setVar("PWD", now);
            }
            var rotated: std.ArrayList([]const u8) = .empty;
            var k: usize = 1;
            while (k < all.len) : (k += 1) {
                const idx = (rot + k) % all.len;
                rotated.append(alloc, alloc.dupe(u8, all[idx]) catch "") catch {};
            }
            for (st.dir_stack.items) |d| if (d.len > 0) st.alloc.free(d);
            st.dir_stack.clearRetainingCapacity();
            var ri = rotated.items.len;
            while (ri > 0) {
                ri -= 1;
                const d: []u8 = if (rotated.items[ri].len > 0) (st.alloc.dupe(u8, rotated.items[ri]) catch &.{}) else &.{};
                st.dir_stack.append(st.alloc, d) catch {};
            }
        }
        printDirStackOpts(alloc, st, false, false, false);
        return 0;
    }

    if (no_cd) {
        const d: []u8 = if (arg.len > 0) (st.alloc.dupe(u8, arg) catch &.{}) else &.{};
        st.dir_stack.append(st.alloc, d) catch {};
        printDirStackOpts(alloc, st, false, false, false);
        return 0;
    }

    if (sys.chdir(arg) != 0) {
        writeErrFmt(alloc, "bbshell: pushd: {s}: No such file or directory\n", .{arg});
        return 1;
    }
    const cur_dup: []u8 = if (cur.len > 0) (st.alloc.dupe(u8, cur) catch &.{}) else &.{};
    st.dir_stack.append(st.alloc, cur_dup) catch {};
    st.setVar("OLDPWD", cur);
    const now = resolveLogicalPath(alloc, cur, arg);
    if (now.len > 0) st.setVar("PWD", now);
    printDirStackOpts(alloc, st, false, false, false);
    return 0;
}

fn builtinPopd(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var no_cd = false;
    var idx_opt: ?[]const u8 = null;
    var i: usize = 1;
    var end_opts = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_opts and std.mem.eql(u8, a, "--")) {
            end_opts = true;
            continue;
        }
        if (!end_opts and std.mem.eql(u8, a, "-n")) {
            no_cd = true;
            continue;
        }
        if (!end_opts and a.len >= 2 and (a[0] == '+' or a[0] == '-') and a[1] >= '0' and a[1] <= '9') {
            idx_opt = a;
            continue;
        }
        writeErrFmt(alloc, "bbshell: popd: {s}: invalid option\n", .{a});
        return 2;
    }

    if (st.dir_stack.items.len == 0) {
        sys.writeStderr("bbshell: popd: directory stack empty\n");
        return 1;
    }
    const all = dirStackAll(alloc, st);
    const drop_pos: usize = if (idx_opt) |ia|
        (parseSignedStackIndex(ia, all.len) orelse {
            writeErrFmt(alloc, "bbshell: popd: {s}: directory stack index out of range\n", .{ia});
            return 1;
        })
    else
        0;

    if (drop_pos == 0) {
        const popped = st.dir_stack.pop().?;
        defer if (popped.len > 0) st.alloc.free(popped);
        if (!no_cd) {
            const prev = st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
            if (sys.chdir(popped) != 0) {
                writeErrFmt(alloc, "bbshell: popd: {s}: No such file or directory\n", .{popped});
                return 1;
            }
            st.setVar("OLDPWD", prev);
            const now = resolveLogicalPath(alloc, prev, popped);
            if (now.len > 0) st.setVar("PWD", now);
        }
    } else {
        const vec_idx = st.dir_stack.items.len - drop_pos;
        const removed = st.dir_stack.orderedRemove(vec_idx);
        if (removed.len > 0) st.alloc.free(removed);
    }
    printDirStackOpts(alloc, st, false, false, false);
    return 0;
}

// ---- kill / umask / hash / shift ----

fn parseSignalSpec(spec: []const u8) ?i32 {
    if (std.fmt.parseInt(i64, spec, 10)) |n| {
        if (n >= 0 and n <= 31) return @intCast(n);
    } else |_| {}
    const s = if (std.mem.startsWith(u8, spec, "SIG")) spec[3..] else spec;
    if (std.mem.eql(u8, s, "HUP")) return 1;
    if (std.mem.eql(u8, s, "INT")) return 2;
    if (std.mem.eql(u8, s, "QUIT")) return 3;
    if (std.mem.eql(u8, s, "KILL")) return 9;
    if (std.mem.eql(u8, s, "USR1")) return 30;
    if (std.mem.eql(u8, s, "USR2")) return 31;
    if (std.mem.eql(u8, s, "PIPE")) return 13;
    if (std.mem.eql(u8, s, "ALRM")) return 14;
    if (std.mem.eql(u8, s, "TERM")) return 15;
    if (std.mem.eql(u8, s, "CONT")) return sys.bbshell_sig_cont();
    return null;
}

fn builtinKill(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (args.len <= 1) {
        sys.writeStderr("bbshell: kill: usage: kill [-s sigspec | -signum | -sigspec] pid | jobspec ...\n");
        return 2;
    }
    if (std.mem.eql(u8, args[1], "-l")) {
        sys.writeStdout("HUP INT QUIT KILL PIPE ALRM TERM CONT\n");
        return 0;
    }

    var sig: i32 = 15;
    var i: usize = 1;
    if (std.mem.eql(u8, args[1], "-s") and args.len >= 3) {
        sig = parseSignalSpec(args[2]) orelse {
            writeErrFmt(alloc, "bbshell: kill: {s}: invalid signal specification\n", .{args[2]});
            return 1;
        };
        i = 3;
    } else if (args[1].len > 1 and args[1][0] == '-' and !std.mem.eql(u8, args[1], "--")) {
        const spec = args[1][1..];
        sig = parseSignalSpec(spec) orelse {
            writeErrFmt(alloc, "bbshell: kill: {s}: invalid signal specification\n", .{spec});
            return 1;
        };
        i = 2;
    }
    if (i < args.len and std.mem.eql(u8, args[i], "--")) i += 1;

    var rc: i32 = 0;
    while (i < args.len) : (i += 1) {
        const target = args[i];
        if (std.mem.startsWith(u8, target, "%")) {
            if (findJobIndex(st.jobs.items, target)) |jidx| {
                if (sys.bbshell_kill_pgrp(st.jobs.items[jidx].pgid, sig) != 0) rc = 1;
            } else {
                writeErrFmt(alloc, "bbshell: kill: {s}: no such job\n", .{target});
                rc = 1;
            }
        } else {
            const pid_n = std.fmt.parseInt(i64, target, 10) catch 0;
            if (pid_n == 0 or pid_n > std.math.maxInt(i32) or pid_n < std.math.minInt(i32) or
                sys.bbshell_kill_pid(@intCast(pid_n), sig) != 0)
            {
                writeErrFmt(alloc, "bbshell: kill: ({s}) - No such process\n", .{target});
                rc = 1;
            }
        }
    }
    return rc;
}

fn builtinUmask(args: []const []const u8, st: *ShellState) i32 {
    if (args.len <= 1) {
        const m = sys.bbshell_umask(-1);
        const d0: u8 = @intCast(((m >> 9) & 7) + '0');
        const d1: u8 = @intCast(((m >> 6) & 7) + '0');
        const d2: u8 = @intCast(((m >> 3) & 7) + '0');
        const d3: u8 = @intCast((m & 7) + '0');
        const buf = [_]u8{ d0, d1, d2, d3, '\n' };
        sys.writeStdout(&buf);
        return 0;
    }
    const spec = args[1];
    var val: i32 = 0;
    for (spec) |c| {
        if (c < '0' or c > '7') {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            writeErrFmt(arena.allocator(), "bbshell: umask: {s}: octal number out of range\n", .{spec});
            return 1;
        }
        val = val *% 8 +% @as(i32, c - '0');
    }
    _ = sys.bbshell_umask(val);
    return 0;
}

fn builtinHash(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var clear_all = false;
    var delete_mode = false;
    var list_mode = false;
    var target_mode = false;
    var path_arg: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, fl, "-p")) {
            if (i + 1 >= args.len) {
                sys.writeStderr("bbshell: hash: -p: option requires an argument\n");
                return 2;
            }
            path_arg = args[i + 1];
            i += 2;
            continue;
        }
        for (fl[1..]) |c| {
            switch (c) {
                'r' => clear_all = true,
                'd' => delete_mode = true,
                'l' => list_mode = true,
                't' => target_mode = true,
                else => {},
            }
        }
        i += 1;
    }

    if (clear_all) clearHashEntries(st.alloc, &st.cmd_hash);

    if (i >= args.len) {
        if (clear_all) return 0;
        if (st.cmd_hash.count() == 0) {
            if (!list_mode) sys.writeStdout("hash: hash table empty\n");
            return 0;
        }
        var names: std.ArrayList([]const u8) = .empty;
        var it = st.cmd_hash.keyIterator();
        while (it.next()) |k| names.append(alloc, k.*) catch {};
        sortStrSlice(names.items);
        if (list_mode) {
            for (names.items) |n| {
                if (st.cmd_hash.get(n)) |he| {
                    writeOutFmt(alloc, "builtin hash -p {s} {s}\n", .{ he.path, n });
                }
            }
        } else {
            sys.writeStdout("hits\tcommand\n");
            for (names.items) |n| {
                if (st.cmd_hash.get(n)) |he| {
                    writeOutFmt(alloc, "{d: >4}\t{s}\n", .{ he.hits, he.path });
                }
            }
        }
        return 0;
    }

    var rc: i32 = 0;
    const multi = args.len - i > 1;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (delete_mode) {
            if (!removeHashEntry(st.alloc, &st.cmd_hash, name)) {
                writeErrFmt(alloc, "bbshell: hash: {s}: not found\n", .{name});
                rc = 1;
            }
        } else if (target_mode) {
            if (st.cmd_hash.get(name)) |he| {
                if (multi) {
                    writeOutFmt(alloc, "{s}\t{s}\n", .{ name, he.path });
                } else {
                    writeOutFmt(alloc, "{s}\n", .{he.path});
                }
            } else {
                writeErrFmt(alloc, "bbshell: hash: {s}: not found\n", .{name});
                rc = 1;
            }
        } else if (path_arg) |p| {
            putHashEntry(st.alloc, &st.cmd_hash, name, p, 0);
        } else if (!isBuiltin(name) and !st.funcs.contains(name)) {
            if (findInPath(alloc, name, st)) |p| {
                putHashEntry(st.alloc, &st.cmd_hash, name, p, 0);
            } else {
                writeErrFmt(alloc, "bbshell: hash: {s}: not found\n", .{name});
                rc = 1;
            }
        }
    }
    return rc;
}

fn builtinShift(args: []const []const u8, st: *ShellState) i32 {
    const n: usize = if (args.len > 1)
        (std.fmt.parseInt(usize, args[1], 10) catch return 1)
    else
        1;
    if (n > st.positional.items.len) return 1;
    for (st.positional.items[0..n]) |old| {
        if (old.len > 0) st.alloc.free(old);
    }
    const rem = st.positional.items.len - n;
    std.mem.copyForwards([]u8, st.positional.items[0..rem], st.positional.items[n..]);
    st.positional.items.len = rem;
    return 0;
}

// ---- test / [ ----

fn evalFileUnary(op: []const u8, path: []const u8) bool {
    const kind: i32 = if (std.mem.eql(u8, op, "-e")) 0 else if (std.mem.eql(u8, op, "-f")) 1 else if (std.mem.eql(u8, op, "-d")) 2 else if (std.mem.eql(u8, op, "-r")) 3 else if (std.mem.eql(u8, op, "-w")) 4 else if (std.mem.eql(u8, op, "-x")) 5 else if (std.mem.eql(u8, op, "-s")) 6 else if (std.mem.eql(u8, op, "-L") or std.mem.eql(u8, op, "-h")) 7 else -1;
    if (kind < 0) return false;
    return sys.statTest(path, kind);
}

fn varOrElemIsSet(alloc: std.mem.Allocator, expr: []const u8, st: *ShellState) bool {
    const lb = std.mem.indexOfScalar(u8, expr, '[') orelse expr.len;
    if (lb < expr.len and expr.len > lb + 1 and expr[expr.len - 1] == ']') {
        const name = expr[0..lb];
        const sub = expr[lb + 1 .. expr.len - 1];
        if (std.mem.eql(u8, sub, "@") or std.mem.eql(u8, sub, "*")) {
            return st.arrayLen(name) > 0;
        }
        if (st.isAssoc(name)) {
            const key = expandAssocKey(alloc, sub, st);
            return st.getAssocElemAlloc(alloc, name, key) != null;
        }
        const idx = exec.evalArithWord(sub, st) catch 0;
        return st.getIndexedElemAlloc(alloc, name, idx) != null;
    }
    return st.varIsSet(expr);
}

fn evalTestAtom(alloc: std.mem.Allocator, args: []const []const u8, start: usize, end: usize, st: *ShellState) i32 {
    var s = start;
    var negate = false;
    while (s < end and std.mem.eql(u8, args[s], "!")) {
        negate = !negate;
        s += 1;
    }
    const n = end - s;
    const res: bool = if (n == 0)
        false
    else if (n == 1)
        args[s].len > 0
    else if (n == 2) blk: {
        const op = args[s];
        const v = args[s + 1];
        if (std.mem.eql(u8, op, "-z")) break :blk v.len == 0;
        if (std.mem.eql(u8, op, "-n")) break :blk v.len > 0;
        if (std.mem.eql(u8, op, "-t")) {
            const fd = std.fmt.parseInt(i64, std.mem.trim(u8, v, " \t\n\r"), 10) catch -1;
            break :blk fd >= 0 and fd <= std.math.maxInt(i32) and sys.bbshell_isatty(@intCast(fd)) != 0;
        }
        if (std.mem.eql(u8, op, "-v")) break :blk varOrElemIsSet(alloc, v, st);
        break :blk evalFileUnary(op, v);
    } else if (n == 3) blk: {
        const lhs = args[s];
        const op = args[s + 1];
        const rhs = args[s + 2];
        if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) break :blk std.mem.eql(u8, lhs, rhs);
        if (std.mem.eql(u8, op, "!=")) break :blk !std.mem.eql(u8, lhs, rhs);
        if (std.mem.eql(u8, op, "-nt")) break :blk sys.statCmp(lhs, rhs, 0);
        if (std.mem.eql(u8, op, "-ot")) break :blk sys.statCmp(lhs, rhs, 1);
        if (std.mem.eql(u8, op, "-ef")) break :blk sys.statCmp(lhs, rhs, 2);
        if (std.mem.eql(u8, op, "-eq") or std.mem.eql(u8, op, "-ne") or
            std.mem.eql(u8, op, "-lt") or std.mem.eql(u8, op, "-le") or
            std.mem.eql(u8, op, "-gt") or std.mem.eql(u8, op, "-ge"))
        {
            const a = std.fmt.parseInt(i64, std.mem.trim(u8, lhs, " \t\n\r"), 10) catch return 2;
            const b = std.fmt.parseInt(i64, std.mem.trim(u8, rhs, " \t\n\r"), 10) catch return 2;
            if (std.mem.eql(u8, op, "-eq")) break :blk a == b;
            if (std.mem.eql(u8, op, "-ne")) break :blk a != b;
            if (std.mem.eql(u8, op, "-lt")) break :blk a < b;
            if (std.mem.eql(u8, op, "-le")) break :blk a <= b;
            if (std.mem.eql(u8, op, "-gt")) break :blk a > b;
            break :blk a >= b;
        }
        break :blk false;
    } else false;

    const final_res = if (negate) !res else res;
    return if (final_res) 0 else 1;
}

fn evalTestRange(alloc: std.mem.Allocator, args: []const []const u8, start: usize, end: usize, st: *ShellState) i32 {
    var i = start;
    while (i < end) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-o") and i > start and i + 1 < end) {
            const l = evalTestRange(alloc, args, start, i, st);
            if (l == 2) return 2;
            if (l == 0) return 0;
            return evalTestRange(alloc, args, i + 1, end, st);
        }
    }
    i = start;
    while (i < end) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-a") and i > start and i + 1 < end) {
            const l = evalTestRange(alloc, args, start, i, st);
            if (l != 0) return l;
            return evalTestRange(alloc, args, i + 1, end, st);
        }
    }
    return evalTestAtom(alloc, args, start, end, st);
}

fn builtinTest(args: []const []const u8, bracket: bool, st: *ShellState) i32 {
    var end = args.len;
    if (bracket) {
        if (end < 2 or !std.mem.eql(u8, args[end - 1], "]")) {
            sys.writeStderr("bbshell: [: missing ']'\n");
            return 2;
        }
        end -= 1;
    }
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    return evalTestRange(arena.allocator(), args, 1, end, st);
}

// ---- Traps ----

const SigInfo = struct { name: []const u8, num: i32 };

fn normalizeSigName(raw: []const u8) ?SigInfo {
    const s = if (std.mem.startsWith(u8, raw, "SIG")) raw[3..] else raw;
    if (std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "EXIT")) return .{ .name = "EXIT", .num = 0 };
    if (std.mem.eql(u8, s, "ERR")) return .{ .name = "ERR", .num = 0 };
    if (std.mem.eql(u8, s, "DEBUG")) return .{ .name = "DEBUG", .num = 0 };
    if (std.mem.eql(u8, s, "RETURN")) return .{ .name = "RETURN", .num = 0 };
    if (std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "HUP")) return .{ .name = "HUP", .num = 1 };
    if (std.mem.eql(u8, s, "2") or std.mem.eql(u8, s, "INT")) return .{ .name = "INT", .num = 2 };
    if (std.mem.eql(u8, s, "3") or std.mem.eql(u8, s, "QUIT")) return .{ .name = "QUIT", .num = 3 };
    if (std.mem.eql(u8, s, "13") or std.mem.eql(u8, s, "PIPE")) return .{ .name = "PIPE", .num = 13 };
    if (std.mem.eql(u8, s, "14") or std.mem.eql(u8, s, "ALRM")) return .{ .name = "ALRM", .num = 14 };
    if (std.mem.eql(u8, s, "15") or std.mem.eql(u8, s, "TERM")) return .{ .name = "TERM", .num = 15 };
    return null;
}

fn sigNumToName(num: i32) ?[]const u8 {
    return switch (num) {
        1 => "HUP",
        2 => "INT",
        3 => "QUIT",
        13 => "PIPE",
        14 => "ALRM",
        15 => "TERM",
        else => null,
    };
}

pub fn runExitTrap(st: *ShellState) void {
    if (st.in_exit_trap) return;
    const raw = st.traps.get("EXIT") orelse return;
    if (raw.len == 0) return;
    const action = st.alloc.dupe(u8, raw) catch return;
    defer st.alloc.free(action);
    st.in_exit_trap = true;
    const saved_exit = st.should_exit;
    const saved_code = st.exit_code;
    const saved_last = st.last_status;
    st.should_exit = false;
    _ = exec.evalStr(st, action);
    st.should_exit = saved_exit;
    st.exit_code = saved_code;
    st.last_status = saved_last;
    st.in_exit_trap = false;
}

pub fn runErrTrap(st: *ShellState) void {
    if (st.in_err_trap or st.in_exit_trap) return;
    if (st.func_stack.items.len > 0 and !st.errtrace) return;
    const raw = st.traps.get("ERR") orelse return;
    if (raw.len == 0) return;
    const action = st.alloc.dupe(u8, raw) catch return;
    defer st.alloc.free(action);
    st.in_err_trap = true;
    const saved_last = st.last_status;
    _ = exec.evalStr(st, action);
    st.last_status = saved_last;
    st.in_err_trap = false;
}

pub fn runDebugTrap(st: *ShellState) void {
    if (st.in_debug_trap or st.in_exit_trap or st.in_err_trap or st.in_return_trap) return;
    if (st.func_stack.items.len > 0 and !st.functrace) return;
    const raw = st.traps.get("DEBUG") orelse return;
    if (raw.len == 0) return;
    const action = st.alloc.dupe(u8, raw) catch return;
    defer st.alloc.free(action);
    st.in_debug_trap = true;
    const saved_last = st.last_status;
    _ = exec.evalStr(st, action);
    st.last_status = saved_last;
    st.in_debug_trap = false;
}

pub fn runReturnTrap(st: *ShellState) void {
    if (st.in_return_trap or st.in_exit_trap) return;
    if (st.func_stack.items.len > 0 and !st.functrace) return;
    const raw = st.traps.get("RETURN") orelse return;
    if (raw.len == 0) return;
    const action = st.alloc.dupe(u8, raw) catch return;
    defer st.alloc.free(action);
    st.in_return_trap = true;
    const saved_ret = st.should_return;
    const saved_last = st.last_status;
    st.should_return = false;
    _ = exec.evalStr(st, action);
    st.should_return = saved_ret;
    st.last_status = saved_last;
    st.in_return_trap = false;
}

pub fn runPendingSignalTraps(st: *ShellState) void {
    const mask = sys.bbshell_take_pending_signals();
    if (mask == 0) return;
    var sig: i32 = 1;
    while (sig < 32) : (sig += 1) {
        const bit: u64 = @as(u64, 1) << @as(u6, @intCast(sig));
        if ((mask & bit) != 0) {
            if (sigNumToName(sig)) |name| {
                if (st.traps.get(name)) |raw| {
                    if (raw.len > 0) {
                        const action = st.alloc.dupe(u8, raw) catch continue;
                        defer st.alloc.free(action);
                        _ = exec.evalStr(st, action);
                    }
                }
            }
        }
    }
}

fn builtinTrap(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (args.len <= 1) {
        var it = st.traps.iterator();
        while (it.next()) |e| {
            const q = shellQuoteValue(alloc, e.value_ptr.*);
            writeOutFmt(alloc, "trap -- {s} {s}\n", .{ q, e.key_ptr.* });
        }
        return 0;
    }
    if (std.mem.eql(u8, args[1], "-p")) {
        if (args.len == 2) {
            var it = st.traps.iterator();
            while (it.next()) |e| {
                const q = shellQuoteValue(alloc, e.value_ptr.*);
                writeOutFmt(alloc, "trap -- {s} {s}\n", .{ q, e.key_ptr.* });
            }
            return 0;
        }
        var pi: usize = 2;
        while (pi < args.len) : (pi += 1) {
            if (normalizeSigName(args[pi])) |info| {
                if (st.traps.get(info.name)) |tv| {
                    const q = shellQuoteValue(alloc, tv);
                    writeOutFmt(alloc, "trap -- {s} {s}\n", .{ q, info.name });
                }
            }
        }
        return 0;
    }

    const arg_start: usize = if (std.mem.eql(u8, args[1], "--")) 2 else 1;
    if (arg_start >= args.len) return 0;

    if (arg_start + 1 == args.len) {
        const info = normalizeSigName(args[arg_start]) orelse {
            writeErrFmt(alloc, "bbshell: trap: {s}: invalid signal specification\n", .{args[arg_start]});
            return 1;
        };
        _ = removeOwnedStrMap(st.alloc, &st.traps, info.name);
        if (info.num > 0) _ = sys.bbshell_set_signal_mode(info.num, 0);
        return 0;
    }

    const action = args[arg_start];
    var i = arg_start + 1;
    while (i < args.len) : (i += 1) {
        const info = normalizeSigName(args[i]) orelse {
            writeErrFmt(alloc, "bbshell: trap: {s}: invalid signal specification\n", .{args[i]});
            return 1;
        };
        if (std.mem.eql(u8, action, "-")) {
            _ = removeOwnedStrMap(st.alloc, &st.traps, info.name);
            if (info.num > 0) _ = sys.bbshell_set_signal_mode(info.num, 0);
        } else if (action.len == 0) {
            putOwnedStrMap(st.alloc, &st.traps, info.name, "");
            if (info.num > 0) _ = sys.bbshell_set_signal_mode(info.num, 1);
        } else {
            putOwnedStrMap(st.alloc, &st.traps, info.name, action);
            if (info.num > 0) _ = sys.bbshell_set_signal_mode(info.num, 2);
        }
    }
    return 0;
}

// ---- read ----

fn parseTimeoutMs(raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw, " \t\n\r");
    if (s.len == 0 or s[0] == '-') return null;
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    const sec_part = s[0..dot];
    const secs: i64 = if (sec_part.len == 0) 0 else (std.fmt.parseInt(i64, sec_part, 10) catch return null);
    var frac_ms: i64 = 0;
    if (dot < s.len) {
        const frac = s[dot + 1 ..];
        var scale: i64 = 100;
        for (frac) |c| {
            if (c < '0' or c > '9') return null;
            if (scale > 0) {
                frac_ms += @as(i64, c - '0') * scale;
                scale = @divTrunc(scale, 10);
            }
        }
    }
    return secs *| 1000 +| frac_ms;
}

fn builtinRead(args: []const []const u8, st: *ShellState) i32 {
    return runBuiltinReadWithIfs(args, st, null);
}

pub fn runBuiltinReadWithIfs(args: []const []const u8, st: *ShellState, ifs_override: ?[]const u8) i32 {
    var sa: state_mod.StackArena(1024) = .{};
    sa.init(st.alloc);
    defer sa.deinit();
    const alloc = sa.allocator();

    var raw = false;
    var silent = false;
    var read_fd: i32 = 0;
    var timeout_ms: ?i64 = null;
    var delim: u8 = '\n';
    var prompt: ?[]const u8 = null;
    var array_name: ?[]const u8 = null;
    var nchars: ?usize = null;

    var idx: usize = 1;
    while (idx < args.len and args[idx].len > 1 and args[idx][0] == '-') {
        const fl = args[idx];
        if (std.mem.eql(u8, fl, "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, fl, "-r")) {
            raw = true;
            idx += 1;
        } else if (std.mem.eql(u8, fl, "-s")) {
            silent = true;
            idx += 1;
        } else if (std.mem.eql(u8, fl, "-p") and idx + 1 < args.len) {
            prompt = args[idx + 1];
            idx += 2;
        } else if (std.mem.eql(u8, fl, "-d") and idx + 1 < args.len) {
            const ds = args[idx + 1];
            delim = if (ds.len == 0) 0 else ds[0];
            idx += 2;
        } else if (std.mem.eql(u8, fl, "-a") and idx + 1 < args.len) {
            array_name = args[idx + 1];
            idx += 2;
        } else if (std.mem.eql(u8, fl, "-n") and idx + 1 < args.len) {
            nchars = std.fmt.parseInt(usize, args[idx + 1], 10) catch 0;
            idx += 2;
        } else if (std.mem.eql(u8, fl, "-u") and idx + 1 < args.len) {
            const fd_val = std.fmt.parseInt(i64, args[idx + 1], 10) catch -1;
            if (fd_val < 0 or fd_val > std.math.maxInt(i32)) {
                writeErrFmt(alloc, "bbshell: read: {s}: invalid file descriptor specification\n", .{args[idx + 1]});
                return 1;
            }
            read_fd = @intCast(fd_val);
            idx += 2;
        } else if (std.mem.eql(u8, fl, "-t") and idx + 1 < args.len) {
            if (parseTimeoutMs(args[idx + 1])) |ms| {
                timeout_ms = ms;
            } else {
                writeErrFmt(alloc, "bbshell: read: {s}: invalid timeout specification\n", .{args[idx + 1]});
                return 1;
            }
            idx += 2;
        } else {
            for (fl[1..]) |c| {
                switch (c) {
                    'r' => raw = true,
                    's' => silent = true,
                    'a' => if (idx + 1 < args.len) {
                        idx += 1;
                        array_name = args[idx];
                    },
                    'd' => if (idx + 1 < args.len) {
                        idx += 1;
                        const ds = args[idx];
                        delim = if (ds.len == 0) 0 else ds[0];
                    },
                    'p' => if (idx + 1 < args.len) {
                        idx += 1;
                        prompt = args[idx];
                    },
                    'n' => if (idx + 1 < args.len) {
                        idx += 1;
                        nchars = std.fmt.parseInt(usize, args[idx], 10) catch 0;
                    },
                    'u' => if (idx + 1 < args.len) {
                        idx += 1;
                        read_fd = @truncate(std.fmt.parseInt(i64, args[idx], 10) catch 0);
                    },
                    't' => if (idx + 1 < args.len) {
                        idx += 1;
                        timeout_ms = parseTimeoutMs(args[idx]);
                    },
                    else => {},
                }
            }
            idx += 1;
        }
    }

    if (timeout_ms) |t0| {
        if (t0 == 0) {
            const ready = sys.bbshell_read_byte_timeout(read_fd, -3);
            return if (ready > 0) 0 else 1;
        }
    }
    if (prompt) |p| {
        if (sys.bbshell_isatty(read_fd) != 0) sys.writeStderr(p);
    }

    var var_names: std.ArrayList([]const u8) = .empty;
    while (idx < args.len) : (idx += 1) {
        var_names.append(alloc, args[idx]) catch {};
    }
    if (var_names.items.len == 0 and array_name == null) {
        var_names.append(alloc, "REPLY") catch {};
    }

    if (silent) _ = sys.bbshell_tty_set_echo(read_fd, 0);
    defer if (silent) {
        _ = sys.bbshell_tty_set_echo(read_fd, 1);
    };

    const deadline_ms: ?i64 = if (timeout_ms) |ms| sys.bbshell_time_ms() + ms else null;

    var line: std.ArrayList(u8) = .empty;
    var got_eof = false;
    var timed_out = false;
    var escaped = false;
    var read_count: usize = 0;

    if (raw and nchars == null and deadline_ms == null) {
        if (sys.readLineRawBuffered(read_fd, delim, alloc, &line)) |found_delim| {
            got_eof = !found_delim;
        } else {
            while (true) {
                const r = sys.bbshell_read_byte_timeout(read_fd, -1);
                if (r < 0) {
                    got_eof = true;
                    break;
                }
                const b: u8 = @intCast(r & 255);
                if (b == delim) break;
                line.append(alloc, b) catch {};
            }
        }
    } else {
        while (true) {
            if (nchars) |lim| {
                if (read_count >= lim) break;
            }
            const r: i32 = if (deadline_ms) |dl| blk: {
                const rem = dl - sys.bbshell_time_ms();
                if (rem <= 0) break :blk -2;
                break :blk sys.bbshell_read_byte_timeout(read_fd, @intCast(@min(rem, std.math.maxInt(i32))));
            } else sys.readByteBuffered(read_fd);

            if (r == -2) {
                timed_out = true;
                break;
            }
            if (r < 0) {
                got_eof = true;
                break;
            }
            const b: u8 = @intCast(r & 255);
            if (escaped) {
                escaped = false;
                if (b == '\n') continue;
                line.append(alloc, b) catch {};
                read_count += 1;
                continue;
            }
            if (!raw and b == '\\') {
                escaped = true;
                continue;
            }
            if (b == delim) break;
            line.append(alloc, b) catch {};
            read_count += 1;
        }
    }

    const text = line.items;
    const ifs = ifs_override orelse st.ifsSlice(alloc);
    const exit_rc: i32 = if (timed_out) 142 else if (got_eof) 1 else 0;

    if (array_name) |aname| {
        const fields = splitIfs(alloc, text, ifs);
        _ = st.setIndexedArray(aname, fields);
        return exit_rc;
    }

    const nvars = var_names.items.len;
    if (nvars == 1) {
        var start: usize = 0;
        var end = text.len;
        while (start < end and isIfsWs(text[start], ifs)) : (start += 1) {}
        while (end > start and isIfsWs(text[end - 1], ifs)) : (end -= 1) {}
        st.setVar(var_names.items[0], text[start..end]);
    } else if (nvars > 1) {
        var pos: usize = 0;
        while (pos < text.len and isIfsWs(text[pos], ifs)) : (pos += 1) {}
        for (var_names.items, 0..) |vname, v_idx| {
            if (v_idx + 1 == nvars) {
                var end = text.len;
                while (end > pos and isIfsWs(text[end - 1], ifs)) : (end -= 1) {}
                st.setVar(vname, text[pos..end]);
            } else {
                const start = pos;
                while (pos < text.len and !isIfsChar(text[pos], ifs)) : (pos += 1) {}
                st.setVar(vname, text[start..pos]);
                while (pos < text.len and isIfsWs(text[pos], ifs)) : (pos += 1) {}
                if (pos < text.len and isIfsNonWs(text[pos], ifs)) {
                    pos += 1;
                    while (pos < text.len and isIfsWs(text[pos], ifs)) : (pos += 1) {}
                }
            }
        }
    }
    return exit_rc;
}

// ---- let / printf ----

fn builtinLet(args: []const []const u8, st: *ShellState) i32 {
    if (args.len <= 1) {
        sys.writeStderr("bbshell: let: expression expected\n");
        return 1;
    }
    var last_val: i64 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        last_val = exec.evalArithWord(args[i], st) catch |err| {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            writeErrFmt(arena.allocator(), "bbshell: let: {s}\n", .{@errorName(err)});
            return 1;
        };
    }
    return if (last_val != 0) 0 else 1;
}

fn pushHex(alloc: std.mem.Allocator, out: *std.ArrayList(u8), val: u64, upper: bool) void {
    if (val == 0) {
        out.append(alloc, '0') catch {};
        return;
    }
    const digits: []const u8 = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    var tmp: [16]u8 = undefined;
    var len: usize = 0;
    var v = val;
    while (v > 0) : (v >>= 4) {
        tmp[len] = digits[@intCast(v & 15)];
        len += 1;
    }
    while (len > 0) {
        len -= 1;
        out.append(alloc, tmp[len]) catch {};
    }
}

fn formatPadded(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, width: usize, left_align: bool, zero_pad: bool) void {
    if (s.len >= width) {
        out.appendSlice(alloc, s) catch {};
        return;
    }
    const pad = width - s.len;
    if (left_align) {
        out.appendSlice(alloc, s) catch {};
        out.appendNTimes(alloc, ' ', pad) catch {};
    } else if (zero_pad and s.len > 0 and s[0] == '-') {
        out.append(alloc, '-') catch {};
        out.appendNTimes(alloc, '0', pad) catch {};
        out.appendSlice(alloc, s[1..]) catch {};
    } else {
        out.appendNTimes(alloc, if (zero_pad) '0' else ' ', pad) catch {};
        out.appendSlice(alloc, s) catch {};
    }
}

fn parsePrintfInt(s: []const u8) i64 {
    if (s.len >= 2 and (s[0] == '\'' or s[0] == '"')) {
        return @as(i64, s[1]);
    }
    const trimmed = std.mem.trim(u8, s, " \t\n\r");
    if (trimmed.len == 0) return 0;
    if (trimmed.len >= 2 and trimmed[0] == '0' and (trimmed[1] == 'x' or trimmed[1] == 'X')) {
        var v: i64 = 0;
        for (trimmed[2..]) |c| {
            if (echoHexDigit(c)) |d| {
                v = v *% 16 +% @as(i64, d);
            } else break;
        }
        return v;
    }
    return std.fmt.parseInt(i64, trimmed, 10) catch 0;
}

fn zeroPadLeft(alloc: std.mem.Allocator, s: []const u8, min_len: usize) []const u8 {
    if (s.len >= min_len) return s;
    const out = alloc.alloc(u8, min_len) catch return s;
    const pad = min_len - s.len;
    @memset(out[0..pad], '0');
    @memcpy(out[pad..], s);
    return out;
}

fn builtinPrintf(args: []const []const u8, st: *ShellState) i32 {
    var sa: state_mod.StackArena(2048) = .{};
    sa.init(st.alloc);
    defer sa.deinit();
    const alloc = sa.allocator();

    var idx: usize = 1;
    var target_var: ?[]const u8 = null;
    while (idx < args.len) {
        if (std.mem.eql(u8, args[idx], "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, args[idx], "-v") and idx + 1 < args.len) {
            target_var = args[idx + 1];
            idx += 2;
            continue;
        }
        break;
    }
    if (idx >= args.len) return 0;

    const fmt = args[idx];
    var arg_idx: usize = idx + 1;
    var out: std.ArrayList(u8) = .empty;

    while (true) {
        const start_arg = arg_idx;
        var i: usize = 0;
        while (i < fmt.len) {
            const c = fmt[i];
            if (c == '\\' and i + 1 < fmt.len) {
                const nc = fmt[i + 1];
                switch (nc) {
                    'n' => {
                        out.append(alloc, '\n') catch {};
                        i += 2;
                    },
                    't' => {
                        out.append(alloc, '\t') catch {};
                        i += 2;
                    },
                    'r' => {
                        out.append(alloc, '\r') catch {};
                        i += 2;
                    },
                    '\\' => {
                        out.append(alloc, '\\') catch {};
                        i += 2;
                    },
                    '"' => {
                        out.append(alloc, '"') catch {};
                        i += 2;
                    },
                    '\'' => {
                        out.append(alloc, '\'') catch {};
                        i += 2;
                    },
                    '0'...'7' => {
                        var v: u32 = 0;
                        var cnt: usize = 0;
                        i += 1;
                        while (cnt < 3 and i < fmt.len and fmt[i] >= '0' and fmt[i] <= '7') : (cnt += 1) {
                            v = v * 8 + (fmt[i] - '0');
                            i += 1;
                        }
                        out.append(alloc, @intCast(v & 255)) catch {};
                    },
                    'x' => {
                        var v: u8 = 0;
                        var cnt: usize = 0;
                        i += 2;
                        while (cnt < 2 and i < fmt.len) {
                            if (echoHexDigit(fmt[i])) |d| {
                                v = v * 16 + d;
                                i += 1;
                                cnt += 1;
                            } else break;
                        }
                        if (cnt > 0) {
                            out.append(alloc, v) catch {};
                        } else {
                            out.append(alloc, '\\') catch {};
                            out.append(alloc, 'x') catch {};
                        }
                    },
                    else => {
                        out.append(alloc, nc) catch {};
                        i += 2;
                    },
                }
                continue;
            }
            if (c == '%') {
                i += 1;
                if (i < fmt.len and fmt[i] == '%') {
                    out.append(alloc, '%') catch {};
                    i += 1;
                    continue;
                }
                var left_align = false;
                var zero_pad = false;
                var plus_sign = false;
                var space_sign = false;
                while (i < fmt.len) {
                    const fc = fmt[i];
                    if (fc == '-') {
                        left_align = true;
                        i += 1;
                    } else if (fc == '0') {
                        zero_pad = true;
                        i += 1;
                    } else if (fc == '+') {
                        plus_sign = true;
                        i += 1;
                    } else if (fc == ' ') {
                        space_sign = true;
                        i += 1;
                    } else break;
                }
                var width: u64 = 0;
                var width_overflow = false;
                if (i < fmt.len and fmt[i] == '*') {
                    i += 1;
                    const wa = if (arg_idx < args.len) blk: {
                        const v = args[arg_idx];
                        arg_idx += 1;
                        break :blk v;
                    } else "0";
                    const wn = parsePrintfInt(wa);
                    if (wn > 2147483647 or wn < -2147483647) {
                        width_overflow = true;
                    } else if (wn < 0) {
                        left_align = true;
                        width = @intCast(-wn);
                    } else {
                        width = @intCast(wn);
                    }
                } else {
                    while (i < fmt.len and fmt[i] >= '0' and fmt[i] <= '9') : (i += 1) {
                        const d: u64 = fmt[i] - '0';
                        if (width > 214748364 or width * 10 + d > 2147483647) {
                            width_overflow = true;
                        } else {
                            width = width * 10 + d;
                        }
                    }
                }
                var prec: i32 = -1;
                var prec_overflow = false;
                if (i < fmt.len and fmt[i] == '.') {
                    i += 1;
                    if (i < fmt.len and fmt[i] == '*') {
                        i += 1;
                        const pa = if (arg_idx < args.len) blk: {
                            const v = args[arg_idx];
                            arg_idx += 1;
                            break :blk v;
                        } else "0";
                        const pn = parsePrintfInt(pa);
                        if (pn > 2147483647) {
                            prec_overflow = true;
                        } else {
                            prec = if (pn < 0) -1 else @intCast(pn);
                        }
                    } else {
                        var pv: u64 = 0;
                        while (i < fmt.len and fmt[i] >= '0' and fmt[i] <= '9') : (i += 1) {
                            const d: u64 = fmt[i] - '0';
                            if (pv > 214748364 or pv * 10 + d > 2147483647) {
                                prec_overflow = true;
                            } else {
                                pv = pv * 10 + d;
                            }
                        }
                        if (!prec_overflow) prec = @intCast(pv);
                    }
                }
                if (width_overflow or prec_overflow) {
                    sys.writeStderr("bbshell: printf: field width or precision out of range\n");
                    return 1;
                }
                if (i >= fmt.len) break;
                const spec = fmt[i];
                i += 1;
                const a = if (arg_idx < args.len) blk: {
                    const v = args[arg_idx];
                    arg_idx += 1;
                    break :blk v;
                } else "";

                const w_usize: usize = @intCast(width);
                switch (spec) {
                    's' => {
                        const sv = if (prec >= 0 and @as(usize, @intCast(prec)) < a.len) a[0..@intCast(prec)] else a;
                        formatPadded(alloc, &out, sv, w_usize, left_align, false);
                    },
                    'q' => {
                        formatPadded(alloc, &out, printfQuoteValue(alloc, a), w_usize, left_align, false);
                    },
                    'b' => {
                        var tmp: std.ArrayList(u8) = .empty;
                        const stop = pushEchoEscaped(alloc, &tmp, a);
                        const exp = tmp.items;
                        const sv = if (prec >= 0 and @as(usize, @intCast(prec)) < exp.len) exp[0..@intCast(prec)] else exp;
                        formatPadded(alloc, &out, sv, w_usize, left_align, false);
                        if (stop) break;
                    },
                    'f', 'F', 'e', 'E', 'g', 'G' => {
                        const fl_bits: i32 = (if (left_align) @as(i32, 1) else 0) |
                            (if (zero_pad) @as(i32, 2) else 0) |
                            (if (plus_sign) @as(i32, 4) else 0) |
                            (if (space_sign) @as(i32, 8) else 0);
                        const fs = floatfmt.formatFloat(alloc, spec, @intCast(width), prec, fl_bits, a);
                        out.appendSlice(alloc, fs) catch {};
                    },
                    'd', 'i' => {
                        const n = parsePrintfInt(a);
                        const sign: []const u8 = if (n < 0) "-" else if (plus_sign) "+" else if (space_sign) " " else "";
                        var nbuf: [32]u8 = undefined;
                        const raw_num = std.fmt.bufPrint(&nbuf, "{d}", .{n}) catch "0";
                        var digits: []const u8 = if (n < 0) raw_num[1..] else raw_num;
                        if (prec == 0 and n == 0) {
                            digits = "";
                        } else if (prec > 0) {
                            digits = zeroPadLeft(alloc, digits, @intCast(prec));
                        }
                        const s = std.fmt.allocPrint(alloc, "{s}{s}", .{ sign, digits }) catch digits;
                        formatPadded(alloc, &out, s, w_usize, left_align, zero_pad and prec < 0);
                    },
                    'u' => {
                        const n: u64 = @bitCast(parsePrintfInt(a));
                        var nbuf: [32]u8 = undefined;
                        var s: []const u8 = std.fmt.bufPrint(&nbuf, "{d}", .{n}) catch "0";
                        if (prec == 0 and n == 0) {
                            s = "";
                        } else if (prec > 0) {
                            s = zeroPadLeft(alloc, s, @intCast(prec));
                        }
                        formatPadded(alloc, &out, s, w_usize, left_align, zero_pad and prec < 0);
                    },
                    'x', 'X' => {
                        const n: u64 = @bitCast(parsePrintfInt(a));
                        var hb: std.ArrayList(u8) = .empty;
                        pushHex(alloc, &hb, n, spec == 'X');
                        var hs: []const u8 = hb.items;
                        if (prec == 0 and n == 0) {
                            hs = "";
                        } else if (prec > 0) {
                            hs = zeroPadLeft(alloc, hs, @intCast(prec));
                        }
                        formatPadded(alloc, &out, hs, w_usize, left_align, zero_pad and prec < 0);
                    },
                    'o' => {
                        const n: u64 = @bitCast(parsePrintfInt(a));
                        var obuf: [32]u8 = undefined;
                        const os = std.fmt.bufPrint(&obuf, "{o}", .{n}) catch "0";
                        formatPadded(alloc, &out, os, w_usize, left_align, zero_pad);
                    },
                    'c' => {
                        if (a.len > 0) out.append(alloc, a[0]) catch {};
                    },
                    else => {
                        out.append(alloc, '%') catch {};
                        out.append(alloc, spec) catch {};
                    },
                }
                continue;
            }
            out.append(alloc, c) catch {};
            i += 1;
        }
        if (arg_idx >= args.len or arg_idx == start_arg) break;
    }

    if (target_var) |vname| {
        st.setVar(vname, out.items);
    } else {
        _ = sys.writeFd(1, out.items);
    }
    return 0;
}

// ---- Job Control: reapJobs, jobs, wait, fg, bg ----

pub fn reapJobs(st: *ShellState, notify: bool) void {
    var kept: std.ArrayList(Job) = .empty;
    for (st.jobs.items) |job_val| {
        var j = job_val;
        if (j.status == .running or j.status == .stopped) {
            var kind: i32 = 0;
            var code: i32 = 0;
            const r = sys.bbshell_waitpid_opts(j.pgid, 1, 1, &kind, &code);
            if (r > 0) {
                if (kind == 1 or kind == 2) {
                    j.status = .{ .done = code };
                    if (notify) {
                        writeErrFmt(st.alloc, "[{d}]  Done  {s}\n", .{ j.id, j.cmd_text });
                    }
                    if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
                    continue;
                } else if (kind == 3) {
                    j.status = .stopped;
                }
            } else if (r < 0) {
                if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
                continue;
            }
        }
        if (j.status == .done) {
            if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
            continue;
        }
        kept.append(st.alloc, j) catch {};
    }
    st.jobs.deinit(st.alloc);
    st.jobs = kept;
}

fn findJobIndex(jobs: []const Job, spec_opt: ?[]const u8) ?usize {
    if (jobs.len == 0) return null;
    const spec = spec_opt orelse return jobs.len - 1;
    const s = if (std.mem.startsWith(u8, spec, "%")) spec[1..] else spec;
    if (s.len == 0 or std.mem.eql(u8, s, "+") or std.mem.eql(u8, s, "%")) return jobs.len - 1;
    if (std.mem.eql(u8, s, "-")) return if (jobs.len >= 2) jobs.len - 2 else jobs.len - 1;
    const num = std.fmt.parseInt(u64, s, 10) catch 0;
    for (jobs, 0..) |j, idx| {
        if (j.id == num or (j.pgid >= 0 and @as(u64, @intCast(j.pgid)) == num)) return idx;
    }
    return null;
}

fn builtinJobs(st: *ShellState) i32 {
    var kept: std.ArrayList(Job) = .empty;
    for (st.jobs.items) |job_val| {
        var j = job_val;
        if (j.status == .running or j.status == .stopped) {
            var kind: i32 = 0;
            var code: i32 = 0;
            const r = sys.bbshell_waitpid_opts(j.pgid, 1, 1, &kind, &code);
            if (r > 0) {
                if (kind == 1 or kind == 2) j.status = .{ .done = code } else if (kind == 3) j.status = .stopped;
            }
        }
        const label: []const u8 = switch (j.status) {
            .running => "Running",
            .stopped => "Stopped",
            .done => "Done",
        };
        writeOutFmt(st.alloc, "[{d}]  {s}  {s}\n", .{ j.id, label, j.cmd_text });
        if (j.status != .done) {
            kept.append(st.alloc, j) catch {};
        } else {
            if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
        }
    }
    st.jobs.deinit(st.alloc);
    st.jobs = kept;
    return 0;
}

fn builtinWait(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var wait_any = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        if (std.mem.eql(u8, args[i], "-n")) {
            wait_any = true;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        } else {
            i += 1;
        }
    }

    if (wait_any and i >= args.len) {
        var kind: i32 = 0;
        var code: i32 = 0;
        const r = sys.bbshell_waitpid_opts(-1, 0, 0, &kind, &code);
        if (r <= 0) return 127;
        var next_jobs: std.ArrayList(Job) = .empty;
        for (st.jobs.items) |j| {
            if (j.pgid != r) {
                next_jobs.append(st.alloc, j) catch {};
            } else {
                if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
            }
        }
        st.jobs.deinit(st.alloc);
        st.jobs = next_jobs;
        return code;
    }

    if (i >= args.len) {
        var remaining: std.ArrayList(Job) = .empty;
        for (st.jobs.items) |j| {
            if (j.status == .running) {
                _ = sys.bbshell_waitpid(j.pgid);
                if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
            } else if (j.status == .stopped) {
                remaining.append(st.alloc, j) catch {};
            } else {
                if (j.cmd_text.len > 0) st.alloc.free(j.cmd_text);
            }
        }
        st.jobs.deinit(st.alloc);
        st.jobs = remaining;
        return 0;
    }

    var last_rc: i32 = 0;
    while (i < args.len) : (i += 1) {
        const spec = args[i];
        if (findJobIndex(st.jobs.items, spec)) |jidx| {
            const pgid = st.jobs.items[jidx].pgid;
            const status = sys.bbshell_waitpid(pgid);
            last_rc = if (status < 0) 127 else status;
            const removed = st.jobs.orderedRemove(jidx);
            if (removed.cmd_text.len > 0) st.alloc.free(removed.cmd_text);
        } else {
            const pid_n = std.fmt.parseInt(i64, spec, 10) catch -1;
            if (pid_n > 0 and pid_n <= std.math.maxInt(i32)) {
                const status = sys.bbshell_waitpid(@intCast(pid_n));
                last_rc = if (status < 0) 127 else status;
            } else {
                writeErrFmt(alloc, "bbshell: wait: {s}: no such job\n", .{spec});
                last_rc = 127;
            }
        }
    }
    return last_rc;
}

fn builtinFg(args: []const []const u8, st: *ShellState) i32 {
    const spec_opt: ?[]const u8 = if (args.len > 1) args[1] else null;
    const jidx = findJobIndex(st.jobs.items, spec_opt) orelse {
        sys.writeStderr("bbshell: fg: no current job\n");
        return 1;
    };
    const pgid = st.jobs.items[jidx].pgid;
    const cmd_text: []u8 = st.alloc.dupe(u8, st.jobs.items[jidx].cmd_text) catch &.{};
    defer if (cmd_text.len > 0) st.alloc.free(cmd_text);
    const was_stopped = st.jobs.items[jidx].status == .stopped;

    sys.writeStdout(cmd_text);
    sys.writeStdout("\n");
    if (st.interactive and st.shell_pgid > 0) {
        _ = sys.bbshell_tcsetpgrp(0, pgid);
    }
    if (was_stopped) {
        _ = sys.bbshell_kill_pgrp(pgid, sys.bbshell_sig_cont());
    }

    var kind: i32 = 0;
    var code: i32 = 0;
    var last_code: i32 = 0;
    var stopped = false;
    while (true) {
        const r = sys.bbshell_waitpid_opts(-pgid, 0, 1, &kind, &code);
        if (r <= 0) break;
        last_code = code;
        if (kind == 3) {
            stopped = true;
            break;
        }
    }

    if (st.interactive and st.shell_pgid > 0) {
        _ = sys.bbshell_tcsetpgrp(0, st.shell_pgid);
    }
    if (stopped) {
        st.jobs.items[jidx].status = .stopped;
        writeErrFmt(st.alloc, "\n[{d}]+  Stopped  {s}\n", .{ st.jobs.items[jidx].id, cmd_text });
        return last_code;
    }
    const removed = st.jobs.orderedRemove(jidx);
    if (removed.cmd_text.len > 0) st.alloc.free(removed.cmd_text);
    return last_code;
}

fn builtinBg(args: []const []const u8, st: *ShellState) i32 {
    const spec_opt: ?[]const u8 = if (args.len > 1) args[1] else null;
    const jidx = findJobIndex(st.jobs.items, spec_opt) orelse {
        sys.writeStderr("bbshell: bg: no current job\n");
        return 1;
    };
    const pgid = st.jobs.items[jidx].pgid;
    const id = st.jobs.items[jidx].id;
    const cmd_text = st.jobs.items[jidx].cmd_text;
    _ = sys.bbshell_kill_pgrp(pgid, sys.bbshell_sig_cont());
    st.jobs.items[jidx].status = .running;
    writeOutFmt(st.alloc, "[{d}] {s} &\n", .{ id, cmd_text });
    return 0;
}

// ---- alias / unalias ----

fn builtinAlias(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var print_all = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, args[i], "-p")) {
            print_all = true;
            i += 1;
            continue;
        }
        writeErrFmt(alloc, "bbshell: alias: {s}: invalid option\n", .{args[i]});
        return 2;
    }

    if (print_all or i >= args.len) {
        var names: std.ArrayList([]const u8) = .empty;
        var it = st.aliases.keyIterator();
        while (it.next()) |k| names.append(alloc, k.*) catch {};
        sortStrSlice(names.items);
        for (names.items) |k| {
            if (st.aliases.get(k)) |v| {
                writeOutFmt(alloc, "alias {s}='{s}'\n", .{ k, v });
            }
        }
        if (i >= args.len) return 0;
    }

    var rc: i32 = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.indexOfScalar(u8, a, '=')) |eq| {
            putOwnedStrMap(st.alloc, &st.aliases, a[0..eq], a[eq + 1 ..]);
        } else {
            if (st.aliases.get(a)) |v| {
                writeOutFmt(alloc, "alias {s}='{s}'\n", .{ a, v });
            } else {
                writeErrFmt(alloc, "bbshell: alias: {s}: not found\n", .{a});
                rc = 1;
            }
        }
    }
    return rc;
}

fn builtinUnalias(args: []const []const u8, st: *ShellState) i32 {
    if (args.len <= 1) {
        sys.writeStderr("bbshell: unalias: usage: unalias [-a] name [name ...]\n");
        return 2;
    }
    if (std.mem.eql(u8, args[1], "-a")) {
        clearOwnedStrMap(st.alloc, &st.aliases);
        return 0;
    }
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var rc: i32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (!removeOwnedStrMap(st.alloc, &st.aliases, args[i])) {
            writeErrFmt(alloc, "bbshell: unalias: {s}: not found\n", .{args[i]});
            rc = 1;
        }
    }
    return rc;
}

// ---- history / fc ----

fn resolveHistfile(alloc: std.mem.Allocator, st: *ShellState) []u8 {
    if (st.getVarAlloc(alloc, "HISTFILE")) |hf| return hf;
    if (st.getVarAlloc(alloc, "HOME")) |home| {
        return std.fmt.allocPrint(alloc, "{s}/.bbshell_history", .{home}) catch &.{};
    }
    return alloc.dupe(u8, "") catch &.{};
}

fn builtinHistory(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (args.len > 1) {
        const a1 = args[1];
        if (std.mem.eql(u8, a1, "-c")) {
            for (st.history.items) |h| if (h.len > 0) st.alloc.free(h);
            st.history.clearRetainingCapacity();
            st.history_appended_count = 0;
            st.clearHistorySkip();
            st.history_dirty = true;
            return 0;
        }
        if (std.mem.eql(u8, a1, "-d") and args.len > 2) {
            const off_i = std.fmt.parseInt(i64, std.mem.trim(u8, args[2], " \t\n\r"), 10) catch 0;
            const n: i64 = @intCast(st.history.items.len);
            const target_i = if (off_i < 0) n + off_i else off_i - 1;
            if (target_i < 0 or target_i >= n) {
                writeErrFmt(alloc, "bbshell: history: {s}: history position out of range\n", .{args[2]});
                return 1;
            }
            const removed = st.history.orderedRemove(@intCast(target_i));
            if (removed.len > 0) st.alloc.free(removed);
            if (st.history_appended_count > st.history.items.len) {
                st.history_appended_count = st.history.items.len;
            }
            st.history_dirty = true;
            return 0;
        }
        if (std.mem.eql(u8, a1, "-s")) {
            var entry: std.ArrayList(u8) = .empty;
            var si: usize = 2;
            while (si < args.len) : (si += 1) {
                if (si > 2) entry.append(alloc, ' ') catch {};
                entry.appendSlice(alloc, args[si]) catch {};
            }
            if (entry.items.len > 0) {
                const dup = st.alloc.dupe(u8, entry.items) catch return 1;
                st.history.append(st.alloc, dup) catch st.alloc.free(dup);
                st.history_dirty = true;
            }
            return 0;
        }
        if (std.mem.eql(u8, a1, "-w")) {
            const explicit_path = args.len > 2;
            const path = if (explicit_path) args[2] else resolveHistfile(alloc, st);
            if (path.len == 0) return 1;
            if (writeHistoryFile(alloc, path, st.history.items)) |res| {
                if (!explicit_path) {
                    st.history_appended_count = st.history.items.len;
                    st.history_file_offset = res.written;
                    st.history_file_ino = res.file_ino;
                    st.clearHistorySkip();
                }
                return 0;
            }
            return 1;
        }
        if (std.mem.eql(u8, a1, "-a")) {
            const explicit_path = args.len > 2;
            const path = if (explicit_path) args[2] else resolveHistfile(alloc, st);
            if (path.len == 0) return 1;
            if (st.history_appended_count >= st.history.items.len) return 0;
            const res = appendHistorySliceFile(alloc, path, st.history.items, st.history_appended_count) orelse return 1;
            if (!explicit_path) {
                st.history_appended_count = st.history.items.len;
                st.recordHistoryAppend(res);
            }
            return 0;
        }
        if (std.mem.eql(u8, a1, "-n")) {
            const explicit_path = args.len > 2;
            const path = if (explicit_path) args[2] else resolveHistfile(alloc, st);
            if (path.len == 0) return 1;
            const hs_raw = st.getVarAlloc(alloc, "HISTSIZE") orelse "1000";
            const hsz = std.fmt.parseInt(usize, std.mem.trim(u8, hs_raw, " \t\n\r"), 10) catch 1000;
            if (explicit_path) {
                const rd = readHistoryLinesFrom(st, path, 0, 0, hsz, false, false) orelse return 1;
                if (rd.had_data) st.history_dirty = true;
                return 0;
            }
            const rd = readHistoryLinesFrom(st, path, st.history_file_offset, st.history_file_ino, hsz, true, true) orelse return 1;
            st.history_file_offset = rd.new_offset;
            st.history_file_ino = rd.file_ino;
            st.clearHistorySkip();
            if (rd.had_data or rd.reset) {
                st.history_dirty = true;
            }
            return 0;
        }
        if (std.mem.eql(u8, a1, "-r")) {
            const explicit_path = args.len > 2;
            const path = if (explicit_path) args[2] else resolveHistfile(alloc, st);
            if (path.len == 0) return 1;
            const hs_raw = st.getVarAlloc(alloc, "HISTSIZE") orelse "1000";
            const hsz = std.fmt.parseInt(usize, std.mem.trim(u8, hs_raw, " \t\n\r"), 10) catch 1000;
            const rd = readHistoryLinesFrom(st, path, 0, 0, hsz, false, false) orelse return 1;
            if (!explicit_path) {
                st.history_file_offset = rd.new_offset;
                st.history_file_ino = rd.file_ino;
                st.clearHistorySkip();
                st.history_appended_count = st.history.items.len;
            }
            st.history_dirty = true;
            return 0;
        }
    }

    const total = st.history.items.len;
    const start: usize = if (args.len > 1) blk: {
        const n = std.fmt.parseInt(usize, args[1], 10) catch total;
        break :blk if (n < total) total - n else 0;
    } else 0;

    var i = start;
    while (i < total) : (i += 1) {
        writeOutFmt(alloc, "{d: >5}  {s}\n", .{ i + 1, st.history.items[i] });
    }
    return 0;
}

fn resolveFcIndex(spec: []const u8, total: i64) i64 {
    const trimmed = std.mem.trim(u8, spec, " \t\n\r");
    if (std.fmt.parseInt(i64, trimmed, 10)) |n| {
        const idx = if (n < 0) total +| n else if (n > 0) n -| 1 else total -| 1;
        if (idx < 0) return 0;
        if (idx >= total) return if (total > 0) total - 1 else 0;
        return idx;
    } else |_| {}
    return 0;
}

fn builtinFc(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var list_mode = false;
    var no_nums = false;
    var reverse = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        if (fl[1] >= '0' and fl[1] <= '9') break;
        for (fl[1..]) |c| {
            if (c == 'l') list_mode = true else if (c == 'n') no_nums = true else if (c == 'r') reverse = true else if (c == 'e' and i + 1 < args.len) {
                i += 1;
                break;
            }
        }
        i += 1;
    }

    const total: i64 = @intCast(st.history.items.len);
    if (total == 0 or !list_mode) return 0;

    const first_idx: i64 = if (i < args.len)
        resolveFcIndex(args[i], total)
    else if (total > 16)
        total - 16
    else
        0;
    const last_idx: i64 = if (i + 1 < args.len)
        resolveFcIndex(args[i + 1], total)
    else
        total - 1;

    const lo = @min(first_idx, last_idx);
    const hi = @max(first_idx, last_idx);
    const rev = if (first_idx > last_idx) !reverse else reverse;

    var out: std.ArrayList(u8) = .empty;
    if (rev) {
        var idx = hi;
        while (idx >= lo) {
            const entry = st.history.items[@intCast(idx)];
            if (no_nums) {
                out.appendSlice(alloc, "\t ") catch {};
            } else {
                var nb: [32]u8 = undefined;
                const ns = std.fmt.bufPrint(&nb, "{d}\t ", .{idx + 1}) catch "\t ";
                out.appendSlice(alloc, ns) catch {};
            }
            out.appendSlice(alloc, entry) catch {};
            out.append(alloc, '\n') catch {};
            if (idx == 0) break;
            idx -= 1;
        }
    } else {
        var idx = lo;
        while (idx <= hi) : (idx += 1) {
            const entry = st.history.items[@intCast(idx)];
            if (no_nums) {
                out.appendSlice(alloc, "\t ") catch {};
            } else {
                var nb: [32]u8 = undefined;
                const ns = std.fmt.bufPrint(&nb, "{d}\t ", .{idx + 1}) catch "\t ";
                out.appendSlice(alloc, ns) catch {};
            }
            out.appendSlice(alloc, entry) catch {};
            out.append(alloc, '\n') catch {};
        }
    }
    _ = sys.writeFd(1, out.items);
    return 0;
}

// ---- bind / inputrc ----

const BindPair = struct { key: []const u8, target: []const u8 };

fn parseBindSpec(spec: []const u8) ?BindPair {
    const trimmed = std.mem.trim(u8, spec, " \t\n\r");
    if (trimmed.len < 4 or trimmed[0] != '"') return null;
    var i: usize = 1;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (c == '\\' and i + 1 < trimmed.len) {
            i += 2;
            continue;
        }
        if (c == '"') break;
        i += 1;
    }
    if (i >= trimmed.len) return null;
    const key = trimmed[1..i];
    const rest = std.mem.trim(u8, trimmed[i + 1 ..], " \t\n\r");
    if (!std.mem.startsWith(u8, rest, ":")) return null;
    const target = std.mem.trim(u8, rest[1..], " \t\n\r");
    if (target.len == 0) return null;
    return .{ .key = key, .target = target };
}

fn unquoteBindX(alloc: std.mem.Allocator, s: []const u8) []u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        const end = s.len - 1;
        while (i < end) {
            const c = s[i];
            if (c == '\\' and i + 1 < end) {
                const nx = s[i + 1];
                if (nx == '"' or nx == '\\') {
                    out.append(alloc, nx) catch {};
                    i += 2;
                    continue;
                }
            }
            out.append(alloc, c) catch {};
            i += 1;
        }
        return out.toOwnedSlice(alloc) catch &.{};
    }
    return alloc.dupe(u8, s) catch &.{};
}

fn asciiEqIcase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const la = if (ca >= 'A' and ca <= 'Z') ca + 32 else ca;
        const lb = if (cb >= 'A' and cb <= 'Z') cb + 32 else cb;
        if (la != lb) return false;
    }
    return true;
}

fn parseRlBool(val: []const u8) ?bool {
    const v = std.mem.trim(u8, val, " \t\n\r");
    if (asciiEqIcase(v, "on") or std.mem.eql(u8, v, "1") or asciiEqIcase(v, "true")) return true;
    if (asciiEqIcase(v, "off") or std.mem.eql(u8, v, "0") or asciiEqIcase(v, "false")) return false;
    return null;
}

fn applyReadlineSet(spec: []const u8, st: *ShellState) void {
    const trimmed = std.mem.trim(u8, spec, " \t\n\r");
    if (trimmed.len <= 4) return;
    const rest = std.mem.trim(u8, trimmed[3..], " \t\n\r");
    var sp: usize = 0;
    while (sp < rest.len and rest[sp] != ' ' and rest[sp] != '\t') : (sp += 1) {}
    if (sp == 0 or sp >= rest.len) return;
    const var_name = rest[0..sp];
    const val_str = std.mem.trim(u8, rest[sp..], " \t\n\r");
    const flag = parseRlBool(val_str) orelse return;
    if (asciiEqIcase(var_name, "completion-ignore-case")) {
        st.rl_completion_ignore_case = flag;
    } else if (asciiEqIcase(var_name, "completion-map-case")) {
        st.rl_completion_map_case = flag;
    }
}

pub fn loadInputrcFile(path: []const u8, st: *ShellState) bool {
    if (path.len == 0) return false;
    const fd = sys.openRedir(path, 0);
    if (fd < 0) return false;
    defer _ = sys.bbshell_close(fd);
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const content = sys.readAllFd(arena.allocator(), fd);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '$') continue;
        if (std.mem.startsWith(u8, line, "set ") or std.mem.startsWith(u8, line, "set\t")) {
            applyReadlineSet(line, st);
            continue;
        }
        if (parseBindSpec(line)) |pair| {
            _ = removeOwnedStrMap(st.alloc, &st.shell_bindings, pair.key);
            putOwnedStrMap(st.alloc, &st.key_bindings, pair.key, pair.target);
        }
    }
    return true;
}

fn builtinBind(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (args.len <= 1 or std.mem.eql(u8, args[1], "-p") or std.mem.eql(u8, args[1], "-P")) {
        var it = st.key_bindings.iterator();
        while (it.next()) |e| {
            writeOutFmt(alloc, "\"{s}\": {s}\n", .{ e.key_ptr.*, e.value_ptr.* });
        }
        return 0;
    }
    if (std.mem.eql(u8, args[1], "-X")) {
        var it = st.shell_bindings.iterator();
        while (it.next()) |e| {
            writeOutFmt(alloc, "\"{s}\": \"{s}\"\n", .{ e.key_ptr.*, e.value_ptr.* });
        }
        return 0;
    }
    if (std.mem.eql(u8, args[1], "-v") or std.mem.eql(u8, args[1], "-V")) {
        const ic: []const u8 = if (st.rl_completion_ignore_case) "on" else "off";
        const mc: []const u8 = if (st.rl_completion_map_case) "on" else "off";
        if (std.mem.eql(u8, args[1], "-v")) {
            writeOutFmt(alloc, "set completion-ignore-case {s}\n", .{ic});
            writeOutFmt(alloc, "set completion-map-case {s}\n", .{mc});
        } else {
            writeOutFmt(alloc, "completion-ignore-case is set to `{s}'\n", .{ic});
            writeOutFmt(alloc, "completion-map-case is set to `{s}'\n", .{mc});
        }
        return 0;
    }

    var i: usize = 1;
    var rc: i32 = 0;
    var keymap: []const u8 = "emacs";
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-m") and i + 1 < args.len) {
            keymap = args[i + 1];
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, a, "-r") and i + 1 < args.len) {
            _ = removeOwnedStrMap(st.alloc, &st.key_bindings, args[i + 1]);
            _ = removeOwnedStrMap(st.alloc, &st.shell_bindings, args[i + 1]);
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, a, "-x") and i + 1 < args.len) {
            if (parseBindSpec(args[i + 1])) |pair| {
                if (std.mem.startsWith(u8, keymap, "emacs")) {
                    _ = removeOwnedStrMap(st.alloc, &st.key_bindings, pair.key);
                    putOwnedStrMap(st.alloc, &st.shell_bindings, pair.key, unquoteBindX(alloc, pair.target));
                }
            }
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, a, "-f") and i + 1 < args.len) {
            if (!loadInputrcFile(args[i + 1], st)) rc = 1;
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "-u")) {
            i += if (i + 1 < args.len) 2 else 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "-P") or
            std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "-S") or
            std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "-V") or
            std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "-X"))
        {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "set ") or std.mem.startsWith(u8, a, "set\t")) {
            applyReadlineSet(a, st);
            i += 1;
            continue;
        }
        if (parseBindSpec(a)) |pair| {
            if (std.mem.startsWith(u8, keymap, "emacs")) {
                _ = removeOwnedStrMap(st.alloc, &st.shell_bindings, pair.key);
                putOwnedStrMap(st.alloc, &st.key_bindings, pair.key, pair.target);
            }
        } else {
            writeErrFmt(alloc, "bbshell: bind: invalid binding: {s}\n", .{a});
            rc = 1;
        }
        i += 1;
    }
    return rc;
}

// ---- caller / ulimit ----

fn builtinCaller(args: []const []const u8, st: *ShellState) i32 {
    const frame: usize = if (args.len > 1)
        (std.fmt.parseInt(usize, std.mem.trim(u8, args[1], " \t\n\r"), 10) catch return 1)
    else
        0;
    const depth = st.call_lines.items.len;
    if (frame >= depth) return 1;
    const idx = depth - 1 - frame;
    if (args.len > 1 and idx == 0 and st.source_stack.items.len == 0) return 1;
    const line = st.call_lines.items[idx];
    const file: []const u8 = if (idx < st.call_files.items.len) st.call_files.items[idx] else "NULL";
    if (args.len > 1) {
        const func: []const u8 = if (idx > 0 and idx - 1 < st.func_stack.items.len)
            st.func_stack.items[idx - 1]
        else
            "main";
        writeOutFmt(st.alloc, "{d} {s} {s}\n", .{ line, func, file });
    } else {
        writeOutFmt(st.alloc, "{d} {s}\n", .{ line, file });
    }
    return 0;
}

fn rlimitScale(kind: i32) i64 {
    if (kind == 1 or kind == 6) return 1024;
    if (kind == 2 or kind == 3) return 512;
    return 1;
}

fn formatRlimitVal(buf: *[32]u8, val: i64, scale: i64) []const u8 {
    if (val < 0) return "unlimited";
    return std.fmt.bufPrint(buf, "{d}", .{@divTrunc(val, scale)}) catch "0";
}

fn builtinUlimit(args: []const []const u8, st: *ShellState) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var soft = false;
    var hard = false;
    var show_all = false;
    var kind: i32 = 3;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const fl = args[i];
        if (std.mem.eql(u8, fl, "--")) {
            i += 1;
            break;
        }
        for (fl[1..]) |c| {
            switch (c) {
                'S' => soft = true,
                'H' => hard = true,
                'a' => show_all = true,
                'n' => kind = 0,
                's' => kind = 1,
                'c' => kind = 2,
                'f' => kind = 3,
                'u' => kind = 4,
                't' => kind = 5,
                'v' => kind = 6,
                else => {},
            }
        }
        i += 1;
    }

    const query_hard: i32 = if (hard and !soft) 1 else 0;
    if (show_all) {
        const entries = [_]struct { k: i32, label: []const u8 }{
            .{ .k = 2, .label = "core file size          (blocks, -c) " },
            .{ .k = 3, .label = "file size               (blocks, -f) " },
            .{ .k = 0, .label = "open files                      (-n) " },
            .{ .k = 1, .label = "stack size              (kbytes, -s) " },
            .{ .k = 5, .label = "cpu time               (seconds, -t) " },
            .{ .k = 4, .label = "max user processes              (-u) " },
            .{ .k = 6, .label = "virtual memory          (kbytes, -v) " },
        };
        var buf: [32]u8 = undefined;
        for (entries) |e| {
            const v = sys.bbshell_getrlimit_val(e.k, query_hard);
            if (v != -2) {
                const fs = formatRlimitVal(&buf, v, rlimitScale(e.k));
                writeOutFmt(alloc, "{s}{s}\n", .{ e.label, fs });
            }
        }
        return 0;
    }

    if (i >= args.len) {
        const v = sys.bbshell_getrlimit_val(kind, query_hard);
        if (v == -2) return 1;
        var buf: [32]u8 = undefined;
        const fs = formatRlimitVal(&buf, v, rlimitScale(kind));
        writeOutFmt(alloc, "{s}\n", .{fs});
        return 0;
    }

    const val_arg = args[i];
    const target_val: i64 = if (std.mem.eql(u8, val_arg, "unlimited"))
        -1
    else blk: {
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, val_arg, " \t\n\r"), 10) catch {
            writeErrFmt(alloc, "bbshell: ulimit: {s}: invalid number\n", .{val_arg});
            return 1;
        };
        break :blk n *| rlimitScale(kind);
    };

    const do_soft: i32 = if (soft or !hard) 1 else 0;
    const do_hard: i32 = if (hard or !soft) 1 else 0;
    if (sys.bbshell_setrlimit_val(kind, target_val, do_soft, do_hard) != 0) {
        sys.writeStderr("bbshell: ulimit: cannot modify limit\n");
        return 1;
    }
    return 0;
}

// ---- exit / return / break / continue / eval / exec ----

fn builtinExit(args: []const []const u8, st: *ShellState) i32 {
    const code: i32 = if (args.len > 1)
        @truncate(std.fmt.parseInt(i64, std.mem.trim(u8, args[1], " \t\n\r"), 10) catch 2)
    else
        st.last_status;
    st.should_exit = true;
    st.exit_code = code;
    return code;
}

fn builtinReturn(args: []const []const u8, st: *ShellState) i32 {
    const code: i32 = if (args.len > 1)
        @truncate(std.fmt.parseInt(i64, std.mem.trim(u8, args[1], " \t\n\r"), 10) catch 2)
    else
        st.last_status;
    st.should_return = true;
    return code;
}

fn builtinBreak(args: []const []const u8, st: *ShellState) i32 {
    const n: u64 = if (args.len > 1)
        (std.fmt.parseInt(u64, std.mem.trim(u8, args[1], " \t\n\r"), 10) catch 1)
    else
        1;
    if (st.loop_depth > 0) {
        st.break_count = if (n == 0) 1 else n;
    }
    return 0;
}

fn builtinContinue(args: []const []const u8, st: *ShellState) i32 {
    const n: u64 = if (args.len > 1)
        (std.fmt.parseInt(u64, std.mem.trim(u8, args[1], " \t\n\r"), 10) catch 1)
    else
        1;
    if (st.loop_depth > 0) {
        st.continue_count = if (n == 0) 1 else n;
    }
    return 0;
}

fn builtinEval(args: []const []const u8, st: *ShellState) i32 {
    if (args.len <= 1) return 0;
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var joined: std.ArrayList(u8) = .empty;
    for (args[1..], 0..) |a, idx| {
        if (idx > 0) joined.append(alloc, ' ') catch {};
        joined.appendSlice(alloc, a) catch {};
    }
    if (joined.items.len == 0) return 0;
    return exec.evalStr(st, joined.items);
}

fn builtinExec(args: []const []const u8, st: *ShellState) i32 {
    var k: usize = 1;
    while (k < args.len) {
        const a = args[k];
        if (std.mem.eql(u8, a, "--")) {
            k += 1;
            break;
        }
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "-l")) {
            k += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-a") and k + 1 < args.len) {
            k += 2;
            continue;
        }
        if (a.len > 1 and a[0] == '-') {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            writeErrFmt(arena.allocator(), "bbshell: exec: {s}: invalid option\n", .{a});
            return 2;
        }
        break;
    }
    if (k >= args.len) return 0;
    const ec = sys.execArgv(st.alloc, args[k..]);
    st.should_exit = true;
    st.exit_code = ec;
    return ec;
}
