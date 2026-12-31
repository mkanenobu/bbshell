const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const Token = lexer.Token;

pub const ParseErr = error{
    LexError,
    ParseError,
    Incomplete,
};

pub const ParseErrorInfo = struct {
    msg: []const u8 = "",
    incomplete: bool = false,
};

inline fn isValidVarName(s: []const u8) bool {
    if (s.len == 0) return false;
    const b0 = s[0];
    if (!((b0 >= 'a' and b0 <= 'z') or (b0 >= 'A' and b0 <= 'Z') or b0 == '_')) return false;
    for (s[1..]) |b| {
        if (!((b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_')) return false;
    }
    return true;
}

fn isValidFuncName(s: []const u8) bool {
    if (s.len == 0) return false;
    const kws = [_][]const u8{
        "if",    "then",     "else", "elif",   "fi", "do", "done", "case", "esac",
        "while", "until",    "for",  "select", "in", "{",  "}",    "!",    "[[",
        "]]",    "function",
    };
    for (kws) |k| if (std.mem.eql(u8, s, k)) return false;
    for (s) |b| {
        if (b == '=' or b == '$' or b == ' ' or b == '\t' or b == '\n') return false;
    }
    return true;
}

fn isRedirOp(t: Token) bool {
    return switch (t) {
        .less, .great, .great_pipe, .dgreat, .less_great, .great_and, .less_and, .and_great, .and_dgreat, .tless, .heredoc => true,
        else => false,
    };
}

fn tokenToRedirKind(t: Token) ?ast.RedirKind {
    return switch (t) {
        .less => .read,
        .great => .write,
        .great_pipe => .clobber,
        .dgreat => .append,
        .less_great => .read_write,
        .great_and => .dup_out,
        .less_and => .dup_in,
        .and_great => .write_both,
        .and_dgreat => .append_both,
        .tless => .herestring,
        else => null,
    };
}

fn isCondUnaryOp(s: []const u8) bool {
    const ops = [_][]const u8{
        "-z", "-n", "-e", "-f", "-d", "-r", "-w", "-x", "-s", "-L", "-h", "-t", "-v",
    };
    for (ops) |o| if (std.mem.eql(u8, s, o)) return true;
    return false;
}

fn isDeclBuiltin(alloc: std.mem.Allocator, w: ast.Word) bool {
    const s = w.asPlainLiteral(alloc) orelse return false;
    return std.mem.eql(u8, s, "declare") or std.mem.eql(u8, s, "typeset") or
        std.mem.eql(u8, s, "local") or std.mem.eql(u8, s, "readonly") or std.mem.eql(u8, s, "export");
}

fn splitAssignment(alloc: std.mem.Allocator, w: ast.Word) ?ast.Assign {
    if (w.parts.len == 0) return null;
    const first_lit = switch (w.parts[0]) {
        .literal => |s| s,
        else => return null,
    };
    const lb = std.mem.indexOfScalar(u8, first_lit, '[') orelse first_lit.len;
    const eq0 = std.mem.indexOfScalar(u8, first_lit, '=') orelse first_lit.len;

    // Case 1: Subscripted assignment `NAME[...]=val` or `NAME[...]+=val`
    if (lb < first_lit.len and lb < eq0) {
        const name = first_lit[0..lb];
        if (!isValidVarName(name)) return null;
        var sub_parts: std.ArrayList(ast.WordPart) = .empty;
        var val_parts: std.ArrayList(ast.WordPart) = .empty;
        var found_eq = false;
        var append = false;

        const after_lb = first_lit[lb + 1 ..];
        const rb_eq = std.mem.indexOf(u8, after_lb, "]=") orelse after_lb.len;
        const rb_peq = std.mem.indexOf(u8, after_lb, "]+=") orelse after_lb.len;
        if (rb_eq < after_lb.len and rb_eq < rb_peq) {
            if (rb_eq > 0) sub_parts.append(alloc, .{ .literal = after_lb[0..rb_eq] }) catch {};
            if (rb_eq + 2 < after_lb.len) val_parts.append(alloc, .{ .literal = after_lb[rb_eq + 2 ..] }) catch {};
            found_eq = true;
            for (w.parts[1..]) |p| val_parts.append(alloc, p) catch {};
        } else if (rb_peq < after_lb.len) {
            if (rb_peq > 0) sub_parts.append(alloc, .{ .literal = after_lb[0..rb_peq] }) catch {};
            if (rb_peq + 3 < after_lb.len) val_parts.append(alloc, .{ .literal = after_lb[rb_peq + 3 ..] }) catch {};
            found_eq = true;
            append = true;
            for (w.parts[1..]) |p| val_parts.append(alloc, p) catch {};
        } else {
            if (after_lb.len > 0) sub_parts.append(alloc, .{ .literal = after_lb }) catch {};
            for (w.parts[1..]) |p| {
                if (found_eq) {
                    val_parts.append(alloc, p) catch {};
                    continue;
                }
                switch (p) {
                    .literal => |seg| {
                        const se = std.mem.indexOf(u8, seg, "]=") orelse seg.len;
                        const spe = std.mem.indexOf(u8, seg, "]+=") orelse seg.len;
                        if (se < seg.len and se < spe) {
                            if (se > 0) sub_parts.append(alloc, .{ .literal = seg[0..se] }) catch {};
                            if (se + 2 < seg.len) val_parts.append(alloc, .{ .literal = seg[se + 2 ..] }) catch {};
                            found_eq = true;
                        } else if (spe < seg.len) {
                            if (spe > 0) sub_parts.append(alloc, .{ .literal = seg[0..spe] }) catch {};
                            if (spe + 3 < seg.len) val_parts.append(alloc, .{ .literal = seg[spe + 3 ..] }) catch {};
                            found_eq = true;
                            append = true;
                        } else {
                            sub_parts.append(alloc, .{ .literal = seg }) catch {};
                        }
                    },
                    else => sub_parts.append(alloc, p) catch {},
                }
            }
        }
        if (!found_eq) return null;
        return .{
            .name = name,
            .subscript = .{ .parts = sub_parts.toOwnedSlice(alloc) catch &.{} },
            .append = append,
            .value = .{ .parts = val_parts.toOwnedSlice(alloc) catch &.{} },
        };
    }

    // Case 2: Simple assignment `NAME=val` or `NAME+=val`
    if (eq0 == 0 or eq0 >= first_lit.len) return null;
    const append = eq0 >= 2 and first_lit[eq0 - 1] == '+';
    const lhs_end = if (append) eq0 - 1 else eq0;
    const name = first_lit[0..lhs_end];
    if (!isValidVarName(name)) return null;
    var val_parts: std.ArrayList(ast.WordPart) = .empty;
    if (eq0 + 1 < first_lit.len) val_parts.append(alloc, .{ .literal = first_lit[eq0 + 1 ..] }) catch {};
    for (w.parts[1..]) |p| val_parts.append(alloc, p) catch {};
    return .{
        .name = name,
        .append = append,
        .value = .{ .parts = val_parts.toOwnedSlice(alloc) catch &.{} },
    };
}

fn splitForArithHeader(expr: []const u8) ?struct { init: []const u8, cond: []const u8, step: []const u8 } {
    var s1: ?usize = null;
    var s2: ?usize = null;
    var depth: usize = 0;
    for (expr, 0..) |c, i| {
        if (c == '(') depth += 1 else if (c == ')' and depth > 0) depth -= 1 else if (c == ';' and depth == 0) {
            if (s1 == null) s1 = i else if (s2 == null) s2 = i else return null;
        }
    }
    const p1 = s1 orelse return null;
    const p2 = s2 orelse return null;
    return .{ .init = expr[0..p1], .cond = expr[p1 + 1 .. p2], .step = expr[p2 + 1 ..] };
}

const Parser = struct {
    alloc: std.mem.Allocator,
    tokens: []const Token,
    lines: []const u64,
    pos: usize = 0,
    err_info: ?*ParseErrorInfo = null,

    fn failParse(self: *Parser, msg: []const u8, incomplete: bool) ParseErr {
        if (self.err_info) |ei| {
            ei.* = .{ .msg = msg, .incomplete = incomplete };
        }
        return if (incomplete) error.Incomplete else error.ParseError;
    }

    fn allocCmd(self: *Parser, cmd: ast.Cmd) *const ast.Cmd {
        const p = self.alloc.create(ast.Cmd) catch unreachable;
        p.* = cmd;
        return p;
    }

    fn allocCond(self: *Parser, cond: ast.CondExpr) *const ast.CondExpr {
        const p = self.alloc.create(ast.CondExpr) catch unreachable;
        p.* = cond;
        return p;
    }

    inline fn curLine(self: *const Parser) u64 {
        return if (self.pos < self.lines.len) self.lines[self.pos] else 1;
    }

    inline fn peekIsEof(self: *const Parser) bool {
        return self.pos >= self.tokens.len or self.tokens[self.pos] == .eof;
    }

    fn peekWordText(self: *const Parser) ?[]const u8 {
        if (self.pos >= self.tokens.len) return null;
        return switch (self.tokens[self.pos]) {
            .word => |w| w.asPlainLiteral(self.alloc),
            else => null,
        };
    }

    fn peekIsKw(self: *const Parser, kw: []const u8) bool {
        const s = self.peekWordText() orelse return false;
        return std.mem.eql(u8, s, kw);
    }

    fn skipNewlines(self: *Parser) void {
        while (self.pos < self.tokens.len and self.tokens[self.pos] == .newline) : (self.pos += 1) {}
    }

    fn expectKw(self: *Parser, kw: []const u8) ParseErr!void {
        if (!self.peekIsKw(kw)) {
            return self.failParse("unexpected keyword", self.peekIsEof());
        }
        self.pos += 1;
    }

    fn tryParseRedir(self: *Parser) ParseErr!?ast.Redir {
        if (self.pos >= self.tokens.len) return null;
        var fd: ?i32 = null;
        var fd_var: ?[]const u8 = null;
        switch (self.tokens[self.pos]) {
            .io_number => |n| {
                if (self.pos + 1 < self.tokens.len and isRedirOp(self.tokens[self.pos + 1])) {
                    self.pos += 1;
                    fd = n;
                } else return null;
            },
            .fd_var => |vn| {
                if (self.pos + 1 < self.tokens.len and isRedirOp(self.tokens[self.pos + 1])) {
                    fd_var = vn;
                    self.pos += 1;
                } else return null;
            },
            else => {
                if (!isRedirOp(self.tokens[self.pos])) return null;
            },
        }
        switch (self.tokens[self.pos]) {
            .heredoc => |hd| {
                self.pos += 1;
                return .{
                    .fd = fd,
                    .fd_var = fd_var,
                    .kind = .heredoc,
                    .heredoc_body = hd.body,
                    .heredoc_expand = hd.expand,
                };
            },
            else => {},
        }
        const kind = tokenToRedirKind(self.tokens[self.pos]) orelse return null;
        self.pos += 1;
        if (self.pos >= self.tokens.len) return self.failParse("missing redirection target", false);
        const target = switch (self.tokens[self.pos]) {
            .word => |w| blk: {
                self.pos += 1;
                break :blk w;
            },
            else => return self.failParse("expected word after redirection operator", false),
        };
        return .{ .fd = fd, .fd_var = fd_var, .kind = kind, .target = target };
    }

    fn parseTrailingRedirs(self: *Parser) ParseErr![]const ast.Redir {
        var redirs: std.ArrayList(ast.Redir) = .empty;
        while (try self.tryParseRedir()) |r| {
            redirs.append(self.alloc, r) catch {};
        }
        return redirs.toOwnedSlice(self.alloc) catch &.{};
    }

    fn isCompoundStop(self: *const Parser) bool {
        if (self.pos >= self.tokens.len) return true;
        switch (self.tokens[self.pos]) {
            .eof, .rparen, .dsemi, .semi_amp, .dsemi_amp => return true,
            else => {},
        }
        const w = self.peekWordText() orelse return false;
        return std.mem.eql(u8, w, "then") or std.mem.eql(u8, w, "elif") or
            std.mem.eql(u8, w, "else") or std.mem.eql(u8, w, "fi") or
            std.mem.eql(u8, w, "do") or std.mem.eql(u8, w, "done") or
            std.mem.eql(u8, w, "esac") or std.mem.eql(u8, w, "}");
    }

    fn parseCompoundList(self: *Parser) ParseErr!*const ast.Cmd {
        self.skipNewlines();
        if (self.isCompoundStop()) return self.allocCmd(.empty);
        var first = try self.parseAndOr();
        var rest: std.ArrayList(ast.ListItem) = .empty;
        var has_sep = false;
        if (self.pos < self.tokens.len) {
            switch (self.tokens[self.pos]) {
                .amp => {
                    self.pos += 1;
                    first = self.allocCmd(.{ .background = first });
                    has_sep = true;
                },
                .semi, .newline => {
                    self.pos += 1;
                    has_sep = true;
                },
                else => {},
            }
        }
        if (has_sep) {
            while (true) {
                self.skipNewlines();
                if (self.isCompoundStop()) break;
                var next = try self.parseAndOr();
                var more = false;
                if (self.pos < self.tokens.len) {
                    switch (self.tokens[self.pos]) {
                        .amp => {
                            self.pos += 1;
                            next = self.allocCmd(.{ .background = next });
                            more = true;
                        },
                        .semi, .newline => {
                            self.pos += 1;
                            more = true;
                        },
                        else => {},
                    }
                }
                rest.append(self.alloc, .{ .op = .seq, .cmd = next }) catch {};
                if (!more) break;
            }
        }
        if (rest.items.len == 0) return first;
        return self.allocCmd(.{ .list = .{ .first = first, .rest = rest.toOwnedSlice(self.alloc) catch &.{} } });
    }

    fn parseAndOr(self: *Parser) ParseErr!*const ast.Cmd {
        const first = try self.parsePipeline();
        var rest: std.ArrayList(ast.ListItem) = .empty;
        while (self.pos < self.tokens.len) {
            const lop: ast.ListOp = switch (self.tokens[self.pos]) {
                .and_if => blk: {
                    self.pos += 1;
                    break :blk .and_op;
                },
                .or_if => blk: {
                    self.pos += 1;
                    break :blk .or_op;
                },
                else => break,
            };
            self.skipNewlines();
            if (self.peekIsEof()) return self.failParse("unexpected end of input after logical operator", true);
            const next = try self.parsePipeline();
            rest.append(self.alloc, .{ .op = lop, .cmd = next }) catch {};
        }
        if (rest.items.len == 0) return first;
        return self.allocCmd(.{ .list = .{ .first = first, .rest = rest.toOwnedSlice(self.alloc) catch &.{} } });
    }

    fn parsePipeline(self: *Parser) ParseErr!*const ast.Cmd {
        if (self.peekIsKw("time")) {
            self.pos += 1;
            var posix = false;
            if (self.peekIsKw("-p")) {
                posix = true;
                self.pos += 1;
            }
            if (self.peekIsEof() or self.isCompoundStop() or
                self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline)
            {
                return self.allocCmd(.{ .time_cmd = .{ .posix = posix, .cmd = self.allocCmd(.empty) } });
            }
            const inner = try self.parsePipeline();
            return self.allocCmd(.{ .time_cmd = .{ .posix = posix, .cmd = inner } });
        }

        var saw_bang = false;
        var negated = false;
        while (self.peekIsKw("!")) {
            saw_bang = true;
            negated = !negated;
            self.pos += 1;
        }
        if (saw_bang and (self.peekIsEof() or self.isCompoundStop() or
            self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline or
            self.tokens[self.pos] == .and_if or self.tokens[self.pos] == .or_if or self.tokens[self.pos] == .amp))
        {
            if (!negated) return self.allocCmd(.empty);
            const cmds = self.alloc.alloc(*const ast.Cmd, 1) catch unreachable;
            cmds[0] = self.allocCmd(.empty);
            const ms = self.alloc.alloc(bool, 1) catch unreachable;
            ms[0] = false;
            return self.allocCmd(.{ .pipeline = .{ .negated = true, .cmds = cmds, .merge_stderr = ms } });
        }

        const first = try self.parseCommand();
        var cmds: std.ArrayList(*const ast.Cmd) = .empty;
        var merge_stderr: std.ArrayList(bool) = .empty;
        cmds.append(self.alloc, first) catch {};
        while (self.pos < self.tokens.len and (self.tokens[self.pos] == .pipe or self.tokens[self.pos] == .pipe_amp)) {
            const is_merge = self.tokens[self.pos] == .pipe_amp;
            merge_stderr.append(self.alloc, is_merge) catch {};
            self.pos += 1;
            self.skipNewlines();
            if (self.peekIsEof()) return self.failParse("unexpected end of input after '|'", true);
            cmds.append(self.alloc, try self.parseCommand()) catch {};
        }
        merge_stderr.append(self.alloc, false) catch {};
        if (cmds.items.len == 1 and !negated) return cmds.items[0];
        return self.allocCmd(.{ .pipeline = .{
            .negated = negated,
            .cmds = cmds.toOwnedSlice(self.alloc) catch &.{},
            .merge_stderr = merge_stderr.toOwnedSlice(self.alloc) catch &.{},
        } });
    }

    fn parseCommand(self: *Parser) ParseErr!*const ast.Cmd {
        if (self.pos >= self.tokens.len or self.peekIsEof()) {
            return self.failParse("unexpected end of input", true);
        }
        switch (self.tokens[self.pos]) {
            .lparen => return self.parseSubshell(),
            .arith_cmd => |expr| {
                const line = self.curLine();
                self.pos += 1;
                const redirs = try self.parseTrailingRedirs();
                return self.allocCmd(.{ .arith_cmd = .{ .expr = expr, .redirs = redirs, .line = line } });
            },
            else => {},
        }
        if (self.peekIsKw("[[")) return self.parseCondCmd();
        if (self.peekIsKw("coproc")) {
            self.pos += 1;
            var cp_name: []const u8 = "COPROC";
            if (self.pos + 1 < self.tokens.len) {
                if (self.peekWordText()) |cand| {
                    if (isValidVarName(cand)) {
                        const next_is_compound = switch (self.tokens[self.pos + 1]) {
                            .lparen, .arith_cmd => true,
                            .word => |nw| if (nw.asPlainLiteral(self.alloc)) |kw|
                                std.mem.eql(u8, kw, "{") or std.mem.eql(u8, kw, "[[") or
                                    std.mem.eql(u8, kw, "if") or std.mem.eql(u8, kw, "while") or
                                    std.mem.eql(u8, kw, "until") or std.mem.eql(u8, kw, "for") or
                                    std.mem.eql(u8, kw, "case")
                            else
                                false,
                            else => false,
                        };
                        if (next_is_compound) {
                            cp_name = cand;
                            self.pos += 1;
                        }
                    }
                }
            }
            const body = try self.parseCommand();
            return self.allocCmd(.{ .coproc_cmd = .{ .name = cp_name, .body = body } });
        }
        if (self.peekIsKw("function")) {
            self.pos += 1;
            const name = self.peekWordText() orelse return self.failParse("expected function name after 'function'", self.peekIsEof());
            if (!isValidFuncName(name)) return self.failParse("invalid function name", false);
            self.pos += 1;
            if (self.pos + 1 < self.tokens.len and self.tokens[self.pos] == .lparen and self.tokens[self.pos + 1] == .rparen) {
                self.pos += 2;
            }
            self.skipNewlines();
            const body = try self.parseCommand();
            return self.allocCmd(.{ .func_def = .{ .name = name, .body = body } });
        }
        if (self.peekIsKw("{")) return self.parseGroup();
        if (self.peekIsKw("if")) return self.parseIf();
        if (self.peekIsKw("while")) return self.parseWhile(false);
        if (self.peekIsKw("until")) return self.parseWhile(true);
        if (self.peekIsKw("for")) return self.parseFor();
        if (self.peekIsKw("select")) return self.parseSelect();
        if (self.peekIsKw("case")) return self.parseCase();

        if (self.pos + 2 < self.tokens.len and self.tokens[self.pos + 1] == .lparen and self.tokens[self.pos + 2] == .rparen) {
            if (self.peekWordText()) |name| {
                if (isValidFuncName(name)) {
                    self.pos += 3;
                    self.skipNewlines();
                    const body = try self.parseCommand();
                    return self.allocCmd(.{ .func_def = .{ .name = name, .body = body } });
                }
            }
        }
        return self.parseSimple();
    }

    fn parseSubshell(self: *Parser) ParseErr!*const ast.Cmd {
        self.pos += 1;
        const body = try self.parseCompoundList();
        self.skipNewlines();
        if (self.pos >= self.tokens.len or self.tokens[self.pos] != .rparen) {
            return self.failParse("expected ')' to close subshell", self.peekIsEof());
        }
        self.pos += 1;
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .subshell = .{ .body = body, .redirs = redirs } });
    }

    fn parseGroup(self: *Parser) ParseErr!*const ast.Cmd {
        self.pos += 1;
        const body = try self.parseCompoundList();
        self.skipNewlines();
        try self.expectKw("}");
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .group = .{ .body = body, .redirs = redirs } });
    }

    fn parseIf(self: *Parser) ParseErr!*const ast.Cmd {
        try self.expectKw("if");
        var branches: std.ArrayList(ast.IfBranch) = .empty;
        const cond = try self.parseCompoundList();
        try self.expectKw("then");
        const body = try self.parseCompoundList();
        branches.append(self.alloc, .{ .cond = cond, .body = body }) catch {};
        while (self.peekIsKw("elif")) {
            self.pos += 1;
            const econd = try self.parseCompoundList();
            try self.expectKw("then");
            const ebody = try self.parseCompoundList();
            branches.append(self.alloc, .{ .cond = econd, .body = ebody }) catch {};
        }
        var else_body: ?*const ast.Cmd = null;
        if (self.peekIsKw("else")) {
            self.pos += 1;
            else_body = try self.parseCompoundList();
        }
        try self.expectKw("fi");
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .if_cmd = .{
            .branches = branches.toOwnedSlice(self.alloc) catch &.{},
            .else_body = else_body,
            .redirs = redirs,
        } });
    }

    fn parseWhile(self: *Parser, until: bool) ParseErr!*const ast.Cmd {
        self.pos += 1;
        const cond = try self.parseCompoundList();
        try self.expectKw("do");
        const body = try self.parseCompoundList();
        try self.expectKw("done");
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .while_cmd = .{ .until = until, .cond = cond, .body = body, .redirs = redirs } });
    }

    fn parseSelect(self: *Parser) ParseErr!*const ast.Cmd {
        try self.expectKw("select");
        const var_name = self.peekWordText() orelse return self.failParse("expected variable name after 'select'", false);
        if (!isValidVarName(var_name)) return self.failParse("invalid variable name in select loop", false);
        self.pos += 1;
        self.skipNewlines();
        var words: ?[]const ast.Word = null;
        if (self.peekIsKw("in")) {
            self.pos += 1;
            var ws: std.ArrayList(ast.Word) = .empty;
            while (self.pos < self.tokens.len) {
                switch (self.tokens[self.pos]) {
                    .word => |w| {
                        ws.append(self.alloc, w) catch {};
                        self.pos += 1;
                    },
                    else => break,
                }
            }
            if (self.pos < self.tokens.len and (self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline)) self.pos += 1;
            words = ws.toOwnedSlice(self.alloc) catch &.{};
        } else if (self.pos < self.tokens.len and (self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline)) {
            self.pos += 1;
        }
        self.skipNewlines();
        try self.expectKw("do");
        const body = try self.parseCompoundList();
        try self.expectKw("done");
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .select_cmd = .{ .var_name = var_name, .words = words, .body = body, .redirs = redirs } });
    }

    fn parseFor(self: *Parser) ParseErr!*const ast.Cmd {
        try self.expectKw("for");
        if (self.pos < self.tokens.len and self.tokens[self.pos] == .arith_cmd) {
            const hdr = self.tokens[self.pos].arith_cmd;
            self.pos += 1;
            const parts = splitForArithHeader(hdr) orelse return self.failParse("for ((...)) requires two ';'", false);
            if (self.pos < self.tokens.len and (self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline)) self.pos += 1;
            self.skipNewlines();
            const body = if (self.peekIsKw("{")) blk: {
                self.pos += 1;
                const b = try self.parseCompoundList();
                try self.expectKw("}");
                break :blk b;
            } else blk: {
                try self.expectKw("do");
                const b = try self.parseCompoundList();
                try self.expectKw("done");
                break :blk b;
            };
            const redirs = try self.parseTrailingRedirs();
            return self.allocCmd(.{ .for_arith = .{
                .init = parts.init,
                .cond = parts.cond,
                .step = parts.step,
                .body = body,
                .redirs = redirs,
            } });
        }
        const var_name = self.peekWordText() orelse return self.failParse("expected variable name after 'for'", false);
        if (!isValidVarName(var_name)) return self.failParse("invalid variable name in for loop", false);
        self.pos += 1;
        self.skipNewlines();
        var words: ?[]const ast.Word = null;
        if (self.peekIsKw("in")) {
            self.pos += 1;
            var ws: std.ArrayList(ast.Word) = .empty;
            while (self.pos < self.tokens.len) {
                switch (self.tokens[self.pos]) {
                    .word => |w| {
                        ws.append(self.alloc, w) catch {};
                        self.pos += 1;
                    },
                    else => break,
                }
            }
            if (self.pos < self.tokens.len and (self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline)) self.pos += 1;
            words = ws.toOwnedSlice(self.alloc) catch &.{};
        } else if (self.pos < self.tokens.len and (self.tokens[self.pos] == .semi or self.tokens[self.pos] == .newline)) {
            self.pos += 1;
        }
        self.skipNewlines();
        try self.expectKw("do");
        const body = try self.parseCompoundList();
        try self.expectKw("done");
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .for_cmd = .{ .var_name = var_name, .words = words, .body = body, .redirs = redirs } });
    }

    fn parseCase(self: *Parser) ParseErr!*const ast.Cmd {
        try self.expectKw("case");
        if (self.pos >= self.tokens.len) return self.failParse("expected word after 'case'", false);
        const word = switch (self.tokens[self.pos]) {
            .word => |w| blk: {
                self.pos += 1;
                break :blk w;
            },
            else => return self.failParse("expected word after 'case'", false),
        };
        self.skipNewlines();
        try self.expectKw("in");
        var arms: std.ArrayList(ast.CaseArm) = .empty;
        while (true) {
            self.skipNewlines();
            if (self.peekIsKw("esac")) {
                self.pos += 1;
                break;
            }
            if (self.peekIsEof()) return self.failParse("unterminated case statement", true);
            if (self.tokens[self.pos] == .lparen) self.pos += 1;
            var pats: std.ArrayList(ast.Word) = .empty;
            while (true) {
                if (self.pos >= self.tokens.len) return self.failParse("unexpected EOF in case pattern", true);
                switch (self.tokens[self.pos]) {
                    .word => |w| {
                        pats.append(self.alloc, w) catch {};
                        self.pos += 1;
                    },
                    else => return self.failParse("expected pattern in case arm", false),
                }
                if (self.pos < self.tokens.len and self.tokens[self.pos] == .pipe) {
                    self.pos += 1;
                    continue;
                }
                break;
            }
            if (self.pos >= self.tokens.len or self.tokens[self.pos] != .rparen) {
                return self.failParse("expected ')' after case pattern", false);
            }
            self.pos += 1;
            const body = try self.parseCompoundList();
            self.skipNewlines();
            var term: ast.CaseTerm = .brk;
            if (self.pos < self.tokens.len) {
                switch (self.tokens[self.pos]) {
                    .dsemi => {
                        term = .brk;
                        self.pos += 1;
                    },
                    .semi_amp => {
                        term = .fallthrough;
                        self.pos += 1;
                    },
                    .dsemi_amp => {
                        term = .continue_test;
                        self.pos += 1;
                    },
                    else => {},
                }
            }
            arms.append(self.alloc, .{
                .patterns = pats.toOwnedSlice(self.alloc) catch &.{},
                .body = body,
                .term = term,
            }) catch {};
        }
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .case_cmd = .{
            .word = word,
            .arms = arms.toOwnedSlice(self.alloc) catch &.{},
            .redirs = redirs,
        } });
    }

    fn peekCondBinaryOp(self: *const Parser) ?[]const u8 {
        if (self.pos >= self.tokens.len) return null;
        return switch (self.tokens[self.pos]) {
            .less => "<",
            .great => ">",
            .word => |w| blk: {
                const s = w.asPlainLiteral(self.alloc) orelse break :blk null;
                const ops = [_][]const u8{
                    "==", "=", "!=", "=~", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef",
                };
                for (ops) |o| if (std.mem.eql(u8, s, o)) break :blk o;
                break :blk null;
            },
            else => null,
        };
    }

    fn parseCondCmd(self: *Parser) ParseErr!*const ast.Cmd {
        const line = self.curLine();
        try self.expectKw("[[");
        self.skipNewlines();
        const expr = try self.parseCondOr();
        self.skipNewlines();
        try self.expectKw("]]");
        const redirs = try self.parseTrailingRedirs();
        return self.allocCmd(.{ .cond_cmd = .{ .expr = expr, .redirs = redirs, .line = line } });
    }

    fn parseCondOr(self: *Parser) ParseErr!*const ast.CondExpr {
        var lhs = try self.parseCondAnd();
        while (true) {
            self.skipNewlines();
            if (self.pos < self.tokens.len and self.tokens[self.pos] == .or_if) {
                self.pos += 1;
                self.skipNewlines();
                lhs = self.allocCond(.{ .or_expr = .{ .a = lhs, .b = try self.parseCondAnd() } });
            } else break;
        }
        return lhs;
    }

    fn parseCondAnd(self: *Parser) ParseErr!*const ast.CondExpr {
        var lhs = try self.parseCondNot();
        while (true) {
            self.skipNewlines();
            if (self.pos < self.tokens.len and self.tokens[self.pos] == .and_if) {
                self.pos += 1;
                self.skipNewlines();
                lhs = self.allocCond(.{ .and_expr = .{ .a = lhs, .b = try self.parseCondNot() } });
            } else break;
        }
        return lhs;
    }

    fn parseCondNot(self: *Parser) ParseErr!*const ast.CondExpr {
        self.skipNewlines();
        if (self.peekIsKw("!")) {
            self.pos += 1;
            return self.allocCond(.{ .not_expr = try self.parseCondNot() });
        }
        return self.parseCondPrimary();
    }

    fn parseCondPrimary(self: *Parser) ParseErr!*const ast.CondExpr {
        self.skipNewlines();
        if (self.pos >= self.tokens.len or self.peekIsEof()) {
            return self.failParse("expected expression inside [[ ... ]]", true);
        }
        if (self.tokens[self.pos] == .lparen) {
            self.pos += 1;
            const inner = try self.parseCondOr();
            self.skipNewlines();
            if (self.pos >= self.tokens.len or self.tokens[self.pos] != .rparen) {
                return self.failParse("expected ')' inside [[ ... ]]", self.peekIsEof());
            }
            self.pos += 1;
            return inner;
        }
        if (self.peekWordText()) |uop| {
            if (isCondUnaryOp(uop) and self.pos + 1 < self.tokens.len) {
                switch (self.tokens[self.pos + 1]) {
                    .word => |arg_w| {
                        const is_close = if (arg_w.asPlainLiteral(self.alloc)) |s| std.mem.eql(u8, s, "]]") else false;
                        if (!is_close) {
                            self.pos += 2;
                            return self.allocCond(.{ .unary = .{ .op = uop, .arg = arg_w } });
                        }
                    },
                    else => {},
                }
            }
        }
        const lhs = switch (self.tokens[self.pos]) {
            .word => |w| blk: {
                if (w.asPlainLiteral(self.alloc)) |s| {
                    if (std.mem.eql(u8, s, "]]")) return self.failParse("unexpected ']]'", false);
                }
                self.pos += 1;
                break :blk w;
            },
            else => return self.failParse("unexpected token in [[ ... ]]", false),
        };
        if (self.peekCondBinaryOp()) |bop| {
            self.pos += 1;
            if (self.pos >= self.tokens.len) return self.failParse("expected right-hand operand in [[ ... ]]", true);
            const rhs = switch (self.tokens[self.pos]) {
                .word => |w| blk: {
                    self.pos += 1;
                    break :blk w;
                },
                else => return self.failParse("expected word after binary op in [[ ... ]]", false),
            };
            return self.allocCond(.{ .binary = .{ .lhs = lhs, .op = bop, .rhs = rhs } });
        }
        return self.allocCond(.{ .non_empty = lhs });
    }

    fn parseArrayLiteral(self: *Parser) ParseErr!struct { items: []const ast.Word, bad: bool } {
        self.pos += 1;
        var items: std.ArrayList(ast.Word) = .empty;
        var bad = false;
        while (true) {
            self.skipNewlines();
            if (self.pos >= self.tokens.len or self.peekIsEof()) {
                return self.failParse("unterminated array literal (...)", true);
            }
            if (self.tokens[self.pos] == .rparen) {
                self.pos += 1;
                break;
            }
            switch (self.tokens[self.pos]) {
                .word => |w| {
                    items.append(self.alloc, w) catch {};
                    self.pos += 1;
                },
                else => {
                    bad = true;
                    var depth: usize = 1;
                    while (self.pos < self.tokens.len and !self.peekIsEof() and depth > 0) {
                        switch (self.tokens[self.pos]) {
                            .lparen => {
                                depth += 1;
                                self.pos += 1;
                            },
                            .rparen => {
                                depth -= 1;
                                self.pos += 1;
                            },
                            .newline => break,
                            else => self.pos += 1,
                        }
                    }
                    break;
                },
            }
        }
        return .{ .items = items.toOwnedSlice(self.alloc) catch &.{}, .bad = bad };
    }

    fn parseSimple(self: *Parser) ParseErr!*const ast.Cmd {
        const line = self.curLine();
        var assigns: std.ArrayList(ast.Assign) = .empty;
        var words: std.ArrayList(ast.Word) = .empty;
        var decl_assigns: std.ArrayList(ast.Assign) = .empty;
        var redirs: std.ArrayList(ast.Redir) = .empty;

        while (self.pos < self.tokens.len) {
            if (try self.tryParseRedir()) |r| {
                redirs.append(self.alloc, r) catch {};
                continue;
            }
            switch (self.tokens[self.pos]) {
                .word => |w| {
                    self.pos += 1;
                    if (words.items.len == 0) {
                        if (splitAssignment(self.alloc, w)) |a_val| {
                            var assign = a_val;
                            if (assign.value.parts.len == 0 and self.pos < self.tokens.len and self.tokens[self.pos] == .lparen) {
                                const arr_res = try self.parseArrayLiteral();
                                assign.array_items = arr_res.items;
                                assign.bad_syntax = arr_res.bad or assign.subscript != null;
                            }
                            assigns.append(self.alloc, assign) catch {};
                            continue;
                        }
                    } else if (isDeclBuiltin(self.alloc, words.items[0])) {
                        if (splitAssignment(self.alloc, w)) |a_val| {
                            if (a_val.value.parts.len == 0 and a_val.subscript == null and
                                self.pos < self.tokens.len and self.tokens[self.pos] == .lparen)
                            {
                                var assign = a_val;
                                const arr_res = try self.parseArrayLiteral();
                                assign.array_items = arr_res.items;
                                assign.bad_syntax = arr_res.bad;
                                decl_assigns.append(self.alloc, assign) catch {};
                                continue;
                            }
                        }
                    }
                    words.append(self.alloc, w) catch {};
                },
                else => break,
            }
        }

        if (assigns.items.len == 0 and words.items.len == 0 and decl_assigns.items.len == 0 and redirs.items.len == 0) {
            return self.failParse("unexpected token", false);
        }
        return self.allocCmd(.{ .simple = .{
            .assigns = assigns.toOwnedSlice(self.alloc) catch &.{},
            .words = words.toOwnedSlice(self.alloc) catch &.{},
            .decl_assigns = decl_assigns.toOwnedSlice(self.alloc) catch &.{},
            .redirs = redirs.toOwnedSlice(self.alloc) catch &.{},
            .line = line,
        } });
    }
};

pub fn parseFromLine(
    alloc: std.mem.Allocator,
    src: []const u8,
    start_line: u64,
    require_heredoc_delim: bool,
    lex_err: ?*lexer.LexErrorInfo,
    parse_err: ?*ParseErrorInfo,
) ParseErr!*const ast.Cmd {
    const lexed = try lexer.tokenizeFromLine(alloc, src, start_line, require_heredoc_delim, lex_err);
    var p = Parser{
        .alloc = alloc,
        .tokens = lexed.tokens,
        .lines = lexed.lines,
        .err_info = parse_err,
    };
    const cmd = try p.parseCompoundList();
    p.skipNewlines();
    if (!p.peekIsEof()) return p.failParse("unexpected trailing token", false);
    return cmd;
}

pub fn parseWithMode(alloc: std.mem.Allocator, src: []const u8, require_heredoc_delim: bool) ParseErr!*const ast.Cmd {
    return parseFromLine(alloc, src, 1, require_heredoc_delim, null, null);
}

pub fn parse(alloc: std.mem.Allocator, src: []const u8) ParseErr!*const ast.Cmd {
    return parseWithMode(alloc, src, false);
}

test "parser handles pipelines, if, for, and assignments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const c1 = try parse(a, "FOO=bar echo hello | wc -l");
    try std.testing.expect(c1.* == .pipeline);
    const c2 = try parse(a, "if true; then echo yes; else echo no; fi");
    try std.testing.expect(c2.* == .if_cmd);
    const c3 = try parse(a, "for x in a b c; do echo $x; done");
    try std.testing.expect(c3.* == .for_cmd);
    const c4 = try parse(a, "greet() { echo hi $1; }");
    try std.testing.expect(c4.* == .func_def);
}
