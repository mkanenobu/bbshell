const std = @import("std");
const ast = @import("ast.zig");

pub const LexErr = error{
    LexError,
    Incomplete,
};

pub const LexErrorInfo = struct {
    msg: []const u8 = "",
    pos: usize = 0,
    incomplete: bool = false,
};

pub const Token = union(enum) {
    word: ast.Word,
    io_number: i32,
    fd_var: []const u8,
    pipe,
    pipe_amp,
    and_if,
    or_if,
    semi,
    dsemi,
    semi_amp,
    dsemi_amp,
    amp,
    and_great,
    and_dgreat,
    lparen,
    rparen,
    arith_cmd: []const u8,
    less,
    great,
    great_pipe,
    dgreat,
    less_great,
    great_and,
    less_and,
    dless,
    dless_dash,
    heredoc: struct { body: []const u8, expand: bool },
    tless,
    newline,
    eof,
};

inline fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r';
}

inline fn isDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}

inline fn isNameStart(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_';
}

inline fn isNameCont(b: u8) bool {
    return isNameStart(b) or isDigit(b);
}

inline fn isSpecialParam(b: u8) bool {
    return b == '?' or b == '$' or b == '#' or b == '@' or b == '*' or b == '!' or b == '-' or isDigit(b);
}

inline fn isMeta(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n' or
        b == '|' or b == '&' or b == ';' or b == '(' or b == ')' or b == '<' or b == '>';
}

inline fn isCmdWordDelim(b: u8) bool {
    return b == 0 or isMeta(b);
}

inline fn isExtglobLead(b: u8) bool {
    return b == '?' or b == '*' or b == '+' or b == '@' or b == '!';
}

fn hexVal(b: u8) ?u8 {
    if (b >= '0' and b <= '9') return b - '0';
    if (b >= 'a' and b <= 'f') return 10 + (b - 'a');
    if (b >= 'A' and b <= 'F') return 10 + (b - 'A');
    return null;
}

fn pushLit(alloc: std.mem.Allocator, parts: *std.ArrayList(ast.WordPart), buf: *std.ArrayList(u8)) void {
    if (buf.items.len > 0) {
        const s = buf.toOwnedSlice(alloc) catch "";
        parts.append(alloc, .{ .literal = s }) catch {};
    }
}

const PendingHd = struct {
    delim: []const u8,
    strip_tabs: bool,
};

const PendingHereDoc = struct {
    token_idx: usize,
    delim: []const u8,
    strip_tabs: bool,
    expand: bool,
};

pub const Lexer = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    line: u64 = 1,
    err_info: ?*LexErrorInfo = null,

    fn failLex(self: *Lexer, msg: []const u8, pos: usize, incomplete: bool) LexErr {
        if (self.err_info) |ei| {
            ei.* = .{ .msg = msg, .pos = pos, .incomplete = incomplete };
        }
        return if (incomplete) error.Incomplete else error.LexError;
    }

    inline fn atEnd(self: *const Lexer) bool {
        return self.pos >= self.src.len;
    }

    inline fn peek(self: *const Lexer) u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else 0;
    }

    inline fn peekAt(self: *const Lexer, offset: usize) u8 {
        const idx = self.pos + offset;
        return if (idx < self.src.len) self.src[idx] else 0;
    }

    fn skipBlanksAndComments(self: *Lexer) void {
        while (true) {
            while (!self.atEnd() and isBlank(self.peek())) : (self.pos += 1) {}
            if (self.peek() == '\\' and self.peekAt(1) == '\n') {
                self.pos += 2;
                self.line += 1;
                continue;
            }
            if (self.peek() == '#') {
                while (!self.atEnd() and self.peek() != '\n') : (self.pos += 1) {}
                break;
            }
            break;
        }
    }

    fn readHeredocDelimInline(self: *Lexer) []const u8 {
        while (!self.atEnd() and (self.peek() == ' ' or self.peek() == '\t')) : (self.pos += 1) {}
        var out: std.ArrayList(u8) = .empty;
        while (!self.atEnd()) {
            const c = self.peek();
            if (isCmdWordDelim(c)) break;
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
                out.append(self.alloc, self.peek()) catch {};
                self.pos += 1;
            } else if (c == '\'') {
                self.pos += 1;
                while (!self.atEnd() and self.peek() != '\'') : (self.pos += 1) {
                    out.append(self.alloc, self.peek()) catch {};
                }
                if (!self.atEnd()) self.pos += 1;
            } else if (c == '"') {
                self.pos += 1;
                while (!self.atEnd() and self.peek() != '"') {
                    if (self.peek() == '\\' and self.pos + 1 < self.src.len) self.pos += 1;
                    out.append(self.alloc, self.peek()) catch {};
                    self.pos += 1;
                }
                if (!self.atEnd()) self.pos += 1;
            } else {
                out.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }
        return out.toOwnedSlice(self.alloc) catch "";
    }

    fn skipInlineHeredocBody(self: *Lexer, hd: PendingHd) void {
        while (!self.atEnd()) {
            const line_start = self.pos;
            while (!self.atEnd() and self.peek() != '\n') : (self.pos += 1) {}
            const line_end = self.pos;
            if (!self.atEnd() and self.peek() == '\n') self.pos += 1;
            var check_start = line_start;
            if (hd.strip_tabs) {
                while (check_start < line_end and self.src[check_start] == '\t') : (check_start += 1) {}
            }
            const lv = self.src[check_start..line_end];
            if (std.mem.eql(u8, lv, hd.delim)) return;
            if (lv.len == hd.delim.len + 1 and lv[lv.len - 1] == ')' and std.mem.eql(u8, lv[0..hd.delim.len], hd.delim)) {
                self.pos = line_end - 1;
                return;
            }
            if (std.mem.eql(u8, lv, ")")) {
                self.pos = line_end - 1;
                return;
            }
        }
    }

    fn readCmdSubst(self: *Lexer) LexErr![]const u8 {
        const start = self.pos;
        var depth: usize = 1;
        var in_sq = false;
        var in_dq = false;
        var case_depth: usize = 0;
        var expect_case_in = false;
        var in_case_pat = false;
        var at_word_start = true;
        var pending_hds: std.ArrayList(PendingHd) = .empty;

        while (!self.atEnd()) {
            const c = self.peek();
            if (in_sq) {
                self.pos += 1;
                if (c == '\'') in_sq = false;
                at_word_start = false;
                continue;
            }
            if (c == '\\') {
                self.pos += 1;
                if (!self.atEnd()) self.pos += 1;
                at_word_start = false;
                continue;
            }
            if (in_dq) {
                if (c == '"') {
                    in_dq = false;
                    self.pos += 1;
                } else if (c == '$' and self.peekAt(1) == '(') {
                    self.pos += 2;
                    _ = try self.readCmdSubst();
                } else {
                    self.pos += 1;
                }
                at_word_start = false;
                continue;
            }
            if (c == '\n') {
                self.pos += 1;
                if (pending_hds.items.len > 0) {
                    for (pending_hds.items) |hd| self.skipInlineHeredocBody(hd);
                    pending_hds.clearRetainingCapacity();
                }
                at_word_start = true;
                continue;
            }
            if (c == '#' and at_word_start) {
                while (!self.atEnd() and self.peek() != '\n') : (self.pos += 1) {}
                continue;
            }
            if (c == '\'') {
                in_sq = true;
                at_word_start = false;
                self.pos += 1;
            } else if (c == '"') {
                in_dq = true;
                at_word_start = false;
                self.pos += 1;
            } else if (c == '<' and self.peekAt(1) == '<' and self.peekAt(2) != '<') {
                self.pos += 2;
                var strip_tabs = false;
                if (!self.atEnd() and self.peek() == '-') {
                    strip_tabs = true;
                    self.pos += 1;
                }
                const delim = self.readHeredocDelimInline();
                if (delim.len > 0) {
                    pending_hds.append(self.alloc, .{ .delim = delim, .strip_tabs = strip_tabs }) catch {};
                }
                at_word_start = true;
            } else if (c == ';' and self.peekAt(1) == ';') {
                self.pos += 2;
                if (!self.atEnd() and self.peek() == '&') self.pos += 1;
                if (case_depth > 0) in_case_pat = true;
                at_word_start = true;
            } else if (c == ';' and self.peekAt(1) == '&') {
                self.pos += 2;
                if (case_depth > 0) in_case_pat = true;
                at_word_start = true;
            } else if (c == '$' and self.peekAt(1) == '(') {
                self.pos += 2;
                _ = try self.readCmdSubst();
                at_word_start = false;
            } else if (c == '(') {
                depth += 1;
                at_word_start = true;
                self.pos += 1;
            } else if (c == ')') {
                if (in_case_pat and depth == 1) {
                    in_case_pat = false;
                    at_word_start = true;
                    self.pos += 1;
                    continue;
                }
                depth -= 1;
                if (depth == 0) {
                    const end = self.pos;
                    self.pos += 1;
                    return self.src[start..end];
                }
                at_word_start = true;
                self.pos += 1;
            } else if (at_word_start and isNameStart(c)) {
                const ws = self.pos;
                while (!self.atEnd() and !isCmdWordDelim(self.peek()) and self.peek() != '\'' and self.peek() != '"' and self.peek() != '\\') : (self.pos += 1) {}
                const kw = self.src[ws..self.pos];
                if (std.mem.eql(u8, kw, "case")) {
                    case_depth += 1;
                    expect_case_in = true;
                    in_case_pat = false;
                } else if (std.mem.eql(u8, kw, "in") and expect_case_in) {
                    expect_case_in = false;
                    in_case_pat = true;
                } else if (std.mem.eql(u8, kw, "esac") and case_depth > 0) {
                    case_depth -= 1;
                    in_case_pat = false;
                }
                at_word_start = false;
            } else {
                at_word_start = isCmdWordDelim(c);
                self.pos += 1;
            }
        }
        return self.failLex("unterminated command substitution $(...)", start, true);
    }

    fn tryReadArithSubst(self: *Lexer) ?[]const u8 {
        const start = self.pos;
        var paren_depth: usize = 0;
        var in_sq = false;
        var in_dq = false;
        while (!self.atEnd()) {
            const c = self.peek();
            if (in_sq) {
                if (c == '\'') in_sq = false;
                self.pos += 1;
                continue;
            }
            if (in_dq) {
                if (c == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 2;
                    continue;
                }
                if (c == '"') in_dq = false;
                self.pos += 1;
                continue;
            }
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (c == '$' and self.peekAt(1) == '(' and self.peekAt(2) != '(') {
                self.pos += 2;
                _ = self.readCmdSubst() catch return null;
                continue;
            }
            if (c == '\'') {
                in_sq = true;
                self.pos += 1;
            } else if (c == '"') {
                in_dq = true;
                self.pos += 1;
            } else if (c == '(') {
                paren_depth += 1;
                self.pos += 1;
            } else if (c == ')') {
                if (paren_depth == 0) {
                    if (self.peekAt(1) == ')') {
                        const end = self.pos;
                        self.pos += 2;
                        return self.src[start..end];
                    }
                    return null;
                }
                paren_depth -= 1;
                self.pos += 1;
            } else self.pos += 1;
        }
        return null;
    }

    fn readBracketSubscript(self: *Lexer) LexErr![]const u8 {
        const open = self.pos;
        self.pos += 1;
        const start = self.pos;
        var depth: usize = 1;
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (c == '[') {
                depth += 1;
                self.pos += 1;
            } else if (c == ']') {
                depth -= 1;
                if (depth == 0) {
                    const end = self.pos;
                    self.pos += 1;
                    return self.src[start..end];
                }
                self.pos += 1;
            } else self.pos += 1;
        }
        return self.failLex("unterminated array subscript [...]", open, true);
    }

    fn readWordUntilBraceOrSlash(self: *Lexer, stop_on_slash: bool, in_dq: bool) LexErr!struct { word: ast.Word, hit_slash: bool } {
        var parts: std.ArrayList(ast.WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        const start = self.pos;
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '}') {
                self.pos += 1;
                pushLit(self.alloc, &parts, &lit);
                return .{ .word = .{ .parts = parts.toOwnedSlice(self.alloc) catch &.{} }, .hit_slash = false };
            }
            if (stop_on_slash and c == '/' and (parts.items.len > 0 or lit.items.len > 0)) {
                self.pos += 1;
                pushLit(self.alloc, &parts, &lit);
                return .{ .word = .{ .parts = parts.toOwnedSlice(self.alloc) catch &.{} }, .hit_slash = true };
            }
            if (c == '\'' and !in_dq) {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readSingleQuoted()) catch {};
            } else if (c == '"') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDoubleQuoted()) catch {};
            } else if (c == '\\') {
                self.pos += 1;
                if (!self.atEnd()) {
                    const nc = self.peek();
                    if (stop_on_slash and (nc == '*' or nc == '?' or nc == '[' or nc == ']' or nc == '\\')) {
                        lit.append(self.alloc, '\\') catch {};
                    }
                    lit.append(self.alloc, nc) catch {};
                    self.pos += 1;
                }
            } else if (c == '$') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDollarCtx(in_dq)) catch {};
            } else if (c == '`') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readBacktick()) catch {};
            } else {
                lit.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }
        return self.failLex("unterminated ${...}", start, true);
    }

    fn readWordUntilBrace(self: *Lexer, in_dq: bool) LexErr!ast.Word {
        var parts: std.ArrayList(ast.WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        const start = self.pos;
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '}') {
                self.pos += 1;
                pushLit(self.alloc, &parts, &lit);
                return .{ .parts = parts.toOwnedSlice(self.alloc) catch &.{} };
            } else if (c == '\'' and !in_dq) {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readSingleQuoted()) catch {};
            } else if (c == '"') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDoubleQuoted()) catch {};
            } else if (c == '\\') {
                self.pos += 1;
                if (!self.atEnd()) {
                    const nc = self.peek();
                    if (in_dq and !(nc == '$' or nc == '`' or nc == '"' or nc == '\\' or nc == '}')) {
                        lit.append(self.alloc, '\\') catch {};
                    }
                    lit.append(self.alloc, nc) catch {};
                    self.pos += 1;
                }
            } else if (c == '$') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDollarCtx(in_dq)) catch {};
            } else if (c == '`') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readBacktick()) catch {};
            } else {
                lit.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }
        return self.failLex("unterminated ${...}", start, true);
    }

    fn skipBalancedBracedParam(self: *Lexer, start: usize) LexErr!ast.WordPart {
        self.pos = start;
        var depth: usize = 1;
        var in_sq = false;
        var in_dq = false;
        while (!self.atEnd()) {
            const ch = self.peek();
            if (in_sq) {
                self.pos += 1;
                if (ch == '\'') in_sq = false;
                continue;
            }
            if (ch == '\\') {
                self.pos += 1;
                if (!self.atEnd()) self.pos += 1;
                continue;
            }
            if (in_dq) {
                self.pos += 1;
                if (ch == '"') in_dq = false else if (ch == '{') depth += 1 else if (ch == '}') {
                    depth -= 1;
                    if (depth == 0) {
                        return .{ .param = .{ .name = "", .op = .{ .bad_subst = self.src[start .. self.pos - 1] } } };
                    }
                }
                continue;
            }
            if (ch == '\'') {
                in_sq = true;
                self.pos += 1;
            } else if (ch == '"') {
                in_dq = true;
                self.pos += 1;
            } else if (ch == '{') {
                depth += 1;
                self.pos += 1;
            } else if (ch == '}') {
                depth -= 1;
                self.pos += 1;
                if (depth == 0) {
                    return .{ .param = .{ .name = "", .op = .{ .bad_subst = self.src[start .. self.pos - 1] } } };
                }
            } else self.pos += 1;
        }
        return self.failLex("unterminated ${...}", start, true);
    }

    fn readBracedParam(self: *Lexer, in_dq: bool) LexErr!ast.WordPart {
        const start = self.pos;
        var is_len = false;
        var is_bang = false;
        const next_after_hash = self.peekAt(1);
        if (self.peek() == '#' and (isNameStart(next_after_hash) or isSpecialParam(next_after_hash)) and next_after_hash != '#') {
            is_len = true;
            self.pos += 1;
        } else if (self.peek() == '#' and next_after_hash == '#' and self.peekAt(2) == '}') {
            is_len = true;
            self.pos += 1;
        } else if (self.peek() == '!' and self.peekAt(1) != '}' and self.peekAt(1) != 0 and
            (isNameStart(self.peekAt(1)) or isSpecialParam(self.peekAt(1))))
        {
            is_bang = true;
            self.pos += 1;
        }

        const name_start = self.pos;
        if (!self.atEnd() and isSpecialParam(self.peek()) and !isNameStart(self.peek())) {
            self.pos += 1;
            if (isDigit(self.src[name_start])) {
                while (!self.atEnd() and isDigit(self.peek())) : (self.pos += 1) {}
            }
        } else if (!self.atEnd() and isNameStart(self.peek())) {
            while (!self.atEnd() and isNameCont(self.peek())) : (self.pos += 1) {}
        } else {
            return self.skipBalancedBracedParam(start);
        }
        const name = self.src[name_start..self.pos];

        if (is_bang and !self.atEnd() and (self.peek() == '*' or self.peek() == '@') and self.peekAt(1) == '}') {
            const star_or_at: []const u8 = if (self.peek() == '@') "@" else "*";
            self.pos += 2;
            return .{ .param = .{ .name = name, .subscript = star_or_at, .op = .prefix_names } };
        }

        const subscript: ?[]const u8 = if (!self.atEnd() and self.peek() == '[')
            try self.readBracketSubscript()
        else
            null;

        if (self.atEnd()) return self.failLex("unterminated ${...}", start, true);
        if (self.peek() == '}') {
            self.pos += 1;
            const op: ast.ParamOp = if (is_len)
                .length
            else if (is_bang)
                (if (subscript != null) .keys else .indirect)
            else
                .plain;
            return .{ .param = .{ .name = name, .subscript = subscript, .op = op } };
        }

        if (is_len) return self.skipBalancedBracedParam(start);

        const c = self.peek();
        if (c == '/') {
            const all = self.peekAt(1) == '/';
            self.pos += if (all) 2 else 1;
            const pat_res = try self.readWordUntilBraceOrSlash(true, in_dq);
            const rep = if (pat_res.hit_slash) try self.readWordUntilBrace(in_dq) else ast.Word{};
            return .{ .param = .{ .name = name, .subscript = subscript, .op = .{ .replace = .{ .pat = pat_res.word, .rep = rep, .all = all } } } };
        }
        if (c == '^' or c == ',') {
            const upper = c == '^';
            const all = self.peekAt(1) == c;
            self.pos += if (all) 2 else 1;
            if (self.atEnd()) return self.failLex("unterminated ${...}", start, true);
            const pat_opt: ?ast.Word = if (self.peek() == '}') blk: {
                self.pos += 1;
                break :blk null;
            } else try self.readWordUntilBrace(in_dq);
            return .{ .param = .{ .name = name, .subscript = subscript, .op = .{ .case_mod = .{ .upper = upper, .all = all, .pat = pat_opt } } } };
        }
        if (c == '@' and self.peekAt(1) != 0 and self.peekAt(2) == '}') {
            const kind = self.peekAt(1);
            self.pos += 3;
            return .{ .param = .{ .name = name, .subscript = subscript, .op = .{ .transform = kind } } };
        }

        var op_kind: u8 = 0;
        if (c == ':') {
            const next = self.peekAt(1);
            if (next == '-') {
                op_kind = 1;
                self.pos += 2;
            } else if (next == '=') {
                op_kind = 3;
                self.pos += 2;
            } else if (next == '+') {
                op_kind = 4;
                self.pos += 2;
            } else if (next == '?') {
                op_kind = 5;
                self.pos += 2;
            } else {
                // ${var:off[:len]}
                self.pos += 1;
                const off_start = self.pos;
                var paren_d: usize = 0;
                var brace_d: usize = 0;
                var found_colon = false;
                var off_end = self.pos;
                while (!self.atEnd()) {
                    const ch = self.peek();
                    if (ch == '\\' and self.pos + 1 < self.src.len) {
                        self.pos += 2;
                    } else if (ch == '`') {
                        self.pos += 1;
                        while (!self.atEnd() and self.peek() != '`') {
                            if (self.peek() == '\\' and self.pos + 1 < self.src.len) self.pos += 2 else self.pos += 1;
                        }
                        if (!self.atEnd()) self.pos += 1;
                    } else if (ch == '\'' and !in_dq) {
                        self.pos += 1;
                        while (!self.atEnd() and self.peek() != '\'') : (self.pos += 1) {}
                        if (!self.atEnd()) self.pos += 1;
                    } else if (ch == '"') {
                        self.pos += 1;
                        while (!self.atEnd() and self.peek() != '"') {
                            if (self.peek() == '\\' and self.pos + 1 < self.src.len) self.pos += 2 else self.pos += 1;
                        }
                        if (!self.atEnd()) self.pos += 1;
                    } else if (ch == '$' and self.peekAt(1) == '{') {
                        brace_d += 1;
                        self.pos += 2;
                    } else if (ch == '(') {
                        paren_d += 1;
                        self.pos += 1;
                    } else if (ch == ')' and paren_d > 0) {
                        paren_d -= 1;
                        self.pos += 1;
                    } else if (ch == '}' and brace_d > 0) {
                        brace_d -= 1;
                        self.pos += 1;
                    } else if (ch == ':' and paren_d == 0 and brace_d == 0) {
                        off_end = self.pos;
                        self.pos += 1;
                        found_colon = true;
                        break;
                    } else if (ch == '}' and paren_d == 0 and brace_d == 0) {
                        off_end = self.pos;
                        self.pos += 1;
                        break;
                    } else self.pos += 1;
                }
                const offset = self.src[off_start..off_end];
                var length: ?[]const u8 = null;
                if (found_colon) {
                    const len_start = self.pos;
                    var lp: usize = 0;
                    var lb: usize = 0;
                    while (!self.atEnd()) {
                        const ch = self.peek();
                        if (ch == '\\' and self.pos + 1 < self.src.len) {
                            self.pos += 2;
                        } else if (ch == '`') {
                            self.pos += 1;
                            while (!self.atEnd() and self.peek() != '`') {
                                if (self.peek() == '\\' and self.pos + 1 < self.src.len) self.pos += 2 else self.pos += 1;
                            }
                            if (!self.atEnd()) self.pos += 1;
                        } else if (ch == '\'' and !in_dq) {
                            self.pos += 1;
                            while (!self.atEnd() and self.peek() != '\'') : (self.pos += 1) {}
                            if (!self.atEnd()) self.pos += 1;
                        } else if (ch == '"') {
                            self.pos += 1;
                            while (!self.atEnd() and self.peek() != '"') {
                                if (self.peek() == '\\' and self.pos + 1 < self.src.len) self.pos += 2 else self.pos += 1;
                            }
                            if (!self.atEnd()) self.pos += 1;
                        } else if (ch == '$' and self.peekAt(1) == '{') {
                            lb += 1;
                            self.pos += 2;
                        } else if (ch == '(') {
                            lp += 1;
                            self.pos += 1;
                        } else if (ch == ')' and lp > 0) {
                            lp -= 1;
                            self.pos += 1;
                        } else if (ch == '}' and lb > 0) {
                            lb -= 1;
                            self.pos += 1;
                        } else if (ch == '}' and lp == 0 and lb == 0) break else self.pos += 1;
                    }
                    if (self.atEnd()) return self.failLex("unterminated ${...}", start, true);
                    length = self.src[len_start..self.pos];
                    self.pos += 1;
                }
                return .{ .param = .{ .name = name, .subscript = subscript, .op = .{ .slice = .{ .offset = offset, .length = length } } } };
            }
        } else if (c == '-') {
            op_kind = 2;
            self.pos += 1;
        } else if (c == '=') {
            op_kind = 10;
            self.pos += 1;
        } else if (c == '+') {
            op_kind = 11;
            self.pos += 1;
        } else if (c == '?') {
            op_kind = 12;
            self.pos += 1;
        } else if (c == '#') {
            if (self.peekAt(1) == '#') {
                op_kind = 7;
                self.pos += 2;
            } else {
                op_kind = 6;
                self.pos += 1;
            }
        } else if (c == '%') {
            if (self.peekAt(1) == '%') {
                op_kind = 9;
                self.pos += 2;
            } else {
                op_kind = 8;
                self.pos += 1;
            }
        } else {
            return self.skipBalancedBracedParam(start);
        }

        const word = try self.readWordUntilBrace(in_dq);
        const op: ast.ParamOp = switch (op_kind) {
            1 => .{ .default = word },
            2 => .{ .default_unset = word },
            3 => .{ .assign = word },
            4 => .{ .alt = word },
            5 => .{ .err = word },
            6 => .{ .trim_prefix_short = word },
            7 => .{ .trim_prefix_long = word },
            8 => .{ .trim_suffix_short = word },
            10 => .{ .assign_unset = word },
            11 => .{ .alt_unset = word },
            12 => .{ .err_unset = word },
            else => .{ .trim_suffix_long = word },
        };
        return .{ .param = .{ .name = name, .subscript = subscript, .op = op } };
    }

    fn readAnsiCQuoted(self: *Lexer) LexErr!ast.WordPart {
        const open = self.pos;
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '\'') {
                self.pos += 1;
                return .{ .single_quoted = out.toOwnedSlice(self.alloc) catch "" };
            }
            if (c == '\\') {
                self.pos += 1;
                if (self.atEnd()) break;
                const esc = self.peek();
                self.pos += 1;
                switch (esc) {
                    'n' => out.append(self.alloc, '\n') catch {},
                    't' => out.append(self.alloc, '\t') catch {},
                    'r' => out.append(self.alloc, '\r') catch {},
                    '\\', '\'', '"' => out.append(self.alloc, esc) catch {},
                    'a' => out.append(self.alloc, 7) catch {},
                    'b' => out.append(self.alloc, 8) catch {},
                    'e', 'E' => out.append(self.alloc, 27) catch {},
                    'f' => out.append(self.alloc, 12) catch {},
                    'v' => out.append(self.alloc, 11) catch {},
                    'x' => {
                        var v: u8 = 0;
                        var count: usize = 0;
                        while (count < 2 and !self.atEnd()) {
                            if (hexVal(self.peek())) |d| {
                                v = v * 16 + d;
                                self.pos += 1;
                                count += 1;
                            } else break;
                        }
                        if (count > 0) out.append(self.alloc, v) catch {} else {
                            out.append(self.alloc, '\\') catch {};
                            out.append(self.alloc, 'x') catch {};
                        }
                    },
                    '0'...'7' => {
                        var v: u32 = esc - '0';
                        var count: usize = 1;
                        while (count < 3 and !self.atEnd() and self.peek() >= '0' and self.peek() <= '7') : (count += 1) {
                            v = v * 8 + (self.peek() - '0');
                            self.pos += 1;
                        }
                        out.append(self.alloc, @intCast(v & 255)) catch {};
                    },
                    else => {
                        out.append(self.alloc, '\\') catch {};
                        out.append(self.alloc, esc) catch {};
                    },
                }
                continue;
            }
            out.append(self.alloc, c) catch {};
            self.pos += 1;
        }
        return self.failLex("unterminated ANSI-C quote", open, true);
    }

    fn readNoforkComsub(self: *Lexer) LexErr![]const u8 {
        const start = self.pos;
        var depth: usize = 1;
        var in_sq = false;
        var in_dq = false;
        while (!self.atEnd()) {
            const c = self.peek();
            if (in_sq) {
                self.pos += 1;
                if (c == '\'') in_sq = false;
                continue;
            }
            if (c == '\\') {
                self.pos += 1;
                if (!self.atEnd()) self.pos += 1;
                continue;
            }
            if (in_dq) {
                if (c == '"') in_dq = false;
                self.pos += 1;
                continue;
            }
            if (c == '\'') {
                in_sq = true;
                self.pos += 1;
            } else if (c == '"') {
                in_dq = true;
                self.pos += 1;
            } else if (c == '{') {
                depth += 1;
                self.pos += 1;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) {
                    const end = self.pos;
                    self.pos += 1;
                    return self.src[start..end];
                }
                self.pos += 1;
            } else self.pos += 1;
        }
        return self.failLex("unterminated ${ ... }", start, true);
    }

    fn readDollarCtx(self: *Lexer, in_dq: bool) LexErr!ast.WordPart {
        self.pos += 1;
        if (self.atEnd()) return .{ .literal = "$" };
        const c = self.peek();
        if (c == '\'') return self.readAnsiCQuoted();
        if (c == '(') {
            if (self.peekAt(1) == '(') {
                const save_pos = self.pos;
                const save_line = self.line;
                self.pos += 2;
                if (self.tryReadArithSubst()) |expr| {
                    return .{ .arith_subst = expr };
                }
                self.pos = save_pos + 1;
                self.line = save_line;
                return .{ .cmd_subst = try self.readCmdSubst() };
            }
            self.pos += 1;
            return .{ .cmd_subst = try self.readCmdSubst() };
        }
        if (c == '{') {
            const nx = self.peekAt(1);
            if (nx == ' ' or nx == '\t' or nx == '\n') {
                self.pos += 2;
                return .{ .cmd_subst = try self.readNoforkComsub() };
            }
            self.pos += 1;
            return self.readBracedParam(in_dq);
        }
        if (isNameStart(c)) {
            const start = self.pos;
            while (!self.atEnd() and isNameCont(self.peek())) : (self.pos += 1) {}
            return .{ .param = .{ .name = self.src[start..self.pos] } };
        }
        if (isSpecialParam(c)) {
            const start = self.pos;
            self.pos += 1;
            return .{ .param = .{ .name = self.src[start..self.pos] } };
        }
        return .{ .literal = "$" };
    }

    fn readSingleQuoted(self: *Lexer) LexErr!ast.WordPart {
        const open = self.pos;
        self.pos += 1;
        const start = self.pos;
        while (!self.atEnd()) {
            if (self.peek() == '\'') {
                const s = self.src[start..self.pos];
                self.pos += 1;
                return .{ .single_quoted = s };
            }
            if (self.peek() == '\n') self.line += 1;
            self.pos += 1;
        }
        return self.failLex("unterminated single quote", open, true);
    }

    fn readDoubleQuoted(self: *Lexer) LexErr!ast.WordPart {
        const open = self.pos;
        self.pos += 1;
        var inner: std.ArrayList(ast.WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '"') {
                self.pos += 1;
                pushLit(self.alloc, &inner, &lit);
                return .{ .double_quoted = inner.toOwnedSlice(self.alloc) catch &.{} };
            } else if (c == '\\') {
                const next = self.peekAt(1);
                if (next == '$' or next == '`' or next == '"' or next == '\\') {
                    lit.append(self.alloc, next) catch {};
                    self.pos += 2;
                } else if (next == '\n') {
                    self.pos += 2;
                    self.line += 1;
                } else {
                    lit.append(self.alloc, '\\') catch {};
                    self.pos += 1;
                }
            } else if (c == '$') {
                pushLit(self.alloc, &inner, &lit);
                inner.append(self.alloc, try self.readDollarCtx(true)) catch {};
            } else if (c == '`') {
                pushLit(self.alloc, &inner, &lit);
                inner.append(self.alloc, try self.readBacktick()) catch {};
            } else {
                if (c == '\n') self.line += 1;
                lit.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }
        return self.failLex("unterminated double quote", open, true);
    }

    fn readBacktick(self: *Lexer) LexErr!ast.WordPart {
        const open = self.pos;
        self.pos += 1;
        var buf: std.ArrayList(u8) = .empty;
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '`') {
                self.pos += 1;
                return .{ .cmd_subst = buf.toOwnedSlice(self.alloc) catch "" };
            } else if (c == '\\') {
                const next = self.peekAt(1);
                if (next == '$' or next == '`' or next == '\\') {
                    buf.append(self.alloc, next) catch {};
                    self.pos += 2;
                } else if (next == '\n') {
                    self.pos += 2;
                    self.line += 1;
                } else {
                    buf.append(self.alloc, '\\') catch {};
                    self.pos += 1;
                }
            } else {
                if (c == '\n') self.line += 1;
                buf.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }
        return self.failLex("unterminated backtick command substitution", open, true);
    }

    fn readExtglobGroup(self: *Lexer, lit: *std.ArrayList(u8)) void {
        lit.append(self.alloc, self.peek()) catch {};
        self.pos += 1;
        lit.append(self.alloc, '(') catch {};
        self.pos += 1;
        var depth: usize = 1;
        while (!self.atEnd() and depth > 0) {
            const c = self.peek();
            if (c == '\\' and self.pos + 1 < self.src.len) {
                lit.append(self.alloc, c) catch {};
                lit.append(self.alloc, self.peekAt(1)) catch {};
                self.pos += 2;
                continue;
            }
            if (c == '\n') self.line += 1;
            if (c == '(') depth += 1 else if (c == ')') depth -= 1;
            lit.append(self.alloc, c) catch {};
            self.pos += 1;
        }
    }

    fn readWord(self: *Lexer) LexErr!Token {
        const word_start = self.pos;
        var parts: std.ArrayList(ast.WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        var all_digits = true;
        var has_quote_or_esc = false;

        while (!self.atEnd()) {
            const c = self.peek();
            if ((c == '<' or c == '>') and self.peekAt(1) == '(') {
                all_digits = false;
                pushLit(self.alloc, &parts, &lit);
                const is_out = c == '>';
                self.pos += 2;
                const body = try self.readCmdSubst();
                parts.append(self.alloc, .{ .proc_subst = .{ .is_out = is_out, .body = body } }) catch {};
                continue;
            }
            if (isExtglobLead(c) and self.peekAt(1) == '(') {
                all_digits = false;
                self.readExtglobGroup(&lit);
                continue;
            }
            if (isMeta(c)) break;
            if (c == '\'') {
                all_digits = false;
                has_quote_or_esc = true;
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readSingleQuoted()) catch {};
            } else if (c == '"') {
                all_digits = false;
                has_quote_or_esc = true;
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDoubleQuoted()) catch {};
            } else if (c == '\\') {
                all_digits = false;
                has_quote_or_esc = true;
                if (self.peekAt(1) == '\n') {
                    self.pos += 2;
                    self.line += 1;
                } else {
                    self.pos += 1;
                    if (!self.atEnd()) {
                        pushLit(self.alloc, &parts, &lit);
                        const escaped = self.src[self.pos .. self.pos + 1];
                        self.pos += 1;
                        parts.append(self.alloc, .{ .single_quoted = escaped }) catch {};
                    }
                }
            } else if (c == '$') {
                all_digits = false;
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDollarCtx(false)) catch {};
            } else if (c == '`') {
                all_digits = false;
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readBacktick()) catch {};
            } else {
                if (!isDigit(c)) all_digits = false;
                lit.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }

        if (all_digits and !has_quote_or_esc and parts.items.len == 0 and lit.items.len > 0) {
            const next = self.peek();
            if (next == '<' or next == '>') {
                const num_str = self.src[word_start..self.pos];
                if (std.fmt.parseInt(i32, num_str, 10)) |parsed| {
                    if (parsed >= 0 and parsed <= 1024) return .{ .io_number = parsed };
                } else |_| {}
            }
        }

        if (!has_quote_or_esc and parts.items.len == 0 and lit.items.len >= 3) {
            const next = self.peek();
            if (next == '<' or next == '>') {
                const raw = self.src[word_start..self.pos];
                if (raw[0] == '{' and raw[raw.len - 1] == '}') {
                    const vn = raw[1 .. raw.len - 1];
                    if (vn.len > 0 and isNameStart(vn[0])) {
                        var ok = true;
                        for (vn[1..]) |b| if (!isNameCont(b)) {
                            ok = false;
                            break;
                        };
                        if (ok) return .{ .fd_var = vn };
                    }
                }
            }
        }

        pushLit(self.alloc, &parts, &lit);
        return .{ .word = .{ .parts = parts.toOwnedSlice(self.alloc) catch &.{} } };
    }

    pub fn nextToken(self: *Lexer) LexErr!Token {
        self.skipBlanksAndComments();
        if (self.atEnd()) return .eof;
        const c = self.peek();
        if (c == '\n') {
            self.pos += 1;
            self.line += 1;
            return .newline;
        }
        if (c == '|') {
            if (self.peekAt(1) == '|') {
                self.pos += 2;
                return .or_if;
            }
            if (self.peekAt(1) == '&') {
                self.pos += 2;
                return .pipe_amp;
            }
            self.pos += 1;
            return .pipe;
        }
        if (c == '&') {
            const next = self.peekAt(1);
            if (next == '&') {
                self.pos += 2;
                return .and_if;
            }
            if (next == '>') {
                if (self.peekAt(2) == '>') {
                    self.pos += 3;
                    return .and_dgreat;
                }
                self.pos += 2;
                return .and_great;
            }
            self.pos += 1;
            return .amp;
        }
        if (c == ';') {
            if (self.peekAt(1) == ';') {
                if (self.peekAt(2) == '&') {
                    self.pos += 3;
                    return .dsemi_amp;
                }
                self.pos += 2;
                return .dsemi;
            }
            if (self.peekAt(1) == '&') {
                self.pos += 2;
                return .semi_amp;
            }
            self.pos += 1;
            return .semi;
        }
        if (c == '(') {
            if (self.peekAt(1) == '(') {
                const save_pos = self.pos;
                const save_line = self.line;
                self.pos += 2;
                if (self.tryReadArithSubst()) |expr| return .{ .arith_cmd = expr };
                self.pos = save_pos + 1;
                self.line = save_line;
                return .lparen;
            }
            self.pos += 1;
            return .lparen;
        }
        if (c == ')') {
            self.pos += 1;
            return .rparen;
        }
        if (c == '>') {
            const next = self.peekAt(1);
            if (next == '(') return self.readWord();
            if (next == '>') {
                self.pos += 2;
                return .dgreat;
            }
            if (next == '&') {
                self.pos += 2;
                return .great_and;
            }
            if (next == '|') {
                self.pos += 2;
                return .great_pipe;
            }
            self.pos += 1;
            return .great;
        }
        if (c == '<') {
            const next = self.peekAt(1);
            if (next == '(') return self.readWord();
            if (next == '<') {
                if (self.peekAt(2) == '<') {
                    self.pos += 3;
                    return .tless;
                }
                if (self.peekAt(2) == '-') {
                    self.pos += 3;
                    return .dless_dash;
                }
                self.pos += 2;
                return .dless;
            }
            if (next == '>') {
                self.pos += 2;
                return .less_great;
            }
            if (next == '&') {
                self.pos += 2;
                return .less_and;
            }
            self.pos += 1;
            return .less;
        }
        return self.readWord();
    }

    fn readHeredocBody(self: *Lexer, delim: []const u8, strip_tabs: bool, expand: bool) struct { body: []u8, found: bool } {
        var out: std.ArrayList(u8) = .empty;
        var found = false;
        var prev_cont = false;
        while (!self.atEnd()) {
            const line_start = self.pos;
            while (!self.atEnd() and self.peek() != '\n') : (self.pos += 1) {}
            const line_end = self.pos;
            const had_nl = !self.atEnd() and self.peek() == '\n';
            if (had_nl) {
                self.pos += 1;
                self.line += 1;
            }
            var content_start = line_start;
            if (strip_tabs) {
                while (content_start < line_end and self.src[content_start] == '\t') : (content_start += 1) {}
            }
            const line_view = self.src[content_start..line_end];
            if (!prev_cont and std.mem.eql(u8, line_view, delim)) {
                found = true;
                break;
            }
            prev_cont = expand and had_nl and endsWithOddBackslashes(line_view);
            out.appendSlice(self.alloc, line_view) catch {};
            if (had_nl) out.append(self.alloc, '\n') catch {};
        }
        return .{ .body = out.toOwnedSlice(self.alloc) catch &.{}, .found = found };
    }

    fn readRegexWord(self: *Lexer) LexErr!Token {
        self.skipBlanksAndComments();
        if (self.atEnd()) return .eof;
        var parts: std.ArrayList(ast.WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        var paren_depth: usize = 0;
        while (!self.atEnd()) {
            const c = self.peek();
            if (paren_depth == 0) {
                if (isBlank(c) or c == '\n' or c == ';') break;
                if ((c == '&' and self.peekAt(1) == '&') or (c == '|' and self.peekAt(1) == '|')) break;
                if (c == ')') break;
            }
            if (c == '\'') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readSingleQuoted()) catch {};
            } else if (c == '"') {
                pushLit(self.alloc, &parts, &lit);
                parts.append(self.alloc, try self.readDoubleQuoted()) catch {};
            } else if (c == '\\') {
                self.pos += 1;
                if (!self.atEnd()) {
                    lit.append(self.alloc, '\\') catch {};
                    lit.append(self.alloc, self.peek()) catch {};
                    self.pos += 1;
                }
            } else if (c == '$') {
                const next = self.peekAt(1);
                if (next == '(' or next == '{' or isNameStart(next) or isSpecialParam(next) or next == '\'') {
                    pushLit(self.alloc, &parts, &lit);
                    parts.append(self.alloc, try self.readDollarCtx(false)) catch {};
                } else {
                    lit.append(self.alloc, '$') catch {};
                    self.pos += 1;
                }
            } else {
                if (c == '(') paren_depth += 1 else if (c == ')' and paren_depth > 0) paren_depth -= 1;
                lit.append(self.alloc, c) catch {};
                self.pos += 1;
            }
        }
        pushLit(self.alloc, &parts, &lit);
        return .{ .word = .{ .parts = parts.toOwnedSlice(self.alloc) catch &.{} } };
    }
};

fn wordDelimiterText(alloc: std.mem.Allocator, w: ast.Word) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w.parts) |p| {
        switch (p) {
            .literal, .single_quoted => |s| out.appendSlice(alloc, s) catch {},
            .double_quoted => |inner| {
                for (inner) |ip| switch (ip) {
                    .literal, .single_quoted => |s| out.appendSlice(alloc, s) catch {},
                    else => {},
                };
            },
            else => {},
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn endsWithOddBackslashes(s: []const u8) bool {
    var cnt: usize = 0;
    var i = s.len;
    while (i > 0 and s[i - 1] == '\\') : (i -= 1) cnt += 1;
    return (cnt & 1) == 1;
}

pub fn parseHeredocParts(alloc: std.mem.Allocator, body: []const u8) LexErr![]ast.WordPart {
    var l = Lexer{ .alloc = alloc, .src = body };
    var parts: std.ArrayList(ast.WordPart) = .empty;
    var lit: std.ArrayList(u8) = .empty;
    while (!l.atEnd()) {
        const c = l.peek();
        if (c == '\\') {
            const next = l.peekAt(1);
            if (next == '$' or next == '`' or next == '\\') {
                lit.append(alloc, next) catch {};
                l.pos += 2;
            } else if (next == '\n') {
                l.pos += 2;
            } else {
                lit.append(alloc, '\\') catch {};
                l.pos += 1;
            }
        } else if (c == '$') {
            pushLit(alloc, &parts, &lit);
            parts.append(alloc, try l.readDollarCtx(false)) catch {};
        } else if (c == '`') {
            pushLit(alloc, &parts, &lit);
            parts.append(alloc, try l.readBacktick()) catch {};
        } else {
            lit.append(alloc, c) catch {};
            l.pos += 1;
        }
    }
    pushLit(alloc, &parts, &lit);
    return parts.toOwnedSlice(alloc) catch &.{};
}

pub const LexResult = struct {
    tokens: []Token,
    lines: []u64,
};

pub fn tokenizeFromLine(
    alloc: std.mem.Allocator,
    src: []const u8,
    start_line: u64,
    require_heredoc_delim: bool,
    err_info: ?*LexErrorInfo,
) LexErr!LexResult {
    var lex = Lexer{ .alloc = alloc, .src = src, .line = start_line, .err_info = err_info };
    var toks: std.ArrayList(Token) = .empty;
    var lines: std.ArrayList(u64) = .empty;
    var pending: std.ArrayList(PendingHereDoc) = .empty;
    var in_cond = false;
    var expect_regex = false;

    while (true) {
        lex.skipBlanksAndComments();
        const tok_line = lex.line;
        const t = if (expect_regex) blk: {
            expect_regex = false;
            break :blk try lex.readRegexWord();
        } else try lex.nextToken();

        switch (t) {
            .word => |w| {
                if (w.asPlainLiteral(alloc)) |lit| {
                    if (std.mem.eql(u8, lit, "[[")) in_cond = true else if (std.mem.eql(u8, lit, "]]")) in_cond = false else if (in_cond and std.mem.eql(u8, lit, "=~")) expect_regex = true;
                }
            },
            .dless, .dless_dash => {
                const strip_tabs = t == .dless_dash;
                const delim_tok = try lex.nextToken();
                const delim_word = switch (delim_tok) {
                    .word => |w| w,
                    else => return lex.failLex("expected here-document delimiter", lex.pos, false),
                };
                const expand = !delim_word.isQuoted();
                const delim = wordDelimiterText(alloc, delim_word);
                const idx = toks.items.len;
                toks.append(alloc, .{ .heredoc = .{ .body = "", .expand = expand } }) catch {};
                lines.append(alloc, tok_line) catch {};
                pending.append(alloc, .{ .token_idx = idx, .delim = delim, .strip_tabs = strip_tabs, .expand = expand }) catch {};
                continue;
            },
            else => {},
        }

        const is_nl = t == .newline;
        const done = t == .eof;
        toks.append(alloc, t) catch {};
        lines.append(alloc, tok_line) catch {};
        if ((is_nl or done) and pending.items.len > 0) {
            for (pending.items) |h| {
                const res = lex.readHeredocBody(h.delim, h.strip_tabs, h.expand);
                if (require_heredoc_delim and !res.found) {
                    return lex.failLex("unterminated here-document", lex.pos, true);
                }
                toks.items[h.token_idx] = .{ .heredoc = .{ .body = res.body, .expand = h.expand } };
            }
            pending.clearRetainingCapacity();
        }
        if (done) break;
    }

    return .{
        .tokens = toks.toOwnedSlice(alloc) catch &.{},
        .lines = lines.toOwnedSlice(alloc) catch &.{},
    };
}

test "lexer basics and io number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const res = try tokenizeFromLine(arena.allocator(), "echo 'hi' \"a $x\" 2>&1 | cat", 1, false, null);
    try std.testing.expectEqual(@as(usize, 9), res.tokens.len);
    try std.testing.expectEqual(@as(i32, 2), res.tokens[3].io_number);
}
