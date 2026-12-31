const std = @import("std");
const state_mod = @import("state.zig");
const sys = @import("sys.zig");
const ShellState = state_mod.ShellState;

pub const ArithError = error{
    DivByZero,
    SyntaxError,
    UnboundVar,
    RecursionLimit,
    NegativeExponent,
};

const ArithSub = union(enum) {
    indexed: i64,
    assoc: []u8,
};

inline fn isIdentStart(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_';
}

inline fn isIdentCont(b: u8) bool {
    return isIdentStart(b) or (b >= '0' and b <= '9');
}

fn baseDigitVal(c: u8, base: i64) ?i64 {
    const d: i64 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'z') 10 + (c - 'a') else if (c >= 'A' and c <= 'Z') (if (base <= 36) 10 + (c - 'A') else 36 + (c - 'A')) else if (c == '@') 62 else if (c == '_') 63 else return null;
    if (d >= base) return null;
    return d;
}

pub fn parseIntLiteral(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var neg = false;
    var idx: usize = 0;
    if (s[0] == '-') {
        neg = true;
        idx = 1;
    } else if (s[0] == '+') {
        idx = 1;
    }
    if (idx >= s.len) return null;

    const rest = s[idx..];
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash_pos| {
        const base_s = rest[0..hash_pos];
        const num_s = rest[hash_pos + 1 ..];
        if (base_s.len == 0 or num_s.len == 0) return null;
        const base = std.fmt.parseInt(i64, base_s, 10) catch return null;
        if (base < 2 or base > 64) return null;
        var val: i64 = 0;
        for (num_s) |c| {
            const d = baseDigitVal(c, base) orelse return null;
            val = val *% base +% d;
        }
        return if (neg) 0 -% val else val;
    }

    var val: i64 = 0;
    if (idx + 2 <= s.len and s[idx] == '0' and (s[idx + 1] == 'x' or s[idx + 1] == 'X')) {
        idx += 2;
        if (idx >= s.len) return null;
        while (idx < s.len) : (idx += 1) {
            const c = s[idx];
            const d: i64 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') 10 + (c - 'a') else if (c >= 'A' and c <= 'F') 10 + (c - 'A') else return null;
            val = val *% 16 +% d;
        }
    } else if (s[idx] == '0' and idx + 1 < s.len) {
        idx += 1;
        while (idx < s.len) : (idx += 1) {
            const c = s[idx];
            if (c < '0' or c > '7') return null;
            val = val *% 8 +% (c - '0');
        }
    } else {
        while (idx < s.len) : (idx += 1) {
            const c = s[idx];
            if (c < '0' or c > '9') return null;
            val = val *% 10 +% (c - '0');
        }
    }
    return if (neg) 0 -% val else val;
}

const ArithParser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    eval_enabled: bool = true,
    depth: usize = 0,

    fn skipWs(self: *ArithParser) void {
        while (self.pos < self.src.len) : (self.pos += 1) {
            const b = self.src[self.pos];
            if (b != ' ' and b != '\t' and b != '\n' and b != '\r') break;
        }
    }

    fn peek(self: *const ArithParser) u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else 0;
    }

    fn peek2(self: *const ArithParser) u8 {
        return if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;
    }

    fn evalStrAsInt(self: *ArithParser, st: *ShellState, raw: []const u8) ArithError!i64 {
        const trimmed = std.mem.trim(u8, raw, " \t\n\r");
        if (trimmed.len == 0) return 0;
        if (parseIntLiteral(trimmed)) |n| return n;
        if (self.depth >= 16) return error.RecursionLimit;
        return evalWithDepth(trimmed, st, self.depth + 1);
    }

    fn readVarInt(self: *ArithParser, st: *ShellState, name: []const u8) ArithError!i64 {
        if (st.getVarFastSlice(name)) |val_s| {
            return self.evalStrAsInt(st, val_s);
        }
        if (st.getVarAlloc(self.alloc, name)) |val_s| {
            return self.evalStrAsInt(st, val_s);
        }
        if (st.nounset) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(name);
            sys.writeStderr(": unbound variable\n");
            st.should_exit = true;
            st.exit_code = 127;
            return error.UnboundVar;
        }
        return 0;
    }

    fn writeVarInt(st: *ShellState, name: []const u8, val: i64) void {
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch return;
        st.setVar(name, s);
    }

    fn readAssocInt(self: *ArithParser, st: *ShellState, name: []const u8, key: []const u8) ArithError!i64 {
        if (st.getAssocElemAlloc(self.alloc, name, key)) |val_s| {
            return self.evalStrAsInt(st, val_s);
        }
        return 0;
    }

    fn writeAssocInt(st: *ShellState, name: []const u8, key: []const u8, val: i64) void {
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch return;
        _ = st.setAssocElem(name, key, s, false);
    }

    fn readArrayInt(self: *ArithParser, st: *ShellState, name: []const u8, idx: i64) ArithError!i64 {
        if (st.getIndexedElemAlloc(self.alloc, name, idx)) |val_s| {
            return self.evalStrAsInt(st, val_s);
        }
        return 0;
    }

    fn writeArrayInt(st: *ShellState, name: []const u8, idx: i64, val: i64) void {
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch return;
        _ = st.setIndexedElem(name, idx, s, false);
    }

    fn readAssocKey(self: *ArithParser, st: *ShellState) ArithError![]u8 {
        const start = self.pos;
        var depth: usize = 1;
        var in_sq = false;
        var in_dq = false;
        while (self.pos < self.src.len) {
            const ch = self.peek();
            if (in_sq) {
                if (ch == '\'') in_sq = false;
                self.pos += 1;
                continue;
            }
            if (in_dq) {
                if (ch == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 2;
                    continue;
                }
                if (ch == '"') in_dq = false;
                self.pos += 1;
                continue;
            }
            if (ch == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (ch == '\'') {
                in_sq = true;
                self.pos += 1;
            } else if (ch == '"') {
                in_dq = true;
                self.pos += 1;
            } else if (ch == '[') {
                depth += 1;
                self.pos += 1;
            } else if (ch == ']') {
                depth -= 1;
                if (depth == 0) {
                    const raw = self.src[start..self.pos];
                    self.pos += 1;
                    if (raw.len >= 2 and raw[0] == '\'' and raw[raw.len - 1] == '\'') {
                        return self.alloc.dupe(u8, raw[1 .. raw.len - 1]) catch &.{};
                    }
                    const inner = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"')
                        raw[1 .. raw.len - 1]
                    else
                        raw;
                    if (std.mem.indexOfScalar(u8, inner, '$') != null) {
                        var exp: std.ArrayList(u8) = .empty;
                        var j: usize = 0;
                        while (j < inner.len) {
                            if (inner[j] == '\\' and j + 1 < inner.len and (inner[j + 1] == '$' or inner[j + 1] == '\\' or inner[j + 1] == '"')) {
                                exp.append(self.alloc, inner[j + 1]) catch {};
                                j += 2;
                                continue;
                            }
                            if (inner[j] == '$' and j + 1 < inner.len) {
                                if (inner[j + 1] == '{') {
                                    if (std.mem.indexOfScalarPos(u8, inner, j + 2, '}')) |close_b| {
                                        const vn = inner[j + 2 .. close_b];
                                        if (vn.len > 0 and isIdentStart(vn[0])) {
                                            var ok_id = true;
                                            for (vn[1..]) |b| {
                                                if (!isIdentCont(b)) {
                                                    ok_id = false;
                                                    break;
                                                }
                                            }
                                            if (ok_id) {
                                                if (st.getVarAlloc(self.alloc, vn)) |vv| {
                                                    exp.appendSlice(self.alloc, vv) catch {};
                                                }
                                                j = close_b + 1;
                                                continue;
                                            }
                                        }
                                    }
                                } else if (isIdentStart(inner[j + 1])) {
                                    var end_v = j + 2;
                                    while (end_v < inner.len and isIdentCont(inner[end_v])) : (end_v += 1) {}
                                    const vn = inner[j + 1 .. end_v];
                                    if (st.getVarAlloc(self.alloc, vn)) |vv| {
                                        exp.appendSlice(self.alloc, vv) catch {};
                                    }
                                    j = end_v;
                                    continue;
                                }
                            }
                            exp.append(self.alloc, inner[j]) catch {};
                            j += 1;
                        }
                        return exp.toOwnedSlice(self.alloc) catch &.{};
                    }
                    return self.alloc.dupe(u8, inner) catch &.{};
                }
                self.pos += 1;
            } else self.pos += 1;
        }
        return error.SyntaxError;
    }

    fn evalExpr(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalAssign(st);
        while (true) {
            self.skipWs();
            if (self.peek() == ',') {
                self.pos += 1;
                v = try self.evalAssign(st);
            } else break;
        }
        return v;
    }

    fn evalAssign(self: *ArithParser, st: *ShellState) ArithError!i64 {
        self.skipWs();
        const saved = self.pos;
        if (isIdentStart(self.peek())) {
            const start = self.pos;
            while (self.pos < self.src.len and isIdentCont(self.peek())) : (self.pos += 1) {}
            const name = self.src[start..self.pos];
            var arr_sub: ?ArithSub = null;
            if (self.peek() == '[') {
                self.pos += 1;
                if (st.isAssoc(name)) {
                    arr_sub = .{ .assoc = try self.readAssocKey(st) };
                } else {
                    const idx_val = try self.evalExpr(st);
                    self.skipWs();
                    if (self.peek() != ']') return error.SyntaxError;
                    self.pos += 1;
                    arr_sub = .{ .indexed = idx_val };
                }
            }
            self.skipWs();
            const c = self.peek();
            const c2 = self.peek2();
            if (c == '=' and c2 != '=') {
                self.pos += 1;
                const rhs = try self.evalAssign(st);
                if (self.eval_enabled) {
                    if (arr_sub) |sub| switch (sub) {
                        .indexed => |idx| writeArrayInt(st, name, idx, rhs),
                        .assoc => |key| writeAssocInt(st, name, key, rhs),
                    } else writeVarInt(st, name, rhs);
                }
                return rhs;
            }
            const c3: u8 = if (self.pos + 2 < self.src.len) self.src[self.pos + 2] else 0;
            if (((c == '<' and c2 == '<') or (c == '>' and c2 == '>')) and c3 == '=') {
                self.pos += 3;
                const cur: i64 = if (self.eval_enabled) (if (arr_sub) |sub| switch (sub) {
                    .indexed => |idx| try self.readArrayInt(st, name, idx),
                    .assoc => |key| try self.readAssocInt(st, name, key),
                } else try self.readVarInt(st, name)) else 0;
                const rhs = try self.evalAssign(st);
                if (!self.eval_enabled) return 0;
                const sh: u6 = @intCast(@as(u64, @bitCast(rhs)) & 63);
                const res: i64 = if (c == '<') @bitCast(@as(u64, @bitCast(cur)) << sh) else cur >> sh;
                if (arr_sub) |sub| switch (sub) {
                    .indexed => |idx| writeArrayInt(st, name, idx, res),
                    .assoc => |key| writeAssocInt(st, name, key, res),
                } else writeVarInt(st, name, res);
                return res;
            }
            if ((c == '+' or c == '-' or c == '*' or c == '/' or c == '%' or c == '&' or c == '|' or c == '^') and c2 == '=') {
                self.pos += 2;
                const cur: i64 = if (self.eval_enabled) (if (arr_sub) |sub| switch (sub) {
                    .indexed => |idx| try self.readArrayInt(st, name, idx),
                    .assoc => |key| try self.readAssocInt(st, name, key),
                } else try self.readVarInt(st, name)) else 0;
                const rhs = try self.evalAssign(st);
                if (!self.eval_enabled) return 0;
                const res: i64 = switch (c) {
                    '+' => cur +% rhs,
                    '-' => cur -% rhs,
                    '*' => cur *% rhs,
                    '&' => cur & rhs,
                    '|' => cur | rhs,
                    '^' => cur ^ rhs,
                    '/' => try safeDiv(cur, rhs),
                    '%' => try safeMod(cur, rhs),
                    else => rhs,
                };
                if (arr_sub) |sub| switch (sub) {
                    .indexed => |idx| writeArrayInt(st, name, idx, res),
                    .assoc => |key| writeAssocInt(st, name, key, res),
                } else writeVarInt(st, name, res);
                return res;
            }
            self.pos = saved;
        }
        return self.evalTernary(st);
    }

    fn evalTernary(self: *ArithParser, st: *ShellState) ArithError!i64 {
        const cond = try self.evalLogOr(st);
        self.skipWs();
        if (self.peek() == '?') {
            self.pos += 1;
            const prev = self.eval_enabled;
            self.eval_enabled = prev and (cond != 0);
            const tval = try self.evalExpr(st);
            self.eval_enabled = prev;
            self.skipWs();
            if (self.peek() != ':') return error.SyntaxError;
            self.pos += 1;
            self.eval_enabled = prev and (cond == 0);
            const fval = try self.evalTernary(st);
            self.eval_enabled = prev;
            return if (cond != 0) tval else fval;
        }
        return cond;
    }

    fn evalLogOr(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalLogAnd(st);
        while (true) {
            self.skipWs();
            if (self.peek() == '|' and self.peek2() == '|') {
                self.pos += 2;
                const prev = self.eval_enabled;
                self.eval_enabled = prev and (v == 0);
                const rhs = try self.evalLogAnd(st);
                self.eval_enabled = prev;
                v = if (v != 0 or rhs != 0) 1 else 0;
            } else break;
        }
        return v;
    }

    fn evalLogAnd(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalBitOr(st);
        while (true) {
            self.skipWs();
            if (self.peek() == '&' and self.peek2() == '&') {
                self.pos += 2;
                const prev = self.eval_enabled;
                self.eval_enabled = prev and (v != 0);
                const rhs = try self.evalBitOr(st);
                self.eval_enabled = prev;
                v = if (v != 0 and rhs != 0) 1 else 0;
            } else break;
        }
        return v;
    }

    fn evalBitOr(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalBitXor(st);
        while (true) {
            self.skipWs();
            if (self.peek() == '|' and self.peek2() != '|') {
                self.pos += 1;
                v |= try self.evalBitXor(st);
            } else break;
        }
        return v;
    }

    fn evalBitXor(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalBitAnd(st);
        while (true) {
            self.skipWs();
            if (self.peek() == '^') {
                self.pos += 1;
                v ^= try self.evalBitAnd(st);
            } else break;
        }
        return v;
    }

    fn evalBitAnd(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalEq(st);
        while (true) {
            self.skipWs();
            if (self.peek() == '&' and self.peek2() != '&') {
                self.pos += 1;
                v &= try self.evalEq(st);
            } else break;
        }
        return v;
    }

    fn evalEq(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalRel(st);
        while (true) {
            self.skipWs();
            if (self.peek() == '=' and self.peek2() == '=') {
                self.pos += 2;
                v = if (v == try self.evalRel(st)) 1 else 0;
            } else if (self.peek() == '!' and self.peek2() == '=') {
                self.pos += 2;
                v = if (v != try self.evalRel(st)) 1 else 0;
            } else break;
        }
        return v;
    }

    fn evalRel(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalShift(st);
        while (true) {
            self.skipWs();
            const c = self.peek();
            const c2 = self.peek2();
            if (c == '<' and c2 == '=') {
                self.pos += 2;
                v = if (v <= try self.evalShift(st)) 1 else 0;
            } else if (c == '>' and c2 == '=') {
                self.pos += 2;
                v = if (v >= try self.evalShift(st)) 1 else 0;
            } else if (c == '<' and c2 != '<') {
                self.pos += 1;
                v = if (v < try self.evalShift(st)) 1 else 0;
            } else if (c == '>' and c2 != '>') {
                self.pos += 1;
                v = if (v > try self.evalShift(st)) 1 else 0;
            } else break;
        }
        return v;
    }

    fn evalShift(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalAdd(st);
        while (true) {
            self.skipWs();
            const c = self.peek();
            const c2 = self.peek2();
            if (c == '<' and c2 == '<') {
                self.pos += 2;
                const rhs = try self.evalAdd(st);
                const sh: u6 = @intCast(std.math.clamp(rhs, 0, 63));
                v = @bitCast(@as(u64, @bitCast(v)) << sh);
            } else if (c == '>' and c2 == '>') {
                self.pos += 2;
                const rhs = try self.evalAdd(st);
                const sh: u6 = @intCast(std.math.clamp(rhs, 0, 63));
                v = v >> sh;
            } else break;
        }
        return v;
    }

    fn evalAdd(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalMul(st);
        while (true) {
            self.skipWs();
            const c = self.peek();
            if (c == '+' and self.peek2() != '+') {
                self.pos += 1;
                v = v +% try self.evalMul(st);
            } else if (c == '-' and self.peek2() != '-') {
                self.pos += 1;
                v = v -% try self.evalMul(st);
            } else break;
        }
        return v;
    }

    fn evalPow(self: *ArithParser, st: *ShellState) ArithError!i64 {
        const base = try self.evalUnary(st);
        self.skipWs();
        if (self.peek() == '*' and self.peek2() == '*') {
            self.pos += 2;
            const exp = try self.evalPow(st);
            if (!self.eval_enabled) return 0;
            if (exp < 0) return error.NegativeExponent;
            var res: i64 = 1;
            var b = base;
            var e = exp;
            while (e > 0) {
                if ((e & 1) != 0) res = res *% b;
                e >>= 1;
                if (e > 0) b = b *% b;
            }
            return res;
        }
        return base;
    }

    fn evalMul(self: *ArithParser, st: *ShellState) ArithError!i64 {
        var v = try self.evalPow(st);
        while (true) {
            self.skipWs();
            const c = self.peek();
            if (c == '*' and self.peek2() != '*') {
                self.pos += 1;
                const rhs = try self.evalPow(st);
                v = if (self.eval_enabled) v *% rhs else 0;
            } else if (c == '/') {
                self.pos += 1;
                const rhs = try self.evalPow(st);
                if (!self.eval_enabled) {
                    v = 0;
                    continue;
                }
                v = try safeDiv(v, rhs);
            } else if (c == '%') {
                self.pos += 1;
                const rhs = try self.evalPow(st);
                if (!self.eval_enabled) {
                    v = 0;
                    continue;
                }
                v = try safeMod(v, rhs);
            } else break;
        }
        return v;
    }

    fn evalUnary(self: *ArithParser, st: *ShellState) ArithError!i64 {
        self.skipWs();
        const c = self.peek();
        const c2 = self.peek2();
        if ((c == '+' and c2 == '+') or (c == '-' and c2 == '-')) {
            const delta: i64 = if (c == '+') 1 else -1;
            self.pos += 2;
            self.skipWs();
            if (!isIdentStart(self.peek())) return error.SyntaxError;
            const start = self.pos;
            while (self.pos < self.src.len and isIdentCont(self.peek())) : (self.pos += 1) {}
            const name = self.src[start..self.pos];
            if (self.peek() == '[') {
                self.pos += 1;
                if (st.isAssoc(name)) {
                    const key = try self.readAssocKey(st);
                    if (!self.eval_enabled) return 0;
                    const next = (try self.readAssocInt(st, name, key)) +% delta;
                    writeAssocInt(st, name, key, next);
                    return next;
                }
                const idx = try self.evalExpr(st);
                self.skipWs();
                if (self.peek() != ']') return error.SyntaxError;
                self.pos += 1;
                if (!self.eval_enabled) return 0;
                const next = (try self.readArrayInt(st, name, idx)) +% delta;
                writeArrayInt(st, name, idx, next);
                return next;
            }
            if (!self.eval_enabled) return 0;
            const next = (try self.readVarInt(st, name)) +% delta;
            writeVarInt(st, name, next);
            return next;
        }
        if (c == '+') {
            self.pos += 1;
            return self.evalUnary(st);
        }
        if (c == '-') {
            self.pos += 1;
            return 0 -% try self.evalUnary(st);
        }
        if (c == '!') {
            self.pos += 1;
            return if (try self.evalUnary(st) == 0) 1 else 0;
        }
        if (c == '~') {
            self.pos += 1;
            return ~(try self.evalUnary(st));
        }
        return self.evalPrimary(st);
    }

    fn evalPrimary(self: *ArithParser, st: *ShellState) ArithError!i64 {
        self.skipWs();
        const c = self.peek();
        if (c == '(') {
            self.pos += 1;
            const v = try self.evalExpr(st);
            self.skipWs();
            if (self.peek() != ')') return error.SyntaxError;
            self.pos += 1;
            return v;
        }
        if (c >= '0' and c <= '9') {
            const start = self.pos;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const ch = self.peek();
                if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '#' or ch == '@' or ch == '_')) break;
            }
            return parseIntLiteral(self.src[start..self.pos]) orelse error.SyntaxError;
        }
        if (c == '$') {
            self.pos += 1;
            const start = self.pos;
            const next = self.peek();
            if (next >= '0' and next <= '9') {
                while (self.pos < self.src.len and self.peek() >= '0' and self.peek() <= '9') : (self.pos += 1) {}
            } else if (next == '?' or next == '#' or next == '$') {
                self.pos += 1;
            } else if (isIdentStart(next)) {
                while (self.pos < self.src.len and isIdentCont(self.peek())) : (self.pos += 1) {}
            } else return error.SyntaxError;
            const name = self.src[start..self.pos];
            const val_s = st.getParamAlloc(self.alloc, name) orelse return 0;
            const trimmed = std.mem.trim(u8, val_s, " \t\n\r");
            if (trimmed.len == 0) return 0;
            return parseIntLiteral(trimmed) orelse 0;
        }
        if (isIdentStart(c)) {
            const start = self.pos;
            while (self.pos < self.src.len and isIdentCont(self.peek())) : (self.pos += 1) {}
            const name = self.src[start..self.pos];
            if (self.peek() == '[') {
                self.pos += 1;
                if (st.isAssoc(name)) {
                    const key = try self.readAssocKey(st);
                    const cur = if (self.eval_enabled) try self.readAssocInt(st, name, key) else 0;
                    if (self.peek() == '+' and self.peek2() == '+') {
                        self.pos += 2;
                        if (self.eval_enabled) writeAssocInt(st, name, key, cur +% 1);
                        return cur;
                    }
                    if (self.peek() == '-' and self.peek2() == '-') {
                        self.pos += 2;
                        if (self.eval_enabled) writeAssocInt(st, name, key, cur -% 1);
                        return cur;
                    }
                    return cur;
                }
                const idx = try self.evalExpr(st);
                self.skipWs();
                if (self.peek() != ']') return error.SyntaxError;
                self.pos += 1;
                const cur = if (self.eval_enabled) try self.readArrayInt(st, name, idx) else 0;
                if (self.peek() == '+' and self.peek2() == '+') {
                    self.pos += 2;
                    if (self.eval_enabled) writeArrayInt(st, name, idx, cur +% 1);
                    return cur;
                }
                if (self.peek() == '-' and self.peek2() == '-') {
                    self.pos += 2;
                    if (self.eval_enabled) writeArrayInt(st, name, idx, cur -% 1);
                    return cur;
                }
                return cur;
            }
            const cur = if (self.eval_enabled) try self.readVarInt(st, name) else 0;
            if (self.peek() == '+' and self.peek2() == '+') {
                self.pos += 2;
                if (self.eval_enabled) writeVarInt(st, name, cur +% 1);
                return cur;
            }
            if (self.peek() == '-' and self.peek2() == '-') {
                self.pos += 2;
                if (self.eval_enabled) writeVarInt(st, name, cur -% 1);
                return cur;
            }
            return cur;
        }
        return error.SyntaxError;
    }
};

fn safeDiv(a: i64, b: i64) ArithError!i64 {
    if (b == 0) return error.DivByZero;
    if (a == std.math.minInt(i64) and b == -1) return a;
    return @divTrunc(a, b);
}

fn safeMod(a: i64, b: i64) ArithError!i64 {
    if (b == 0) return error.DivByZero;
    if (a == std.math.minInt(i64) and b == -1) return 0;
    return @rem(a, b);
}

fn evalWithDepth(expr: []const u8, st: *ShellState, depth: usize) ArithError!i64 {
    const trimmed = std.mem.trim(u8, expr, " \t\n\r");
    if (trimmed.len == 0) return 0;
    var sa: state_mod.StackArena(512) = .{};
    sa.init(st.alloc);
    defer sa.deinit();
    var p = ArithParser{ .alloc = sa.allocator(), .src = trimmed, .depth = depth };
    const v = try p.evalExpr(st);
    p.skipWs();
    if (p.pos < p.src.len) return error.SyntaxError;
    return v;
}

pub fn evalArith(expr: []const u8, st: *ShellState) ArithError!i64 {
    return evalWithDepth(expr, st, 0);
}
