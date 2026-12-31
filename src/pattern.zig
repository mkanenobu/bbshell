const std = @import("std");

pub const MatchOpts = struct {
    nocase: bool = false,
    extglob: bool = false,
};

pub const ReplaceOpts = struct {
    all: bool = false,
    extglob: bool = false,
};

inline fn isCharBoundary(s: []const u8, idx: usize) bool {
    if (idx == 0 or idx >= s.len) return true;
    return (s[idx] & 0xC0) != 0x80;
}

fn asciiLowerAlloc(alloc: std.mem.Allocator, s: []const u8) []u8 {
    const out = alloc.alloc(u8, s.len) catch return &.{};
    for (s, 0..) |c, i| {
        out[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    }
    return out;
}

pub fn matchPatternWith(pat: []const u8, text: []const u8, opts: MatchOpts) bool {
    if (opts.nocase) {
        var buf_p: [512]u8 = undefined;
        var buf_t: [512]u8 = undefined;
        if (pat.len <= buf_p.len and text.len <= buf_t.len) {
            for (pat, 0..) |c, i| buf_p[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
            for (text, 0..) |c, i| buf_t[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
            return matchAt(buf_p[0..pat.len], 0, buf_t[0..text.len], 0, opts.extglob);
        }
        const alloc = std.heap.c_allocator;
        const lp = asciiLowerAlloc(alloc, pat);
        defer alloc.free(lp);
        const lt = asciiLowerAlloc(alloc, text);
        defer alloc.free(lt);
        return matchAt(lp, 0, lt, 0, opts.extglob);
    }
    return matchAt(pat, 0, text, 0, opts.extglob);
}

fn matchPosixClass(cls: []const u8, ch: u8) bool {
    if (std.mem.eql(u8, cls, "digit")) return ch >= '0' and ch <= '9';
    if (std.mem.eql(u8, cls, "lower")) return ch >= 'a' and ch <= 'z';
    if (std.mem.eql(u8, cls, "upper")) return ch >= 'A' and ch <= 'Z';
    if (std.mem.eql(u8, cls, "alpha")) return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z');
    if (std.mem.eql(u8, cls, "alnum")) return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9');
    if (std.mem.eql(u8, cls, "word")) return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
    if (std.mem.eql(u8, cls, "space")) return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 11 or ch == 12;
    if (std.mem.eql(u8, cls, "blank")) return ch == ' ' or ch == '\t';
    if (std.mem.eql(u8, cls, "xdigit")) return (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or (ch >= 'A' and ch <= 'F');
    if (std.mem.eql(u8, cls, "cntrl")) return ch < 32 or ch == 127;
    if (std.mem.eql(u8, cls, "graph")) return ch >= 33 and ch <= 126;
    if (std.mem.eql(u8, cls, "print")) return ch >= 32 and ch <= 126;
    if (std.mem.eql(u8, cls, "punct")) {
        return ch >= 33 and ch <= 126 and
            !((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9'));
    }
    return false;
}

fn findPosixClassEnd(pat: []const u8, i: usize) ?usize {
    if (i + 4 >= pat.len or pat[i] != '[' or pat[i + 1] != ':') return null;
    var j = i + 2;
    while (j + 1 < pat.len) : (j += 1) {
        if (pat[j] == ':' and pat[j + 1] == ']') return j + 2;
    }
    return null;
}

fn matchBracket(pat: []const u8, start: usize, ch: u8) ?usize {
    const n = pat.len;
    var i = start + 1;
    if (i >= n) return null;
    var negate = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < n) {
        const c = pat[i];
        if (c == ']' and !first) {
            const ok = if (negate) !matched else matched;
            return if (ok) i + 1 else null;
        }
        first = false;
        if (findPosixClassEnd(pat, i)) |cls_end| {
            if (matchPosixClass(pat[i + 2 .. cls_end - 2], ch)) matched = true;
            i = cls_end;
            continue;
        }
        var lo = c;
        if (c == '\\' and i + 1 < n) {
            i += 1;
            lo = pat[i];
        }
        if (i + 2 < n and pat[i + 1] == '-' and pat[i + 2] != ']') {
            const hi = pat[i + 2];
            if (ch >= lo and ch <= hi) matched = true;
            i += 3;
        } else {
            if (ch == lo) matched = true;
            i += 1;
        }
    }
    return null;
}

fn bracketClose(pat: []const u8, start: usize) ?usize {
    const n = pat.len;
    var i = start + 1;
    if (i < n and (pat[i] == '!' or pat[i] == '^')) i += 1;
    var first = true;
    while (i < n) {
        const c = pat[i];
        if (c == ']' and !first) return i + 1;
        first = false;
        if (findPosixClassEnd(pat, i)) |cls_end| {
            i = cls_end;
        } else if (c == '\\' and i + 1 < n) {
            i += 2;
        } else {
            i += 1;
        }
    }
    return null;
}

inline fn isExtglobPrefix(b: u8) bool {
    return b == '?' or b == '*' or b == '+' or b == '@' or b == '!';
}

fn findExtglobClose(pat: []const u8, open_paren: usize) ?usize {
    var depth: usize = 0;
    var i = open_paren;
    const n = pat.len;
    while (i < n) {
        const c = pat[i];
        if (c == '\\' and i + 1 < n) {
            i += 2;
            continue;
        }
        if (c == '[') {
            if (bracketClose(pat, i)) |next_i| {
                i = next_i;
                continue;
            }
        }
        if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn matchAnyAlt(inner: []const u8, seg: []const u8, extglob: bool) bool {
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    const n = inner.len;
    while (i < n) {
        const c = inner[i];
        if (c == '\\' and i + 1 < n) {
            i += 2;
            continue;
        }
        if (c == '[') {
            if (bracketClose(inner, i)) |next_i| {
                i = next_i;
                continue;
            }
        }
        if (c == '(') {
            depth += 1;
        } else if (c == ')' and depth > 0) {
            depth -= 1;
        } else if (c == '|' and depth == 0) {
            if (matchAt(inner[start..i], 0, seg, 0, extglob)) return true;
            start = i + 1;
        }
        i += 1;
    }
    return matchAt(inner[start..n], 0, seg, 0, extglob);
}

fn matchExtglobPlus(inner: []const u8, pat: []const u8, after: usize, text: []const u8, t: usize) bool {
    const tlen = text.len;
    if (matchAnyAlt(inner, "", true) and matchAt(pat, after, text, t, true)) return true;
    var k = t + 1;
    while (k <= tlen) : (k += 1) {
        if (isCharBoundary(text, k) and matchAnyAlt(inner, text[t..k], true)) {
            if (matchAt(pat, after, text, k, true)) return true;
            if (matchExtglobPlus(inner, pat, after, text, k)) return true;
        }
    }
    return false;
}

fn matchAt(pat: []const u8, pi: usize, text: []const u8, ti: usize, extglob: bool) bool {
    const plen = pat.len;
    const tlen = text.len;
    var p = pi;
    var t = ti;

    while (true) {
        if (p == plen) return t == tlen;
        const pc = pat[p];

        if (extglob and isExtglobPrefix(pc) and p + 1 < plen and pat[p + 1] == '(') {
            if (findExtglobClose(pat, p + 1)) |close_idx| {
                const inner = pat[p + 2 .. close_idx];
                const after = close_idx + 1;
                if (pc == '?') {
                    if (matchAt(pat, after, text, t, true)) return true;
                    var k = t;
                    while (k <= tlen) : (k += 1) {
                        if (isCharBoundary(text, k) and matchAnyAlt(inner, text[t..k], true) and
                            matchAt(pat, after, text, k, true)) return true;
                    }
                    return false;
                }
                if (pc == '@') {
                    var k = t;
                    while (k <= tlen) : (k += 1) {
                        if (isCharBoundary(text, k) and matchAnyAlt(inner, text[t..k], true) and
                            matchAt(pat, after, text, k, true)) return true;
                    }
                    return false;
                }
                if (pc == '*') {
                    if (matchAt(pat, after, text, t, true)) return true;
                    return matchExtglobPlus(inner, pat, after, text, t);
                }
                if (pc == '+') {
                    return matchExtglobPlus(inner, pat, after, text, t);
                }
                if (pc == '!') {
                    var k = t;
                    while (k <= tlen) : (k += 1) {
                        if (isCharBoundary(text, k) and !matchAnyAlt(inner, text[t..k], true) and
                            matchAt(pat, after, text, k, true)) return true;
                    }
                    return false;
                }
            }
        }

        if (pc == '*') {
            while (p + 1 < plen and pat[p + 1] == '*') : (p += 1) {}
            if (p + 1 == plen) return true;
            var k = t;
            while (k <= tlen) : (k += 1) {
                if (matchAt(pat, p + 1, text, k, extglob)) return true;
            }
            return false;
        }
        if (t == tlen) return false;
        if (pc == '?') {
            p += 1;
            t += 1;
            continue;
        }
        if (pc == '[') {
            if (bracketClose(pat, p) != null) {
                if (matchBracket(pat, p, text[t])) |next_p| {
                    p = next_p;
                    t += 1;
                    continue;
                }
                return false;
            }
            if (text[t] != '[') return false;
            p += 1;
            t += 1;
            continue;
        }
        if (pc == '\\' and p + 1 < plen) {
            if (text[t] != pat[p + 1]) return false;
            p += 2;
            t += 1;
            continue;
        }
        if (text[t] != pc) return false;
        p += 1;
        t += 1;
    }
}

fn trimLeadingStars(pat: []const u8) []const u8 {
    var i: usize = 0;
    while (i < pat.len and pat[i] == '*') : (i += 1) {}
    return pat[i..];
}

fn trimTrailingStars(pat: []const u8) []const u8 {
    var end = pat.len;
    while (end > 0 and pat[end - 1] == '*') : (end -= 1) {}
    return pat[0..end];
}

pub fn stripPrefixShort(alloc: std.mem.Allocator, text: []const u8, pat: []const u8, extglob: bool) []u8 {
    if (pat.len == 0) return alloc.dupe(u8, text) catch &.{};
    if (patIsPureLiteral(pat, extglob)) {
        if (std.mem.startsWith(u8, text, pat)) return alloc.dupe(u8, text[pat.len..]) catch &.{};
        return alloc.dupe(u8, text) catch &.{};
    }
    if (pat[0] == '*') {
        const rest = trimLeadingStars(pat);
        if (rest.len == 0) return alloc.dupe(u8, text) catch &.{};
        if (patIsPureLiteral(rest, extglob)) {
            if (std.mem.indexOf(u8, text, rest)) |idx| {
                return alloc.dupe(u8, text[idx + rest.len ..]) catch &.{};
            }
            return alloc.dupe(u8, text) catch &.{};
        }
    }
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (isCharBoundary(text, i) and matchAt(pat, 0, text[0..i], 0, extglob)) {
            return alloc.dupe(u8, text[i..]) catch &.{};
        }
    }
    return alloc.dupe(u8, text) catch &.{};
}

pub fn stripPrefixLong(alloc: std.mem.Allocator, text: []const u8, pat: []const u8, extglob: bool) []u8 {
    if (pat.len == 0) return alloc.dupe(u8, text) catch &.{};
    if (patIsPureLiteral(pat, extglob)) {
        if (std.mem.startsWith(u8, text, pat)) return alloc.dupe(u8, text[pat.len..]) catch &.{};
        return alloc.dupe(u8, text) catch &.{};
    }
    if (pat[0] == '*') {
        const rest = trimLeadingStars(pat);
        if (rest.len == 0) return alloc.dupe(u8, "") catch &.{};
        if (patIsPureLiteral(rest, extglob)) {
            if (std.mem.lastIndexOf(u8, text, rest)) |idx| {
                return alloc.dupe(u8, text[idx + rest.len ..]) catch &.{};
            }
            return alloc.dupe(u8, text) catch &.{};
        }
    }
    var i = text.len;
    while (true) {
        if (isCharBoundary(text, i) and matchAt(pat, 0, text[0..i], 0, extglob)) {
            return alloc.dupe(u8, text[i..]) catch &.{};
        }
        if (i == 0) break;
        i -= 1;
    }
    return alloc.dupe(u8, text) catch &.{};
}

pub fn stripSuffixShort(alloc: std.mem.Allocator, text: []const u8, pat: []const u8, extglob: bool) []u8 {
    if (pat.len == 0) return alloc.dupe(u8, text) catch &.{};
    if (patIsPureLiteral(pat, extglob)) {
        if (std.mem.endsWith(u8, text, pat)) return alloc.dupe(u8, text[0 .. text.len - pat.len]) catch &.{};
        return alloc.dupe(u8, text) catch &.{};
    }
    if (pat[pat.len - 1] == '*') {
        const head = trimTrailingStars(pat);
        if (head.len == 0) return alloc.dupe(u8, text) catch &.{};
        if (patIsPureLiteral(head, extglob)) {
            if (std.mem.lastIndexOf(u8, text, head)) |idx| {
                return alloc.dupe(u8, text[0..idx]) catch &.{};
            }
            return alloc.dupe(u8, text) catch &.{};
        }
    }
    var i = text.len;
    while (true) {
        if (isCharBoundary(text, i) and matchAt(pat, 0, text[i..], 0, extglob)) {
            return alloc.dupe(u8, text[0..i]) catch &.{};
        }
        if (i == 0) break;
        i -= 1;
    }
    return alloc.dupe(u8, text) catch &.{};
}

pub fn stripSuffixLong(alloc: std.mem.Allocator, text: []const u8, pat: []const u8, extglob: bool) []u8 {
    if (pat.len == 0) return alloc.dupe(u8, text) catch &.{};
    if (patIsPureLiteral(pat, extglob)) {
        if (std.mem.endsWith(u8, text, pat)) return alloc.dupe(u8, text[0 .. text.len - pat.len]) catch &.{};
        return alloc.dupe(u8, text) catch &.{};
    }
    if (pat[pat.len - 1] == '*') {
        const head = trimTrailingStars(pat);
        if (head.len == 0) return alloc.dupe(u8, "") catch &.{};
        if (patIsPureLiteral(head, extglob)) {
            if (std.mem.indexOf(u8, text, head)) |idx| {
                return alloc.dupe(u8, text[0..idx]) catch &.{};
            }
            return alloc.dupe(u8, text) catch &.{};
        }
    }
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (isCharBoundary(text, i) and matchAt(pat, 0, text[i..], 0, extglob)) {
            return alloc.dupe(u8, text[0..i]) catch &.{};
        }
    }
    return alloc.dupe(u8, text) catch &.{};
}

fn patIsPureLiteral(pat: []const u8, extglob: bool) bool {
    for (pat, 0..) |c, i| {
        if (c == '*' or c == '?' or c == '[' or c == '\\') return false;
        if (extglob and (c == '+' or c == '@' or c == '!') and i + 1 < pat.len and pat[i + 1] == '(') return false;
    }
    return true;
}

fn patRequiredFirstByte(pat: []const u8, extglob: bool) ?u8 {
    if (pat.len == 0) return null;
    const c = pat[0];
    if (c == '*' or c == '?' or c == '[' or c == '\\') return null;
    if (extglob and (c == '+' or c == '@' or c == '!') and pat.len > 1 and pat[1] == '(') return null;
    return c;
}

fn patFixedCharLen(pat: []const u8, extglob: bool) ?usize {
    var i: usize = 0;
    var chars: usize = 0;
    while (i < pat.len) {
        const c = pat[i];
        if (c == '*') return null;
        if (extglob and (c == '?' or c == '+' or c == '@' or c == '!') and i + 1 < pat.len and pat[i + 1] == '(') return null;
        if (c == '\\') {
            i = if (i + 1 < pat.len) i + 2 else i + 1;
            chars += 1;
            continue;
        }
        if (c == '?') {
            i += 1;
            chars += 1;
            continue;
        }
        if (c == '[') {
            var j = i + 1;
            if (j < pat.len and (pat[j] == '!' or pat[j] == '^')) j += 1;
            if (j < pat.len and pat[j] == ']') j += 1;
            var closed = false;
            while (j < pat.len) {
                if (pat[j] == '[' and j + 1 < pat.len and (pat[j + 1] == ':' or pat[j + 1] == '.' or pat[j + 1] == '=')) {
                    const delim = pat[j + 1];
                    j += 2;
                    while (j + 1 < pat.len and !(pat[j] == delim and pat[j + 1] == ']')) : (j += 1) {}
                    if (j + 1 < pat.len) j += 2 else break;
                    continue;
                }
                if (pat[j] == ']') {
                    j += 1;
                    closed = true;
                    break;
                }
                j += 1;
            }
            i = if (closed) j else i + 1;
            chars += 1;
            continue;
        }
        var next_i = i + 1;
        while (next_i < pat.len and !isCharBoundary(pat, next_i)) : (next_i += 1) {}
        i = next_i;
        chars += 1;
    }
    return chars;
}

fn advanceNChars(text: []const u8, start: usize, count: usize) ?usize {
    var pos = start;
    var k: usize = 0;
    while (k < count) : (k += 1) {
        if (pos >= text.len) return null;
        pos += 1;
        while (pos < text.len and !isCharBoundary(text, pos)) : (pos += 1) {}
    }
    return pos;
}

pub fn replacePattern(alloc: std.mem.Allocator, text: []const u8, pat: []const u8, rep: []const u8, opts: ReplaceOpts) []u8 {
    if (pat.len == 0) return alloc.dupe(u8, text) catch &.{};

    // Prefix-anchored: ${var/#pat/rep}
    if (!opts.all and pat[0] == '#') {
        const p = pat[1..];
        if (patIsPureLiteral(p, opts.extglob)) {
            if (std.mem.startsWith(u8, text, p)) {
                return std.fmt.allocPrint(alloc, "{s}{s}", .{ rep, text[p.len..] }) catch &.{};
            }
            return alloc.dupe(u8, text) catch &.{};
        }
        if (patFixedCharLen(p, opts.extglob)) |k| {
            if (advanceNChars(text, 0, k)) |end_k| {
                if (matchAt(p, 0, text[0..end_k], 0, opts.extglob)) {
                    return std.fmt.allocPrint(alloc, "{s}{s}", .{ rep, text[end_k..] }) catch &.{};
                }
            }
            return alloc.dupe(u8, text) catch &.{};
        }
        var end = text.len;
        while (true) {
            if (isCharBoundary(text, end) and matchAt(p, 0, text[0..end], 0, opts.extglob)) {
                return std.fmt.allocPrint(alloc, "{s}{s}", .{ rep, text[end..] }) catch &.{};
            }
            if (end == 0) break;
            end -= 1;
        }
        return alloc.dupe(u8, text) catch &.{};
    }

    // Suffix-anchored: ${var/%pat/rep}
    if (!opts.all and pat[0] == '%') {
        const p = pat[1..];
        if (patIsPureLiteral(p, opts.extglob)) {
            if (std.mem.endsWith(u8, text, p)) {
                return std.fmt.allocPrint(alloc, "{s}{s}", .{ text[0 .. text.len - p.len], rep }) catch &.{};
            }
            return alloc.dupe(u8, text) catch &.{};
        }
        var start: usize = 0;
        while (start <= text.len) : (start += 1) {
            if (isCharBoundary(text, start) and matchAt(p, 0, text[start..], 0, opts.extglob)) {
                return std.fmt.allocPrint(alloc, "{s}{s}", .{ text[0..start], rep }) catch &.{};
            }
        }
        return alloc.dupe(u8, text) catch &.{};
    }

    // O(N) literal fast path
    if (patIsPureLiteral(pat, opts.extglob)) {
        var out: std.ArrayList(u8) = .empty;
        var pos: usize = 0;
        while (pos < text.len) {
            if (std.mem.indexOf(u8, text[pos..], pat)) |rel| {
                out.appendSlice(alloc, text[pos .. pos + rel]) catch {};
                out.appendSlice(alloc, rep) catch {};
                pos += rel + pat.len;
                if (!opts.all) {
                    out.appendSlice(alloc, text[pos..]) catch {};
                    break;
                }
            } else {
                out.appendSlice(alloc, text[pos..]) catch {};
                break;
            }
        }
        return out.toOwnedSlice(alloc) catch &.{};
    }

    // O(N) `*<literal>` fast path
    if (pat.len > 1 and pat[0] == '*' and patIsPureLiteral(pat[1..], opts.extglob)) {
        const lit = pat[1..];
        if (std.mem.lastIndexOf(u8, text, lit)) |last| {
            const end = last + lit.len;
            return std.fmt.allocPrint(alloc, "{s}{s}", .{ rep, text[end..] }) catch &.{};
        }
        return alloc.dupe(u8, text) catch &.{};
    }

    // O(N) fixed-length glob fast path
    if (patFixedCharLen(pat, opts.extglob)) |fixed_k| {
        if (fixed_k > 0) {
            var out: std.ArrayList(u8) = .empty;
            var pos: usize = 0;
            while (pos < text.len) {
                if (!isCharBoundary(text, pos)) {
                    pos += 1;
                    continue;
                }
                if (advanceNChars(text, pos, fixed_k)) |end_k| {
                    if (matchAt(pat, 0, text[pos..end_k], 0, opts.extglob)) {
                        out.appendSlice(alloc, rep) catch {};
                        pos = end_k;
                        if (!opts.all) {
                            out.appendSlice(alloc, text[pos..]) catch {};
                            break;
                        }
                        continue;
                    }
                } else {
                    out.appendSlice(alloc, text[pos..]) catch {};
                    break;
                }
                var next_pos = pos + 1;
                while (next_pos < text.len and !isCharBoundary(text, next_pos)) : (next_pos += 1) {}
                out.appendSlice(alloc, text[pos..next_pos]) catch {};
                pos = next_pos;
            }
            return out.toOwnedSlice(alloc) catch &.{};
        }
    }

    const first_byte = patRequiredFirstByte(pat, opts.extglob);
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        if (!isCharBoundary(text, pos)) {
            pos += 1;
            continue;
        }
        if (first_byte) |fb| {
            if (text[pos] != fb) {
                var next_pos = pos + 1;
                while (next_pos < text.len and !isCharBoundary(text, next_pos)) : (next_pos += 1) {}
                out.appendSlice(alloc, text[pos..next_pos]) catch {};
                pos = next_pos;
                continue;
            }
        }
        var end = text.len;
        var matched = false;
        while (end > pos) : (end -= 1) {
            if (isCharBoundary(text, end) and matchAt(pat, 0, text[pos..end], 0, opts.extglob)) {
                out.appendSlice(alloc, rep) catch {};
                pos = end;
                matched = true;
                break;
            }
        }
        if (matched) {
            if (!opts.all) {
                out.appendSlice(alloc, text[pos..]) catch {};
                break;
            }
        } else {
            var next_pos = pos + 1;
            while (next_pos < text.len and !isCharBoundary(text, next_pos)) : (next_pos += 1) {}
            out.appendSlice(alloc, text[pos..next_pos]) catch {};
            pos = next_pos;
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

test "shell pattern matching, prefix/suffix stripping, and bash extglob" {
    const a = std.testing.allocator;
    try std.testing.expect(matchPatternWith("*.tar.gz", "archive.tar.gz", .{}));
    try std.testing.expect(!matchPatternWith("*.tar.gz", "archive.zip", .{}));
    try std.testing.expect(matchPatternWith("foo?bar", "fooXbar", .{}));
    try std.testing.expect(matchPatternWith("[a-z][0-9]", "k7", .{}));
    try std.testing.expect(!matchPatternWith("[!0-9]", "5", .{}));
    try std.testing.expect(matchPatternWith("[!0-9]", "a", .{}));

    const path = "/usr/local/bin/bbshell";
    const s1 = stripPrefixShort(a, path, "*/", false);
    defer a.free(s1);
    try std.testing.expectEqualStrings("usr/local/bin/bbshell", s1);
    const s2 = stripPrefixLong(a, path, "*/", false);
    defer a.free(s2);
    try std.testing.expectEqualStrings("bbshell", s2);
    const s3 = stripSuffixShort(a, path, "/*", false);
    defer a.free(s3);
    try std.testing.expectEqualStrings("/usr/local/bin", s3);
    const s4 = stripSuffixLong(a, path, "/*", false);
    defer a.free(s4);
    try std.testing.expectEqualStrings("", s4);

    const r1 = replacePattern(a, "foo-bar-foo", "foo", "baz", .{ .all = false });
    defer a.free(r1);
    try std.testing.expectEqualStrings("baz-bar-foo", r1);
    const r2 = replacePattern(a, "foo-bar-foo", "foo", "baz", .{ .all = true });
    defer a.free(r2);
    try std.testing.expectEqualStrings("baz-bar-baz", r2);
    const r3 = replacePattern(a, "abc123", "#abc", "XYZ", .{ .all = false });
    defer a.free(r3);
    try std.testing.expectEqualStrings("XYZ123", r3);
    const r4 = replacePattern(a, "abc123", "%123", "999", .{ .all = false });
    defer a.free(r4);
    try std.testing.expectEqualStrings("abc999", r4);

    const ext: MatchOpts = .{ .extglob = true };
    try std.testing.expect(matchPatternWith("@(foo|bar).c", "foo.c", ext));
    try std.testing.expect(matchPatternWith("@(foo|bar).c", "bar.c", ext));
    try std.testing.expect(!matchPatternWith("@(foo|bar).c", "baz.c", ext));
    try std.testing.expect(matchPatternWith("+(a|b)z", "abbaz", ext));
    try std.testing.expect(!matchPatternWith("+(a|b)z", "z", ext));
    try std.testing.expect(matchPatternWith("*(a|b)z", "z", ext));
    try std.testing.expect(matchPatternWith("a?(bc)d", "ad", ext));
    try std.testing.expect(matchPatternWith("a?(bc)d", "abcd", ext));
    try std.testing.expect(!matchPatternWith("a?(bc)d", "abcbcd", ext));
    try std.testing.expect(matchPatternWith("!(*.tmp)", "hello.zig", ext));
    try std.testing.expect(!matchPatternWith("!(*.tmp)", "hello.tmp", ext));
}
