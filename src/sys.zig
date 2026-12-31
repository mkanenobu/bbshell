const std = @import("std");

// Direct bindings to csrc/bbshell_shim.c
pub extern "c" fn bbshell_tty_raw_enter() i32;
pub extern "c" fn bbshell_tty_raw_leave() void;
pub extern "c" fn bbshell_tty_cols() i32;
pub extern "c" fn bbshell_tty_rows() i32;
pub extern "c" fn bbshell_tty_read_byte() i32;
pub extern "c" fn bbshell_list_dir_begin(dir_ptr: [*]const u8, dir_len: usize, out_bytes: *u64) i32;
pub extern "c" fn bbshell_list_dir_take(dst_ptr: [*]u8, dst_len: usize) void;

pub extern "c" fn bbshell_setup_interactive_signals() void;
pub extern "c" fn bbshell_reset_child_signals() void;
pub extern "c" fn bbshell_set_signal_mode(sig: i32, mode: i32) i32;
pub extern "c" fn bbshell_take_pending_signals() u64;
pub extern "c" fn bbshell_kill_self(sig: i32) i32;
pub extern "c" fn bbshell_setpgid(pid: i32, pgid: i32) i32;
pub extern "c" fn bbshell_getpgrp() i32;
pub extern "c" fn bbshell_tcsetpgrp(fd: i32, pgid: i32) i32;
pub extern "c" fn bbshell_kill_pgrp(pgid: i32, sig: i32) i32;
pub extern "c" fn bbshell_sig_cont() i32;
pub extern "c" fn bbshell_waitpid_opts(pid: i32, nohang: i32, untraced: i32, out_kind: *i32, out_code: *i32) i32;

pub extern "c" fn bbshell_isatty(fd: i32) i32;
pub extern "c" fn bbshell_time_sec() i64;
pub extern "c" fn bbshell_time_ms() i64;
pub extern "c" fn bbshell_getuid() i32;
pub extern "c" fn bbshell_geteuid() i32;
pub extern "c" fn bbshell_umask(mask: i32) i32;
pub extern "c" fn bbshell_kill_pid(pid: i32, sig: i32) i32;
pub extern "c" fn bbshell_getpid() i32;
pub extern "c" fn bbshell_fork() i32;
pub extern "c" fn bbshell_exit_now(code: i32) noreturn;
pub extern "c" fn bbshell_execvp_packed(packed_ptr: [*]const u8, packed_len: usize) i32;
pub extern "c" fn bbshell_waitpid(pid: i32) i32;

pub extern "c" fn bbshell_pipe(fds: [*]i32, len: usize) i32;
pub extern "c" fn bbshell_open_heredoc_fd(data: [*]const u8, len: usize) i32;
pub extern "c" fn bbshell_dup(oldfd: i32) i32;
pub extern "c" fn bbshell_close_saved_fds() void;
pub extern "c" fn bbshell_dup2(oldfd: i32, newfd: i32) i32;
pub extern "c" fn bbshell_dup_ge(oldfd: i32, minfd: i32) i32;
pub extern "c" fn bbshell_set_nosigpipe(fd: i32) void;
pub extern "c" fn bbshell_getrlimit_val(kind: i32, hard: i32) i64;
pub extern "c" fn bbshell_setrlimit_val(kind: i32, val: i64, set_soft: i32, set_hard: i32) i32;
pub extern "c" fn bbshell_close(fd: i32) i32;
pub extern "c" fn bbshell_open_redir(path_ptr: [*]const u8, path_len: usize, mode: i32) i32;
pub extern "c" fn bbshell_read_fd(fd: i32, buf: [*]u8, len: usize) i64;
pub extern "c" fn bbshell_lseek_set(fd: i32, offset: i64) i64;
pub extern "c" fn bbshell_file_size(path_ptr: [*]const u8, path_len: usize) i64;
pub extern "c" fn bbshell_strftime(fmt_ptr: [*]const u8, fmt_len: usize, out: [*]u8, out_cap: usize) i64;
pub extern "c" fn bbshell_read_byte_timeout(fd: i32, timeout_ms: i32) i32;
pub extern "c" fn bbshell_tty_set_echo(fd: i32, enable: i32) i32;
pub extern "c" fn bbshell_write_fd(fd: i32, buf: [*]const u8, len: usize) i64;

pub extern "c" fn bbshell_chdir(path_ptr: [*]const u8, path_len: usize) i32;
pub extern "c" fn bbshell_getcwd(buf: [*]u8, cap: usize) i64;
pub extern "c" fn bbshell_exe_path(buf: [*]u8, cap: usize) i64;
pub extern "c" fn bbshell_gethostname(buf: [*]u8, len: usize) i64;
pub extern "c" fn bbshell_getenv(name_ptr: [*]const u8, name_len: usize, out: [*]u8, out_cap: usize) i64;
pub extern "c" fn bbshell_setenv(name_ptr: [*]const u8, name_len: usize, val_ptr: [*]const u8, val_len: usize) i32;
pub extern "c" fn bbshell_unsetenv(name_ptr: [*]const u8, name_len: usize) i32;

pub extern "c" fn bbshell_stat_test(path_ptr: [*]const u8, path_len: usize, kind: i32) i32;
pub extern "c" fn bbshell_stat_cmp(p1_ptr: [*]const u8, p1_len: usize, p2_ptr: [*]const u8, p2_len: usize, kind: i32) i32;
pub extern "c" fn bbshell_ostype(buf: [*]u8, cap: usize) i64;

inline fn slicePtr(s: []const u8) [*]const u8 {
    return if (s.len == 0) "" else s.ptr;
}

pub fn statTest(path: []const u8, kind: i32) bool {
    return bbshell_stat_test(slicePtr(path), path.len, kind) != 0;
}

pub fn statCmp(p1: []const u8, p2: []const u8, kind: i32) bool {
    return bbshell_stat_cmp(slicePtr(p1), p1.len, slicePtr(p2), p2.len, kind) != 0;
}

pub fn fileSize(path: []const u8) i64 {
    return bbshell_file_size(slicePtr(path), path.len);
}

pub fn openRedir(path: []const u8, mode: i32) i32 {
    return bbshell_open_redir(slicePtr(path), path.len, mode);
}

pub fn openHeredocFd(data: []const u8) i32 {
    return bbshell_open_heredoc_fd(slicePtr(data), data.len);
}

pub fn chdir(path: []const u8) i32 {
    return bbshell_chdir(slicePtr(path), path.len);
}

pub fn setenv(name: []const u8, val: []const u8) i32 {
    return bbshell_setenv(slicePtr(name), name.len, slicePtr(val), val.len);
}

pub fn unsetenv(name: []const u8) i32 {
    return bbshell_unsetenv(slicePtr(name), name.len);
}

pub fn pipe() ?[2]i32 {
    var fds: [2]i32 = .{ 0, 0 };
    if (bbshell_pipe(&fds, 2) != 0) return null;
    return fds;
}

pub fn writeFd(fd: i32, s: []const u8) i64 {
    if (s.len == 0) return 0;
    return bbshell_write_fd(fd, s.ptr, s.len);
}

pub fn writeStdout(s: []const u8) void {
    _ = writeFd(1, s);
}

pub fn writeStderr(s: []const u8) void {
    _ = writeFd(2, s);
}

pub fn readFd(fd: i32, buf: []u8) i64 {
    if (buf.len == 0) return 0;
    return bbshell_read_fd(fd, buf.ptr, buf.len);
}

pub fn readAllFd(alloc: std.mem.Allocator, fd: i32) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = readFd(fd, &chunk);
        if (n <= 0) break;
        out.appendSlice(alloc, chunk[0..@intCast(n)]) catch break;
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const fd = openRedir(path, 0);
    if (fd < 0) return null;
    defer _ = bbshell_close(fd);
    return readAllFd(alloc, fd);
}

pub fn writeFile(path: []const u8, data: []const u8, append: bool) bool {
    const fd = openRedir(path, if (append) 2 else 1);
    if (fd < 0) return false;
    defer _ = bbshell_close(fd);
    return writeFd(fd, data) >= 0;
}

pub fn listDirEntries(alloc: std.mem.Allocator, dir: []const u8) [][]u8 {
    var total: u64 = 0;
    const count = bbshell_list_dir_begin(slicePtr(dir), dir.len, &total);
    if (count <= 0 or total == 0) return &.{};
    const buf = alloc.alloc(u8, @intCast(total)) catch return &.{};
    defer alloc.free(buf);
    bbshell_list_dir_take(buf.ptr, buf.len);
    var results: std.ArrayList([]u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == 0) {
            const dup = alloc.dupe(u8, buf[start..i]) catch continue;
            results.append(alloc, dup) catch {};
            start = i + 1;
        }
    }
    const slice = results.toOwnedSlice(alloc) catch return &.{};
    std.mem.sort([]u8, slice, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return slice;
}

pub fn getcwdStr(alloc: std.mem.Allocator) []u8 {
    var buf: [4096]u8 = undefined;
    const n = bbshell_getcwd(&buf, buf.len);
    if (n <= 0) return alloc.dupe(u8, "") catch &.{};
    return alloc.dupe(u8, buf[0..@intCast(n)]) catch &.{};
}

pub fn exeDir(alloc: std.mem.Allocator) []u8 {
    var buf: [4096]u8 = undefined;
    const n = bbshell_exe_path(&buf, buf.len);
    if (n <= 0) return alloc.dupe(u8, "") catch &.{};
    const full = buf[0..@intCast(n)];
    const slash = std.mem.lastIndexOfScalar(u8, full, '/') orelse return alloc.dupe(u8, "") catch &.{};
    if (slash == 0) return alloc.dupe(u8, "/") catch &.{};
    return alloc.dupe(u8, full[0..slash]) catch &.{};
}

pub fn gethostnameStr(alloc: std.mem.Allocator) []u8 {
    var buf: [256]u8 = undefined;
    const n = bbshell_gethostname(&buf, buf.len);
    if (n <= 0) return alloc.dupe(u8, "localhost") catch &.{};
    return alloc.dupe(u8, buf[0..@intCast(n)]) catch &.{};
}

pub fn ostypeStr(alloc: std.mem.Allocator) []u8 {
    var buf: [64]u8 = undefined;
    const n = bbshell_ostype(&buf, buf.len);
    if (n <= 0) return alloc.dupe(u8, "unix") catch &.{};
    return alloc.dupe(u8, buf[0..@intCast(n)]) catch &.{};
}

pub fn strftimeStr(alloc: std.mem.Allocator, fmt: []const u8) []u8 {
    var buf: [128]u8 = undefined;
    const n = bbshell_strftime(slicePtr(fmt), fmt.len, &buf, buf.len);
    if (n <= 0) return alloc.dupe(u8, "") catch &.{};
    return alloc.dupe(u8, buf[0..@intCast(n)]) catch &.{};
}

pub fn getenvOpt(alloc: std.mem.Allocator, name: []const u8) ?[]u8 {
    var buf: [4096]u8 = undefined;
    const n = bbshell_getenv(slicePtr(name), name.len, &buf, buf.len);
    if (n < 0) return null;
    const un: usize = @intCast(n);
    if (un <= buf.len) {
        return alloc.dupe(u8, buf[0..un]) catch null;
    }
    const big = alloc.alloc(u8, un) catch return null;
    _ = bbshell_getenv(slicePtr(name), name.len, big.ptr, big.len);
    return big;
}

pub fn execArgv(alloc: std.mem.Allocator, argv: []const []const u8) i32 {
    var packed_buf: std.ArrayList(u8) = .empty;
    defer packed_buf.deinit(alloc);
    for (argv) |a| {
        packed_buf.appendSlice(alloc, a) catch return 126;
        packed_buf.append(alloc, 0) catch return 126;
    }
    if (packed_buf.items.len == 0) return 127;
    return bbshell_execvp_packed(packed_buf.items.ptr, packed_buf.items.len);
}
