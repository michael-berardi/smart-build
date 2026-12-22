/* The operating-system layer of Smart Build: flock(2) locks, private files, machine facts, and running one command in
 * its own process group behind a guard. Policy (queue order, tickets, messages) lives in the Clack sources. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/random.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <mach/mach.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#else
#include <sched.h>
#endif

typedef struct ClackString { char *data; size_t len; size_t cap; } ClackString;
ClackString clack_str_from_len(const char *s, size_t len);

static char last_error[256];
static void set_error(int code) { snprintf(last_error, sizeof last_error, "%s", strerror(code)); }
ClackString sb_last_error(void) { return clack_str_from_len(last_error, strlen(last_error)); }

static char *cstr(ClackString s) {
    char *p = malloc(s.len + 1);
    if (!p) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    if (s.len) memcpy(p, s.data, s.len);
    p[s.len] = '\0';
    return p;
}

/* ---- time, identity, randomness ---- */
static double clock_seconds(clockid_t id) { struct timespec t; clock_gettime(id, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }
double sb_now(void) { return clock_seconds(CLOCK_REALTIME); }
double sb_mono(void) { return clock_seconds(CLOCK_MONOTONIC); }
int64_t sb_now_ns(void) { struct timespec t; clock_gettime(CLOCK_REALTIME, &t); return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec; }
int64_t sb_pid(void) { return (int64_t)getpid(); }
bool sb_isatty(int64_t fd) { return isatty((int)fd) == 1; }
/* Returns early when a signal arrives, so an interrupted wait ends at once. */
void sb_sleep_ms(int64_t ms) { struct timespec t = { ms / 1000, (ms % 1000) * 1000000 }; nanosleep(&t, NULL); }

ClackString sb_random_hex(void) {
    unsigned char raw[3]; char hex[7];
    if (getentropy(raw, sizeof raw) != 0) { fputs("smart-build: no system randomness\n", stderr); _exit(1); }
    snprintf(hex, sizeof hex, "%02x%02x%02x", raw[0], raw[1], raw[2]);
    return clack_str_from_len(hex, 6);
}

static volatile sig_atomic_t first_signal, continued, got[NSIG];

/* ---- locks ---- */
#define LOCK_REOPEN_ATTEMPTS 8
static bool still_at(int fd, const char *path) {
    struct stat held, now;
    if (fstat(fd, &held) != 0 || lstat(path, &now) != 0) return false;
    return S_ISREG(now.st_mode) && held.st_dev == now.st_dev && held.st_ino == now.st_ino;
}
static int flock_retry(int fd, int op) { int rc; do rc = flock(fd, op); while (rc != 0 && errno == EINTR); return rc; }

/* The locked fd; -1 while someone else holds it; -2 unusable; -3 cannot lock; -4 replaced on every attempt. */
int64_t sb_try_lock(ClackString path) {
    char *p = cstr(path);
    int64_t out = -4;
    for (int i = 0; i < LOCK_REOPEN_ATTEMPTS; i++) {
        int fd = open(p, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd < 0) { set_error(errno); out = -2; break; }
        if (flock_retry(fd, LOCK_EX | LOCK_NB) != 0) {
            int e = errno; close(fd);
            if (e == EWOULDBLOCK || e == EAGAIN || e == EACCES) { out = -1; break; }
            set_error(e); out = -3; break;
        }
        if (still_at(fd, p)) { out = fd; break; }
        close(fd);
    }
    free(p);
    if (out == -4) snprintf(last_error, sizeof last_error, "it is replaced again and again");
    return out;
}
void sb_unlock(int64_t fd) { if (fd >= 0) { flock_retry((int)fd, LOCK_UN); close((int)fd); } }
bool sb_is_locked(ClackString path) {
    char *p = cstr(path);
    int fd = open(p, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    free(p);
    if (fd < 0) return false;
    bool held = flock_retry(fd, LOCK_SH | LOCK_NB) != 0;
    close(fd);
    return held;
}

/* The arrival counter: open and lock, read (-1 when lost or damaged), then write and release. */
int64_t sb_seq_open(ClackString path) {
    char *p = cstr(path);
    int fd = open(p, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    int e = errno;
    free(p);
    if (fd < 0) { set_error(e); return -1; }
    /* Held for microseconds, but whoever holds it may be suspended: a stop signal ends the wait. */
    while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        e = errno;
        if ((e != EWOULDBLOCK && e != EAGAIN && e != EINTR) || first_signal) { set_error(e); close(fd); return -1; }
        sb_sleep_ms(5);
    }
    return fd;
}
int64_t sb_seq_read(int64_t fd) {
    char raw[33];
    ssize_t n = pread((int)fd, raw, 32, 0);
    if (n <= 0) return -1;
    raw[n] = '\0';
    char *s = raw;
    while (*s == ' ' || *s == '\n' || *s == '\t' || *s == '\r') s++;
    size_t len = strcspn(s, " \n\t\r");
    if (len == 0 || len > 17 || strspn(s, "0123456789") != len || s[len + strspn(s + len, " \n\t\r")]) return -1;
    return strtoll(s, NULL, 10);
}
bool sb_seq_write_close(int64_t fd, int64_t value) {
    char text[32];
    int n = snprintf(text, sizeof text, "%lld", (long long)value);
    bool ok = ftruncate((int)fd, 0) == 0 && pwrite((int)fd, text, (size_t)n, 0) == n;
    if (!ok) set_error(errno);
    close((int)fd);
    return ok;
}

/* ---- the readable part of a lock file's name ---- */
#include "unicode_names.h"
static bool listed(const uint32_t (*table)[2], size_t count, uint32_t c) {
    size_t lo = 0, hi = count;
    while (lo < hi) { size_t mid = (lo + hi) / 2; if (c > table[mid][1]) lo = mid + 1; else hi = mid; }
    return lo < count && c >= table[lo][0];
}
#define LISTED(table, c) listed(table, sizeof(table) / sizeof((table)[0]), c)
static bool is_letter(uint32_t c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'); }
static bool is_alnum(uint32_t c) { return c < 0x80 ? is_letter(c) || (c >= '0' && c <= '9') : LISTED(ALNUM, c); }
static bool is_cased(uint32_t c) { return c < 0x80 ? is_letter(c) : LISTED(CASED, c); }
static bool is_skipped(uint32_t c) { return c == '.' || (c >= 0x80 && LISTED(SKIPPED, c)); }
static uint32_t to_lower(uint32_t c) {
    if (c < 0x80) return c >= 'A' && c <= 'Z' ? c + 32 : c;
    for (size_t i = 0; i < sizeof LOWER / sizeof LOWER[0]; i++)
        if (c >= (uint32_t)LOWER[i][0] && c <= (uint32_t)LOWER[i][1]) return (c - (uint32_t)LOWER[i][0]) % (uint32_t)LOWER[i][2] ? c : (uint32_t)((int32_t)c + LOWER[i][3]);
    return c;
}
/* One UTF-8 character at s[0..n), its length in *len; -1 and length 1 for a byte that starts none. */
static int32_t scalar(const char *s, size_t n, int *len) {
    unsigned char c = (unsigned char)s[0];
    *len = c < 0x80 ? 1 : c >= 0xc2 && c < 0xe0 ? 2 : c >= 0xe0 && c < 0xf0 ? 3 : c >= 0xf0 && c < 0xf5 ? 4 : 0;
    if (*len == 1) return c;
    uint32_t cp = c & (0xffu >> (*len + 1));
    bool ok = *len > 0 && (size_t)*len <= n;
    for (int k = 1; ok && k < *len; k++) { unsigned char d = (unsigned char)s[k]; ok = (d & 0xc0) == 0x80; cp = cp << 6 | (d & 0x3f); }
    if (ok && ((*len == 3 && (cp < 0x800 || (cp >= 0xd800 && cp < 0xe000))) || (*len == 4 && (cp < 0x10000 || cp > 0x10ffff)))) ok = false;
    if (!ok) { *len = 1; return -1; }
    return (int32_t)cp;
}
static size_t put_scalar(char *out, uint32_t c) {
    if (c < 0x80) { out[0] = (char)c; return 1; }
    int n = c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;
    for (int k = n - 1; k > 0; k--) { out[k] = (char)(0x80 | (c & 0x3f)); c >>= 6; }
    out[0] = (char)((0xf00u >> n) | c);
    return (size_t)n;
}
/* Letters, digits and "-_.", without "-" or "." at the ends, in lower case, at most 32 characters: exactly the name 0.x
 * gives a lock file. A byte that is not UTF-8 is dropped; 0.x refused such a name. */
ClackString sb_lock_stem(ClackString s) {
    uint32_t *c = malloc((s.len + 1) * 2 * sizeof *c); size_t n = 0;
    if (!c) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    for (size_t i = 0; i < s.len;) {
        int len; int32_t cp = scalar(s.data + i, s.len - i, &len); i += (size_t)len;
        if (cp >= 0 && (is_alnum((uint32_t)cp) || cp == '-' || cp == '_' || cp == '.')) c[n++] = (uint32_t)cp;
    }
    size_t from = 0;
    while (from < n && (c[from] == '-' || c[from] == '.')) from++;
    while (n > from && (c[n - 1] == '-' || c[n - 1] == '.')) n--;
    char out[32 * 4]; size_t used = 0; int shown = 0;
    for (size_t i = from; i < n && shown < 32; i++) {
        uint32_t low = to_lower(c[i]);
        if (c[i] == 0x3a3) {  /* a capital sigma that ends a word */
            size_t left = i, right = i + 1;
            while (left > from && is_skipped(c[left - 1])) left--;
            while (right < n && is_skipped(c[right])) right++;
            bool before = left > from && is_cased(c[left - 1]), after = right < n && is_cased(c[right]);
            if (before && !after) low = 0x3c2;
        }
        if (c[i] == 0x130) { used += put_scalar(out + used, 'i'); if (++shown == 32) break; low = 0x307; }
        used += put_scalar(out + used, low); shown++;
    }
    free(c);
    return used ? clack_str_from_len(out, used) : clack_str_from_len("project", 7);
}

/* ---- private files ---- */
static bool write_all(int fd, const char *p, size_t n) {
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w < 0) { if (errno == EINTR) continue; return false; }
        p += w; n -= (size_t)w;
    }
    return true;
}
bool sb_write_private(ClackString path, ClackString text) {
    char *p = cstr(path);
    char *tmp = malloc(strlen(p) + 64);
    unsigned char r[4];
    if (!tmp || getentropy(r, sizeof r) != 0) { set_error(ENOMEM); free(p); free(tmp); return false; }
    char *slash = strrchr(p, '/');
    int dir = slash ? (int)(slash - p) + 1 : 0;
    sprintf(tmp, "%.*s.%s.%ld.%02x%02x%02x%02x.tmp", dir, p, p + dir, (long)getpid(), r[0], r[1], r[2], r[3]);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    bool ok = fd >= 0 && write_all(fd, text.data, text.len);
    if (!ok) set_error(errno);
    if (fd >= 0 && close(fd) != 0 && ok) { set_error(errno); ok = false; }
    if (ok && rename(tmp, p) != 0) { set_error(errno); ok = false; }
    if (!ok && fd >= 0) unlink(tmp);
    free(p); free(tmp);
    return ok;
}
bool sb_append_private(ClackString path, ClackString text) {
    char *p = cstr(path);
    int fd = open(p, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    bool ok = fd >= 0 && write_all(fd, text.data, text.len);
    if (!ok) set_error(errno);
    if (fd >= 0) close(fd);
    free(p);
    return ok;
}
void sb_unlink(ClackString path) { char *p = cstr(path); (void)unlink(p); free(p); }
/* Modification time in ns, or -1. Never follows a symlink. */
int64_t sb_mtime_ns(ClackString path) {
    char *p = cstr(path); struct stat s; int rc = lstat(p, &s); free(p);
    if (rc != 0) return -1;
#ifdef __APPLE__
    return (int64_t)s.st_mtimespec.tv_sec * 1000000000 + s.st_mtimespec.tv_nsec;
#else
    return (int64_t)s.st_mtim.tv_sec * 1000000000 + s.st_mtim.tv_nsec;
#endif
}
/* 0 created or present, 1 failed (sb_last_error says why). */
int64_t sb_mkdir_private(ClackString path) {
    char *p = cstr(path);
    int64_t out = 0;
    if (!*p) { free(p); set_error(ENOENT); return 1; }
    for (char *c = p + 1; ; c++) {
        if (*c != '/' && *c != '\0') continue;
        char keep = *c; *c = '\0';
        if (mkdir(p, 0700) != 0) {
            int e = errno; struct stat s;
            if (stat(p, &s) != 0 || !S_ISDIR(s.st_mode)) { set_error(e); out = 1; *c = keep; break; }
        }
        *c = keep;
        if (!keep) break;
    }
    free(p);
    return out;
}
/* A folder that must not exist yet, so nobody else can have prepared it. */
bool sb_mkdir_new(ClackString path) { char *p = cstr(path); bool ok = mkdir(p, 0700) == 0; if (!ok) set_error(errno); free(p); return ok; }
/* 0 fine, 1 another user's, 2 writable by others, 3 not writable, 4 cannot be read. */
int64_t sb_dir_trust(ClackString path) {
    char *p = cstr(path); struct stat s; int64_t out = 0;
    if (stat(p, &s) != 0) { set_error(errno); out = 4; }
    else if (s.st_uid != getuid()) out = 1;
    else if (s.st_mode & 022) out = 2;
    else if (access(p, W_OK) != 0) out = 3;
    free(p);
    return out;
}
int64_t sb_mode(ClackString path) { char *p = cstr(path); struct stat s; int rc = stat(p, &s); free(p); return rc ? -1 : (int64_t)(s.st_mode & 0777); }

/* Symlink-free path spelled the way the kernel spells it, "" when it does not resolve (sb_last_error says why). */
ClackString sb_real_directory(ClackString path) {
    char *p = cstr(path), real[PATH_MAX];
    char *ok = realpath(p, real);
    int e = errno;
    free(p);
    if (!ok) { set_error(e); return clack_str_from_len("", 0); }
#ifdef F_GETPATH
    int fd = open(real, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) {
        char kernel[PATH_MAX];
        if (fcntl(fd, F_GETPATH, kernel) == 0 && kernel[0]) snprintf(real, sizeof real, "%s", kernel);
        close(fd);
    }
#endif
    return clack_str_from_len(real, strlen(real));
}
/* ---- the machine ---- */
int64_t sb_cpus(void) {
#ifdef __linux__
    cpu_set_t set;
    if (sched_getaffinity(0, sizeof set, &set) == 0 && CPU_COUNT(&set) > 0) return CPU_COUNT(&set);
#endif
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? n : 1;
}
int64_t sb_total_memory(void) {
#ifdef __APPLE__
    int64_t value = 0; size_t size = sizeof value;
    return sysctlbyname("hw.memsize", &value, &size, NULL, 0) == 0 ? value : -1;
#else
    long page = sysconf(_SC_PAGESIZE), pages = sysconf(_SC_PHYS_PAGES);
    return page > 0 && pages > 0 ? (int64_t)page * pages : -1;
#endif
}
/* Memory a new build could use without swapping, or -1. Same sum as vm_stat's free, inactive, speculative and
 * purgeable pages; vm_stat prints free without speculative, so the kernel's free_count already holds both. */
int64_t sb_available_memory(void) {
#ifdef __APPLE__
    vm_statistics64_data_t vm; mach_msg_type_number_t count = HOST_VM_INFO64_COUNT; vm_size_t page;
    mach_port_t host = mach_host_self();
    bool ok = host_page_size(host, &page) == KERN_SUCCESS && host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS;
    mach_port_deallocate(mach_task_self(), host);
    if (!ok) return -1;
    return ((int64_t)vm.free_count + vm.inactive_count + vm.purgeable_count) * (int64_t)page;
#else
    FILE *f = fopen("/proc/meminfo", "re"); char line[256]; long long kib = -1;
    if (!f) return -1;
    while (fgets(line, sizeof line, f)) if (sscanf(line, "MemAvailable: %lld", &kib) == 1) break;
    fclose(f);
    return kib < 0 ? -1 : (int64_t)kib * 1024;
#endif
}

/* ---- signals ---- */
static const int FORWARDED[] = { SIGTERM, SIGINT, SIGHUP };
static const int SURVIVE[] = { SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGUSR1, SIGUSR2 };
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
static int wake[2] = { -1, -1 };

static bool is_ignored(int sig) { struct sigaction a; return sigaction(sig, NULL, &a) == 0 && a.sa_handler == SIG_IGN; }
static void handle(int sig, void (*fn)(int)) {
    struct sigaction a; memset(&a, 0, sizeof a); a.sa_handler = fn; sigemptyset(&a.sa_mask); sigaction(sig, &a, NULL);
}
static void poke(void) { int e = errno; if (wake[1] >= 0) (void)!write(wake[1], "x", 1); errno = e; }
static void on_forwarded(int sig) { if (!first_signal) first_signal = sig; poke(); }
static void on_child(int sig) { (void)sig; poke(); }
static void on_continue(int sig) { (void)sig; continued = 1; poke(); }
static void on_guard(int sig) { got[sig] = 1; poke(); }

/* From here a stop signal is recorded, not fatal. Signals the caller ignores (nohup, `&`) stay ignored. */
void sb_catch_signals(void) {
    handle(SIGPIPE, SIG_IGN);
    for (size_t i = 0; i < COUNT(FORWARDED); i++) if (!is_ignored(FORWARDED[i])) handle(FORWARDED[i], on_forwarded);
}
/* The same for a stretch that must not be cut short, ended by off. */
void sb_hold_signals(bool on) {
    for (size_t i = 0; i < COUNT(FORWARDED); i++) if (!is_ignored(FORWARDED[i])) handle(FORWARDED[i], on ? on_forwarded : SIG_DFL);
}
int64_t sb_interrupted(void) { return first_signal; }
/* End by the signal, so a shell loop stops the way it does for any other command. */
void sb_die_by(int64_t sig) {
    fflush(NULL);
    handle((int)sig, SIG_DFL);
    sigset_t set; sigemptyset(&set); sigaddset(&set, (int)sig); sigprocmask(SIG_UNBLOCK, &set, NULL);
    kill(getpid(), (int)sig);
    _exit(128 + (int)sig);
}

static bool open_wake(void) {
    if (pipe(wake) != 0) return false;
    for (int i = 0; i < 2; i++) { fcntl(wake[i], F_SETFD, FD_CLOEXEC); fcntl(wake[i], F_SETFL, O_NONBLOCK); }
    return true;
}
static void drain_wake(void) { char b[256]; while (read(wake[0], b, sizeof b) > 0) {} }

/* ---- output that may have a slow or stopped reader ---- */
/* Writes what fits right now to a sink that poll says is ready. Bytes taken, 0 for none, -1 when the reader is gone.
 * The sink is shared with other programs, so it stays in blocking mode: only as much as a pipe always takes at once is
 * written, except to a file. */
static ssize_t sink_some(int fd, const char *p, size_t n) {
    struct stat s;
    if (n > PIPE_BUF && (fstat(fd, &s) != 0 || !S_ISREG(s.st_mode))) n = PIPE_BUF;
    ssize_t w = write(fd, p, n);
    if (w >= 0) return w;
    return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK ? 0 : -1;
}
/* A message of our own on stderr, given up when its reader has taken nothing for half a second. */
static void note(const char *text, size_t n) {
    struct pollfd out = { 2, POLLOUT, 0 };
    while (n > 0 && poll(&out, 1, 500) > 0) {
        ssize_t w = sink_some(2, text, n);
        if (w < 0) return;
        text += w; n -= (size_t)w;
    }
}
void sb_note(ClackString text) { fflush(NULL); note(text.data, text.len); }
/* A message without which the output would be misread: a reader that has paused still gets it. 0 when it was taken or the
 * reader is gone, 1 at the deadline (below 0: none), 2 on a stop signal. */
int64_t sb_note_until(ClackString text, double deadline) {
    fflush(NULL);
    for (size_t at = 0; at < text.len;) {
        struct pollfd fds[2] = { { wake[0], POLLIN, 0 }, { 2, POLLOUT, 0 } };
        if (first_signal) return 2;
        double left = deadline < 0 ? 3600 : deadline - sb_mono();
        if (left <= 0) return 1;
        if (poll(fds, 2, left > 0.5 ? 500 : (int)(left * 1000) + 1) <= 0) continue;
        if (fds[0].revents) drain_wake();
        if (!fds[1].revents) continue;
        ssize_t w = sink_some(2, text.data + at, text.len - at);
        if (w < 0) return 0;
        at += (size_t)w;
    }
    return 0;
}
/* Copies path from offset to stdout (1) or stderr (2) until its end, a stop signal, or a reader that takes nothing for a
 * tenth of a second, and for no longer than that at a time, so the caller can look at its limits. The new offset, or -1 when there is no file. What a closed reader cannot get counts as copied. */
int64_t sb_replay(ClackString path, int64_t offset, int64_t sink) {
    char *p = cstr(path), buf[65536];
    int fd = open(p, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    free(p);
    if (fd < 0) return -1;
    ssize_t n;
    double end = sb_mono() + 0.1;
    while (!first_signal && (n = pread(fd, buf, sizeof buf, offset)) > 0) {
        for (ssize_t at = 0; at < n;) {
            struct pollfd out = { (int)sink, POLLOUT, 0 };
            int ready = poll(&out, 1, 100);
            if (first_signal || ready == 0 || sb_mono() >= end) { close(fd); return offset; }
            if (ready < 0) continue;
            ssize_t w = sink_some((int)sink, buf + at, (size_t)(n - at));
            if (w < 0) w = n - at;
            at += w; offset += w;
        }
    }
    close(fd);
    return offset;
}

/* What a shared build's reader has not taken by the time the command ends. The build gives its turn back first, and only
 * then is the rest delivered from the logs, so a paused reader keeps nobody waiting. A log holds the first `logged` bytes;
 * what it could not take, because the disk is full, is kept in `more`. */
static struct { int fd; int64_t shown, logged; char *more; size_t more_len, more_cap; } rest[2] = { { .fd = -1 }, { .fd = -1 } };
static void keep_more(int i, const char *p, size_t n) {
    if (rest[i].more_len + n > rest[i].more_cap) {
        rest[i].more_cap = 2 * (rest[i].more_len + n);
        rest[i].more = realloc(rest[i].more, rest[i].more_cap);
        if (!rest[i].more) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    }
    memcpy(rest[i].more + rest[i].more_len, p, n);
    rest[i].more_len += n;
}
/* Up to `size` bytes of it, from where the reader is. */
static ssize_t rest_read(int i, char *buf, size_t size) {
    int64_t at = rest[i].shown - rest[i].logged;
    if (at < 0) return pread(rest[i].fd, buf, -at < (int64_t)size ? (size_t)-at : size, rest[i].shown);
    size_t left = rest[i].more_len - (size_t)at;
    if (left < size) size = left;
    if (size) memcpy(buf, rest[i].more + at, size);
    return (ssize_t)size;
}
/* 0 when all of it is delivered, 1 at the deadline (< 0 is none), 2 on a stop signal. */
int64_t sb_show_rest(double deadline) {
    char buf[65536];
    int64_t how = 0;
    for (;;) {
        ssize_t have[2] = { 0, 0 };
        struct pollfd fds[3] = { { wake[0], POLLIN, 0 }, { -1, 0, 0 }, { -1, 0, 0 } };
        for (int i = 0; i < 2; i++) if (rest[i].fd >= 0) {
            char one;
            have[i] = rest_read(i, &one, 1);
            if (have[i] > 0) fds[i + 1] = (struct pollfd){ i + 1, POLLOUT, 0 };
        }
        if (have[0] <= 0 && have[1] <= 0) break;
        if (first_signal) { how = 2; break; }
        double left = deadline < 0 ? 3600 : deadline - sb_mono();
        if (left <= 0) { how = 1; break; }
        if (poll(fds, 3, left > 3600 ? 3600000 : (int)(left * 1000) + 1) <= 0) continue;
        if (fds[0].revents) drain_wake();
        for (int i = 0; i < 2; i++) if (fds[i + 1].revents) {
            ssize_t n = rest_read(i, buf, sizeof buf), w = n > 0 ? sink_some(i + 1, buf, (size_t)n) : -1;
            if (w < 0) { close(rest[i].fd); rest[i].fd = -1; }  /* the reader is gone */
            else rest[i].shown += w;
        }
    }
    for (int i = 0; i < 2; i++) if (rest[i].fd >= 0) { close(rest[i].fd); rest[i].fd = -1; }
    return how;
}

/* ---- this program ---- */
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
ClackString sb_self_path(void) {
    char raw[PATH_MAX], real[PATH_MAX];
#ifdef __APPLE__
    uint32_t size = sizeof raw;
    if (_NSGetExecutablePath(raw, &size) != 0) return clack_str_from_len("", 0);
#else
    ssize_t n = readlink("/proc/self/exe", raw, sizeof raw - 1);
    if (n <= 0) return clack_str_from_len("", 0);
    raw[n] = '\0';
#endif
    if (!realpath(raw, real)) return clack_str_from_len("", 0);
    return clack_str_from_len(real, strlen(real));
}
static bool self_stat(struct stat *s) {
    ClackString path = sb_self_path();
    if (!path.len) return false;
    char *p = cstr(path); bool ok = stat(p, s) == 0;
    free(p);
    return ok;
}
static struct stat started_as; static bool know_start;
/* First thing in main. A descriptor 0, 1 or 2 the caller closed would be handed to the next file opened, so that a lock
 * file received the command's output; /dev/null takes the place instead. */
void sb_begin(void) {
    for (int fd = 0; fd <= 2; fd++) if (fcntl(fd, F_GETFD) < 0 && open("/dev/null", O_RDWR) < 0) _exit(126);
    know_start = self_stat(&started_as);
}
/* The file this program was started from is still the one at its path: no update has replaced it meanwhile. */
bool sb_unreplaced(void) {
    struct stat now;
    return know_start && self_stat(&now) && now.st_dev == started_as.st_dev && now.st_ino == started_as.st_ino;
}

/* ---- the guard: first process of the command's group ---- */

/* Live, not zombie, members of a group. -1 when the system will not say. */
static int group_members(pid_t group, pid_t *out, int max) {
    int n = 0; bool self = false;
#ifdef __APPLE__
    pid_t *raw = calloc((size_t)max, sizeof *raw);
    if (!raw) return -1;
    int used = proc_listpids(PROC_PGRP_ONLY, (uint32_t)group, raw, max * (int)sizeof *raw);
    if (used <= 0) { free(raw); return -1; }
    for (int i = 0; i < used / (int)sizeof *raw; i++) {
        if (raw[i] <= 0) continue;
        if (raw[i] == getpid()) self = true;
        struct proc_bsdshortinfo info; errno = 0;
        if (proc_pidinfo(raw[i], PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info) <= 0) { if (errno == ESRCH) continue; }
        else if (info.pbsi_status == SZOMB) continue;
        out[n++] = raw[i];
    }
    free(raw);
#else
    DIR *d = opendir("/proc"); struct dirent *e;
    if (!d) return -1;
    while (n < max && (e = readdir(d))) {
        if (strspn(e->d_name, "0123456789") != strlen(e->d_name)) continue;
        char path[300], buf[1024]; snprintf(path, sizeof path, "/proc/%s/stat", e->d_name);
        int fd = open(path, O_RDONLY | O_CLOEXEC); if (fd < 0) continue;
        ssize_t got_bytes = read(fd, buf, sizeof buf - 1); close(fd);
        if (got_bytes <= 0) continue;
        buf[got_bytes] = '\0';
        char *close_paren = strrchr(buf, ')'), state; int ppid, pgrp;
        if (!close_paren || sscanf(close_paren + 1, " %c %d %d", &state, &ppid, &pgrp) != 3) continue;
        if (pgrp != group || state == 'Z') continue;
        out[n] = (pid_t)atoi(e->d_name); if (out[n] == getpid()) self = true; n++;
    }
    closedir(d);
#endif
    return self ? n : -1;
}
#define MAX_MEMBERS 16384
static pid_t members[MAX_MEMBERS];
static int others(void) {
    int n = group_members(getpgrp(), members, MAX_MEMBERS), kept = 0;
    if (n < 0) return -1;
    for (int i = 0; i < n; i++) if (members[i] > 0 && members[i] != getpid()) members[kept++] = members[i];
    return kept;
}
static void reap(void) { while (waitpid(-1, NULL, WNOHANG) > 0) {} }
static void pause_ms(int ms) { double end = sb_mono() + ms / 1000.0; while (sb_mono() < end) sb_sleep_ms(ms < 5 ? ms : 5); }

static void stop_group(double grace, bool command_done) {
    if (command_done && others() == 0) return;
    if (killpg(getpgrp(), SIGTERM) != 0 && errno == ESRCH) return;
    killpg(getpgrp(), SIGCONT);
    double end = sb_mono() + grace;
    while (sb_mono() < end) { reap(); if (others() == 0) return; pause_ms(50); }
    handle(SIGTERM, SIG_IGN);
    for (int round = 0; round < 3; round++) {
        int n = others();
        if (n < 0) { (void)!write(2, "smart-build: cannot list the build's processes; some may still be running\n", 74); return; }
        if (n == 0) return;
        for (int i = 0; i < n; i++) kill(members[i], SIGKILL);
        pause_ms(50); reap();
    }
}
static void die_like(int sig) {
    if (sig != SIGKILL && sig != SIGSTOP) {
        struct rlimit none = { 0, 0 }; setrlimit(RLIMIT_CORE, &none);  /* the guard's own core dump would be noise */
        handle(sig, SIG_DFL);
        sigset_t set; sigemptyset(&set); sigaddset(&set, sig); sigprocmask(SIG_UNBLOCK, &set, NULL);
    }
    kill(getpid(), sig);
    _exit(128 + sig);
}
/* The guard is a fork, not an exec, so close-on-exec does not apply to it: every inherited descriptor, above all the
 * queue's flock descriptors, must be closed here or a killed Smart Build would leave its slot and project locked. */
static void close_inherited(int keep) {
    int found[4096], n = 0; bool listed = false;
    DIR *d = opendir("/dev/fd");
    if (d) {
        struct dirent *e; listed = true;
        while ((e = readdir(d))) {
            int fd = atoi(e->d_name);
            if (fd <= 2 || fd == keep || fd == dirfd(d)) continue;
            if (n == (int)COUNT(found)) { listed = false; break; }
            found[n++] = fd;
        }
        closedir(d);
    }
    if (listed) { for (int i = 0; i < n; i++) close(found[i]); return; }
    long max = sysconf(_SC_OPEN_MAX);
    if (max < 0 || max > 1 << 20) max = 1 << 20;
    for (int fd = 3; fd < max; fd++) if (fd != keep) close(fd);
}

/* execvp, but a file that is not a program is an error and not a shell script, as in 0.x. errno says why it returned. */
static void execute(char **argv) {
    const char *name = argv[0], *path = getenv("PATH");
    if (strchr(name, '/')) { execv(name, argv); return; }
    int first = 0;
    if (!path) path = "/bin:/usr/bin";
    for (const char *at = path; *name;) {
        size_t n = strcspn(at, ":");
        char file[PATH_MAX];
        if (snprintf(file, sizeof file, "%.*s%s%s", (int)n, at, n ? "/" : "", name) < (int)sizeof file) {
            execv(file, argv);
            if (errno != ENOENT && errno != ENOTDIR && !first) first = errno;
        }
        if (!at[n]) break;
        at += n + 1;
    }
    errno = first ? first : ENOENT;
}

static void guard_main(int watch, double grace, char **argv, const sigset_t *mask) {
    close_inherited(watch);
    wake[0] = wake[1] = -1;
    memset((void *)got, 0, sizeof got);
    if (!open_wake()) _exit(126);
    /* Handlers, not SIG_IGN: exec resets a handler to the default in the command but would keep SIG_IGN. */
    for (size_t i = 0; i < COUNT(SURVIVE); i++) if (!is_ignored(SURVIVE[i])) handle(SURVIVE[i], on_guard);
    handle(SIGCHLD, on_child);
    handle(SIGCONT, SIG_DFL);
    sigprocmask(SIG_SETMASK, mask, NULL);
    char go; ssize_t n;
    do n = read(watch, &go, 1); while (n < 0 && errno == EINTR);
    if (n != 1 || go != 'g') _exit(1);  /* Smart Build died before the command started */
    for (int i = 0; i < 4; i++) if (got[SURVIVE[i]]) _exit(128 + SURVIVE[i]);

    pid_t pid = fork();
    if (pid < 0) { dprintf(2, "smart-build: cannot start the command: %s\n", strerror(errno)); _exit(126); }
    if (pid == 0) {
        handle(SIGPIPE, SIG_DFL);
        handle(SIGXFSZ, SIG_DFL);
        close(watch);
        execute(argv);
        if (errno == ENOENT) { dprintf(2, "smart-build: command not found: %s\n", argv[0]); _exit(127); }
        dprintf(2, "smart-build: cannot run %s: %s\n", argv[0], strerror(errno));
        _exit(126);
    }
    int status = 0;
    for (;;) {
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) break;
        struct pollfd fds[2] = { { watch, POLLIN, 0 }, { wake[0], POLLIN, 0 } };
        if (poll(fds, 2, -1) < 0) continue;
        if (fds[1].revents) drain_wake();
        if (fds[0].revents && read(watch, &go, 1) == 0) {  /* Smart Build is gone: nobody waits for our status */
            stop_group(grace, false);
            killpg(getpgrp(), SIGKILL);
            _exit(1);
        }
    }
    if (got[SIGINT] || got[SIGQUIT] || got[SIGTERM] || got[SIGHUP]) stop_group(grace, true);
    if (WIFSIGNALED(status)) die_like(WTERMSIG(status));
    if (got[SIGINT] && WEXITSTATUS(status) == 128 + SIGINT) die_like(SIGINT);  /* it caught Ctrl-C and exited 130 */
    _exit(WEXITSTATUS(status));
}

/* ---- running the command ---- */
static char **args; static size_t arg_count, arg_cap;
void sb_arg(ClackString s) {
    if (arg_count + 2 > arg_cap) {
        arg_cap = arg_cap ? arg_cap * 2 : 32;
        args = realloc(args, arg_cap * sizeof *args);
        if (!args) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    }
    args[arg_count++] = cstr(s); args[arg_count] = NULL;
}
void sb_setenv(ClackString name, ClackString value, bool overwrite) { char *n = cstr(name), *v = cstr(value); setenv(n, v, overwrite); free(n); free(v); }

static struct { int64_t exit_code, signal, child_signal; bool timed_out, log_failed; double duration; } outcome;
int64_t sb_out_exit(void) { return outcome.exit_code; }
int64_t sb_out_signal(void) { return outcome.signal; }
int64_t sb_out_child_signal(void) { return outcome.child_signal; }
bool sb_out_timed_out(void) { return outcome.timed_out; }
bool sb_out_log_failed(void) { return outcome.log_failed; }
double sb_out_duration(void) { return outcome.duration; }

static bool group_alive(pid_t g) { return killpg(g, 0) == 0 || errno != ESRCH; }
static bool foreground_is(int tty, pid_t g) { return tcgetpgrp(tty) == g; }
static void set_foreground(int tty, pid_t g) {
    struct sigaction ignore, before; memset(&ignore, 0, sizeof ignore); ignore.sa_handler = SIG_IGN;
    sigaction(SIGTTOU, &ignore, &before); (void)tcsetpgrp(tty, g); sigaction(SIGTTOU, &before, NULL);
}
/* stdin, when the command should own the terminal: ours is the foreground job, stdout is the same terminal, and
 * Ctrl-C is not ignored (as it is for `&` in a script). */
static int controlling_tty(void) {
    char in[256], out[256];
    if (is_ignored(SIGINT) || !isatty(0) || !isatty(1) || tcgetpgrp(0) != getpgrp()) return -1;
    if (ttyname_r(0, in, sizeof in) != 0 || ttyname_r(1, out, sizeof out) != 0 || strcmp(in, out) != 0) return -1;
    return 0;
}
/* The command could not be started. */
static bool not_started(const char *what, const char *path, int error) {
    char said[PATH_MAX + 256];
    int n = snprintf(said, sizeof said, "smart-build: cannot %s%s%s: %s\n", what, path ? " " : "", path ? path : "", strerror(error));
    note(said, n < (int)sizeof said ? (size_t)n : sizeof said - 1);
    outcome.exit_code = first_signal ? 128 + first_signal : 126;
    outcome.signal = first_signal;
    return false;
}
static void begin_stop(pid_t group, int sig) { killpg(group, sig); if (sig != SIGHUP) killpg(group, SIGCONT); }

/* Runs the pushed arguments in cwd. timeout < 0 is none; empty log paths mean the command keeps our streams. */
bool sb_run(ClackString cwd, double timeout, double grace, ClackString out_log, ClackString err_log) {
    double started = sb_mono();
    memset(&outcome, 0, sizeof outcome);
    bool logged = out_log.len > 0;
    int tty = logged ? -1 : controlling_tty();
    int logs[2] = { -1, -1 }, pipes[2][2] = { { -1, -1 }, { -1, -1 } }, watch[2];
    char *dir = cstr(cwd);
    if (logged) for (int i = 0; i < 2; i++) {
        char *p = cstr(i ? err_log : out_log);
        logs[i] = open(p, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (logs[i] < 0 || pipe(pipes[i]) != 0) {
            not_started("open the shared output", p, errno);
            free(p); free(dir); return false;
        }
        free(p);
    }
    if (pipe(watch) != 0 || (wake[0] < 0 && !open_wake())) {
        free(dir);
        return not_started("start the command guard", NULL, errno);
    }
    fcntl(watch[1], F_SETFD, FD_CLOEXEC);
    sb_catch_signals();
    handle(SIGCHLD, on_child);
    fflush(NULL);

    /* Blocked across the fork, so a stop signal sent to the new group is never lost before the guard can take it. */
    sigset_t all, mask; sigfillset(&all); sigprocmask(SIG_BLOCK, &all, &mask);
    pid_t group = fork();
    if (group == 0) {
        setpgid(0, 0);
        if (logged) {
            int null = open("/dev/null", O_RDONLY);
            if (null < 0 || dup2(null, 0) < 0 || dup2(pipes[0][1], 1) < 0 || dup2(pipes[1][1], 2) < 0) _exit(126);
        }
        if (chdir(dir) != 0) { dprintf(2, "smart-build: cannot start the command guard: %s\n", strerror(errno)); _exit(126); }
        guard_main(watch[0], grace, args, &mask);
        _exit(1);
    }
    int fork_error = errno;
    sigprocmask(SIG_SETMASK, &mask, NULL);
    free(dir);
    close(watch[0]);
    if (group < 0) {
        close(watch[1]);
        return not_started("start the command guard", NULL, fork_error);
    }
    setpgid(group, group);  /* closes the race with the child's own setpgid */
    if (logged) for (int i = 0; i < 2; i++) close(pipes[i][1]);
    if (tty >= 0 && foreground_is(tty, getpgrp())) set_foreground(tty, group);
    if (tty >= 0) handle(SIGCONT, on_continue);
    (void)!write(watch[1], "g", 1);  /* the command starts only now, once the terminal is its own */

    /* A slow reader of our output must not hold up the time limit, a signal or the other stream, so nothing here blocks:
     * up to 1 MiB of each stream waits for its reader, and only then does the command wait too. (An old shell gives up a write
     * to a full pipe when a signal cuts it short, so the pipe is emptied without delay.) When the command has ended, the pipes
     * are emptied into the logs whether or not the reader keeps up; sb_show_rest() delivers what is behind. */
    enum { WAITING = 1 << 20, AT_ONCE = 65536, ROOM = 2 * WAITING };  /* twice the room, so it is moved to the front once per MiB */
    static char pending[2][ROOM]; size_t from[2] = { 0, 0 }, left[2] = { 0, 0 };
    bool stopping = false, killed = false, exited = false, open_out[2] = { logged, logged }, sink_ok[2] = { true, true }, late[2] = { false, false }, log_ok[2] = { logged, logged };
    double kill_at = 0, drain_until = 0;
    int status = 0;
    for (;;) {
        double now = sb_mono();
        if (first_signal && !stopping) {
            stopping = true; kill_at = now + grace;
            begin_stop(group, first_signal);  /* also when the command itself has ended: what it left behind stops with us */
            if (exited) drain_until = now + 1;
        }
        if (!exited) {
            if (timeout >= 0 && !stopping && now - started >= timeout) {
                outcome.timed_out = true; stopping = true; kill_at = now + grace;
                begin_stop(group, SIGTERM);
                char said[96];
                note(said, (size_t)snprintf(said, sizeof said, "smart-build: timed out after %gs; stopping the command\n", timeout));
            }
            if (stopping && !killed && now >= kill_at) { killed = true; if (group_alive(group)) killpg(group, SIGKILL); }
            if (continued) { continued = 0; if (tty >= 0 && foreground_is(tty, getpgrp())) set_foreground(tty, group); }
            pid_t done = waitpid(group, &status, WUNTRACED | WNOHANG);
            if (done < 0 && errno == ECHILD) {
                static const char said[] = "smart-build: lost track of the command (already reaped); its exit status is unknown\n";
                note(said, sizeof said - 1);
                status = 1 << 8; exited = true;
            } else if (done == group && WIFSTOPPED(status)) {
                if (tty < 0) {
                    static const char said[] = "smart-build: the command stopped because it wants the terminal, which it does not own here "
                                               "(output piped or run in the background); Ctrl-C to stop it\n";
                    if (WSTOPSIG(status) == SIGTTIN || WSTOPSIG(status) == SIGTTOU) note(said, sizeof said - 1);
                } else {  /* Ctrl-Z: stop our whole job, as a shell expects, and resume together */
                    if (foreground_is(tty, group)) set_foreground(tty, getpgrp());
                    killpg(getpgrp(), SIGTSTP);
                    if (foreground_is(tty, getpgrp())) set_foreground(tty, group);
                    killpg(group, SIGCONT);
                }
                continue;
            } else if (done == group) exited = true;
            if (exited) {
                /* Something the command left behind may still write here. It gets as long as in 0.x, within the time limit. */
                drain_until = sb_mono() + (stopping ? 1 : 10);
                if (timeout >= 0 && started + timeout < drain_until) drain_until = started + timeout;
                for (int i = 0; i < 2; i++) if (left[i]) {
                    late[i] = true;
                    if (!log_ok[i]) { rest[i].logged = rest[i].shown; keep_more(i, pending[i] + from[i], left[i]); }
                    left[i] = 0;
                }
            }
        }
        /* The output ends when the pipes close or at that limit, but never before what is already in them has been read. */
        if (exited && !open_out[0] && !open_out[1]) break;
        if (exited && sb_mono() >= drain_until) {
            struct pollfd in[2] = { { open_out[0] ? pipes[0][0] : -1, POLLIN, 0 }, { open_out[1] ? pipes[1][0] : -1, POLLIN, 0 } };
            if (sb_mono() >= drain_until + 1 || poll(in, 2, 0) <= 0) {
                static const char said[] = "smart-build: not waiting for output of what the command left running\n";
                if (!stopping) note(said, sizeof said - 1);
                break;
            }
        }
        double wait = exited ? drain_until - sb_mono() : -1;
        if (exited && wait < 0) wait = 0;
        if (!exited && timeout >= 0 && !stopping) wait = started + timeout - now;
        if (!exited && stopping && !killed) wait = kill_at - now;
        int ms = wait < 0 ? -1 : wait > 3600 ? 3600000 : (int)(wait * 1000) + 1;
        struct pollfd fds[5] = { { wake[0], POLLIN, 0 }, { -1, 0, 0 }, { -1, 0, 0 }, { -1, 0, 0 }, { -1, 0, 0 } };
        for (int i = 0; i < 2; i++) {
            if (left[i]) fds[i + 1] = (struct pollfd){ i + 1, POLLOUT, 0 };
            if (!open_out[i] || left[i] > WAITING - AT_ONCE) continue;
            fds[i + 3] = (struct pollfd){ pipes[i][0], POLLIN, 0 };
            if (!left[i]) from[i] = 0;
            if (from[i] + left[i] > ROOM - AT_ONCE) { memmove(pending[i], pending[i] + from[i], left[i]); from[i] = 0; }
        }
        if (poll(fds, 5, ms) <= 0) continue;
        if (fds[0].revents) drain_wake();
        /* Both pipes, one right after the other: when one is empty again, what wrote to it may end and so interrupt what still
         * waits to write to the other. */
        char *came[2] = { NULL, NULL }; ssize_t size[2] = { 0, 0 };
        for (int i = 0; i < 2; i++) if (fds[i + 3].revents) {
            came[i] = pending[i] + from[i] + left[i];
            size[i] = read(pipes[i][0], came[i], AT_ONCE);
            if (size[i] == 0 || (size[i] < 0 && errno != EINTR)) open_out[i] = false;
        }
        for (int i = 0; i < 2; i++) if (fds[i + 1].revents && left[i] && size[i] <= 0) {
            ssize_t w = sink_some(i + 1, pending[i] + from[i], left[i]);
            if (w < 0) { sink_ok[i] = false; left[i] = 0; } else { from[i] += (size_t)w; left[i] -= (size_t)w; rest[i].shown += w; }
        }
        for (int i = 0; i < 2; i++) if (size[i] > 0) {
            ssize_t n = size[i];
            if (log_ok[i] && write_all(logs[i], came[i], (size_t)n)) rest[i].logged += n;
            else if (log_ok[i]) {  /* from here on only our own reader gets this stream; whoever shares the build runs it again */
                log_ok[i] = false;
                if (!outcome.log_failed) {
                    char said[256];
                    note(said, (size_t)snprintf(said, sizeof said, "smart-build: cannot write the shared output (%s); identical builds that wait for it will run themselves\n", strerror(errno)));
                }
                outcome.log_failed = true;
            }
            if (!sink_ok[i]) continue;
            if (late[i]) { if (!log_ok[i]) keep_more(i, came[i], (size_t)n); continue; }
            left[i] += (size_t)n;
            /* While the command runs, back to its pipes before long: they are what it may be waiting for. */
            struct pollfd out = { i + 1, POLLOUT, 0 };
            for (int turn = 0; left[i] && (exited || turn < 16) && poll(&out, 1, 0) > 0; turn++) {
                ssize_t w = sink_some(i + 1, pending[i] + from[i], left[i]);
                if (w < 0) { sink_ok[i] = false; left[i] = 0; } else { from[i] += (size_t)w; left[i] -= (size_t)w; rest[i].shown += w; }
            }
            if (exited && left[i]) {
                late[i] = true;
                if (!log_ok[i]) { rest[i].logged = rest[i].shown; keep_more(i, pending[i] + from[i], left[i]); }
                left[i] = 0;
            }
        }
    }
    if (tty >= 0) {
        handle(SIGCONT, SIG_DFL);
        pid_t current = tcgetpgrp(tty);  /* macOS clears the foreground group when that group dies */
        if (current != getpgrp() && (current <= 0 || current == group || !group_alive(current))) set_foreground(tty, getpgrp());
    }
    if (stopping) {  /* what the command left in its group goes too, within the same grace period */
        double end = sb_mono() + grace;
        while (group_alive(group) && sb_mono() < end) pause_ms(20);
        if (group_alive(group)) killpg(group, SIGKILL);
    }
    if (logged) for (int i = 0; i < 2; i++) {
        close(pipes[i][0]);
        if (late[i] && sink_ok[i]) rest[i].fd = logs[i]; else close(logs[i]);
    }
    close(watch[1]);
    outcome.duration = sb_mono() - started;
    outcome.child_signal = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
    outcome.exit_code = outcome.child_signal ? 128 + outcome.child_signal : WEXITSTATUS(status);
    if (outcome.timed_out) outcome.exit_code = 124;
    else if (first_signal) { outcome.signal = first_signal; outcome.exit_code = 128 + first_signal; }
    return true;
}

/* A JSON string literal byte-identical to Python's json.dumps, so shared-build keys match those of 0.4 and earlier. */
ClackString sb_json_ascii(ClackString s) {
    char *out = malloc(s.len * 6 + 3); size_t n = 0;
    if (!out) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    out[n++] = '"';
    for (size_t i = 0; i < s.len;) {
        unsigned char c = (unsigned char)s.data[i];
        const char *plain = strchr("\"\\\n\r\t\f\b", c);
        if (c && plain) { out[n++] = '\\'; out[n++] = "\"\\nrtfb"[plain - "\"\\\n\r\t\f\b"]; i++; continue; }
        if (c >= 0x20 && c < 0x7f) { out[n++] = (char)c; i++; continue; }
        int len; int32_t known = scalar(s.data + i, s.len - i, &len);
        uint32_t cp = known >= 0 ? (uint32_t)known : 0xdc00u + c;  /* Python's surrogateescape for bytes that are not UTF-8 */
        if (cp >= 0x10000) { cp -= 0x10000; n += (size_t)sprintf(out + n, "\\u%04x\\u%04x", 0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff)); }
        else n += (size_t)sprintf(out + n, "\\u%04x", cp);
        i += (size_t)len;
    }
    out[n++] = '"';
    ClackString result = clack_str_from_len(out, n);
    free(out);
    return result;
}

/* The same text with U+FFFD for every byte that is not UTF-8. */
ClackString sb_readable(ClackString s) {
    char *out = malloc(s.len * 3 + 1); size_t n = 0;
    if (!out) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    for (size_t i = 0; i < s.len;) {
        int len; int32_t cp = scalar(s.data + i, s.len - i, &len);
        n += put_scalar(out + n, cp < 0 ? 0xfffd : (uint32_t)cp); i += (size_t)len;
    }
    ClackString result = clack_str_from_len(out, n);
    free(out);
    return result;
}
static int hex4(const char *s) { int v = 0; for (int i = 0; i < 4; i++) { const char *d = "0123456789abcdef", *at = s[i] ? strchr(d, s[i] | 32) : NULL; if (!at) return -1; v = v * 16 + (int)(at - d); } return v; }
/* JSON with half a surrogate pair, which is how such a byte is written there, replaced by U+FFFD so that it parses. */
ClackString sb_json_readable(ClackString s) {
    char *out = malloc(s.len + 1); size_t n = 0;
    if (!out) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
    for (size_t i = 0; i < s.len;) {
        size_t take = s.data[i] == '\\' && i + 1 < s.len ? 2 : 1;
        int unit = take == 2 && s.data[i + 1] == 'u' && i + 6 <= s.len ? hex4(s.data + i + 2) : -1;
        if (unit >= 0) take = 6;
        if (unit >= 0xd800 && unit < 0xe000) {
            int next = unit < 0xdc00 && i + 12 <= s.len && s.data[i + 6] == '\\' && s.data[i + 7] == 'u' ? hex4(s.data + i + 8) : -1;
            if (next >= 0xdc00 && next < 0xe000) take = 12;
            else { memcpy(out + n, "\\ufffd", 6); n += 6; i += 6; continue; }
        }
        memcpy(out + n, s.data + i, take); n += take; i += take;
    }
    ClackString result = clack_str_from_len(out, n);
    free(out);
    return result;
}

/* ---- small text helpers the queue needs ---- */
bool sb_before(ClackString a, ClackString b) {
    size_t n = a.len < b.len ? a.len : b.len;
    int c = n ? memcmp(a.data, b.data, n) : 0;
    return c < 0 || (c == 0 && a.len < b.len);
}
static ClackString number_text(const char *b, size_t size, int n) { return n < 0 ? clack_str_from_len("0", 1) : clack_str_from_len(b, (size_t)n < size ? (size_t)n : size - 1); }
/* The largest double has 309 digits before the point. One that is not a number, or infinite, is written as 0. */
ClackString sb_fixed(double value, int64_t places) {
    char b[400];
    if (!(value - value == 0)) value = 0;
    return number_text(b, sizeof b, snprintf(b, sizeof b, "%.*f", places < 0 ? 0 : places > 20 ? 20 : (int)places, value));
}
ClackString sb_general(double value) { char b[64]; return number_text(b, sizeof b, snprintf(b, sizeof b, "%g", value)); }

/* ---- updates: a check that outlives the command, and the installer ---- */
/* Starts `path word` in its own session at low priority with no terminal and no inherited files. Never waited for. */
void sb_detach(ClackString path, ClackString word) {
    char *p = cstr(path), *w = cstr(word), *argv[] = { p, w, NULL };
    pid_t first = fork();
    if (first == 0) {
        setsid();
        if (fork() != 0) _exit(0);
        close_inherited(-1);
        int null = open("/dev/null", O_RDWR);
        if (null < 0) _exit(1);
        dup2(null, 0); dup2(null, 1); dup2(null, 2);
        if (null > 2) close(null);
        (void)!nice(10);
        setenv("SMART_BUILD_NO_UPDATE_CHECK", "1", 1);  /* nothing it starts checks again */
        execv(p, argv);
        _exit(1);
    }
    if (first > 0) while (waitpid(first, NULL, 0) < 0 && errno == EINTR) {}
    free(p); free(w);
}
/* Runs /bin/sh on a script with stdin closed. log "" keeps our output; otherwise it is appended there. */
int64_t sb_run_script(ClackString script, ClackString log) {
    char *s = cstr(script), *l = cstr(log);
    fflush(NULL);
    pid_t pid = fork();
    if (pid == 0) {
        setpgid(0, 0);
        int null = open("/dev/null", O_RDONLY);
        if (null >= 0) dup2(null, 0);
        if (*l) {
            int fd = open(l, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
            if (fd < 0) _exit(126);
            dup2(fd, 1); dup2(fd, 2);
        }
        close_inherited(-1);
        execl("/bin/sh", "sh", s, (char *)NULL);
        _exit(127);
    }
    int status = 1 << 8;
    if (pid > 0) setpgid(pid, pid);
    /* A stop signal goes to the script and what it is running; it puts things back, and the caller cleans up after it. */
    for (bool told = false; pid > 0 && waitpid(pid, &status, WNOHANG) == 0; pause_ms(20))
        if (first_signal && !told) { told = true; killpg(pid, first_signal); }
    free(s); free(l);
    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status);
}
bool sb_rename(ClackString from, ClackString to) {
    char *a = cstr(from), *b = cstr(to);
    bool ok = rename(a, b) == 0;
    if (!ok) set_error(errno);
    free(a); free(b);
    return ok;
}
/* Puts a symlink to `target` at `path`, replacing whatever file is there in one step. */
bool sb_relink(ClackString target, ClackString path) {
    char *t = cstr(target), *p = cstr(path), staged[PATH_MAX];
    bool ok = snprintf(staged, sizeof staged, "%s.link.%ld", p, (long)getpid()) < (int)sizeof staged;
    if (!ok) set_error(ENAMETOOLONG);
    else {
        (void)unlink(staged);
        ok = symlink(t, staged) == 0 && rename(staged, p) == 0;
        if (!ok) { set_error(errno); (void)unlink(staged); }
    }
    free(t); free(p);
    return ok;
}
/* Keeps a log to its newest `limit` bytes. */
void sb_trim(ClackString path, int64_t limit) {
    char *p = cstr(path), *tail = malloc((size_t)limit);
    int fd = open(p, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    struct stat s;
    if (tail && fd >= 0 && fstat(fd, &s) == 0 && s.st_size > limit) {
        ssize_t n = pread(fd, tail, (size_t)limit, s.st_size - limit);
        if (n > 0 && ftruncate(fd, 0) == 0) (void)!pwrite(fd, tail, (size_t)n, 0);
    }
    if (fd >= 0) close(fd);
    free(tail); free(p);
}
/* At most `width` characters, never half of one; a shortened text ends in an ellipsis. */
ClackString sb_clip(ClackString s, int64_t width) {
    size_t i = 0, cut = 0; int64_t seen = 0;
    while (i < s.len) {
        if (seen == width - 1) cut = i;
        if (seen == width) {
            char *out = malloc(cut + 3);
            if (!out) { fputs("smart-build: out of memory\n", stderr); _exit(1); }
            memcpy(out, s.data, cut); memcpy(out + cut, "\xe2\x80\xa6", 3);
            ClackString r = clack_str_from_len(out, cut + 3);
            free(out);
            return r;
        }
        do i++; while (i < s.len && ((unsigned char)s.data[i] & 0xc0) == 0x80);
        seen++;
    }
    return clack_str_from_len(s.data, s.len);
}
