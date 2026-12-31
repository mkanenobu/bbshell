const std = @import("std");
const ast = @import("ast.zig");
const sys = @import("sys.zig");
const state_mod = @import("state.zig");
const arith = @import("arith.zig");
const pattern = @import("pattern.zig");
const regex = @import("regex.zig");
const brace = @import("brace.zig");
const alias = @import("alias.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const builtins = @import("builtins.zig");

const ShellState = state_mod.ShellState;

pub const CompRequest = struct {
    func_name: []const u8,
    cmd_name: []const u8,
    cur_word: []const u8,
    prev_word: []const u8,
    words: []const []const u8,
    cword: usize,
    line: []const u8,
    point: usize,
};

// Re-exports for main.zig / readline.zig / comp_plugins.zig
pub fn sourceFile(path: []const u8, st: *ShellState) i32 {
    return builtins.sourceFile(path, st);
}

pub fn runCompFunc(alloc: std.mem.Allocator, req: CompRequest, st: *ShellState) [][]u8 {
    return builtins.runCompFunc(alloc, req, st);
}

pub fn runExitTrap(st: *ShellState) void {
    builtins.runExitTrap(st);
}

pub fn reapJobs(st: *ShellState, notify: bool) void {
    builtins.reapJobs(st, notify);
}

pub fn loadInputrcFile(path: []const u8, st: *ShellState) bool {
    return builtins.loadInputrcFile(path, st);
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

pub fn isShellKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "if",    "then",     "else", "elif",   "fi", "do", "done", "case", "esac",
        "while", "until",    "for",  "select", "in", "{",  "}",    "!",    "[[",
        "]]",    "function", "time", "coproc",
    };
    for (kws) |k| if (std.mem.eql(u8, name, k)) return true;
    return false;
}

// =========================================================================
// Redirections
// =========================================================================

const SavedFd = struct {
    target_fd: i32,
    backup_fd: i32,
};

const RedirGuard = struct {
    saved: std.ArrayList(SavedFd) = .empty,

    fn saveFd(self: *RedirGuard, alloc: std.mem.Allocator, fd: i32) void {
        for (self.saved.items) |s| {
            if (s.target_fd == fd) return;
        }
        const duped = sys.bbshell_dup(fd);
        self.saved.append(alloc, .{ .target_fd = fd, .backup_fd = duped }) catch {};
    }

    fn restore(self: *RedirGuard) void {
        var i = self.saved.items.len;
        while (i > 0) {
            i -= 1;
            const s = self.saved.items[i];
            if (s.backup_fd >= 0) {
                _ = sys.bbshell_dup2(s.backup_fd, s.target_fd);
                _ = sys.bbshell_close(s.backup_fd);
            } else {
                _ = sys.bbshell_close(s.target_fd);
            }
        }
        self.saved.clearRetainingCapacity();
    }
};

fn defaultRedirFd(kind: ast.RedirKind) i32 {
    return switch (kind) {
        .read, .read_write, .dup_in, .heredoc, .herestring => 0,
        .write, .clobber, .append, .dup_out, .write_both, .append_both => 1,
    };
}

fn bindRedirFd(opened: i32, r: ast.Redir, fd: i32, st: *ShellState) bool {
    if (r.fd_var) |vname| {
        const alloc_fd = sys.bbshell_dup_ge(opened, 10);
        _ = sys.bbshell_close(opened);
        if (alloc_fd < 0) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(vname);
            sys.writeStderr(": cannot allocate file descriptor\n");
            return false;
        }
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{alloc_fd}) catch return false;
        if (!st.setVarChecked(vname, s)) {
            _ = sys.bbshell_close(alloc_fd);
            return false;
        }
        return true;
    }
    if (opened != fd) {
        _ = sys.bbshell_dup2(opened, fd);
        _ = sys.bbshell_close(opened);
    }
    return true;
}

fn applyRedirs(tmp: std.mem.Allocator, redirs: []const ast.Redir, st: *ShellState, guard: *RedirGuard, do_save: bool) bool {
    for (redirs) |r| {
        const fd = r.fd orelse defaultRedirFd(r.kind);
        const target = expandWordSingle(tmp, r.target, st);
        if (do_save and r.fd_var == null) {
            guard.saveFd(tmp, fd);
        }
        switch (r.kind) {
            .read => {
                const opened = sys.openRedir(target, 0);
                if (opened < 0) return false;
                if (!bindRedirFd(opened, r, fd, st)) return false;
            },
            .write => {
                const mode: i32 = if (st.noclobber) 4 else 1;
                const opened = sys.openRedir(target, mode);
                if (opened < 0) return false;
                if (!bindRedirFd(opened, r, fd, st)) return false;
            },
            .clobber => {
                const opened = sys.openRedir(target, 1);
                if (opened < 0) return false;
                if (!bindRedirFd(opened, r, fd, st)) return false;
            },
            .append => {
                const opened = sys.openRedir(target, 2);
                if (opened < 0) return false;
                if (!bindRedirFd(opened, r, fd, st)) return false;
            },
            .read_write => {
                const opened = sys.openRedir(target, 3);
                if (opened < 0) return false;
                if (!bindRedirFd(opened, r, fd, st)) return false;
            },
            .dup_out, .dup_in => {
                if (std.mem.eql(u8, target, "-")) {
                    if (r.fd_var) |vname| {
                        const cur_v = st.getVarAlloc(tmp, vname) orelse "";
                        const cur_fd = std.fmt.parseInt(i32, std.mem.trim(u8, cur_v, " \t\n\r"), 10) catch -1;
                        if (cur_fd >= 0) _ = sys.bbshell_close(cur_fd);
                    } else {
                        _ = sys.bbshell_close(fd);
                    }
                } else {
                    const close_src = target.len > 1 and target[target.len - 1] == '-';
                    const fd_str = if (close_src) target[0 .. target.len - 1] else target;
                    const src_fd = std.fmt.parseInt(i32, fd_str, 10) catch {
                        sys.writeStderr("bbshell: ");
                        sys.writeStderr(target);
                        sys.writeStderr(": ambiguous redirect\n");
                        return false;
                    };
                    if (r.fd_var) |vname| {
                        const alloc_fd = sys.bbshell_dup_ge(src_fd, 10);
                        if (alloc_fd < 0) {
                            sys.writeStderr("bbshell: Bad file descriptor\n");
                            return false;
                        }
                        var buf: [32]u8 = undefined;
                        const s = std.fmt.bufPrint(&buf, "{d}", .{alloc_fd}) catch return false;
                        if (!st.setVarChecked(vname, s)) {
                            _ = sys.bbshell_close(alloc_fd);
                            return false;
                        }
                        if (close_src and src_fd != alloc_fd) _ = sys.bbshell_close(src_fd);
                    } else if (sys.bbshell_dup2(src_fd, fd) < 0) {
                        sys.writeStderr("bbshell: Bad file descriptor\n");
                        return false;
                    } else if (close_src and src_fd != fd) {
                        _ = sys.bbshell_close(src_fd);
                    }
                }
            },
            .heredoc => {
                const payload = if (r.heredoc_expand) expandHeredoc(tmp, r.heredoc_body, st) else r.heredoc_body;
                const rd = sys.openHeredocFd(payload);
                if (rd < 0) return false;
                if (!bindRedirFd(rd, r, fd, st)) return false;
            },
            .herestring => {
                const payload = std.fmt.allocPrint(tmp, "{s}\n", .{target}) catch return false;
                const rd = sys.openHeredocFd(payload);
                if (rd < 0) return false;
                if (!bindRedirFd(rd, r, fd, st)) return false;
            },
            .write_both => {
                if (do_save) guard.saveFd(tmp, 2);
                const mode: i32 = if (st.noclobber) 4 else 1;
                const opened = sys.openRedir(target, mode);
                if (opened < 0) return false;
                _ = sys.bbshell_dup2(opened, 1);
                _ = sys.bbshell_dup2(opened, 2);
                if (opened != 1 and opened != 2) _ = sys.bbshell_close(opened);
            },
            .append_both => {
                if (do_save) guard.saveFd(tmp, 2);
                const opened = sys.openRedir(target, 2);
                if (opened < 0) return false;
                _ = sys.bbshell_dup2(opened, 1);
                _ = sys.bbshell_dup2(opened, 2);
                if (opened != 1 and opened != 2) _ = sys.bbshell_close(opened);
            },
        }
    }
    return true;
}

// =========================================================================
// Command Substitution & Heredoc & Arithmetic Expansion
// =========================================================================

fn isPureParamName(name: []const u8) bool {
    return !std.mem.eql(u8, name, "RANDOM") and
        !std.mem.eql(u8, name, "BASHPID") and
        !std.mem.eql(u8, name, "BASH_SUBSHELL");
}

fn arithExprIsSubshellPure(expr: []const u8) bool {
    var i: usize = 0;
    while (i < expr.len) : (i += 1) {
        const ch = expr[i];
        if (ch == '=') {
            const prev: u8 = if (i > 0) expr[i - 1] else 0;
            const next: u8 = if (i + 1 < expr.len) expr[i + 1] else 0;
            // Allow ==, !=, <=, >= ; reject assignment =, +=, etc.
            if (next != '=' and prev != '=' and prev != '!' and prev != '<' and prev != '>') return false;
        }
        if (ch == '`') return false;
        if (ch == '$' and i + 1 < expr.len and (expr[i + 1] == '(' or expr[i + 1] == '{')) return false;
        if (ch == '/' or ch == '%') return false;
        if ((ch == '+' or ch == '-') and i + 1 < expr.len and expr[i + 1] == ch) return false;
    }
    if (std.mem.indexOf(u8, expr, "RANDOM") != null or
        std.mem.indexOf(u8, expr, "BASHPID") != null or
        std.mem.indexOf(u8, expr, "BASH_SUBSHELL") != null) return false;
    return true;
}

fn wordPartIsSubshellPure(p: ast.WordPart) bool {
    return switch (p) {
        .literal, .single_quoted => true,
        .double_quoted => |parts| blk: {
            for (parts) |ip| {
                if (!wordPartIsSubshellPure(ip)) break :blk false;
            }
            break :blk true;
        },
        .param => |pr| blk: {
            if (!isPureParamName(pr.name)) break :blk false;
            if (pr.subscript) |sub| {
                if (!arithExprIsSubshellPure(sub)) break :blk false;
            }
            break :blk switch (pr.op) {
                .plain, .length, .keys, .indirect, .prefix_names => true,
                .transform => |t| t != 'P',
                .default, .default_unset, .alt, .alt_unset, .trim_prefix_short, .trim_prefix_long, .trim_suffix_short, .trim_suffix_long => |w| wordIsSubshellPure(w),
                .replace => |r| wordIsSubshellPure(r.pat) and wordIsSubshellPure(r.rep),
                .case_mod => |cm| if (cm.pat) |pw| wordIsSubshellPure(pw) else true,
                .slice => |sl| arithExprIsSubshellPure(sl.offset) and (if (sl.length) |l| arithExprIsSubshellPure(l) else true),
                .assign, .assign_unset, .err, .err_unset, .bad_subst => false,
            };
        },
        .arith_subst => |expr| arithExprIsSubshellPure(expr),
        .cmd_subst, .proc_subst => false,
    };
}

fn wordIsSubshellPure(w: ast.Word) bool {
    for (w.parts) |p| {
        if (!wordPartIsSubshellPure(p)) return false;
    }
    return true;
}

const ClassifiedCmdSubst = struct {
    kind: state_mod.CmdSubstCachedKind,
    cmd_name: []const u8 = &.{},
};

fn classifyNoForkCmd(pcmd: *const ast.Cmd) ClassifiedCmdSubst {
    const sc = switch (pcmd.*) {
        .simple => |s| s,
        else => return .{ .kind = .unsupported },
    };
    if (sc.assigns.len != 0 or sc.decl_assigns.len != 0) return .{ .kind = .unsupported };

    // Fast path 1: Bash shorthand `$(< file)` without fork
    if (sc.words.len == 0 and sc.redirs.len == 1 and
        sc.redirs[0].kind == .read and sc.redirs[0].fd == null and sc.redirs[0].fd_var == null and
        wordIsSubshellPure(sc.redirs[0].target))
    {
        return .{ .kind = .read_file };
    }

    // Fast path 2: pure side-effect-free single builtin (`echo`, `printf`, `pwd`, `true`, `false`, `:`)
    if (sc.redirs.len != 0 or sc.words.len == 0) return .{ .kind = .unsupported };
    const cmd_name = sc.words[0].asSinglePlainLiteral() orelse return .{ .kind = .unsupported };
    const is_pure_builtin = std.mem.eql(u8, cmd_name, "echo") or
        std.mem.eql(u8, cmd_name, "printf") or
        std.mem.eql(u8, cmd_name, "pwd") or
        std.mem.eql(u8, cmd_name, "true") or
        std.mem.eql(u8, cmd_name, "false") or
        std.mem.eql(u8, cmd_name, ":");
    if (!is_pure_builtin) return .{ .kind = .unsupported };

    for (sc.words[1..]) |w| {
        if (!wordIsSubshellPure(w)) return .{ .kind = .unsupported };
    }
    return .{ .kind = .pure_builtin, .cmd_name = cmd_name };
}

fn execNoForkCmdSubst(
    out_alloc: std.mem.Allocator,
    tmp: std.mem.Allocator,
    kind: state_mod.CmdSubstCachedKind,
    cmd_name: []const u8,
    pcmd: *const ast.Cmd,
    st: *ShellState,
) ?[]u8 {
    const sc = pcmd.simple;
    switch (kind) {
        .unsupported => return null,
        .read_file => {
            const wv = [_]ast.Word{sc.redirs[0].target};
            const exp = expandWords(tmp, &wv, st);
            st.cmd_subst_count += 1;
            if (exp.len != 1) {
                sys.writeStderr("bbshell: ambiguous redirect\n");
                st.last_status = 1;
                return out_alloc.dupe(u8, "") catch &.{};
            }
            const opened = sys.openRedir(exp[0], 0);
            if (opened < 0) {
                st.last_status = 1;
                return out_alloc.dupe(u8, "") catch &.{};
            }
            defer _ = sys.bbshell_close(opened);
            const raw = sys.readAllFd(out_alloc, opened);
            st.last_status = 0;
            var end = raw.len;
            while (end > 0 and raw[end - 1] == '\n') : (end -= 1) {}
            return raw[0..end];
        },
        .pure_builtin => {
            // Check function/alias overrides live so mid-session changes always take effect.
            if (st.funcs.contains(cmd_name)) return null;
            if (st.opt_expand_aliases and st.aliases.contains(cmd_name)) return null;

            const args = expandWords(tmp, sc.words, st);
            if (args.len == 0 or !std.mem.eql(u8, args[0], cmd_name)) return null;

            // `printf -v var ...` mutates a variable; fall back to fork to preserve subshell isolation
            if (std.mem.eql(u8, cmd_name, "printf") and args.len >= 2 and std.mem.eql(u8, args[1], "-v")) return null;

            var cap: std.ArrayList(u8) = .empty;
            const saved = sys.beginStdoutCapture(&cap, out_alloc);
            const code = builtins.runBuiltin(cmd_name, args, &.{}, st);
            sys.endStdoutCapture(saved);

            st.cmd_subst_count += 1;
            st.last_status = code;
            var end = cap.items.len;
            while (end > 0 and cap.items[end - 1] == '\n') : (end -= 1) {}
            return cap.items[0..end];
        },
    }
}

fn tryNoForkCmdSubst(out_alloc: std.mem.Allocator, body: []const u8, st: *ShellState) ?[]u8 {
    if (st.xtrace or st.nounset or st.opt_failglob) return null;
    if (st.traps.contains("DEBUG") or st.traps.contains("ERR")) return null;

    const trimmed = std.mem.trim(u8, body, " \t\n\r");
    if (trimmed.len == 0) {
        st.cmd_subst_count += 1;
        st.last_status = 0;
        return out_alloc.dupe(u8, "") catch &.{};
    }

    var sa: state_mod.StackArena(2048) = .{};
    sa.init(st.alloc);
    defer sa.deinit();
    const tmp = sa.allocator();

    if (trimmed.len <= state_mod.CMD_SUBST_MAX_KEY_LEN) {
        const h = std.hash.Wyhash.hash(0, trimmed);
        const slot_opt: ?*state_mod.CmdSubstCache.Slot = if (st.cmd_subst_cache.lookup(trimmed, h)) |hit|
            hit
        else blk: {
            const ws = st.cmd_subst_cache.allocSlot(st.alloc) orelse break :blk null;
            const aa = ws.arena.?.allocator();
            const key_copy = aa.dupe(u8, trimmed) catch {
                if (ws.arena) |*a| a.deinit();
                ws.* = .{};
                break :blk null;
            };
            ws.key = key_copy;
            ws.hash = h;
            ws.used = true;
            // `lineno=1` is safe because `ast.Cmd.simple` does not embed line numbers used by `expandWords`.
            if (parser.parseFromLine(aa, key_copy, 1, false, null, null)) |pcmd| {
                const cls = classifyNoForkCmd(pcmd);
                ws.kind = cls.kind;
                ws.cmd_name = cls.cmd_name;
                ws.pcmd = if (cls.kind == .unsupported) null else pcmd;
            } else |err| {
                if (err == error.OutOfMemory) {
                    if (ws.arena) |*a| a.deinit();
                    ws.* = .{};
                    break :blk null;
                }
                ws.kind = .unsupported;
                ws.pcmd = null;
            }
            break :blk ws;
        };
        if (slot_opt) |slot| {
            if (slot.kind == .unsupported) return null;
            slot.pin_count += 1;
            defer slot.pin_count -= 1;
            return execNoForkCmdSubst(out_alloc, tmp, slot.kind, slot.cmd_name, slot.pcmd.?, st);
        }
    }

    const pcmd = parser.parseFromLine(tmp, trimmed, st.lineno, false, null, null) catch return null;
    const cls = classifyNoForkCmd(pcmd);
    if (cls.kind == .unsupported) return null;
    return execNoForkCmdSubst(out_alloc, tmp, cls.kind, cls.cmd_name, pcmd, st);
}

fn captureCmdSubst(out_alloc: std.mem.Allocator, body: []const u8, st: *ShellState) []u8 {
    if (tryNoForkCmdSubst(out_alloc, body, st)) |fast| return fast;

    const fds = sys.pipe() orelse return out_alloc.dupe(u8, "") catch &.{};
    const pid = sys.bbshell_fork();
    if (pid < 0) {
        _ = sys.bbshell_close(fds[0]);
        _ = sys.bbshell_close(fds[1]);
        return out_alloc.dupe(u8, "") catch &.{};
    }
    if (pid == 0) {
        _ = sys.bbshell_close(fds[0]);
        _ = sys.bbshell_dup2(fds[1], 1);
        _ = sys.bbshell_close(fds[1]);
        sys.bbshell_reset_child_signals();
        st.interactive = false;
        st.shell_pgid = 0;
        st.subshell_level += 1;
        st.traps.clearRetainingCapacity();
        if (!(getShoptVal(st, "inherit_errexit") orelse false) and !(getSetOptVal(st, "posix") orelse false)) {
            st.errexit = false;
        }
        // Bash shorthand: `$(< file)`
        const trimmed = std.mem.trim(u8, body, " \t\n\r");
        if (trimmed.len > 1 and trimmed[0] == '<' and !std.mem.startsWith(u8, trimmed, "<<") and
            std.mem.indexOfAny(u8, trimmed, "\n;|&") == null)
        {
            if (parser.parseFromLine(st.alloc, trimmed, st.lineno, false, null, null)) |pcmd| {
                switch (pcmd.*) {
                    .simple => |sc| {
                        if (sc.assigns.len == 0 and sc.words.len == 0 and sc.decl_assigns.len == 0 and
                            sc.redirs.len == 1 and sc.redirs[0].kind == .read)
                        {
                            const wv = [_]ast.Word{sc.redirs[0].target};
                            const exp = expandWords(st.alloc, &wv, st);
                            if (exp.len != 1) {
                                sys.writeStderr("bbshell: ambiguous redirect\n");
                                sys.bbshell_exit_now(1);
                            }
                            const opened = sys.openRedir(exp[0], 0);
                            if (opened < 0) sys.bbshell_exit_now(1);
                            const data = sys.readAllFd(st.alloc, opened);
                            _ = sys.bbshell_close(opened);
                            _ = sys.writeFd(1, data);
                            sys.bbshell_exit_now(0);
                        }
                    },
                    else => {},
                }
            } else |_| {}
        }
        const code = evalStr(st, body);
        sys.bbshell_exit_now(code);
    }
    st.cmd_subst_count += 1;
    _ = sys.bbshell_close(fds[1]);
    const raw = sys.readAllFd(out_alloc, fds[0]);
    _ = sys.bbshell_close(fds[0]);
    const status = sys.bbshell_waitpid(pid);
    if (status >= 0) st.last_status = status;
    var end = raw.len;
    while (end > 0 and raw[end - 1] == '\n') : (end -= 1) {}
    return raw[0..end];
}

fn expandHeredoc(out_alloc: std.mem.Allocator, body: []const u8, st: *ShellState) []u8 {
    const parts = lexer.parseHeredocParts(out_alloc, body) catch {
        sys.writeStderr("bbshell: heredoc error\n");
        return out_alloc.dupe(u8, "") catch &.{};
    };
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        const s = expandPart(out_alloc, p, st);
        out.appendSlice(out_alloc, s) catch {};
    }
    return out.toOwnedSlice(out_alloc) catch &.{};
}

fn stripLineContinuations(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == '\n') {
            i += 2;
        } else {
            out.append(alloc, s[i]) catch {};
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn expandArithExpr(alloc: std.mem.Allocator, expr: []const u8, st: *ShellState) []const u8 {
    if (std.mem.indexOfAny(u8, expr, "$`") == null) return expr;
    if (std.mem.indexOfAny(u8, expr, "'[") == null) return expandPromptVars(alloc, expr, st);

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const n = expr.len;
    while (i < n) {
        const c = expr[i];
        if (c == '\'') {
            out.append(alloc, c) catch {};
            i += 1;
            while (i < n) {
                const ch = expr[i];
                out.append(alloc, ch) catch {};
                i += 1;
                if (ch == '\'') break;
            }
            continue;
        }
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
            const start = i;
            while (i < n) : (i += 1) {
                const ch = expr[i];
                if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_')) break;
            }
            const ident = expr[start..i];
            out.appendSlice(alloc, ident) catch {};
            if (i < n and expr[i] == '[' and st.isAssoc(ident)) {
                out.append(alloc, '[') catch {};
                i += 1;
                var bdepth: usize = 1;
                var in_sq = false;
                while (i < n and bdepth > 0) {
                    const ch = expr[i];
                    out.append(alloc, ch) catch {};
                    i += 1;
                    if (in_sq) {
                        if (ch == '\'') in_sq = false;
                    } else if (ch == '\'') {
                        in_sq = true;
                    } else if (ch == '[') {
                        bdepth += 1;
                    } else if (ch == ']') {
                        bdepth -= 1;
                    }
                }
            }
            continue;
        }
        if (c == '$' or c == '`') {
            const seg_start = i;
            var seg_end = i + 1;
            if (c == '`') {
                while (seg_end < n and expr[seg_end] != '`') {
                    if (expr[seg_end] == '\\' and seg_end + 1 < n) seg_end += 2 else seg_end += 1;
                }
                if (seg_end < n) seg_end += 1;
            } else if (seg_end < n and expr[seg_end] == '{') {
                var d: usize = 1;
                seg_end += 1;
                while (seg_end < n and d > 0) : (seg_end += 1) {
                    if (expr[seg_end] == '{') d += 1 else if (expr[seg_end] == '}') d -= 1;
                }
            } else if (seg_end < n and expr[seg_end] == '(') {
                var d: usize = 1;
                seg_end += 1;
                while (seg_end < n and d > 0) : (seg_end += 1) {
                    if (expr[seg_end] == '(') d += 1 else if (expr[seg_end] == ')') d -= 1;
                }
            } else {
                while (seg_end < n) : (seg_end += 1) {
                    const ch = expr[seg_end];
                    if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_')) break;
                }
                if (seg_end == i + 1 and seg_end < n and (expr[seg_end] == '?' or expr[seg_end] == '#' or expr[seg_end] == '$')) {
                    seg_end += 1;
                }
            }
            out.appendSlice(alloc, expandPromptVars(alloc, expr[seg_start..seg_end], st)) catch {};
            i = seg_end;
            continue;
        }
        out.append(alloc, c) catch {};
        i += 1;
    }
    return out.toOwnedSlice(alloc) catch "";
}

pub fn evalArithWord(expr: []const u8, st: *ShellState) arith.ArithError!i64 {
    if (std.mem.indexOfAny(u8, expr, "$`\"\\") == null) {
        return arith.evalArith(expr, st);
    }
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const tmp = arena.allocator();
    const clean = if (std.mem.indexOf(u8, expr, "\\\n") != null) stripLineContinuations(tmp, expr) else expr;
    const trimmed = std.mem.trim(u8, clean, " \t\n\r");
    var unwrapped = clean;
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        var k: usize = 1;
        var balanced = true;
        while (k + 1 < trimmed.len) {
            if (trimmed[k] == '\\' and k + 2 < trimmed.len) {
                k += 2;
                continue;
            }
            if (trimmed[k] == '"') {
                balanced = false;
                break;
            }
            k += 1;
        }
        if (balanced) unwrapped = trimmed[1 .. trimmed.len - 1];
    }
    const expanded = expandArithExpr(tmp, unwrapped, st);
    return arith.evalArith(expanded, st);
}

pub fn expandPromptVars(out_alloc: std.mem.Allocator, body: []const u8, st: *ShellState) []u8 {
    const parts = lexer.parseHeredocParts(out_alloc, body) catch return out_alloc.dupe(u8, body) catch &.{};
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        out.appendSlice(out_alloc, expandPart(out_alloc, p, st)) catch {};
    }
    return out.toOwnedSlice(out_alloc) catch &.{};
}

// =========================================================================
// Parameter & Word Expansion
// =========================================================================

fn isSpecialNounsetExempt(name: []const u8) bool {
    return std.mem.eql(u8, name, "?") or std.mem.eql(u8, name, "$$") or
        std.mem.eql(u8, name, "$") or std.mem.eql(u8, name, "#") or
        std.mem.eql(u8, name, "@") or std.mem.eql(u8, name, "*") or
        std.mem.eql(u8, name, "0") or std.mem.eql(u8, name, "-") or
        std.mem.eql(u8, name, "!");
}

fn expandAssocKey(alloc: std.mem.Allocator, raw: []const u8, st: *ShellState) []u8 {
    const s = std.mem.trim(u8, raw, " \t\n\r");
    if (s.len >= 2 and s[0] == '\'' and s[s.len - 1] == '\'') {
        return alloc.dupe(u8, s[1 .. s.len - 1]) catch &.{};
    }
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        return expandHeredoc(alloc, s[1 .. s.len - 1], st);
    }
    return expandHeredoc(alloc, s, st);
}

fn floorCharBoundary(s: []const u8, idx: usize) usize {
    var p = @min(idx, s.len);
    while (p > 0 and p < s.len and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    return p;
}

fn sliceStr(alloc: std.mem.Allocator, s: []const u8, off: i64, len_opt: ?i64) []u8 {
    const slen: i64 = @intCast(s.len);
    const start_i = if (off < 0) slen + off else off;
    if (start_i < 0 or start_i >= slen) return alloc.dupe(u8, "") catch &.{};
    const start = floorCharBoundary(s, @intCast(start_i));
    if (len_opt) |l| {
        const end_i = if (l < 0) slen + l else start_i + l;
        if (end_i <= start_i) return alloc.dupe(u8, "") catch &.{};
        const clamped: usize = @intCast(@min(end_i, slen));
        const end = floorCharBoundary(s, clamped);
        if (end <= start) return alloc.dupe(u8, "") catch &.{};
        return alloc.dupe(u8, s[start..end]) catch &.{};
    }
    return alloc.dupe(u8, s[start..]) catch &.{};
}

fn sliceVec(alloc: std.mem.Allocator, items: []const []const u8, off: i64, len_opt: ?i64) [][]u8 {
    const n: i64 = @intCast(items.len);
    const start_i = if (off < 0) n + off else off;
    if (start_i < 0 or start_i >= n) return &.{};
    const end_i = if (len_opt) |l| (if (l < 0) n + l else start_i + l) else n;
    const clamped = @min(end_i, n);
    if (clamped <= start_i) return &.{};
    const count: usize = @intCast(clamped - start_i);
    const out = alloc.alloc([]u8, count) catch return &.{};
    for (0..count) |k| {
        out[k] = alloc.dupe(u8, items[@as(usize, @intCast(start_i)) + k]) catch &.{};
    }
    return out;
}

fn slicePositional(alloc: std.mem.Allocator, st: *const ShellState, off: i64, len_opt: ?i64) [][]u8 {
    const n: i64 = @intCast(st.positional.items.len);
    if (off == 0) {
        var all: std.ArrayList([]const u8) = .empty;
        all.append(alloc, st.arg0) catch {};
        for (st.positional.items) |p| all.append(alloc, p) catch {};
        const lim: usize = if (len_opt) |l| blk: {
            if (l < 0) return &.{};
            break :blk @min(@as(usize, @intCast(l)), all.items.len);
        } else all.items.len;
        const out = alloc.alloc([]u8, lim) catch return &.{};
        for (0..lim) |i| out[i] = alloc.dupe(u8, all.items[i]) catch &.{};
        return out;
    }
    const start_i = if (off < 0) n + off else off - 1;
    if (start_i < 0 or start_i >= n) return &.{};
    const end_i = if (len_opt) |l| blk: {
        if (l < 0) return &.{};
        break :blk @min(start_i + l, n);
    } else n;
    if (end_i <= start_i) return &.{};
    const count: usize = @intCast(end_i - start_i);
    const out = alloc.alloc([]u8, count) catch return &.{};
    for (0..count) |k| {
        out[k] = alloc.dupe(u8, st.positional.items[@as(usize, @intCast(start_i)) + k]) catch &.{};
    }
    return out;
}

fn applyCaseMod(alloc: std.mem.Allocator, s: []const u8, upper: bool, all: bool, pat: ?[]const u8, extglob: bool) []u8 {
    const out = alloc.alloc(u8, s.len) catch return &.{};
    const mopts: pattern.MatchOpts = .{ .nocase = false, .extglob = extglob };
    for (s, 0..) |c, i| {
        const mod_here = all or i == 0;
        const pat_ok = if (mod_here) blk: {
            if (pat) |p| {
                if (p.len > 0) break :blk pattern.matchPatternWith(p, s[i .. i + 1], mopts);
            }
            break :blk true;
        } else false;
        if (mod_here and pat_ok and upper and c >= 'a' and c <= 'z') {
            out[i] = c - 32;
        } else if (mod_here and pat_ok and !upper and c >= 'A' and c <= 'Z') {
            out[i] = c + 32;
        } else {
            out[i] = c;
        }
    }
    return out;
}

fn joinWithSep(alloc: std.mem.Allocator, items: []const []const u8, sep: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, i| {
        if (i > 0) out.appendSlice(alloc, sep) catch {};
        out.appendSlice(alloc, item) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn arrayJoinSep(alloc: std.mem.Allocator, sub: []const u8, st: *ShellState) []const u8 {
    if (std.mem.eql(u8, sub, "*")) {
        const ifs = st.ifsAlloc(alloc);
        return if (ifs.len > 0) ifs[0..1] else "";
    }
    return " ";
}

pub fn shellQuoteValue(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.append(alloc, '\'') catch {};
    for (s) |c| {
        if (c == '\'') out.appendSlice(alloc, "'\\''") catch {} else out.append(alloc, c) catch {};
    }
    out.append(alloc, '\'') catch {};
    return out.toOwnedSlice(alloc) catch &.{};
}

pub fn printfQuoteValue(alloc: std.mem.Allocator, s: []const u8) []u8 {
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

fn escapeGlobChars(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (c == '*' or c == '?' or c == '[' or c == ']' or c == '\\') out.append(alloc, '\\') catch {};
        out.append(alloc, c) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn expandWordPattern(alloc: std.mem.Allocator, w: ast.Word, st: *ShellState) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w.parts, 0..) |p, idx| {
        switch (p) {
            .literal => |lit| {
                if (idx == 0 and st.in_dquote_depth == 0 and startsWithTildePrefix(lit)) {
                    const slash = std.mem.indexOfScalar(u8, lit, '/') orelse lit.len;
                    const t_exp = expandTilde(alloc, lit[0..slash], st);
                    out.appendSlice(alloc, escapeGlobChars(alloc, t_exp)) catch {};
                    if (slash < lit.len) out.appendSlice(alloc, lit[slash..]) catch {};
                } else {
                    out.appendSlice(alloc, lit) catch {};
                }
            },
            .single_quoted => |s| out.appendSlice(alloc, escapeGlobChars(alloc, s)) catch {},
            .double_quoted => |inner| {
                var s: std.ArrayList(u8) = .empty;
                st.in_dquote_depth += 1;
                for (inner) |ip| s.appendSlice(alloc, expandPart(alloc, ip, st)) catch {};
                st.in_dquote_depth -= 1;
                out.appendSlice(alloc, escapeGlobChars(alloc, s.items)) catch {};
            },
            else => out.appendSlice(alloc, expandPart(alloc, p, st)) catch {},
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn expandParam(alloc: std.mem.Allocator, name: []const u8, subscript: ?[]const u8, op: ast.ParamOp, st: *ShellState) []u8 {
    switch (op) {
        .bad_subst => |raw| {
            sys.writeStderr("bbshell: ${");
            sys.writeStderr(raw);
            sys.writeStderr("}: bad substitution\n");
            st.arith_failed = true;
            st.last_status = 1;
            if (!st.interactive and (getSetOptVal(st, "posix") orelse false)) {
                st.should_exit = true;
                st.exit_code = 1;
            }
            return alloc.dupe(u8, "") catch &.{};
        },
        .prefix_names => {
            const names = st.varNamesWithPrefix(alloc, name);
            return joinWithSep(alloc, names, " ");
        },
        else => {},
    }

    if (std.mem.eql(u8, name, "RANDOM") and subscript == null and op == .plain) {
        return std.fmt.allocPrint(alloc, "{d}", .{st.nextRandom()}) catch &.{};
    }

    // Positional parameter slicing and elementwise ops
    if (subscript == null and (std.mem.eql(u8, name, "@") or std.mem.eql(u8, name, "*"))) {
        const sep = arrayJoinSep(alloc, name, st);
        switch (op) {
            .slice => |sl| {
                const off = evalArithWord(sl.offset, st) catch 0;
                const len_opt: ?i64 = if (sl.length) |ls| (evalArithWord(ls, st) catch 0) else null;
                return joinWithSep(alloc, slicePositional(alloc, st, off, len_opt), sep);
            },
            .trim_prefix_short, .trim_prefix_long, .trim_suffix_short, .trim_suffix_long, .replace, .case_mod, .transform => {
                var out: std.ArrayList([]const u8) = .empty;
                for (st.positional.items) |v| {
                    out.append(alloc, expandScalarOp(alloc, name, v, op, st)) catch {};
                }
                return joinWithSep(alloc, out.items, sep);
            },
            else => {},
        }
    }

    // Subscripted array
    if (subscript) |sub| {
        if (std.mem.eql(u8, sub, "@") or std.mem.eql(u8, sub, "*")) {
            switch (op) {
                .length => return std.fmt.allocPrint(alloc, "{d}", .{st.arrayLen(name)}) catch &.{},
                .keys => return joinWithSep(alloc, st.arrayKeys(alloc, name), arrayJoinSep(alloc, sub, st)),
                .slice => |sl| {
                    const off = evalArithWord(sl.offset, st) catch 0;
                    const len_opt: ?i64 = if (sl.length) |ls| (evalArithWord(ls, st) catch 0) else null;
                    return joinWithSep(alloc, sliceVec(alloc, st.arrayValues(alloc, name), off, len_opt), arrayJoinSep(alloc, sub, st));
                },
                .trim_prefix_short, .trim_prefix_long, .trim_suffix_short, .trim_suffix_long, .replace, .case_mod, .transform => {
                    const vals = st.arrayValues(alloc, name);
                    var out: std.ArrayList([]const u8) = .empty;
                    for (vals) |v| out.append(alloc, expandScalarOp(alloc, name, v, op, st)) catch {};
                    return joinWithSep(alloc, out.items, arrayJoinSep(alloc, sub, st));
                },
                else => {
                    const vals = st.arrayValues(alloc, name);
                    const has_any = vals.len > 0;
                    const joined = joinWithSep(alloc, vals, arrayJoinSep(alloc, sub, st));
                    return expandScalarOp(alloc, name, if (has_any) joined else null, op, st);
                },
            }
        }
        const elem_opt: ?[]const u8 = if (st.isAssoc(name)) blk: {
            const key = expandAssocKey(alloc, sub, st);
            break :blk st.getAssocElemAlloc(alloc, name, key);
        } else blk: {
            const idx = evalArithWord(sub, st) catch 0;
            break :blk st.getIndexedElemAlloc(alloc, name, idx);
        };
        if (op == .keys or op == .indirect) {
            const target = elem_opt orelse return alloc.dupe(u8, "") catch &.{};
            if (target.len == 0) return alloc.dupe(u8, "") catch &.{};
            return st.getParamAlloc(alloc, target) orelse (alloc.dupe(u8, "") catch &.{});
        }
        return expandScalarOp(alloc, name, elem_opt, op, st);
    }

    if (op == .indirect) {
        const target = st.getParamAlloc(alloc, name) orelse return alloc.dupe(u8, "") catch &.{};
        if (target.len == 0) return alloc.dupe(u8, "") catch &.{};
        return st.getParamAlloc(alloc, target) orelse (alloc.dupe(u8, "") catch &.{});
    }

    const val_opt = st.getParamAlloc(alloc, name);
    return expandScalarOp(alloc, name, val_opt, op, st);
}

fn expandScalarOp(alloc: std.mem.Allocator, name: []const u8, val_opt: ?[]const u8, op: ast.ParamOp, st: *ShellState) []u8 {
    switch (op) {
        .plain => {
            if (val_opt) |v| return alloc.dupe(u8, v) catch &.{};
            if (st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 1;
            }
            return alloc.dupe(u8, "") catch &.{};
        },
        .length => {
            if (val_opt) |v| return std.fmt.allocPrint(alloc, "{d}", .{v.len}) catch &.{};
            if (st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 1;
            }
            return alloc.dupe(u8, "0") catch &.{};
        },
        .keys, .indirect, .prefix_names => return alloc.dupe(u8, val_opt orelse "") catch &.{},
        .bad_subst => return alloc.dupe(u8, "") catch &.{},
        .default => |fb| {
            if (val_opt) |v| if (v.len > 0) return alloc.dupe(u8, v) catch &.{};
            return expandWordSingle(alloc, fb, st);
        },
        .default_unset => |fb| {
            if (val_opt) |v| return alloc.dupe(u8, v) catch &.{};
            return expandWordSingle(alloc, fb, st);
        },
        .assign => |fb| {
            if (val_opt) |v| if (v.len > 0) return alloc.dupe(u8, v) catch &.{};
            const v = expandWordSingle(alloc, fb, st);
            st.setVar(name, v);
            return v;
        },
        .assign_unset => |fb| {
            if (val_opt) |v| return alloc.dupe(u8, v) catch &.{};
            const v = expandWordSingle(alloc, fb, st);
            st.setVar(name, v);
            return v;
        },
        .alt => |aw| {
            if (val_opt) |v| if (v.len > 0) return expandWordSingle(alloc, aw, st);
            return alloc.dupe(u8, "") catch &.{};
        },
        .alt_unset => |aw| {
            if (val_opt != null) return expandWordSingle(alloc, aw, st);
            return alloc.dupe(u8, "") catch &.{};
        },
        .err => |mw| {
            if (val_opt) |v| if (v.len > 0) return alloc.dupe(u8, v) catch &.{};
            const m = expandWordSingle(alloc, mw, st);
            sys.writeStderr("bbshell: ");
            sys.writeStderr(name);
            sys.writeStderr(": ");
            sys.writeStderr(if (m.len > 0) m else "parameter null or not set");
            sys.writeStderr("\n");
            st.last_status = 1;
            if (!st.interactive) {
                st.should_exit = true;
                st.exit_code = 1;
            }
            return alloc.dupe(u8, "") catch &.{};
        },
        .err_unset => |mw| {
            if (val_opt) |v| return alloc.dupe(u8, v) catch &.{};
            const m = expandWordSingle(alloc, mw, st);
            sys.writeStderr("bbshell: ");
            sys.writeStderr(name);
            sys.writeStderr(": ");
            sys.writeStderr(if (m.len > 0) m else "parameter not set");
            sys.writeStderr("\n");
            st.last_status = 1;
            if (!st.interactive) {
                st.should_exit = true;
                st.exit_code = 1;
            }
            return alloc.dupe(u8, "") catch &.{};
        },
        .trim_prefix_short => |pw| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            return pattern.stripPrefixShort(alloc, val_opt orelse "", expandWordPattern(alloc, pw, st), st.opt_extglob);
        },
        .trim_prefix_long => |pw| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            return pattern.stripPrefixLong(alloc, val_opt orelse "", expandWordPattern(alloc, pw, st), st.opt_extglob);
        },
        .trim_suffix_short => |pw| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            return pattern.stripSuffixShort(alloc, val_opt orelse "", expandWordPattern(alloc, pw, st), st.opt_extglob);
        },
        .trim_suffix_long => |pw| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            return pattern.stripSuffixLong(alloc, val_opt orelse "", expandWordPattern(alloc, pw, st), st.opt_extglob);
        },
        .slice => |sl| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            const off = evalArithWord(sl.offset, st) catch 0;
            const len_opt: ?i64 = if (sl.length) |ls| (evalArithWord(ls, st) catch 0) else null;
            return sliceStr(alloc, val_opt orelse "", off, len_opt);
        },
        .replace => |rp| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            const p = expandWordPattern(alloc, rp.pat, st);
            const r = expandWordSingle(alloc, rp.rep, st);
            return pattern.replacePattern(alloc, val_opt orelse "", p, r, .{ .all = rp.all, .extglob = st.opt_extglob });
        },
        .case_mod => |cm| {
            if (val_opt == null and st.nounset and !isSpecialNounsetExempt(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": unbound variable\n");
                st.should_exit = true;
                st.exit_code = 127;
                return alloc.dupe(u8, "") catch &.{};
            }
            const pat_s: ?[]const u8 = if (cm.pat) |pw| expandWordPattern(alloc, pw, st) else null;
            return applyCaseMod(alloc, val_opt orelse "", cm.upper, cm.all, pat_s, st.opt_extglob);
        },
        .transform => |kind| {
            const v = val_opt orelse "";
            return switch (kind) {
                'Q' => shellQuoteValue(alloc, v),
                'U' => applyCaseMod(alloc, v, true, true, null, false),
                'u' => applyCaseMod(alloc, v, true, false, null, false),
                'L' => applyCaseMod(alloc, v, false, true, null, false),
                'a' => st.varAttrsString(alloc, name),
                'A' => blk: {
                    const attrs = st.varAttrsString(alloc, name);
                    const q = shellQuoteValue(alloc, v);
                    if (attrs.len > 0) break :blk std.fmt.allocPrint(alloc, "declare -{s} {s}={s}", .{ attrs, name, q }) catch &.{};
                    break :blk std.fmt.allocPrint(alloc, "{s}={s}", .{ name, q }) catch &.{};
                },
                else => alloc.dupe(u8, v) catch &.{},
            };
        },
    }
}

fn spawnProcSubst(alloc: std.mem.Allocator, is_out: bool, body: []const u8, st: *ShellState) []u8 {
    const fds = sys.pipe() orelse return alloc.dupe(u8, "") catch &.{};
    const pid = sys.bbshell_fork();
    if (pid < 0) {
        _ = sys.bbshell_close(fds[0]);
        _ = sys.bbshell_close(fds[1]);
        return alloc.dupe(u8, "") catch &.{};
    }
    if (pid == 0) {
        sys.bbshell_reset_child_signals();
        st.interactive = false;
        st.shell_pgid = 0;
        st.subshell_level += 1;
        st.traps.clearRetainingCapacity();
        if (!is_out) {
            _ = sys.bbshell_close(fds[0]);
            _ = sys.bbshell_dup2(fds[1], 1);
            _ = sys.bbshell_close(fds[1]);
        } else {
            _ = sys.bbshell_close(fds[1]);
            _ = sys.bbshell_dup2(fds[0], 0);
            _ = sys.bbshell_close(fds[0]);
        }
        const c = evalStr(st, body);
        const fc = if (st.should_exit) st.exit_code else c;
        builtins.runExitTrap(st);
        sys.bbshell_exit_now(fc);
    }
    const parent_fd = if (!is_out) blk: {
        _ = sys.bbshell_close(fds[1]);
        break :blk fds[0];
    } else blk: {
        _ = sys.bbshell_close(fds[0]);
        break :blk fds[1];
    };
    st.proc_subst_fds.append(st.alloc, parent_fd) catch {};
    st.proc_subst_pids.append(st.alloc, pid) catch {};
    return std.fmt.allocPrint(alloc, "/dev/fd/{d}", .{parent_fd}) catch &.{};
}

fn cleanupProcSubst(st: *ShellState, fd_mark: usize, pid_mark: usize) void {
    while (st.proc_subst_fds.items.len > fd_mark) {
        const fd = st.proc_subst_fds.pop().?;
        if (fd >= 0) _ = sys.bbshell_close(fd);
    }
    while (st.proc_subst_pids.items.len > pid_mark) {
        const pid = st.proc_subst_pids.pop().?;
        if (pid > 0) _ = sys.bbshell_waitpid(pid);
    }
}

fn expandPart(alloc: std.mem.Allocator, part: ast.WordPart, st: *ShellState) []u8 {
    return switch (part) {
        .literal => |s| alloc.dupe(u8, s) catch &.{},
        .single_quoted => |s| alloc.dupe(u8, s) catch &.{},
        .double_quoted => |inner| blk: {
            var out: std.ArrayList(u8) = .empty;
            st.in_dquote_depth += 1;
            for (inner) |p| out.appendSlice(alloc, expandPart(alloc, p, st)) catch {};
            st.in_dquote_depth -= 1;
            break :blk out.toOwnedSlice(alloc) catch &.{};
        },
        .param => |pr| expandParam(alloc, pr.name, pr.subscript, pr.op, st),
        .cmd_subst => |body| captureCmdSubst(alloc, body, st),
        .arith_subst => |expr| blk: {
            const n = evalArithWord(expr, st) catch {
                sys.writeStderr("bbshell: arithmetic error\n");
                st.arith_failed = true;
                st.last_status = 1;
                break :blk alloc.dupe(u8, "0") catch &.{};
            };
            break :blk std.fmt.allocPrint(alloc, "{d}", .{n}) catch &.{};
        },
        .proc_subst => |ps| spawnProcSubst(alloc, ps.is_out, ps.body, st),
    };
}

fn startsWithTildePrefix(lit: []const u8) bool {
    return std.mem.eql(u8, lit, "~") or std.mem.startsWith(u8, lit, "~/") or
        std.mem.eql(u8, lit, "~+") or std.mem.startsWith(u8, lit, "~+/") or
        std.mem.eql(u8, lit, "~-") or std.mem.startsWith(u8, lit, "~-/");
}

fn expandTilde(alloc: std.mem.Allocator, s: []const u8, st: *ShellState) []u8 {
    if (std.mem.eql(u8, s, "~")) return st.getVarAlloc(alloc, "HOME") orelse (alloc.dupe(u8, "~") catch &.{});
    if (std.mem.startsWith(u8, s, "~/")) {
        const home = st.getVarAlloc(alloc, "HOME") orelse "~";
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ home, s[1..] }) catch &.{};
    }
    if (std.mem.eql(u8, s, "~+")) return st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
    if (std.mem.startsWith(u8, s, "~+/")) {
        const pwd = st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ pwd, s[2..] }) catch &.{};
    }
    if (std.mem.eql(u8, s, "~-")) return st.getVarAlloc(alloc, "OLDPWD") orelse (alloc.dupe(u8, "~-") catch &.{});
    if (std.mem.startsWith(u8, s, "~-/")) {
        if (st.getVarAlloc(alloc, "OLDPWD")) |old| {
            return std.fmt.allocPrint(alloc, "{s}{s}", .{ old, s[2..] }) catch &.{};
        }
    }
    return alloc.dupe(u8, s) catch &.{};
}

fn isValidIdentSlice(s: []const u8) bool {
    if (s.len == 0) return false;
    const b0 = s[0];
    if (!((b0 >= 'a' and b0 <= 'z') or (b0 >= 'A' and b0 <= 'Z') or b0 == '_')) return false;
    for (s[1..]) |b| if (!((b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_')) return false;
    return true;
}

fn expandTildeInAssignLit(alloc: std.mem.Allocator, lit: []const u8, st: *ShellState) ?[]u8 {
    const eq = std.mem.indexOfScalar(u8, lit, '=') orelse return null;
    if (eq == 0) return null;
    const name_end = if (eq >= 2 and lit[eq - 1] == '+') eq - 1 else eq;
    if (!isValidIdentSlice(lit[0..name_end])) return null;
    const rhs = lit[eq + 1 ..];
    if (std.mem.indexOfScalar(u8, rhs, '~') == null) return null;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(alloc, lit[0 .. eq + 1]) catch {};
    var changed = false;
    var first = true;
    var it = std.mem.splitScalar(u8, rhs, ':');
    while (it.next()) |seg| {
        if (!first) out.append(alloc, ':') catch {};
        first = false;
        if (startsWithTildePrefix(seg)) {
            out.appendSlice(alloc, expandTilde(alloc, seg, st)) catch {};
            changed = true;
        } else {
            out.appendSlice(alloc, seg) catch {};
        }
    }
    return if (changed) (out.toOwnedSlice(alloc) catch null) else null;
}

pub fn expandWordSingle(alloc: std.mem.Allocator, w: ast.Word, st: *ShellState) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w.parts, 0..) |p, idx| {
        if (idx == 0 and st.in_dquote_depth == 0) {
            switch (p) {
                .literal => |lit| {
                    if (startsWithTildePrefix(lit)) {
                        out.appendSlice(alloc, expandTilde(alloc, lit, st)) catch {};
                        continue;
                    }
                },
                else => {},
            }
        }
        out.appendSlice(alloc, expandPart(alloc, p, st)) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

// =========================================================================
// IFS Splitting & Glob Expansion
// =========================================================================

inline fn utf8CharStep(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const b = s[pos];
    const w: usize = if ((b & 0x80) == 0) 1 else if ((b & 0xE0) == 0xC0) 2 else if ((b & 0xF0) == 0xE0) 3 else if ((b & 0xF8) == 0xF0) 4 else 1;
    return @min(pos + w, s.len);
}

inline fn isIfsCharSlice(ch: []const u8, ifs: []const u8) bool {
    if (ch.len == 1) return std.mem.indexOfScalar(u8, ifs, ch[0]) != null;
    return std.mem.indexOf(u8, ifs, ch) != null;
}

inline fn isIfsWsSlice(ch: []const u8, ifs: []const u8) bool {
    if (ch.len != 1) return false;
    const b = ch[0];
    return (b == ' ' or b == '\t' or b == '\n') and isIfsCharSlice(ch, ifs);
}

inline fn isIfsNonwsSlice(ch: []const u8, ifs: []const u8) bool {
    return isIfsCharSlice(ch, ifs) and !isIfsWsSlice(ch, ifs);
}

inline fn hasGlobMeta(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?[") != null;
}

fn tryExpandArrayPart(alloc: std.mem.Allocator, pp: ast.WordPart, st: *ShellState) ?[][]u8 {
    switch (pp) {
        .param => |pr| {
            if (std.mem.eql(u8, pr.name, "@") and pr.subscript == null) {
                switch (pr.op) {
                    .plain => {
                        const out = alloc.alloc([]u8, st.positional.items.len) catch return &.{};
                        for (st.positional.items, 0..) |p, i| out[i] = alloc.dupe(u8, p) catch &.{};
                        return out;
                    },
                    .slice => |sl| {
                        const off = evalArithWord(sl.offset, st) catch 0;
                        const len_opt: ?i64 = if (sl.length) |ls| (evalArithWord(ls, st) catch 0) else null;
                        return slicePositional(alloc, st, off, len_opt);
                    },
                    .trim_prefix_short, .trim_prefix_long, .trim_suffix_short, .trim_suffix_long, .replace, .case_mod, .transform => {
                        const out = alloc.alloc([]u8, st.positional.items.len) catch return &.{};
                        for (st.positional.items, 0..) |v, i| out[i] = expandScalarOp(alloc, pr.name, v, pr.op, st);
                        return out;
                    },
                    else => {},
                }
            }
            if (pr.op == .prefix_names) {
                if (pr.subscript) |sub| if (std.mem.eql(u8, sub, "@")) return st.varNamesWithPrefix(alloc, pr.name);
            }
            if (pr.subscript) |sub| {
                if (std.mem.eql(u8, sub, "@")) {
                    switch (pr.op) {
                        .plain => return st.arrayValues(alloc, pr.name),
                        .keys => return st.arrayKeys(alloc, pr.name),
                        .slice => |sl| {
                            const off = evalArithWord(sl.offset, st) catch 0;
                            const len_opt: ?i64 = if (sl.length) |ls| (evalArithWord(ls, st) catch 0) else null;
                            return sliceVec(alloc, st.arrayValues(alloc, pr.name), off, len_opt);
                        },
                        .trim_prefix_short, .trim_prefix_long, .trim_suffix_short, .trim_suffix_long, .replace, .case_mod, .transform => {
                            const vals = st.arrayValues(alloc, pr.name);
                            const out = alloc.alloc([]u8, vals.len) catch return &.{};
                            for (vals, 0..) |v, i| out[i] = expandScalarOp(alloc, pr.name, v, pr.op, st);
                            return out;
                        },
                        else => {},
                    }
                }
            }
            return null;
        },
        else => return null,
    }
}

fn tryExpandArrayWord(alloc: std.mem.Allocator, w: ast.Word, st: *ShellState) ?[][]u8 {
    if (w.parts.len != 1) return null;
    switch (w.parts[0]) {
        .param => return tryExpandArrayPart(alloc, w.parts[0], st),
        .double_quoted => |inner| {
            var found_idx: ?usize = null;
            var arr_elems: [][]u8 = &.{};
            for (inner, 0..) |ip, k| {
                if (tryExpandArrayPart(alloc, ip, st)) |elems| {
                    found_idx = k;
                    arr_elems = elems;
                    break;
                }
            }
            const ai = found_idx orelse return null;
            var pre: std.ArrayList(u8) = .empty;
            for (inner[0..ai]) |ip| pre.appendSlice(alloc, expandPart(alloc, ip, st)) catch {};
            var suf: std.ArrayList(u8) = .empty;
            for (inner[ai + 1 ..]) |ip| suf.appendSlice(alloc, expandPart(alloc, ip, st)) catch {};

            var out: std.ArrayList([]u8) = .empty;
            if (arr_elems.len == 0) {
                if (pre.items.len > 0 or suf.items.len > 0) {
                    out.append(alloc, std.fmt.allocPrint(alloc, "{s}{s}", .{ pre.items, suf.items }) catch &.{}) catch {};
                }
                return out.toOwnedSlice(alloc) catch &.{};
            }
            if (arr_elems.len == 1) {
                out.append(alloc, std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ pre.items, arr_elems[0], suf.items }) catch &.{}) catch {};
                return out.toOwnedSlice(alloc) catch &.{};
            }
            out.append(alloc, std.fmt.allocPrint(alloc, "{s}{s}", .{ pre.items, arr_elems[0] }) catch &.{}) catch {};
            for (arr_elems[1 .. arr_elems.len - 1]) |mid| out.append(alloc, mid) catch {};
            out.append(alloc, std.fmt.allocPrint(alloc, "{s}{s}", .{ arr_elems[arr_elems.len - 1], suf.items }) catch &.{}) catch {};
            return out.toOwnedSlice(alloc) catch &.{};
        },
        else => return null,
    }
}

const GlobCtx = struct {
    segs: []const []const u8,
    dir_only: bool,
    globstar: bool,
    dotglob: bool,
    nocase: bool,
    extglob: bool,
};

fn joinGlobPath(alloc: std.mem.Allocator, prefix: []const u8, name: []const u8) []u8 {
    if (prefix.len == 0) return alloc.dupe(u8, name) catch &.{};
    if (prefix[prefix.len - 1] == '/') return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, name }) catch &.{};
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, name }) catch &.{};
}

fn emitGlobMatch(alloc: std.mem.Allocator, path: []const u8, dir_only: bool, seen: *std.StringHashMap(void), out: *std.ArrayList([]u8)) void {
    const p: []u8 = if (dir_only and (path.len == 0 or path[path.len - 1] != '/'))
        (std.fmt.allocPrint(alloc, "{s}/", .{path}) catch &.{})
    else
        (alloc.dupe(u8, path) catch &.{});
    if (!seen.contains(p)) {
        seen.put(p, {}) catch {};
        out.append(alloc, p) catch {};
    }
}

fn segHasUnescapedGlob(seg: []const u8) bool {
    var i: usize = 0;
    while (i < seg.len) {
        const c = seg[i];
        if (c == '\\' and i + 1 < seg.len) {
            i += 2;
            continue;
        }
        if (c == '*' or c == '?' or c == '[') return true;
        i += 1;
    }
    return false;
}

fn unescapeGlobLiteral(alloc: std.mem.Allocator, seg: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < seg.len) {
        if (seg[i] == '\\' and i + 1 < seg.len) {
            out.append(alloc, seg[i + 1]) catch {};
            i += 2;
        } else {
            out.append(alloc, seg[i]) catch {};
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn globWalk(alloc: std.mem.Allocator, ctx: GlobCtx, dir: []const u8, prefix: []const u8, idx: usize, seen: *std.StringHashMap(void), out: *std.ArrayList([]u8)) void {
    if (idx >= ctx.segs.len) {
        if (prefix.len > 0) emitGlobMatch(alloc, prefix, ctx.dir_only, seen, out);
        return;
    }
    const seg = ctx.segs[idx];
    if (ctx.globstar and std.mem.eql(u8, seg, "**")) {
        if (idx + 1 < ctx.segs.len) {
            globWalk(alloc, ctx, dir, prefix, idx + 1, seen, out);
        } else if (prefix.len > 0) {
            emitGlobMatch(alloc, prefix, ctx.dir_only, seen, out);
        }
        const entries = sys.listDirEntries(alloc, dir);
        for (entries) |ent| {
            const is_dir = ent.len > 0 and ent[ent.len - 1] == '/';
            const name = if (is_dir) ent[0 .. ent.len - 1] else ent;
            if (!ctx.dotglob and name.len > 0 and name[0] == '.') continue;
            const child_prefix = joinGlobPath(alloc, prefix, name);
            const child_dir = joinGlobPath(alloc, dir, name);
            if (is_dir) {
                globWalk(alloc, ctx, child_dir, child_prefix, idx, seen, out);
            } else if (idx + 1 == ctx.segs.len and !ctx.dir_only) {
                emitGlobMatch(alloc, child_prefix, false, seen, out);
            }
        }
        return;
    }

    if (!segHasUnescapedGlob(seg) and !ctx.nocase and !ctx.extglob) {
        const lit = unescapeGlobLiteral(alloc, seg);
        const child_dir = joinGlobPath(alloc, dir, lit);
        const child_prefix = joinGlobPath(alloc, prefix, lit);
        if (idx + 1 == ctx.segs.len) {
            const exists = if (ctx.dir_only) sys.statTest(child_dir, 2) else (sys.statTest(child_dir, 0) or sys.statTest(child_dir, 7));
            if (exists) emitGlobMatch(alloc, child_prefix, ctx.dir_only, seen, out);
        } else if (sys.statTest(child_dir, 2)) {
            globWalk(alloc, ctx, child_dir, child_prefix, idx + 1, seen, out);
        }
        return;
    }

    const mopts: pattern.MatchOpts = .{ .nocase = ctx.nocase, .extglob = ctx.extglob };
    const allow_dot = ctx.dotglob or (seg.len > 0 and seg[0] == '.') or std.mem.startsWith(u8, seg, "\\.");
    const entries = sys.listDirEntries(alloc, dir);
    for (entries) |ent| {
        const is_dir = ent.len > 0 and ent[ent.len - 1] == '/';
        const name = if (is_dir) ent[0 .. ent.len - 1] else ent;
        if (!allow_dot and name.len > 0 and name[0] == '.') continue;
        if (pattern.matchPatternWith(seg, name, mopts)) {
            const child_prefix = joinGlobPath(alloc, prefix, name);
            const child_dir = joinGlobPath(alloc, dir, name);
            if (idx + 1 == ctx.segs.len) {
                if (!ctx.dir_only or is_dir) emitGlobMatch(alloc, child_prefix, ctx.dir_only, seen, out);
            } else if (is_dir) {
                globWalk(alloc, ctx, child_dir, child_prefix, idx + 1, seen, out);
            }
        }
    }
}

fn expandGlobWithOpts(alloc: std.mem.Allocator, pat: []const u8, st: *const ShellState) [][]u8 {
    const globstar = st.shopt_extra.get("globstar") orelse false;
    const abs = pat.len > 0 and pat[0] == '/';
    const dir_only = pat.len > 1 and pat[pat.len - 1] == '/';
    var segs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, pat, '/');
    while (it.next()) |part| {
        if (part.len > 0) segs.append(alloc, part) catch {};
    }
    if (segs.items.len == 0) return &.{};

    const ctx = GlobCtx{
        .segs = segs.items,
        .dir_only = dir_only,
        .globstar = globstar,
        .dotglob = st.opt_dotglob,
        .nocase = st.opt_nocaseglob,
        .extglob = st.opt_extglob,
    };
    var seen = std.StringHashMap(void).init(alloc);
    var out: std.ArrayList([]u8) = .empty;
    globWalk(alloc, ctx, if (abs) "/" else ".", if (abs) "/" else "", 0, &seen, &out);
    const slice = out.toOwnedSlice(alloc) catch return &.{};
    std.mem.sort([]u8, slice, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return slice;
}

const ExpandedField = struct {
    text: []u8,
    pat: []u8,
    has_glob: bool,
};

const FieldBuilder = struct {
    alloc: std.mem.Allocator,
    fields: std.ArrayList(ExpandedField) = .empty,
    cur_text: std.ArrayList(u8) = .empty,
    cur_pat: std.ArrayList(u8) = .empty,
    cur_has_glob: bool = false,
    has_cur: bool = false,
    pending_ws: bool = false,
    after_nonws: bool = false,

    fn flush(self: *FieldBuilder) void {
        self.fields.append(self.alloc, .{
            .text = self.cur_text.toOwnedSlice(self.alloc) catch &.{},
            .pat = self.cur_pat.toOwnedSlice(self.alloc) catch &.{},
            .has_glob = self.cur_has_glob,
        }) catch {};
        self.cur_has_glob = false;
        self.has_cur = false;
        self.pending_ws = false;
    }

    fn pushLiteralText(self: *FieldBuilder, s: []const u8, allow_glob: bool) void {
        if (self.pending_ws and self.has_cur) self.flush();
        self.pending_ws = false;
        self.after_nonws = false;
        self.has_cur = true;
        self.cur_text.appendSlice(self.alloc, s) catch {};
        if (allow_glob) {
            self.cur_pat.appendSlice(self.alloc, s) catch {};
            if (hasGlobMeta(s)) self.cur_has_glob = true;
        } else {
            self.cur_pat.appendSlice(self.alloc, escapeGlobChars(self.alloc, s)) catch {};
        }
    }

    fn feedUnquotedIfs(self: *FieldBuilder, s: []const u8, ifs: []const u8) void {
        if (ifs.len == 0) {
            if (s.len > 0) {
                if (self.pending_ws and self.has_cur) self.flush();
                self.pending_ws = false;
                self.after_nonws = false;
                self.has_cur = true;
                self.cur_text.appendSlice(self.alloc, s) catch {};
                self.cur_pat.appendSlice(self.alloc, s) catch {};
                if (hasGlobMeta(s)) self.cur_has_glob = true;
            }
            return;
        }
        var i: usize = 0;
        while (i < s.len) {
            const nx = utf8CharStep(s, i);
            const ch = s[i..nx];
            if (isIfsWsSlice(ch, ifs)) {
                if (self.has_cur) self.pending_ws = true;
                i = nx;
            } else if (isIfsNonwsSlice(ch, ifs)) {
                if (self.has_cur) {
                    self.flush();
                    self.after_nonws = true;
                } else {
                    self.fields.append(self.alloc, .{
                        .text = self.alloc.dupe(u8, "") catch &.{},
                        .pat = self.alloc.dupe(u8, "") catch &.{},
                        .has_glob = false,
                    }) catch {};
                    self.after_nonws = true;
                }
                i = nx;
            } else {
                if (self.pending_ws and self.has_cur) self.flush();
                self.pending_ws = false;
                self.after_nonws = false;
                self.has_cur = true;
                self.cur_text.appendSlice(self.alloc, ch) catch {};
                self.cur_pat.appendSlice(self.alloc, ch) catch {};
                if (hasGlobMeta(ch)) self.cur_has_glob = true;
                i = nx;
            }
        }
    }
};

fn tryUnquotedArrayElems(alloc: std.mem.Allocator, pp: ast.WordPart, st: *ShellState) ?[][]u8 {
    if (tryExpandArrayPart(alloc, pp, st)) |v| return v;
    switch (pp) {
        .param => |pr| {
            if (std.mem.eql(u8, pr.name, "*") and pr.subscript == null and pr.op == .plain) {
                const out = alloc.alloc([]u8, st.positional.items.len) catch return &.{};
                for (st.positional.items, 0..) |p, i| out[i] = alloc.dupe(u8, p) catch &.{};
                return out;
            }
            if (pr.subscript) |sub| {
                if (std.mem.eql(u8, sub, "*") and pr.op == .plain) return st.arrayValues(alloc, pr.name);
            }
        },
        else => {},
    }
    return null;
}

fn tryUnquotedParamBranchWord(alloc: std.mem.Allocator, pp: ast.WordPart, st: *ShellState) ?ast.Word {
    switch (pp) {
        .param => |pr| {
            if (pr.subscript != null) return null;
            const val_opt = st.getParamAlloc(alloc, pr.name);
            switch (pr.op) {
                .default => |fb| if (val_opt == null or val_opt.?.len == 0) return fb,
                .default_unset => |fb| if (val_opt == null) return fb,
                .alt => |aw| if (val_opt != null and val_opt.?.len > 0) return aw,
                .alt_unset => |aw| if (val_opt != null) return aw,
                else => {},
            }
        },
        else => {},
    }
    return null;
}

fn feedWordParts(alloc: std.mem.Allocator, parts: []const ast.WordPart, ifs: []const u8, split_literals: bool, fb: *FieldBuilder, st: *ShellState) void {
    for (parts, 0..) |p, idx| {
        switch (p) {
            .literal => |lit| {
                if (idx == 0 and st.in_dquote_depth == 0 and startsWithTildePrefix(lit)) {
                    const slash = std.mem.indexOfScalar(u8, lit, '/') orelse lit.len;
                    const t_exp = expandTilde(alloc, lit[0..slash], st);
                    if (split_literals) {
                        fb.feedUnquotedIfs(t_exp, ifs);
                        if (slash < lit.len) fb.feedUnquotedIfs(lit[slash..], ifs);
                    } else {
                        fb.pushLiteralText(t_exp, false);
                        if (slash < lit.len) fb.pushLiteralText(lit[slash..], true);
                    }
                } else if (idx == 0 and st.in_dquote_depth == 0 and !split_literals) {
                    if (expandTildeInAssignLit(alloc, lit, st)) |t_assign| {
                        fb.pushLiteralText(t_assign, true);
                    } else {
                        fb.pushLiteralText(lit, true);
                    }
                } else if (split_literals) {
                    fb.feedUnquotedIfs(lit, ifs);
                } else {
                    fb.pushLiteralText(lit, true);
                }
            },
            .single_quoted => |s| fb.pushLiteralText(s, false),
            .double_quoted => |inner| {
                var s: std.ArrayList(u8) = .empty;
                st.in_dquote_depth += 1;
                for (inner) |ip| s.appendSlice(alloc, expandPart(alloc, ip, st)) catch {};
                st.in_dquote_depth -= 1;
                fb.pushLiteralText(s.items, false);
            },
            else => {
                if (tryUnquotedArrayElems(alloc, p, st)) |elems| {
                    for (elems, 0..) |el, ei| {
                        if (ei > 0 and fb.has_cur) fb.flush();
                        fb.feedUnquotedIfs(el, ifs);
                    }
                } else if (tryUnquotedParamBranchWord(alloc, p, st)) |branch_w| {
                    feedWordParts(alloc, branch_w.parts, ifs, true, fb, st);
                } else {
                    const val = expandPart(alloc, p, st);
                    fb.feedUnquotedIfs(val, ifs);
                }
            },
        }
    }
}

pub fn expandWords(alloc: std.mem.Allocator, words: []const ast.Word, st: *ShellState) [][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    const ifs = st.ifsSlice(alloc);

    var braced: std.ArrayList(ast.Word) = .empty;
    const do_brace = st.seto_extra.get("braceexpand") orelse true;
    for (words) |orig_w| {
        if (do_brace) {
            for (brace.expandWord(alloc, orig_w)) |bw| braced.append(alloc, bw) catch {};
        } else {
            braced.append(alloc, orig_w) catch {};
        }
    }

    for (braced.items) |w| {
        // Fast path: plain single literal without ~ or glob metacharacters
        if (w.parts.len == 1) {
            switch (w.parts[0]) {
                .literal => |lit| {
                    if (lit.len > 0 and lit[0] != '~' and !hasGlobMeta(lit) and std.mem.indexOfScalar(u8, lit, '=') == null) {
                        out.append(alloc, alloc.dupe(u8, lit) catch &.{}) catch {};
                        continue;
                    }
                },
                .single_quoted => |sq| {
                    out.append(alloc, alloc.dupe(u8, sq) catch &.{}) catch {};
                    continue;
                },
                .double_quoted => {
                    if (tryExpandArrayWord(alloc, w, st)) |elems| {
                        for (elems) |e| out.append(alloc, e) catch {};
                        continue;
                    }
                },
                else => {},
            }
        }
        var fb = FieldBuilder{ .alloc = alloc };
        feedWordParts(alloc, w.parts, ifs, false, &fb, st);
        if (fb.has_cur) fb.flush();
        for (fb.fields.items) |field| {
            if (!st.noglob and field.has_glob) {
                const matches = expandGlobWithOpts(alloc, field.pat, st);
                if (matches.len > 0) {
                    for (matches) |m| out.append(alloc, m) catch {};
                } else if (st.opt_failglob) {
                    sys.writeStderr("bbshell: no match: ");
                    sys.writeStderr(field.text);
                    sys.writeStderr("\n");
                    st.glob_failed = true;
                    st.last_status = 1;
                } else if (!st.opt_nullglob) {
                    out.append(alloc, field.text) catch {};
                }
            } else {
                out.append(alloc, field.text) catch {};
            }
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

// =========================================================================
// Assignments
// =========================================================================

fn evalIntAssignVal(alloc: std.mem.Allocator, cur_opt: ?[]const u8, rhs: []const u8, append: bool, st: *ShellState) []u8 {
    const rhs_n = evalArithWord(rhs, st) catch 0;
    const final_n: i64 = if (append) blk: {
        const cur_n = evalArithWord(cur_opt orelse "0", st) catch 0;
        break :blk cur_n +% rhs_n;
    } else rhs_n;
    return std.fmt.allocPrint(alloc, "{d}", .{final_n}) catch &.{};
}

fn wordIsKeyedArrayItem(w: ast.Word) bool {
    if (w.parts.len == 0) return false;
    switch (w.parts[0]) {
        .literal => |s| return s.len > 0 and s[0] == '[',
        else => return false,
    }
}

fn parseKvItem(s: []const u8) ?struct { key: []const u8, val: []const u8, append: bool } {
    if (s.len < 3 or s[0] != '[') return null;
    var depth: usize = 1;
    var i: usize = 1;
    while (i < s.len and depth > 0) : (i += 1) {
        if (s[i] == '[') depth += 1 else if (s[i] == ']') depth -= 1;
    }
    if (depth != 0) return null;
    const key = s[1 .. i - 1];
    if (i < s.len and s[i] == '=') return .{ .key = key, .val = s[i + 1 ..], .append = false };
    if (i + 1 < s.len and s[i] == '+' and s[i + 1] == '=') return .{ .key = key, .val = s[i + 2 ..], .append = true };
    return null;
}

pub fn applyAssign(a: ast.Assign, st: *ShellState) bool {
    var sa: state_mod.StackArena(2048) = .{};
    sa.init(st.alloc);
    defer sa.deinit();
    const tmp = sa.allocator();

    if (a.bad_syntax) {
        sys.writeStderr("bbshell: syntax error near unexpected token\n");
        return false;
    }
    const is_int = st.isIntegerVar(a.name);
    if (a.array_items) |items_w| {
        if (st.isAssoc(a.name)) {
            if (!a.append) {
                if (!st.clearAssocArray(a.name)) return false;
            }
            for (items_w) |iw| {
                const s = expandWordSingle(tmp, iw, st);
                if (parseKvItem(s)) |kv| {
                    const k = expandAssocKey(tmp, kv.key, st);
                    if (is_int) {
                        const cur = if (kv.append) st.getAssocElemAlloc(tmp, a.name, k) else null;
                        const nv = evalIntAssignVal(tmp, cur, kv.val, kv.append, st);
                        if (!st.setAssocElem(a.name, k, nv, false)) return false;
                    } else {
                        if (!st.setAssocElem(a.name, k, kv.val, kv.append)) return false;
                    }
                }
            }
            return true;
        }
        var has_keyed = false;
        for (items_w) |iw| if (wordIsKeyedArrayItem(iw)) {
            has_keyed = true;
            break;
        };
        if (has_keyed) {
            var next_idx: i64 = if (!a.append) blk: {
                if (!st.clearIndexedArray(a.name)) return false;
                break :blk 0;
            } else blk: {
                if (!st.declareIndexed(a.name)) return false;
                break :blk st.indexedNextKey(a.name);
            };
            for (items_w) |iw| {
                if (wordIsKeyedArrayItem(iw)) {
                    const s = expandWordSingle(tmp, iw, st);
                    if (st.should_exit) return false;
                    if (parseKvItem(s)) |kv| {
                        const idx = arith.evalArith(kv.key, st) catch 0;
                        if (is_int) {
                            const cur = if (kv.append) st.getIndexedElemAlloc(tmp, a.name, idx) else null;
                            const nv = evalIntAssignVal(tmp, cur, kv.val, kv.append, st);
                            if (!st.setIndexedElem(a.name, idx, nv, false)) return false;
                        } else {
                            if (!st.setIndexedElem(a.name, idx, kv.val, kv.append)) return false;
                        }
                        next_idx = idx + 1;
                    }
                } else {
                    const one = [_]ast.Word{iw};
                    const ws = expandWords(tmp, &one, st);
                    if (st.should_exit) return false;
                    for (ws) |wv| {
                        const stored = if (is_int) evalIntAssignVal(tmp, null, wv, false, st) else wv;
                        if (!st.setIndexedElem(a.name, next_idx, stored, false)) return false;
                        next_idx += 1;
                    }
                }
            }
            return true;
        }
        const expanded = expandWords(tmp, items_w, st);
        if (st.should_exit) return false;
        const final_items: []const []const u8 = if (is_int) blk: {
            const evaled = tmp.alloc([]const u8, expanded.len) catch return false;
            for (expanded, 0..) |ev, i| evaled[i] = evalIntAssignVal(tmp, null, ev, false, st);
            break :blk evaled;
        } else expanded;
        return if (a.append) st.appendIndexedArray(a.name, final_items) else st.setIndexedArray(a.name, final_items);
    }

    const v = expandWordSingle(tmp, a.value, st);
    if (st.should_exit) return false;
    if (a.subscript) |sub_w| {
        const sub = expandWordSingle(tmp, sub_w, st);
        if (st.isAssoc(a.name)) {
            if (is_int) {
                const cur = if (a.append) st.getAssocElemAlloc(tmp, a.name, sub) else null;
                return st.setAssocElem(a.name, sub, evalIntAssignVal(tmp, cur, v, a.append, st), false);
            }
            return st.setAssocElem(a.name, sub, v, a.append);
        }
        const idx = arith.evalArith(sub, st) catch 0;
        if (is_int) {
            const cur = if (a.append) st.getIndexedElemAlloc(tmp, a.name, idx) else null;
            return st.setIndexedElem(a.name, idx, evalIntAssignVal(tmp, cur, v, a.append, st), false);
        }
        return st.setIndexedElem(a.name, idx, v, a.append);
    }
    if (st.isAssoc(a.name)) {
        if (is_int) {
            const cur = if (a.append) st.getAssocElemAlloc(tmp, a.name, "0") else null;
            return st.setAssocElem(a.name, "0", evalIntAssignVal(tmp, cur, v, a.append, st), false);
        }
        return st.setAssocElem(a.name, "0", v, a.append);
    }
    if (st.isArray(a.name)) {
        if (is_int) {
            const cur = if (a.append) st.getIndexedElemAlloc(tmp, a.name, 0) else null;
            return st.setIndexedElem(a.name, 0, evalIntAssignVal(tmp, cur, v, a.append, st), false);
        }
        return st.setIndexedElem(a.name, 0, v, a.append);
    }
    if (a.append) {
        if (is_int) {
            const cur = st.getVarAlloc(tmp, a.name);
            return st.setVarChecked(a.name, evalIntAssignVal(tmp, cur, v, true, st));
        }
        return st.appendVarChecked(a.name, v);
    }
    if (is_int) {
        return st.setVarChecked(a.name, evalIntAssignVal(tmp, null, v, false, st));
    }
    return st.setVarChecked(a.name, v);
}

// =========================================================================
// Pretty formatting for job labels / declare -f
// =========================================================================

fn formatWordPretty(alloc: std.mem.Allocator, w: ast.Word) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w.parts) |p| {
        switch (p) {
            .literal => |s| out.appendSlice(alloc, s) catch {},
            .single_quoted => |s| {
                out.append(alloc, '\'') catch {};
                out.appendSlice(alloc, s) catch {};
                out.append(alloc, '\'') catch {};
            },
            .double_quoted => |inner| {
                out.append(alloc, '"') catch {};
                out.appendSlice(alloc, formatWordPretty(alloc, .{ .parts = inner })) catch {};
                out.append(alloc, '"') catch {};
            },
            .param => |pr| {
                if (pr.subscript == null and pr.op == .plain) {
                    out.append(alloc, '$') catch {};
                    out.appendSlice(alloc, pr.name) catch {};
                } else {
                    out.appendSlice(alloc, "${") catch {};
                    out.appendSlice(alloc, pr.name) catch {};
                    if (pr.subscript) |sub| {
                        out.append(alloc, '[') catch {};
                        out.appendSlice(alloc, sub) catch {};
                        out.append(alloc, ']') catch {};
                    }
                    out.append(alloc, '}') catch {};
                }
            },
            .cmd_subst => |b| {
                out.appendSlice(alloc, "$(") catch {};
                out.appendSlice(alloc, b) catch {};
                out.append(alloc, ')') catch {};
            },
            .arith_subst => |e| {
                out.appendSlice(alloc, "$((") catch {};
                out.appendSlice(alloc, e) catch {};
                out.appendSlice(alloc, "))") catch {};
            },
            .proc_subst => |ps| {
                out.appendSlice(alloc, if (ps.is_out) ">(" else "<(") catch {};
                out.appendSlice(alloc, ps.body) catch {};
                out.append(alloc, ')') catch {};
            },
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

pub fn formatCmdInline(alloc: std.mem.Allocator, cmd: *const ast.Cmd, indent: usize) []u8 {
    _ = indent;
    switch (cmd.*) {
        .empty => return alloc.dupe(u8, ":") catch &.{},
        .simple => |sc| {
            var out: std.ArrayList(u8) = .empty;
            var first = true;
            for (sc.assigns) |a| {
                if (!first) out.append(alloc, ' ') catch {};
                out.appendSlice(alloc, a.name) catch {};
                out.appendSlice(alloc, if (a.append) "+=" else "=") catch {};
                out.appendSlice(alloc, formatWordPretty(alloc, a.value)) catch {};
                first = false;
            }
            for (sc.words) |w| {
                if (!first) out.append(alloc, ' ') catch {};
                out.appendSlice(alloc, formatWordPretty(alloc, w)) catch {};
                first = false;
            }
            for (sc.decl_assigns) |da| {
                if (!first) out.append(alloc, ' ') catch {};
                out.appendSlice(alloc, da.name) catch {};
                out.appendSlice(alloc, if (da.append) "+=" else "=") catch {};
                out.appendSlice(alloc, formatWordPretty(alloc, da.value)) catch {};
                first = false;
            }
            return out.toOwnedSlice(alloc) catch &.{};
        },
        .pipeline => |pl| {
            var out: std.ArrayList(u8) = .empty;
            if (pl.negated) out.appendSlice(alloc, "! ") catch {};
            for (pl.cmds, 0..) |c, i| {
                if (i > 0) out.appendSlice(alloc, " | ") catch {};
                out.appendSlice(alloc, formatCmdInline(alloc, c, 0)) catch {};
            }
            return out.toOwnedSlice(alloc) catch &.{};
        },
        .group => |g| return std.fmt.allocPrint(alloc, "{{ {s}; }}", .{formatCmdInline(alloc, g.body, 0)}) catch &.{},
        .subshell => |s| return std.fmt.allocPrint(alloc, "( {s} )", .{formatCmdInline(alloc, s.body, 0)}) catch &.{},
        else => return alloc.dupe(u8, "command") catch &.{},
    }
}

// =========================================================================
// Tests / [[ ... ]]
// =========================================================================

pub fn evalUnaryFileTest(op: []const u8, arg: []const u8, st: *ShellState) bool {
    if (std.mem.eql(u8, op, "-z")) return arg.len == 0;
    if (std.mem.eql(u8, op, "-n")) return arg.len > 0;
    if (std.mem.eql(u8, op, "-t")) {
        const fd = std.fmt.parseInt(i32, std.mem.trim(u8, arg, " \t\n\r"), 10) catch return false;
        return fd >= 0 and sys.bbshell_isatty(fd) != 0;
    }
    if (std.mem.eql(u8, op, "-v")) return varOrElemIsSet(arg, st);
    const kind: i32 = if (std.mem.eql(u8, op, "-e") or std.mem.eql(u8, op, "-a")) 0 else if (std.mem.eql(u8, op, "-f")) 1 else if (std.mem.eql(u8, op, "-d")) 2 else if (std.mem.eql(u8, op, "-r")) 3 else if (std.mem.eql(u8, op, "-w")) 4 else if (std.mem.eql(u8, op, "-x")) 5 else if (std.mem.eql(u8, op, "-s")) 6 else if (std.mem.eql(u8, op, "-L") or std.mem.eql(u8, op, "-h")) 7 else return false;
    return sys.statTest(arg, kind);
}

pub fn evalBinaryTest(lhs: []const u8, op: []const u8, rhs: []const u8, st: *ShellState) bool {
    _ = st;
    if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) return std.mem.eql(u8, lhs, rhs);
    if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, lhs, rhs);
    if (std.mem.eql(u8, op, "<")) return std.mem.order(u8, lhs, rhs) == .lt;
    if (std.mem.eql(u8, op, ">")) return std.mem.order(u8, lhs, rhs) == .gt;
    if (std.mem.eql(u8, op, "-nt")) return sys.statCmp(lhs, rhs, 0);
    if (std.mem.eql(u8, op, "-ot")) return sys.statCmp(lhs, rhs, 1);
    if (std.mem.eql(u8, op, "-ef")) return sys.statCmp(lhs, rhs, 2);
    const a = std.fmt.parseInt(i64, std.mem.trim(u8, lhs, " \t\n\r"), 10) catch return false;
    const b = std.fmt.parseInt(i64, std.mem.trim(u8, rhs, " \t\n\r"), 10) catch return false;
    if (std.mem.eql(u8, op, "-eq")) return a == b;
    if (std.mem.eql(u8, op, "-ne")) return a != b;
    if (std.mem.eql(u8, op, "-lt")) return a < b;
    if (std.mem.eql(u8, op, "-le")) return a <= b;
    if (std.mem.eql(u8, op, "-gt")) return a > b;
    if (std.mem.eql(u8, op, "-ge")) return a >= b;
    return false;
}

pub fn varOrElemIsSet(expr: []const u8, st: *ShellState) bool {
    if (std.mem.indexOfScalar(u8, expr, '[')) |lb| {
        if (expr.len > lb + 1 and expr[expr.len - 1] == ']') {
            const name = expr[0..lb];
            const sub = expr[lb + 1 .. expr.len - 1];
            if (std.mem.eql(u8, sub, "@") or std.mem.eql(u8, sub, "*")) {
                return st.arrayLen(name) > 0;
            }
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            const tmp = arena.allocator();
            if (st.isAssoc(name)) {
                const key = expandAssocKey(tmp, sub, st);
                return st.getAssocElemAlloc(tmp, name, key) != null;
            }
            const idx = evalArithWord(sub, st) catch 0;
            return st.getIndexedElemAlloc(tmp, name, idx) != null;
        }
    }
    return st.varIsSet(expr);
}

fn escapeEreChars(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.mem.indexOfScalar(u8, ".^$*+?()[]{}|\\", c) != null) out.append(alloc, '\\') catch {};
        out.append(alloc, c) catch {};
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn expandWordRegex(alloc: std.mem.Allocator, w: ast.Word, st: *ShellState) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w.parts) |p| {
        switch (p) {
            .single_quoted => |s| out.appendSlice(alloc, escapeEreChars(alloc, s)) catch {},
            .double_quoted => |inner| {
                var s: std.ArrayList(u8) = .empty;
                for (inner) |ip| s.appendSlice(alloc, expandPart(alloc, ip, st)) catch {};
                out.appendSlice(alloc, escapeEreChars(alloc, s.items)) catch {};
            },
            else => out.appendSlice(alloc, expandPart(alloc, p, st)) catch {},
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn evalCondExpr(tmp: std.mem.Allocator, expr: *const ast.CondExpr, st: *ShellState) i32 {
    switch (expr.*) {
        .not_expr => |inner| {
            const c = evalCondExpr(tmp, inner, st);
            return if (c == 2) 2 else if (c == 0) 1 else 0;
        },
        .and_expr => |pair| {
            const lc = evalCondExpr(tmp, pair.a, st);
            return if (lc != 0) lc else evalCondExpr(tmp, pair.b, st);
        },
        .or_expr => |pair| {
            const lc = evalCondExpr(tmp, pair.a, st);
            return if (lc == 0) 0 else if (lc == 2) 2 else evalCondExpr(tmp, pair.b, st);
        },
        .non_empty => |w| {
            const s = expandWordSingle(tmp, w, st);
            return if (s.len > 0) 0 else 1;
        },
        .unary => |u| {
            const v = expandWordSingle(tmp, u.arg, st);
            return if (evalUnaryFileTest(u.op, v, st)) 0 else 1;
        },
        .binary => |b| {
            const lv = expandWordSingle(tmp, b.lhs, st);
            if (std.mem.eql(u8, b.op, "==") or std.mem.eql(u8, b.op, "=")) {
                const pat = expandWordPattern(tmp, b.rhs, st);
                const ok = pattern.matchPatternWith(pat, lv, .{ .nocase = st.opt_nocasematch, .extglob = true });
                return if (ok) 0 else 1;
            }
            if (std.mem.eql(u8, b.op, "!=")) {
                const pat = expandWordPattern(tmp, b.rhs, st);
                const ok = pattern.matchPatternWith(pat, lv, .{ .nocase = st.opt_nocasematch, .extglob = true });
                return if (ok) 1 else 0;
            }
            if (std.mem.eql(u8, b.op, "=~")) {
                const pat = expandWordRegex(tmp, b.rhs, st);
                const m = regex.matchEre(tmp, lv, pat, st.opt_nocasematch);
                if (m.status == 1) {
                    const slices = tmp.alloc([]const u8, m.groups.len) catch return 0;
                    for (m.groups, 0..) |g, i| slices[i] = g;
                    _ = st.setIndexedArray("BASH_REMATCH", slices);
                    return 0;
                }
                if (m.status == 2) return 2;
                return 1;
            }
            const rv = expandWordSingle(tmp, b.rhs, st);
            if (std.mem.eql(u8, b.op, "<")) return if (std.mem.order(u8, lv, rv) == .lt) 0 else 1;
            if (std.mem.eql(u8, b.op, ">")) return if (std.mem.order(u8, lv, rv) == .gt) 0 else 1;
            if (std.mem.eql(u8, b.op, "-nt")) return if (sys.statCmp(lv, rv, 0)) 0 else 1;
            if (std.mem.eql(u8, b.op, "-ot")) return if (sys.statCmp(lv, rv, 1)) 0 else 1;
            if (std.mem.eql(u8, b.op, "-ef")) return if (sys.statCmp(lv, rv, 2)) 0 else 1;
            const a = arith.evalArith(lv, st) catch 0;
            const c = arith.evalArith(rv, st) catch 0;
            const ok = if (std.mem.eql(u8, b.op, "-eq")) a == c else if (std.mem.eql(u8, b.op, "-ne")) a != c else if (std.mem.eql(u8, b.op, "-lt")) a < c else if (std.mem.eql(u8, b.op, "-le")) a <= c else if (std.mem.eql(u8, b.op, "-gt")) a > c else if (std.mem.eql(u8, b.op, "-ge")) a >= c else false;
            return if (ok) 0 else 1;
        },
    }
}

// =========================================================================
// Command & Pipeline Execution
// =========================================================================

pub fn resolvePathCmd(alloc: std.mem.Allocator, cmd: []const u8, st: *ShellState) ?[]u8 {
    if (cmd.len == 0) return null;
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        if (sys.statTest(cmd, 1) and sys.statTest(cmd, 5)) return alloc.dupe(u8, cmd) catch null;
        return null;
    }
    const path_env = st.getVarAlloc(alloc, "PATH") orelse return null;
    defer alloc.free(path_env);
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir_raw| {
        const dir = if (dir_raw.len == 0) "." else dir_raw;
        const cand = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, cmd }) catch continue;
        if (sys.statTest(cand, 1) and sys.statTest(cand, 5)) return cand;
        alloc.free(cand);
    }
    return null;
}

pub fn waitForFgJob(st: *ShellState, pgid: i32, cmd_text: []const u8) i32 {
    var kind: i32 = 0;
    var code: i32 = 0;
    _ = sys.bbshell_waitpid_opts(pgid, 0, 1, &kind, &code);
    if (st.shell_pgid > 0) _ = sys.bbshell_tcsetpgrp(0, st.shell_pgid);
    if (kind == 3) {
        const jid = st.addJob(pgid, cmd_text, .stopped);
        var buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&buf, "\n[{d}]+  Stopped  ", .{jid}) catch "\nStopped  ";
        sys.writeStderr(hdr);
        sys.writeStderr(cmd_text);
        sys.writeStderr("\n");
        return code;
    }
    return code;
}

pub fn resolvePathCached(alloc: std.mem.Allocator, cmd: []const u8, st: *ShellState) ?[]u8 {
    if (cmd.len == 0) return null;
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        if (sys.statTest(cmd, 1) and sys.statTest(cmd, 5)) return alloc.dupe(u8, cmd) catch null;
        return null;
    }
    const use_hash = st.seto_extra.get("hashall") orelse true;
    if (use_hash) {
        if (st.cmd_hash.getPtr(cmd)) |he| {
            he.hits += 1;
            return alloc.dupe(u8, he.path) catch null;
        }
    }
    const found = resolvePathCmd(alloc, cmd, st) orelse return null;
    if (use_hash) {
        st.putCmdHash(cmd, found);
    }
    return found;
}

const SpawnAttempt = union(enum) {
    spawned: i32,
    redir_failed,
    fallback,
};

fn trySpawnSimpleExternal(
    tmp: std.mem.Allocator,
    args: []const []const u8,
    redirs: []const ast.Redir,
    st: *ShellState,
    pipe_in: i32,
    pipe_out: i32,
    merge_err: bool,
    extra_child_closes: []const i32,
) SpawnAttempt {
    if (args.len == 0) return .fallback;
    if (st.noclobber and redirs.len > 0) return .fallback;
    for (redirs) |r| {
        if (r.fd_var != null) return .fallback;
        if (r.kind == .dup_out or r.kind == .dup_in) return .fallback;
    }

    const resolved = resolvePathCached(tmp, args[0], st) orelse return .fallback;

    var dups: std.ArrayList(sys.SpawnFdDup) = .empty;
    var child_closes: std.ArrayList(i32) = .empty;
    var parent_closes: std.ArrayList(i32) = .empty;
    defer {
        for (parent_closes.items) |fd| {
            if (fd >= 0) _ = sys.bbshell_close(fd);
        }
    }

    for (extra_child_closes) |cfd| {
        if (cfd >= 0) child_closes.append(tmp, cfd) catch return .fallback;
    }
    if (pipe_in >= 0) {
        dups.append(tmp, .{ .old_fd = pipe_in, .new_fd = 0 }) catch return .fallback;
        if (pipe_in != 0) child_closes.append(tmp, pipe_in) catch return .fallback;
    }
    if (pipe_out >= 0) {
        dups.append(tmp, .{ .old_fd = pipe_out, .new_fd = 1 }) catch return .fallback;
        if (merge_err) dups.append(tmp, .{ .old_fd = pipe_out, .new_fd = 2 }) catch return .fallback;
        if (pipe_out != 1 and !(merge_err and pipe_out == 2)) {
            child_closes.append(tmp, pipe_out) catch return .fallback;
        }
    }

    for (redirs) |r| {
        const fd = r.fd orelse defaultRedirFd(r.kind);
        const target = expandWordSingle(tmp, r.target, st);
        const opened: i32 = switch (r.kind) {
            .read => sys.openRedir(target, 0),
            .write, .clobber => sys.openRedir(target, 1),
            .append => sys.openRedir(target, 2),
            .read_write => sys.openRedir(target, 3),
            .write_both => sys.openRedir(target, 1),
            .append_both => sys.openRedir(target, 2),
            .heredoc => blk: {
                const payload = if (r.heredoc_expand) expandHeredoc(tmp, r.heredoc_body, st) else r.heredoc_body;
                break :blk sys.openHeredocFd(payload);
            },
            .herestring => blk: {
                const payload = std.fmt.allocPrint(tmp, "{s}\n", .{target}) catch return .redir_failed;
                break :blk sys.openHeredocFd(payload);
            },
            .dup_out, .dup_in => return .fallback,
        };
        if (opened < 0) return .redir_failed;
        parent_closes.append(tmp, opened) catch return .fallback;
        if (r.kind == .write_both or r.kind == .append_both) {
            dups.append(tmp, .{ .old_fd = opened, .new_fd = 1 }) catch return .fallback;
            dups.append(tmp, .{ .old_fd = opened, .new_fd = 2 }) catch return .fallback;
            if (opened != 1 and opened != 2) child_closes.append(tmp, opened) catch return .fallback;
        } else {
            dups.append(tmp, .{ .old_fd = opened, .new_fd = fd }) catch return .fallback;
            if (opened != fd) child_closes.append(tmp, opened) catch return .fallback;
        }
    }

    if (sys.spawnExternal(tmp, resolved, args, dups.items, child_closes.items)) |pid| {
        return .{ .spawned = pid };
    }
    return .fallback;
}

const InProcPipeStage = struct {
    rd_fd: i32,
    code: i32,
};

fn tryRunPureBuiltinPipe(tmp: std.mem.Allocator, sc: anytype, st: *ShellState) ?InProcPipeStage {
    if (st.xtrace or st.nounset or st.opt_failglob) return null;
    if (st.traps.contains("DEBUG") or st.traps.contains("ERR")) return null;
    if (sc.assigns.len != 0 or sc.decl_assigns.len != 0 or sc.redirs.len != 0 or sc.words.len == 0) return null;

    const cmd_name = sc.words[0].asSinglePlainLiteral() orelse return null;
    const is_pure = std.mem.eql(u8, cmd_name, "echo") or
        std.mem.eql(u8, cmd_name, "printf") or
        std.mem.eql(u8, cmd_name, "pwd") or
        std.mem.eql(u8, cmd_name, "true") or
        std.mem.eql(u8, cmd_name, "false") or
        std.mem.eql(u8, cmd_name, ":");
    if (!is_pure) return null;
    if (st.funcs.contains(cmd_name)) return null;
    if (st.opt_expand_aliases and st.aliases.contains(cmd_name)) return null;

    for (sc.words[1..]) |w| {
        if (!wordIsSubshellPure(w)) return null;
    }

    const args = expandWords(tmp, sc.words, st);
    if (args.len == 0 or !std.mem.eql(u8, args[0], cmd_name)) return null;

    if (std.mem.eql(u8, cmd_name, "printf") and args.len >= 2 and std.mem.eql(u8, args[1], "-v")) return null;

    var cap: std.ArrayList(u8) = .empty;
    const saved = sys.beginStdoutCapture(&cap, tmp);
    const code = builtins.runBuiltin(cmd_name, args, &.{}, st);
    sys.endStdoutCapture(saved);

    const rd = sys.openHeredocFd(cap.items);
    if (rd < 0) return null;
    return .{ .rd_fd = rd, .code = code };
}

pub fn runExternal(args: []const []const u8, st: *ShellState, redirs: []const ast.Redir) i32 {
    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const tmp = arena.allocator();

    const use_job_tty = st.interactive and st.shell_pgid > 0 and sys.bbshell_isatty(0) != 0;
    if (!use_job_tty) {
        switch (trySpawnSimpleExternal(tmp, args, redirs, st, -1, -1, false, &.{})) {
            .spawned => |spid| {
                const status = sys.bbshell_waitpid(spid);
                return if (status < 0) 1 else status;
            },
            .redir_failed => return 1,
            .fallback => {},
        }
    }

    const pid = sys.bbshell_fork();
    if (pid < 0) {
        sys.writeStderr("bbshell: fork failed\n");
        return 1;
    }
    if (pid == 0) {
        if (use_job_tty) {
            const mypid = sys.bbshell_getpid();
            _ = sys.bbshell_setpgid(mypid, mypid);
            _ = sys.bbshell_tcsetpgrp(0, mypid);
        }
        sys.bbshell_reset_child_signals();
        var dummy = RedirGuard{};
        if (!applyRedirs(tmp, redirs, st, &dummy, false)) sys.bbshell_exit_now(1);
        const ec = sys.execArgv(tmp, args);
        sys.bbshell_exit_now(ec);
    }
    if (use_job_tty) {
        _ = sys.bbshell_setpgid(pid, pid);
        _ = sys.bbshell_tcsetpgrp(0, pid);
        const label = std.mem.join(tmp, " ", args) catch "";
        return waitForFgJob(st, pid, label);
    }
    const status = sys.bbshell_waitpid(pid);
    return if (status < 0) 1 else status;
}

pub fn callFunction(name: []const u8, args: []const []const u8, st: *ShellState) i32 {
    const fn_body = st.funcs.get(name) orelse return 127;
    st.pushScope();
    st.func_stack.append(st.alloc, st.alloc.dupe(u8, name) catch &.{}) catch {};
    st.call_lines.append(st.alloc, st.lineno) catch {};
    const cur_file: []const u8 = if (st.source_stack.items.len > 0) st.source_stack.items[st.source_stack.items.len - 1] else st.arg0;
    st.call_files.append(st.alloc, st.alloc.dupe(u8, cur_file) catch &.{}) catch {};
    st.syncFuncname();
    st.syncBashLineno();

    const saved_pos = st.savePositional();
    st.setPositional(args);
    const saved_ast_def = st.current_ast_defined_func;
    st.current_ast_defined_func = false;
    defer st.current_ast_defined_func = saved_ast_def;

    const code = execCmd(st, fn_body);
    builtins.runReturnTrap(st);
    st.should_return = false;

    st.restorePositional(saved_pos);
    if (st.func_stack.items.len > 0) {
        const f = st.func_stack.pop().?;
        if (f.len > 0) st.alloc.free(f);
    }
    if (st.call_lines.items.len > 0) _ = st.call_lines.pop();
    if (st.call_files.items.len > 0) {
        const cf = st.call_files.pop().?;
        if (cf.len > 0) st.alloc.free(cf);
    }
    st.syncFuncname();
    st.syncBashLineno();
    st.popScope();
    return code;
}

fn execSimple(
    assigns: []const ast.Assign,
    words: []const ast.Word,
    decl_assigns: []const ast.Assign,
    redirs: []const ast.Redir,
    st: *ShellState,
) i32 {
    const ps_fd_mark = st.proc_subst_fds.items.len;
    const ps_pid_mark = st.proc_subst_pids.items.len;
    const code = execSimpleInner(assigns, words, decl_assigns, redirs, st);
    cleanupProcSubst(st, ps_fd_mark, ps_pid_mark);
    return code;
}

fn execSimpleInner(
    assigns: []const ast.Assign,
    words: []const ast.Word,
    decl_assigns: []const ast.Assign,
    redirs: []const ast.Redir,
    st: *ShellState,
) i32 {
    const can_exec_direct = st.exec_direct;
    st.exec_direct = false;
    st.glob_failed = false;
    st.arith_failed = false;

    var sa: state_mod.StackArena(2048) = .{};
    sa.init(st.alloc);
    defer sa.deinit();
    const tmp = sa.allocator();

    const args_mut = expandWords(tmp, words, st);
    if (st.should_exit) return st.exit_code;
    if (st.glob_failed or st.arith_failed) {
        st.glob_failed = false;
        st.arith_failed = false;
        return 1;
    }

    const args = tmp.alloc([]const u8, args_mut.len) catch return 1;
    for (args_mut, 0..) |a, i| args[i] = a;

    // Assignment-only (and/or redirection-only) command
    if (args.len == 0) {
        var guard = RedirGuard{};
        const ok = applyRedirs(tmp, redirs, st, &guard, true);
        guard.restore();
        if (!ok) return 1;
        const subst_before = st.cmd_subst_count;
        var assign_ok = true;
        for (assigns) |a| {
            if (!applyAssign(a, st)) assign_ok = false;
            if (st.should_exit) return st.exit_code;
        }
        if (!assign_ok) {
            if (!st.interactive and (getSetOptVal(st, "posix") orelse false)) {
                st.should_exit = true;
                st.exit_code = 1;
            }
            return 1;
        }
        return if (st.cmd_subst_count > subst_before) st.last_status else 0;
    }

    if (st.xtrace) {
        sys.writeStderr("+");
        for (args) |a| {
            sys.writeStderr(" ");
            sys.writeStderr(a);
        }
        sys.writeStderr("\n");
    }

    // `exec`: permanent redirections and optional process replacement
    if (std.mem.eql(u8, args[0], "exec")) {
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
                sys.writeStderr("bbshell: exec: ");
                sys.writeStderr(a);
                sys.writeStderr(": invalid option\n");
                return 2;
            }
            break;
        }
        var dummy = RedirGuard{};
        if (!applyRedirs(tmp, redirs, st, &dummy, false)) return 1;
        if (k >= args.len) return 0;
        const ec = sys.execArgv(tmp, args[k..]);
        st.should_exit = true;
        st.exit_code = ec;
        return ec;
    }

    // Expand temporary prefix assignments
    var temp_names: std.ArrayList([]const u8) = .empty;
    var temp_vals: std.ArrayList([]const u8) = .empty;
    for (assigns) |a| {
        const v = expandWordSingle(tmp, a.value, st);
        const final_v: []const u8 = if (a.append) blk: {
            if (st.isIntegerVar(a.name)) {
                break :blk evalIntAssignVal(tmp, st.getVarAlloc(tmp, a.name), v, true, st);
            }
            const cur = st.getVarAlloc(tmp, a.name) orelse "";
            break :blk std.fmt.allocPrint(tmp, "{s}{s}", .{ cur, v }) catch v;
        } else if (st.isIntegerVar(a.name))
            evalIntAssignVal(tmp, null, v, false, st)
        else
            v;
        temp_names.append(tmp, a.name) catch {};
        temp_vals.append(tmp, final_v) catch {};
    }

    // Shell function
    if (st.funcs.get(args[0])) |_| {
        var guard = RedirGuard{};
        if (!applyRedirs(tmp, redirs, st, &guard, true)) {
            guard.restore();
            return 1;
        }
        defer guard.restore();
        const has_temps = temp_names.items.len > 0;
        if (has_temps) {
            st.pushScope();
            for (temp_names.items, temp_vals.items) |tn, tv| {
                st.markLocal(tn);
                st.exportVar(tn, tv);
            }
        }
        const code = callFunction(args[0], args[1..], st);
        if (has_temps) st.popScope();
        return code;
    }

    // Builtin
    if (builtins.isBuiltin(args[0])) {
        // Fast path for `read`: supports optional single `IFS=...` prefix without scope/setenv overhead
        // and optional `<<< word` herestring via zero-syscall in-memory stdin buffer.
        if (std.mem.eql(u8, args[0], "read")) {
            const single_ifs_prefix = temp_names.items.len == 1 and std.mem.eql(u8, temp_names.items[0], "IFS");
            var reads_into_ifs = false;
            if (single_ifs_prefix) {
                for (args[1..]) |arg| {
                    if (std.mem.eql(u8, arg, "IFS")) {
                        reads_into_ifs = true;
                        break;
                    }
                }
            }
            if ((temp_names.items.len == 0 or (single_ifs_prefix and !reads_into_ifs))) {
                const ifs_ov: ?[]const u8 = if (single_ifs_prefix) temp_vals.items[0] else null;
                if (redirs.len == 1 and redirs[0].kind == .herestring and
                    redirs[0].fd == null and redirs[0].fd_var == null)
                {
                    const target = expandWordSingle(tmp, redirs[0].target, st);
                    const payload = std.fmt.allocPrint(tmp, "{s}\n", .{target}) catch return 1;
                    const saved_in = sys.beginStdinMem(payload);
                    const code = builtins.runBuiltinReadWithIfs(args, st, ifs_ov);
                    sys.endStdinMem(saved_in);
                    return code;
                }
                if (redirs.len == 0 and single_ifs_prefix) {
                    return builtins.runBuiltinReadWithIfs(args, st, ifs_ov);
                }
            }
        }
        var guard = RedirGuard{};
        if (!applyRedirs(tmp, redirs, st, &guard, true)) {
            guard.restore();
            return 1;
        }
        defer guard.restore();
        const has_temps = temp_names.items.len > 0;
        const posix_persist = has_temps and
            (st.varIsSet("POSIXLY_CORRECT") or (getSetOptVal(st, "posix") orelse false)) and
            (std.mem.eql(u8, args[0], "eval") or std.mem.eql(u8, args[0], ":") or
                std.mem.eql(u8, args[0], ".") or std.mem.eql(u8, args[0], "export") or
                std.mem.eql(u8, args[0], "readonly") or std.mem.eql(u8, args[0], "set") or
                std.mem.eql(u8, args[0], "shift") or std.mem.eql(u8, args[0], "unset") or
                std.mem.eql(u8, args[0], "return") or std.mem.eql(u8, args[0], "break") or
                std.mem.eql(u8, args[0], "continue") or std.mem.eql(u8, args[0], "trap"));
        if (has_temps) {
            if (posix_persist) {
                for (temp_names.items, temp_vals.items) |tn, tv| _ = st.setVarChecked(tn, tv);
            } else {
                st.pushScope();
                for (temp_names.items, temp_vals.items) |tn, tv| {
                    st.markLocal(tn);
                    st.exportVar(tn, tv);
                }
            }
        }
        const code = builtins.runBuiltin(args[0], args, decl_assigns, st);
        if (has_temps and !posix_persist) st.popScope();
        return code;
    }

    // Direct tail-exec in background/pipeline child
    if (can_exec_direct and st.traps.count() == 0 and !st.interactive) {
        sys.bbshell_reset_child_signals();
        for (temp_names.items, temp_vals.items) |tn, tv| _ = sys.setenv(tn, tv);
        var dummy = RedirGuard{};
        if (!applyRedirs(tmp, redirs, st, &dummy, false)) sys.bbshell_exit_now(1);
        const err_code = sys.execArgv(tmp, args);
        sys.bbshell_exit_now(err_code);
    }

    // External command: fast path via posix_spawn when non-interactive and no temp env prefix
    const use_job_tty = st.interactive and st.shell_pgid > 0 and sys.bbshell_isatty(0) != 0;
    if (!use_job_tty and temp_names.items.len == 0) {
        switch (trySpawnSimpleExternal(tmp, args, redirs, st, -1, -1, false, &.{})) {
            .spawned => |spid| {
                const status = sys.bbshell_waitpid(spid);
                return if (status < 0) 1 else status;
            },
            .redir_failed => return 1,
            .fallback => {},
        }
    }

    // External command via fork + execvp
    const pid = sys.bbshell_fork();
    if (pid < 0) {
        sys.writeStderr("bbshell: fork failed\n");
        return 1;
    }
    if (pid == 0) {
        if (use_job_tty) {
            const mypid = sys.bbshell_getpid();
            _ = sys.bbshell_setpgid(mypid, mypid);
            _ = sys.bbshell_tcsetpgrp(0, mypid);
        }
        sys.bbshell_reset_child_signals();
        for (temp_names.items, temp_vals.items) |tn, tv| _ = sys.setenv(tn, tv);
        var dummy = RedirGuard{};
        if (!applyRedirs(tmp, redirs, st, &dummy, false)) sys.bbshell_exit_now(1);
        const err_code = sys.execArgv(tmp, args);
        sys.bbshell_exit_now(err_code);
    }
    if (use_job_tty) {
        _ = sys.bbshell_setpgid(pid, pid);
        _ = sys.bbshell_tcsetpgrp(0, pid);
        const label = std.mem.join(tmp, " ", args) catch "";
        return waitForFgJob(st, pid, label);
    }
    const status = sys.bbshell_waitpid(pid);
    return if (status < 0) 1 else status;
}

fn execPipeline(negated: bool, cmds: []const *const ast.Cmd, merge_stderr: []const bool, st: *ShellState) i32 {
    const n = cmds.len;
    if (n == 0) return 0;
    if (n == 1) {
        const code = execCmd(st, cmds[0]);
        const ps = [_]i32{code};
        st.setPipestatus(&ps);
        return if (negated) (if (code == 0) 1 else 0) else code;
    }

    var arena = std.heap.ArenaAllocator.init(st.alloc);
    defer arena.deinit();
    const tmp = arena.allocator();

    const use_lastpipe = st.opt_lastpipe and !st.interactive;
    const use_job_tty = st.interactive and st.shell_pgid > 0 and sys.bbshell_isatty(0) != 0;
    const fork_count = if (use_lastpipe) n - 1 else n;
    const StageProc = struct {
        pid: i32,
        fixed_code: ?i32,
    };
    var stages: std.ArrayList(StageProc) = .empty;
    var pipeline_pgid: i32 = 0;
    var prev_read: i32 = -1;

    for (0..fork_count) |i| {
        const is_last = i + 1 == n;
        const merge_err = i < merge_stderr.len and merge_stderr[i];

        // Fast path A: pure builtin stage 0 without fork()
        if (!use_job_tty and !is_last and prev_read < 0 and !merge_err and cmds[i].* == .simple) {
            if (tryRunPureBuiltinPipe(tmp, cmds[i].simple, st)) |inproc| {
                stages.append(tmp, .{ .pid = 0, .fixed_code = inproc.code }) catch {};
                prev_read = inproc.rd_fd;
                continue;
            }
        }

        var pipe_fds: [2]i32 = .{ -1, -1 };
        if (!is_last) {
            pipe_fds = sys.pipe() orelse {
                if (prev_read >= 0) _ = sys.bbshell_close(prev_read);
                return 1;
            };
        }

        // Fast path B: pure external command stage via posix_spawn (no fork)
        if (!use_job_tty and !st.xtrace and !st.nounset and !st.opt_failglob and
            st.traps.count() == 0 and cmds[i].* == .simple)
        {
            const sc = cmds[i].simple;
            if (sc.assigns.len == 0 and sc.decl_assigns.len == 0 and sc.words.len > 0) {
                var all_pure = true;
                for (sc.words) |w| {
                    if (!wordIsSubshellPure(w)) {
                        all_pure = false;
                        break;
                    }
                }
                if (all_pure) {
                    for (sc.redirs) |r| {
                        if (!wordIsSubshellPure(r.target)) {
                            all_pure = false;
                            break;
                        }
                    }
                }
                if (all_pure) {
                    const args_mut = expandWords(tmp, sc.words, st);
                    if (args_mut.len > 0 and !std.mem.eql(u8, args_mut[0], "exec") and
                        !st.funcs.contains(args_mut[0]) and !builtins.isBuiltin(args_mut[0]) and
                        (!st.opt_expand_aliases or !st.aliases.contains(args_mut[0])))
                    {
                        const args_const: [][]const u8 = tmp.alloc([]const u8, args_mut.len) catch &.{};
                        if (args_const.len == args_mut.len) {
                            for (args_mut, 0..) |a, ai| args_const[ai] = a;
                        }
                        const extra_close = if (!is_last) [_]i32{pipe_fds[0]} else [_]i32{-1};
                        switch (trySpawnSimpleExternal(
                            tmp,
                            args_const,
                            sc.redirs,
                            st,
                            prev_read,
                            if (!is_last) pipe_fds[1] else -1,
                            merge_err,
                            &extra_close,
                        )) {
                            .spawned => |spid| {
                                stages.append(tmp, .{ .pid = spid, .fixed_code = null }) catch {};
                                if (prev_read >= 0) _ = sys.bbshell_close(prev_read);
                                if (!is_last) {
                                    _ = sys.bbshell_close(pipe_fds[1]);
                                    prev_read = pipe_fds[0];
                                } else {
                                    prev_read = -1;
                                }
                                continue;
                            },
                            .redir_failed => {
                                stages.append(tmp, .{ .pid = 0, .fixed_code = 1 }) catch {};
                                if (prev_read >= 0) _ = sys.bbshell_close(prev_read);
                                if (!is_last) {
                                    _ = sys.bbshell_close(pipe_fds[1]);
                                    prev_read = pipe_fds[0];
                                } else {
                                    prev_read = -1;
                                }
                                continue;
                            },
                            .fallback => {},
                        }
                    }
                }
            }
        }

        const pid = sys.bbshell_fork();
        if (pid < 0) {
            if (prev_read >= 0) _ = sys.bbshell_close(prev_read);
            if (!is_last) {
                _ = sys.bbshell_close(pipe_fds[0]);
                _ = sys.bbshell_close(pipe_fds[1]);
            }
            return 1;
        }
        if (pid == 0) {
            if (use_job_tty) {
                const mypid = sys.bbshell_getpid();
                const target_pg = if (pipeline_pgid == 0) mypid else pipeline_pgid;
                _ = sys.bbshell_setpgid(mypid, target_pg);
                if (pipeline_pgid == 0) _ = sys.bbshell_tcsetpgrp(0, target_pg);
            }
            sys.bbshell_reset_child_signals();
            sys.bbshell_close_saved_fds();
            st.interactive = false;
            st.shell_pgid = 0;
            st.subshell_level += 1;
            st.traps.clearRetainingCapacity();
            if (prev_read >= 0) {
                _ = sys.bbshell_dup2(prev_read, 0);
                _ = sys.bbshell_close(prev_read);
            }
            if (!is_last) {
                _ = sys.bbshell_close(pipe_fds[0]);
                _ = sys.bbshell_dup2(pipe_fds[1], 1);
                if (merge_err) {
                    _ = sys.bbshell_dup2(pipe_fds[1], 2);
                }
                _ = sys.bbshell_close(pipe_fds[1]);
            }
            if (cmds[i].* == .simple) st.exec_direct = true;
            const code = execCmd(st, cmds[i]);
            sys.bbshell_exit_now(code);
        }
        if (use_job_tty) {
            if (pipeline_pgid == 0) pipeline_pgid = pid;
            _ = sys.bbshell_setpgid(pid, pipeline_pgid);
            if (i == 0) _ = sys.bbshell_tcsetpgrp(0, pipeline_pgid);
        }
        stages.append(tmp, .{ .pid = pid, .fixed_code = null }) catch {};
        if (prev_read >= 0) _ = sys.bbshell_close(prev_read);
        if (!is_last) {
            _ = sys.bbshell_close(pipe_fds[1]);
            prev_read = pipe_fds[0];
        } else {
            prev_read = -1;
        }
    }

    var lastpipe_code: i32 = 0;
    if (use_lastpipe) {
        var guard = RedirGuard{};
        guard.saveFd(tmp, 0);
        if (prev_read >= 0) {
            _ = sys.bbshell_dup2(prev_read, 0);
            _ = sys.bbshell_close(prev_read);
            prev_read = -1;
        }
        lastpipe_code = execCmd(st, cmds[n - 1]);
        guard.restore();
    }

    var codes: std.ArrayList(i32) = .empty;
    if (use_job_tty and pipeline_pgid > 0) {
        var stopped = false;
        var stop_code: i32 = 146;
        for (stages.items) |sp| {
            if (sp.fixed_code) |fc| {
                codes.append(tmp, fc) catch {};
                continue;
            }
            var kind: i32 = 0;
            var code: i32 = 0;
            const r = sys.bbshell_waitpid_opts(sp.pid, 0, 1, &kind, &code);
            if (r < 0) {
                codes.append(tmp, 1) catch {};
            } else if (kind == 3) {
                stopped = true;
                stop_code = code;
                break;
            } else {
                codes.append(tmp, code) catch {};
            }
        }
        if (st.shell_pgid > 0) _ = sys.bbshell_tcsetpgrp(0, st.shell_pgid);
        if (stopped) {
            var label: std.ArrayList(u8) = .empty;
            if (negated) label.appendSlice(tmp, "! ") catch {};
            for (cmds, 0..) |c, li| {
                if (li > 0) label.appendSlice(tmp, " | ") catch {};
                label.appendSlice(tmp, formatCmdInline(tmp, c, 0)) catch {};
            }
            const jid = st.addJob(pipeline_pgid, label.items, .stopped);
            var buf: [64]u8 = undefined;
            const hdr = std.fmt.bufPrint(&buf, "\n[{d}]+  Stopped  ", .{jid}) catch "\nStopped  ";
            sys.writeStderr(hdr);
            sys.writeStderr(label.items);
            sys.writeStderr("\n");
            return stop_code;
        }
    } else {
        for (stages.items) |sp| {
            if (sp.fixed_code) |fc| {
                codes.append(tmp, fc) catch {};
            } else {
                const s = sys.bbshell_waitpid(sp.pid);
                codes.append(tmp, if (s < 0) 1 else s) catch {};
            }
        }
    }
    if (use_lastpipe) codes.append(tmp, lastpipe_code) catch {};
    st.setPipestatus(codes.items);

    const result_code: i32 = if (st.pipefail) blk: {
        var pf: i32 = 0;
        for (codes.items) |c| if (c != 0) {
            pf = c;
        };
        break :blk pf;
    } else if (codes.items.len > 0) codes.items[codes.items.len - 1] else 0;

    return if (negated) (if (result_code == 0) 1 else 0) else result_code;
}

fn execCoproc(name: []const u8, body: *const ast.Cmd, st: *ShellState) i32 {
    const p_in = sys.pipe() orelse {
        sys.writeStderr("bbshell: coproc: pipe failed\n");
        return 1;
    };
    const p_out = sys.pipe() orelse {
        _ = sys.bbshell_close(p_in[0]);
        _ = sys.bbshell_close(p_in[1]);
        sys.writeStderr("bbshell: coproc: pipe failed\n");
        return 1;
    };
    const pid = sys.bbshell_fork();
    if (pid < 0) {
        _ = sys.bbshell_close(p_in[0]);
        _ = sys.bbshell_close(p_in[1]);
        _ = sys.bbshell_close(p_out[0]);
        _ = sys.bbshell_close(p_out[1]);
        sys.writeStderr("bbshell: coproc: fork failed\n");
        return 1;
    }
    if (pid == 0) {
        sys.bbshell_reset_child_signals();
        st.interactive = false;
        st.shell_pgid = 0;
        st.subshell_level += 1;
        st.traps.clearRetainingCapacity();
        _ = sys.bbshell_close(p_in[1]);
        _ = sys.bbshell_close(p_out[0]);
        if (p_in[0] != 0) {
            _ = sys.bbshell_dup2(p_in[0], 0);
            _ = sys.bbshell_close(p_in[0]);
        }
        if (p_out[1] != 1) {
            _ = sys.bbshell_dup2(p_out[1], 1);
            _ = sys.bbshell_close(p_out[1]);
        }
        const c = execCmd(st, body);
        const fc = if (st.should_exit) st.exit_code else c;
        builtins.runExitTrap(st);
        sys.bbshell_exit_now(fc);
    }
    _ = sys.bbshell_close(p_in[0]);
    _ = sys.bbshell_close(p_out[1]);
    sys.bbshell_set_nosigpipe(p_in[1]);
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const s1 = std.fmt.bufPrint(&b1, "{d}", .{p_out[0]}) catch "0";
    const s2 = std.fmt.bufPrint(&b2, "{d}", .{p_in[1]}) catch "0";
    const fds_arr = [_][]const u8{ s1, s2 };
    _ = st.setIndexedArray(name, &fds_arr);
    var pvar_buf: [256]u8 = undefined;
    const pid_var = std.fmt.bufPrint(&pvar_buf, "{s}_PID", .{name}) catch "COPROC_PID";
    var pb: [32]u8 = undefined;
    const pid_s = std.fmt.bufPrint(&pb, "{d}", .{pid}) catch "0";
    st.setVar(pid_var, pid_s);
    st.last_bg_pid = pid;
    var jbuf: [256]u8 = undefined;
    const jlabel = std.fmt.bufPrint(&jbuf, "coproc {s}", .{name}) catch "coproc";
    _ = st.addJob(pid, jlabel, .running);
    return 0;
}

pub fn execCmd(st: *ShellState, cmd: *const ast.Cmd) i32 {
    if (st.stopping()) return st.last_status;
    builtins.runPendingSignalTraps(st);
    if (st.stopping()) return st.last_status;

    var check_errexit = false;
    const code: i32 = switch (cmd.*) {
        .empty => 0,
        .simple => |sc| blk: {
            st.lineno = sc.line;
            builtins.runDebugTrap(st);
            check_errexit = true;
            break :blk execSimple(sc.assigns, sc.words, sc.decl_assigns, sc.redirs, st);
        },
        .pipeline => |pl| blk: {
            if (pl.negated) {
                st.in_cond_depth += 1;
                const c = execPipeline(pl.negated, pl.cmds, pl.merge_stderr, st);
                st.in_cond_depth -= 1;
                break :blk c;
            }
            check_errexit = true;
            break :blk execPipeline(pl.negated, pl.cmds, pl.merge_stderr, st);
        },
        .list => |l| blk: {
            const first_is_cond = l.rest.len > 0 and (l.rest[0].op == .and_op or l.rest[0].op == .or_op);
            if (first_is_cond) st.in_cond_depth += 1;
            var cur = execCmd(st, l.first);
            if (first_is_cond) st.in_cond_depth -= 1;
            st.last_status = cur;
            for (l.rest, 0..) |item, idx| {
                if (st.stopping()) break;
                const next_is_cond = idx + 1 < l.rest.len and (l.rest[idx + 1].op == .and_op or l.rest[idx + 1].op == .or_op);
                switch (item.op) {
                    .seq => {
                        if (next_is_cond) st.in_cond_depth += 1;
                        cur = execCmd(st, item.cmd);
                        if (next_is_cond) st.in_cond_depth -= 1;
                        st.last_status = cur;
                    },
                    .and_op => if (cur == 0) {
                        if (next_is_cond) st.in_cond_depth += 1;
                        cur = execCmd(st, item.cmd);
                        if (next_is_cond) st.in_cond_depth -= 1;
                        st.last_status = cur;
                    },
                    .or_op => if (cur != 0) {
                        if (next_is_cond) st.in_cond_depth += 1;
                        cur = execCmd(st, item.cmd);
                        if (next_is_cond) st.in_cond_depth -= 1;
                        st.last_status = cur;
                    },
                }
            }
            break :blk cur;
        },
        .background => |bg_cmd| blk: {
            const pid = sys.bbshell_fork();
            if (pid < 0) {
                sys.writeStderr("bbshell: fork failed\n");
                break :blk 1;
            }
            if (pid == 0) {
                const mypid = sys.bbshell_getpid();
                _ = sys.bbshell_setpgid(mypid, mypid);
                sys.bbshell_reset_child_signals();
                sys.bbshell_close_saved_fds();
                st.interactive = false;
                st.shell_pgid = 0;
                st.traps.clearRetainingCapacity();
                if (bg_cmd.* == .simple) st.exec_direct = true;
                const c = execCmd(st, bg_cmd);
                const fc = if (st.should_exit) st.exit_code else c;
                builtins.runExitTrap(st);
                sys.bbshell_exit_now(fc);
            }
            _ = sys.bbshell_setpgid(pid, pid);
            st.last_bg_pid = pid;
            const jid = st.addJob(pid, "job", .running);
            if (st.interactive) {
                var buf: [64]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "[{d}] {d}\n", .{ jid, pid }) catch "";
                sys.writeStderr(msg);
            }
            break :blk 0;
        },
        .time_cmd => |tc| blk: {
            const t0 = sys.bbshell_time_ms();
            const c = execCmd(st, tc.cmd);
            const t1 = sys.bbshell_time_ms();
            const elapsed = if (t1 >= t0) t1 - t0 else 0;
            const secs = @divTrunc(elapsed, 1000);
            const ms = @rem(elapsed, 1000);
            var buf: [128]u8 = undefined;
            const msg = if (tc.posix)
                (std.fmt.bufPrint(&buf, "real {d}.{d:0>2}\nuser 0.00\nsys 0.00\n", .{ secs, @divTrunc(ms, 10) }) catch "")
            else
                (std.fmt.bufPrint(&buf, "\nreal\t{d}m{d}.{d:0>3}s\nuser\t0m0.000s\nsys\t0m0.000s\n", .{ @divTrunc(secs, 60), @rem(secs, 60), ms }) catch "");
            sys.writeStderr(msg);
            break :blk c;
        },
        .subshell => |sub| blk: {
            check_errexit = true;
            const pid = sys.bbshell_fork();
            if (pid < 0) break :blk 1;
            if (pid == 0) {
                sys.bbshell_reset_child_signals();
                sys.bbshell_close_saved_fds();
                st.interactive = false;
                st.shell_pgid = 0;
                st.subshell_level += 1;
                st.traps.clearRetainingCapacity();
                var arena = std.heap.ArenaAllocator.init(st.alloc);
                defer arena.deinit();
                var dummy = RedirGuard{};
                if (!applyRedirs(arena.allocator(), sub.redirs, st, &dummy, false)) sys.bbshell_exit_now(1);
                const c = execCmd(st, sub.body);
                const fc = if (st.should_exit) st.exit_code else c;
                builtins.runExitTrap(st);
                sys.bbshell_exit_now(fc);
            }
            const s = sys.bbshell_waitpid(pid);
            break :blk if (s < 0) 1 else s;
        },
        .group => |g| blk: {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            var guard = RedirGuard{};
            if (!applyRedirs(arena.allocator(), g.redirs, st, &guard, true)) {
                guard.restore();
                check_errexit = true;
                break :blk 1;
            }
            defer guard.restore();
            break :blk execCmd(st, g.body);
        },
        .if_cmd => |ic| blk: {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            var guard = RedirGuard{};
            if (!applyRedirs(arena.allocator(), ic.redirs, st, &guard, true)) {
                guard.restore();
                check_errexit = true;
                break :blk 1;
            }
            defer guard.restore();
            var matched = false;
            var res: i32 = 0;
            for (ic.branches) |br| {
                st.in_cond_depth += 1;
                const c = execCmd(st, br.cond);
                st.in_cond_depth -= 1;
                st.last_status = c;
                if (st.stopping()) {
                    res = c;
                    matched = true;
                    break;
                }
                if (c == 0) {
                    res = execCmd(st, br.body);
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                if (ic.else_body) |eb| res = execCmd(st, eb);
            }
            break :blk res;
        },
        .while_cmd => |wc| blk: {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            var guard = RedirGuard{};
            if (!applyRedirs(arena.allocator(), wc.redirs, st, &guard, true)) {
                guard.restore();
                check_errexit = true;
                break :blk 1;
            }
            defer guard.restore();
            st.loop_depth += 1;
            defer st.loop_depth -= 1;
            var res: i32 = 0;
            while (true) {
                st.in_cond_depth += 1;
                const c = execCmd(st, wc.cond);
                st.in_cond_depth -= 1;
                if (st.should_exit or st.should_return) {
                    res = c;
                    break;
                }
                const keep = if (wc.until) c != 0 else c == 0;
                if (!keep) break;
                res = execCmd(st, wc.body);
                st.last_status = res;
                if (st.should_exit or st.should_return) break;
                if (st.break_count > 0) {
                    st.break_count -= 1;
                    break;
                }
                if (st.continue_count > 0) {
                    st.continue_count -= 1;
                    if (st.continue_count > 0) break;
                    continue;
                }
            }
            break :blk res;
        },
        .select_cmd => |sc| blk: {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            const tmp = arena.allocator();
            var guard = RedirGuard{};
            if (!applyRedirs(tmp, sc.redirs, st, &guard, true)) {
                guard.restore();
                check_errexit = true;
                break :blk 1;
            }
            defer guard.restore();
            const items: []const []const u8 = if (sc.words) |ws| expandWords(tmp, ws, st) else st.positional.items;
            if (items.len == 0) break :blk 0;
            st.loop_depth += 1;
            defer st.loop_depth -= 1;
            var res: i32 = 0;
            var print_menu = true;
            while (true) {
                if (print_menu) {
                    for (items, 0..) |it, mi| {
                        var nbuf: [32]u8 = undefined;
                        const ns = std.fmt.bufPrint(&nbuf, "{d}) ", .{mi + 1}) catch "";
                        sys.writeStderr(ns);
                        sys.writeStderr(it);
                        sys.writeStderr("\n");
                    }
                    print_menu = false;
                }
                const ps3 = st.getVarAlloc(tmp, "PS3") orelse "#? ";
                sys.writeStderr(ps3);
                var line: std.ArrayList(u8) = .empty;
                var eof = false;
                while (true) {
                    const r = sys.bbshell_read_byte_timeout(0, -1);
                    if (r < 0) {
                        eof = true;
                        break;
                    }
                    const b: u8 = @intCast(r & 255);
                    if (b == '\n') break;
                    if (b != '\r') line.append(tmp, b) catch {};
                }
                if (eof and line.items.len == 0) break;
                st.setVar("REPLY", line.items);
                const trimmed = std.mem.trim(u8, line.items, " \t\n\r");
                if (trimmed.len == 0) {
                    print_menu = true;
                    continue;
                }
                const chosen: []const u8 = if (std.fmt.parseInt(usize, trimmed, 10)) |n|
                    (if (n >= 1 and n <= items.len) items[n - 1] else "")
                else |_|
                    "";
                st.setVar(sc.var_name, chosen);
                res = execCmd(st, sc.body);
                st.last_status = res;
                if (st.should_exit or st.should_return) break;
                if (st.break_count > 0) {
                    st.break_count -= 1;
                    break;
                }
                if (st.continue_count > 0) {
                    st.continue_count -= 1;
                    if (st.continue_count > 0) break;
                    continue;
                }
            }
            break :blk res;
        },
        .for_cmd => |fc| blk: {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            const tmp = arena.allocator();
            var guard = RedirGuard{};
            if (!applyRedirs(tmp, fc.redirs, st, &guard, true)) {
                guard.restore();
                check_errexit = true;
                break :blk 1;
            }
            defer guard.restore();
            const items: []const []const u8 = if (fc.words) |ws| expandWords(tmp, ws, st) else st.positional.items;
            st.loop_depth += 1;
            defer st.loop_depth -= 1;
            var res: i32 = 0;
            for (items) |item| {
                st.setVar(fc.var_name, item);
                res = execCmd(st, fc.body);
                st.last_status = res;
                if (st.should_exit or st.should_return) break;
                if (st.break_count > 0) {
                    st.break_count -= 1;
                    break;
                }
                if (st.continue_count > 0) {
                    st.continue_count -= 1;
                    if (st.continue_count > 0) break;
                    continue;
                }
            }
            break :blk res;
        },
        .for_arith => |fa| blk: {
            var arena = std.heap.ArenaAllocator.init(st.alloc);
            defer arena.deinit();
            var guard = RedirGuard{};
            if (!applyRedirs(arena.allocator(), fa.redirs, st, &guard, true)) {
                guard.restore();
                check_errexit = true;
                break :blk 1;
            }
            defer guard.restore();
            var arith_err = false;
            if (std.mem.trim(u8, fa.init, " \t\n\r").len > 0) {
                _ = evalArithWord(fa.init, st) catch {
                    sys.writeStderr("bbshell: arithmetic error\n");
                    arith_err = true;
                    check_errexit = true;
                };
            }
            st.loop_depth += 1;
            defer st.loop_depth -= 1;
            var res: i32 = if (arith_err) 1 else 0;
            while (!arith_err) {
                const keep = if (std.mem.trim(u8, fa.cond, " \t\n\r").len == 0) true else blk2: {
                    const cv = evalArithWord(fa.cond, st) catch {
                        sys.writeStderr("bbshell: arithmetic error\n");
                        arith_err = true;
                        check_errexit = true;
                        res = 1;
                        break :blk2 false;
                    };
                    break :blk2 cv != 0;
                };
                if (!keep) break;
                res = execCmd(st, fa.body);
                st.last_status = res;
                if (st.should_exit or st.should_return) break;
                if (st.break_count > 0) {
                    st.break_count -= 1;
                    break;
                }
                if (st.continue_count > 0) {
                    st.continue_count -= 1;
                    if (st.continue_count > 0) break;
                }
                if (std.mem.trim(u8, fa.step, " \t\n\r").len > 0) {
                    _ = evalArithWord(fa.step, st) catch {
                        sys.writeStderr("bbshell: arithmetic error\n");
                        check_errexit = true;
                        res = 1;
                        break;
                    };
                }
            }
            break :blk res;
        },
        .arith_cmd => |ac| blk: {
            st.lineno = ac.line;
            builtins.runDebugTrap(st);
            check_errexit = true;
            if (ac.redirs.len == 0) {
                const v = evalArithWord(ac.expr, st) catch {
                    sys.writeStderr("bbshell: arithmetic error\n");
                    break :blk 1;
                };
                break :blk if (v != 0) 0 else 1;
            }
            var sa: state_mod.StackArena(1024) = .{};
            sa.init(st.alloc);
            defer sa.deinit();
            var guard = RedirGuard{};
            if (!applyRedirs(sa.allocator(), ac.redirs, st, &guard, true)) {
                guard.restore();
                break :blk 1;
            }
            defer guard.restore();
            const v = evalArithWord(ac.expr, st) catch {
                sys.writeStderr("bbshell: arithmetic error\n");
                break :blk 1;
            };
            break :blk if (v != 0) 0 else 1;
        },
        .cond_cmd => |cc| blk: {
            st.lineno = cc.line;
            builtins.runDebugTrap(st);
            check_errexit = true;
            var sa: state_mod.StackArena(1024) = .{};
            sa.init(st.alloc);
            defer sa.deinit();
            const tmp = sa.allocator();
            var guard = RedirGuard{};
            if (cc.redirs.len > 0) {
                if (!applyRedirs(tmp, cc.redirs, st, &guard, true)) {
                    guard.restore();
                    break :blk 1;
                }
            }
            defer guard.restore();
            break :blk evalCondExpr(tmp, cc.expr, st);
        },
        .case_cmd => |cc| blk: {
            var sa: state_mod.StackArena(1024) = .{};
            sa.init(st.alloc);
            defer sa.deinit();
            const tmp = sa.allocator();
            var guard = RedirGuard{};
            if (cc.redirs.len > 0) {
                if (!applyRedirs(tmp, cc.redirs, st, &guard, true)) {
                    guard.restore();
                    check_errexit = true;
                    break :blk 1;
                }
            }
            defer guard.restore();
            const subject = expandWordSingle(tmp, cc.word, st);
            var res: i32 = 0;
            var fallthrough = false;
            const mopts: pattern.MatchOpts = .{ .nocase = st.opt_nocasematch, .extglob = st.opt_extglob };
            for (cc.arms) |arm| {
                var hit = fallthrough;
                if (!hit) {
                    for (arm.patterns) |pat_w| {
                        const pat = expandWordPattern(tmp, pat_w, st);
                        if (pattern.matchPatternWith(pat, subject, mopts)) {
                            hit = true;
                            break;
                        }
                    }
                }
                if (hit) {
                    res = execCmd(st, arm.body);
                    st.last_status = res;
                    if (st.stopping()) break;
                    switch (arm.term) {
                        .brk => break,
                        .fallthrough => fallthrough = true,
                        .continue_test => fallthrough = false,
                    }
                }
            }
            break :blk res;
        },
        .func_def => |fd| blk: {
            if (st.funcs.getPtr(fd.name)) |vp| {
                vp.* = fd.body;
            } else {
                const k = st.alloc.dupe(u8, fd.name) catch break :blk 1;
                st.funcs.put(k, fd.body) catch {
                    st.alloc.free(k);
                    break :blk 1;
                };
            }
            st.current_ast_defined_func = true;
            break :blk 0;
        },
        .coproc_cmd => |cp| execCoproc(cp.name, cp.body, st),
    };

    st.last_status = code;
    if (check_errexit and code != 0 and st.in_cond_depth == 0) {
        builtins.runErrTrap(st);
        if (st.errexit and !st.should_exit) {
            st.should_exit = true;
            st.exit_code = code;
        }
    }
    builtins.runPendingSignalTraps(st);
    return code;
}

// =========================================================================
// Script Evaluators
// =========================================================================

fn endsWithLineCont(s: []const u8) bool {
    const n = s.len;
    if (n < 2 or s[n - 1] != '\n' or s[n - 2] != '\\') return false;
    var count: usize = 0;
    var i = n - 1;
    while (i > 0 and s[i - 1] == '\\') : (i -= 1) count += 1;
    return (count & 1) == 1;
}

pub fn evalScriptStreaming(st: *ShellState, src: []const u8) i32 {
    if (st.noexec) return evalStr(st, src);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(st.alloc);
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| lines.append(st.alloc, raw) catch {};

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(st.alloc);
    var chunk_start_line: u64 = 1;
    var last: i32 = st.last_status;

    var li: usize = 0;
    while (li < lines.items.len) {
        const cur_line: u64 = @intCast(li + 1);
        const line = lines.items[li];
        const is_last = li + 1 == lines.items.len;
        if (buf.items.len == 0) {
            const tr = std.mem.trim(u8, line, " \t\r");
            if (tr.len == 0 or tr[0] == '#') {
                li += 1;
                continue;
            }
            chunk_start_line = cur_line;
        }
        buf.appendSlice(st.alloc, line) catch {};
        buf.append(st.alloc, '\n') catch {};
        li += 1;

        if (!is_last and endsWithLineCont(buf.items)) continue;

        var cmd_arena = std.heap.ArenaAllocator.init(st.alloc);
        const expanded: []const u8 = if (st.opt_expand_aliases and st.aliases.count() > 0)
            alias.expand(cmd_arena.allocator(), buf.items, &st.aliases)
        else
            cmd_arena.allocator().dupe(u8, buf.items) catch "";

        var lex_err = lexer.LexErrorInfo{};
        var parse_err = parser.ParseErrorInfo{};
        if (parser.parseFromLine(cmd_arena.allocator(), expanded, chunk_start_line, !is_last, &lex_err, &parse_err)) |cmd| {
            buf.clearRetainingCapacity();
            const saved_ast_def = st.current_ast_defined_func;
            st.current_ast_defined_func = false;
            last = execCmd(st, cmd);
            const defined_func = st.current_ast_defined_func;
            st.current_ast_defined_func = saved_ast_def;
            if (defined_func) {
                st.retainAstArena(cmd_arena);
            } else {
                cmd_arena.deinit();
            }
            if (st.should_exit or st.should_return) {
                return if (st.should_exit) st.exit_code else last;
            }
        } else |err| {
            cmd_arena.deinit();
            if (err == error.Incomplete and !is_last) continue;
            sys.writeStderr("bbshell: syntax error: ");
            sys.writeStderr(if (lex_err.msg.len > 0) lex_err.msg else parse_err.msg);
            sys.writeStderr("\n");
            st.last_status = 2;
            return 2;
        }
    }

    if (std.mem.trim(u8, buf.items, " \t\r\n").len > 0) {
        var cmd_arena = std.heap.ArenaAllocator.init(st.alloc);
        const expanded: []const u8 = if (st.opt_expand_aliases and st.aliases.count() > 0)
            alias.expand(cmd_arena.allocator(), buf.items, &st.aliases)
        else
            cmd_arena.allocator().dupe(u8, buf.items) catch "";
        var lex_err = lexer.LexErrorInfo{};
        var parse_err = parser.ParseErrorInfo{};
        const cmd = parser.parseFromLine(cmd_arena.allocator(), expanded, chunk_start_line, false, &lex_err, &parse_err) catch {
            cmd_arena.deinit();
            sys.writeStderr("bbshell: syntax error: ");
            sys.writeStderr(if (lex_err.msg.len > 0) lex_err.msg else parse_err.msg);
            sys.writeStderr("\n");
            st.last_status = 2;
            return 2;
        };
        const saved_ast_def = st.current_ast_defined_func;
        st.current_ast_defined_func = false;
        last = execCmd(st, cmd);
        const defined_func = st.current_ast_defined_func;
        st.current_ast_defined_func = saved_ast_def;
        if (defined_func) {
            st.retainAstArena(cmd_arena);
        } else {
            cmd_arena.deinit();
        }
    }
    return last;
}

pub fn evalStr(st: *ShellState, src: []const u8) i32 {
    var cmd_arena = std.heap.ArenaAllocator.init(st.alloc);
    const expanded: []const u8 = if (st.opt_expand_aliases and st.aliases.count() > 0)
        alias.expand(cmd_arena.allocator(), src, &st.aliases)
    else
        cmd_arena.allocator().dupe(u8, src) catch "";

    var lex_err = lexer.LexErrorInfo{};
    var parse_err = parser.ParseErrorInfo{};
    const cmd = parser.parseFromLine(cmd_arena.allocator(), expanded, 1, false, &lex_err, &parse_err) catch {
        cmd_arena.deinit();
        sys.writeStderr("bbshell: syntax error: ");
        sys.writeStderr(if (lex_err.msg.len > 0) lex_err.msg else parse_err.msg);
        sys.writeStderr("\n");
        st.last_status = 2;
        return 2;
    };
    if (st.noexec) {
        cmd_arena.deinit();
        return 0;
    }
    const saved_ast_def = st.current_ast_defined_func;
    st.current_ast_defined_func = false;
    const rc = execCmd(st, cmd);
    const defined_func = st.current_ast_defined_func;
    st.current_ast_defined_func = saved_ast_def;
    if (defined_func) {
        st.retainAstArena(cmd_arena);
    } else {
        cmd_arena.deinit();
    }
    return rc;
}
