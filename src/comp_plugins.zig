const std = @import("std");
const state_mod = @import("state.zig");
const sys = @import("sys.zig");
const exec = @import("exec.zig");

/// Request context passed to external executable completion plugins.
pub const ExecCompRequest = struct {
    cmd_name: []const u8,
    cur_word: []const u8,
    prev_word: []const u8,
    words: []const []const u8,
    cword: usize,
    line: []const u8,
    point: usize,
};

/// Extracts a safe command basename for plugin lookup (rejects empty, `.`, `..`, or embedded `/`).
pub fn sanitizeCmdName(cmd: []const u8) ?[]const u8 {
    if (cmd.len == 0) return null;
    const base = if (std.mem.lastIndexOfScalar(u8, cmd, '/')) |slash|
        cmd[slash + 1 ..]
    else
        cmd;
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..") or
        std.mem.indexOfScalar(u8, base, '/') != null)
    {
        return null;
    }
    return base;
}

fn expandPluginDir(alloc: std.mem.Allocator, raw: []const u8, home: []const u8) []u8 {
    if (std.mem.eql(u8, raw, "~") and home.len > 0) {
        return alloc.dupe(u8, home) catch &.{};
    }
    if (std.mem.startsWith(u8, raw, "~/") and home.len > 0) {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ home, raw[1..] }) catch &.{};
    }
    return alloc.dupe(u8, raw) catch &.{};
}

fn pushUniqueDir(alloc: std.mem.Allocator, dirs: *std.ArrayList([]u8), dir: []u8) void {
    if (dir.len == 0) return;
    for (dirs.items) |existing| {
        if (std.mem.eql(u8, existing, dir)) {
            alloc.free(dir);
            return;
        }
    }
    dirs.append(alloc, dir) catch {
        alloc.free(dir);
    };
}

fn joinPath(alloc: std.mem.Allocator, dir: []const u8, file: []const u8) []u8 {
    if (std.mem.endsWith(u8, dir, "/")) {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ dir, file }) catch &.{};
    }
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, file }) catch &.{};
}

/// Resolves completion plugin search directories in priority order:
/// 1. `$BBSHELL_COMPLETION_DIRS` (colon-separated)
/// 2. `$XDG_CONFIG_HOME/bbshell/completions` or `$HOME/.config/bbshell/completions`
/// 3. `<bbshell-binary-dir>/completions`
/// 4. `<bbshell-binary-dir>/../share/bbshell/completions` (e.g. `~/.local/share/bbshell/completions`)
pub fn pluginDirs(alloc: std.mem.Allocator, st: *state_mod.ShellState) [][]u8 {
    var dirs: std.ArrayList([]u8) = .empty;
    const home_opt = st.getVarAlloc(alloc, "HOME");
    defer if (home_opt) |h| alloc.free(h);
    const home: []const u8 = home_opt orelse "";

    if (st.getVarAlloc(alloc, "BBSHELL_COMPLETION_DIRS")) |custom| {
        defer alloc.free(custom);
        var it = std.mem.splitScalar(u8, custom, ':');
        while (it.next()) |seg| {
            const trimmed = std.mem.trim(u8, seg, " \t\r\n");
            if (trimmed.len > 0) {
                pushUniqueDir(alloc, &dirs, expandPluginDir(alloc, trimmed, home));
            }
        }
    }

    const xdg_opt = st.getVarAlloc(alloc, "XDG_CONFIG_HOME");
    defer if (xdg_opt) |x| alloc.free(x);
    const xdg: []const u8 = xdg_opt orelse "";
    if (xdg.len > 0) {
        pushUniqueDir(alloc, &dirs, joinPath(alloc, xdg, "bbshell/completions"));
    } else if (home.len > 0) {
        pushUniqueDir(alloc, &dirs, joinPath(alloc, home, ".config/bbshell/completions"));
    }

    const bin_dir = sys.exeDir(alloc);
    defer if (bin_dir.len > 0) alloc.free(bin_dir);
    if (bin_dir.len > 0) {
        pushUniqueDir(alloc, &dirs, joinPath(alloc, bin_dir, "completions"));
        if (std.mem.lastIndexOfScalar(u8, bin_dir, '/')) |slash| {
            const parent: []const u8 = if (slash == 0) "/" else bin_dir[0..slash];
            pushUniqueDir(alloc, &dirs, joinPath(alloc, parent, "share/bbshell/completions"));
        }
    }

    return dirs.toOwnedSlice(alloc) catch &.{};
}

/// Lazily loads a `<cmd>.sh` completion plugin on first Tab completion for `cmd_name`.
/// Existing user-registered `complete` specs always take precedence.
pub fn ensureLoaded(cmd_name: []const u8, st: *state_mod.ShellState) void {
    const base = sanitizeCmdName(cmd_name) orelse return;
    if (st.completions.contains(base) or st.loaded_comp_plugins.contains(base)) {
        return;
    }
    const dirs = pluginDirs(st.alloc, st);
    defer {
        for (dirs) |d| {
            if (d.len > 0) st.alloc.free(d);
        }
        if (dirs.len > 0) st.alloc.free(dirs);
    }
    const sh_name = std.fmt.allocPrint(st.alloc, "{s}.sh", .{base}) catch return;
    defer st.alloc.free(sh_name);

    for (dirs) |dir| {
        const candidate = joinPath(st.alloc, dir, sh_name);
        defer if (candidate.len > 0) st.alloc.free(candidate);
        // Regular readable file (`stat_test`: 1 = -f, 3 = -r)
        if (sys.statTest(candidate, 1) and sys.statTest(candidate, 3)) {
            const gop = st.loaded_comp_plugins.getOrPut(base) catch return;
            if (!gop.found_existing) {
                gop.key_ptr.* = st.alloc.dupe(u8, base) catch return;
            }
            const saved_status = st.last_status;
            _ = exec.sourceFile(candidate, st);
            st.last_status = saved_status;
            return;
        }
    }
}

/// Looks up and executes an external executable completion plugin `<dir>/<cmd>` (chmod +x).
/// The plugin receives `COMP_LINE`, `COMP_POINT`, `COMP_CWORD`, `COMP_CMD` in env and
/// `[plugin_path, cmd_name, cur_word, prev_word, words...]` as argv, and prints one candidate per line.
pub fn runExecPlugin(alloc: std.mem.Allocator, req: ExecCompRequest, st: *state_mod.ShellState) ?[][]u8 {
    const base = sanitizeCmdName(req.cmd_name) orelse return null;
    const dirs = pluginDirs(alloc, st);
    defer {
        for (dirs) |d| {
            if (d.len > 0) alloc.free(d);
        }
        if (dirs.len > 0) alloc.free(dirs);
    }

    var found_path: ?[]u8 = null;
    for (dirs) |dir| {
        const candidate = joinPath(alloc, dir, base);
        // Regular executable file (`stat_test`: 1 = -f, 5 = -x)
        if (sys.statTest(candidate, 1) and sys.statTest(candidate, 5)) {
            found_path = candidate;
            break;
        }
        if (candidate.len > 0) alloc.free(candidate);
    }
    const plugin_path = found_path orelse return null;
    defer alloc.free(plugin_path);

    const fds = sys.pipe() orelse return null;
    const pid = sys.bbshell_fork();
    if (pid < 0) {
        _ = sys.bbshell_close(fds[0]);
        _ = sys.bbshell_close(fds[1]);
        return null;
    }
    if (pid == 0) {
        _ = sys.bbshell_close(fds[0]);
        _ = sys.bbshell_dup2(fds[1], 1);
        _ = sys.bbshell_close(fds[1]);
        const devnull = sys.openRedir("/dev/null", 1);
        if (devnull >= 0) {
            _ = sys.bbshell_dup2(devnull, 2);
            _ = sys.bbshell_close(devnull);
        }
        sys.bbshell_reset_child_signals();
        sys.bbshell_close_saved_fds();

        _ = sys.setenv("COMP_LINE", req.line);
        var pt_buf: [32]u8 = undefined;
        const pt_s = std.fmt.bufPrint(&pt_buf, "{d}", .{req.point}) catch "0";
        _ = sys.setenv("COMP_POINT", pt_s);
        var cw_buf: [32]u8 = undefined;
        const cw_s = std.fmt.bufPrint(&cw_buf, "{d}", .{req.cword}) catch "0";
        _ = sys.setenv("COMP_CWORD", cw_s);
        _ = sys.setenv("COMP_CMD", base);

        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(alloc, plugin_path) catch {};
        argv.append(alloc, base) catch {};
        argv.append(alloc, req.cur_word) catch {};
        argv.append(alloc, req.prev_word) catch {};
        for (req.words) |w| {
            argv.append(alloc, w) catch {};
        }
        const ec = sys.execArgv(alloc, argv.items);
        sys.bbshell_exit_now(ec);
    }

    _ = sys.bbshell_close(fds[1]);
    const raw = sys.readAllFd(alloc, fds[0]);
    defer if (raw.len > 0) alloc.free(raw);
    _ = sys.bbshell_close(fds[0]);
    _ = sys.bbshell_waitpid(pid);

    var out: std.ArrayList([]u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const clean = if (line.len > 0 and line[line.len - 1] == '\r')
            line[0 .. line.len - 1]
        else
            line;
        if (clean.len > 0) {
            const dup = alloc.dupe(u8, clean) catch continue;
            out.append(alloc, dup) catch {};
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

test "sanitizeCmdName strips path and blocks traversal" {
    try std.testing.expectEqualStrings("make", sanitizeCmdName("make").?);
    try std.testing.expectEqualStrings("npm", sanitizeCmdName("/usr/bin/npm").?);
    try std.testing.expect(sanitizeCmdName("") == null);
    try std.testing.expect(sanitizeCmdName(".") == null);
    try std.testing.expect(sanitizeCmdName("..") == null);
    try std.testing.expect(sanitizeCmdName("foo/..") == null);
}

test "pluginDirs prioritizes BBSHELL_COMPLETION_DIRS over user config and bundled dir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var st = state_mod.ShellState.init(alloc, "bbshell");
    st.setVar("HOME", "/tmp/bbshell_test_home");
    st.setVar("XDG_CONFIG_HOME", "");
    st.setVar("BBSHELL_COMPLETION_DIRS", "/custom/one:~/custom_two");
    const dirs = pluginDirs(alloc, &st);
    try std.testing.expect(dirs.len >= 3);
    try std.testing.expectEqualStrings("/custom/one", dirs[0]);
    try std.testing.expectEqualStrings("/tmp/bbshell_test_home/custom_two", dirs[1]);
    try std.testing.expectEqualStrings("/tmp/bbshell_test_home/.config/bbshell/completions", dirs[2]);
}
