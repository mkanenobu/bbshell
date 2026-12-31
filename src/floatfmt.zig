const std = @import("std");

// Pure-Zig C99/Bash `printf` floating-point formatter (`%f`, `%F`, `%e`, `%E`, `%g`, `%G`).
// Uses exact decimal significand + exponent arithmetic with round-half-to-even so there is
// zero dependency on libc `snprintf` or `strtod`.

const FloatKind = enum { finite, inf, nan };

const DecFloat = struct {
    kind: FloatKind,
    neg: bool,
    digits: []u8,
    exp10: i64,
};

fn asciiStartsIcase(s: []const u8, pos: usize, word: []const u8) bool {
    if (pos + word.len > s.len) return false;
    for (word, 0..) |b, i| {
        const a = s[pos + i];
        const la = if (a >= 'A' and a <= 'Z') a + 32 else a;
        const lb = if (b >= 'A' and b <= 'Z') b + 32 else b;
        if (la != lb) return false;
    }
    return true;
}

fn parseDecFloat(alloc: std.mem.Allocator, raw: []const u8) DecFloat {
    var i: usize = 0;
    const n = raw.len;
    while (i < n) : (i += 1) {
        const c = raw[i];
        if (c != ' ' and c != '\t' and c != '\n' and c != '\r') break;
    }
    var neg = false;
    if (i < n) {
        if (raw[i] == '-') {
            neg = true;
            i += 1;
        } else if (raw[i] == '+') {
            i += 1;
        }
    }
    if (asciiStartsIcase(raw, i, "inf")) {
        return .{ .kind = .inf, .neg = neg, .digits = &.{}, .exp10 = 0 };
    }
    if (asciiStartsIcase(raw, i, "nan")) {
        return .{ .kind = .nan, .neg = neg, .digits = &.{}, .exp10 = 0 };
    }

    var raw_digits: std.ArrayList(u8) = .empty;
    var seen_dot = false;
    var frac_digits: i64 = 0;
    while (i < n) {
        const c = raw[i];
        if (c >= '0' and c <= '9') {
            raw_digits.append(alloc, c - '0') catch {};
            if (seen_dot) frac_digits += 1;
            i += 1;
        } else if (c == '.' and !seen_dot) {
            seen_dot = true;
            i += 1;
        } else break;
    }
    if (raw_digits.items.len == 0) {
        return .{ .kind = .finite, .neg = false, .digits = &.{}, .exp10 = 0 };
    }

    var exp_part: i64 = 0;
    if (i < n and (raw[i] == 'e' or raw[i] == 'E')) {
        var j = i + 1;
        var exp_neg = false;
        if (j < n and (raw[j] == '+' or raw[j] == '-')) {
            exp_neg = raw[j] == '-';
            j += 1;
        }
        var has_exp = false;
        var ev: i64 = 0;
        while (j < n and raw[j] >= '0' and raw[j] <= '9') : (j += 1) {
            has_exp = true;
            if (ev < 1000000) ev = ev * 10 + (raw[j] - '0');
        }
        if (has_exp) exp_part = if (exp_neg) -ev else ev;
    }

    var first_nz: usize = 0;
    while (first_nz < raw_digits.items.len and raw_digits.items[first_nz] == 0) : (first_nz += 1) {}
    if (first_nz == raw_digits.items.len) {
        return .{ .kind = .finite, .neg = neg, .digits = &.{}, .exp10 = 0 };
    }

    const digits: []u8 = alloc.dupe(u8, raw_digits.items[first_nz..]) catch &.{};
    const exp10: i64 = (@as(i64, @intCast(raw_digits.items.len)) - frac_digits - 1) - @as(i64, @intCast(first_nz)) + exp_part;
    return .{ .kind = .finite, .neg = neg, .digits = digits, .exp10 = exp10 };
}

const RoundRes = struct { digits: []u8, exp10: i64 };

fn roundSig(alloc: std.mem.Allocator, digits: []const u8, exp10: i64, keep: i64) RoundRes {
    if (digits.len == 0 or keep < 0) return .{ .digits = &.{}, .exp10 = 0 };
    if (keep == 0) {
        const d0 = digits[0];
        var up = false;
        if (d0 > 5) {
            up = true;
        } else if (d0 == 5) {
            for (digits[1..]) |d| {
                if (d != 0) {
                    up = true;
                    break;
                }
            }
        }
        if (up) {
            const one = alloc.alloc(u8, 1) catch return .{ .digits = &.{}, .exp10 = 0 };
            one[0] = 1;
            return .{ .digits = one, .exp10 = exp10 + 1 };
        }
        return .{ .digits = &.{}, .exp10 = 0 };
    }

    const ku: usize = @intCast(keep);
    if (digits.len <= ku) {
        const out = alloc.alloc(u8, ku) catch return .{ .digits = &.{}, .exp10 = exp10 };
        @memcpy(out[0..digits.len], digits);
        if (ku > digits.len) @memset(out[digits.len..], 0);
        return .{ .digits = out, .exp10 = exp10 };
    }

    const d_next = digits[ku];
    var round_up = false;
    if (d_next > 5) {
        round_up = true;
    } else if (d_next == 5) {
        var rest_nz = false;
        for (digits[ku + 1 ..]) |d| {
            if (d != 0) {
                rest_nz = true;
                break;
            }
        }
        round_up = if (rest_nz) true else ((digits[ku - 1] & 1) == 1);
    }

    const out = alloc.dupe(u8, digits[0..ku]) catch return .{ .digits = &.{}, .exp10 = exp10 };
    var out_exp = exp10;
    if (round_up) {
        var carry = true;
        var pos = ku;
        while (pos > 0 and carry) {
            pos -= 1;
            if (out[pos] == 9) {
                out[pos] = 0;
            } else {
                out[pos] += 1;
                carry = false;
            }
        }
        if (carry) {
            out[0] = 1;
            if (out.len > 1) @memset(out[1..], 0);
            out_exp += 1;
        }
    }
    return .{ .digits = out, .exp10 = out_exp };
}

fn formatFixedBody(alloc: std.mem.Allocator, digits: []const u8, exp10: i64, prec: i64, trim_trailing: bool) []u8 {
    var out: std.ArrayList(u8) = .empty;
    if (digits.len == 0) {
        out.append(alloc, '0') catch {};
        if (prec > 0 and !trim_trailing) {
            out.append(alloc, '.') catch {};
            out.appendNTimes(alloc, '0', @intCast(prec)) catch {};
        }
        return out.toOwnedSlice(alloc) catch &.{};
    }

    var frac: std.ArrayList(u8) = .empty;
    if (exp10 >= 0) {
        const int_len: usize = @intCast(exp10 + 1);
        for (0..int_len) |i| {
            const d = if (i < digits.len) digits[i] else 0;
            out.append(alloc, '0' + d) catch {};
        }
        var j: i64 = 0;
        while (j < prec) : (j += 1) {
            const idx = int_len + @as(usize, @intCast(j));
            const d = if (idx < digits.len) digits[idx] else 0;
            frac.append(alloc, '0' + d) catch {};
        }
    } else {
        out.append(alloc, '0') catch {};
        const lead_zeros = -exp10 - 1;
        var emitted: i64 = 0;
        while (emitted < lead_zeros and emitted < prec) : (emitted += 1) {
            frac.append(alloc, '0') catch {};
        }
        var di: usize = 0;
        while (emitted < prec) : (emitted += 1) {
            const d = if (di < digits.len) digits[di] else 0;
            frac.append(alloc, '0' + d) catch {};
            di += 1;
        }
    }

    var frac_end = frac.items.len;
    if (trim_trailing) {
        while (frac_end > 0 and frac.items[frac_end - 1] == '0') : (frac_end -= 1) {}
    }
    if (frac_end > 0) {
        out.append(alloc, '.') catch {};
        out.appendSlice(alloc, frac.items[0..frac_end]) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn formatExpBody(alloc: std.mem.Allocator, digits: []const u8, exp10: i64, prec: i64, upper: bool, trim_trailing: bool) []u8 {
    var out: std.ArrayList(u8) = .empty;
    const d0 = if (digits.len > 0) digits[0] else 0;
    out.append(alloc, '0' + d0) catch {};

    var frac: std.ArrayList(u8) = .empty;
    var j: i64 = 0;
    while (j < prec) : (j += 1) {
        const idx: usize = @intCast(j + 1);
        const d = if (idx < digits.len) digits[idx] else 0;
        frac.append(alloc, '0' + d) catch {};
    }
    var frac_end = frac.items.len;
    if (trim_trailing) {
        while (frac_end > 0 and frac.items[frac_end - 1] == '0') : (frac_end -= 1) {}
    }
    if (frac_end > 0) {
        out.append(alloc, '.') catch {};
        out.appendSlice(alloc, frac.items[0..frac_end]) catch {};
    }

    out.append(alloc, if (upper) 'E' else 'e') catch {};
    var ev: i64 = if (digits.len == 0) 0 else exp10;
    if (ev < 0) {
        out.append(alloc, '-') catch {};
        ev = -ev;
    } else {
        out.append(alloc, '+') catch {};
    }
    if (ev < 10) out.append(alloc, '0') catch {};
    var ebuf: [32]u8 = undefined;
    const es = std.fmt.bufPrint(&ebuf, "{d}", .{ev}) catch "0";
    out.appendSlice(alloc, es) catch {};
    return out.toOwnedSlice(alloc) catch &.{};
}

/// Formats `val` according to C99/Bash `printf` floating-point rules (`%f`, `%F`, `%e`, `%E`, `%g`, `%G`).
/// `flags`: bit 1=`-`, bit 2=`0`, bit 4=`+`, bit 8=` `. `prec < 0` selects default precision (6).
pub fn formatFloat(out_alloc: std.mem.Allocator, spec: u8, width: i32, prec: i32, flags: i32, val: []const u8) []u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const left_align = (flags & 1) != 0;
    const zero_pad = (flags & 2) != 0 and !left_align;
    const plus_sign = (flags & 4) != 0;
    const space_sign = (flags & 8) != 0;
    const upper = spec == 'F' or spec == 'E' or spec == 'G';

    const df = parseDecFloat(alloc, val);
    const sign: []const u8 = if (df.neg) "-" else if (plus_sign) "+" else if (space_sign) " " else "";

    const body: []const u8 = switch (df.kind) {
        .inf => if (upper) "INF" else "inf",
        .nan => if (upper) "NAN" else "nan",
        .finite => blk: {
            if (spec == 'e' or spec == 'E') {
                const p: i64 = if (prec < 0) 6 else prec;
                if (df.digits.len == 0) {
                    break :blk formatExpBody(alloc, &.{}, 0, p, upper, false);
                }
                const r = roundSig(alloc, df.digits, df.exp10, 1 + p);
                break :blk formatExpBody(alloc, r.digits, r.exp10, p, upper, false);
            } else if (spec == 'g' or spec == 'G') {
                const p: i64 = if (prec < 0) 6 else if (prec == 0) 1 else prec;
                if (df.digits.len == 0) break :blk "0";
                const r = roundSig(alloc, df.digits, df.exp10, p);
                if (r.exp10 < -4 or r.exp10 >= p) {
                    break :blk formatExpBody(alloc, r.digits, r.exp10, p - 1, upper, true);
                }
                const frac_p = p - 1 - r.exp10;
                break :blk formatFixedBody(alloc, r.digits, r.exp10, if (frac_p > 0) frac_p else 0, true);
            } else {
                const p: i64 = if (prec < 0) 6 else prec;
                if (df.digits.len == 0) {
                    break :blk formatFixedBody(alloc, &.{}, 0, p, false);
                }
                const keep = df.exp10 + 1 + p;
                const r = roundSig(alloc, df.digits, df.exp10, keep);
                break :blk formatFixedBody(alloc, r.digits, r.exp10, p, false);
            }
        },
    };

    const min_w: usize = if (width > 0) @intCast(width) else 0;
    const cur_len = sign.len + body.len;
    if (cur_len >= min_w) {
        return std.fmt.allocPrint(out_alloc, "{s}{s}", .{ sign, body }) catch &.{};
    }
    const pad = min_w - cur_len;
    var out: std.ArrayList(u8) = .empty;
    if (left_align) {
        out.appendSlice(out_alloc, sign) catch {};
        out.appendSlice(out_alloc, body) catch {};
        out.appendNTimes(out_alloc, ' ', pad) catch {};
    } else if (zero_pad and df.kind == .finite) {
        out.appendSlice(out_alloc, sign) catch {};
        out.appendNTimes(out_alloc, '0', pad) catch {};
        out.appendSlice(out_alloc, body) catch {};
    } else {
        out.appendNTimes(out_alloc, ' ', pad) catch {};
        out.appendSlice(out_alloc, sign) catch {};
        out.appendSlice(out_alloc, body) catch {};
    }
    return out.toOwnedSlice(out_alloc) catch &.{};
}

test "pure Zig printf float formatter" {
    const a = std.testing.allocator;
    const cases = .{
        .{ 'f', 0, 2, 0, "3.14159", "3.14" },
        .{ 'f', 0, 2, 0, "2.555", "2.56" },
        .{ 'f', 0, 0, 0, "0.6", "1" },
        .{ 'f', 0, 0, 0, "2.5", "2" },
        .{ 'f', 0, 0, 0, "3.5", "4" },
        .{ 'f', 0, -1, 0, "42", "42.000000" },
        .{ 'f', 8, 2, 2, "-3.5", "-0003.50" },
        .{ 'f', 8, 2, 4, "3.5", "   +3.50" },
        .{ 'f', 8, 2, 1, "3.5", "3.50    " },
        .{ 'e', 0, 2, 0, "1234.5", "1.23e+03" },
        .{ 'E', 0, 3, 0, "0.00456", "4.560E-03" },
        .{ 'g', 0, -1, 0, "3.14000", "3.14" },
        .{ 'g', 0, -1, 0, "0.000012", "1.2e-05" },
        .{ 'g', 0, -1, 0, "1000000", "1e+06" },
        .{ 'F', 0, 2, 0, "inf", "INF" },
        .{ 'f', 0, 2, 0, "-inf", "-inf" },
        .{ 'f', 0, 2, 0, "nan", "nan" },
    };
    inline for (cases) |tc| {
        const res = formatFloat(a, tc[0], tc[1], tc[2], tc[3], tc[4]);
        defer a.free(res);
        try std.testing.expectEqualStrings(tc[5], res);
    }
}
