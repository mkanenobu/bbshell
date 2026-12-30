#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <poll.h>
#include <regex.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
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

/* ---- Minimal POSIX TTY raw mode (for Blood readline) ---- */

static struct termios g_orig_termios;
static int g_raw_active = 0;
static volatile sig_atomic_t g_winch_seen = 0;

static void winch_handler(int sig) {
    (void)sig;
    g_winch_seen = 1;
}

int32_t bsh_tty_raw_enter(void) {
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

void bsh_tty_raw_leave(void) {
    if (g_raw_active) {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_orig_termios);
#ifdef SIGWINCH
        signal(SIGWINCH, SIG_DFL);
#endif
        g_raw_active = 0;
    }
}

int32_t bsh_tty_cols(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return (int32_t)ws.ws_col;
    }
    return 80;
}

int32_t bsh_tty_rows(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0) {
        return (int32_t)ws.ws_row;
    }
    return 24;
}

/* Reads 1 byte from stdin: >=0 byte value, -1 EOF/error, -2 SIGWINCH resize occurred. */
int32_t bsh_tty_read_byte(void) {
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

int32_t bsh_list_dir_begin(const uint8_t *dir_ptr, size_t dir_len, uint64_t *out_bytes) {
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

void bsh_list_dir_take(uint8_t *dst_ptr, size_t dst_len) {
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

void bsh_setup_interactive_signals(void) {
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

void bsh_reset_child_signals(void) {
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
int32_t bsh_set_signal_mode(int32_t sig, int32_t mode) {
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

uint64_t bsh_take_pending_signals(void) {
    uint64_t mask = 0;
    for (int i = 1; i < 32; i++) {
        if (g_pending_sigs[i]) {
            g_pending_sigs[i] = 0;
            mask |= (1ULL << (unsigned)i);
        }
    }
    return mask;
}

int32_t bsh_kill_self(int32_t sig) {
    return (int32_t)kill(getpid(), sig);
}

int32_t bsh_setpgid(int32_t pid, int32_t pgid) {
    return (int32_t)setpgid((pid_t)pid, (pid_t)pgid);
}

int32_t bsh_getpgrp(void) {
    return (int32_t)getpgrp();
}

int32_t bsh_tcsetpgrp(int32_t fd, int32_t pgid) {
    return (int32_t)tcsetpgrp(fd, (pid_t)pgid);
}

int32_t bsh_kill_pgrp(int32_t pgid, int32_t sig) {
    if (pgid <= 0) return -1;
    return (int32_t)kill((pid_t)(-pgid), sig);
}

int32_t bsh_sig_cont(void) {
    return (int32_t)SIGCONT;
}

/*
 * waitpid wrapper with WNOHANG / WUNTRACED support.
 * Returns: >0 (waited pid), 0 (still running with nohang), -1 (error/ECHILD).
 * out_kind: 0=running, 1=exited, 2=signaled, 3=stopped
 * out_code: exit status (128+sig for signaled/stopped)
 */
int32_t bsh_waitpid_opts(int32_t pid, int32_t nohang, int32_t untraced,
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

int32_t bsh_isatty(int32_t fd) {
    return isatty(fd) ? 1 : 0;
}

int64_t bsh_time_sec(void) {
    return (int64_t)time(NULL);
}

int64_t bsh_time_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
    }
    return 0;
}

int32_t bsh_getuid(void) {
    return (int32_t)getuid();
}

int32_t bsh_geteuid(void) {
    return (int32_t)geteuid();
}

int32_t bsh_umask(int32_t mask) {
    if (mask < 0) {
        mode_t cur = umask(0);
        umask(cur);
        return (int32_t)cur;
    }
    return (int32_t)umask((mode_t)mask);
}

int32_t bsh_kill_pid(int32_t pid, int32_t sig) {
    return (int32_t)kill((pid_t)pid, sig);
}

int32_t bsh_getpid(void) {
    return (int32_t)getpid();
}

int32_t bsh_fork(void) {
    fflush(stdout);
    fflush(stderr);
    pid_t p = fork();
    return (int32_t)p;
}

void bsh_exit_now(int32_t code) {
    _exit(code & 0xFF);
}

/* argv_packed contains NUL-terminated arguments concatenated together. */
int32_t bsh_execvp_packed(const uint8_t *packed, size_t packed_len) {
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

    execvp(argv[0], argv);
    int err = errno;
    fprintf(stderr, "bsh: %s: %s\n", argv[0], strerror(err));
    free(argv);
    free(buf);
    return (err == ENOENT) ? 127 : 126;
}

int32_t bsh_waitpid(int32_t pid) {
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

int32_t bsh_pipe(int32_t *fds, size_t len) {
    if (!fds || len < 2) return -1;
    int p[2];
    if (pipe(p) != 0) return -1;
    fds[0] = (int32_t)p[0];
    fds[1] = (int32_t)p[1];
    return 0;
}

int32_t bsh_dup(int32_t oldfd) {
    return (int32_t)dup(oldfd);
}

int32_t bsh_dup2(int32_t oldfd, int32_t newfd) {
    return (int32_t)dup2(oldfd, newfd);
}

int32_t bsh_dup_ge(int32_t oldfd, int32_t minfd) {
    return (int32_t)fcntl(oldfd, F_DUPFD, minfd);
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
int64_t bsh_getrlimit_val(int32_t kind, int32_t hard) {
    int res = map_rlimit_kind(kind);
    if (res < 0) return -2;
    struct rlimit rl;
    if (getrlimit(res, &rl) != 0) return -2;
    rlim_t v = hard ? rl.rlim_max : rl.rlim_cur;
    if (v == RLIM_INFINITY) return -1;
    return (int64_t)v;
}

/* val == -1 means RLIM_INFINITY. */
int32_t bsh_setrlimit_val(int32_t kind, int64_t val, int32_t set_soft, int32_t set_hard) {
    int res = map_rlimit_kind(kind);
    if (res < 0) return -1;
    struct rlimit rl;
    if (getrlimit(res, &rl) != 0) return -1;
    rlim_t nv = (val < 0) ? RLIM_INFINITY : (rlim_t)val;
    if (set_soft) rl.rlim_cur = nv;
    if (set_hard) rl.rlim_max = nv;
    return setrlimit(res, &rl) == 0 ? 0 : -1;
}

int32_t bsh_close(int32_t fd) {
    return (int32_t)close(fd);
}

/* mode: 0=read, 1=write-trunc, 2=write-append, 3=rw, 4=write-noclobber */
int32_t bsh_open_redir(const uint8_t *path_ptr, size_t path_len, int32_t mode) {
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
                fprintf(stderr, "bsh: %s: cannot overwrite existing file\n", path);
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
        fprintf(stderr, "bsh: %s: %s\n", path, strerror(errno));
    }
    free(path);
    return (int32_t)fd;
}

int64_t bsh_gethostname(uint8_t *buf, size_t len) {
    if (!buf || len == 0) return -1;
    char tmp[256];
    if (gethostname(tmp, sizeof(tmp)) != 0) return -1;
    tmp[sizeof(tmp) - 1] = '\0';
    size_t n = strlen(tmp);
    if (n > len) n = len;
    memcpy(buf, tmp, n);
    return (int64_t)n;
}

int64_t bsh_read_fd(int32_t fd, uint8_t *buf, size_t len) {
    ssize_t n;
    do {
        n = read(fd, buf, len);
    } while (n < 0 && errno == EINTR);
    return (int64_t)n;
}

int64_t bsh_lseek_set(int32_t fd, int64_t offset) {
    off_t r = lseek(fd, (off_t)offset, SEEK_SET);
    return (r < 0) ? -1 : (int64_t)r;
}

int64_t bsh_file_size(const uint8_t *path_ptr, size_t path_len) {
    char *path = dup_cstr(path_ptr, path_len);
    if (!path) return -1;
    struct stat st;
    int64_t res = (stat(path, &st) == 0 && S_ISREG(st.st_mode)) ? (int64_t)st.st_size : -1;
    free(path);
    return res;
}

int64_t bsh_strftime(const uint8_t *fmt_ptr, size_t fmt_len, uint8_t *out, size_t out_cap) {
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
int32_t bsh_read_byte_timeout(int32_t fd, int32_t timeout_ms) {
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

int32_t bsh_tty_set_echo(int32_t fd, int32_t enable) {
    if (!isatty(fd)) return 0;
    struct termios t;
    if (tcgetattr(fd, &t) != 0) return -1;
    if (enable) t.c_lflag |= (unsigned long)ECHO;
    else t.c_lflag &= ~(unsigned long)ECHO;
    return tcsetattr(fd, TCSANOW, &t) == 0 ? 0 : -1;
}

int64_t bsh_write_fd(int32_t fd, const uint8_t *buf, size_t len) {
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

int32_t bsh_chdir(const uint8_t *path_ptr, size_t path_len) {
    char *path = dup_cstr(path_ptr, path_len);
    if (!path) return -1;
    int r = chdir(path);
    free(path);
    return (int32_t)r;
}

int64_t bsh_getcwd(uint8_t *buf, size_t cap) {
    if (!buf || cap == 0) return -1;
    char *r = getcwd((char *)buf, cap);
    if (!r) return -1;
    return (int64_t)strlen(r);
}

/* Returns byte length (>= 0) if found (capped to out_cap), or -1 if unset. */
int64_t bsh_getenv(const uint8_t *name_ptr, size_t name_len,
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

int32_t bsh_setenv(const uint8_t *name_ptr, size_t name_len,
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

int32_t bsh_unsetenv(const uint8_t *name_ptr, size_t name_len) {
    char *name = dup_cstr(name_ptr, name_len);
    if (!name) return -1;
    int r = unsetenv(name);
    free(name);
    return (int32_t)r;
}

/* ---- Globbing ---- */

static char *g_glob_buf = NULL;
static size_t g_glob_len = 0;

/* Returns number of matches (>= 0); total packed bytes (NUL-separated) in *out_bytes. */
int32_t bsh_glob_begin(const uint8_t *pat_ptr, size_t pat_len, uint64_t *out_bytes) {
    if (g_glob_buf) {
        free(g_glob_buf);
        g_glob_buf = NULL;
        g_glob_len = 0;
    }
    char *pat = dup_cstr(pat_ptr, pat_len);
    if (!pat) return 0;

    glob_t g;
    memset(&g, 0, sizeof(g));
    int rc = glob(pat, 0, NULL, &g);
    free(pat);
    if (rc != 0 || g.gl_pathc == 0) {
        globfree(&g);
        if (out_bytes) *out_bytes = 0;
        return 0;
    }

    size_t total = 0;
    for (size_t i = 0; i < g.gl_pathc; i++) {
        total += strlen(g.gl_pathv[i]) + 1;
    }
    g_glob_buf = (char *)malloc(total);
    if (!g_glob_buf) {
        globfree(&g);
        if (out_bytes) *out_bytes = 0;
        return 0;
    }
    size_t pos = 0;
    for (size_t i = 0; i < g.gl_pathc; i++) {
        size_t l = strlen(g.gl_pathv[i]);
        memcpy(g_glob_buf + pos, g.gl_pathv[i], l);
        pos += l;
        g_glob_buf[pos++] = '\0';
    }
    int32_t count = (int32_t)g.gl_pathc;
    g_glob_len = total;
    globfree(&g);
    if (out_bytes) *out_bytes = (uint64_t)total;
    return count;
}

void bsh_glob_take(uint8_t *dst_ptr, size_t dst_len) {
    if (g_glob_buf) {
        size_t n = g_glob_len < dst_len ? g_glob_len : dst_len;
        if (n > 0 && dst_ptr) {
            memcpy(dst_ptr, g_glob_buf, n);
        }
        free(g_glob_buf);
        g_glob_buf = NULL;
        g_glob_len = 0;
    }
}

/* ---- File tests (for test/[ and [[ ]]) ---- */
/* kind: 0=-e, 1=-f, 2=-d, 3=-r, 4=-w, 5=-x, 6=-s, 7=-L */
int32_t bsh_stat_test(const uint8_t *path_ptr, size_t path_len, int32_t kind) {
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
int32_t bsh_stat_cmp(const uint8_t *p1_ptr, size_t p1_len, const uint8_t *p2_ptr, size_t p2_len, int32_t kind) {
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

int64_t bsh_format_float(int32_t spec_ch, int32_t width, int32_t prec, int32_t flags, const uint8_t *val_ptr, size_t val_len, uint8_t *out, size_t out_cap) {
    char *vs = dup_cstr(val_ptr, val_len);
    if (!vs) return -1;
    double dv = strtod(vs, NULL);
    free(vs);
    char fmt[64];
    int pos = 0;
    fmt[pos++] = '%';
    if (flags & 1) fmt[pos++] = '-';
    if (flags & 2) fmt[pos++] = '0';
    if (flags & 4) fmt[pos++] = '+';
    if (flags & 8) fmt[pos++] = ' ';
    if (width > 0) pos += snprintf(fmt + pos, sizeof(fmt) - (size_t)pos, "%d", width);
    if (prec >= 0) pos += snprintf(fmt + pos, sizeof(fmt) - (size_t)pos, ".%d", prec);
    char sc = (char)spec_ch;
    if (sc != 'f' && sc != 'F' && sc != 'e' && sc != 'E' && sc != 'g' && sc != 'G') sc = 'f';
    fmt[pos++] = sc;
    fmt[pos] = '\0';
    int n = snprintf((char *)out, out_cap, fmt, dv);
    if (n < 0) return -1;
    if ((size_t)n >= out_cap) return (int64_t)(out_cap - 1);
    return (int64_t)n;
}

int64_t bsh_ostype(uint8_t *buf, size_t cap) {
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

/* ---- POSIX ERE Regex matching (for [[ s =~ re ]]) ---- */

static char *g_re_buf = NULL;
static size_t g_re_len = 0;

/* Returns: 1=match (groups packed NUL-separated in g_re_buf, total bytes in *out_bytes), 0=no match, 2=invalid regex */
int32_t bsh_regex_match_begin(const uint8_t *text_ptr, size_t text_len,
                              const uint8_t *pat_ptr, size_t pat_len,
                              int32_t icase, uint64_t *out_bytes) {
    if (g_re_buf) {
        free(g_re_buf);
        g_re_buf = NULL;
        g_re_len = 0;
    }
    if (out_bytes) *out_bytes = 0;
    char *text = dup_cstr(text_ptr, text_len);
    char *pat = dup_cstr(pat_ptr, pat_len);
    if (!text || !pat) {
        free(text);
        free(pat);
        return 2;
    }
    regex_t re;
    int flags = REG_EXTENDED | (icase ? REG_ICASE : 0);
    int rc = regcomp(&re, pat, flags);
    free(pat);
    if (rc != 0) {
        free(text);
        return 2;
    }
    size_t nmatch = re.re_nsub + 1;
    if (nmatch > 32) nmatch = 32;
    regmatch_t matches[32];
    int mrc = regexec(&re, text, nmatch, matches, 0);
    regfree(&re);
    if (mrc != 0) {
        free(text);
        return 0;
    }
    size_t total = 0;
    for (size_t i = 0; i < nmatch; i++) {
        if (matches[i].rm_so >= 0 && matches[i].rm_eo >= matches[i].rm_so) {
            total += (size_t)(matches[i].rm_eo - matches[i].rm_so) + 1;
        } else {
            total += 1;
        }
    }
    g_re_buf = (char *)malloc(total);
    if (g_re_buf) {
        size_t pos = 0;
        for (size_t i = 0; i < nmatch; i++) {
            if (matches[i].rm_so >= 0 && matches[i].rm_eo >= matches[i].rm_so) {
                size_t l = (size_t)(matches[i].rm_eo - matches[i].rm_so);
                if (l > 0) memcpy(g_re_buf + pos, text + matches[i].rm_so, l);
                pos += l;
            }
            g_re_buf[pos++] = '\0';
        }
        g_re_len = total;
        if (out_bytes) *out_bytes = (uint64_t)total;
    }
    free(text);
    return 1;
}

void bsh_regex_match_take(uint8_t *dst_ptr, size_t dst_len) {
    if (g_re_buf) {
        size_t n = g_re_len < dst_len ? g_re_len : dst_len;
        if (n > 0 && dst_ptr) memcpy(dst_ptr, g_re_buf, n);
        free(g_re_buf);
        g_re_buf = NULL;
        g_re_len = 0;
    }
}
