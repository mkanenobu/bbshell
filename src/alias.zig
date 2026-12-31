const std = @import("std");

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r';
}

fn isMeta(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n' or
        b == '|' or b == '&' or b == ';' or b == '(' or b == ')' or b == '<' or b == '>';
}

fn isCmdPosKeyword(w: []const u8) bool {
    return std.mem.eql(u8, w, "then") or std.mem.eql(u8, w, "do") or
        std.mem.eql(u8, w, "else") or std.mem.eql(u8, w, "elif") or
        std.mem.eql(u8, w, "!") or std.mem.eql(u8, w, "{");
}

fn looksLikeAssign(w: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return false;
    if (eq == 0) return false;
    const b0 = w[0];
    if (!((b0 >= 'a' and b0 <= 'z') or (b0 >= 'A' and b0 <= 'Z') or b0 == '_')) return false;
    for (w[1..eq]) |b| {
        if (!((b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_')) {
            return false;
        }
    }
    return true;
}

fn expandWithSeen(
    alloc: std.mem.Allocator,
    src: []const u8,
    aliases: *const std.StringHashMap([]u8),
    seen: *const std.StringHashMap(void),
) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const n = src.len;
    var cmd_pos = true;

    while (i < n) {
        const c = src[i];
        if (isBlank(c)) {
            out.append(alloc, c) catch {};
            i += 1;
            continue;
        }
        if (c == '\n' or c == ';' or c == '|' or c == '&' or c == '(') {
            out.append(alloc, c) catch {};
            i += 1;
            cmd_pos = true;
            continue;
        }
        if (c == ')' or c == '<' or c == '>') {
            out.append(alloc, c) catch {};
            i += 1;
            cmd_pos = false;
            continue;
        }
        if (c == '#') {
            while (i < n and src[i] != '\n') : (i += 1) {
                out.append(alloc, src[i]) catch {};
            }
            continue;
        }

        const start = i;
        var plain = true;
        while (i < n and !isMeta(src[i])) {
            const ch = src[i];
            if (ch == '\'') {
                plain = false;
                i += 1;
                while (i < n and src[i] != '\'') : (i += 1) {}
                if (i < n) i += 1;
            } else if (ch == '"') {
                plain = false;
                i += 1;
                while (i < n and src[i] != '"') {
                    if (src[i] == '\\' and i + 1 < n) i += 2 else i += 1;
                }
                if (i < n) i += 1;
            } else if (ch == '\\') {
                plain = false;
                i += 1;
                if (i < n) i += 1;
            } else {
                i += 1;
            }
        }

        const word = src[start..i];
        if (cmd_pos and plain and !seen.contains(word)) {
            if (aliases.get(word)) |val| {
                var next_seen = std.StringHashMap(void).init(alloc);
                defer next_seen.deinit();
                var it = seen.keyIterator();
                while (it.next()) |k| next_seen.put(k.*, {}) catch {};
                next_seen.put(word, {}) catch {};
                const expanded = expandWithSeen(alloc, val, aliases, &next_seen);
                defer alloc.free(expanded);
                out.appendSlice(alloc, expanded) catch {};
                cmd_pos = val.len > 0 and isBlank(val[val.len - 1]);
                continue;
            }
        }

        out.appendSlice(alloc, word) catch {};
        if (cmd_pos and plain and (isCmdPosKeyword(word) or looksLikeAssign(word))) {
            cmd_pos = true;
        } else {
            cmd_pos = false;
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

pub fn expand(alloc: std.mem.Allocator, src: []const u8, aliases: *const std.StringHashMap([]u8)) []u8 {
    if (aliases.count() == 0) {
        return alloc.dupe(u8, src) catch &.{};
    }
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    return expandWithSeen(alloc, src, aliases, &seen);
}

test "alias expansion with chaining and cycle protection" {
    const alloc = std.testing.allocator;
    var m = std.StringHashMap([]u8).init(alloc);
    defer m.deinit();
    try m.put("ll", @constCast("ls -la"));
    try m.put("run", @constCast("env "));
    try m.put("ls", @constCast("ls --color=auto"));

    const r1 = expand(alloc, "ll /tmp", &m);
    defer alloc.free(r1);
    try std.testing.expectEqualStrings("ls --color=auto -la /tmp", r1);

    const r2 = expand(alloc, "run ll", &m);
    defer alloc.free(r2);
    try std.testing.expectEqualStrings("env  ls --color=auto -la", r2);

    const r3 = expand(alloc, "echo ll", &m);
    defer alloc.free(r3);
    try std.testing.expectEqualStrings("echo ll", r3);

    const r4 = expand(alloc, "'ll'", &m);
    defer alloc.free(r4);
    try std.testing.expectEqualStrings("'ll'", r4);

    const r5 = expand(alloc, "FOO=1 ll", &m);
    defer alloc.free(r5);
    try std.testing.expectEqualStrings("FOO=1 ls --color=auto -la", r5);
}
