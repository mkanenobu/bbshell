//! Pure-Zig POSIX Extended Regular Expression (ERE) engine using a PikeVM NFA.
//! Linear time per start position, POSIX leftmost-longest matching, UTF-8 awareness,
//! POSIX character classes, capture groups (BASH_REMATCH), and nocasematch.

const std = @import("std");
const builtin = @import("builtin");

const MAX_GROUPS = 32;
const CACHE_SIZE = 16;
const MAX_CACHED_PAT_LEN = 4096;

inline fn cacheAlloc() std.mem.Allocator {
    return if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
}

const CacheSlot = struct {
    used: bool = false,
    valid: bool = false,
    hash: u64 = 0,
    stamp: u64 = 0,
    pat: []u8 = &.{},
    prog: Prog = undefined,
    arena: ?std.heap.ArenaAllocator = null,
};

const CacheLookup = struct {
    valid: bool,
    prog: Prog,
};

var regex_cache_slots: [CACHE_SIZE]CacheSlot = @splat(.{});
var regex_cache_clock: u64 = 0;
var regex_cache_hits: u64 = 0;
var regex_cache_misses: u64 = 0;

pub fn clearCache() void {
    for (&regex_cache_slots) |*slot| {
        if (slot.arena) |*a| a.deinit();
        slot.* = .{};
    }
    regex_cache_clock = 0;
    regex_cache_hits = 0;
    regex_cache_misses = 0;
}

pub fn cacheStats() struct { hits: u64, misses: u64 } {
    return .{ .hits = regex_cache_hits, .misses = regex_cache_misses };
}

fn getOrCompileCached(pat: []const u8) ?CacheLookup {
    const h = std.hash.Wyhash.hash(0, pat);
    var victim_idx: usize = 0;
    var victim_stamp: u64 = std.math.maxInt(u64);

    for (&regex_cache_slots, 0..) |*slot, i| {
        if (slot.used and slot.hash == h and std.mem.eql(u8, pat, slot.pat)) {
            regex_cache_clock += 1;
            slot.stamp = regex_cache_clock;
            regex_cache_hits += 1;
            return .{ .valid = slot.valid, .prog = slot.prog };
        }
        if (!slot.used) {
            victim_idx = i;
            victim_stamp = 0;
        } else if (victim_stamp > 0 and slot.stamp < victim_stamp) {
            victim_idx = i;
            victim_stamp = slot.stamp;
        }
    }

    regex_cache_misses += 1;
    const slot = &regex_cache_slots[victim_idx];
    if (slot.arena) |*a| {
        a.deinit();
        slot.arena = null;
    }
    slot.used = false;

    var arena = std.heap.ArenaAllocator.init(cacheAlloc());
    const aa = arena.allocator();
    const pat_copy = aa.dupe(u8, pat) catch {
        arena.deinit();
        return null;
    };
    const prog_opt = compileEre(aa, pat_copy);
    regex_cache_clock += 1;
    slot.arena = arena;
    slot.pat = pat_copy;
    slot.hash = h;
    slot.stamp = regex_cache_clock;
    slot.used = true;
    if (prog_opt) |p| {
        slot.valid = true;
        slot.prog = p;
        return .{ .valid = true, .prog = p };
    } else {
        slot.valid = false;
        slot.prog = undefined;
        return .{ .valid = false, .prog = undefined };
    }
}

inline fn decodeUtf8(s: []const u8, pos: usize) struct { cp: u32, next: usize } {
    if (pos >= s.len) return .{ .cp = 0, .next = pos };
    const b0 = s[pos];
    if ((b0 & 0x80) == 0) return .{ .cp = b0, .next = pos + 1 };
    if ((b0 & 0xE0) == 0xC0 and pos + 1 < s.len) {
        const cp: u32 = (@as(u32, b0 & 0x1F) << 6) | @as(u32, s[pos + 1] & 0x3F);
        return .{ .cp = cp, .next = pos + 2 };
    }
    if ((b0 & 0xF0) == 0xE0 and pos + 2 < s.len) {
        const cp: u32 = (@as(u32, b0 & 0x0F) << 12) | (@as(u32, s[pos + 1] & 0x3F) << 6) | @as(u32, s[pos + 2] & 0x3F);
        return .{ .cp = cp, .next = pos + 3 };
    }
    if ((b0 & 0xF8) == 0xF0 and pos + 3 < s.len) {
        const cp: u32 = (@as(u32, b0 & 0x07) << 18) | (@as(u32, s[pos + 1] & 0x3F) << 12) | (@as(u32, s[pos + 2] & 0x3F) << 6) | @as(u32, s[pos + 3] & 0x3F);
        return .{ .cp = cp, .next = pos + 4 };
    }
    return .{ .cp = b0, .next = pos + 1 };
}

inline fn foldCp(cp: u32, icase: bool) u32 {
    return if (icase and cp >= 65 and cp <= 90) cp + 32 else cp;
}

const CpRange = struct { lo: u32, hi: u32 };

const CharClass = struct {
    negated: bool,
    ranges: []const CpRange,

    fn matches(self: CharClass, raw_cp: u32, icase: bool) bool {
        const cp = foldCp(raw_cp, icase);
        var hit = false;
        for (self.ranges) |r| {
            if (icase) {
                if ((raw_cp >= r.lo and raw_cp <= r.hi) or
                    (cp >= foldCp(r.lo, true) and cp <= foldCp(r.hi, true) and r.lo <= 127 and r.hi <= 127))
                {
                    hit = true;
                    break;
                }
                if (raw_cp >= 97 and raw_cp <= 122) {
                    const up = raw_cp - 32;
                    if (up >= r.lo and up <= r.hi) {
                        hit = true;
                        break;
                    }
                } else if (raw_cp >= 65 and raw_cp <= 90) {
                    const dn = raw_cp + 32;
                    if (dn >= r.lo and dn <= r.hi) {
                        hit = true;
                        break;
                    }
                }
            } else if (raw_cp >= r.lo and raw_cp <= r.hi) {
                hit = true;
                break;
            }
        }
        return if (self.negated) !hit else hit;
    }
};

fn addPosixClassRanges(alloc: std.mem.Allocator, name: []const u8, ranges: *std.ArrayList(CpRange)) bool {
    if (std.mem.eql(u8, name, "digit")) {
        ranges.append(alloc, .{ .lo = 48, .hi = 57 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "lower")) {
        ranges.append(alloc, .{ .lo = 97, .hi = 122 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "upper")) {
        ranges.append(alloc, .{ .lo = 65, .hi = 90 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "alpha")) {
        ranges.append(alloc, .{ .lo = 65, .hi = 90 }) catch {};
        ranges.append(alloc, .{ .lo = 97, .hi = 122 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "alnum")) {
        ranges.append(alloc, .{ .lo = 48, .hi = 57 }) catch {};
        ranges.append(alloc, .{ .lo = 65, .hi = 90 }) catch {};
        ranges.append(alloc, .{ .lo = 97, .hi = 122 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "xdigit")) {
        ranges.append(alloc, .{ .lo = 48, .hi = 57 }) catch {};
        ranges.append(alloc, .{ .lo = 65, .hi = 70 }) catch {};
        ranges.append(alloc, .{ .lo = 97, .hi = 102 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "blank")) {
        ranges.append(alloc, .{ .lo = 9, .hi = 9 }) catch {};
        ranges.append(alloc, .{ .lo = 32, .hi = 32 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "space")) {
        ranges.append(alloc, .{ .lo = 9, .hi = 13 }) catch {};
        ranges.append(alloc, .{ .lo = 32, .hi = 32 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "cntrl")) {
        ranges.append(alloc, .{ .lo = 0, .hi = 31 }) catch {};
        ranges.append(alloc, .{ .lo = 127, .hi = 127 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "graph")) {
        ranges.append(alloc, .{ .lo = 33, .hi = 126 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "print")) {
        ranges.append(alloc, .{ .lo = 32, .hi = 126 }) catch {};
        return true;
    }
    if (std.mem.eql(u8, name, "punct")) {
        ranges.append(alloc, .{ .lo = 33, .hi = 47 }) catch {};
        ranges.append(alloc, .{ .lo = 58, .hi = 64 }) catch {};
        ranges.append(alloc, .{ .lo = 91, .hi = 96 }) catch {};
        ranges.append(alloc, .{ .lo = 123, .hi = 126 }) catch {};
        return true;
    }
    return false;
}

const ReNode = union(enum) {
    empty,
    lit: u32,
    any,
    bol,
    eol,
    class: usize,
    seq: []const *const ReNode,
    alt: []const *const ReNode,
    repeat: struct { inner: *const ReNode, min: usize, max: ?usize },
    group: struct { id: usize, inner: *const ReNode },
};

const Parser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    num_groups: usize = 1,
    classes: std.ArrayList(CharClass) = .empty,
    failed: bool = false,

    fn allocNode(self: *Parser, n: ReNode) *const ReNode {
        const p = self.alloc.create(ReNode) catch unreachable;
        p.* = n;
        return p;
    }

    fn parseClass(self: *Parser) *const ReNode {
        var negated = false;
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            negated = true;
            self.pos += 1;
        }
        var ranges: std.ArrayList(CpRange) = .empty;
        var first = true;
        while (self.pos < self.src.len) {
            const b = self.src[self.pos];
            if (b == ']' and !first) {
                self.pos += 1;
                const cid = self.classes.items.len;
                self.classes.append(self.alloc, .{
                    .negated = negated,
                    .ranges = ranges.toOwnedSlice(self.alloc) catch &.{},
                }) catch {};
                return self.allocNode(.{ .class = cid });
            }
            first = false;
            if (b == '[' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == ':') {
                const start = self.pos + 2;
                var end = start;
                while (end + 1 < self.src.len and !(self.src[end] == ':' and self.src[end + 1] == ']')) : (end += 1) {}
                if (end + 1 < self.src.len) {
                    if (!addPosixClassRanges(self.alloc, self.src[start..end], &ranges)) {
                        self.failed = true;
                        return self.allocNode(.empty);
                    }
                    self.pos = end + 2;
                    continue;
                }
            }
            const d1 = decodeUtf8(self.src, self.pos);
            const lo = d1.cp;
            self.pos = d1.next;
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                self.pos += 1;
                const d2 = decodeUtf8(self.src, self.pos);
                const hi = d2.cp;
                self.pos = d2.next;
                if (hi < lo) {
                    self.failed = true;
                    return self.allocNode(.empty);
                }
                ranges.append(self.alloc, .{ .lo = lo, .hi = hi }) catch {};
            } else {
                ranges.append(self.alloc, .{ .lo = lo, .hi = lo }) catch {};
            }
        }
        self.failed = true;
        return self.allocNode(.empty);
    }

    fn tryParseBound(self: *Parser) ?struct { min: usize, max: ?usize } {
        const save = self.pos;
        var i = self.pos + 1;
        const n = self.src.len;
        if (i >= n or self.src[i] < '0' or self.src[i] > '9') return null;
        var min_v: usize = 0;
        while (i < n and self.src[i] >= '0' and self.src[i] <= '9') : (i += 1) {
            min_v = min_v * 10 + (self.src[i] - '0');
            if (min_v > 512) {
                self.failed = true;
                return null;
            }
        }
        if (i < n and self.src[i] == '}') {
            self.pos = i + 1;
            return .{ .min = min_v, .max = min_v };
        }
        if (i < n and self.src[i] == ',') {
            i += 1;
            if (i < n and self.src[i] == '}') {
                self.pos = i + 1;
                return .{ .min = min_v, .max = null };
            }
            if (i >= n or self.src[i] < '0' or self.src[i] > '9') {
                self.pos = save;
                return null;
            }
            var max_v: usize = 0;
            while (i < n and self.src[i] >= '0' and self.src[i] <= '9') : (i += 1) {
                max_v = max_v * 10 + (self.src[i] - '0');
                if (max_v > 512) {
                    self.failed = true;
                    return null;
                }
            }
            if (i < n and self.src[i] == '}') {
                if (max_v < min_v) {
                    self.failed = true;
                    return null;
                }
                self.pos = i + 1;
                return .{ .min = min_v, .max = max_v };
            }
        }
        self.pos = save;
        return null;
    }

    fn parseAtom(self: *Parser) *const ReNode {
        if (self.pos >= self.src.len) return self.allocNode(.empty);
        const b = self.src[self.pos];
        if (b == '^') {
            self.pos += 1;
            return self.allocNode(.bol);
        }
        if (b == '$') {
            self.pos += 1;
            return self.allocNode(.eol);
        }
        if (b == '.') {
            self.pos += 1;
            return self.allocNode(.any);
        }
        if (b == '[') {
            self.pos += 1;
            return self.parseClass();
        }
        if (b == '(') {
            self.pos += 1;
            const gid = self.num_groups;
            if (self.num_groups < MAX_GROUPS) self.num_groups += 1;
            const inner = self.parseAlt(true);
            if (self.failed) return self.allocNode(.empty);
            if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                self.failed = true;
                return self.allocNode(.empty);
            }
            self.pos += 1;
            if (gid < MAX_GROUPS) return self.allocNode(.{ .group = .{ .id = gid, .inner = inner } });
            return inner;
        }
        if (b == '\\') {
            self.pos += 1;
            if (self.pos >= self.src.len) {
                self.failed = true;
                return self.allocNode(.empty);
            }
            const d = decodeUtf8(self.src, self.pos);
            self.pos = d.next;
            return self.allocNode(.{ .lit = d.cp });
        }
        if (b == '*' or b == '+' or b == '?') {
            self.failed = true;
            return self.allocNode(.empty);
        }
        const d = decodeUtf8(self.src, self.pos);
        self.pos = d.next;
        return self.allocNode(.{ .lit = d.cp });
    }

    fn parsePiece(self: *Parser) *const ReNode {
        var node = self.parseAtom();
        if (self.failed) return self.allocNode(.empty);
        while (self.pos < self.src.len) {
            const b = self.src[self.pos];
            if (b == '*') {
                self.pos += 1;
                node = self.allocNode(.{ .repeat = .{ .inner = node, .min = 0, .max = null } });
            } else if (b == '+') {
                self.pos += 1;
                node = self.allocNode(.{ .repeat = .{ .inner = node, .min = 1, .max = null } });
            } else if (b == '?') {
                self.pos += 1;
                node = self.allocNode(.{ .repeat = .{ .inner = node, .min = 0, .max = 1 } });
            } else if (b == '{') {
                if (self.tryParseBound()) |bnd| {
                    node = self.allocNode(.{ .repeat = .{ .inner = node, .min = bnd.min, .max = bnd.max } });
                } else {
                    if (self.failed) return self.allocNode(.empty);
                    break;
                }
            } else break;
        }
        return node;
    }

    fn parseBranch(self: *Parser, stop_rparen: bool) *const ReNode {
        var items: std.ArrayList(*const ReNode) = .empty;
        while (self.pos < self.src.len) {
            const b = self.src[self.pos];
            if (b == '|') break;
            if (stop_rparen and b == ')') break;
            const piece = self.parsePiece();
            if (self.failed) return self.allocNode(.empty);
            items.append(self.alloc, piece) catch {};
        }
        if (items.items.len == 0) return self.allocNode(.empty);
        if (items.items.len == 1) return items.items[0];
        return self.allocNode(.{ .seq = items.toOwnedSlice(self.alloc) catch &.{} });
    }

    fn parseAlt(self: *Parser, stop_rparen: bool) *const ReNode {
        var branches: std.ArrayList(*const ReNode) = .empty;
        const first = self.parseBranch(stop_rparen);
        if (self.failed) return self.allocNode(.empty);
        branches.append(self.alloc, first) catch {};
        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            const next = self.parseBranch(stop_rparen);
            if (self.failed) return self.allocNode(.empty);
            branches.append(self.alloc, next) catch {};
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.allocNode(.{ .alt = branches.toOwnedSlice(self.alloc) catch &.{} });
    }
};

const Inst = union(enum) {
    match,
    lit: u32,
    any,
    class: usize,
    bol,
    eol,
    jmp: usize,
    split: struct { a: usize, b: usize },
    save: usize,
};

const Prog = struct {
    insts: []Inst,
    classes: []CharClass,
    num_groups: usize,
    overflow: bool = false,
};

fn compileNode(alloc: std.mem.Allocator, node: *const ReNode, insts: *std.ArrayList(Inst), overflow: *bool) void {
    if (overflow.* or insts.items.len > 16384) {
        overflow.* = true;
        return;
    }
    switch (node.*) {
        .empty => {},
        .lit => |cp| insts.append(alloc, .{ .lit = cp }) catch {},
        .any => insts.append(alloc, .any) catch {},
        .bol => insts.append(alloc, .bol) catch {},
        .eol => insts.append(alloc, .eol) catch {},
        .class => |cid| insts.append(alloc, .{ .class = cid }) catch {},
        .seq => |items| for (items) |it| compileNode(alloc, it, insts, overflow),
        .alt => |branches| {
            if (branches.len == 0) return;
            var end_jmps: std.ArrayList(usize) = .empty;
            for (branches, 0..) |br, i| {
                if (i + 1 < branches.len) {
                    const sp = insts.items.len;
                    insts.append(alloc, .{ .split = .{ .a = 0, .b = 0 } }) catch {};
                    const a_start = insts.items.len;
                    compileNode(alloc, br, insts, overflow);
                    const jp = insts.items.len;
                    insts.append(alloc, .{ .jmp = 0 }) catch {};
                    end_jmps.append(alloc, jp) catch {};
                    const b_start = insts.items.len;
                    insts.items[sp] = .{ .split = .{ .a = a_start, .b = b_start } };
                } else {
                    compileNode(alloc, br, insts, overflow);
                }
            }
            const after = insts.items.len;
            for (end_jmps.items) |jpc| insts.items[jpc] = .{ .jmp = after };
        },
        .group => |g| {
            insts.append(alloc, .{ .save = g.id * 2 }) catch {};
            compileNode(alloc, g.inner, insts, overflow);
            insts.append(alloc, .{ .save = g.id * 2 + 1 }) catch {};
        },
        .repeat => |r| {
            for (0..r.min) |_| {
                compileNode(alloc, r.inner, insts, overflow);
                if (overflow.*) return;
            }
            if (r.max) |mx| {
                for (r.min..mx) |_| {
                    const sp = insts.items.len;
                    insts.append(alloc, .{ .split = .{ .a = 0, .b = 0 } }) catch {};
                    const body = insts.items.len;
                    compileNode(alloc, r.inner, insts, overflow);
                    const after = insts.items.len;
                    insts.items[sp] = .{ .split = .{ .a = body, .b = after } };
                    if (overflow.*) return;
                }
            } else {
                const l1 = insts.items.len;
                insts.append(alloc, .{ .split = .{ .a = 0, .b = 0 } }) catch {};
                const body = insts.items.len;
                compileNode(alloc, r.inner, insts, overflow);
                insts.append(alloc, .{ .jmp = l1 }) catch {};
                const after = insts.items.len;
                insts.items[l1] = .{ .split = .{ .a = body, .b = after } };
            }
        },
    }
}

fn compileEre(alloc: std.mem.Allocator, pat: []const u8) ?Prog {
    var parser = Parser{ .alloc = alloc, .src = pat };
    const root = parser.parseAlt(false);
    if (parser.failed or parser.pos != pat.len) return null;
    var insts: std.ArrayList(Inst) = .empty;
    var overflow = false;
    insts.append(alloc, .{ .save = 0 }) catch return null;
    compileNode(alloc, root, &insts, &overflow);
    insts.append(alloc, .{ .save = 1 }) catch return null;
    insts.append(alloc, .match) catch return null;
    if (overflow) return null;
    const insts_slice = insts.toOwnedSlice(alloc) catch return null;
    const classes_slice = parser.classes.toOwnedSlice(alloc) catch return null;
    return .{
        .insts = insts_slice,
        .classes = classes_slice,
        .num_groups = parser.num_groups,
    };
}

const Thread = struct {
    pc: usize,
    slots: []i32,
};

fn dupSlots(alloc: std.mem.Allocator, slots: []const i32) []i32 {
    return alloc.dupe(i32, slots) catch &.{};
}

fn addThread(
    alloc: std.mem.Allocator,
    prog: Prog,
    text_len: usize,
    pos: usize,
    pc: usize,
    slots: []i32,
    gen: u32,
    visited: []u32,
    out: *std.ArrayList(Thread),
) void {
    if (pc >= prog.insts.len or visited[pc] == gen) return;
    visited[pc] = gen;
    switch (prog.insts[pc]) {
        .jmp => |t| addThread(alloc, prog, text_len, pos, t, slots, gen, visited, out),
        .split => |sp| {
            addThread(alloc, prog, text_len, pos, sp.a, dupSlots(alloc, slots), gen, visited, out);
            addThread(alloc, prog, text_len, pos, sp.b, slots, gen, visited, out);
        },
        .bol => {
            if (pos == 0) addThread(alloc, prog, text_len, pos, pc + 1, slots, gen, visited, out);
        },
        .eol => {
            if (pos == text_len) addThread(alloc, prog, text_len, pos, pc + 1, slots, gen, visited, out);
        },
        .save => |idx| {
            const ns = dupSlots(alloc, slots);
            if (idx < ns.len) ns[idx] = @intCast(pos);
            addThread(alloc, prog, text_len, pos, pc + 1, ns, gen, visited, out);
        },
        else => out.append(alloc, .{ .pc = pc, .slots = slots }) catch {},
    }
}

fn runFromStart(
    alloc: std.mem.Allocator,
    prog: Prog,
    text: []const u8,
    start_pos: usize,
    icase: bool,
    visited: []u32,
    gen: *u32,
) ?[]i32 {
    const nslots = prog.num_groups * 2;
    const init_slots = alloc.alloc(i32, nslots) catch return null;
    @memset(init_slots, -1);

    gen.* += 1;
    var cur: std.ArrayList(Thread) = .empty;
    var next: std.ArrayList(Thread) = .empty;
    addThread(alloc, prog, text.len, start_pos, 0, init_slots, gen.*, visited, &cur);

    var best_found = false;
    var best_end: usize = 0;
    var best_slots: []i32 = &.{};
    var pos = start_pos;

    while (cur.items.len > 0) {
        const has_char = pos < text.len;
        const decoded = decodeUtf8(text, pos);
        const cp = decoded.cp;
        const next_pos = decoded.next;

        gen.* += 1;
        next.clearRetainingCapacity();
        for (cur.items) |t| {
            switch (prog.insts[t.pc]) {
                .match => {
                    if (!best_found or pos > best_end) {
                        best_found = true;
                        best_end = pos;
                        best_slots = t.slots;
                    }
                },
                .lit => |expected| {
                    if (has_char and foldCp(cp, icase) == foldCp(expected, icase)) {
                        addThread(alloc, prog, text.len, next_pos, t.pc + 1, t.slots, gen.*, visited, &next);
                    }
                },
                .any => {
                    if (has_char) {
                        addThread(alloc, prog, text.len, next_pos, t.pc + 1, t.slots, gen.*, visited, &next);
                    }
                },
                .class => |cid| {
                    if (has_char and prog.classes[cid].matches(cp, icase)) {
                        addThread(alloc, prog, text.len, next_pos, t.pc + 1, t.slots, gen.*, visited, &next);
                    }
                },
                else => {},
            }
        }
        if (!has_char) break;
        std.mem.swap(std.ArrayList(Thread), &cur, &next);
        pos = next_pos;
    }

    return if (best_found) best_slots else null;
}

pub const MatchResult = struct {
    /// 1 = match, 0 = no match, 2 = invalid regex
    status: i32,
    groups: [][]u8,
};

/// Runs POSIX ERE match. Caller owns returned `groups` slices (allocated from `out_alloc`).
pub fn matchEre(out_alloc: std.mem.Allocator, text: []const u8, pat: []const u8, icase: bool) MatchResult {
    var stack_buf: [8192]u8 = undefined;
    var scratch_arena = std.heap.ArenaAllocator.init(out_alloc);
    defer scratch_arena.deinit();
    var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, scratch_arena.allocator());
    const alloc = bfa.allocator();

    const prog: Prog = if (pat.len <= MAX_CACHED_PAT_LEN) blk: {
        if (getOrCompileCached(pat)) |entry| {
            if (!entry.valid) return .{ .status = 2, .groups = &.{} };
            break :blk entry.prog;
        }
        break :blk compileEre(alloc, pat) orelse return .{ .status = 2, .groups = &.{} };
    } else (compileEre(alloc, pat) orelse return .{ .status = 2, .groups = &.{} });

    const visited = alloc.alloc(u32, prog.insts.len) catch return .{ .status = 2, .groups = &.{} };
    @memset(visited, 0);
    var gen: u32 = 0;

    var start: usize = 0;
    while (true) {
        if (runFromStart(alloc, prog, text, start, icase, visited, &gen)) |slots| {
            const groups = out_alloc.alloc([]u8, prog.num_groups) catch return .{ .status = 1, .groups = &.{} };
            for (0..prog.num_groups) |g| {
                const s0 = slots[g * 2];
                const s1 = slots[g * 2 + 1];
                if (s0 >= 0 and s1 >= s0 and @as(usize, @intCast(s1)) <= text.len) {
                    groups[g] = out_alloc.dupe(u8, text[@intCast(s0)..@intCast(s1)]) catch &.{};
                } else {
                    groups[g] = out_alloc.dupe(u8, "") catch &.{};
                }
            }
            return .{ .status = 1, .groups = groups };
        }
        if (start >= text.len) break;
        start = decodeUtf8(text, start).next;
    }
    return .{ .status = 0, .groups = &.{} };
}

test "pure Zig POSIX ERE regex engine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r1 = matchEre(a, "foo123bar", "([a-z]+)([0-9]+)", false);
    try std.testing.expectEqual(@as(i32, 1), r1.status);
    try std.testing.expectEqual(@as(usize, 3), r1.groups.len);
    try std.testing.expectEqualStrings("foo123", r1.groups[0]);
    try std.testing.expectEqualStrings("foo", r1.groups[1]);
    try std.testing.expectEqualStrings("123", r1.groups[2]);

    const r2 = matchEre(a, "xxfoobar", "foo|foobar", false);
    try std.testing.expectEqual(@as(i32, 1), r2.status);
    try std.testing.expectEqualStrings("foobar", r2.groups[0]);

    const r3 = matchEre(a, "2026-12-30", "^([0-9]{4})-([0-9]{2})-([0-9]{2})$", false);
    try std.testing.expectEqual(@as(i32, 1), r3.status);
    try std.testing.expectEqualStrings("2026", r3.groups[1]);
    try std.testing.expectEqualStrings("12", r3.groups[2]);
    try std.testing.expectEqualStrings("30", r3.groups[3]);
    try std.testing.expectEqual(@as(i32, 0), matchEre(a, "2026-1-30", "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", false).status);

    try std.testing.expectEqual(@as(i32, 1), matchEre(a, "Hello_42", "^[[:alpha:]]+_[[:digit:]]+$", false).status);
    const r5 = matchEre(a, "HeLLo", "^hello$", true);
    try std.testing.expectEqual(@as(i32, 1), r5.status);
    try std.testing.expectEqualStrings("HeLLo", r5.groups[0]);
    try std.testing.expectEqual(@as(i32, 0), matchEre(a, "HeLLo", "^hello$", false).status);

    try std.testing.expectEqual(@as(i32, 1), matchEre(a, "aaa", "(a*)*", false).status);
    try std.testing.expectEqual(@as(i32, 2), matchEre(a, "abc", "[unclosed", false).status);
    try std.testing.expectEqual(@as(i32, 2), matchEre(a, "abc", "(unclosed", false).status);
    try std.testing.expectEqual(@as(i32, 2), matchEre(a, "abc", "*bad", false).status);
    try std.testing.expectEqual(@as(i32, 2), matchEre(a, "abc", "a{5,2}", false).status);

    try std.testing.expectEqual(@as(i32, 1), matchEre(a, "あ", "^.$", false).status);
    try std.testing.expectEqual(@as(i32, 1), matchEre(a, "あいう", "^.{3}$", false).status);
}

test "regex compile LRU cache hits, icase, invalid, and eviction" {
    clearCache();
    defer clearCache();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pat = "^([a-z]+)_([0-9]+)$";
    try std.testing.expectEqual(@as(i32, 1), matchEre(a, "abc_12", pat, false).status);
    const s1 = cacheStats();
    try std.testing.expectEqual(@as(u64, 0), s1.hits);
    try std.testing.expectEqual(@as(u64, 1), s1.misses);

    // Cache hit with both icase=false and icase=true
    try std.testing.expectEqual(@as(i32, 0), matchEre(a, "ABC_12", pat, false).status);
    try std.testing.expectEqual(@as(i32, 1), matchEre(a, "ABC_12", pat, true).status);
    const s2 = cacheStats();
    try std.testing.expectEqual(@as(u64, 2), s2.hits);
    try std.testing.expectEqual(@as(u64, 1), s2.misses);

    // Invalid regex cached cleanly
    try std.testing.expectEqual(@as(i32, 2), matchEre(a, "x", "[bad", false).status);
    try std.testing.expectEqual(@as(i32, 2), matchEre(a, "x", "[bad", false).status);
    try std.testing.expectEqual(@as(u64, 3), cacheStats().hits);

    // Eviction across > CACHE_SIZE distinct patterns
    var i: usize = 0;
    while (i < CACHE_SIZE + 8) : (i += 1) {
        const p = try std.fmt.allocPrint(a, "^pat_{d}_([0-9]+)$", .{i});
        const t = try std.fmt.allocPrint(a, "pat_{d}_99", .{i});
        const r = matchEre(a, t, p, false);
        try std.testing.expectEqual(@as(i32, 1), r.status);
        try std.testing.expectEqualStrings("99", r.groups[1]);
    }
}
