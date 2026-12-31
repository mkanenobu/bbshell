#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static char *dup_cstr(const uint8_t *ptr, size_t len) {
    char *s = (char *)malloc(len + 1);
    if (!s) return NULL;
    if (len > 0 && ptr) {
        memcpy(s, ptr, len);
    }
    s[len] = '\0';
    return s;
}

/* ---- Minimal POSIX TTY raw mode (for built-in readline) ---- */

static struct termios g_orig_termios;
static int g_raw_active = 0;
static volatile sig_atomic_t g_winch_seen = 0;

static void winch_handler(int sig) {
    (void)sig;
    g_winch_seen = 1;
}

int32_t bbshell_tty_raw_enter(void) {
    if (!isatty(STDIN_FILENO)) return -1;
    if (tcgetattr(STDIN_FILENO, &g_orig_termios) != 0) return -1;
    struct termios raw = g_orig_termios;
    raw.c_iflag &= ~(unsigned long)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag |= (unsigned long)(OPOST);
    raw.c_cflag |= (unsigned long)(CS8);
    raw.c_lflag &= ~(unsigned long)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) return -1;
#ifdef SIGWINCH
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = winch_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGWINCH, &sa, NULL);
#endif
    g_winch_seen = 0;
    g_raw_active = 1;
    return 0;
}

void bbshell_tty_raw_leave(void) {
    if (g_raw_active) {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_orig_termios);
#ifdef SIGWINCH
        signal(SIGWINCH, SIG_DFL);
#endif
        g_raw_active = 0;
    }
}

int32_t bbshell_tty_cols(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return (int32_t)ws.ws_col;
    }
    return 80;
}

int32_t bbshell_tty_rows(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0) {
        return (int32_t)ws.ws_row;
    }
    return 24;
}

/* Reads 1 byte from stdin: >=0 byte value, -1 EOF/error, -2 SIGWINCH resize occurred. */
int32_t bbshell_tty_read_byte(void) {
    if (g_winch_seen) {
        g_winch_seen = 0;
        return -2;
    }
    uint8_t ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) return (int32_t)ch;
    if (n < 0 && errno == EINTR) {
        if (g_winch_seen) {
            g_winch_seen = 0;
            return -2;
        }
        return -2;
    }
    return -1;
}

/* Directory listing helper for Tab completion (NUL-separated names; dirs suffixed with '/'). */
static char *g_dir_buf = NULL;
static size_t g_dir_len = 0;

int32_t bbshell_list_dir_begin(const uint8_t *dir_ptr, size_t dir_len, uint64_t *out_bytes) {
    if (g_dir_buf) {
        free(g_dir_buf);
        g_dir_buf = NULL;
        g_dir_len = 0;
    }
    if (out_bytes) *out_bytes = 0;
    char *dir_path = dup_cstr(dir_ptr, dir_len);
    if (!dir_path) return 0;
    DIR *d = opendir(dir_path);
    if (!d) {
        free(dir_path);
        return 0;
    }
    size_t cap = 4096;
    size_t len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        closedir(d);
        free(dir_path);
        return 0;
    }
    int32_t count = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        const char *name = ent->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        size_t nlen = strlen(name);
        /* Check if entry is a directory */
        int is_dir = 0;
        size_t full_len = dir_len + 1 + nlen + 1;
        char *full = (char *)malloc(full_len);
        if (full) {
            memcpy(full, dir_path, dir_len);
            size_t p = dir_len;
            if (p > 0 && full[p - 1] != '/') full[p++] = '/';
            memcpy(full + p, name, nlen + 1);
            struct stat st;
            if (stat(full, &st) == 0 && S_ISDIR(st.st_mode)) {
                is_dir = 1;
            }
            free(full);
        }
        size_t need = len + nlen + (is_dir ? 2 : 1);
        if (need > cap) {
            while (cap < need) cap *= 2;
            char *nb = (char *)realloc(buf, cap);
            if (!nb) break;
            buf = nb;
        }
        memcpy(buf + len, name, nlen);
        len += nlen;
        if (is_dir) buf[len++] = '/';
        buf[len++] = '\0';
        count++;
    }
    closedir(d);
    free(dir_path);
    g_dir_buf = buf;
    g_dir_len = len;
    if (out_bytes) *out_bytes = (uint64_t)len;
    return count;
}

void bbshell_list_dir_take(uint8_t *dst_ptr, size_t dst_len) {
    if (g_dir_buf) {
        size_t n = g_dir_len < dst_len ? g_dir_len : dst_len;
        if (n > 0 && dst_ptr) memcpy(dst_ptr, g_dir_buf, n);
        free(g_dir_buf);
        g_dir_buf = NULL;
        g_dir_len = 0;
    }
}

/* ---- Signals ---- */

static volatile sig_atomic_t g_pending_sigs[32];

static void sigint_noop(int sig) {
    if (sig >= 0 && sig < 32) {
        g_pending_sigs[sig] = 1;
    }
}

static void trap_handler(int sig) {
    if (sig >= 0 && sig < 32) {
        g_pending_sigs[sig] = 1;
    }
}

void bbshell_setup_interactive_signals(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = sigint_noop;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    signal(SIGQUIT, SIG_IGN);
    signal(SIGTSTP, SIG_IGN);
    signal(SIGTTIN, SIG_IGN);
    signal(SIGTTOU, SIG_IGN);
}

void bbshell_reset_child_signals(void) {
    signal(SIGINT, SIG_DFL);
    signal(SIGQUIT, SIG_DFL);
    signal(SIGTSTP, SIG_DFL);
    signal(SIGTTIN, SIG_DFL);
    signal(SIGTTOU, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    signal(SIGHUP, SIG_DFL);
}

/* mode: 0=default, 1=ignore, 2=trap_handler */
int32_t bbshell_set_signal_mode(int32_t sig, int32_t mode) {
    if (sig <= 0 || sig >= 32) return -1;
    g_pending_sigs[sig] = 0;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    if (mode == 0) sa.sa_handler = SIG_DFL;
    else if (mode == 1) sa.sa_handler = SIG_IGN;
    else sa.sa_handler = trap_handler;
    sigemptyset(&sa.sa_mask);
    return sigaction(sig, &sa, NULL) == 0 ? 0 : -1;
}

uint64_t bbshell_take_pending_signals(void) {
    uint64_t mask = 0;
    for (int i = 1; i < 32; i++) {
        if (g_pending_sigs[i]) {
            g_pending_sigs[i] = 0;
            mask |= (1ULL << (unsigned)i);
        }
    }
    return mask;
}

int32_t bbshell_kill_self(int32_t sig) {
    return (int32_t)kill(getpid(), sig);
}

int32_t bbshell_setpgid(int32_t pid, int32_t pgid) {
    return (int32_t)setpgid((pid_t)pid, (pid_t)pgid);
}

int32_t bbshell_getpgrp(void) {
    return (int32_t)getpgrp();
}

int32_t bbshell_tcsetpgrp(int32_t fd, int32_t pgid) {
    return (int32_t)tcsetpgrp(fd, (pid_t)pgid);
}

int32_t bbshell_kill_pgrp(int32_t pgid, int32_t sig) {
    if (pgid <= 0) return -1;
    return (int32_t)kill((pid_t)(-pgid), sig);
}

int32_t bbshell_sig_cont(void) {
    return (int32_t)SIGCONT;
}

/*
 * waitpid wrapper with WNOHANG / WUNTRACED support.
 * Returns: >0 (waited pid), 0 (still running with nohang), -1 (error/ECHILD).
 * out_kind: 0=running, 1=exited, 2=signaled, 3=stopped
 * out_code: exit status (128+sig for signaled/stopped)
 */
int32_t bbshell_waitpid_opts(int32_t pid, int32_t nohang, int32_t untraced,
                         int32_t *out_kind, int32_t *out_code) {
    int opts = 0;
    if (nohang) opts |= WNOHANG;
    if (untraced) opts |= WUNTRACED;
    int status = 0;
    pid_t r;
    do {
        r = waitpid((pid_t)pid, &status, opts);
    } while (r < 0 && errno == EINTR);
    if (r <= 0) {
        if (out_kind) *out_kind = 0;
        if (out_code) *out_code = 0;
        return (int32_t)r;
    }
    if (WIFEXITED(status)) {
        if (out_kind) *out_kind = 1;
        if (out_code) *out_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        if (out_kind) *out_kind = 2;
        if (out_code) *out_code = 128 + WTERMSIG(status);
    } else if (WIFSTOPPED(status)) {
        if (out_kind) *out_kind = 3;
        if (out_code) *out_code = 128 + WSTOPSIG(status);
    } else {
        if (out_kind) *out_kind = 1;
        if (out_code) *out_code = 1;
    }
    return (int32_t)r;
}

/* ---- Process & FD primitives ---- */

int32_t bbshell_isatty(int32_t fd) {
    return isatty(fd) ? 1 : 0;
}

int64_t bbshell_time_sec(void) {
    return (int64_t)time(NULL);
}

int64_t bbshell_time_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
    }
    return 0;
}

int32_t bbshell_getuid(void) {
    return (int32_t)getuid();
}

int32_t bbshell_geteuid(void) {
    return (int32_t)geteuid();
}

int32_t bbshell_umask(int32_t mask) {
    if (mask < 0) {
        mode_t cur = umask(0);
        umask(cur);
        return (int32_t)cur;
    }
    return (int32_t)umask((mode_t)mask);
}

int32_t bbshell_kill_pid(int32_t pid, int32_t sig) {
    return (int32_t)kill((pid_t)pid, sig);
}

int32_t bbshell_getpid(void) {
    return (int32_t)getpid();
}

static void write_stderr_cstr(const char *s) {
    if (!s) return;
    size_t n = strlen(s);
    while (n > 0) {
        ssize_t w = write(STDERR_FILENO, s, n);
        if (w <= 0) break;
        s += (size_t)w;
        n -= (size_t)w;
    }
}

static void write_err_msg(const char *subject, const char *detail) {
    write_stderr_cstr("bbshell: ");
    write_stderr_cstr(subject);
    write_stderr_cstr(": ");
    write_stderr_cstr(detail);
    write_stderr_cstr("\n");
}

int32_t bbshell_fork(void) {
    pid_t p = fork();
    return (int32_t)p;
}

void bbshell_exit_now(int32_t code) {
    _exit(code & 0xFF);
}

/* argv_packed contains NUL-terminated arguments concatenated together. */
int32_t bbshell_execvp_packed(const uint8_t *packed, size_t packed_len) {
    if (!packed || packed_len == 0) {
        return 127;
    }
    size_t count = 0;
    for (size_t i = 0; i < packed_len; i++) {
        if (packed[i] == 0) count++;
    }
    if (count == 0) return 127;

    char *buf = (char *)malloc(packed_len + 1);
    if (!buf) return 126;
    memcpy(buf, packed, packed_len);
    buf[packed_len] = '\0';

    char **argv = (char **)calloc(count + 1, sizeof(char *));
    if (!argv) {
        free(buf);
        return 126;
    }

    size_t idx = 0;
    size_t pos = 0;
    while (pos < packed_len && idx < count) {
        argv[idx++] = buf + pos;
        while (pos < packed_len && buf[pos] != '\0') pos++;
        pos++;
    }
    argv[idx] = NULL;

    if (strchr(argv[0], '/') != NULL) {
        execv(argv[0], argv);
        if (errno == ENOEXEC) {
            char self_path[4096];
            int have_self = 0;
#ifdef __APPLE__
            uint32_t sz = (uint32_t)sizeof(self_path);
            if (_NSGetExecutablePath(self_path, &sz) == 0) {
                have_self = 1;
            }
#else
            ssize_t n = readlink("/proc/self/exe", self_path, sizeof(self_path) - 1);
            if (n > 0) {
                self_path[n] = '\0';
                have_self = 1;
            }
#endif
            if (have_self) {
                char **sh_argv = (char **)calloc(count + 2, sizeof(char *));
                if (sh_argv) {
                    sh_argv[0] = self_path;
                    for (size_t k = 0; k < count; k++) {
                        sh_argv[k + 1] = argv[k];
                    }
                    sh_argv[count + 1] = NULL;
                    execv(self_path, sh_argv);
                    free(sh_argv);
                }
            }
        }
    } else {
        execvp(argv[0], argv);
    }
    int err = errno;
    write_err_msg(argv[0], strerror(err));
    free(argv);
    free(buf);
    return (err == ENOENT) ? 127 : 126;
}

int32_t bbshell_waitpid(int32_t pid) {
    int status = 0;
    pid_t r;
    do {
        r = waitpid((pid_t)pid, &status, 0);
    } while (r < 0 && errno == EINTR);
    if (r < 0) return -1;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 1;
}

int32_t bbshell_pipe(int32_t *fds, size_t len) {
    if (!fds || len < 2) return -1;
    int p[2];
    if (pipe(p) != 0) return -1;
    fds[0] = (int32_t)p[0];
    fds[1] = (int32_t)p[1];
    return 0;
}

static int write_all_loop(int fd, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

/*
 * Returns a readable FD containing `data[0..len]`.
 * Uses an in-memory pipe for small payloads (<= 4096 bytes) and an immediately
 * unlinked temporary file for larger payloads to prevent OS pipe-buffer deadlocks.
 */
int32_t bbshell_open_heredoc_fd(const uint8_t *data, size_t len) {
    if (len <= 4096) {
        int p[2];
        if (pipe(p) != 0) return -1;
        if (len > 0 && write_all_loop(p[1], data, len) != 0) {
            close(p[0]);
            close(p[1]);
            return -1;
        }
        close(p[1]);
        return (int32_t)p[0];
    }

    const char *tmpdir = getenv("TMPDIR");
    if (!tmpdir || tmpdir[0] == '\0') tmpdir = "/tmp";
    size_t tlen = strlen(tmpdir);
    while (tlen > 1 && tmpdir[tlen - 1] == '/') tlen--;

    const char *suffix = "/bbshell_hd_XXXXXX";
    size_t slen = strlen(suffix);
    char *path = (char *)malloc(tlen + slen + 1);
    if (!path) return -1;
    memcpy(path, tmpdir, tlen);
    memcpy(path + tlen, suffix, slen + 1);

    int fd = mkstemp(path);
    if (fd >= 0) {
        unlink(path);
    }
    free(path);
    if (fd < 0) return -1;

    if (write_all_loop(fd, data, len) != 0 || lseek(fd, 0, SEEK_SET) < 0) {
        close(fd);
        return -1;
    }
    return (int32_t)fd;
}

static int32_t g_saved_fds[64];
static size_t g_saved_fd_count = 0;

int32_t bbshell_dup(int32_t oldfd) {
#ifdef F_DUPFD_CLOEXEC
    int fd = fcntl(oldfd, F_DUPFD_CLOEXEC, 10);
#else
    int fd = fcntl(oldfd, F_DUPFD, 10);
    if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
#endif
    if (fd >= 0 && g_saved_fd_count < 64) {
        g_saved_fds[g_saved_fd_count++] = (int32_t)fd;
    }
    return (int32_t)fd;
}

void bbshell_close_saved_fds(void) {
    for (size_t i = 0; i < g_saved_fd_count; i++) {
        if (g_saved_fds[i] >= 0) {
            close(g_saved_fds[i]);
        }
    }
    g_saved_fd_count = 0;
}

int32_t bbshell_dup2(int32_t oldfd, int32_t newfd) {
    return (int32_t)dup2(oldfd, newfd);
}

int32_t bbshell_dup_ge(int32_t oldfd, int32_t minfd) {
    return (int32_t)fcntl(oldfd, F_DUPFD, minfd);
}

void bbshell_set_nosigpipe(int32_t fd) {
#ifdef F_SETNOSIGPIPE
    (void)fcntl(fd, F_SETNOSIGPIPE, 1);
#else
    (void)fd;
#endif
}

static int map_rlimit_kind(int32_t kind) {
    switch (kind) {
        case 0: return RLIMIT_NOFILE;
        case 1: return RLIMIT_STACK;
        case 2: return RLIMIT_CORE;
        case 3: return RLIMIT_FSIZE;
        case 4: return RLIMIT_NPROC;
        case 5: return RLIMIT_CPU;
#ifdef RLIMIT_AS
        case 6: return RLIMIT_AS;
#endif
        default: return -1;
    }
}

/* Returns limit value, -1 for unlimited (RLIM_INFINITY), -2 on error. */
int64_t bbshell_getrlimit_val(int32_t kind, int32_t hard) {
    int res = map_rlimit_kind(kind);
    if (res < 0) return -2;
    struct rlimit rl;
    if (getrlimit(res, &rl) != 0) return -2;
    rlim_t v = hard ? rl.rlim_max : rl.rlim_cur;
    if (v == RLIM_INFINITY) return -1;
    return (int64_t)v;
}

/* val == -1 means RLIM_INFINITY. */
int32_t bbshell_setrlimit_val(int32_t kind, int64_t val, int32_t set_soft, int32_t set_hard) {
    int res = map_rlimit_kind(kind);
    if (res < 0) return -1;
    struct rlimit rl;
    if (getrlimit(res, &rl) != 0) return -1;
    rlim_t nv = (val < 0) ? RLIM_INFINITY : (rlim_t)val;
    if (set_soft) rl.rlim_cur = nv;
    if (set_hard) rl.rlim_max = nv;
    return setrlimit(res, &rl) == 0 ? 0 : -1;
}

int32_t bbshell_close(int32_t fd) {
    for (size_t i = 0; i < g_saved_fd_count; i++) {
        if (g_saved_fds[i] == fd) {
            g_saved_fds[i] = g_saved_fds[g_saved_fd_count - 1];
            g_saved_fd_count--;
            break;
        }
    }
    return (int32_t)close(fd);
}

/* mode: 0=read, 1=write-trunc, 2=write-append, 3=rw, 4=write-noclobber */
int32_t bbshell_open_redir(const uint8_t *path_ptr, size_t path_len, int32_t mode) {
    char *path = dup_cstr(path_ptr, path_len);
    if (!path) return -1;
    int flags = O_RDONLY;
    if (mode == 1) flags = O_WRONLY | O_CREAT | O_TRUNC;
    else if (mode == 2) flags = O_WRONLY | O_CREAT | O_APPEND;
    else if (mode == 3) flags = O_RDWR | O_CREAT;
    else if (mode == 4) {
        struct stat st;
        if (stat(path, &st) == 0) {
            if (S_ISREG(st.st_mode)) {
                write_err_msg(path, "cannot overwrite existing file");
                free(path);
                return -1;
            }
            flags = O_WRONLY;
        } else {
            flags = O_WRONLY | O_CREAT | O_EXCL;
        }
    }
    int fd = open(path, flags, 0666);
    if (fd < 0) {
        write_err_msg(path, strerror(errno));
    }
    free(path);
    return (int32_t)fd;
}

int64_t bbshell_gethostname(uint8_t *buf, size_t len) {
    if (!buf || len == 0) return -1;
    char tmp[256];
    if (gethostname(tmp, sizeof(tmp)) != 0) return -1;
    tmp[sizeof(tmp) - 1] = '\0';
    size_t n = strlen(tmp);
    if (n > len) n = len;
    memcpy(buf, tmp, n);
    return (int64_t)n;
}

int64_t bbshell_read_fd(int32_t fd, uint8_t *buf, size_t len) {
    ssize_t n;
    do {
        n = read(fd, buf, len);
    } while (n < 0 && errno == EINTR);
    return (int64_t)n;
}

int64_t bbshell_lseek_set(int32_t fd, int64_t offset) {
    off_t r = lseek(fd, (off_t)offset, SEEK_SET);
    return (r < 0) ? -1 : (int64_t)r;
}

int64_t bbshell_file_size(const uint8_t *path_ptr, size_t path_len) {
    char *path = dup_cstr(path_ptr, path_len);
    if (!path) return -1;
    struct stat st;
    int64_t res = (stat(path, &st) == 0 && S_ISREG(st.st_mode)) ? (int64_t)st.st_size : -1;
    free(path);
    return res;
}

int64_t bbshell_strftime(const uint8_t *fmt_ptr, size_t fmt_len, uint8_t *out, size_t out_cap) {
    if (!out || out_cap == 0) return -1;
    char *fmt = dup_cstr(fmt_ptr, fmt_len);
    if (!fmt) return -1;
    time_t now = time(NULL);
    struct tm tm_buf;
    if (!localtime_r(&now, &tm_buf)) {
        free(fmt);
        return -1;
    }
    size_t n = strftime((char *)out, out_cap, fmt[0] ? fmt : "%X", &tm_buf);
    free(fmt);
    return (int64_t)n;
}

/* timeout_ms >= 0: poll up to timeout_ms then read 1 byte (>=0 byte, -1 EOF/err, -2 timeout).
   timeout_ms == -1: blocking read 1 byte (>=0 byte, -1 EOF/err).
   timeout_ms == -3: non-consuming readiness probe (returns 1 if data/EOF ready, 0 otherwise). */
int32_t bbshell_read_byte_timeout(int32_t fd, int32_t timeout_ms) {
    if (timeout_ms == -3) {
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int r = poll(&pfd, 1, 0);
        return (r > 0) ? 1 : 0;
    }
    if (timeout_ms >= 0) {
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int r = poll(&pfd, 1, timeout_ms);
        if (r == 0) return -2;
        if (r < 0) return -1;
    }
    uint8_t ch = 0;
    ssize_t n;
    do {
        n = read(fd, &ch, 1);
    } while (n < 0 && errno == EINTR);
    if (n == 1) return (int32_t)ch;
    return -1;
}

int32_t bbshell_tty_set_echo(int32_t fd, int32_t enable) {
    if (!isatty(fd)) return 0;
    struct termios t;
    if (tcgetattr(fd, &t) != 0) return -1;
    if (enable) t.c_lflag |= (unsigned long)ECHO;
    else t.c_lflag &= ~(unsigned long)ECHO;
    return tcsetattr(fd, TCSANOW, &t) == 0 ? 0 : -1;
}

int64_t bbshell_write_fd(int32_t fd, const uint8_t *buf, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        written += (size_t)n;
    }
    return (int64_t)written;
}

/* ---- Directory & Environment ---- */

int32_t bbshell_chdir(const uint8_t *path_ptr, size_t path_len) {
    char *path = dup_cstr(path_ptr, path_len);
    if (!path) return -1;
    int r = chdir(path);
    free(path);
    return (int32_t)r;
}

int64_t bbshell_getcwd(uint8_t *buf, size_t cap) {
    if (!buf || cap == 0) return -1;
    char *r = getcwd((char *)buf, cap);
    if (!r) return -1;
    return (int64_t)strlen(r);
}

int64_t bbshell_exe_path(uint8_t *buf, size_t cap) {
    if (!buf || cap == 0) return -1;
    char raw[4096];
    int ok = 0;
#ifdef __APPLE__
    uint32_t sz = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &sz) == 0) {
        ok = 1;
    }
#else
    ssize_t n = readlink("/proc/self/exe", raw, sizeof(raw) - 1);
    if (n > 0) {
        raw[n] = '\0';
        ok = 1;
    }
#endif
    if (!ok) return -1;
    char resolved[4096];
    const char *src = realpath(raw, resolved) ? resolved : raw;
    size_t len = strlen(src);
    if (len > cap) len = cap;
    memcpy(buf, src, len);
    return (int64_t)len;
}

/* Returns byte length (>= 0) if found (capped to out_cap), or -1 if unset. */
int64_t bbshell_getenv(const uint8_t *name_ptr, size_t name_len,
                   uint8_t *out_ptr, size_t out_cap) {
    char *name = dup_cstr(name_ptr, name_len);
    if (!name) return -1;
    const char *v = getenv(name);
    free(name);
    if (!v) return -1;
    size_t vlen = strlen(v);
    if (out_ptr && out_cap > 0) {
        size_t n = vlen < out_cap ? vlen : out_cap;
        memcpy(out_ptr, v, n);
    }
    return (int64_t)vlen;
}

int32_t bbshell_setenv(const uint8_t *name_ptr, size_t name_len,
                   const uint8_t *val_ptr, size_t val_len) {
    char *name = dup_cstr(name_ptr, name_len);
    char *val = dup_cstr(val_ptr, val_len);
    if (!name || !val) {
        free(name);
        free(val);
        return -1;
    }
    int r = setenv(name, val, 1);
    free(name);
    free(val);
    return (int32_t)r;
}

int32_t bbshell_unsetenv(const uint8_t *name_ptr, size_t name_len) {
    char *name = dup_cstr(name_ptr, name_len);
    if (!name) return -1;
    int r = unsetenv(name);
    free(name);
    return (int32_t)r;
}

/* ---- File tests (for test/[ and [[ ]]) ---- */
/* kind: 0=-e, 1=-f, 2=-d, 3=-r, 4=-w, 5=-x, 6=-s, 7=-L */
int32_t bbshell_stat_test(const uint8_t *path_ptr, size_t path_len, int32_t kind) {
    char *path = dup_cstr(path_ptr, path_len);
    if (!path) return 0;
    struct stat st;
    int res = 0;
    if (kind == 7) {
        res = (lstat(path, &st) == 0 && S_ISLNK(st.st_mode)) ? 1 : 0;
    } else if (kind == 3) {
        res = (access(path, R_OK) == 0) ? 1 : 0;
    } else if (kind == 4) {
        res = (access(path, W_OK) == 0) ? 1 : 0;
    } else if (kind == 5) {
        res = (access(path, X_OK) == 0) ? 1 : 0;
    } else if (stat(path, &st) == 0) {
        if (kind == 0) res = 1;
        else if (kind == 1) res = S_ISREG(st.st_mode) ? 1 : 0;
        else if (kind == 2) res = S_ISDIR(st.st_mode) ? 1 : 0;
        else if (kind == 6) res = (st.st_size > 0) ? 1 : 0;
    }
    free(path);
    return res;
}

/* kind: 0=-nt (newer than), 1=-ot (older than), 2=-ef (same dev+ino) */
int32_t bbshell_stat_cmp(const uint8_t *p1_ptr, size_t p1_len, const uint8_t *p2_ptr, size_t p2_len, int32_t kind) {
    char *p1 = dup_cstr(p1_ptr, p1_len);
    char *p2 = dup_cstr(p2_ptr, p2_len);
    if (!p1 || !p2) { free(p1); free(p2); return 0; }
    struct stat s1, s2;
    int ok1 = (stat(p1, &s1) == 0);
    int ok2 = (stat(p2, &s2) == 0);
    free(p1);
    free(p2);
    if (kind == 2) {
        return (ok1 && ok2 && s1.st_dev == s2.st_dev && s1.st_ino == s2.st_ino) ? 1 : 0;
    }
    if (kind == 0) {
        if (!ok1) return 0;
        if (!ok2) return 1;
        return (s1.st_mtime > s2.st_mtime) ? 1 : 0;
    }
    if (kind == 1) {
        if (!ok2) return 0;
        if (!ok1) return 1;
        return (s1.st_mtime < s2.st_mtime) ? 1 : 0;
    }
    return 0;
}

int64_t bbshell_ostype(uint8_t *buf, size_t cap) {
#ifdef __APPLE__
    const char *s = "darwin";
#elif defined(__linux__)
    const char *s = "linux-gnu";
#else
    const char *s = "unix";
#endif
    size_t n = strlen(s);
    if (n > cap) n = cap;
    memcpy(buf, s, n);
    return (int64_t)n;
}
