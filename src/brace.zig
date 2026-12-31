const std = @import("std");
const ast = @import("ast.zig");

fn findMatchingBrace(s: []const u8, open_idx: usize) ?usize {
    var depth: usize = 0;
    var i = open_idx;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn splitTopCommas(alloc: std.mem.Allocator, inner: []const u8) [][]const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        const c = inner[i];
        if (c == '\\' and i + 1 < inner.len) {
            i += 2;
            continue;
        }
        if (c == '{') {
            depth += 1;
        } else if (c == '}' and depth > 0) {
            depth -= 1;
        } else if (c == ',' and depth == 0) {
            items.append(alloc, inner[start..i]) catch {};
            start = i + 1;
        }
        i += 1;
    }
    items.append(alloc, inner[start..]) catch {};
    return items.toOwnedSlice(alloc) catch &.{};
}

fn isAsciiLetter(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z');
}

fn formatIntPad(alloc: std.mem.Allocator, n: i64, width: usize) []u8 {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return &.{};
    if (width == 0 or s.len >= width) {
        return alloc.dupe(u8, s) catch &.{};
    }
    const out = alloc.alloc(u8, width) catch return &.{};
    const pad = width - s.len;
    if (s[0] == '-') {
        out[0] = '-';
        @memset(out[1 .. 1 + pad], '0');
        @memcpy(out[1 + pad ..], s[1..]);
    } else {
        @memset(out[0..pad], '0');
        @memcpy(out[pad..], s);
    }
    return out;
}

fn tryExpandSequence(alloc: std.mem.Allocator, inner: []const u8) ?[][]u8 {
    var parts_buf: [4][]const u8 = undefined;
    var part_count: usize = 0;
    var it = std.mem.splitSequence(u8, inner, "..");
    while (it.next()) |seg| {
        if (part_count >= 4) return null;
        parts_buf[part_count] = seg;
        part_count += 1;
    }
    if (part_count != 2 and part_count != 3) return null;
    const s0 = parts_buf[0];
    const s1 = parts_buf[1];
    if (s0.len == 0 or s1.len == 0) return null;

    // Character range: {a..z} or {a..z..2}
    if (s0.len == 1 and s1.len == 1 and isAsciiLetter(s0[0]) and isAsciiLetter(s1[0])) {
        const a: i64 = s0[0];
        const b: i64 = s1[0];
        const step: i64 = if (part_count == 3) blk: {
            const p = std.fmt.parseInt(i64, parts_buf[2], 10) catch return null;
            if (p == 0) return null;
            break :blk if (p < 0) -p else p;
        } else 1;
        var out: std.ArrayList([]u8) = .empty;
        if (a <= b) {
            var cur = a;
            while (cur <= b) : (cur += step) {
                const s = alloc.alloc(u8, 1) catch break;
                s[0] = @intCast(cur);
                out.append(alloc, s) catch {};
            }
        } else {
            var cur = a;
            while (cur >= b) : (cur -= step) {
                const s = alloc.alloc(u8, 1) catch break;
                s[0] = @intCast(cur);
                out.append(alloc, s) catch {};
            }
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    // Integer range: {1..5} or {01..05} or {10..2..2}
    const a = std.fmt.parseInt(i64, s0, 10) catch return null;
    const b = std.fmt.parseInt(i64, s1, 10) catch return null;
    const step_u: u64 = if (part_count == 3) blk: {
        const p = std.fmt.parseInt(i64, parts_buf[2], 10) catch return null;
        if (p == 0) return null;
        break :blk if (p < 0) (0 -% @as(u64, @bitCast(p))) else @intCast(p);
    } else 1;

    var pad_w: usize = 0;
    if ((s0.len > 1 and s0[0] == '0') or (s1.len > 1 and s1[0] == '0')) {
        pad_w = @max(s0.len, s1.len);
    }

    var out: std.ArrayList([]u8) = .empty;
    const limit: usize = 10000;
    if (a <= b) {
        var cur = a;
        while (out.items.len < limit) {
            out.append(alloc, formatIntPad(alloc, cur, pad_w)) catch break;
            const rem = @as(u64, @bitCast(b)) -% @as(u64, @bitCast(cur));
            if (rem < step_u) break;
            cur = @bitCast(@as(u64, @bitCast(cur)) +% step_u);
        }
    } else {
        var cur = a;
        while (out.items.len < limit) {
            out.append(alloc, formatIntPad(alloc, cur, pad_w)) catch break;
            const rem = @as(u64, @bitCast(cur)) -% @as(u64, @bitCast(b));
            if (rem < step_u) break;
            cur = @bitCast(@as(u64, @bitCast(cur)) -% step_u);
        }
    }
    return out.toOwnedSlice(alloc) catch null;
}

pub fn expandLiteral(alloc: std.mem.Allocator, s: []const u8) [][]u8 {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (c == '{') {
            if (findMatchingBrace(s, i)) |close_idx| {
                const inner = s[i + 1 .. close_idx];
                const items = splitTopCommas(alloc, inner);
                if (items.len >= 2) {
                    const prefix = s[0..i];
                    const suffix = s[close_idx + 1 ..];
                    var out: std.ArrayList([]u8) = .empty;
                    for (items) |cand| {
                        const combined = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ prefix, cand, suffix }) catch continue;
                        const subs = expandLiteral(alloc, combined);
                        for (subs) |sub| out.append(alloc, sub) catch {};
                    }
                    return out.toOwnedSlice(alloc) catch &.{};
                }
                if (tryExpandSequence(alloc, inner)) |cands| {
                    const prefix = s[0..i];
                    const suffix = s[close_idx + 1 ..];
                    var out: std.ArrayList([]u8) = .empty;
                    for (cands) |cand| {
                        const combined = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ prefix, cand, suffix }) catch continue;
                        const subs = expandLiteral(alloc, combined);
                        for (subs) |sub| out.append(alloc, sub) catch {};
                    }
                    return out.toOwnedSlice(alloc) catch &.{};
                }
            }
        }
        i += 1;
    }
    const single = alloc.alloc([]u8, 1) catch return &.{};
    single[0] = alloc.dupe(u8, s) catch &.{};
    return single;
}

pub fn expandWord(alloc: std.mem.Allocator, w: ast.Word) []ast.Word {
    var has_brace = false;
    for (w.parts) |p| {
        switch (p) {
            .literal => |lit| {
                if (std.mem.indexOfScalar(u8, lit, '{') != null and std.mem.indexOfScalar(u8, lit, '}') != null) {
                    has_brace = true;
                    break;
                }
            },
            else => {},
        }
    }
    if (!has_brace) {
        const out = alloc.alloc(ast.Word, 1) catch return &.{};
        out[0] = w;
        return out;
    }

    var acc: std.ArrayList(std.ArrayList(ast.WordPart)) = .empty;
    acc.append(alloc, .empty) catch {};

    for (w.parts) |p| {
        switch (p) {
            .literal => |lit| {
                const alts = expandLiteral(alloc, lit);
                if (alts.len == 1) {
                    for (acc.items) |*v| v.append(alloc, .{ .literal = alts[0] }) catch {};
                } else {
                    var next: std.ArrayList(std.ArrayList(ast.WordPart)) = .empty;
                    for (acc.items) |base| {
                        for (alts) |a| {
                            var c: std.ArrayList(ast.WordPart) = .empty;
                            c.appendSlice(alloc, base.items) catch {};
                            c.append(alloc, .{ .literal = a }) catch {};
                            next.append(alloc, c) catch {};
                        }
                    }
                    acc = next;
                }
            },
            else => {
                for (acc.items) |*v| v.append(alloc, p) catch {};
            },
        }
    }

    const words = alloc.alloc(ast.Word, acc.items.len) catch return &.{};
    for (acc.items, 0..) |*parts, idx| {
        words[idx] = .{ .parts = parts.toOwnedSlice(alloc) catch &.{} };
    }
    return words;
}

test "bash brace expansion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r1 = expandLiteral(a, "pre{a,b,c}post");
    try std.testing.expectEqual(@as(usize, 3), r1.len);
    try std.testing.expectEqualStrings("preapost", r1[0]);
    try std.testing.expectEqualStrings("precpost", r1[2]);

    const r2 = expandLiteral(a, "{1..5..2}");
    try std.testing.expectEqual(@as(usize, 3), r2.len);
    try std.testing.expectEqualStrings("1", r2[0]);
    try std.testing.expectEqualStrings("3", r2[1]);
    try std.testing.expectEqualStrings("5", r2[2]);

    const r3 = expandLiteral(a, "{01..03}");
    try std.testing.expectEqual(@as(usize, 3), r3.len);
    try std.testing.expectEqualStrings("01", r3[0]);
    try std.testing.expectEqualStrings("03", r3[2]);

    const r4 = expandLiteral(a, "{a..c}");
    try std.testing.expectEqual(@as(usize, 3), r4.len);
    try std.testing.expectEqualStrings("a", r4[0]);
    try std.testing.expectEqualStrings("c", r4[2]);

    const r5 = expandLiteral(a, "{a,{b,c}}");
    try std.testing.expectEqual(@as(usize, 3), r5.len);
    try std.testing.expectEqualStrings("b", r5[1]);

    const r6 = expandLiteral(a, "{single}");
    try std.testing.expectEqual(@as(usize, 1), r6.len);
    try std.testing.expectEqualStrings("{single}", r6[0]);
}
