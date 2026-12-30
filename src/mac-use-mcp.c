// mac-use-mcp: zero-dependency native macOS stdio MCP server for mac-use.
// Exposes 6 compact tools (~738 tokens total tools/list) dispatching directly via
// fork+execv (never /bin/sh) to sibling mac-use binaries (chrome-ctl, safari-ctl,
// mac-ax-ctl, mac-apps-ctl, clip-ctl, mac-files-ctl, mac-notify).
//
// Supports newline-delimited JSON-RPC 2.0 (MCP stdio transport).

#define _DARWIN_C_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "0.1.15"
#endif

#define MAX_MCP_MSG_BYTES (4 * 1024 * 1024)
#define MAX_OUT_BYTES     (2 * 1024 * 1024)
#define MAX_ARGS_COUNT    128
#define MAX_JSON_DEPTH    64
#define DEFAULT_TIMEOUT   125.0
#define MAX_TIMEOUT       180.0

// ------------------------------------------------------------------ monotonic time

static double nowSec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

// ------------------------------------------------------------------ growable buffer

typedef struct {
    char *p;
    size_t n;
    size_t cap;
} Buf;

static bool bufReserve(Buf *b, size_t extra) {
    if (extra > SIZE_MAX - b->n - 1) return false;
    size_t need = b->n + extra + 1;
    if (need <= b->cap) return true;
    size_t nc = b->cap ? b->cap * 2 : 256;
    while (nc < need) {
        if (nc > SIZE_MAX / 2) { nc = need; break; }
        nc *= 2;
    }
    char *np = (char *)realloc(b->p, nc);
    if (!np) return false;
    b->p = np;
    b->cap = nc;
    return true;
}

static bool bufAdd(Buf *b, const char *s, size_t len) {
    if (!bufReserve(b, len)) return false;
    if (len) memcpy(b->p + b->n, s, len);
    b->n += len;
    b->p[b->n] = '\0';
    return true;
}

static bool bufStr(Buf *b, const char *s) {
    return bufAdd(b, s, strlen(s));
}

static bool bufChar(Buf *b, char c) {
    return bufAdd(b, &c, 1);
}

static void bufFree(Buf *b) {
    free(b->p);
    b->p = NULL;
    b->n = 0;
    b->cap = 0;
}

static bool bufJsonStr(Buf *b, const char *s, size_t len) {
    if (!bufChar(b, '"')) return false;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == '"') { if (!bufStr(b, "\\\"")) return false; }
        else if (c == '\\') { if (!bufStr(b, "\\\\")) return false; }
        else if (c == '\b') { if (!bufStr(b, "\\b")) return false; }
        else if (c == '\f') { if (!bufStr(b, "\\f")) return false; }
        else if (c == '\n') { if (!bufStr(b, "\\n")) return false; }
        else if (c == '\r') { if (!bufStr(b, "\\r")) return false; }
        else if (c == '\t') { if (!bufStr(b, "\\t")) return false; }
        else if (c < 0x20) {
            char esc[8];
            snprintf(esc, sizeof(esc), "\\u%04x", (unsigned)c);
            if (!bufStr(b, esc)) return false;
        } else {
            if (!bufChar(b, (char)c)) return false;
        }
    }
    return bufChar(b, '"');
}

// ------------------------------------------------------------------ minimal strict JSON parser

typedef enum { J_NULL, J_BOOL, J_NUM, J_STR, J_ARR, J_OBJ } JType;

typedef struct J J;
struct J {
    JType type;
    bool bval;
    double num;
    char *s;
    size_t slen;
    char *key; // for object entries
    J *first;
    J *last;
    J *next;
    size_t len;
};

static void jFree(J *v) {
    if (!v) return;
    J *ch = v->first;
    while (ch) {
        J *nx = ch->next;
        jFree(ch);
        ch = nx;
    }
    free(v->s);
    free(v->key);
    free(v);
}

typedef struct {
    const char *s;
    size_t len;
    size_t pos;
    int depth;
} JParser;

static void jSkipWs(JParser *p) {
    while (p->pos < p->len) {
        char c = p->s[p->pos];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') p->pos++;
        else break;
    }
}

static int hexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool parseHex4(JParser *p, uint32_t *out) {
    if (p->pos + 4 > p->len) return false;
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        int h = hexVal(p->s[p->pos + (size_t)i]);
        if (h < 0) return false;
        v = (v << 4) | (uint32_t)h;
    }
    p->pos += 4;
    *out = v;
    return true;
}

static bool appendUtf8(Buf *b, uint32_t cp) {
    char tmp[4];
    if (cp <= 0x7F) {
        tmp[0] = (char)cp;
        return bufAdd(b, tmp, 1);
    }
    if (cp <= 0x7FF) {
        tmp[0] = (char)(0xC0 | (cp >> 6));
        tmp[1] = (char)(0x80 | (cp & 0x3F));
        return bufAdd(b, tmp, 2);
    }
    if (cp <= 0xFFFF) {
        tmp[0] = (char)(0xE0 | (cp >> 12));
        tmp[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        tmp[2] = (char)(0x80 | (cp & 0x3F));
        return bufAdd(b, tmp, 3);
    }
    if (cp <= 0x10FFFF) {
        tmp[0] = (char)(0xF0 | (cp >> 18));
        tmp[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        tmp[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        tmp[3] = (char)(0x80 | (cp & 0x3F));
        return bufAdd(b, tmp, 4);
    }
    return false;
}

static bool jParseRawString(JParser *p, char **outStr, size_t *outLen) {
    if (p->pos >= p->len || p->s[p->pos] != '"') return false;
    p->pos++;
    Buf b = {0};
    while (p->pos < p->len) {
        unsigned char c = (unsigned char)p->s[p->pos++];
        if (c == '"') {
            if (!b.p) {
                b.p = (char *)calloc(1, 1);
                if (!b.p) return false;
            }
            *outStr = b.p;
            *outLen = b.n;
            return true;
        }
        if (c < 0x20) { bufFree(&b); return false; }
        if (c == '\\') {
            if (p->pos >= p->len) { bufFree(&b); return false; }
            char e = p->s[p->pos++];
            switch (e) {
                case '"':  if (!bufChar(&b, '"')) { bufFree(&b); return false; } break;
                case '\\': if (!bufChar(&b, '\\')) { bufFree(&b); return false; } break;
                case '/':  if (!bufChar(&b, '/')) { bufFree(&b); return false; } break;
                case 'b':  if (!bufChar(&b, '\b')) { bufFree(&b); return false; } break;
                case 'f':  if (!bufChar(&b, '\f')) { bufFree(&b); return false; } break;
                case 'n':  if (!bufChar(&b, '\n')) { bufFree(&b); return false; } break;
                case 'r':  if (!bufChar(&b, '\r')) { bufFree(&b); return false; } break;
                case 't':  if (!bufChar(&b, '\t')) { bufFree(&b); return false; } break;
                case 'u': {
                    uint32_t cp = 0;
                    if (!parseHex4(p, &cp)) { bufFree(&b); return false; }
                    if (cp >= 0xD800 && cp <= 0xDBFF) {
                        if (p->pos + 2 <= p->len && p->s[p->pos] == '\\' && p->s[p->pos + 1] == 'u') {
                            size_t saved = p->pos;
                            p->pos += 2;
                            uint32_t lo = 0;
                            if (parseHex4(p, &lo) && lo >= 0xDC00 && lo <= 0xDFFF) {
                                cp = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
                            } else {
                                p->pos = saved;
                                cp = 0xFFFD;
                            }
                        } else {
                            cp = 0xFFFD;
                        }
                    } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
                        cp = 0xFFFD;
                    }
                    if (!appendUtf8(&b, cp)) { bufFree(&b); return false; }
                    break;
                }
                default:
                    bufFree(&b);
                    return false;
            }
        } else {
            if (!bufChar(&b, (char)c)) { bufFree(&b); return false; }
        }
    }
    bufFree(&b);
    return false;
}

static J *jParseVal(JParser *p);

static J *jParseVal(JParser *p) {
    jSkipWs(p);
    if (p->pos >= p->len || p->depth > MAX_JSON_DEPTH) return NULL;
    char c = p->s[p->pos];
    if (c == 'n') {
        if (p->pos + 4 <= p->len && memcmp(p->s + p->pos, "null", 4) == 0) {
            p->pos += 4;
            J *v = (J *)calloc(1, sizeof(J));
            if (v) v->type = J_NULL;
            return v;
        }
        return NULL;
    }
    if (c == 't') {
        if (p->pos + 4 <= p->len && memcmp(p->s + p->pos, "true", 4) == 0) {
            p->pos += 4;
            J *v = (J *)calloc(1, sizeof(J));
            if (v) { v->type = J_BOOL; v->bval = true; }
            return v;
        }
        return NULL;
    }
    if (c == 'f') {
        if (p->pos + 5 <= p->len && memcmp(p->s + p->pos, "false", 5) == 0) {
            p->pos += 5;
            J *v = (J *)calloc(1, sizeof(J));
            if (v) { v->type = J_BOOL; v->bval = false; }
            return v;
        }
        return NULL;
    }
    if (c == '"') {
        char *str = NULL;
        size_t slen = 0;
        if (!jParseRawString(p, &str, &slen)) return NULL;
        J *v = (J *)calloc(1, sizeof(J));
        if (!v) { free(str); return NULL; }
        v->type = J_STR;
        v->s = str;
        v->slen = slen;
        return v;
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
        size_t start = p->pos;
        if (p->s[p->pos] == '-') p->pos++;
        if (p->pos >= p->len || !isdigit((unsigned char)p->s[p->pos])) return NULL;
        if (p->s[p->pos] == '0') {
            p->pos++;
        } else {
            while (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) p->pos++;
        }
        if (p->pos < p->len && p->s[p->pos] == '.') {
            p->pos++;
            if (p->pos >= p->len || !isdigit((unsigned char)p->s[p->pos])) return NULL;
            while (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) p->pos++;
        }
        if (p->pos < p->len && (p->s[p->pos] == 'e' || p->s[p->pos] == 'E')) {
            p->pos++;
            if (p->pos < p->len && (p->s[p->pos] == '+' || p->s[p->pos] == '-')) p->pos++;
            if (p->pos >= p->len || !isdigit((unsigned char)p->s[p->pos])) return NULL;
            while (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) p->pos++;
        }
        size_t nlen = p->pos - start;
        char *raw = (char *)malloc(nlen + 1);
        if (!raw) return NULL;
        memcpy(raw, p->s + start, nlen);
        raw[nlen] = '\0';
        char *end = NULL;
        double d = strtod(raw, &end);
        if (!end || *end != '\0' || !isfinite(d)) { free(raw); return NULL; }
        J *v = (J *)calloc(1, sizeof(J));
        if (!v) { free(raw); return NULL; }
        v->type = J_NUM;
        v->num = d;
        v->s = raw;
        v->slen = nlen;
        return v;
    }
    if (c == '[') {
        p->pos++;
        p->depth++;
        J *arr = (J *)calloc(1, sizeof(J));
        if (!arr) return NULL;
        arr->type = J_ARR;
        jSkipWs(p);
        if (p->pos < p->len && p->s[p->pos] == ']') {
            p->pos++;
            p->depth--;
            return arr;
        }
        for (;;) {
            J *el = jParseVal(p);
            if (!el) { jFree(arr); p->depth--; return NULL; }
            if (arr->last) arr->last->next = el; else arr->first = el;
            arr->last = el;
            arr->len++;
            jSkipWs(p);
            if (p->pos < p->len && p->s[p->pos] == ',') { p->pos++; continue; }
            if (p->pos < p->len && p->s[p->pos] == ']') { p->pos++; p->depth--; return arr; }
            jFree(arr);
            p->depth--;
            return NULL;
        }
    }
    if (c == '{') {
        p->pos++;
        p->depth++;
        J *obj = (J *)calloc(1, sizeof(J));
        if (!obj) return NULL;
        obj->type = J_OBJ;
        jSkipWs(p);
        if (p->pos < p->len && p->s[p->pos] == '}') {
            p->pos++;
            p->depth--;
            return obj;
        }
        for (;;) {
            jSkipWs(p);
            char *k = NULL;
            size_t klen = 0;
            if (!jParseRawString(p, &k, &klen)) { jFree(obj); p->depth--; return NULL; }
            if (memchr(k, '\0', klen)) { free(k); jFree(obj); p->depth--; return NULL; }
            jSkipWs(p);
            if (p->pos >= p->len || p->s[p->pos] != ':') { free(k); jFree(obj); p->depth--; return NULL; }
            p->pos++;
            J *val = jParseVal(p);
            if (!val) { free(k); jFree(obj); p->depth--; return NULL; }
            val->key = k;
            if (obj->last) obj->last->next = val; else obj->first = val;
            obj->last = val;
            obj->len++;
            jSkipWs(p);
            if (p->pos < p->len && p->s[p->pos] == ',') { p->pos++; continue; }
            if (p->pos < p->len && p->s[p->pos] == '}') { p->pos++; p->depth--; return obj; }
            jFree(obj);
            p->depth--;
            return NULL;
        }
    }
    return NULL;
}

static J *jParse(const char *s, size_t len) {
    if (memchr(s, '\0', len)) return NULL;
    JParser p = { .s = s, .len = len, .pos = 0, .depth = 0 };
    J *v = jParseVal(&p);
    if (!v) return NULL;
    jSkipWs(&p);
    if (p.pos != p.len) { jFree(v); return NULL; }
    return v;
}

static const J *jGet(const J *obj, const char *key) {
    if (!obj || obj->type != J_OBJ) return NULL;
    const J *hit = NULL;
    for (const J *c = obj->first; c; c = c->next) {
        if (c->key && strcmp(c->key, key) == 0) hit = c;
    }
    return hit;
}

static bool jAppendId(Buf *b, const J *id) {
    if (!id || id->type == J_NULL) return bufStr(b, "null");
    if (id->type == J_STR) return bufJsonStr(b, id->s, id->slen);
    if (id->type == J_NUM && id->s) return bufAdd(b, id->s, id->slen);
    return bufStr(b, "null");
}

// ------------------------------------------------------------------ binary resolution & subprocess exec

static char gBinDir[PATH_MAX] = "";

static bool initBinDir(void) {
    const char *envDir = getenv("MAC_USE_BIN_DIR");
    if (envDir && envDir[0] != '\0') {
        char resolved[PATH_MAX];
        if (realpath(envDir, resolved)) {
            snprintf(gBinDir, sizeof(gBinDir), "%s", resolved);
            return true;
        }
        snprintf(gBinDir, sizeof(gBinDir), "%s", envDir);
        return true;
    }
    char exeBuf[PATH_MAX];
    uint32_t sz = (uint32_t)sizeof(exeBuf);
    if (_NSGetExecutablePath(exeBuf, &sz) == 0) {
        char resolved[PATH_MAX];
        if (realpath(exeBuf, resolved)) {
            char *d = dirname(resolved);
            snprintf(gBinDir, sizeof(gBinDir), "%s", d);
            return true;
        }
    }
    snprintf(gBinDir, sizeof(gBinDir), "/usr/local/bin");
    return true;
}

static bool resolveAllowedBinary(const char *name, char *outPath, size_t outSize) {
    static const char *const kAllowed[] = {
        "chrome-ctl", "safari-ctl", "mac-ax-ctl", "mac-apps-ctl", "clip-ctl", "mac-files-ctl", "mac-notify", NULL
    };
    bool ok = false;
    for (int i = 0; kAllowed[i]; i++) {
        if (strcmp(name, kAllowed[i]) == 0) { ok = true; break; }
    }
    if (!ok) return false;
    int n = snprintf(outPath, outSize, "%s/%s", gBinDir, name);
    if (n <= 0 || (size_t)n >= outSize) return false;
    if (access(outPath, X_OK) != 0) return false;
    return true;
}

static void setCloexec(int fd) {
    int f = fcntl(fd, F_GETFD);
    if (f >= 0) (void)fcntl(fd, F_SETFD, f | FD_CLOEXEC);
}

static void setNonblock(int fd) {
    int f = fcntl(fd, F_GETFL);
    if (f >= 0) (void)fcntl(fd, F_SETFL, f | O_NONBLOCK);
}

typedef struct {
    int exitCode;
    bool timedOut;
    bool truncated;
    Buf out;
    Buf err;
} ProcResult;

static bool runBinary(const char *binPath, char *const argv[], const char *stdinData, size_t stdinLen, double timeoutSec, ProcResult *res) {
    memset(res, 0, sizeof(*res));
    int inPipe[2] = {-1, -1}, outPipe[2] = {-1, -1}, errPipe[2] = {-1, -1};
    if (pipe(inPipe) != 0 || pipe(outPipe) != 0 || pipe(errPipe) != 0) {
        if (inPipe[0] >= 0) { close(inPipe[0]); close(inPipe[1]); }
        if (outPipe[0] >= 0) { close(outPipe[0]); close(outPipe[1]); }
        if (errPipe[0] >= 0) { close(errPipe[0]); close(errPipe[1]); }
        return false;
    }
    setCloexec(inPipe[0]); setCloexec(inPipe[1]);
    setCloexec(outPipe[0]); setCloexec(outPipe[1]);
    setCloexec(errPipe[0]); setCloexec(errPipe[1]);

    pid_t pid = fork();
    if (pid < 0) {
        close(inPipe[0]); close(inPipe[1]);
        close(outPipe[0]); close(outPipe[1]);
        close(errPipe[0]); close(errPipe[1]);
        return false;
    }
    if (pid == 0) {
        (void)setpgid(0, 0);
        (void)dup2(inPipe[0], STDIN_FILENO);
        (void)dup2(outPipe[1], STDOUT_FILENO);
        (void)dup2(errPipe[1], STDERR_FILENO);
        close(inPipe[0]); close(inPipe[1]);
        close(outPipe[0]); close(outPipe[1]);
        close(errPipe[0]); close(errPipe[1]);
        execv(binPath, argv);
        _exit(127);
    }

    (void)setpgid(pid, pid);
    close(inPipe[0]);
    close(outPipe[1]);
    close(errPipe[1]);

    if (!stdinData || stdinLen == 0) {
        close(inPipe[1]);
        inPipe[1] = -1;
    } else {
        setNonblock(inPipe[1]);
    }
    setNonblock(outPipe[0]);
    setNonblock(errPipe[0]);

    size_t inOff = 0;
    double dl = nowSec() + timeoutSec;

    while (inPipe[1] >= 0 || outPipe[0] >= 0 || errPipe[0] >= 0) {
        double rem = dl - nowSec();
        if (rem <= 0) {
            res->timedOut = true;
            break;
        }
        struct pollfd pfds[3];
        int idxIn = -1, idxOut = -1, idxErr = -1, nfds = 0;
        if (inPipe[1] >= 0) {
            idxIn = nfds++;
            pfds[idxIn].fd = inPipe[1];
            pfds[idxIn].events = POLLOUT;
            pfds[idxIn].revents = 0;
        }
        if (outPipe[0] >= 0) {
            idxOut = nfds++;
            pfds[idxOut].fd = outPipe[0];
            pfds[idxOut].events = POLLIN;
            pfds[idxOut].revents = 0;
        }
        if (errPipe[0] >= 0) {
            idxErr = nfds++;
            pfds[idxErr].fd = errPipe[0];
            pfds[idxErr].events = POLLIN;
            pfds[idxErr].revents = 0;
        }
        int ms = (int)(rem * 1000.0);
        if (ms < 1) ms = 1;
        if (ms > 200) ms = 200;
        int pr = poll(pfds, (nfds_t)nfds, ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (idxIn >= 0 && (pfds[idxIn].revents & (POLLOUT | POLLERR | POLLHUP))) {
            ssize_t w = write(inPipe[1], stdinData + inOff, stdinLen - inOff);
            if (w > 0) {
                inOff += (size_t)w;
                if (inOff >= stdinLen) { close(inPipe[1]); inPipe[1] = -1; }
            } else if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                close(inPipe[1]); inPipe[1] = -1;
            }
        }
        if (idxOut >= 0 && (pfds[idxOut].revents & (POLLIN | POLLHUP | POLLERR))) {
            char tmp[8192];
            ssize_t r = read(outPipe[0], tmp, sizeof(tmp));
            if (r > 0) {
                if (res->out.n < MAX_OUT_BYTES) {
                    size_t take = (size_t)r;
                    if (res->out.n + take > MAX_OUT_BYTES) {
                        take = MAX_OUT_BYTES - res->out.n;
                        res->truncated = true;
                    }
                    (void)bufAdd(&res->out, tmp, take);
                } else {
                    res->truncated = true;
                }
            } else if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                close(outPipe[0]); outPipe[0] = -1;
            }
        }
        if (idxErr >= 0 && (pfds[idxErr].revents & (POLLIN | POLLHUP | POLLERR))) {
            char tmp[4096];
            ssize_t r = read(errPipe[0], tmp, sizeof(tmp));
            if (r > 0) {
                if (res->err.n < MAX_OUT_BYTES / 4) {
                    size_t take = (size_t)r;
                    if (res->err.n + take > MAX_OUT_BYTES / 4) {
                        take = (MAX_OUT_BYTES / 4) - res->err.n;
                        res->truncated = true;
                    }
                    (void)bufAdd(&res->err, tmp, take);
                } else {
                    res->truncated = true;
                }
            } else if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                close(errPipe[0]); errPipe[0] = -1;
            }
        }
    }

    // C4/G8: When output was truncated at a byte cap, trim any split trailing UTF-8 sequence so JSON-RPC stays valid UTF-8.
    if (res->truncated) {
        Buf *bufs[2] = { &res->out, &res->err };
        for (int bi = 0; bi < 2; bi++) {
            Buf *b = bufs[bi];
            if (!b->p || b->n == 0) continue;
            size_t end = b->n;
            size_t back = 0;
            while (end > 0 && back < 4 && (((unsigned char)b->p[end - 1]) & 0xC0) == 0x80) {
                end--;
                back++;
            }
            if (end > 0) {
                unsigned char lead = (unsigned char)b->p[end - 1];
                size_t need = 1;
                if ((lead & 0x80) == 0x00) need = 1;
                else if ((lead & 0xE0) == 0xC0) need = 2;
                else if ((lead & 0xF0) == 0xE0) need = 3;
                else if ((lead & 0xF8) == 0xF0) need = 4;
                else { b->n = end - 1; b->p[b->n] = '\0'; continue; }
                size_t have = b->n - (end - 1);
                if (have < need) {
                    b->n = end - 1;
                    b->p[b->n] = '\0';
                }
            } else {
                b->n = 0;
                b->p[0] = '\0';
            }
        }
    }

    if (inPipe[1] >= 0) close(inPipe[1]);
    if (outPipe[0] >= 0) close(outPipe[0]);
    if (errPipe[0] >= 0) close(errPipe[0]);

    int status = 0;
    if (res->timedOut) {
        (void)kill(-pid, SIGTERM);
        double killDl = nowSec() + 0.25;
        pid_t w = 0;
        while (nowSec() < killDl) {
            w = waitpid(pid, &status, WNOHANG);
            if (w == pid || w < 0) break;
            struct timespec ts = { 0, 10000000 };
            nanosleep(&ts, NULL);
        }
        if (w == 0) {
            (void)kill(-pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        }
        res->exitCode = 124;
    } else {
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        if (WIFEXITED(status)) res->exitCode = WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) res->exitCode = 128 + WTERMSIG(status);
        else res->exitCode = 1;
    }
    return true;
}

// ------------------------------------------------------------------ MCP framing I/O (newline-delimited JSON-RPC 2.0)

static bool writeAllFd(int fd, const char *p, size_t n) {
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, p + off, n - off);
        if (w > 0) off += (size_t)w;
        else if (w < 0 && errno == EINTR) continue;
        else return false;
    }
    return true;
}

static bool sendMcpMessage(const char *json, size_t len) {
    return writeAllFd(STDOUT_FILENO, json, len) && writeAllFd(STDOUT_FILENO, "\n", 1);
}

static void sendJsonRpcError(const J *id, int code, const char *msg) {
    Buf b = {0};
    bufStr(&b, "{\"jsonrpc\":\"2.0\",\"id\":");
    jAppendId(&b, id);
    char cbuf[64];
    snprintf(cbuf, sizeof(cbuf), ",\"error\":{\"code\":%d,\"message\":", code);
    bufStr(&b, cbuf);
    bufJsonStr(&b, msg, strlen(msg));
    bufStr(&b, "}}");
    (void)sendMcpMessage(b.p, b.n);
    bufFree(&b);
}

static bool readLineExact(FILE *fp, Buf *line, size_t maxBytes, bool *tooLong) {
    line->n = 0;
    *tooLong = false;
    int ch;
    while ((ch = fgetc(fp)) != EOF) {
        if (ch == '\n') return true;
        if (line->n < maxBytes) {
            if (!bufChar(line, (char)ch)) return false;
        } else {
            *tooLong = true;
        }
    }
    return line->n > 0 || *tooLong;
}

static int readMcpMessage(FILE *fp, Buf *out, bool *oversizedOut) {
    // Returns: 1 = message read, 0 = clean EOF, -1 = oversize/framing error
    out->n = 0;
    *oversizedOut = false;
    Buf line = {0};
    for (;;) {
        bool tooLong = false;
        if (!readLineExact(fp, &line, MAX_MCP_MSG_BYTES, &tooLong)) {
            bufFree(&line);
            return 0;
        }
        if (tooLong) {
            bufFree(&line);
            *oversizedOut = true;
            return -1;
        }
        size_t len = line.n;
        while (len > 0 && (line.p[len - 1] == '\r' || line.p[len - 1] == ' ' || line.p[len - 1] == '\t')) len--;
        size_t start = 0;
        while (start < len && (line.p[start] == ' ' || line.p[start] == '\t')) start++;
        if (start == len) continue; // skip blank lines
        if (!bufAdd(out, line.p + start, len - start)) { bufFree(&line); return -1; }
        bufFree(&line);
        return 1;
    }
}

// ------------------------------------------------------------------ MCP tools schema (~738 tokens)

static const char *kToolsListJson =
    "{\"tools\":["
    "{\"name\":\"browser\",\"description\":\"Drive Chrome (default, CDP; run ['launch','--headless'] first if not running) or Safari (backend:'safari', live tabs) in background via chrome-ctl/safari-ctl. Prefer --compact and batch (--done-when/--checkpoint/resume on chrome).\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"backend\":{\"type\":\"string\",\"enum\":[\"chrome\",\"safari\"]},\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"CLI args, e.g. ['launch','--headless'] then ['open','https://example.com','--read','--main','--compact']\"},\"stdin\":{\"type\":\"string\",\"description\":\"Optional stdin for '-'\"},\"timeoutSec\":{\"type\":\"number\",\"minimum\":0.5,\"maximum\":180}},\"required\":[\"args\"]}},"
    "{\"name\":\"desktop\",\"description\":\"Drive native macOS app GUIs in background via mac-ax-ctl (launch, inspect [--enable-ax for Electron] [--query], click, set, batch, --done-when, --checkpoint/resume, OCR, focus-free tile).\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"CLI args, e.g. ['inspect','Notes','--compact'] or ['tile','TextEdit','Notes']\"},\"stdin\":{\"type\":\"string\"},\"timeoutSec\":{\"type\":\"number\",\"minimum\":0.5,\"maximum\":180}},\"required\":[\"args\"]}},"
    "{\"name\":\"apps\",\"description\":\"Focus-free Apple Notes (list/get/create/edit --remove-line/--append-to-line --suffix/--replace --with/--body), Reminders (lists/list/create/create-many), Calendar (lists/events/create), and Mail drafts (mail draft; no delete/send) via mac-apps-ctl.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"e.g. ['notes','create','Title','body'] or ['reminders','create-many','[\\\"a\\\",\\\"b\\\"]','--list','L','--create-list']\"},\"stdin\":{\"type\":\"string\"},\"timeoutSec\":{\"type\":\"number\",\"minimum\":0.5,\"maximum\":180}},\"required\":[\"args\"]}},"
    "{\"name\":\"clipboard\",\"description\":\"Read/write macOS clipboard text (get --text, set-text), HTML, images, or Finder files via clip-ctl.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"stdin\":{\"type\":\"string\"},\"timeoutSec\":{\"type\":\"number\",\"minimum\":0.5,\"maximum\":180}},\"required\":[\"args\"]}},"
    "{\"name\":\"files\",\"description\":\"Background file ops (ls, read, mkdir dir1 dir2..., mv [--rename-on-conflict -new] src... dst, cp; no delete), Finder tags, and iWork export via mac-files-ctl.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"timeoutSec\":{\"type\":\"number\",\"minimum\":0.5,\"maximum\":180}},\"required\":[\"args\"]}},"
    "{\"name\":\"notify\",\"description\":\"Send a macOS notification via mac-notify.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"timeoutSec\":{\"type\":\"number\",\"minimum\":0.5,\"maximum\":180}},\"required\":[\"args\"]}}"
    "]}";

static bool jStrEq(const J *v, const char *lit) {
    if (!v || v->type != J_STR) return false;
    size_t n = strlen(lit);
    return v->slen == n && memcmp(v->s, lit, n) == 0;
}

// ------------------------------------------------------------------ request dispatch

static bool validateAllowedArgs(const J *id, const char *toolName, const J *argsObj, const char *const *allowed) {
    for (const J *ch = argsObj->first; ch; ch = ch->next) {
        if (!ch->key) continue;
        bool ok = false;
        for (size_t i = 0; allowed[i]; i++) {
            if (strcmp(ch->key, allowed[i]) == 0) {
                ok = true;
                break;
            }
        }
        if (!ok) {
            Buf msg = {0};
            bufStr(&msg, "Unknown argument '");
            size_t klen = strlen(ch->key);
            if (klen > 64) {
                bufAdd(&msg, ch->key, 64);
                bufStr(&msg, "...");
            } else {
                bufAdd(&msg, ch->key, klen);
            }
            bufStr(&msg, "' for tool '");
            bufStr(&msg, toolName);
            bufStr(&msg, "' (allowed: ");
            for (size_t i = 0; allowed[i]; i++) {
                if (i > 0) bufStr(&msg, ", ");
                bufStr(&msg, allowed[i]);
            }
            bufStr(&msg, ")");
            sendJsonRpcError(id, -32602, msg.p ? msg.p : "Unknown tool argument");
            bufFree(&msg);
            return false;
        }
    }
    return true;
}

static void handleToolCall(const J *id, const J *params, double defaultTimeout) {
    if (!params || params->type != J_OBJ) {
        sendJsonRpcError(id, -32602, "params must be an object");
        return;
    }
    const J *nameNode = jGet(params, "name");
    if (!nameNode || nameNode->type != J_STR || nameNode->slen == 0) {
        sendJsonRpcError(id, -32602, "params.name must be a non-empty string");
        return;
    }
    const J *argsObj = jGet(params, "arguments");
    if (!argsObj || argsObj->type != J_OBJ) {
        sendJsonRpcError(id, -32602, "params.arguments must be an object");
        return;
    }

    static const char *const kBrowserArgs[] = {"backend", "args", "stdin", "timeoutSec", NULL};
    static const char *const kStdinToolArgs[] = {"args", "stdin", "timeoutSec", NULL};
    static const char *const kBasicToolArgs[] = {"args", "timeoutSec", NULL};
    const char *const *allowedArgs = NULL;
    const char *toolLabel = NULL;

    const char *binName = NULL;
    if (jStrEq(nameNode, "browser")) {
        toolLabel = "browser";
        allowedArgs = kBrowserArgs;
        const J *bn = jGet(argsObj, "backend");
        if (!bn) {
            binName = "chrome-ctl";
        } else if (jStrEq(bn, "chrome")) {
            binName = "chrome-ctl";
        } else if (jStrEq(bn, "safari")) {
            binName = "safari-ctl";
        } else {
            sendJsonRpcError(id, -32602, "browser.backend must be 'chrome' or 'safari'");
            return;
        }
    } else if (jStrEq(nameNode, "desktop")) {
        toolLabel = "desktop";
        allowedArgs = kStdinToolArgs;
        binName = "mac-ax-ctl";
    } else if (jStrEq(nameNode, "apps")) {
        toolLabel = "apps";
        allowedArgs = kStdinToolArgs;
        binName = "mac-apps-ctl";
    } else if (jStrEq(nameNode, "clipboard")) {
        toolLabel = "clipboard";
        allowedArgs = kStdinToolArgs;
        binName = "clip-ctl";
    } else if (jStrEq(nameNode, "files")) {
        toolLabel = "files";
        allowedArgs = kBasicToolArgs;
        binName = "mac-files-ctl";
    } else if (jStrEq(nameNode, "notify")) {
        toolLabel = "notify";
        allowedArgs = kBasicToolArgs;
        binName = "mac-notify";
    } else {
        sendJsonRpcError(id, -32602, "Unknown tool name");
        return;
    }

    if (!validateAllowedArgs(id, toolLabel, argsObj, allowedArgs)) {
        return;
    }

    const J *cliArgs = jGet(argsObj, "args");
    if (!cliArgs || cliArgs->type != J_ARR || cliArgs->len == 0 || cliArgs->len > MAX_ARGS_COUNT) {
        sendJsonRpcError(id, -32602, "arguments.args must be a non-empty array of <= 128 strings");
        return;
    }

    const char *stdinData = NULL;
    size_t stdinLen = 0;
    const J *stdinNode = jGet(argsObj, "stdin");
    if (stdinNode) {
        if (stdinNode->type != J_STR) {
            sendJsonRpcError(id, -32602, "arguments.stdin must be a string");
            return;
        }
        stdinData = stdinNode->s;
        stdinLen = stdinNode->slen;
    }

    double timeoutSec = defaultTimeout;
    const J *tNode = jGet(argsObj, "timeoutSec");
    if (tNode) {
        if (tNode->type != J_NUM || !isfinite(tNode->num) || tNode->num < 0.5 || tNode->num > MAX_TIMEOUT) {
            sendJsonRpcError(id, -32602, "arguments.timeoutSec must be a number between 0.5 and 180");
            return;
        }
        timeoutSec = tNode->num;
    }

    char binPath[PATH_MAX];
    if (!resolveAllowedBinary(binName, binPath, sizeof(binPath))) {
        Buf resp = {0};
        bufStr(&resp, "{\"jsonrpc\":\"2.0\",\"id\":");
        jAppendId(&resp, id);
        bufStr(&resp, ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        char emsg[PATH_MAX + 64];
        snprintf(emsg, sizeof(emsg), "mac-use binary not executable: %s/%s", gBinDir, binName);
        bufJsonStr(&resp, emsg, strlen(emsg));
        bufStr(&resp, "}],\"isError\":true}}");
        (void)sendMcpMessage(resp.p, resp.n);
        bufFree(&resp);
        return;
    }

    char *argv[MAX_ARGS_COUNT + 2];
    argv[0] = binPath;
    size_t ai = 1;
    for (const J *a = cliArgs->first; a; a = a->next) {
        if (a->type != J_STR || memchr(a->s, '\0', a->slen) != NULL) {
            sendJsonRpcError(id, -32602, "arguments.args entries must be strings without NUL bytes");
            return;
        }
        argv[ai++] = a->s;
    }
    argv[ai] = NULL;

    ProcResult pr;
    if (!runBinary(binPath, argv, stdinData, stdinLen, timeoutSec, &pr)) {
        sendJsonRpcError(id, -32603, "Failed to spawn mac-use binary");
        return;
    }

    Buf text = {0};
    if (pr.timedOut) {
        char tb[96];
        snprintf(tb, sizeof(tb), "Timed out after %.1fs running %s", timeoutSec, binName);
        bufStr(&text, tb);
        if (pr.out.n > 0) { bufStr(&text, "\n"); bufAdd(&text, pr.out.p, pr.out.n); }
        if (pr.err.n > 0) { bufStr(&text, "\n[stderr]\n"); bufAdd(&text, pr.err.p, pr.err.n); }
    } else {
        if (pr.out.n > 0) bufAdd(&text, pr.out.p, pr.out.n);
        if (pr.err.n > 0) {
            if (text.n > 0 && text.p[text.n - 1] != '\n') bufChar(&text, '\n');
            if (pr.out.n > 0) bufStr(&text, "[stderr]\n");
            bufAdd(&text, pr.err.p, pr.err.n);
        }
        if (text.n == 0) {
            if (pr.exitCode == 0) {
                // G13: Preserve empty content for raw read commands (empty file / empty clipboard) instead of fabricating "ok".
                bool rawReadCmd = (strcmp(binName, "mac-files-ctl") == 0 && ai >= 2 && strcmp(argv[1], "read") == 0) ||
                                  (strcmp(binName, "clip-ctl") == 0 && ai >= 2 && strcmp(argv[1], "get") == 0);
                if (!rawReadCmd) bufStr(&text, "ok");
            } else {
                char eb[48];
                snprintf(eb, sizeof(eb), "%s exited with code %d", binName, pr.exitCode);
                bufStr(&text, eb);
            }
        }
        if (pr.truncated) bufStr(&text, "\n[output truncated]");
    }

    bool isErr = pr.timedOut || pr.exitCode != 0;
    Buf resp = {0};
    bufStr(&resp, "{\"jsonrpc\":\"2.0\",\"id\":");
    jAppendId(&resp, id);
    bufStr(&resp, ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    bufJsonStr(&resp, text.p ? text.p : "", text.n);
    bufStr(&resp, "}],\"isError\":");
    bufStr(&resp, isErr ? "true" : "false");
    bufStr(&resp, "}}");
    (void)sendMcpMessage(resp.p, resp.n);

    bufFree(&resp);
    bufFree(&text);
    bufFree(&pr.out);
    bufFree(&pr.err);
}

static void handleMessage(const char *raw, size_t rawLen, double defaultTimeout) {
    J *msg = jParse(raw, rawLen);
    if (!msg || msg->type != J_OBJ) {
        jFree(msg);
        sendJsonRpcError(NULL, -32700, "Parse error");
        return;
    }
    const J *ver = jGet(msg, "jsonrpc");
    const J *id = jGet(msg, "id");
    const J *method = jGet(msg, "method");
    // G17: Enforce JSON-RPC 2.0 version and id type (string or number only) before dispatching any method.
    if (id && id->type != J_STR && id->type != J_NUM) {
        sendJsonRpcError(NULL, -32600, "Invalid Request: id must be a string or number");
        jFree(msg);
        return;
    }
    if (!jStrEq(ver, "2.0")) {
        sendJsonRpcError(id, -32600, "Invalid Request: jsonrpc must be '2.0'");
        jFree(msg);
        return;
    }
    if (!method || method->type != J_STR || method->slen == 0 || memchr(method->s, '\0', method->slen) != NULL) {
        sendJsonRpcError(id, -32600, "Invalid Request: missing string method");
        jFree(msg);
        return;
    }

    // Notifications (no id) never receive a JSON-RPC response.
    if (!id) {
        jFree(msg);
        return;
    }

    if (jStrEq(method, "initialize")) {
        const char *proto = "2025-03-26";
        const J *params = jGet(msg, "params");
        const J *pv = params ? jGet(params, "protocolVersion") : NULL;
        if (jStrEq(pv, "2024-11-05") || jStrEq(pv, "2025-03-26") || jStrEq(pv, "2025-06-18")) {
            proto = pv->s;
        }
        Buf resp = {0};
        bufStr(&resp, "{\"jsonrpc\":\"2.0\",\"id\":");
        jAppendId(&resp, id);
        bufStr(&resp, ",\"result\":{\"protocolVersion\":");
        bufJsonStr(&resp, proto, strlen(proto));
        bufStr(&resp, ",\"capabilities\":{\"tools\":{\"listChanged\":false}},\"serverInfo\":{\"name\":\"mac-use-mcp\",\"version\":");
        bufJsonStr(&resp, MAC_USE_VERSION, strlen(MAC_USE_VERSION));
        bufStr(&resp, "},\"instructions\":\"Native focus-free macOS automation (Chrome/Safari, Apple Notes/Reminders/Calendar/Mail drafts via apps, file ops via files, AX GUI via desktop, clipboard). Prefer apps & files over desktop GUI for zero disturbance, and pass --compact.\"}}");
        (void)sendMcpMessage(resp.p, resp.n);
        bufFree(&resp);
    } else if (jStrEq(method, "ping")) {
        Buf resp = {0};
        bufStr(&resp, "{\"jsonrpc\":\"2.0\",\"id\":");
        jAppendId(&resp, id);
        bufStr(&resp, ",\"result\":{}}");
        (void)sendMcpMessage(resp.p, resp.n);
        bufFree(&resp);
    } else if (jStrEq(method, "tools/list")) {
        Buf resp = {0};
        bufStr(&resp, "{\"jsonrpc\":\"2.0\",\"id\":");
        jAppendId(&resp, id);
        bufStr(&resp, ",\"result\":");
        bufStr(&resp, kToolsListJson);
        bufStr(&resp, "}");
        (void)sendMcpMessage(resp.p, resp.n);
        bufFree(&resp);
    } else if (jStrEq(method, "tools/call")) {
        handleToolCall(id, jGet(msg, "params"), defaultTimeout);
    } else {
        sendJsonRpcError(id, -32601, "Method not found");
    }
    jFree(msg);
}

static void printHelp(void) {
    puts(
        "mac-use-mcp: zero-dependency native macOS stdio MCP server\n"
        "\n"
        "Usage:\n"
        "  mac-use-mcp [--timeout SEC]   Run JSON-RPC 2.0 MCP server on stdin/stdout\n"
        "  mac-use-mcp --version         Print version JSON\n"
        "  mac-use-mcp --help            Show this help\n"
        "\n"
        "Tools exposed: browser, desktop, apps, clipboard, files, notify.\n"
        "Set MAC_USE_BIN_DIR to override sibling binary directory."
    );
}

static int cliErr(const char *msg) {
    Buf b = {0};
    bufStr(&b, "{\"ok\":false,\"error\":");
    bufJsonStr(&b, msg, strlen(msg));
    bufStr(&b, "}\n");
    (void)writeAllFd(STDERR_FILENO, b.p, b.n);
    bufFree(&b);
    return 1;
}

int main(int argc, char **argv) {
    double defaultTimeout = DEFAULT_TIMEOUT;
    bool wantHelp = false;
    bool wantVersion = false;
    bool sawTimeout = false;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            wantHelp = true;
            continue;
        }
        if (strcmp(argv[i], "--version") == 0 || strcmp(argv[i], "-V") == 0) {
            wantVersion = true;
            continue;
        }
        if (strcmp(argv[i], "--timeout") == 0) {
            if (i + 1 >= argc) return cliErr("--timeout requires a numeric value");
            char *end = NULL;
            double v = strtod(argv[++i], &end);
            if (!end || *end != '\0' || !isfinite(v) || v < 0.5 || v > MAX_TIMEOUT) {
                return cliErr("--timeout must be between 0.5 and 180");
            }
            defaultTimeout = v;
            sawTimeout = true;
            continue;
        }
        char emsg[256];
        snprintf(emsg, sizeof(emsg), "Unknown flag: %s", argv[i]);
        return cliErr(emsg);
    }
    if (wantVersion) {
        if (wantHelp || sawTimeout) return cliErr("--version cannot be combined with other flags");
        printf("{\"ok\":true,\"tool\":\"mac-use-mcp\",\"version\":\"%s\",\"backend\":\"stdio-mcp\"}\n", MAC_USE_VERSION);
        return 0;
    }
    if (wantHelp) {
        printHelp();
        return 0;
    }

    signal(SIGPIPE, SIG_IGN);
    initBinDir();

    Buf msg = {0};
    for (;;) {
        bool oversized = false;
        int rc = readMcpMessage(stdin, &msg, &oversized);
        if (rc == 0) break;
        if (rc < 0) {
            sendJsonRpcError(NULL, -32600, oversized ? "Message exceeds size limit" : "Malformed framing");
            if (feof(stdin)) break;
            continue;
        }
        handleMessage(msg.p ? msg.p : "", msg.n, defaultTimeout);
    }
    bufFree(&msg);
    return 0;
}
