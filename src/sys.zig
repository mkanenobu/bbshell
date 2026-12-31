const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

// Minimal POSIX libc declarations not directly exposed by std.c in Zig 0.17
const Tm = extern struct {
    tm_sec: c_int = 0,
    tm_min: c_int = 0,
    tm_hour: c_int = 0,
    tm_mday: c_int = 0,
    tm_mon: c_int = 0,
    tm_year: c_int = 0,
    tm_wday: c_int = 0,
    tm_yday: c_int = 0,
    tm_isdst: c_int = 0,
    tm_gmtoff: c_long = 0,
    tm_zone: ?[*:0]const u8 = null,
};

const posix_ext = struct {
    extern "c" fn tcsetpgrp(fd: c.fd_t, pgrp: c.pid_t) c_int;
    extern "c" fn getpgrp() c.pid_t;
    extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn mkstemp(template: [*:0]u8) c_int;
    extern "c" fn fchmod(fd: c.fd_t, mode: c.mode_t) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn realpath(path: [*:0]const u8, resolved_path: ?[*]u8) ?[*:0]u8;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn strerror(errnum: c_int) [*:0]const u8;
    extern "c" fn time(tloc: ?*c.time_t) c.time_t;
    extern "c" fn localtime_r(timer: *const c.time_t, result: *Tm) ?*Tm;
    extern "c" fn strftime(s: [*]u8, maxsize: usize, format: [*:0]const u8, timeptr: *const Tm) usize;
    extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, sigdefault: *const c.sigset_t) c_int;
};

const STDIN_FILENO: c.fd_t = 0;
const STDOUT_FILENO: c.fd_t = 1;
const STDERR_FILENO: c.fd_t = 2;

const SigInt = @typeInfo(c.SIG).@"enum".tag_type;

/// Stack-backed NUL-terminated string helper (zero heap allocation for strings < 512 bytes).
const CStrBuf = struct {
    stack: [512]u8 = undefined,
    heap: ?[:0]u8 = null,
    ptr: [*:0]const u8 = "",

    fn init(self: *CStrBuf, s: []const u8) ?[*:0]const u8 {
        if (s.len < self.stack.len) {
            if (s.len > 0) @memcpy(self.stack[0..s.len], s);
            self.stack[s.len] = 0;
            self.ptr = @ptrCast(&self.stack);
            return self.ptr;
        }
        const buf = std.heap.c_allocator.allocSentinel(u8, s.len, 0) catch return null;
        if (s.len > 0) @memcpy(buf[0..s.len], s);
        self.heap = buf;
        self.ptr = buf.ptr;
        return self.ptr;
    }

    fn deinit(self: *CStrBuf) void {
        if (self.heap) |h| {
            std.heap.c_allocator.free(h);
            self.heap = null;
        }
    }
};

fn lastErrno() c.E {
    return c.errno(@as(c_int, -1));
}

fn sigFromI32(sig: i32) c.SIG {
    return @fromBackingInt(@intCast(@as(SigInt, @intCast(sig))));
}

fn setSigAction(sig: c.SIG, handler: ?c.Sigaction.handler_fn) c_int {
    var sa: c.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.mem.zeroes(c.sigset_t),
        .flags = 0,
    };
    _ = c.sigemptyset(&sa.mask);
    return c.sigaction(sig, &sa, null);
}

fn writeStderrRaw(s: []const u8) void {
    var off: usize = 0;
    while (off < s.len) {
        const w = c.write(STDERR_FILENO, s.ptr + off, s.len - off);
        if (w <= 0) break;
        off += @intCast(w);
    }
}

fn writeErrMsg(subject: []const u8, detail: []const u8) void {
    writeStderrRaw("bbshell: ");
    writeStderrRaw(subject);
    writeStderrRaw(": ");
    writeStderrRaw(detail);
    writeStderrRaw("\n");
}

fn writeErrErrno(subject: []const u8, err: c.E) void {
    const msg_z = posix_ext.strerror(@as(c_int, @intCast(@backingInt(err))));
    writeErrMsg(subject, std.mem.span(msg_z));
}

fn writeAllLoop(fd: c.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (lastErrno() == .INTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

// ---- Minimal POSIX TTY raw mode (for built-in readline) ----

var g_orig_termios: c.termios = undefined;
var g_raw_active: bool = false;
var g_winch_seen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn winchHandler(_: c.SIG) callconv(.c) void {
    g_winch_seen.store(true, .release);
}

pub fn bbshell_tty_raw_enter() i32 {
    if (c.isatty(STDIN_FILENO) == 0) return -1;
    if (c.tcgetattr(STDIN_FILENO, &g_orig_termios) != 0) return -1;
    var raw = g_orig_termios;
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = true;
    raw.cflag.CSIZE = .CS8;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(c.V.MIN)] = 1;
    raw.cc[@backingInt(c.V.TIME)] = 0;
    if (c.tcsetattr(STDIN_FILENO, .FLUSH, &raw) != 0) return -1;
    if (@hasDecl(c.SIG, "WINCH")) {
        _ = setSigAction(c.SIG.WINCH, winchHandler);
    }
    g_winch_seen.store(false, .release);
    g_raw_active = true;
    return 0;
}

pub fn bbshell_tty_raw_leave() void {
    if (g_raw_active) {
        _ = c.tcsetattr(STDIN_FILENO, .FLUSH, &g_orig_termios);
        if (@hasDecl(c.SIG, "WINCH")) {
            _ = setSigAction(c.SIG.WINCH, c.SIG.DFL);
        }
        g_raw_active = false;
    }
}

pub fn bbshell_tty_cols() i32 {
    var ws: c.winsize = std.mem.zeroes(c.winsize);
    if (c.ioctl(STDOUT_FILENO, c.T.IOCGWINSZ, &ws) == 0 and ws.col > 0) {
        return @intCast(ws.col);
    }
    return 80;
}

pub fn bbshell_tty_rows() i32 {
    var ws: c.winsize = std.mem.zeroes(c.winsize);
    if (c.ioctl(STDOUT_FILENO, c.T.IOCGWINSZ, &ws) == 0 and ws.row > 0) {
        return @intCast(ws.row);
    }
    return 24;
}

/// Reads 1 byte from stdin: >=0 byte value, -1 EOF/error, -2 SIGWINCH/EINTR.
pub fn bbshell_tty_read_byte() i32 {
    if (g_winch_seen.swap(false, .acq_rel)) return -2;
    var ch: [1]u8 = .{0};
    const n = c.read(STDIN_FILENO, &ch, 1);
    if (n == 1) return @intCast(ch[0]);
    if (n < 0 and lastErrno() == .INTR) {
        _ = g_winch_seen.swap(false, .acq_rel);
        return -2;
    }
    return -1;
}

pub fn bbshell_tty_set_echo(fd: i32, enable: i32) i32 {
    if (c.isatty(fd) == 0) return 0;
    var t: c.termios = undefined;
    if (c.tcgetattr(fd, &t) != 0) return -1;
    t.lflag.ECHO = (enable != 0);
    return if (c.tcsetattr(fd, .NOW, &t) == 0) 0 else -1;
}

// ---- Signals ----

var g_pending_sigs: [32]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0));

fn recordSignalHandler(sig: c.SIG) callconv(.c) void {
    const idx: usize = @intCast(@backingInt(sig));
    if (idx < g_pending_sigs.len) {
        g_pending_sigs[idx].store(1, .release);
    }
}

pub fn bbshell_setup_interactive_signals() void {
    _ = setSigAction(c.SIG.INT, recordSignalHandler);
    _ = setSigAction(c.SIG.QUIT, c.SIG.IGN);
    _ = setSigAction(c.SIG.TSTP, c.SIG.IGN);
    _ = setSigAction(c.SIG.TTIN, c.SIG.IGN);
    _ = setSigAction(c.SIG.TTOU, c.SIG.IGN);
}

pub fn bbshell_reset_child_signals() void {
    _ = setSigAction(c.SIG.INT, c.SIG.DFL);
    _ = setSigAction(c.SIG.QUIT, c.SIG.DFL);
    _ = setSigAction(c.SIG.TSTP, c.SIG.DFL);
    _ = setSigAction(c.SIG.TTIN, c.SIG.DFL);
    _ = setSigAction(c.SIG.TTOU, c.SIG.DFL);
    _ = setSigAction(c.SIG.PIPE, c.SIG.DFL);
    _ = setSigAction(c.SIG.TERM, c.SIG.DFL);
    _ = setSigAction(c.SIG.HUP, c.SIG.DFL);
}

/// mode: 0=default, 1=ignore, 2=trap_handler
pub fn bbshell_set_signal_mode(sig: i32, mode: i32) i32 {
    if (sig <= 0 or sig >= 32) return -1;
    g_pending_sigs[@intCast(sig)].store(0, .release);
    const handler: ?c.Sigaction.handler_fn = switch (mode) {
        0 => c.SIG.DFL,
        1 => c.SIG.IGN,
        else => recordSignalHandler,
    };
    return if (setSigAction(sigFromI32(sig), handler) == 0) 0 else -1;
}

pub fn bbshell_take_pending_signals() u64 {
    var mask: u64 = 0;
    for (1..32) |i| {
        if (g_pending_sigs[i].swap(0, .acq_rel) != 0) {
            mask |= (@as(u64, 1) << @as(u6, @intCast(i)));
        }
    }
    return mask;
}

pub fn bbshell_kill_self(sig: i32) i32 {
    return @intCast(c.kill(c.getpid(), sigFromI32(sig)));
}

pub fn bbshell_setpgid(pid: i32, pgid: i32) i32 {
    return @intCast(c.setpgid(pid, pgid));
}

pub fn bbshell_getpgrp() i32 {
    return @intCast(posix_ext.getpgrp());
}

pub fn bbshell_tcsetpgrp(fd: i32, pgid: i32) i32 {
    return @intCast(posix_ext.tcsetpgrp(fd, pgid));
}

pub fn bbshell_kill_pgrp(pgid: i32, sig: i32) i32 {
    if (pgid <= 0) return -1;
    return @intCast(c.kill(-pgid, sigFromI32(sig)));
}

pub fn bbshell_sig_cont() i32 {
    return @intCast(@backingInt(c.SIG.CONT));
}

/// waitpid wrapper with WNOHANG / WUNTRACED support.
/// Returns: >0 (waited pid), 0 (still running with nohang), -1 (error/ECHILD).
/// out_kind: 0=running, 1=exited, 2=signaled, 3=stopped
/// out_code: exit status (128+sig for signaled/stopped)
pub fn bbshell_waitpid_opts(
    pid: i32,
    nohang: i32,
    untraced: i32,
    out_kind: *i32,
    out_code: *i32,
) i32 {
    var opts: c_int = 0;
    if (nohang != 0) opts |= c.W.NOHANG;
    if (untraced != 0) opts |= c.W.UNTRACED;
    var status: c_int = 0;
    var r: c.pid_t = undefined;
    while (true) {
        r = c.waitpid(pid, &status, opts);
        if (r < 0 and lastErrno() == .INTR) continue;
        break;
    }
    if (r <= 0) {
        out_kind.* = 0;
        out_code.* = 0;
        return @intCast(r);
    }
    const st: u32 = @bitCast(status);
    if (c.W.IFEXITED(st)) {
        out_kind.* = 1;
        out_code.* = @intCast(c.W.EXITSTATUS(st));
    } else if (c.W.IFSIGNALED(st)) {
        out_kind.* = 2;
        out_code.* = 128 + @as(i32, @intCast(@backingInt(c.W.TERMSIG(st))));
    } else if (c.W.IFSTOPPED(st)) {
        out_kind.* = 3;
        out_code.* = 128 + @as(i32, @intCast(@backingInt(c.W.STOPSIG(st))));
    } else {
        out_kind.* = 1;
        out_code.* = 1;
    }
    return @intCast(r);
}

// ---- Process & FD primitives ----

pub const StdinMemState = struct {
    prev_buf: ?[]const u8,
    prev_pos: usize,
};

var g_stdin_mem: ?[]const u8 = null;
var g_stdin_mem_pos: usize = 0;

pub fn beginStdinMem(buf: []const u8) StdinMemState {
    const saved = StdinMemState{
        .prev_buf = g_stdin_mem,
        .prev_pos = g_stdin_mem_pos,
    };
    g_stdin_mem = buf;
    g_stdin_mem_pos = 0;
    return saved;
}

pub fn endStdinMem(saved: StdinMemState) void {
    g_stdin_mem = saved.prev_buf;
    g_stdin_mem_pos = saved.prev_pos;
}

pub fn bbshell_isatty(fd: i32) i32 {
    if (fd == 0 and g_stdin_mem != null) return 0;
    return if (c.isatty(fd) != 0) 1 else 0;
}

pub fn bbshell_time_sec() i64 {
    return @intCast(posix_ext.time(null));
}

pub fn bbshell_time_ms() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) == 0) {
        return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
    }
    return 0;
}

pub fn bbshell_getuid() i32 {
    return @intCast(c.getuid());
}

pub fn bbshell_geteuid() i32 {
    return @intCast(c.geteuid());
}

pub fn bbshell_umask(mask: i32) i32 {
    if (mask < 0) {
        const cur = c.umask(0);
        _ = c.umask(cur);
        return @intCast(cur);
    }
    return @intCast(c.umask(@intCast(mask)));
}

pub fn bbshell_kill_pid(pid: i32, sig: i32) i32 {
    return @intCast(c.kill(pid, sigFromI32(sig)));
}

pub fn bbshell_getpid() i32 {
    return @intCast(c.getpid());
}

// ---- Seekable regular-file read buffer (like Bash zread/zsyncfd) ----

const FdReadCache = struct {
    buf: [8192]u8 = undefined,
    fd: i32 = -1,
    pos: usize = 0,
    len: usize = 0,
    active: bool = false,
};

var g_read_cache: FdReadCache = .{};

/// Rewinds the OS kernel file offset for any unread buffered bytes and invalidates the cache.
pub fn syncFdReadCache() void {
    if (!g_read_cache.active) return;
    const rem = g_read_cache.len - g_read_cache.pos;
    if (rem > 0) {
        _ = c.lseek(g_read_cache.fd, -@as(c.off_t, @intCast(rem)), c.SEEK.CUR);
    }
    g_read_cache.active = false;
    g_read_cache.fd = -1;
    g_read_cache.pos = 0;
    g_read_cache.len = 0;
}

fn ensureFdReadCache(fd: i32) bool {
    if (fd < 0) return false;
    if (fd == 0 and g_stdin_mem != null) return false;
    if (g_read_cache.active) {
        if (g_read_cache.fd == fd) return true;
        syncFdReadCache();
    }
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return false;
    if ((st.mode & c.S.IFMT) != c.S.IFREG) return false;
    if (c.lseek(fd, 0, c.SEEK.CUR) < 0) return false;
    g_read_cache.fd = fd;
    g_read_cache.pos = 0;
    g_read_cache.len = 0;
    g_read_cache.active = true;
    return true;
}

fn refillFdReadCache() bool {
    while (true) {
        const n = c.read(g_read_cache.fd, &g_read_cache.buf, g_read_cache.buf.len);
        if (n < 0 and lastErrno() == .INTR) continue;
        if (n <= 0) {
            g_read_cache.pos = 0;
            g_read_cache.len = 0;
            return false;
        }
        g_read_cache.pos = 0;
        g_read_cache.len = @intCast(n);
        return true;
    }
}

/// Reads 1 byte with 8KB buffering for seekable regular files, falling back to 1-byte read for pipes/TTYs.
pub fn readByteBuffered(fd: i32) i32 {
    if (fd == 0) {
        if (g_stdin_mem) |buf| {
            if (g_stdin_mem_pos < buf.len) {
                const ch = buf[g_stdin_mem_pos];
                g_stdin_mem_pos += 1;
                return @intCast(ch);
            }
            return -1;
        }
    }
    if (ensureFdReadCache(fd)) {
        if (g_read_cache.pos >= g_read_cache.len) {
            if (!refillFdReadCache()) return -1;
        }
        const ch = g_read_cache.buf[g_read_cache.pos];
        g_read_cache.pos += 1;
        return @intCast(ch);
    }
    return bbshell_read_byte_timeout(fd, -1);
}

/// Fast raw line reader (no backslash escaping, no nchars, no timeout).
/// Returns: `true` if delimiter was found, `false` if EOF was reached before delimiter,
/// or `null` if `fd` is non-seekable (pipe/TTY) and caller should read byte-by-byte.
pub fn readLineRawBuffered(fd: i32, delim: u8, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) ?bool {
    if (fd == 0) {
        if (g_stdin_mem) |buf| {
            if (g_stdin_mem_pos >= buf.len) return false;
            const rem = buf[g_stdin_mem_pos..];
            if (std.mem.indexOfScalar(u8, rem, delim)) |idx| {
                if (idx > 0) out.appendSlice(alloc, rem[0..idx]) catch {};
                g_stdin_mem_pos += idx + 1;
                return true;
            }
            out.appendSlice(alloc, rem) catch {};
            g_stdin_mem_pos = buf.len;
            return false;
        }
    }
    if (!ensureFdReadCache(fd)) return null;
    while (true) {
        if (g_read_cache.pos >= g_read_cache.len) {
            if (!refillFdReadCache()) return false;
        }
        const chunk = g_read_cache.buf[g_read_cache.pos..g_read_cache.len];
        if (std.mem.indexOfScalar(u8, chunk, delim)) |idx| {
            if (idx > 0) out.appendSlice(alloc, chunk[0..idx]) catch {};
            g_read_cache.pos += idx + 1;
            return true;
        }
        out.appendSlice(alloc, chunk) catch {};
        g_read_cache.pos = g_read_cache.len;
    }
}

pub fn bbshell_fork() i32 {
    syncFdReadCache();
    const p = c.fork();
    if (p == 0) {
        g_stdout_capture = null;
        g_stdin_mem = null;
        g_stdin_mem_pos = 0;
        g_read_cache.active = false;
    }
    return @intCast(p);
}

pub fn bbshell_exit_now(code: i32) noreturn {
    c._exit(code & 0xFF);
}

pub fn bbshell_waitpid(pid: i32) i32 {
    var status: c_int = 0;
    var r: c.pid_t = undefined;
    while (true) {
        r = c.waitpid(pid, &status, 0);
        if (r < 0 and lastErrno() == .INTR) continue;
        break;
    }
    if (r < 0) return -1;
    const st: u32 = @bitCast(status);
    if (c.W.IFEXITED(st)) return @intCast(c.W.EXITSTATUS(st));
    if (c.W.IFSIGNALED(st)) return 128 + @as(i32, @intCast(@backingInt(c.W.TERMSIG(st))));
    return 1;
}

var g_saved_fds: [64]i32 = undefined;
var g_saved_fd_count: usize = 0;

pub fn bbshell_dup(oldfd: i32) i32 {
    const fd: c_int = if (@hasDecl(c.F, "DUPFD_CLOEXEC"))
        c.fcntl(oldfd, c.F.DUPFD_CLOEXEC, @as(c_int, 10))
    else blk: {
        const d = c.fcntl(oldfd, c.F.DUPFD, @as(c_int, 10));
        if (d >= 0) _ = c.fcntl(d, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        break :blk d;
    };
    if (fd >= 0 and g_saved_fd_count < g_saved_fds.len) {
        g_saved_fds[g_saved_fd_count] = @intCast(fd);
        g_saved_fd_count += 1;
    }
    return @intCast(fd);
}

pub fn bbshell_close_saved_fds() void {
    for (g_saved_fds[0..g_saved_fd_count]) |fd| {
        if (fd >= 0) _ = c.close(fd);
    }
    g_saved_fd_count = 0;
}

pub fn bbshell_dup2(oldfd: i32, newfd: i32) i32 {
    if (g_read_cache.active and (g_read_cache.fd == oldfd or g_read_cache.fd == newfd)) {
        syncFdReadCache();
    }
    return @intCast(c.dup2(oldfd, newfd));
}

pub fn bbshell_dup_ge(oldfd: i32, minfd: i32) i32 {
    return @intCast(c.fcntl(oldfd, c.F.DUPFD, @as(c_int, minfd)));
}

pub fn bbshell_set_nosigpipe(fd: i32) void {
    if (@hasDecl(c.F, "SETNOSIGPIPE")) {
        _ = c.fcntl(fd, c.F.SETNOSIGPIPE, @as(c_int, 1));
    }
}

pub fn bbshell_close(fd: i32) i32 {
    if (g_read_cache.active and g_read_cache.fd == fd) {
        syncFdReadCache();
    }
    for (0..g_saved_fd_count) |i| {
        if (g_saved_fds[i] == fd) {
            g_saved_fds[i] = g_saved_fds[g_saved_fd_count - 1];
            g_saved_fd_count -= 1;
            break;
        }
    }
    return @intCast(c.close(fd));
}

pub fn bbshell_lseek_set(fd: i32, offset: i64) i64 {
    if (g_read_cache.active and g_read_cache.fd == fd) {
        syncFdReadCache();
    }
    const r = c.lseek(fd, @intCast(offset), c.SEEK.SET);
    return if (r < 0) -1 else @intCast(r);
}

/// timeout_ms >= 0: poll up to timeout_ms then read 1 byte (>=0 byte, -1 EOF/err, -2 timeout).
/// timeout_ms == -1: blocking read 1 byte (>=0 byte, -1 EOF/err).
/// timeout_ms == -3: non-consuming readiness probe (returns 1 if data/EOF ready, 0 otherwise).
pub fn bbshell_read_byte_timeout(fd: i32, timeout_ms: i32) i32 {
    if (g_read_cache.active and g_read_cache.fd == fd) {
        syncFdReadCache();
    }
    if (fd == 0) {
        if (g_stdin_mem) |buf| {
            if (timeout_ms == -3) return 1;
            if (g_stdin_mem_pos < buf.len) {
                const ch = buf[g_stdin_mem_pos];
                g_stdin_mem_pos += 1;
                return @intCast(ch);
            }
            return -1;
        }
    }
    if (timeout_ms == -3) {
        var pfd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        const r = c.poll(&pfd, 1, 0);
        return if (r > 0) 1 else 0;
    }
    if (timeout_ms >= 0) {
        var pfd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        const r = c.poll(&pfd, 1, timeout_ms);
        if (r == 0) return -2;
        if (r < 0) return -1;
    }
    var ch: [1]u8 = .{0};
    while (true) {
        const n = c.read(fd, &ch, 1);
        if (n < 0 and lastErrno() == .INTR) continue;
        if (n == 1) return @intCast(ch[0]);
        return -1;
    }
}

fn mapRlimitKind(kind: i32) ?c.rlimit_resource {
    return switch (kind) {
        0 => .NOFILE,
        1 => .STACK,
        2 => .CORE,
        3 => .FSIZE,
        4 => .NPROC,
        5 => .CPU,
        6 => if (@hasDecl(c.rlimit_resource, "AS")) .AS else null,
        else => null,
    };
}

/// Returns limit value, -1 for unlimited (RLIM_INFINITY), -2 on error.
pub fn bbshell_getrlimit_val(kind: i32, hard: i32) i64 {
    const res = mapRlimitKind(kind) orelse return -2;
    var rl: c.rlimit = undefined;
    if (c.getrlimit(res, &rl) != 0) return -2;
    const v = if (hard != 0) rl.max else rl.cur;
    if (v == c.RLIM.INFINITY) return -1;
    return @intCast(v);
}

/// val == -1 means RLIM_INFINITY.
pub fn bbshell_setrlimit_val(kind: i32, val: i64, set_soft: i32, set_hard: i32) i32 {
    const res = mapRlimitKind(kind) orelse return -1;
    var rl: c.rlimit = undefined;
    if (c.getrlimit(res, &rl) != 0) return -1;
    const nv: c.rlim_t = if (val < 0) c.RLIM.INFINITY else @intCast(val);
    if (set_soft != 0) rl.cur = nv;
    if (set_hard != 0) rl.max = nv;
    return if (c.setrlimit(res, &rl) == 0) 0 else -1;
}

// ---- Idiomatic Zig wrappers ----

fn getExePathRaw(buf: *[4096]u8) ?[]const u8 {
    if (comptime builtin.os.tag.isDarwin()) {
        var sz: u32 = buf.len;
        if (c._NSGetExecutablePath(buf, &sz) == 0) {
            return std.mem.sliceTo(buf, 0);
        }
        return null;
    } else {
        const n = c.readlink("/proc/self/exe", buf, buf.len - 1);
        if (n > 0) {
            const un: usize = @intCast(n);
            buf[un] = 0;
            return buf[0..un];
        }
        return null;
    }
}

/// kind: 0=-e, 1=-f, 2=-d, 3=-r, 4=-w, 5=-x, 6=-s, 7=-L
pub fn statTest(path: []const u8, kind: i32) bool {
    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(path) orelse return false;
    var st: c.Stat = undefined;
    return switch (kind) {
        7 => c.fstatat(c.AT.FDCWD, p, &st, c.AT.SYMLINK_NOFOLLOW) == 0 and (st.mode & c.S.IFMT) == c.S.IFLNK,
        3 => c.access(p, c.R_OK) == 0,
        4 => c.access(p, c.W_OK) == 0,
        5 => c.access(p, c.X_OK) == 0,
        else => blk: {
            if (c.stat(p, &st) != 0) break :blk false;
            break :blk switch (kind) {
                0 => true,
                1 => (st.mode & c.S.IFMT) == c.S.IFREG,
                2 => (st.mode & c.S.IFMT) == c.S.IFDIR,
                6 => st.size > 0,
                else => false,
            };
        },
    };
}

/// kind: 0=-nt (newer than), 1=-ot (older than), 2=-ef (same dev+ino)
pub fn statCmp(p1: []const u8, p2: []const u8, kind: i32) bool {
    var cb1: CStrBuf = .{};
    defer cb1.deinit();
    var cb2: CStrBuf = .{};
    defer cb2.deinit();
    const s1_z = cb1.init(p1) orelse return false;
    const s2_z = cb2.init(p2) orelse return false;
    var st1: c.Stat = undefined;
    var st2: c.Stat = undefined;
    const ok1 = (c.stat(s1_z, &st1) == 0);
    const ok2 = (c.stat(s2_z, &st2) == 0);
    if (kind == 2) {
        return ok1 and ok2 and st1.dev == st2.dev and st1.ino == st2.ino;
    }
    if (kind == 0) {
        if (!ok1) return false;
        if (!ok2) return true;
        const m1 = st1.mtime();
        const m2 = st2.mtime();
        return m1.sec > m2.sec or (m1.sec == m2.sec and m1.nsec > m2.nsec);
    }
    if (kind == 1) {
        if (!ok2) return false;
        if (!ok1) return true;
        const m1 = st1.mtime();
        const m2 = st2.mtime();
        return m1.sec < m2.sec or (m1.sec == m2.sec and m1.nsec < m2.nsec);
    }
    return false;
}

pub fn fileSize(path: []const u8) i64 {
    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(path) orelse return -1;
    var st: c.Stat = undefined;
    if (c.stat(p, &st) == 0 and (st.mode & c.S.IFMT) == c.S.IFREG) {
        return @intCast(st.size);
    }
    return -1;
}

/// mode: 0=read, 1=write-trunc, 2=write-append, 3=rw, 4=write-noclobber
pub fn openRedir(path: []const u8, mode: i32) i32 {
    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(path) orelse return -1;
    var flags: c.O = .{ .ACCMODE = .RDONLY };
    if (mode == 1) {
        flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    } else if (mode == 2) {
        flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    } else if (mode == 3) {
        flags = .{ .ACCMODE = .RDWR, .CREAT = true };
    } else if (mode == 4) {
        var st: c.Stat = undefined;
        if (c.stat(p, &st) == 0) {
            if ((st.mode & c.S.IFMT) == c.S.IFREG) {
                writeErrMsg(path, "cannot overwrite existing file");
                return -1;
            }
            flags = .{ .ACCMODE = .WRONLY };
        } else {
            flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true };
        }
    }
    const fd = c.open(p, flags, @as(c_uint, 0o666));
    if (fd < 0) {
        writeErrErrno(path, lastErrno());
    }
    return @intCast(fd);
}

/// Returns a readable FD containing `data`.
/// Uses an in-memory pipe for small payloads (<= 4096 bytes) and an immediately
/// unlinked temporary file for larger payloads to prevent OS pipe-buffer deadlocks.
pub fn openHeredocFd(data: []const u8) i32 {
    if (data.len <= 4096) {
        var p: [2]c.fd_t = undefined;
        if (c.pipe(&p) != 0) return -1;
        if (data.len > 0 and !writeAllLoop(p[1], data)) {
            _ = c.close(p[0]);
            _ = c.close(p[1]);
            return -1;
        }
        _ = c.close(p[1]);
        return @intCast(p[0]);
    }

    var tmpdir: []const u8 = "/tmp";
    if (c.getenv("TMPDIR")) |t| {
        const ts = std.mem.span(t);
        if (ts.len > 0) tmpdir = ts;
    }
    while (tmpdir.len > 1 and tmpdir[tmpdir.len - 1] == '/') {
        tmpdir = tmpdir[0 .. tmpdir.len - 1];
    }

    const suffix = "/bbshell_hd_XXXXXX";
    const total_len = tmpdir.len + suffix.len;
    var stack_path: [512]u8 = undefined;
    var heap_path: ?[:0]u8 = null;
    defer if (heap_path) |h| std.heap.c_allocator.free(h);

    const tmpl: [*:0]u8 = if (total_len < stack_path.len) blk: {
        @memcpy(stack_path[0..tmpdir.len], tmpdir);
        @memcpy(stack_path[tmpdir.len..total_len], suffix);
        stack_path[total_len] = 0;
        break :blk @ptrCast(&stack_path);
    } else blk: {
        const buf = std.heap.c_allocator.allocSentinel(u8, total_len, 0) catch return -1;
        @memcpy(buf[0..tmpdir.len], tmpdir);
        @memcpy(buf[tmpdir.len..total_len], suffix);
        heap_path = buf;
        break :blk buf.ptr;
    };

    const fd = posix_ext.mkstemp(tmpl);
    if (fd >= 0) {
        _ = c.unlink(tmpl);
    } else {
        return -1;
    }
    if (!writeAllLoop(fd, data) or c.lseek(fd, 0, c.SEEK.SET) < 0) {
        _ = c.close(fd);
        return -1;
    }
    return @intCast(fd);
}

pub fn chdir(path: []const u8) i32 {
    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(path) orelse return -1;
    return @intCast(c.chdir(p));
}

pub fn setenv(name: []const u8, val: []const u8) i32 {
    var nb: CStrBuf = .{};
    defer nb.deinit();
    var vb: CStrBuf = .{};
    defer vb.deinit();
    const n = nb.init(name) orelse return -1;
    const v = vb.init(val) orelse return -1;
    return @intCast(posix_ext.setenv(n, v, 1));
}

pub fn unsetenv(name: []const u8) i32 {
    var nb: CStrBuf = .{};
    defer nb.deinit();
    const n = nb.init(name) orelse return -1;
    return @intCast(posix_ext.unsetenv(n));
}

pub fn pipe() ?[2]i32 {
    var p: [2]c.fd_t = undefined;
    if (c.pipe(&p) != 0) return null;
    return .{ @intCast(p[0]), @intCast(p[1]) };
}

pub const StdoutCaptureState = struct {
    prev_buf: ?*std.ArrayList(u8),
    prev_alloc: std.mem.Allocator,
};

var g_stdout_capture: ?*std.ArrayList(u8) = null;
var g_stdout_capture_alloc: std.mem.Allocator = undefined;

pub fn beginStdoutCapture(buf: *std.ArrayList(u8), alloc: std.mem.Allocator) StdoutCaptureState {
    const saved = StdoutCaptureState{
        .prev_buf = g_stdout_capture,
        .prev_alloc = g_stdout_capture_alloc,
    };
    g_stdout_capture = buf;
    g_stdout_capture_alloc = alloc;
    return saved;
}

pub fn endStdoutCapture(saved: StdoutCaptureState) void {
    g_stdout_capture = saved.prev_buf;
    g_stdout_capture_alloc = saved.prev_alloc;
}

pub fn writeFd(fd: i32, s: []const u8) i64 {
    if (s.len == 0) return 0;
    if (g_read_cache.active and g_read_cache.fd == fd) {
        syncFdReadCache();
    }
    if (fd == 1) {
        if (g_stdout_capture) |cap| {
            cap.appendSlice(g_stdout_capture_alloc, s) catch return -1;
            return @intCast(s.len);
        }
    }
    var written: usize = 0;
    while (written < s.len) {
        const n = c.write(fd, s.ptr + written, s.len - written);
        if (n < 0) {
            if (lastErrno() == .INTR) continue;
            return -1;
        }
        written += @intCast(n);
    }
    return @intCast(written);
}

pub fn writeStdout(s: []const u8) void {
    _ = writeFd(1, s);
}

pub fn writeStderr(s: []const u8) void {
    _ = writeFd(2, s);
}

pub fn readFd(fd: i32, buf: []u8) i64 {
    if (buf.len == 0) return 0;
    if (g_read_cache.active and g_read_cache.fd == fd) {
        syncFdReadCache();
    }
    while (true) {
        const n = c.read(fd, buf.ptr, buf.len);
        if (n < 0 and lastErrno() == .INTR) continue;
        return @intCast(n);
    }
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

pub fn readAllFdStrict(alloc: std.mem.Allocator, fd: i32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = readFd(fd, &chunk);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(alloc, chunk[0..@intCast(n)]);
    }
    return out.toOwnedSlice(alloc);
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

pub const AppendLockedResult = struct {
    written: usize,
    pre_size: usize,
    post_size: usize,
    file_ino: u64,
};

pub const ReadOffsetResult = struct {
    data: []u8,
    new_offset: usize,
    file_ino: u64,
    reset: bool,
};

pub const WriteAtomicResult = struct {
    written: usize,
    file_ino: u64,
};

fn flockRetry(fd: c.fd_t, op: c_int) c_int {
    while (true) {
        const r = c.flock(fd, op);
        if (r < 0 and lastErrno() == .INTR) continue;
        return r;
    }
}

/// Resolves symlinked history files so atomic rename targets the real file
/// without replacing the symlink itself. Fails closed (returns null) on loops or >40 hops.
fn resolveHistoryTargetPath(alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    var init_cb: CStrBuf = .{};
    defer init_cb.deinit();
    const iz = init_cb.init(path) orelse return null;
    var init_st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, iz, &init_st, c.AT.SYMLINK_NOFOLLOW) != 0) {
        return alloc.dupe(u8, path) catch null;
    }
    if ((init_st.mode & c.S.IFMT) != c.S.IFLNK) {
        return alloc.dupe(u8, path) catch null;
    }

    // Prefer kernel realpath when target exists (handles intermediate symlinked parent dirs)
    var rbuf: [4096]u8 = undefined;
    if (posix_ext.realpath(iz, &rbuf)) |rp| {
        return alloc.dupe(u8, std.mem.span(rp)) catch null;
    }

    // Fallback for dangling symlinks: walk up to 40 hops, failing closed on loops/errors
    var cur = alloc.dupe(u8, path) catch return null;
    errdefer alloc.free(cur);
    var hops: usize = 0;
    while (hops < 40) : (hops += 1) {
        var cb: CStrBuf = .{};
        defer cb.deinit();
        const cz = cb.init(cur) orelse {
            alloc.free(cur);
            return null;
        };
        var st: c.Stat = undefined;
        if (c.fstatat(c.AT.FDCWD, cz, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return cur;
        if ((st.mode & c.S.IFMT) != c.S.IFLNK) return cur;
        var lbuf: [4096]u8 = undefined;
        const rn = posix_ext.readlink(cz, &lbuf, lbuf.len);
        if (rn <= 0 or @as(usize, @intCast(rn)) >= lbuf.len) {
            alloc.free(cur);
            return null;
        }
        const target = lbuf[0..@intCast(rn)];
        const next: []u8 = if (target.len > 0 and target[0] == '/')
            (alloc.dupe(u8, target) catch {
                alloc.free(cur);
                return null;
            })
        else blk: {
            const dir = std.fs.path.dirname(cur) orelse ".";
            break :blk std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, target }) catch {
                alloc.free(cur);
                return null;
            };
        };
        alloc.free(cur);
        cur = next;
    }
    alloc.free(cur);
    return null;
}

fn acquireSidecarLock(target: []const u8, lock_op: c_int) ?c.fd_t {
    const alloc = std.heap.c_allocator;
    const lock_path = std.fmt.allocPrint(alloc, "{s}.lock", .{target}) catch return null;
    defer alloc.free(lock_path);
    var cb: CStrBuf = .{};
    defer cb.deinit();
    const lz = cb.init(lock_path) orelse return null;
    const flags: c.O = .{ .ACCMODE = .RDWR, .CREAT = true };
    const fd = c.open(lz, flags, @as(c_uint, 0o600));
    if (fd < 0) return null;
    if (flockRetry(fd, lock_op) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

fn releaseSidecarLock(fd: c.fd_t) void {
    _ = c.flock(fd, c.LOCK.UN);
    _ = c.close(fd);
}

/// Appends `data` to `path` atomically across processes using a sidecar `flock(LOCK_EX)` + `O_APPEND`.
/// Returns pre/post sizes and target inode so callers can detect concurrent external writes or rewrites.
pub fn appendFileLocked(path: []const u8, data: []const u8) ?AppendLockedResult {
    const alloc = std.heap.c_allocator;
    const target = resolveHistoryTargetPath(alloc, path) orelse return null;
    defer alloc.free(target);
    const lock_fd = acquireSidecarLock(target, c.LOCK.EX) orelse return null;
    defer releaseSidecarLock(lock_fd);

    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(target) orelse return null;
    const flags: c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    const fd = c.open(p, flags, @as(c_uint, 0o600));
    if (fd < 0) return null;
    defer _ = c.close(fd);

    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0 or st.size < 0) return null;
    const pre_size: usize = @intCast(st.size);
    const ino: u64 = @intCast(st.ino);
    if (data.len > 0) {
        if (!writeAllLoop(fd, data)) return null;
    }
    const post = c.lseek(fd, 0, c.SEEK.END);
    const post_size: usize = if (post > 0) @intCast(post) else pre_size + data.len;
    return .{
        .written = data.len,
        .pre_size = pre_size,
        .post_size = post_size,
        .file_ino = ino,
    };
}

/// Reads bytes from `path` starting at `start_offset` under sidecar `flock(LOCK_SH)`.
/// Sets `reset = true` and reads from offset 0 if the inode changed or the file shrank below `start_offset`.
pub fn readFileFromOffsetLocked(
    alloc: std.mem.Allocator,
    path: []const u8,
    start_offset: usize,
    prev_ino: u64,
) ?ReadOffsetResult {
    const target = resolveHistoryTargetPath(std.heap.c_allocator, path) orelse return null;
    defer std.heap.c_allocator.free(target);
    const lock_fd = acquireSidecarLock(target, c.LOCK.SH) orelse return null;
    defer releaseSidecarLock(lock_fd);

    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(target) orelse return null;
    const flags: c.O = .{ .ACCMODE = .RDONLY };
    const fd = c.open(p, flags, @as(c_uint, 0));
    if (fd < 0) return null;
    defer _ = c.close(fd);

    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0 or st.size < 0) return null;
    const fsz: usize = @intCast(st.size);
    const ino: u64 = @intCast(st.ino);
    const reset = (prev_ino != 0 and ino != prev_ino) or (start_offset > fsz);
    const eff_off: usize = if (reset) 0 else start_offset;
    if (eff_off == fsz) {
        return .{ .data = &.{}, .new_offset = fsz, .file_ino = ino, .reset = reset };
    }
    if (eff_off > 0 and c.lseek(fd, @intCast(eff_off), c.SEEK.SET) < 0) return null;
    const data = readAllFdStrict(alloc, fd) catch return null;
    return .{
        .data = data,
        .new_offset = eff_off + data.len,
        .file_ino = ino,
        .reset = reset,
    };
}

fn writeTargetAtomicUnlocked(target: []const u8, data: []const u8) ?WriteAtomicResult {
    var path_cb: CStrBuf = .{};
    defer path_cb.deinit();
    const path_z = path_cb.init(target) orelse return null;

    var mode: c.mode_t = 0o600;
    var old_st: c.Stat = undefined;
    if (c.stat(path_z, &old_st) == 0) {
        mode = @intCast(old_st.mode & 0o777);
    }

    const suffix = ".tmp.XXXXXX";
    const total_len = target.len + suffix.len;
    var stack_buf: [512]u8 = undefined;
    var heap_buf: ?[:0]u8 = null;
    defer if (heap_buf) |h| std.heap.c_allocator.free(h);

    const tmpl: [*:0]u8 = if (total_len < stack_buf.len) blk: {
        @memcpy(stack_buf[0..target.len], target);
        @memcpy(stack_buf[target.len..total_len], suffix);
        stack_buf[total_len] = 0;
        break :blk @ptrCast(&stack_buf);
    } else blk: {
        const buf = std.heap.c_allocator.allocSentinel(u8, total_len, 0) catch return null;
        @memcpy(buf[0..target.len], target);
        @memcpy(buf[target.len..total_len], suffix);
        heap_buf = buf;
        break :blk buf.ptr;
    };

    const fd = posix_ext.mkstemp(tmpl);
    if (fd < 0) return null;
    _ = posix_ext.fchmod(fd, mode);

    const ok = writeAllLoop(fd, data);
    var new_st: c.Stat = undefined;
    const stat_ok = c.fstat(fd, &new_st) == 0;
    const closed = c.close(fd) == 0;
    if (!ok or !closed) {
        _ = c.unlink(tmpl);
        return null;
    }
    if (c.rename(tmpl, path_z) != 0) {
        _ = c.unlink(tmpl);
        return null;
    }
    return .{
        .written = data.len,
        .file_ino = if (stat_ok) @intCast(new_st.ino) else 0,
    };
}

/// Atomically writes `data` to `path` under sidecar `flock(LOCK_EX)`, preserving symlinks and mode.
pub fn writeFileAtomic(path: []const u8, data: []const u8) ?WriteAtomicResult {
    const target = resolveHistoryTargetPath(std.heap.c_allocator, path) orelse return null;
    defer std.heap.c_allocator.free(target);
    const lock_fd = acquireSidecarLock(target, c.LOCK.EX) orelse return null;
    defer releaseSidecarLock(lock_fd);
    return writeTargetAtomicUnlocked(target, data);
}

/// Reads the latest history file under sidecar `flock(LOCK_EX)`, filters out exact matches
/// to `deleted_line` (preserving concurrent writes from other tabs), and atomically rewrites it.
pub fn filterDeleteHistoryFileLocked(
    alloc: std.mem.Allocator,
    path: []const u8,
    deleted_line: []const u8,
) ?WriteAtomicResult {
    const target = resolveHistoryTargetPath(std.heap.c_allocator, path) orelse return null;
    defer std.heap.c_allocator.free(target);
    const lock_fd = acquireSidecarLock(target, c.LOCK.EX) orelse return null;
    defer releaseSidecarLock(lock_fd);

    var cb: CStrBuf = .{};
    defer cb.deinit();
    const p = cb.init(target) orelse return null;
    const flags: c.O = .{ .ACCMODE = .RDONLY };
    const fd = c.open(p, flags, @as(c_uint, 0));
    if (fd < 0) return null;
    const content = readAllFdStrict(alloc, fd) catch {
        _ = c.close(fd);
        return null;
    };
    _ = c.close(fd);
    defer if (content.len > 0) alloc.free(content);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, deleted_line)) continue;
        out.appendSlice(alloc, line) catch return null;
        out.append(alloc, '\n') catch return null;
    }
    return writeTargetAtomicUnlocked(target, out.items);
}

/// Lists directory entries sorted lexicographically; directories are suffixed with '/'.
/// Uses `dirent.type` (`d_type`) to avoid per-entry `stat()` syscalls on regular files.
pub fn listDirEntries(alloc: std.mem.Allocator, dir: []const u8) [][]u8 {
    var dir_cb: CStrBuf = .{};
    defer dir_cb.deinit();
    const dir_z = dir_cb.init(dir) orelse return &.{};
    const d = c.opendir(dir_z) orelse return &.{};
    defer _ = c.closedir(d);

    var results: std.ArrayList([]u8) = .empty;
    var path_buf: [4096]u8 = undefined;

    while (c.readdir(d)) |ent| {
        const name: []const u8 = if (comptime @hasField(c.dirent, "namlen"))
            ent.name[0..ent.namlen]
        else
            std.mem.sliceTo(&ent.name, 0);

        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

        var is_dir = false;
        if (ent.type == c.DT.DIR) {
            is_dir = true;
        } else if (ent.type == c.DT.UNKNOWN or ent.type == c.DT.LNK) {
            const need_slash = dir.len > 0 and dir[dir.len - 1] != '/';
            const full_len = dir.len + (if (need_slash) @as(usize, 1) else 0) + name.len;
            var heap_full: ?[:0]u8 = null;
            defer if (heap_full) |h| std.heap.c_allocator.free(h);

            const full_z: ?[*:0]const u8 = if (full_len < path_buf.len) blk: {
                var p: usize = 0;
                if (dir.len > 0) {
                    @memcpy(path_buf[0..dir.len], dir);
                    p = dir.len;
                }
                if (need_slash) {
                    path_buf[p] = '/';
                    p += 1;
                }
                @memcpy(path_buf[p .. p + name.len], name);
                path_buf[p + name.len] = 0;
                break :blk @ptrCast(&path_buf);
            } else blk: {
                const buf = std.heap.c_allocator.allocSentinel(u8, full_len, 0) catch break :blk null;
                var p: usize = 0;
                if (dir.len > 0) {
                    @memcpy(buf[0..dir.len], dir);
                    p = dir.len;
                }
                if (need_slash) {
                    buf[p] = '/';
                    p += 1;
                }
                @memcpy(buf[p .. p + name.len], name);
                heap_full = buf;
                break :blk buf.ptr;
            };

            if (full_z) |fz| {
                var st: c.Stat = undefined;
                if (c.stat(fz, &st) == 0 and (st.mode & c.S.IFMT) == c.S.IFDIR) {
                    is_dir = true;
                }
            }
        }

        const out_len = name.len + (if (is_dir) @as(usize, 1) else 0);
        const entry = alloc.alloc(u8, out_len) catch continue;
        @memcpy(entry[0..name.len], name);
        if (is_dir) entry[name.len] = '/';
        results.append(alloc, entry) catch {};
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
    const r = c.getcwd(&buf, buf.len) orelse return alloc.dupe(u8, "") catch &.{};
    const s = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(r)), 0);
    return alloc.dupe(u8, s) catch &.{};
}

pub fn exeDir(alloc: std.mem.Allocator) []u8 {
    var raw: [4096]u8 = undefined;
    const raw_slice = getExePathRaw(&raw) orelse return alloc.dupe(u8, "") catch &.{};
    raw[raw_slice.len] = 0;
    var resolved: [4096]u8 = undefined;
    const full: []const u8 = if (c.realpath(@ptrCast(&raw), &resolved)) |rp|
        std.mem.span(rp)
    else
        raw_slice;
    const slash = std.mem.lastIndexOfScalar(u8, full, '/') orelse return alloc.dupe(u8, "") catch &.{};
    if (slash == 0) return alloc.dupe(u8, "/") catch &.{};
    return alloc.dupe(u8, full[0..slash]) catch &.{};
}

pub fn gethostnameStr(alloc: std.mem.Allocator) []u8 {
    var buf: [256]u8 = undefined;
    if (c.gethostname(&buf, buf.len) != 0) return alloc.dupe(u8, "localhost") catch &.{};
    buf[buf.len - 1] = 0;
    return alloc.dupe(u8, std.mem.sliceTo(&buf, 0)) catch &.{};
}

pub fn ostypeStr(alloc: std.mem.Allocator) []u8 {
    const s: []const u8 = if (comptime builtin.os.tag.isDarwin())
        "darwin"
    else if (comptime builtin.os.tag == .linux)
        "linux-gnu"
    else
        "unix";
    return alloc.dupe(u8, s) catch &.{};
}

pub fn strftimeStr(alloc: std.mem.Allocator, fmt: []const u8) []u8 {
    var fb: CStrBuf = .{};
    defer fb.deinit();
    const f = fb.init(if (fmt.len > 0) fmt else "%X") orelse return alloc.dupe(u8, "") catch &.{};
    var now = posix_ext.time(null);
    var tm_buf: Tm = .{};
    if (posix_ext.localtime_r(&now, &tm_buf) == null) return alloc.dupe(u8, "") catch &.{};
    var buf: [128]u8 = undefined;
    const n = posix_ext.strftime(&buf, buf.len, f, &tm_buf);
    if (n == 0) return alloc.dupe(u8, "") catch &.{};
    return alloc.dupe(u8, buf[0..n]) catch &.{};
}

pub fn getenvOpt(alloc: std.mem.Allocator, name: []const u8) ?[]u8 {
    var nb: CStrBuf = .{};
    defer nb.deinit();
    const n = nb.init(name) orelse return null;
    const v = c.getenv(n) orelse return null;
    return alloc.dupe(u8, std.mem.span(v)) catch null;
}

pub const SpawnFdDup = struct {
    old_fd: i32,
    new_fd: i32,
};

/// Spawns an external executable directly via `posix_spawn` (on macOS), avoiding `fork()`.
/// Returns child pid (> 0) on success, or null to fall back to `fork() + execArgv()`.
pub fn spawnExternal(
    alloc: std.mem.Allocator,
    resolved_path: []const u8,
    argv: []const []const u8,
    dups: []const SpawnFdDup,
    closes: []const i32,
) ?i32 {
    if (comptime !builtin.os.tag.isDarwin()) return null;
    if (resolved_path.len == 0 or argv.len == 0) return null;
    syncFdReadCache();

    var path_cb: CStrBuf = .{};
    defer path_cb.deinit();
    const path_z = path_cb.init(resolved_path) orelse return null;

    var c_args = alloc.allocSentinel(?[*:0]const u8, argv.len, null) catch return null;
    defer alloc.free(c_args);

    var owned = alloc.alloc([:0]u8, argv.len) catch return null;
    var initialized: usize = 0;
    defer {
        for (owned[0..initialized]) |s| alloc.free(s);
        alloc.free(owned);
    }
    for (argv, 0..) |a, i| {
        const z = alloc.allocSentinel(u8, a.len, 0) catch return null;
        if (a.len > 0) @memcpy(z[0..a.len], a);
        owned[i] = z;
        c_args[i] = z.ptr;
        initialized = i + 1;
    }

    var fa: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&fa) != 0) return null;
    defer _ = c.posix_spawn_file_actions_destroy(&fa);

    for (dups) |d| {
        if (d.old_fd != d.new_fd) {
            if (c.posix_spawn_file_actions_adddup2(&fa, d.old_fd, d.new_fd) != 0) return null;
        }
    }
    for (closes) |cfd| {
        if (cfd >= 0) {
            _ = c.posix_spawn_file_actions_addclose(&fa, cfd);
        }
    }

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return null;
    defer _ = c.posix_spawnattr_destroy(&attr);

    var sigdef: c.sigset_t = std.mem.zeroes(c.sigset_t);
    _ = c.sigfillset(&sigdef);
    _ = posix_ext.posix_spawnattr_setsigdefault(&attr, &sigdef);
    _ = c.posix_spawnattr_setflags(&attr, .{ .SETSIGDEF = true });

    var pid: c.pid_t = 0;
    const rc = c.posix_spawn(&pid, path_z, &fa, &attr, c_args.ptr, @ptrCast(c.environ));
    if (rc != 0 or pid <= 0) return null;
    return @intCast(pid);
}

pub fn execArgv(alloc: std.mem.Allocator, argv: []const []const u8) i32 {
    if (argv.len == 0) return 127;
    syncFdReadCache();

    var c_args = alloc.allocSentinel(?[*:0]const u8, argv.len, null) catch return 126;
    defer alloc.free(c_args);

    var owned = alloc.alloc([:0]u8, argv.len) catch return 126;
    var initialized: usize = 0;
    defer {
        for (owned[0..initialized]) |s| alloc.free(s);
        alloc.free(owned);
    }

    for (argv, 0..) |a, i| {
        const z = alloc.allocSentinel(u8, a.len, 0) catch return 126;
        if (a.len > 0) @memcpy(z[0..a.len], a);
        owned[i] = z;
        c_args[i] = z.ptr;
        initialized = i + 1;
    }

    const cmd0 = owned[0];
    if (std.mem.indexOfScalar(u8, argv[0], '/') != null) {
        _ = posix_ext.execv(cmd0.ptr, c_args.ptr);
        if (lastErrno() == .NOEXEC) {
            var self_buf: [4096]u8 = undefined;
            if (getExePathRaw(&self_buf)) |self_slice| {
                self_buf[self_slice.len] = 0;
                const self_z: [*:0]const u8 = @ptrCast(&self_buf);
                if (alloc.allocSentinel(?[*:0]const u8, argv.len + 1, null)) |sh_argv| {
                    defer alloc.free(sh_argv);
                    sh_argv[0] = self_z;
                    for (0..argv.len) |k| {
                        sh_argv[k + 1] = c_args[k];
                    }
                    _ = posix_ext.execv(self_z, sh_argv.ptr);
                } else |_| {}
            }
        }
    } else {
        _ = posix_ext.execvp(cmd0.ptr, c_args.ptr);
    }

    const err = lastErrno();
    writeErrErrno(argv[0], err);
    return if (err == .NOENT) 127 else 126;
}
