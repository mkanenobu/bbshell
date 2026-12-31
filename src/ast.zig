const std = @import("std");

pub const ParamOp = union(enum) {
    plain,
    length,
    keys,
    indirect,
    default: Word,
    default_unset: Word,
    assign: Word,
    assign_unset: Word,
    alt: Word,
    alt_unset: Word,
    err: Word,
    err_unset: Word,
    prefix_names,
    trim_prefix_short: Word,
    trim_prefix_long: Word,
    trim_suffix_short: Word,
    trim_suffix_long: Word,
    slice: struct { offset: []const u8, length: ?[]const u8 },
    replace: struct { pat: Word, rep: Word, all: bool },
    case_mod: struct { upper: bool, all: bool, pat: ?Word = null },
    transform: u8, // Q, U, L, u, a, A, P
    bad_subst: []const u8,
};

pub const WordPart = union(enum) {
    literal: []const u8,
    single_quoted: []const u8,
    double_quoted: []const WordPart,
    param: struct {
        name: []const u8,
        subscript: ?[]const u8 = null,
        op: ParamOp = .plain,
    },
    cmd_subst: []const u8,
    arith_subst: []const u8,
    proc_subst: struct { is_out: bool, body: []const u8 },
};

pub const Word = struct {
    parts: []const WordPart = &.{},

    pub fn literal(alloc: std.mem.Allocator, s: []const u8) Word {
        const p = alloc.alloc(WordPart, 1) catch return .{};
        p[0] = .{ .literal = s };
        return .{ .parts = p };
    }

    pub fn asPlainLiteral(self: Word, alloc: std.mem.Allocator) ?[]const u8 {
        if (self.parts.len == 0) return null;
        if (self.parts.len == 1) {
            return switch (self.parts[0]) {
                .literal => |s| s,
                else => null,
            };
        }
        var total: usize = 0;
        for (self.parts) |p| {
            switch (p) {
                .literal => |s| total += s.len,
                else => return null,
            }
        }
        const buf = alloc.alloc(u8, total) catch return null;
        var pos: usize = 0;
        for (self.parts) |p| {
            const s = p.literal;
            @memcpy(buf[pos .. pos + s.len], s);
            pos += s.len;
        }
        return buf;
    }

    pub fn asSinglePlainLiteral(self: Word) ?[]const u8 {
        if (self.parts.len == 1) {
            return switch (self.parts[0]) {
                .literal => |s| s,
                else => null,
            };
        }
        return null;
    }

    pub fn isQuoted(self: Word) bool {
        for (self.parts) |p| {
            switch (p) {
                .single_quoted, .double_quoted => return true,
                else => {},
            }
        }
        return false;
    }
};

pub const RedirKind = enum {
    read,
    write,
    clobber,
    append,
    read_write,
    dup_out,
    dup_in,
    heredoc,
    herestring,
    write_both,
    append_both,
};

pub const Redir = struct {
    fd: ?i32 = null,
    fd_var: ?[]const u8 = null,
    kind: RedirKind,
    target: Word = .{},
    heredoc_body: []const u8 = "",
    heredoc_expand: bool = false,
};

pub const Assign = struct {
    name: []const u8,
    subscript: ?Word = null,
    append: bool = false,
    value: Word = .{},
    array_items: ?[]const Word = null,
    bad_syntax: bool = false,
};

pub const ListOp = enum { seq, and_op, or_op };

pub const ListItem = struct {
    op: ListOp,
    cmd: *const Cmd,
};

pub const IfBranch = struct {
    cond: *const Cmd,
    body: *const Cmd,
};

pub const CaseTerm = enum {
    brk,           // ;;
    fallthrough,   // ;&
    continue_test, // ;;&
};

pub const CaseArm = struct {
    patterns: []const Word,
    body: *const Cmd,
    term: CaseTerm = .brk,
};

pub const CondExpr = union(enum) {
    not_expr: *const CondExpr,
    and_expr: struct { a: *const CondExpr, b: *const CondExpr },
    or_expr: struct { a: *const CondExpr, b: *const CondExpr },
    unary: struct { op: []const u8, arg: Word },
    binary: struct { lhs: Word, op: []const u8, rhs: Word },
    non_empty: Word,
};

pub const Cmd = union(enum) {
    empty,
    simple: struct {
        assigns: []const Assign,
        words: []const Word,
        decl_assigns: []const Assign,
        redirs: []const Redir,
        line: u64 = 1,
    },
    pipeline: struct {
        negated: bool,
        cmds: []const *const Cmd,
        merge_stderr: []const bool,
    },
    list: struct {
        first: *const Cmd,
        rest: []const ListItem,
    },
    background: *const Cmd,
    time_cmd: struct {
        posix: bool,
        cmd: *const Cmd,
    },
    subshell: struct { body: *const Cmd, redirs: []const Redir },
    group: struct { body: *const Cmd, redirs: []const Redir },
    if_cmd: struct { branches: []const IfBranch, else_body: ?*const Cmd, redirs: []const Redir },
    while_cmd: struct { until: bool, cond: *const Cmd, body: *const Cmd, redirs: []const Redir },
    for_cmd: struct { var_name: []const u8, words: ?[]const Word, body: *const Cmd, redirs: []const Redir },
    select_cmd: struct { var_name: []const u8, words: ?[]const Word, body: *const Cmd, redirs: []const Redir },
    for_arith: struct { init: []const u8, cond: []const u8, step: []const u8, body: *const Cmd, redirs: []const Redir },
    arith_cmd: struct { expr: []const u8, redirs: []const Redir, line: u64 = 1 },
    cond_cmd: struct { expr: *const CondExpr, redirs: []const Redir, line: u64 = 1 },
    case_cmd: struct { word: Word, arms: []const CaseArm, redirs: []const Redir },
    func_def: struct { name: []const u8, body: *const Cmd },
    coproc_cmd: struct { name: []const u8, body: *const Cmd },
};
