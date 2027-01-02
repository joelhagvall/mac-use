// ctl-client.c - Pure-C Unix socket client (libSystem only, ~2 ms spawn).
// Shared by safari-ctl and mac-ax-ctl via compile-time defines:
//   -DCTL_NAME=\"safari-ctl\" -DDAEMON_NAME=\"safari-ctld\" -DNO_DAEMON_ENV=\"SAFARI_CTL_NO_DAEMON\"
//   -DSOCK_DIR_ENV=\"SAFARI_CTL_SOCK_DIR\" -DDEFAULT_SHARE_DIR=\"...\"
// Binary framing eliminates JSON encoding/escaping overhead across the local socket.

#include <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#ifndef CTL_NAME
#define CTL_NAME "safari-ctl"
#endif
#ifndef DAEMON_NAME
#define DAEMON_NAME "safari-ctld"
#endif
#ifndef NO_DAEMON_ENV
#define NO_DAEMON_ENV "SAFARI_CTL_NO_DAEMON"
#endif
#ifndef SOCK_DIR_ENV
#define SOCK_DIR_ENV "SAFARI_CTL_SOCK_DIR"
#endif
#ifndef DEFAULT_SHARE_DIR
#define DEFAULT_SHARE_DIR ""
#endif

#define MAX_PAYLOAD_BYTES (32u * 1024u * 1024u)
#define REPLY_OK 0u
#define REPLY_STALE 1u

// Send error codes distinguish pre-send failure (safe to fallback) from post-send I/O loss.
#define SEND_OK 0
#define SEND_ERR_CONNECT (-1) // Failed before any bytes were written to peer
#define SEND_ERR_IO (-2)      // Bytes may have been sent; peer state unknown

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n > 0) {
            p += n;
            len -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return -1;
        }
    }
    return 0;
}

static int read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n > 0) {
            p += n;
            len -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return -1;
        }
    }
    return 0;
}

static void fail_json(const char *msg, int code) __attribute__((noreturn));
static void fail_json(const char *msg, int code) {
    char buf[512];
    int n = snprintf(buf, sizeof(buf), "{\"ok\":false,\"error\":\"%s\"}\n", msg);
    if (n > 0) (void)write_all(STDERR_FILENO, buf, (size_t)(n < (int)sizeof(buf) ? n : (int)sizeof(buf) - 1));
    _exit(code);
}

static int grow_buf(uint8_t **buf, size_t *cap, size_t needed) {
    if (needed > MAX_PAYLOAD_BYTES) return -1;
    if (needed <= *cap) return 0;
    size_t ncap = (*cap == 0) ? 4096 : *cap;
    while (ncap < needed) {
        if (ncap > MAX_PAYLOAD_BYTES / 2) {
            ncap = MAX_PAYLOAD_BYTES;
            break;
        }
        ncap *= 2;
    }
    if (ncap < needed) return -1;
    uint8_t *nb = (uint8_t *)realloc(*buf, ncap);
    if (!nb) return -1;
    *buf = nb;
    *cap = ncap;
    return 0;
}

static int append_u32(uint8_t **buf, size_t *len, size_t *cap, uint32_t v) {
    if (*len > MAX_PAYLOAD_BYTES || MAX_PAYLOAD_BYTES - *len < 4) return -1;
    if (grow_buf(buf, cap, *len + 4) != 0) return -1;
    uint32_t be = htonl(v);
    memcpy(*buf + *len, &be, 4);
    *len += 4;
    return 0;
}

static int append_str(uint8_t **buf, size_t *len, size_t *cap, const char *s, size_t slen) {
    if (slen > MAX_PAYLOAD_BYTES || append_u32(buf, len, cap, (uint32_t)slen) != 0) return -1;
    if (slen == 0) return 0;
    if (*len > MAX_PAYLOAD_BYTES || MAX_PAYLOAD_BYTES - *len < slen) return -1;
    if (grow_buf(buf, cap, *len + slen) != 0) return -1;
    memcpy(*buf + *len, s, slen);
    *len += slen;
    return 0;
}

static void canonicalize_path(char *path, size_t out_sz) {
    char real[PATH_MAX];
    if (realpath(path, real) && strlen(real) < out_sz) {
        strcpy(path, real);
    }
}

static int resolve_daemon_path(char *out, size_t out_sz) {
    char exe[PATH_MAX];
    uint32_t sz = sizeof(exe);
    if (_NSGetExecutablePath(exe, &sz) == 0) {
        char real[PATH_MAX];
        const char *base = realpath(exe, real) ? real : exe;
        const char *slash = strrchr(base, '/');
        if (slash) {
            size_t dirlen = (size_t)(slash - base);
            if (dirlen + 1 + strlen(DAEMON_NAME) + 1 < out_sz) {
                memcpy(out, base, dirlen);
                out[dirlen] = '/';
                strcpy(out + dirlen + 1, DAEMON_NAME);
                if (access(out, X_OK) == 0) {
                    canonicalize_path(out, out_sz);
                    return 0;
                }
            }
        }
    }
    const char *env_share = getenv("MAC_USE_SHARE_DIR");
    if (env_share && *env_share) {
        int n = snprintf(out, out_sz, "%s/%s", env_share, DAEMON_NAME);
        if (n > 0 && (size_t)n < out_sz && access(out, X_OK) == 0) {
            canonicalize_path(out, out_sz);
            return 0;
        }
    }
    if (DEFAULT_SHARE_DIR[0] != '\0') {
        int n = snprintf(out, out_sz, "%s/%s", DEFAULT_SHARE_DIR, DAEMON_NAME);
        if (n > 0 && (size_t)n < out_sz && access(out, X_OK) == 0) {
            canonicalize_path(out, out_sz);
            return 0;
        }
    }
    const char *home = getenv("HOME");
    if (home) {
        int n = snprintf(out, out_sz, "%s/.local/share/mac-use/%s", home, DAEMON_NAME);
        if (n > 0 && (size_t)n < out_sz && access(out, X_OK) == 0) {
            canonicalize_path(out, out_sz);
            return 0;
        }
        n = snprintf(out, out_sz, "%s/.local/bin/%s", home, DAEMON_NAME);
        if (n > 0 && (size_t)n < out_sz && access(out, X_OK) == 0) {
            canonicalize_path(out, out_sz);
            return 0;
        }
    }
    return -1;
}

#ifdef EXTRA_STAMP_ENV
static void hash_file_prefix16(const char *path, char out_hex[17]) {
    strcpy(out_hex, "0000000000000000");
    if (!path || !*path) return;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[8192];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        else if (n == 0) break;
        else if (errno == EINTR) continue;
        else { close(fd); return; }
    }
    close(fd);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    for (int i = 0; i < 8; i++) {
        snprintf(out_hex + i * 2, 3, "%02x", digest[i]);
    }
    out_hex[16] = '\0';
}
#endif

static void compute_version_stamp(const char *daemon_path, char *out, size_t out_sz) {
    struct stat st1;
    long long m1 = 0, s1 = 0;
    if (stat(daemon_path, &st1) == 0) {
        m1 = (long long)st1.st_mtimespec.tv_sec;
        s1 = (long long)st1.st_size;
    }
#ifdef EXTRA_STAMP_ENV
    const char *extra = getenv(EXTRA_STAMP_ENV);
    char extra_buf[PATH_MAX];
    if (!extra || !*extra) {
        const char *slash = strrchr(daemon_path, '/');
        if (slash) {
            size_t dl = (size_t)(slash - daemon_path);
            snprintf(extra_buf, sizeof(extra_buf), "%.*s/%s", (int)dl, daemon_path, EXTRA_STAMP_FILE);
            if (access(extra_buf, R_OK) == 0) extra = extra_buf;
        }
        if ((!extra || !*extra) && DEFAULT_SHARE_DIR[0] != '\0') {
            snprintf(extra_buf, sizeof(extra_buf), "%s/%s", DEFAULT_SHARE_DIR, EXTRA_STAMP_FILE);
            if (access(extra_buf, R_OK) == 0) extra = extra_buf;
        }
        if (!extra || !*extra) {
            const char *home = getenv("HOME");
            if (home) {
                snprintf(extra_buf, sizeof(extra_buf), "%s/.local/share/mac-use/%s", home, EXTRA_STAMP_FILE);
                extra = extra_buf;
            }
        }
    }
    char extra_hash[17];
    hash_file_prefix16(extra, extra_hash);
    snprintf(out, out_sz, "v3-%lld:%lld-h%s-%s", m1, s1, extra_hash, daemon_path);
#else
    snprintf(out, out_sz, "v3-%lld:%lld-%s", m1, s1, daemon_path);
#endif
}

static int verify_runtime_dir(const char *dir) {
    struct stat st;
    uid_t uid = getuid();
    if (lstat(dir, &st) != 0) return -1;
    if (!S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode) || st.st_uid != uid) return -1;
    if ((st.st_mode & 077) != 0) {
        if (chmod(dir, 0700) != 0) return -1;
        if (lstat(dir, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != uid || (st.st_mode & 077) != 0) return -1;
    }
    return 0;
}

static int ensure_runtime_dir(const char *dir) {
    if (verify_runtime_dir(dir) == 0) return 0;
    if (mkdir(dir, 0700) == 0) {
        (void)chmod(dir, 0700);
        return verify_runtime_dir(dir);
    }
    if (errno == EEXIST) {
        return verify_runtime_dir(dir);
    }
    return -1;
}

static int connect_sock(const char *sock_path, int timeout_sec) {
    if (strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval tv;
    tv.tv_sec = timeout_sec > 0 ? timeout_sec : 60;
    tv.tv_usec = 0;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    uid_t euid = (uid_t)-1;
    gid_t egid = (gid_t)-1;
    if (getpeereid(fd, &euid, &egid) != 0 || euid != getuid()) {
        close(fd);
        return -1;
    }
    return fd;
}

static pid_t g_spawned_daemons[64];
static int g_spawned_daemon_count = 0;

static void reap_spawned_daemons(void) {
    int out = 0;
    for (int i = 0; i < g_spawned_daemon_count; i++) {
        pid_t p = g_spawned_daemons[i];
        int st = 0;
        pid_t r = waitpid(p, &st, WNOHANG);
        if (r == 0) g_spawned_daemons[out++] = p;
    }
    g_spawned_daemon_count = out;
}

static void spawn_daemon(const char *daemon_path) {
    reap_spawned_daemons();
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

    char *argv[] = {(char *)daemon_path, (char *)"--daemon", NULL};
    pid_t pid = 0;
    int rc = posix_spawn(&pid, daemon_path, &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    if (rc == 0 && pid > 1 && g_spawned_daemon_count < (int)(sizeof(g_spawned_daemons) / sizeof(g_spawned_daemons[0]))) {
        g_spawned_daemons[g_spawned_daemon_count++] = pid;
    }
}

static int str_in_list(const char *s, const char *const *list) {
    for (int i = 0; list && list[i]; i++) {
        if (strcmp(s, list[i]) == 0) return 1;
    }
    return 0;
}

static int needs_stdin(int argc, char **argv) {
    if (argc < 2) return 0;
    static const char *const parallel_valued[] = {"--timeout", NULL};
    static const char *const eval_valued[] = {"--timeout", "--window", "--tab", NULL};
    static const char *const batch_valued[] = {
        "--timeout", "--window", "--tab", "--settle", "--wait-until", "--wait-text",
        "--max-text", "--max", "--max-refs", "--max-nodes", "--done-when", "--checkpoint", "--state-dir", "--query", NULL
    };
    const char *const *valued = NULL;
    int allow_win_tab = 0;
    int payload_pos = -1;
    if (strcmp(argv[0], "parallel") == 0) {
        valued = parallel_valued;
        payload_pos = 0;
    } else if (strcmp(argv[0], "eval") == 0 || strcmp(argv[0], "js") == 0) {
        valued = eval_valued;
        allow_win_tab = 1;
        payload_pos = 1;
    } else if (strcmp(argv[0], "batch") == 0) {
        valued = batch_valued;
        allow_win_tab = (strcmp(CTL_NAME, "safari-ctl") == 0);
        payload_pos = 1;
    } else {
        return 0;
    }
    const char *pos[2] = {NULL, NULL};
    int npos = 0;
    int has_win_tab = 0;
    int after_dd = 0;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!after_dd && strcmp(a, "--") == 0) { after_dd = 1; continue; }
        if (!after_dd && str_in_list(a, valued)) {
            if (allow_win_tab && (strcmp(a, "--window") == 0 || strcmp(a, "--tab") == 0)) has_win_tab = 1;
            if (i + 1 >= argc) return 0;
            i++;
            continue;
        }
        if (!after_dd && a[0] == '-' && a[1] != '\0') continue;
        if (npos < 2) pos[npos] = a;
        npos++;
    }
    int slot = (allow_win_tab && has_win_tab) ? 0 : payload_pos;
    return (slot >= 0 && slot < 2 && pos[slot] != NULL && strcmp(pos[slot], "-") == 0);
}

static int is_readonly_cmd(int argc, char **argv) {
    if (argc < 1) return 1;
    // G9: --diff mutates the diff baseline, so a lost-reply retry would falsely return "unchanged".
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--diff") == 0) return 0;
    }
    const char *c = argv[0];
    if (strcmp(c, "tabs") == 0 || strcmp(c, "list") == 0 || strcmp(c, "read") == 0 ||
        strcmp(c, "text") == 0 || strcmp(c, "read-all") == 0 || strcmp(c, "snapshot") == 0 ||
        strcmp(c, "snapshot-all") == 0 || strcmp(c, "wait-download") == 0 || strcmp(c, "doctor") == 0 ||
        strcmp(c, "apps") == 0 || strcmp(c, "inspect") == 0 || strcmp(c, "get") == 0 ||
        strcmp(c, "ocr") == 0 || strcmp(c, "obstacles") == 0 || strcmp(c, "inspect-resume") == 0 ||
        strcmp(c, "-h") == 0 || strcmp(c, "--help") == 0 || strcmp(c, "help") == 0 ||
        strcmp(c, "--version") == 0 || strcmp(c, "-v") == 0 || strcmp(c, "version") == 0) {
        return 1;
    }
    if (strcmp(c, "net") == 0) {
        const char *pos0 = NULL, *pos1 = NULL;
        int npos = 0, has_win = 0, has_tab = 0, has_clear = 0, after_dd = 0;
        for (int i = 1; i < argc; i++) {
            const char *a = argv[i];
            if (!after_dd && strcmp(a, "--") == 0) { after_dd = 1; continue; }
            if (!after_dd && (strcmp(a, "--max") == 0 || strcmp(a, "--filter") == 0 ||
                              strcmp(a, "--window") == 0 || strcmp(a, "--tab") == 0)) {
                if (strcmp(a, "--window") == 0) has_win = 1;
                else if (strcmp(a, "--tab") == 0) has_tab = 1;
                i++;
                continue;
            }
            if (!after_dd && strcmp(a, "--clear") == 0) { has_clear = 1; continue; }
            if (!after_dd && strcmp(a, "--capture-bodies") == 0) continue;
            if (!after_dd && a[0] == '-') return 0;
            if (npos == 0) pos0 = a;
            else if (npos == 1) pos1 = a;
            npos++;
        }
        if (has_clear) return 0;
        const char *action = (has_win || has_tab) ? pos0 : pos1;
        if (action && strcmp(action, "read") == 0) return 1;
    }
    return 0;
}

static int command_timeout_sec(int argc, char **argv) {
    if (argc < 1) return 30;
    const char *c = argv[0];
    int base = 60;
    if (strcmp(c, "wait") == 0 || strcmp(c, "wait-download") == 0 ||
        strcmp(c, "fetch") == 0 || strcmp(c, "batch") == 0 || strcmp(c, "resume") == 0 ||
        strcmp(c, "parallel") == 0 || strcmp(c, "screenshot") == 0) {
        base = 180;
    }
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], "--timeout") == 0) {
            double req = strtod(argv[i + 1], NULL);
            if (req > 0.0 && req <= 3600.0) {
                int needed = (int)req + 30;
                if (needed > base) base = needed;
            }
            i++;
        }
    }
    return base;
}

static int is_daemon_status_or_stop(int argc, char **argv) {
    if (argc >= 1 && strcmp(argv[0], "daemon") == 0) {
        if (argc == 1 || strcmp(argv[1], "status") == 0 || strcmp(argv[1], "stop") == 0) {
            return 1;
        }
    }
    return 0;
}

static char *read_all_stdin(size_t *out_len, int *err_out) {
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) { *err_out = 1; return NULL; }
    for (;;) {
        if (len + 4096 > cap) {
            if (cap >= MAX_PAYLOAD_BYTES) {
                // Check if more stdin bytes remain beyond the limit
                char probe;
                ssize_t extra = read(STDIN_FILENO, &probe, 1);
                if (extra > 0) {
                    free(buf);
                    *err_out = 2; // too large
                    return NULL;
                }
                if (extra < 0 && errno == EINTR) continue;
                if (extra < 0) {
                    free(buf);
                    *err_out = 1;
                    return NULL;
                }
                break;
            }
            size_t ncap = cap * 2;
            if (ncap > MAX_PAYLOAD_BYTES) ncap = MAX_PAYLOAD_BYTES;
            char *nb = (char *)realloc(buf, ncap);
            if (!nb) { free(buf); *err_out = 1; return NULL; }
            buf = nb;
            cap = ncap;
        }
        size_t avail = cap - len;
        ssize_t n = read(STDIN_FILENO, buf + len, avail);
        if (n > 0) len += (size_t)n;
        else if (n == 0) break;
        else if (errno == EINTR) continue;
        else { free(buf); *err_out = 1; return NULL; }
    }
    *out_len = len;
    *err_out = 0;
    return buf;
}

// Forward declarations for pipe mode
static int send_on_fd(int fd, const uint8_t *frame, size_t frame_len,
                      uint32_t *out_status, int32_t *out_exit,
                      char **out_stdout, uint32_t *out_stdout_len,
                      char **out_stderr, uint32_t *out_stderr_len);

static int is_socket_dead_before_send(int fd) {
    if (fd < 0) return 1;
    struct pollfd pfd = { .fd = fd, .events = POLLIN | POLLHUP | POLLERR, .revents = 0 };
    int pr = poll(&pfd, 1, 0);
    if (pr > 0) return 1; // Idle keep-alive socket readable or hung up -> daemon closed it
    if (pr < 0 && errno != EINTR) return 1;
    return 0;
}

static int send_on_fd(int fd, const uint8_t *frame, size_t frame_len,
                      uint32_t *out_status, int32_t *out_exit,
                      char **out_stdout, uint32_t *out_stdout_len,
                      char **out_stderr, uint32_t *out_stderr_len) {
    uint32_t net_len = htonl((uint32_t)frame_len);
    if (write_all(fd, &net_len, 4) != 0 || write_all(fd, frame, frame_len) != 0) {
        return SEND_ERR_IO;
    }

    uint32_t hdr[4];
    if (read_all(fd, hdr, sizeof(hdr)) != 0) {
        return SEND_ERR_IO;
    }
    uint32_t status = ntohl(hdr[0]);
    int32_t exit_code = (int32_t)ntohl(hdr[1]);
    uint32_t stdout_len = ntohl(hdr[2]);
    uint32_t stderr_len = ntohl(hdr[3]);
    if (stdout_len > MAX_PAYLOAD_BYTES || stderr_len > MAX_PAYLOAD_BYTES) {
        return SEND_ERR_IO;
    }
    char *sout = NULL, *serr = NULL;
    if (stdout_len > 0) {
        sout = (char *)malloc(stdout_len);
        if (!sout || read_all(fd, sout, stdout_len) != 0) {
            free(sout);
            return SEND_ERR_IO;
        }
    }
    if (stderr_len > 0) {
        serr = (char *)malloc(stderr_len);
        if (!serr || read_all(fd, serr, stderr_len) != 0) {
            free(sout);
            free(serr);
            return SEND_ERR_IO;
        }
    }
    *out_status = status;
    *out_exit = exit_code;
    *out_stdout = sout;
    *out_stdout_len = stdout_len;
    *out_stderr = serr;
    *out_stderr_len = stderr_len;
    return SEND_OK;
}

static int is_daemon_lock_held(const char *sock_path) {
    const char *slash = strrchr(sock_path, '/');
    if (!slash) return 0;
    size_t dlen = (size_t)(slash - sock_path);
    char lock_path[PATH_MAX];
    if (dlen + 13 >= sizeof(lock_path)) return 0;
    memcpy(lock_path, sock_path, dlen);
    memcpy(lock_path + dlen, "/daemon.lock", 13);
    int lfd = open(lock_path, O_RDWR | O_NOFOLLOW);
    if (lfd < 0) return 0;
    int held = 0;
    if (flock(lfd, LOCK_EX | LOCK_NB) == 0) {
        (void)flock(lfd, LOCK_UN);
    } else if (errno == EWOULDBLOCK || errno == EAGAIN) {
        held = 1;
    }
    close(lfd);
    return held;
}

static int connect_or_start_daemon(const char *sock_path, const char *daemon_path, int auto_start, int timeout_sec) {
    int fd = connect_sock(sock_path, timeout_sec);
    if (fd < 0 && auto_start) {
        spawn_daemon(daemon_path);
        // Wait 3.0s normally, or up to 13.5s while a stopping daemon holds daemon.lock, plus a 1.0s handoff grace
        // after the lock reads free so the replacement daemon (polling every 10ms) has time to acquire it and bind.
        int saw_lock = 0;
        int free_since = -1;
        for (int i = 0; i < 6750; i++) {
            usleep(2000);
            fd = connect_sock(sock_path, timeout_sec);
            if (fd >= 0) break;
            if (i >= 1400) {
                if (is_daemon_lock_held(sock_path)) {
                    saw_lock = 1;
                    free_since = -1;
                } else if (i >= 1500) {
                    if (!saw_lock) break;
                    if (free_since < 0) free_since = i;
                    else if (i - free_since >= 500) break;
                }
            }
        }
    }
    return fd;
}

static int send_request(const char *sock_path, const char *daemon_path, const uint8_t *frame, size_t frame_len,
                        int auto_start, int timeout_sec, uint32_t *out_status, int32_t *out_exit,
                        char **out_stdout, uint32_t *out_stdout_len,
                        char **out_stderr, uint32_t *out_stderr_len) {
    if (frame_len == 0 || frame_len > MAX_PAYLOAD_BYTES) return SEND_ERR_CONNECT;
    int fd = connect_or_start_daemon(sock_path, daemon_path, auto_start, timeout_sec);
    if (fd < 0) return SEND_ERR_CONNECT;
    int rc = send_on_fd(fd, frame, frame_len, out_status, out_exit, out_stdout, out_stdout_len, out_stderr, out_stderr_len);
    close(fd);
    return rc;
}

// Wait until BOTH the listening socket is unreachable AND daemon.lock is released (up to 15.0s for active OS drain).
static int wait_daemon_down(const char *runtime_dir, const char *sock_path) {
    char lock_path[PATH_MAX];
    int ln = snprintf(lock_path, sizeof(lock_path), "%s/daemon.lock", runtime_dir);
    int has_lock_path = (ln > 0 && (size_t)ln < sizeof(lock_path));
    for (int i = 0; i < 7500; i++) { // up to 15.0s at 2ms poll (exceeds 12.0s OS-tx daemon drain)
        reap_spawned_daemons();
        int fd = connect_sock(sock_path, 1);
        if (fd >= 0) {
            close(fd);
            usleep(2000);
            continue;
        }
        if (!has_lock_path) return 0;
        int lfd = open(lock_path, O_RDWR | O_NOFOLLOW);
        if (lfd < 0) {
            if (errno == ENOENT) return 0;
            usleep(2000);
            continue;
        }
        if (flock(lfd, LOCK_EX | LOCK_NB) == 0) {
            (void)flock(lfd, LOCK_UN);
            close(lfd);
            reap_spawned_daemons();
            return 0;
        }
        close(lfd);
        usleep(2000);
    }
    reap_spawned_daemons();
    return -1;
}

#define MAX_PROTOCOL_ARGS 9999

static uint8_t *build_frame(const char *version, const char *cwd, const char *stdin_buf, size_t stdin_len,
                            int argc, char **argv, size_t *out_len) {
    if (argc < 0 || argc > MAX_PROTOCOL_ARGS) return NULL;
    uint8_t *buf = NULL;
    size_t len = 0, cap = 0;
    if (append_str(&buf, &len, &cap, version, strlen(version)) != 0 ||
        append_str(&buf, &len, &cap, cwd, strlen(cwd)) != 0 ||
        append_str(&buf, &len, &cap, stdin_buf ? stdin_buf : "", stdin_len) != 0 ||
        append_u32(&buf, &len, &cap, (uint32_t)argc) != 0) {
        free(buf);
        return NULL;
    }
    for (int i = 0; i < argc; i++) {
        if (append_str(&buf, &len, &cap, argv[i], strlen(argv[i])) != 0) {
            free(buf);
            return NULL;
        }
    }
    *out_len = len;
    return buf;
}

// --- Zero-spawn NDJSON pipe mode over a single persistent keep-alive Unix socket ---

static int pipe_append_bytes(char **buf, size_t *len, size_t *cap, const char *s, size_t n) {
    if (*len > MAX_PAYLOAD_BYTES || n > MAX_PAYLOAD_BYTES - *len) return -1;
    if (*len + n + 1 > *cap) {
        size_t ncap = (*cap == 0) ? 4096 : *cap;
        while (ncap < *len + n + 1) {
            if (ncap > MAX_PAYLOAD_BYTES / 2) { ncap = MAX_PAYLOAD_BYTES + 1; break; }
            ncap *= 2;
        }
        if (ncap < *len + n + 1) return -1;
        char *nb = (char *)realloc(*buf, ncap);
        if (!nb) return -1;
        *buf = nb;
        *cap = ncap;
    }
    if (n > 0) memcpy(*buf + *len, s, n);
    *len += n;
    (*buf)[*len] = '\0';
    return 0;
}

static int pipe_append_json_escaped(char **buf, size_t *len, size_t *cap, const char *s, size_t n) {
    if (pipe_append_bytes(buf, len, cap, "\"", 1) != 0) return -1;
    for (size_t i = 0; i < n;) {
        size_t run = i;
        while (run < n && (unsigned char)s[run] >= 0x20 && s[run] != '"' && s[run] != '\\') run++;
        if (run > i) {
            if (pipe_append_bytes(buf, len, cap, s + i, run - i) != 0) return -1;
            i = run;
            continue;
        }
        unsigned char c = (unsigned char)s[i++];
        char esc[8];
        size_t elen = 0;
        switch (c) {
            case '"': esc[0] = '\\'; esc[1] = '"'; elen = 2; break;
            case '\\': esc[0] = '\\'; esc[1] = '\\'; elen = 2; break;
            case '\n': esc[0] = '\\'; esc[1] = 'n'; elen = 2; break;
            case '\r': esc[0] = '\\'; esc[1] = 'r'; elen = 2; break;
            case '\t': esc[0] = '\\'; esc[1] = 't'; elen = 2; break;
            case '\b': esc[0] = '\\'; esc[1] = 'b'; elen = 2; break;
            case '\f': esc[0] = '\\'; esc[1] = 'f'; elen = 2; break;
            default: elen = (size_t)snprintf(esc, sizeof(esc), "\\u%04x", (unsigned)c); break;
        }
        if (pipe_append_bytes(buf, len, cap, esc, elen) != 0) return -1;
    }
    return pipe_append_bytes(buf, len, cap, "\"", 1);
}

static void pipe_skip_ws(const char **p, const char *end) {
    while (*p < end && (**p == ' ' || **p == '\t' || **p == '\r' || **p == '\n')) (*p)++;
}

static int pipe_hex4(const char **p, const char *end, uint32_t *out) {
    if (end - *p < 4) return -1;
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        unsigned char c = (unsigned char)(*p)[i];
        uint32_t d;
        if (c >= '0' && c <= '9') d = (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (uint32_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') d = (uint32_t)(c - 'A' + 10);
        else return -1;
        v = (v << 4) | d;
    }
    *p += 4;
    *out = v;
    return 0;
}

static int pipe_put_utf8(char **buf, size_t *len, size_t *cap, uint32_t cp) {
    char tmp[4];
    size_t n;
    if (cp < 0x80) { tmp[0] = (char)cp; n = 1; }
    else if (cp < 0x800) { tmp[0] = (char)(0xC0 | (cp >> 6)); tmp[1] = (char)(0x80 | (cp & 0x3F)); n = 2; }
    else if (cp < 0x10000) { tmp[0] = (char)(0xE0 | (cp >> 12)); tmp[1] = (char)(0x80 | ((cp >> 6) & 0x3F)); tmp[2] = (char)(0x80 | (cp & 0x3F)); n = 3; }
    else { tmp[0] = (char)(0xF0 | (cp >> 18)); tmp[1] = (char)(0x80 | ((cp >> 12) & 0x3F)); tmp[2] = (char)(0x80 | ((cp >> 6) & 0x3F)); tmp[3] = (char)(0x80 | (cp & 0x3F)); n = 4; }
    return pipe_append_bytes(buf, len, cap, tmp, n);
}

static char *pipe_parse_json_str(const char **p, const char *end, size_t *out_len) {
    pipe_skip_ws(p, end);
    if (*p >= end || **p != '"') return NULL;
    (*p)++;
    char *out = NULL;
    size_t len = 0, cap = 0;
    if (pipe_append_bytes(&out, &len, &cap, "", 0) != 0) return NULL;
    while (*p < end) {
        unsigned char c = (unsigned char)*(*p)++;
        if (c == '"') {
            *out_len = len;
            return out;
        }
        if (c < 0x20) { free(out); return NULL; }
        if (c != '\\') {
            if (c < 0x80) {
                char ch = (char)c;
                if (pipe_append_bytes(&out, &len, &cap, &ch, 1) != 0) { free(out); return NULL; }
                continue;
            }
            // Validate raw UTF-8 sequence (RFC 3629: no overlongs, no raw UTF-8 surrogates, <= U+10FFFF).
            size_t seq_len = 0;
            if (c >= 0xC2 && c <= 0xDF) {
                if (end - *p < 1) { free(out); return NULL; }
                unsigned char b1 = (unsigned char)(*p)[0];
                if ((b1 & 0xC0) != 0x80) { free(out); return NULL; }
                seq_len = 1;
            } else if (c >= 0xE0 && c <= 0xEF) {
                if (end - *p < 2) { free(out); return NULL; }
                unsigned char b1 = (unsigned char)(*p)[0], b2 = (unsigned char)(*p)[1];
                if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) { free(out); return NULL; }
                if (c == 0xE0 && b1 < 0xA0) { free(out); return NULL; }
                if (c == 0xED && b1 >= 0xA0) { free(out); return NULL; } // raw UTF-8 surrogate
                seq_len = 2;
            } else if (c >= 0xF0 && c <= 0xF4) {
                if (end - *p < 3) { free(out); return NULL; }
                unsigned char b1 = (unsigned char)(*p)[0], b2 = (unsigned char)(*p)[1], b3 = (unsigned char)(*p)[2];
                if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) { free(out); return NULL; }
                if (c == 0xF0 && b1 < 0x90) { free(out); return NULL; }
                if (c == 0xF4 && b1 > 0x8F) { free(out); return NULL; }
                seq_len = 3;
            } else {
                free(out);
                return NULL;
            }
            char seq[4];
            seq[0] = (char)c;
            memcpy(seq + 1, *p, seq_len);
            *p += seq_len;
            if (pipe_append_bytes(&out, &len, &cap, seq, seq_len + 1) != 0) { free(out); return NULL; }
            continue;
        }
        if (*p >= end) { free(out); return NULL; }
        char esc = *(*p)++;
        char ch = 0;
        switch (esc) {
            case '"': ch = '"'; break;
            case '\\': ch = '\\'; break;
            case '/': ch = '/'; break;
            case 'b': ch = '\b'; break;
            case 'f': ch = '\f'; break;
            case 'n': ch = '\n'; break;
            case 'r': ch = '\r'; break;
            case 't': ch = '\t'; break;
            case 'u': {
                uint32_t cp = 0;
                if (pipe_hex4(p, end, &cp) != 0) { free(out); return NULL; }
                if (cp == 0) { free(out); return NULL; } // reject embedded NUL byte in argv/stdin
                if (cp >= 0xD800 && cp < 0xDC00 && end - *p >= 6 && (*p)[0] == '\\' && (*p)[1] == 'u') {
                    const char *save = *p;
                    *p += 2;
                    uint32_t low = 0;
                    if (pipe_hex4(p, end, &low) == 0 && low >= 0xDC00 && low < 0xE000) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                    } else {
                        *p = save;
                    }
                }
                // Lone UTF-16 surrogates cannot be encoded as valid UTF-8; replace with U+FFFD.
                if (cp >= 0xD800 && cp <= 0xDFFF) cp = 0xFFFD;
                if (pipe_put_utf8(&out, &len, &cap, cp) != 0) { free(out); return NULL; }
                continue;
            }
            default: free(out); return NULL;
        }
        if (pipe_append_bytes(&out, &len, &cap, &ch, 1) != 0) { free(out); return NULL; }
    }
    free(out);
    return NULL;
}

static int pipe_parse_str_array(const char **p, const char *end, char ***out_argv, int *out_argc) {
    pipe_skip_ws(p, end);
    if (*p >= end || **p != '[') return -1;
    (*p)++;
    int cap = 16, argc = 0;
    char **argv = (char **)malloc((size_t)cap * sizeof(char *));
    if (!argv) return -1;
    pipe_skip_ws(p, end);
    if (*p < end && **p == ']') {
        (*p)++;
        *out_argv = argv;
        *out_argc = 0;
        return 0;
    }
    for (;;) {
        size_t slen = 0;
        char *s = pipe_parse_json_str(p, end, &slen);
        if (!s) {
            for (int i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            return -1;
        }
        if (argc >= MAX_PROTOCOL_ARGS) {
            free(s);
            for (int i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            return -1;
        }
        if (argc >= cap) {
            cap *= 2;
            char **na = (char **)realloc(argv, (size_t)cap * sizeof(char *));
            if (!na) {
                free(s);
                for (int i = 0; i < argc; i++) free(argv[i]);
                free(argv);
                return -1;
            }
            argv = na;
        }
        argv[argc++] = s;
        pipe_skip_ws(p, end);
        if (*p >= end) {
            for (int i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            return -1;
        }
        if (**p == ',') { (*p)++; continue; }
        if (**p == ']') { (*p)++; break; }
        for (int i = 0; i < argc; i++) free(argv[i]);
        free(argv);
        return -1;
    }
    *out_argv = argv;
    *out_argc = argc;
    return 0;
}

static int pipe_parse_line(const char *line, size_t line_len, char ***out_argv, int *out_argc, char **out_stdin, size_t *out_stdin_len) {
    *out_argv = NULL;
    *out_argc = 0;
    *out_stdin = NULL;
    *out_stdin_len = 0;
    const char *p = line, *end = line + line_len;
    pipe_skip_ws(&p, end);
    if (p >= end) return 1; // blank line
    if (*p == '[') {
        if (pipe_parse_str_array(&p, end, out_argv, out_argc) != 0) return -1;
        pipe_skip_ws(&p, end);
        if (p != end || *out_argc <= 0) {
            for (int i = 0; i < *out_argc; i++) free((*out_argv)[i]);
            free(*out_argv);
            *out_argv = NULL; *out_argc = 0;
            return -1;
        }
        return 0;
    }
    if (*p == '{') {
        p++;
        pipe_skip_ws(&p, end);
        if (p < end && *p == '}') return -1;
        int saw_stdin = 0;
        for (;;) {
            size_t klen = 0;
            char *k = pipe_parse_json_str(&p, end, &klen);
            if (!k) goto obj_err;
            pipe_skip_ws(&p, end);
            if (p >= end || *p != ':') { free(k); goto obj_err; }
            p++;
            if (strcmp(k, "args") == 0) {
                free(k);
                if (*out_argv != NULL) goto obj_err;
                if (pipe_parse_str_array(&p, end, out_argv, out_argc) != 0) goto obj_err;
            } else if (strcmp(k, "stdin") == 0) {
                free(k);
                if (saw_stdin) goto obj_err;
                saw_stdin = 1;
                *out_stdin = pipe_parse_json_str(&p, end, out_stdin_len);
                if (!*out_stdin) goto obj_err;
            } else {
                free(k);
                goto obj_err;
            }
            pipe_skip_ws(&p, end);
            if (p >= end) goto obj_err;
            if (*p == ',') { p++; continue; }
            if (*p == '}') { p++; break; }
            goto obj_err;
        }
        pipe_skip_ws(&p, end);
        if (p != end || *out_argv == NULL || *out_argc <= 0) goto obj_err;
        return 0;
    obj_err:
        if (*out_argv) {
            for (int i = 0; i < *out_argc; i++) free((*out_argv)[i]);
            free(*out_argv);
            *out_argv = NULL; *out_argc = 0;
        }
        free(*out_stdin); *out_stdin = NULL; *out_stdin_len = 0;
        return -1;
    }
    return -1;
}

static char *format_offline_status_json(const char *sock_path, int pretty, size_t *out_len) {
    char *j = NULL;
    size_t jlen = 0, jcap = 0;
    const char *pfx = pretty
        ? "{\n  \"ok\" : true,\n  \"running\" : false,\n  \"socket\" : "
        : "{\"ok\":true,\"running\":false,\"socket\":";
    const char *sfx = pretty ? "\n}\n" : "}\n";
    if (pipe_append_bytes(&j, &jlen, &jcap, pfx, strlen(pfx)) == 0 &&
        pipe_append_json_escaped(&j, &jlen, &jcap, sock_path, strlen(sock_path)) == 0 &&
        pipe_append_bytes(&j, &jlen, &jcap, sfx, strlen(sfx)) == 0) {
        *out_len = jlen;
        return j;
    }
    free(j);
    *out_len = 0;
    return NULL;
}

typedef struct {
    char buf[16384];
    size_t n;
    int err;
} PipeOut;

static void pipe_out_flush(PipeOut *po) {
    if (po->err || po->n == 0) return;
    if (write_all(STDOUT_FILENO, po->buf, po->n) != 0) po->err = 1;
    po->n = 0;
}

static void pipe_out_bytes(PipeOut *po, const char *s, size_t n) {
    if (po->err || n == 0) return;
    while (n > 0) {
        size_t avail = sizeof(po->buf) - po->n;
        if (avail == 0) {
            pipe_out_flush(po);
            if (po->err) return;
            avail = sizeof(po->buf);
        }
        size_t take = n < avail ? n : avail;
        memcpy(po->buf + po->n, s, take);
        po->n += take;
        s += take;
        n -= take;
    }
}

static void pipe_out_json_escaped(PipeOut *po, const char *s, size_t n) {
    pipe_out_bytes(po, "\"", 1);
    for (size_t i = 0; i < n && !po->err;) {
        size_t run = i;
        while (run < n && (unsigned char)s[run] >= 0x20 && s[run] != '"' && s[run] != '\\') run++;
        if (run > i) {
            pipe_out_bytes(po, s + i, run - i);
            i = run;
            continue;
        }
        unsigned char c = (unsigned char)s[i++];
        char esc[8];
        size_t elen = 0;
        switch (c) {
            case '"': esc[0] = '\\'; esc[1] = '"'; elen = 2; break;
            case '\\': esc[0] = '\\'; esc[1] = '\\'; elen = 2; break;
            case '\n': esc[0] = '\\'; esc[1] = 'n'; elen = 2; break;
            case '\r': esc[0] = '\\'; esc[1] = 'r'; elen = 2; break;
            case '\t': esc[0] = '\\'; esc[1] = 't'; elen = 2; break;
            case '\b': esc[0] = '\\'; esc[1] = 'b'; elen = 2; break;
            case '\f': esc[0] = '\\'; esc[1] = 'f'; elen = 2; break;
            default: elen = (size_t)snprintf(esc, sizeof(esc), "\\u%04x", (unsigned)c); break;
        }
        pipe_out_bytes(po, esc, elen);
    }
    pipe_out_bytes(po, "\"", 1);
}

static void pipe_write_reply(int32_t exit_code, const char *sout, size_t sout_len, const char *serr, size_t serr_len) {
    PipeOut po;
    po.n = 0;
    po.err = 0;
    char head[64];
    int hn = snprintf(head, sizeof(head), "{\"exit\":%d,\"stdout\":", (int)exit_code);
    if (hn <= 0) return;
    pipe_out_bytes(&po, head, (size_t)hn);
    pipe_out_json_escaped(&po, sout ? sout : "", sout_len);
    pipe_out_bytes(&po, ",\"stderr\":", 10);
    pipe_out_json_escaped(&po, serr ? serr : "", serr_len);
    pipe_out_bytes(&po, "}\n", 2);
    pipe_out_flush(&po);
}

static void pipe_reply_oneshot_help(const char *daemon_path) {
    int pfd[2];
    if (pipe(pfd) != 0) {
        const char *msg = "{\"ok\":false,\"error\":\"pipe failed\"}\n";
        pipe_write_reply(1, "", 0, msg, strlen(msg));
        return;
    }
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&fa, pfd[0]);
    posix_spawn_file_actions_addclose(&fa, pfd[1]);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    char *argv[] = {(char *)daemon_path, (char *)"--oneshot", (char *)"--help", NULL};
    pid_t pid = 0;
    int rc = posix_spawn(&pid, daemon_path, &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    close(pfd[1]);
    if (rc != 0) {
        close(pfd[0]);
        const char *msg = "{\"ok\":false,\"error\":\"Failed to spawn help\"}\n";
        pipe_write_reply(1, "", 0, msg, strlen(msg));
        return;
    }
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap);
    if (buf) {
        for (;;) {
            if (len + 1024 > cap) {
                size_t ncap = cap * 2;
                char *nb = (char *)realloc(buf, ncap);
                if (!nb) break;
                buf = nb; cap = ncap;
            }
            ssize_t n = read(pfd[0], buf + len, cap - len);
            if (n > 0) len += (size_t)n;
            else if (n == 0) break;
            else if (errno == EINTR) continue;
            else break;
        }
    }
    close(pfd[0]);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    int32_t exit_code = WIFEXITED(status) ? (int32_t)WEXITSTATUS(status) : 1;
    pipe_write_reply(exit_code, buf ? buf : "", buf ? len : 0, "", 0);
    free(buf);
}

static int run_pipe_mode(const char *runtime_dir, const char *sock_path, const char *daemon_path, const char *version, const char *cwd) {
    int sock_fd = -1;
    int last_sock_timeout = -1;
    char cur_version[PATH_MAX + 128];
    snprintf(cur_version, sizeof(cur_version), "%s", version ? version : "");
    char *line = NULL;
    size_t line_cap = 0;
    ssize_t nread;
    while ((nread = getline(&line, &line_cap, stdin)) >= 0) {
        size_t llen = (size_t)nread;
        while (llen > 0 && (line[llen - 1] == '\n' || line[llen - 1] == '\r')) llen--;
        char **pargv = NULL;
        int pargc = 0;
        char *pstdin = NULL;
        size_t pstdin_len = 0;
        int prc = pipe_parse_line(line, llen, &pargv, &pargc, &pstdin, &pstdin_len);
        if (prc == 1) continue; // ignore blank lines
        if (prc != 0 || pargc <= 0) {
            const char *msg = "{\"ok\":false,\"error\":\"Invalid pipe NDJSON command (expected JSON string array or {args,stdin})\"}\n";
            pipe_write_reply(1, "", 0, msg, strlen(msg));
            continue;
        }
        int pipe_wants_help = (strcmp(pargv[0], "help") == 0);
        for (int i = 0; i < pargc; i++) {
            if (strcmp(pargv[i], "--") == 0) break;
            if (strcmp(pargv[i], "-h") == 0 || strcmp(pargv[i], "--help") == 0) { pipe_wants_help = 1; break; }
        }
        if (pipe_wants_help) {
            pipe_reply_oneshot_help(daemon_path);
            for (int i = 0; i < pargc; i++) free(pargv[i]);
            free(pargv); free(pstdin);
            continue;
        }
        if (strcmp(pargv[0], "daemon") == 0 && pargc > 2) {
            const char *msg = "{\"ok\":false,\"error\":\"Unknown flag or extra argument for daemon\"}\n";
            pipe_write_reply(1, "", 0, msg, strlen(msg));
            for (int i = 0; i < pargc; i++) free(pargv[i]);
            free(pargv); free(pstdin);
            continue;
        }
        // Handle `daemon restart` directly in client, matching one-shot main().
        if (pargc == 2 && strcmp(pargv[0], "daemon") == 0 && strcmp(pargv[1], "restart") == 0) {
            if (sock_fd >= 0) { close(sock_fd); sock_fd = -1; last_sock_timeout = -1; }
            char *stop_args[] = {(char *)"daemon", (char *)"stop"};
            size_t sflen = 0;
            uint8_t *sframe = build_frame("", cwd, "", 0, 2, stop_args, &sflen);
            if (sframe) {
                uint32_t s1, s2, s3; int32_t se; char *so = NULL, *ser = NULL;
                (void)send_request(sock_path, daemon_path, sframe, sflen, 0, 5, &s1, &se, &so, &s2, &ser, &s3);
                free(sframe); free(so); free(ser);
            }
            if (wait_daemon_down(runtime_dir, sock_path) != 0) {
                const char *msg = "{\"ok\":false,\"error\":\"Timed out waiting for previous daemon to drain and release lock\"}\n";
                pipe_write_reply(2, "", 0, msg, strlen(msg));
            } else {
                char *st_args[] = {(char *)"daemon", (char *)"status"};
                size_t stlen = 0;
                uint8_t *stframe = build_frame("", cwd, "", 0, 2, st_args, &stlen);
                uint32_t r1 = 0, ro = 0, re_len = 0; int32_t rex = 1; char *rout = NULL, *rerr = NULL;
                if (stframe && send_request(sock_path, daemon_path, stframe, stlen, 1, 10, &r1, &rex, &rout, &ro, &rerr, &re_len) == SEND_OK) {
                    pipe_write_reply(rex, rout, ro, rerr, re_len);
                } else {
                    const char *msg = "{\"ok\":false,\"error\":\"Failed to restart daemon\"}\n";
                    pipe_write_reply(1, "", 0, msg, strlen(msg));
                }
                free(rout); free(rerr); free(stframe);
            }
            for (int i = 0; i < pargc; i++) free(pargv[i]);
            free(pargv); free(pstdin);
            continue;
        }
        int auto_start = !is_daemon_status_or_stop(pargc, pargv);
        int timeout_sec = command_timeout_sec(pargc, pargv);
        char pipe_state_dir[PATH_MAX] = "";
        char **send_argv = pargv;
        int send_argc = pargc;
        char **aug_argv = NULL;
        if (strcmp(CTL_NAME, "mac-ax-ctl") == 0 && pargc >= 1 &&
            (strcmp(pargv[0], "batch") == 0 || strcmp(pargv[0], "inspect-resume") == 0 || strcmp(pargv[0], "resume") == 0) &&
            !(pargc >= 2 && strcmp(pargv[1], "--state-dir") == 0)) {
            const char *st_env = getenv("MAC_USE_STATE_DIR");
            const char *home = getenv("HOME");
            if (st_env && *st_env) {
                if (st_env[0] == '/') snprintf(pipe_state_dir, sizeof(pipe_state_dir), "%s", st_env);
                else snprintf(pipe_state_dir, sizeof(pipe_state_dir), "%s/%s", cwd, st_env);
            } else if (home && *home) {
                snprintf(pipe_state_dir, sizeof(pipe_state_dir), "%s/.cache/mac-use", home);
            }
            if (pipe_state_dir[0]) {
                aug_argv = (char **)malloc((size_t)(pargc + 3) * sizeof(char *));
                if (aug_argv) {
                    aug_argv[0] = pargv[0];
                    aug_argv[1] = (char *)"--state-dir";
                    aug_argv[2] = pipe_state_dir;
                    for (int k = 1; k < pargc; k++) aug_argv[k + 2] = pargv[k];
                    aug_argv[pargc + 2] = NULL;
                    send_argv = aug_argv;
                    send_argc = pargc + 2;
                }
            }
        }
        size_t flen = 0;
        uint8_t *frame = build_frame(cur_version, cwd, pstdin, pstdin_len, send_argc, send_argv, &flen);
        if (!frame) {
            const char *msg = "{\"ok\":false,\"error\":\"Request exceeds 32 MiB binary frame limit\"}\n";
            pipe_write_reply(1, "", 0, msg, strlen(msg));
            free(aug_argv);
            for (int i = 0; i < pargc; i++) free(pargv[i]);
            free(pargv); free(pstdin);
            continue;
        }

        uint32_t status = 0, out_len = 0, err_len = 0;
        int32_t exit_code = 0;
        char *out_buf = NULL, *err_buf = NULL;
        int sr = SEND_ERR_CONNECT;

        for (int attempt = 0; attempt < 2; attempt++) {
            if (sock_fd >= 0 && is_socket_dead_before_send(sock_fd)) {
                close(sock_fd);
                sock_fd = -1;
                last_sock_timeout = -1;
            }
            if (sock_fd < 0) {
                sock_fd = connect_or_start_daemon(sock_path, daemon_path, auto_start, timeout_sec);
                if (sock_fd < 0) { sr = SEND_ERR_CONNECT; break; }
                last_sock_timeout = timeout_sec > 0 ? timeout_sec : 60;
            }
            int eff_timeout = timeout_sec > 0 ? timeout_sec : 60;
            if (eff_timeout != last_sock_timeout) {
                struct timeval tv = { .tv_sec = eff_timeout, .tv_usec = 0 };
                (void)setsockopt(sock_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                (void)setsockopt(sock_fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
                last_sock_timeout = eff_timeout;
            }

            sr = send_on_fd(sock_fd, frame, flen, &status, &exit_code, &out_buf, &out_len, &err_buf, &err_len);
            if (sr == SEND_OK && status == REPLY_STALE && attempt == 0) {
                free(out_buf); free(err_buf); out_buf = err_buf = NULL; out_len = err_len = 0;
                close(sock_fd); sock_fd = -1; last_sock_timeout = -1;
                char *stop_args[] = {(char *)"daemon", (char *)"stop"};
                size_t sflen = 0;
                uint8_t *sframe = build_frame("", cwd, "", 0, 2, stop_args, &sflen);
                if (sframe) {
                    uint32_t s1, s2, s3; int32_t se; char *so = NULL, *ser = NULL;
                    (void)send_request(sock_path, daemon_path, sframe, sflen, 0, 5, &s1, &se, &so, &s2, &ser, &s3);
                    free(sframe); free(so); free(ser);
                }
                if (wait_daemon_down(runtime_dir, sock_path) != 0) { sr = SEND_ERR_CONNECT; break; }
                // C28: recompute version stamp and rebuild frame in case binary/runtime was reinstalled mid-pipe.
                compute_version_stamp(daemon_path, cur_version, sizeof(cur_version));
                uint8_t *new_frame = build_frame(cur_version, cwd, pstdin, pstdin_len, send_argc, send_argv, &flen);
                if (!new_frame) { sr = SEND_ERR_CONNECT; break; }
                free(frame);
                frame = new_frame;
                continue;
            }
            if (sr != SEND_OK) {
                close(sock_fd); sock_fd = -1; last_sock_timeout = -1;
                if (attempt == 0 && is_readonly_cmd(pargc, pargv)) {
                    usleep(5000);
                    continue;
                }
            }
            break;
        }

        if (sr == SEND_OK && status == REPLY_OK) {
            pipe_write_reply(exit_code, out_buf, out_len, err_buf, err_len);
            if (pargc >= 2 && strcmp(pargv[0], "daemon") == 0 &&
                (strcmp(pargv[1], "stop") == 0 || strcmp(pargv[1], "restart") == 0)) {
                close(sock_fd); sock_fd = -1; last_sock_timeout = -1;
                reap_spawned_daemons();
            }
        } else if (sr == SEND_ERR_CONNECT && !auto_start) {
            if (pargc >= 2 && strcmp(pargv[1], "stop") == 0) {
                const char *stopped = "{\"ok\":true,\"stopped\":false}\n";
                pipe_write_reply(0, stopped, strlen(stopped), "", 0);
            } else {
                size_t jlen = 0;
                char *j = format_offline_status_json(sock_path, 0, &jlen);
                if (j) {
                    pipe_write_reply(0, j, jlen, "", 0);
                    free(j);
                } else {
                    const char *fb = "{\"ok\":true,\"running\":false}\n";
                    pipe_write_reply(0, fb, strlen(fb), "", 0);
                }
            }
        } else {
            const char *msg = (sr == SEND_ERR_IO && !is_readonly_cmd(pargc, pargv))
                ? "{\"ok\":false,\"error\":\"Daemon connection lost after request was sent; refusing to replay non-idempotent command\"}\n"
                : "{\"ok\":false,\"error\":\"Daemon request failed in pipe mode\"}\n";
            pipe_write_reply(2, "", 0, msg, strlen(msg));
        }

        free(out_buf); free(err_buf); free(frame); free(aug_argv);
        for (int i = 0; i < pargc; i++) free(pargv[i]);
        free(pargv); free(pstdin);
        reap_spawned_daemons();
    }
    free(line);
    if (sock_fd >= 0) close(sock_fd);
    reap_spawned_daemons();
    return 0;
}

static void exec_oneshot(const char *daemon_path, int argc, char **argv, const char *stdin_buf, size_t stdin_len) __attribute__((noreturn));
static void exec_oneshot(const char *daemon_path, int argc, char **argv, const char *stdin_buf, size_t stdin_len) {
    if (stdin_buf != NULL) {
        // L4: Restore already-consumed stdin via an unlinked private temp file; never silently drop stdin!
        char tmpl[] = "/tmp/sctl-stdin-XXXXXX";
        int tfd = mkstemp(tmpl);
        if (tfd < 0) {
            fail_json("Failed to create temp file to preserve stdin for oneshot fallback", 1);
        }
        (void)unlink(tmpl);
        if ((stdin_len > 0 && write_all(tfd, stdin_buf, stdin_len) != 0) ||
            lseek(tfd, 0, SEEK_SET) != 0 ||
            dup2(tfd, STDIN_FILENO) < 0) {
            close(tfd);
            fail_json("Failed to restore stdin for oneshot fallback", 1);
        }
        close(tfd);
    }
    char **nargv = (char **)malloc((size_t)(argc + 3) * sizeof(char *));
    if (!nargv) fail_json("Out of memory", 1);
    nargv[0] = (char *)daemon_path;
    nargv[1] = (char *)"--oneshot";
    for (int i = 0; i < argc; i++) nargv[i + 2] = argv[i];
    nargv[argc + 2] = NULL;
    execv(daemon_path, nargv);
    free(nargv);
    fail_json("Failed to exec daemon oneshot", 1);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    char daemon_path[PATH_MAX];
    if (resolve_daemon_path(daemon_path, sizeof(daemon_path)) != 0) {
        fail_json("Cannot locate " DAEMON_NAME " binary", 1);
    }

    int use_daemon = 1;
    const char *env_nd = getenv(NO_DAEMON_ENV);
    if (env_nd && strcmp(env_nd, "1") == 0) use_daemon = 0;

    char **clean_argv = (char **)malloc((size_t)(argc + 3) * sizeof(char *));
    if (!clean_argv) fail_json("Out of memory", 1);
    int clean_argc = 0;
    int wants_help = (argc < 2);
    int stop_flags = 0;
    for (int i = 1; i < argc; i++) {
        if (!stop_flags && strcmp(argv[i], "--") == 0) {
            stop_flags = 1;
        } else if (!stop_flags && (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0)) {
            wants_help = 1;
        }
        if (strcmp(argv[i], "--no-daemon") == 0 && !stop_flags) {
            use_daemon = 0;
        } else {
            clean_argv[clean_argc++] = argv[i];
        }
    }
    clean_argv[clean_argc] = NULL;
    if (clean_argc >= 1 && strcmp(clean_argv[0], "help") == 0) wants_help = 1;

    if (wants_help) {
        char *help_argv[] = {(char *)"--help", NULL};
        exec_oneshot(daemon_path, 1, help_argv, NULL, 0);
    }

    if (!use_daemon) {
        exec_oneshot(daemon_path, clean_argc, clean_argv, NULL, 0);
    }

    // G13/C17: Forward the client's effective absolute state dir (MAC_USE_STATE_DIR or $HOME/.cache/mac-use)
    // to warm mac-ax-ctld for checkpoint commands so clients never inherit the daemon's env or cwd.
    char eff_state_dir[PATH_MAX] = "";
    if (strcmp(CTL_NAME, "mac-ax-ctl") == 0 && clean_argc >= 1 &&
        (strcmp(clean_argv[0], "batch") == 0 || strcmp(clean_argv[0], "inspect-resume") == 0 || strcmp(clean_argv[0], "resume") == 0) &&
        !(clean_argc >= 2 && strcmp(clean_argv[1], "--state-dir") == 0)) {
        const char *st_env = getenv("MAC_USE_STATE_DIR");
        const char *home = getenv("HOME");
        if (st_env && *st_env) {
            if (st_env[0] == '/') {
                snprintf(eff_state_dir, sizeof(eff_state_dir), "%s", st_env);
            } else {
                char cwdbuf[PATH_MAX];
                if (getcwd(cwdbuf, sizeof(cwdbuf))) snprintf(eff_state_dir, sizeof(eff_state_dir), "%s/%s", cwdbuf, st_env);
                else snprintf(eff_state_dir, sizeof(eff_state_dir), "%s", st_env);
            }
        } else if (home && *home) {
            snprintf(eff_state_dir, sizeof(eff_state_dir), "%s/.cache/mac-use", home);
        }
        if (eff_state_dir[0]) {
            for (int k = clean_argc; k >= 1; k--) clean_argv[k + 2] = clean_argv[k];
            clean_argv[1] = (char *)"--state-dir";
            clean_argv[2] = eff_state_dir;
            clean_argc += 2;
            clean_argv[clean_argc] = NULL;
        }
    }

    char runtime_dir[PATH_MAX], sock_path[PATH_MAX];
    const char *env_dir = getenv(SOCK_DIR_ENV);
    if (env_dir && *env_dir) {
        snprintf(runtime_dir, sizeof(runtime_dir), "%s", env_dir);
    } else {
        uid_t uid = getuid();
        snprintf(runtime_dir, sizeof(runtime_dir), "/tmp/%s-%u", CTL_NAME, (unsigned)uid);
    }
    int sn = snprintf(sock_path, sizeof(sock_path), "%s/bridge.sock", runtime_dir);
    if (sn <= 0 || (size_t)sn >= sizeof(((struct sockaddr_un *)0)->sun_path) || ensure_runtime_dir(runtime_dir) != 0) {
        exec_oneshot(daemon_path, clean_argc, clean_argv, NULL, 0);
    }

    if (clean_argc >= 1 && strcmp(clean_argv[0], "daemon") == 0 && clean_argc > 2) {
        free(clean_argv);
        fail_json("Unknown flag or extra argument for daemon", 1);
    }

    // Handle daemon restart directly in client: stop old daemon, wait for exit, spawn fresh one
    if (clean_argc == 2 && strcmp(clean_argv[0], "daemon") == 0 && strcmp(clean_argv[1], "restart") == 0) {
        char cwd_r[PATH_MAX];
        if (!getcwd(cwd_r, sizeof(cwd_r))) strcpy(cwd_r, "/");
        char *stop_args[] = {(char *)"daemon", (char *)"stop"};
        size_t sflen = 0;
        uint8_t *sframe = build_frame("", cwd_r, "", 0, 2, stop_args, &sflen);
        if (sframe) {
            uint32_t s1, s2, s3; int32_t se; char *so = NULL, *ser = NULL;
            (void)send_request(sock_path, daemon_path, sframe, sflen, 0, 5, &s1, &se, &so, &s2, &ser, &s3);
            free(sframe); free(so); free(ser);
        }
        if (wait_daemon_down(runtime_dir, sock_path) != 0) {
            free(clean_argv);
            fail_json("Timed out waiting for previous daemon to drain and release lock", 2);
        }
        char *st_args[] = {(char *)"daemon", (char *)"status"};
        size_t stlen = 0;
        uint8_t *stframe = build_frame("", cwd_r, "", 0, 2, st_args, &stlen);
        uint32_t r1 = 0, ro = 0, re_len = 0; int32_t rex = 1; char *rout = NULL, *rerr = NULL;
        int rc = 1;
        if (stframe && send_request(sock_path, daemon_path, stframe, stlen, 1, 10, &r1, &rex, &rout, &ro, &rerr, &re_len) == SEND_OK) {
            if (re_len > 0) (void)write_all(STDERR_FILENO, rerr, re_len);
            if (ro > 0) (void)write_all(STDOUT_FILENO, rout, ro);
            rc = (int)rex;
        } else {
            const char *msg = "{\"ok\":false,\"error\":\"Failed to restart daemon\"}\n";
            (void)write_all(STDERR_FILENO, msg, strlen(msg));
        }
        free(rout); free(rerr); free(stframe); free(clean_argv);
        return rc;
    }

    int auto_start = !is_daemon_status_or_stop(clean_argc, clean_argv);
    int timeout_sec = command_timeout_sec(clean_argc, clean_argv);

    char version[PATH_MAX + 128];
    compute_version_stamp(daemon_path, version, sizeof(version));

    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof(cwd))) strcpy(cwd, "/");

    if (clean_argc == 1 && strcmp(clean_argv[0], "pipe") == 0) {
        int rc = run_pipe_mode(runtime_dir, sock_path, daemon_path, version, cwd);
        free(clean_argv);
        return rc;
    }

    size_t stdin_len = 0;
    char *stdin_buf = NULL;
    if (needs_stdin(clean_argc, clean_argv)) {
        int s_err = 0;
        stdin_buf = read_all_stdin(&stdin_len, &s_err);
        if (s_err != 0) {
            free(clean_argv);
            fail_json(s_err == 2 ? "Stdin exceeds 32 MiB payload limit" : "Failed reading stdin", 1);
        }
    }

    size_t frame_len = 0;
    uint8_t *frame = build_frame(version, cwd, stdin_buf, stdin_len, clean_argc, clean_argv, &frame_len);
    if (!frame) {
        free(stdin_buf); free(clean_argv);
        fail_json("Request exceeds 32 MiB binary frame limit", 1);
    }

    uint32_t status = 0, out_len = 0, err_len = 0;
    int32_t exit_code = 0;
    char *out_buf = NULL, *err_buf = NULL;

    int sr = send_request(sock_path, daemon_path, frame, frame_len, auto_start, timeout_sec,
                          &status, &exit_code, &out_buf, &out_len, &err_buf, &err_len);

    // Handle daemon status/stop when not running
    if (sr == SEND_ERR_CONNECT && !auto_start) {
        if (clean_argc >= 2 && strcmp(clean_argv[1], "stop") == 0) {
            const char *stopped = "{\n  \"ok\" : true,\n  \"stopped\" : false\n}\n";
            (void)write_all(STDOUT_FILENO, stopped, strlen(stopped));
        } else {
            size_t jlen = 0;
            char *j = format_offline_status_json(sock_path, 1, &jlen);
            if (j) {
                (void)write_all(STDOUT_FILENO, j, jlen);
                free(j);
            } else {
                const char *fb = "{\n  \"ok\" : true,\n  \"running\" : false\n}\n";
                (void)write_all(STDOUT_FILENO, fb, strlen(fb));
            }
        }
        free(frame); free(stdin_buf); free(clean_argv);
        return 0;
    }

    // Transparently restart stale daemon (daemon replied REPLY_STALE before executing anything!)
    if (sr == SEND_OK && status == REPLY_STALE) {
        free(out_buf); free(err_buf);
        out_buf = err_buf = NULL;
        out_len = err_len = 0;
        char *stop_args[] = {(char *)"daemon", (char *)"stop"};
        size_t sflen = 0;
        uint8_t *sframe = build_frame("", cwd, "", 0, 2, stop_args, &sflen);
        if (sframe) {
            uint32_t s1, s2, s3; int32_t se; char *so = NULL, *ser = NULL;
            (void)send_request(sock_path, daemon_path, sframe, sflen, 0, 5, &s1, &se, &so, &s2, &ser, &s3);
            free(sframe); free(so); free(ser);
        }
        if (wait_daemon_down(runtime_dir, sock_path) != 0) {
            free(frame); free(stdin_buf); free(clean_argv);
            fail_json("Timed out waiting for stale daemon to exit before restart", 2);
        }
        sr = send_request(sock_path, daemon_path, frame, frame_len, 1, timeout_sec,
                          &status, &exit_code, &out_buf, &out_len, &err_buf, &err_len);
        if (sr == SEND_OK && status == REPLY_STALE) {
            free(out_buf); free(err_buf); free(frame); free(stdin_buf); free(clean_argv);
            fail_json("Daemon version mismatch persisted after restart", 2);
        }
    } else if (sr != SEND_OK && is_readonly_cmd(clean_argc, clean_argv)) {
        // Safe to auto-recover readonly commands if daemon was SIGKILLed mid-flight
        usleep(5000);
        sr = send_request(sock_path, daemon_path, frame, frame_len, 1, timeout_sec,
                          &status, &exit_code, &out_buf, &out_len, &err_buf, &err_len);
    }

    if (sr != SEND_OK) {
        // H1: NEVER re-execute mutating commands after bytes were already sent to daemon!
        if (sr == SEND_ERR_IO && !is_readonly_cmd(clean_argc, clean_argv)) {
            free(out_buf); free(err_buf); free(frame); free(stdin_buf); free(clean_argv);
            fail_json("Daemon connection lost after request was sent; refusing to replay non-idempotent command", 2);
        }
        free(frame);
        exec_oneshot(daemon_path, clean_argc, clean_argv, stdin_buf, stdin_len);
    }

    if (status != REPLY_OK) {
        free(out_buf); free(err_buf); free(frame); free(stdin_buf); free(clean_argv);
        fail_json("Unexpected daemon reply status", 2);
    }

    if (err_len > 0) (void)write_all(STDERR_FILENO, err_buf, err_len);
    if (out_len > 0) (void)write_all(STDOUT_FILENO, out_buf, out_len);
    free(out_buf); free(err_buf); free(frame); free(stdin_buf); free(clean_argv);
    return (int)exit_code;
}
