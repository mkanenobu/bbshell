const std = @import("std");
const builtin = @import("builtin");
const ast = @import("ast.zig");
const state_mod = @import("state.zig");
const sys = @import("sys.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const alias = @import("alias.zig");
const readline = @import("readline.zig");
const exec = @import("exec.zig");

fn endsWithUnescapedBackslash(s: []const u8) bool {
    const n = s.len;
    if (n == 0 or s[n - 1] != '\\') return false;
    var count: usize = 0;
    var i = n;
    while (i > 0 and s[i - 1] == '\\') {
        count += 1;
        i -= 1;
    }
    return (count & 1) == 1;
}

const StartupOpts = struct {
    is_login: bool = false,
    force_interactive: bool = false,
    load_rc: bool = true,
    load_profile: bool = true,
    custom_rc: ?[]const u8 = null,
};

fn sourceIfReadable(path: []const u8, st: *state_mod.ShellState) bool {
    if (path.len > 0 and sys.statTest(path, 1) and sys.statTest(path, 3)) {
        _ = exec.sourceFile(path, st);
        return true;
    }
    return false;
}

fn sourceHomeFile(st: *state_mod.ShellState, home: []const u8, rel: []const u8) bool {
    const path = std.fmt.allocPrint(st.alloc, "{s}/{s}", .{ home, rel }) catch return false;
    defer st.alloc.free(path);
    return sourceIfReadable(path, st);
}

fn initInteractiveDefaults(st: *state_mod.ShellState) void {
    st.opt_expand_aliases = true;
    st.seto_extra.put("emacs", true) catch {};
    st.seto_extra.put("monitor", true) catch {};
    st.seto_extra.put("history", true) catch {};
    st.seto_extra.put("histexpand", true) catch {};

    if (st.getVarAlloc(st.alloc, "PS1")) |v| {
        st.alloc.free(v);
    } else {
        st.setVar("PS1", "bbshell$ ");
    }
    if (st.getVarAlloc(st.alloc, "PS2")) |v| {
        st.alloc.free(v);
    } else {
        st.setVar("PS2", "> ");
    }

    // Load GNU Readline init file ($INPUTRC -> ~/.inputrc -> /etc/inputrc)
    var loaded_inputrc = false;
    if (st.getVarAlloc(st.alloc, "INPUTRC")) |irc| {
        defer st.alloc.free(irc);
        if (irc.len > 0) {
            loaded_inputrc = exec.loadInputrcFile(irc, st);
        }
    }
    if (!loaded_inputrc) {
        if (st.getVarAlloc(st.alloc, "HOME")) |home| {
            defer st.alloc.free(home);
            const path = std.fmt.allocPrint(st.alloc, "{s}/.inputrc", .{home}) catch "";
            defer if (path.len > 0) st.alloc.free(path);
            if (path.len > 0) {
                loaded_inputrc = exec.loadInputrcFile(path, st);
            }
        }
    }
    if (!loaded_inputrc) {
        _ = exec.loadInputrcFile("/etc/inputrc", st);
    }
}

fn loadStartupFiles(st: *state_mod.ShellState, opts: StartupOpts) void {
    st.shopt_extra.put("login_shell", opts.is_login) catch {};
    if (st.interactive) {
        initInteractiveDefaults(st);
    }
    if (opts.is_login) {
        if (opts.load_profile) {
            _ = sourceIfReadable("/etc/profile", st);
            if (st.should_exit) return;
            if (st.getVarAlloc(st.alloc, "HOME")) |home| {
                defer st.alloc.free(home);
                if (!sourceHomeFile(st, home, ".bash_profile")) {
                    if (!sourceHomeFile(st, home, ".bash_login")) {
                        _ = sourceHomeFile(st, home, ".profile");
                    }
                }
            }
        }
        return;
    }
    if (st.interactive) {
        if (opts.load_rc) {
            if (opts.custom_rc) |p| {
                _ = sourceIfReadable(p, st);
            } else {
                _ = sourceIfReadable("/etc/bashrc", st);
                if (st.should_exit) return;
                if (st.getVarAlloc(st.alloc, "HOME")) |home| {
                    defer st.alloc.free(home);
                    _ = sourceHomeFile(st, home, ".bashrc");
                    if (st.should_exit) return;
                    _ = sourceHomeFile(st, home, ".bbshellrc");
                }
            }
        }
        return;
    }
    if (st.getVarAlloc(st.alloc, "BASH_ENV")) |be| {
        defer st.alloc.free(be);
        if (be.len > 0) {
            _ = sourceIfReadable(be, st);
        }
    }
}

fn runLogoutFiles(st: *state_mod.ShellState, opts: StartupOpts) void {
    if (opts.is_login and opts.load_profile) {
        if (st.getVarAlloc(st.alloc, "HOME")) |home| {
            defer st.alloc.free(home);
            _ = sourceHomeFile(st, home, ".bash_logout");
        }
        _ = sourceIfReadable("/etc/bash.bash_logout", st);
    }
}

fn defaultHistfile(alloc: std.mem.Allocator, st: *state_mod.ShellState) []u8 {
    if (st.getVarAlloc(alloc, "HISTFILE")) |hf| {
        return hf;
    }
    if (st.getVarAlloc(alloc, "HOME")) |home| {
        defer alloc.free(home);
        return std.fmt.allocPrint(alloc, "{s}/.bbshell_history", .{home}) catch &.{};
    }
    return &.{};
}

fn parseOctalEscape(s: []const u8, start: usize) struct { byte: u8, count: usize } {
    var val: u32 = 0;
    var count: usize = 0;
    while (count < 3 and start + count < s.len) {
        const c = s[start + count];
        if (c >= '0' and c <= '7') {
            val = val * 8 + @as(u32, c - '0');
            count += 1;
        } else {
            break;
        }
    }
    return .{ .byte = @intCast(val & 255), .count = count };
}

fn formatPromptDir(alloc: std.mem.Allocator, cwd: []const u8, home: []const u8, basename_only: bool) []u8 {
    const is_home_prefix = home.len > 0 and (std.mem.eql(u8, cwd, home) or
        (cwd.len > home.len and std.mem.startsWith(u8, cwd, home) and cwd[home.len] == '/'));
    const display: []u8 = if (is_home_prefix)
        (if (cwd.len > home.len)
            (std.fmt.allocPrint(alloc, "~{s}", .{cwd[home.len..]}) catch &.{})
        else
            (alloc.dupe(u8, "~") catch &.{}))
    else
        (alloc.dupe(u8, cwd) catch &.{});

    if (!basename_only or std.mem.eql(u8, display, "~") or std.mem.eql(u8, display, "/")) {
        return display;
    }
    if (std.mem.lastIndexOfScalar(u8, display, '/')) |last_slash| {
        if (last_slash + 1 < display.len) {
            const base: []u8 = alloc.dupe(u8, display[last_slash + 1 ..]) catch &.{};
            alloc.free(display);
            return base;
        }
    }
    return display;
}

/// Expands bash PS1/PS2 backslash escapes (`\u`, `\h`, `\H`, `\w`, `\W`, `\$`, `\[`, `\]`, `\e`, `\033`, `\n`)
/// and optional `promptvars` (`$VAR`, `$(...)`).
fn expandPrompt(alloc: std.mem.Allocator, raw: []const u8, st: *state_mod.ShellState) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const n = raw.len;
    while (i < n) {
        const c = raw[i];
        if (c == '\\' and i + 1 < n) {
            const next = raw[i + 1];
            if (next == 'u') {
                const u = st.getVarAlloc(alloc, "USER");
                defer if (u) |v| alloc.free(v);
                out.appendSlice(alloc, u orelse "user") catch {};
                i += 2;
            } else if (next == 'h') {
                const host = sys.gethostnameStr(alloc);
                defer if (host.len > 0) alloc.free(host);
                const dot = std.mem.indexOfScalar(u8, host, '.') orelse host.len;
                out.appendSlice(alloc, host[0..dot]) catch {};
                i += 2;
            } else if (next == 'H') {
                const host = sys.gethostnameStr(alloc);
                defer if (host.len > 0) alloc.free(host);
                out.appendSlice(alloc, host) catch {};
                i += 2;
            } else if (next == 'w' or next == 'W') {
                const cwd = st.getVarAlloc(alloc, "PWD") orelse sys.getcwdStr(alloc);
                defer if (cwd.len > 0) alloc.free(cwd);
                const home_opt = st.getVarAlloc(alloc, "HOME");
                defer if (home_opt) |h| alloc.free(h);
                const dir = formatPromptDir(alloc, cwd, home_opt orelse "", next == 'W');
                defer if (dir.len > 0) alloc.free(dir);
                out.appendSlice(alloc, dir) catch {};
                i += 2;
            } else if (next == '$') {
                out.append(alloc, if (sys.bbshell_geteuid() == 0) '#' else '$') catch {};
                i += 2;
            } else if (next == '[') {
                out.append(alloc, 1) catch {};
                i += 2;
            } else if (next == ']') {
                out.append(alloc, 2) catch {};
                i += 2;
            } else if (next == 'e') {
                out.append(alloc, 27) catch {};
                i += 2;
            } else if (next == 'n') {
                out.append(alloc, '\n') catch {};
                i += 2;
            } else if (next == 'r') {
                out.append(alloc, '\r') catch {};
                i += 2;
            } else if (next == 'a') {
                out.append(alloc, 7) catch {};
                i += 2;
            } else if (next == '\\') {
                out.append(alloc, '\\') catch {};
                i += 2;
            } else if (next == 's') {
                out.appendSlice(alloc, "bbshell") catch {};
                i += 2;
            } else if (next == 'D' and i + 2 < n and raw[i + 2] == '{') {
                const rest = raw[i + 3 ..];
                if (std.mem.indexOfScalar(u8, rest, '}')) |close| {
                    const dfmt = rest[0..close];
                    const formatted = sys.strftimeStr(alloc, dfmt);
                    defer if (formatted.len > 0) alloc.free(formatted);
                    out.appendSlice(alloc, formatted) catch {};
                    i = i + 3 + close + 1;
                } else {
                    out.appendSlice(alloc, "\\D") catch {};
                    i += 2;
                }
            } else if (next >= '0' and next <= '7') {
                const oct = parseOctalEscape(raw, i + 1);
                out.append(alloc, oct.byte) catch {};
                i = i + 1 + oct.count;
            } else {
                out.append(alloc, '\\') catch {};
                out.append(alloc, next) catch {};
                i += 2;
            }
        } else {
            out.append(alloc, c) catch {};
            i += 1;
        }
    }
    const stage1: []u8 = out.toOwnedSlice(alloc) catch &.{};
    const pvars = st.shopt_extra.get("promptvars") orelse true;
    if (pvars and std.mem.indexOfScalar(u8, stage1, '$') != null) {
        const saved = st.last_status;
        const expanded = exec.expandPromptVars(alloc, stage1, st);
        st.last_status = saved;
        if (stage1.len > 0) alloc.free(stage1);
        return expanded;
    }
    return stage1;
}

fn parseHistsize(st: *state_mod.ShellState) usize {
    const raw = st.getVarAlloc(st.alloc, "HISTSIZE") orelse return 1000;
    defer st.alloc.free(raw);
    return std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10) catch 1000;
}

fn syncStateHistoryFromEditor(st: *state_mod.ShellState, ed: *const readline.Editor) void {
    for (st.history.items) |old| {
        if (old.len > 0) st.alloc.free(old);
    }
    st.history.clearRetainingCapacity();
    const entries = ed.historyEntries(st.alloc);
    defer if (entries.len > 0) st.alloc.free(entries);
    for (entries) |e| {
        st.history.append(st.alloc, e) catch {};
    }
}

fn runRepl(st: *state_mod.ShellState, opts: StartupOpts) i32 {
    st.interactive = true;
    sys.bbshell_setup_interactive_signals();
    const mypid = sys.bbshell_getpid();
    _ = sys.bbshell_setpgid(mypid, mypid);
    st.shell_pgid = sys.bbshell_getpgrp();
    if (st.shell_pgid > 0) {
        _ = sys.bbshell_tcsetpgrp(0, st.shell_pgid);
    }

    loadStartupFiles(st, opts);
    if (st.should_exit) return st.exit_code;

    var ed = readline.Editor.init(st.alloc);
    const histfile = defaultHistfile(st.alloc, st);
    defer if (histfile.len > 0) st.alloc.free(histfile);
    const init_hsize = parseHistsize(st);
    if (histfile.len > 0) {
        const loaded = ed.loadHistoryFile(histfile, init_hsize);
        syncStateHistoryFromEditor(st, &ed);
        st.history_file_offset = loaded.offset;
        st.history_file_ino = loaded.ino;
        st.clearHistorySkip();
        st.history_appended_count = st.history.items.len;
        st.history_dirty = false;
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(st.alloc);

    while (true) {
        if (buf.items.len == 0) {
            exec.reapJobs(st, true);
            if (st.getVarAlloc(st.alloc, "PROMPT_COMMAND")) |pc| {
                defer st.alloc.free(pc);
                if (std.mem.trim(u8, pc, " \t\r\n").len > 0) {
                    const saved_status = st.last_status;
                    _ = exec.evalStr(st, pc);
                    st.last_status = saved_status;
                    if (st.history_dirty) {
                        ed.syncFrom(st.history.items);
                        st.history_dirty = false;
                    }
                    if (st.should_exit) return st.exit_code;
                }
            }
        }

        const raw_prompt_opt = if (buf.items.len == 0)
            st.getVarAlloc(st.alloc, "PS1")
        else
            st.getVarAlloc(st.alloc, "PS2");
        defer if (raw_prompt_opt) |rp| st.alloc.free(rp);
        const raw_prompt: []const u8 = raw_prompt_opt orelse (if (buf.items.len == 0) "bbshell$ " else "> ");

        if (st.shell_pgid > 0) {
            _ = sys.bbshell_tcsetpgrp(0, st.shell_pgid);
        }

        const prompt = expandPrompt(st.alloc, raw_prompt, st);
        defer if (prompt.len > 0) st.alloc.free(prompt);

        const line = switch (ed.readline(prompt, st)) {
            .line => |s| s,
            .interrupted => {
                buf.clearRetainingCapacity();
                st.last_status = 130;
                continue;
            },
            .eof => {
                if (buf.items.len > 0) {
                    sys.writeStderr("bbshell: syntax error: unexpected end of file\n");
                    buf.clearRetainingCapacity();
                    st.last_status = 2;
                    continue;
                }
                break;
            },
        };
        defer if (line.len > 0) st.alloc.free(line);

        if (buf.items.len == 0 and std.mem.trim(u8, line, " \t\r\n").len == 0) {
            continue;
        }
        if (buf.items.len > 0) {
            buf.append(st.alloc, '\n') catch {};
        }
        buf.appendSlice(st.alloc, line) catch {};

        if (endsWithUnescapedBackslash(line)) {
            continue;
        }

        var cmd_arena = std.heap.ArenaAllocator.init(st.alloc);
        const expanded: []const u8 = if (st.opt_expand_aliases and st.aliases.count() > 0)
            alias.expand(cmd_arena.allocator(), buf.items, &st.aliases)
        else
            cmd_arena.allocator().dupe(u8, buf.items) catch "";
        var lex_err = lexer.LexErrorInfo{};
        var parse_err = parser.ParseErrorInfo{};
        const cmd_opt: ?*const ast.Cmd = parser.parseFromLine(
            cmd_arena.allocator(),
            expanded,
            1,
            true,
            &lex_err,
            &parse_err,
        ) catch |err| switch (err) {
            error.Incomplete => {
                cmd_arena.deinit();
                continue;
            },
            error.LexError => {
                cmd_arena.deinit();
                var ebuf: [512]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "bbshell: syntax error at {d}: {s}\n", .{ lex_err.pos, lex_err.msg }) catch "bbshell: syntax error\n";
                sys.writeStderr(msg);
                st.last_status = 2;
                buf.clearRetainingCapacity();
                continue;
            },
            error.ParseError => {
                cmd_arena.deinit();
                var ebuf: [512]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "bbshell: syntax error: {s}\n", .{parse_err.msg}) catch "bbshell: syntax error\n";
                sys.writeStderr(msg);
                st.last_status = 2;
                buf.clearRetainingCapacity();
                continue;
            },
        };

        if (cmd_opt) |cmd| {
            const hc_opt = st.getVarAlloc(st.alloc, "HISTCONTROL");
            defer if (hc_opt) |hc| st.alloc.free(hc);
            const hc: []const u8 = hc_opt orelse "ignoredups";
            const hsz = parseHistsize(st);

            const before_len = ed.historyLen();
            ed.addHistoryWithPolicy(buf.items, hc, hsz);
            const after_len = ed.historyLen();
            if (after_len > before_len) {
                const hdup: []u8 = if (buf.items.len > 0) (st.alloc.dupe(u8, buf.items) catch &.{}) else &.{};
                st.history.append(st.alloc, hdup) catch {};
                const cur_hf = defaultHistfile(st.alloc, st);
                defer if (cur_hf.len > 0) st.alloc.free(cur_hf);
                if (cur_hf.len > 0) {
                    if (readline.appendHistoryLineFile(cur_hf, buf.items)) |res| {
                        st.history_appended_count = st.history.items.len;
                        st.recordHistoryAppend(res);
                    }
                }
            } else if (after_len != st.history.items.len) {
                syncStateHistoryFromEditor(st, &ed);
                st.history_appended_count = st.history.items.len;
            }

            buf.clearRetainingCapacity();
            const saved_ast_def = st.current_ast_defined_func;
            st.current_ast_defined_func = false;
            _ = exec.execCmd(st, cmd);
            const defined_func = st.current_ast_defined_func;
            st.current_ast_defined_func = saved_ast_def;
            if (defined_func) {
                st.retainAstArena(cmd_arena);
            } else {
                cmd_arena.deinit();
            }
            if (st.history_dirty) {
                ed.syncFrom(st.history.items);
                st.history_dirty = false;
            }
            if (st.should_exit) return st.exit_code;
        } else {
            cmd_arena.deinit();
        }
    }
    return st.last_status;
}

fn applyShellOpt(st: *state_mod.ShellState, opt: []const u8, enable: bool) void {
    if (std.mem.eql(u8, opt, "pipefail")) {
        st.pipefail = enable;
    } else if (std.mem.eql(u8, opt, "errexit")) {
        st.errexit = enable;
    } else if (std.mem.eql(u8, opt, "nounset")) {
        st.nounset = enable;
    } else if (std.mem.eql(u8, opt, "xtrace")) {
        st.xtrace = enable;
    } else if (std.mem.eql(u8, opt, "errtrace")) {
        st.errtrace = enable;
    } else if (std.mem.eql(u8, opt, "functrace")) {
        st.functrace = enable;
    } else if (std.mem.eql(u8, opt, "noexec")) {
        st.noexec = enable;
    } else if (std.mem.eql(u8, opt, "noclobber")) {
        st.noclobber = enable;
    } else if (std.mem.eql(u8, opt, "noglob")) {
        st.noglob = enable;
    } else if (std.mem.eql(u8, opt, "allexport")) {
        st.allexport = enable;
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const alloc = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;

    const raw_argv = init.args.vector;
    var opts = StartupOpts{};
    if (raw_argv.len > 0) {
        const argv0 = std.mem.span(raw_argv[0]);
        if (argv0.len > 0 and argv0[0] == '-') {
            opts.is_login = true;
        }
    }
    const arg_ptrs = if (raw_argv.len > 1) raw_argv[1..] else raw_argv[0..0];

    var st = state_mod.ShellState.init(alloc, "bbshell");

    var cmd_str: ?[]const u8 = null;
    var read_stdin = false;
    var i: usize = 0;

    while (i < arg_ptrs.len) {
        const a = std.mem.span(arg_ptrs[i]);
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, a, "--version")) {
            sys.writeStdout("bbshell 0.1.0\n");
            sys.bbshell_exit_now(0);
        }
        if (std.mem.eql(u8, a, "--norc")) {
            opts.load_rc = false;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--noprofile")) {
            opts.load_profile = false;
            i += 1;
            continue;
        }
        if ((std.mem.eql(u8, a, "--rcfile") or std.mem.eql(u8, a, "--init-file")) and i + 1 < arg_ptrs.len) {
            i += 1;
            opts.custom_rc = std.mem.span(arg_ptrs[i]);
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--login")) {
            opts.is_login = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--posix")) {
            st.seto_extra.put("posix", true) catch {};
            st.opt_expand_aliases = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-")) {
            i += 1;
            break;
        }
        if ((std.mem.startsWith(u8, a, "-") or std.mem.startsWith(u8, a, "+")) and
            a.len > 1 and !std.mem.startsWith(u8, a, "--"))
        {
            const enable = a[0] == '-';
            var k: usize = 1;
            var consumed_c = false;
            while (k < a.len) : (k += 1) {
                const c = a[k];
                if (c == 'e') {
                    st.errexit = enable;
                } else if (c == 'u') {
                    st.nounset = enable;
                } else if (c == 'x') {
                    st.xtrace = enable;
                } else if (c == 'E') {
                    st.errtrace = enable;
                } else if (c == 'T') {
                    st.functrace = enable;
                } else if (c == 'n') {
                    st.noexec = enable;
                } else if (c == 'C') {
                    st.noclobber = enable;
                } else if (c == 'f') {
                    st.noglob = enable;
                } else if (c == 'a') {
                    st.allexport = enable;
                } else if (c == 'l' and enable) {
                    opts.is_login = true;
                } else if (c == 'i' and enable) {
                    opts.force_interactive = true;
                } else if (c == 's' and enable) {
                    read_stdin = true;
                } else if (c == 'o' and i + 1 < arg_ptrs.len) {
                    i += 1;
                    applyShellOpt(&st, std.mem.span(arg_ptrs[i]), enable);
                } else if (c == 'c' and enable) {
                    if (i + 1 < arg_ptrs.len) {
                        i += 1;
                        cmd_str = std.mem.span(arg_ptrs[i]);
                        consumed_c = true;
                    }
                }
            }
            i += 1;
            if (consumed_c) break;
            continue;
        }
        break;
    }

    // Case 1: bbshell [flags] -c <command> [arg0 args...]
    if (cmd_str) |script| {
        if (opts.force_interactive) st.interactive = true;
        if (i < arg_ptrs.len) {
            if (st.arg0.len > 0) alloc.free(st.arg0);
            const a0 = std.mem.span(arg_ptrs[i]);
            st.arg0 = if (a0.len > 0) (alloc.dupe(u8, a0) catch &.{}) else &.{};
            i += 1;
            while (i < arg_ptrs.len) : (i += 1) {
                const pa = std.mem.span(arg_ptrs[i]);
                st.positional.append(alloc, if (pa.len > 0) (alloc.dupe(u8, pa) catch &.{}) else &.{}) catch {};
            }
        }
        loadStartupFiles(&st, opts);
        const code = if (st.should_exit) st.exit_code else exec.evalStr(&st, script);
        const final_code = if (st.should_exit) st.exit_code else code;
        exec.runExitTrap(&st);
        runLogoutFiles(&st, opts);
        sys.bbshell_exit_now(final_code & 255);
    }

    // Case 2: bbshell [flags] -s [args...] (stdin script with positional args)
    if (read_stdin) {
        if (opts.force_interactive) st.interactive = true;
        while (i < arg_ptrs.len) : (i += 1) {
            const pa = std.mem.span(arg_ptrs[i]);
            st.positional.append(alloc, if (pa.len > 0) (alloc.dupe(u8, pa) catch &.{}) else &.{}) catch {};
        }
        loadStartupFiles(&st, opts);
        const code = if (st.should_exit)
            st.exit_code
        else blk: {
            const script = sys.readAllFd(alloc, 0);
            break :blk exec.evalScriptStreaming(&st, script);
        };
        const final_code = if (st.should_exit) st.exit_code else code;
        exec.runExitTrap(&st);
        runLogoutFiles(&st, opts);
        sys.bbshell_exit_now(final_code & 255);
    }

    // Case 3: bbshell [flags] <script_file> [args...]
    if (i < arg_ptrs.len) {
        const path = std.mem.span(arg_ptrs[i]);
        if (st.arg0.len > 0) alloc.free(st.arg0);
        st.arg0 = if (path.len > 0) (alloc.dupe(u8, path) catch &.{}) else &.{};
        st.source_stack.append(alloc, if (path.len > 0) (alloc.dupe(u8, path) catch &.{}) else &.{}) catch {};
        st.syncBashSource();
        i += 1;
        while (i < arg_ptrs.len) : (i += 1) {
            const pa = std.mem.span(arg_ptrs[i]);
            st.positional.append(alloc, if (pa.len > 0) (alloc.dupe(u8, pa) catch &.{}) else &.{}) catch {};
        }
        if (!sys.statTest(path, 0) or sys.statTest(path, 2) or !sys.statTest(path, 3)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(path);
            sys.writeStderr(": cannot read file\n");
            sys.bbshell_exit_now(127);
        }
        const content = sys.readFileAlloc(alloc, path) orelse {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(path);
            sys.writeStderr(": cannot read file\n");
            sys.bbshell_exit_now(127);
        };
        loadStartupFiles(&st, opts);
        const code = if (st.should_exit) st.exit_code else exec.evalScriptStreaming(&st, content);
        const final_code = if (st.should_exit) st.exit_code else code;
        exec.runExitTrap(&st);
        runLogoutFiles(&st, opts);
        sys.bbshell_exit_now(final_code & 255);
    }

    // Case 4: Interactive TTY (or -i) -> Readline REPL
    if (opts.force_interactive or sys.bbshell_isatty(0) != 0) {
        const code = runRepl(&st, opts);
        exec.runExitTrap(&st);
        runLogoutFiles(&st, opts);
        sys.bbshell_exit_now(code & 255);
    }

    // Case 5: Non-interactive stdin
    loadStartupFiles(&st, opts);
    const code = if (st.should_exit)
        st.exit_code
    else blk: {
        const script = sys.readAllFd(alloc, 0);
        break :blk exec.evalStr(&st, script);
    };
    const final_code = if (st.should_exit) st.exit_code else code;
    exec.runExitTrap(&st);
    runLogoutFiles(&st, opts);
    sys.bbshell_exit_now(final_code & 255);
}
