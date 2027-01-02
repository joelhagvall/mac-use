// chrome-ctl: Chrome DevTools Protocol CLI over loopback HTTP and WebSockets. libSystem only, no daemon.
// Shares window.__sctl v7 (src/safari-runtime.js) with safari-ctl: same JSON, H7 redaction and SUBMIT_GUARD.
#include <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <locale.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <wctype.h>

#ifndef DEFAULT_SHARE_DIR
#error "build.sh must define DEFAULT_SHARE_DIR"
#endif

#define CDP_TIMEOUT_SEC 15.0
#define READ_ALL_WORKERS 16
#define JSON_MAX_DEPTH 1000
#ifndef MAX_MESSAGE_BYTES
#define MAX_MESSAGE_BYTES (1ull << 30)
#endif
#define LOAD_POLL_SEC 0.005
#define WAIT_POLL_SEC 0.015

extern char **environ;

// ---------------------------------------------------------------- errors, memory, time

static _Thread_local char *gErr;

__attribute__((format(printf, 1, 2))) static void setErr(const char *fmt, ...) {
    char *msg = NULL;
    va_list ap;
    va_start(ap, fmt);
    if (vasprintf(&msg, fmt, ap) < 0) msg = NULL;
    va_end(ap);
    free(gErr);
    gErr = msg;
}

static void setErrno(void) { setErr("[Errno %d] %s", errno, strerror(errno)); }

static void *must(void *p) {
    if (!p) { fputs("{\"ok\": false, \"error\": \"out of memory\"}\n", stderr); _exit(2); }
    return p;
}

// Per-thread arena. Everything lives until exit except inside poll loops, which use mark/reset.
typedef struct Chunk { struct Chunk *prev; size_t used, cap; char data[]; } Chunk;
typedef struct { Chunk *chunk; size_t used; } Mark;
static _Thread_local Chunk *gArena;

static void *alloc(size_t n) {
    n = (n + 15) & ~(size_t)15;
    if (!gArena || gArena->cap - gArena->used < n) {
        size_t cap = n > 65536 ? n : 65536;
        Chunk *c = must(malloc(sizeof(Chunk) + cap));
        c->prev = gArena; c->used = 0; c->cap = cap;
        gArena = c;
    }
    void *p = gArena->data + gArena->used;
    gArena->used += n;
    return p;
}

static Mark arenaMark(void) { return (Mark){gArena, gArena ? gArena->used : 0}; }

static void arenaReset(Mark m) {
    while (gArena != m.chunk) { Chunk *prev = gArena->prev; free(gArena); gArena = prev; }
    if (gArena) gArena->used = m.used;
}

typedef struct { char *p; size_t n, cap; } Buf;

static void bufReserve(Buf *b, size_t extra) {
    if (b->cap - b->n > extra) return;
    size_t cap = b->cap ? b->cap : 256;
    while (cap - b->n <= extra) cap *= 2;
    b->p = must(realloc(b->p, cap));
    b->cap = cap;
}

static void bufAdd(Buf *b, const void *s, size_t n) {
    bufReserve(b, n);
    if (n) memcpy(b->p + b->n, s, n);
    b->n += n;
    b->p[b->n] = 0;
}

static void bufStr(Buf *b, const char *s) { bufAdd(b, s, strlen(s)); }

__attribute__((format(printf, 2, 3))) static void bufFmt(Buf *b, const char *fmt, ...) {
    char tmp[512];
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int n = vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    if (n > 0) {
        if ((size_t)n < sizeof tmp) {
            bufAdd(b, tmp, (size_t)n);
        } else {
            bufReserve(b, (size_t)n + 1);
            vsnprintf(b->p + b->n, (size_t)n + 1, fmt, ap2);
            b->n += (size_t)n;
            b->p[b->n] = 0;
        }
    }
    va_end(ap2);
}

static double now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static void nap(double sec) {
    struct timespec ts = {(time_t)sec, (long)((sec - (double)(time_t)sec) * 1e9)};
    nanosleep(&ts, NULL);
}

// ---------------------------------------------------------------- UTF-8

// Decodes one code point. Lone surrogates (valid in JS strings) are accepted; anything invalid gives U+FFFD and 1 byte.
static uint32_t utf8Next(const char *s, size_t n, size_t *used) {
    const unsigned char *u = (const unsigned char *)s;
    size_t len = u[0] < 0x80 ? 1 : u[0] >= 0xC2 && u[0] < 0xE0 ? 2 : (u[0] & 0xF0) == 0xE0 ? 3 : u[0] >= 0xF0 && u[0] < 0xF5 ? 4 : 0;
    *used = 1;
    if (len == 1) return u[0];
    if (!len || len > n) return 0xFFFD;
    uint32_t cp = u[0] & (0xFF >> (len + 1));
    for (size_t i = 1; i < len; i++) {
        if ((u[i] & 0xC0) != 0x80) return 0xFFFD;
        cp = cp << 6 | (u[i] & 0x3F);
    }
    if ((len == 3 && cp < 0x800) || (len == 4 && (cp < 0x10000 || cp > 0x10FFFF))) return 0xFFFD;
    *used = len;
    return cp;
}

static size_t utf8Put(char *out, uint32_t cp) {
    if (cp < 0x80) { out[0] = (char)cp; return 1; }
    if (cp < 0x800) { out[0] = (char)(0xC0 | cp >> 6); out[1] = (char)(0x80 | (cp & 0x3F)); return 2; }
    if (cp < 0x10000) {
        out[0] = (char)(0xE0 | cp >> 12); out[1] = (char)(0x80 | (cp >> 6 & 0x3F)); out[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = (char)(0xF0 | cp >> 18); out[1] = (char)(0x80 | (cp >> 12 & 0x3F));
    out[2] = (char)(0x80 | (cp >> 6 & 0x3F)); out[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
}

// ---------------------------------------------------------------- JSON

typedef enum { J_NULL, J_FALSE, J_TRUE, J_NUM, J_STR, J_ARR, J_OBJ } JType;
typedef struct J {
    JType type;
    const char *s; size_t n;            // J_STR: decoded bytes. J_NUM: the original digits.
    const char *key; size_t keyLen;     // Set on members of an object.
    struct J *first, *last, *next;
} J;

static J *jNew(JType type) { J *j = alloc(sizeof(J)); memset(j, 0, sizeof *j); j->type = type; return j; }

static J *jStrN(const char *s, size_t n) {
    J *j = jNew(J_STR);
    char *copy = alloc(n + 1);
    memcpy(copy, s, n); copy[n] = 0;
    j->s = copy; j->n = n;
    return j;
}
static J *jStr(const char *s) { return jStrN(s, strlen(s)); }
static J *jBool(bool v) { return jNew(v ? J_TRUE : J_FALSE); }
static J *jInt(long long v) {
    J *j = jNew(J_NUM);
    char *s = alloc(24);
    j->n = (size_t)snprintf(s, 24, "%lld", v);
    j->s = s;
    return j;
}

static void jPush(J *parent, J *child) {
    if (parent->last) parent->last->next = child; else parent->first = child;
    parent->last = child;
}

static J *jGetN(const J *obj, const char *key, size_t n) {
    if (!obj || obj->type != J_OBJ) return NULL;
    for (J *m = obj->first; m; m = m->next) if (m->keyLen == n && !memcmp(m->key, key, n)) return m;
    return NULL;
}
static J *jGet(const J *obj, const char *key) { return jGetN(obj, key, strlen(key)); }

// Replaces an existing member in place, otherwise appends. `v` must not already belong to another parent.
static void jSetN(J *obj, const char *key, size_t n, J *v) {
    J *old = jGetN(obj, key, n);
    if (old) {
        J *next = old->next; const char *k = old->key;
        *old = *v; old->next = next; old->key = k; old->keyLen = n;
        return;
    }
    v->key = key; v->keyLen = n;
    jPush(obj, v);
}
static J *jSet(J *obj, const char *key, J *v) { jSetN(obj, key, strlen(key), v); return obj; }

static J *jCopy(const J *src) { J *j = jNew(J_NULL); *j = *src; j->next = NULL; return j; }
static const char *jText(const J *j) { return j && j->type == J_STR ? j->s : ""; }
static J *jCopyStr(const J *j) { return j && j->type == J_STR ? jCopy(j) : jStr(""); }
static bool jEq(const J *j, const char *s) { return j && j->type == J_STR && !strcmp(j->s, s); }

static bool jTruthy(const J *j) {
    if (!j) return false;
    switch (j->type) {
        case J_NULL: case J_FALSE: return false;
        case J_TRUE: return true;
        case J_NUM: return strtod(j->s, NULL) != 0;
        case J_STR: return j->n > 0;
        default: return j->first != NULL;
    }
}

typedef struct { const char *start, *p, *end; int depth; } Parser;

static void skipWs(Parser *q) { while (q->p < q->end && (*q->p == ' ' || *q->p == '\t' || *q->p == '\n' || *q->p == '\r')) q->p++; }

static bool hex4(Parser *q, uint32_t *out) {
    if (q->end - q->p < 4) return false;
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        int c = q->p[i];
        if (!isxdigit((unsigned char)c)) return false;
        v = v << 4 | (uint32_t)(isdigit((unsigned char)c) ? c - '0' : (c | 32) - 'a' + 10);
    }
    q->p += 4;
    *out = v;
    return true;
}

static bool parseString(Parser *q, const char **s, size_t *n) {
    const char *start = ++q->p;
    const char *p = start, *end = q->end;
    // Fast scan for closing quote, backslash, or invalid control byte (<0x20).
    while (p < end) {
        unsigned char c = (unsigned char)*p;
        if (c == '"') {
            size_t len = (size_t)(p - start);
            char *out = alloc(len + 1);
            if (len) memcpy(out, start, len);
            out[len] = 0;
            q->p = p + 1;
            *s = out; *n = len;
            return true;
        }
        if (c == '\\') break;
        if (c < 0x20) return false;
        p++;
    }
    if (p >= end) return false;
    // Has at least one escape: locate closing quote, then bulk-copy runs between escapes.
    const char *close = p;
    while (close < end && *close != '"') close += *close == '\\' ? 2 : 1;
    if (close >= end) return false;
    char *out = alloc((size_t)(close - start) + 1), *w = out;
    if (p > start) {
        size_t pre = (size_t)(p - start);
        memcpy(w, start, pre);
        w += pre;
    }
    q->p = p;
    while (q->p < close) {
        const char *runStart = q->p;
        while (q->p < close) {
            unsigned char c = (unsigned char)*q->p;
            if (c == '\\') break;
            if (c < 0x20) return false;
            q->p++;
        }
        if (q->p > runStart) {
            size_t runLen = (size_t)(q->p - runStart);
            memcpy(w, runStart, runLen);
            w += runLen;
        }
        if (q->p >= close) break;
        q->p++; // skip '\\'
        switch (*q->p++) {
            case '"': *w++ = '"'; break;
            case '\\': *w++ = '\\'; break;
            case '/': *w++ = '/'; break;
            case 'b': *w++ = '\b'; break;
            case 'f': *w++ = '\f'; break;
            case 'n': *w++ = '\n'; break;
            case 'r': *w++ = '\r'; break;
            case 't': *w++ = '\t'; break;
            case 'u': {
                uint32_t cp, low;
                if (!hex4(q, &cp)) return false;
                if (cp >= 0xD800 && cp < 0xDC00 && close - q->p >= 6 && q->p[0] == '\\' && q->p[1] == 'u') {
                    const char *save = q->p;
                    q->p += 2;
                    if (!hex4(q, &low)) return false;
                    if (low >= 0xDC00 && low < 0xE000) cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                    else q->p = save;
                }
                w += utf8Put(w, cp);
                break;
            }
            default: return false;
        }
    }
    *w = 0;
    q->p = close + 1;
    *s = out; *n = (size_t)(w - out);
    return true;
}

static bool parseDigits(Parser *q) {
    const char *from = q->p;
    while (q->p < q->end && isdigit((unsigned char)*q->p)) q->p++;
    return q->p > from;
}

static J *parseValue(Parser *q) {
    skipWs(q);
    if (q->p >= q->end || q->depth > JSON_MAX_DEPTH) return NULL;
    char c = *q->p;
    if (c == '"') {
        J *j = jNew(J_STR);
        return parseString(q, &j->s, &j->n) ? j : NULL;
    }
    if (c == '{' || c == '[') {
        bool obj = c == '{';
        char closer = obj ? '}' : ']';
        J *j = jNew(obj ? J_OBJ : J_ARR);
        q->p++; q->depth++;
        skipWs(q);
        if (q->p < q->end && *q->p == closer) { q->p++; q->depth--; return j; }
        for (;;) {
            const char *key = NULL; size_t keyLen = 0;
            if (obj) {
                skipWs(q);
                if (q->p >= q->end || *q->p != '"' || !parseString(q, &key, &keyLen)) return NULL;
                skipWs(q);
                if (q->p >= q->end || *q->p != ':') return NULL;
                q->p++;
            }
            J *v = parseValue(q);
            if (!v) return NULL;
            v->key = key; v->keyLen = keyLen;
            jPush(j, v);
            skipWs(q);
            if (q->p >= q->end) return NULL;
            if (*q->p == ',') { q->p++; continue; }
            if (*q->p != closer) return NULL;
            q->p++; q->depth--;
            return j;
        }
    }
    static const struct { const char *word; JType type; } words[] = {{"null", J_NULL}, {"false", J_FALSE}, {"true", J_TRUE}};
    for (int i = 0; i < 3; i++) {
        size_t n = strlen(words[i].word);
        if ((size_t)(q->end - q->p) >= n && !memcmp(q->p, words[i].word, n)) { q->p += n; return jNew(words[i].type); }
    }
    const char *from = q->p;
    if (*q->p == '-') q->p++;
    if (q->p < q->end && *q->p == '0') q->p++;
    else if (!parseDigits(q)) return NULL;
    if (q->p < q->end && *q->p == '.') { q->p++; if (!parseDigits(q)) return NULL; }
    if (q->p < q->end && (*q->p | 32) == 'e') {
        q->p++;
        if (q->p < q->end && (*q->p == '+' || *q->p == '-')) q->p++;
        if (!parseDigits(q)) return NULL;
    }
    J *j = jStrN(from, (size_t)(q->p - from));
    j->type = J_NUM;
    return j;
}

static J *jParse(const char *s, size_t n) {
    Parser q = {s, s, s + n, 0};
    J *j = parseValue(&q);
    skipWs(&q);
    if (j && q.p == q.end) return j;
    setErr("Invalid JSON at byte %ld of %zu", (long)(q.p - q.start), n);
    return NULL;
}

static void jsonString(Buf *b, const char *s, size_t n) {
    static const char hex[] = "0123456789abcdef";
    bufReserve(b, n + 16);
    b->p[b->n++] = '"';
    const unsigned char *u = (const unsigned char *)s;
    size_t i = 0;
    while (i < n) {
        size_t run = i;
        while (run < n) {
            unsigned char c = u[run];
            if (c < 0x20 || c >= 0x7F || c == '"' || c == '\\') break;
            run++;
        }
        if (run > i) {
            size_t rl = run - i;
            if (b->cap - b->n <= rl + 16) bufReserve(b, rl + 16);
            memcpy(b->p + b->n, s + i, rl);
            b->n += rl;
            i = run;
            if (i >= n) break;
        }
        if (b->cap - b->n <= 16) bufReserve(b, (n - i) + 16);
        unsigned char c0 = u[i];
        char *w = b->p + b->n;
        if (c0 < 0x80) {
            i++;
            switch (c0) {
                case '"':  w[0] = '\\'; w[1] = '"';  b->n += 2; break;
                case '\\': w[0] = '\\'; w[1] = '\\'; b->n += 2; break;
                case '\n': w[0] = '\\'; w[1] = 'n';  b->n += 2; break;
                case '\r': w[0] = '\\'; w[1] = 'r';  b->n += 2; break;
                case '\t': w[0] = '\\'; w[1] = 't';  b->n += 2; break;
                case '\f': w[0] = '\\'; w[1] = 'f';  b->n += 2; break;
                case '\b': w[0] = '\\'; w[1] = 'b';  b->n += 2; break;
                default:
                    w[0] = '\\'; w[1] = 'u'; w[2] = '0'; w[3] = '0';
                    w[4] = hex[(c0 >> 4) & 0xF]; w[5] = hex[c0 & 0xF];
                    b->n += 6;
                    break;
            }
        } else {
            size_t used;
            uint32_t cp = utf8Next(s + i, n - i, &used);
            i += used;
            if (cp >= 0x10000) {
                uint32_t hi = 0xD800 + ((cp - 0x10000) >> 10);
                uint32_t lo = 0xDC00 + ((cp - 0x10000) & 0x3FF);
                w[0] = '\\'; w[1] = 'u'; w[2] = hex[(hi >> 12) & 0xF]; w[3] = hex[(hi >> 8) & 0xF];
                w[4] = hex[(hi >> 4) & 0xF]; w[5] = hex[hi & 0xF];
                w[6] = '\\'; w[7] = 'u'; w[8] = hex[(lo >> 12) & 0xF]; w[9] = hex[(lo >> 8) & 0xF];
                w[10] = hex[(lo >> 4) & 0xF]; w[11] = hex[lo & 0xF];
                b->n += 12;
            } else {
                w[0] = '\\'; w[1] = 'u'; w[2] = hex[(cp >> 12) & 0xF]; w[3] = hex[(cp >> 8) & 0xF];
                w[4] = hex[(cp >> 4) & 0xF]; w[5] = hex[cp & 0xF];
                b->n += 6;
            }
        }
    }
    if (b->cap - b->n <= 2) bufReserve(b, 2);
    b->p[b->n++] = '"';
    b->p[b->n] = 0;
}

static void jsonLine(Buf *b, int level) {
    bufAdd(b, "\n", 1);
    for (int i = 0; i < level; i++) bufAdd(b, "  ", 2);
}

// level < 0 writes one line, otherwise two-space indentation.
static void jDump(Buf *b, const J *j, int level) {
    switch (j->type) {
        case J_NULL: bufStr(b, "null"); return;
        case J_FALSE: bufStr(b, "false"); return;
        case J_TRUE: bufStr(b, "true"); return;
        case J_NUM: bufAdd(b, j->s, j->n); return;
        case J_STR: jsonString(b, j->s, j->n); return;
        default: break;
    }
    bool obj = j->type == J_OBJ, pretty = level >= 0;
    int inner = pretty ? level + 1 : level;
    if (!j->first) { bufStr(b, obj ? "{}" : "[]"); return; }
    bufStr(b, obj ? "{" : "[");
    for (const J *m = j->first; m; m = m->next) {
        if (pretty) jsonLine(b, inner);
        if (obj) { jsonString(b, m->key, m->keyLen); bufStr(b, ": "); }
        jDump(b, m, inner);
        if (m->next) bufStr(b, pretty ? "," : ", ");
    }
    if (pretty) jsonLine(b, level);
    bufStr(b, obj ? "}" : "]");
}

static Buf *gCapOut, *gCapErr;
static bool gPipeMode;
static const char *gPipeStdin;
static size_t gPipeStdinLen;

static void outWrite(const void *p, size_t n) {
    if (gCapOut) bufAdd(gCapOut, p, n);
    else if (n) fwrite(p, 1, n, stdout);
}
static void outStr(const char *s) { outWrite(s, strlen(s)); }
static void outChar(char c) { outWrite(&c, 1); }
static void errWrite(const void *p, size_t n) {
    if (gCapErr) bufAdd(gCapErr, p, n);
    else if (n) { fflush(stdout); fwrite(p, 1, n, stderr); }
}

static int printJson(const J *j) {
    Buf b = {0};
    jDump(&b, j, 0);
    bufAdd(&b, "\n", 1);
    outWrite(b.p, b.n);
    free(b.p);
    return 0;
}

// Prints decoded text. Lone surrogates have no UTF-8 form, so they become U+FFFD.
static void printText(const char *s, size_t n) {
    const unsigned char *u = (const unsigned char *)s;
    size_t i = 0;
    while (i < n) {
        size_t run = i;
        while (run < n && u[run] < 0x80) run++;
        if (run > i) {
            outWrite(s + i, run - i);
            i = run;
            if (i >= n) break;
        }
        size_t used;
        uint32_t cp = utf8Next(s + i, n - i, &used);
        if (cp >= 0xD800 && cp < 0xE000) cp = 0xFFFD;
        char out[4];
        outWrite(out, utf8Put(out, cp));
        i += used;
    }
}

// Prints single-line sanitized text for compact listings (collapses ASCII/C1 controls and Unicode line breaks to single spaces).
static void printCompactText(const char *s, size_t n, bool leadingSpace) {
    bool pendingSpace = false, emitted = false;
    for (size_t i = 0, used; i < n; i += used) {
        uint32_t cp = utf8Next(s + i, n - i, &used);
        if (cp >= 0xD800 && cp < 0xE000) cp = 0xFFFD;
        if (cp <= 0x20 || (cp >= 0x7F && cp <= 0x9F) || cp == 0x2028 || cp == 0x2029) {
            if (emitted) pendingSpace = true;
            continue;
        }
        if (!emitted && leadingSpace) outChar(' ');
        else if (pendingSpace) { outChar(' '); pendingSpace = false; }
        char out[4];
        outWrite(out, utf8Put(out, cp));
        emitted = true;
    }
}

// ---------------------------------------------------------------- sockets

typedef struct {
    int fd; char *buf; size_t have, off, cap; int nextId; double deadline;
    double lastTimeout;
    bool pageEnabled;
    int dismissedDialogs;
    char lastDialogType[24];
    char lastDialogMsg[256];
} Conn;

static void clearDismissedDialogs(Conn *c) {
    if (!c) return;
    c->dismissedDialogs = 0;
    c->lastDialogType[0] = '\0';
    c->lastDialogMsg[0] = '\0';
}

static void appendDialogToErr(const Conn *c) {
    if (!c || c->dismissedDialogs <= 0 || !gErr) return;
    char *prev = strdup(gErr);
    setErr("%s (dialogDismissed: count=%d type=%s message=\"%s\")",
           prev, c->dismissedDialogs,
           c->lastDialogType[0] ? c->lastDialogType : "alert",
           c->lastDialogMsg);
    free(prev);
}

static void attachDismissedDialogs(Conn *c, J *obj) {
    if (!c || c->dismissedDialogs <= 0 || !obj || obj->type != J_OBJ) return;
    J *dlg = jNew(J_OBJ);
    jSet(dlg, "count", jInt(c->dismissedDialogs));
    jSet(dlg, "type", jStr(c->lastDialogType[0] ? c->lastDialogType : "alert"));
    jSet(dlg, "message", jStr(c->lastDialogMsg));
    jSet(dlg, "accepted", jBool(false));
    jSet(obj, "dialogDismissed", dlg);
    clearDismissedDialogs(c);
}

static void connClose(Conn *c) {
    if (c->fd >= 0) close(c->fd);
    free(c->buf);
    *c = (Conn){.fd = -1};
}

static void connSetTimeout(Conn *c, double timeout) {
    if (c->fd < 0) return;
    if (timeout < 0.001) timeout = 0.001; // Never pass {0,0} (infinite timeout in POSIX setsockopt)
    if (c->lastTimeout > 0.0) {
        double diff = timeout - c->lastTimeout;
        if (diff < 0.0) diff = -diff;
        if (timeout >= 2.0 ? diff < 0.5 : diff < 0.05) return;
    }
    c->lastTimeout = timeout;
    struct timeval tv = {(time_t)timeout, (suseconds_t)((timeout - (double)(time_t)timeout) * 1e6)};
    if (tv.tv_sec == 0 && tv.tv_usec < 1000) tv.tv_usec = 1000;
    setsockopt(c->fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(c->fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}

// Only ever 127.0.0.1: Chrome's debugging port gives full control of the browser.
static bool connOpen(Conn *c, int port, double timeout) {
    *c = (Conn){.fd = socket(AF_INET, SOCK_STREAM, 0)};
    if (c->fd < 0) { setErrno(); return false; }
    int on = 1;
    fcntl(c->fd, F_SETFD, FD_CLOEXEC);
    setsockopt(c->fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
    connSetTimeout(c, timeout);
    setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (connect(c->fd, (struct sockaddr *)&addr, sizeof addr) == 0) return true;
    setErrno();
    connClose(c);
    return false;
}

static bool connSend(Conn *c, const char *p, size_t n) {
    while (n) {
        if (c->deadline > 0) {
            double rem = c->deadline - now();
            if (rem <= 0) { setErr("timed out"); return false; }
            connSetTimeout(c, rem);
        }
        ssize_t w = send(c->fd, p, n, 0);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) { if (errno == EAGAIN) setErr("timed out"); else setErrno(); return false; }
        p += w; n -= (size_t)w;
    }
    return true;
}

// Reads more bytes into the buffer. Returns 1 on data, 0 on end of stream, -1 on error.
static int connFill(Conn *c, size_t want) {
    if (c->deadline > 0) {
        double rem = c->deadline - now();
        if (rem <= 0) { setErr("timed out"); return -1; }
        connSetTimeout(c, rem);
    }
    if (c->off == c->have) c->off = c->have = 0;
    size_t room = want > 65536 ? want : 65536;
    if (c->cap - c->have < room) {
        if (c->off) { memmove(c->buf, c->buf + c->off, c->have - c->off); c->have -= c->off; c->off = 0; }
        if (c->cap - c->have < room) { c->cap = c->have + room; c->buf = must(realloc(c->buf, c->cap)); }
    }
    ssize_t r;
    do r = recv(c->fd, c->buf + c->have, c->cap - c->have, 0); while (r < 0 && errno == EINTR);
    if (r < 0) { if (errno == EAGAIN) setErr("timed out"); else setErrno(); return -1; }
    c->have += (size_t)r;
    if (c->deadline > 0 && now() > c->deadline) { setErr("timed out"); return -1; }
    return r > 0;
}

// Returns `n` contiguous bytes, valid until the next read, or NULL.
static char *connTake(Conn *c, size_t n) {
    while (c->have - c->off < n) {
        int r = connFill(c, n - (c->have - c->off));
        if (r == 0) setErr("CDP connection closed");
        if (r <= 0) return NULL;
    }
    char *p = c->buf + c->off;
    c->off += n;
    return p;
}

// Reads up to and including the blank line that ends an HTTP header. NUL-terminated copy.
static char *connHeader(Conn *c) {
    for (;;) {
        size_t n = c->have - c->off;
        char *end = n ? memmem(c->buf + c->off, n, "\r\n\r\n", 4) : NULL;
        if (end) {
            size_t len = (size_t)(end - (c->buf + c->off)) + 4;
            if (memchr(c->buf + c->off, '\0', len)) { setErr("Invalid NUL byte in CDP HTTP header"); return NULL; }
            char *h = alloc(len + 1);
            memcpy(h, c->buf + c->off, len); h[len] = 0;
            c->off += len;
            return h;
        }
        if (n > 65536) { setErr("CDP HTTP header too long"); return NULL; }
        int r = connFill(c, 1);
        if (r == 0) setErr("CDP connection closed");
        if (r <= 0) return NULL;
    }
}

static const char *headerValue(const char *head, const char *name) {
    size_t n = strlen(name);
    for (const char *line = strstr(head, "\r\n"); line; line = strstr(line, "\r\n")) {
        line += 2;
        if (!strncasecmp(line, name, n) && line[n] == ':') { line += n + 1; return line + strspn(line, " \t"); }
    }
    return NULL;
}

static bool parseContentLength(const char *head, bool *hasLen, size_t *outLen) {
    *hasLen = false;
    *outLen = 0;
    for (const char *line = strstr(head, "\r\n"); line; line = strstr(line, "\r\n")) {
        line += 2;
        if (strncasecmp(line, "Content-Length", 14) || line[14] != ':') continue;
        const char *p = line + 15;
        while (*p == ' ' || *p == '\t') p++;
        if (*p < '0' || *p > '9') { setErr("Invalid CDP Content-Length"); return false; }
        errno = 0;
        char *end = NULL;
        unsigned long long v = strtoull(p, &end, 10);
        if (errno == ERANGE || end == p) { setErr("Invalid CDP Content-Length"); return false; }
        while (*end == ' ' || *end == '\t') end++;
        if (end[0] != '\r' || end[1] != '\n') { setErr("Invalid CDP Content-Length"); return false; }
        if (v > MAX_MESSAGE_BYTES) { setErr("CDP HTTP reply too large"); return false; }
        if (*hasLen && *outLen != (size_t)v) { setErr("Conflicting CDP Content-Length"); return false; }
        *hasLen = true;
        *outLen = (size_t)v;
    }
    return true;
}

typedef struct { int port; double timeout; } Client;

// Only the pipe's command thread issues tab-list requests. Keep at most one
// idle descriptor + its receive buffer and timeout, never a response payload, tab ID or positional index.
static int gListFd = -1, gListPort;
static char *gListBuf;
static size_t gListCap;
static double gListTimeout;

static void resetListSocket(void) {
    if (gListFd >= 0) close(gListFd);
    gListFd = -1;
    gListTimeout = 0.0;
    free(gListBuf);
    gListBuf = NULL;
    gListCap = 0;
}

static J *httpJson(const Client *cl, const char *method, const char *path, bool wantJson) {
    bool keep = gPipeMode && !strcmp(method, "GET") && (!strcmp(path, "/json/list") || !strcmp(path, "/json/version"));
    Conn c = {.fd = -1};
    if (keep && gListFd >= 0) {
        // EOF, errors and unsolicited bytes all make an idle socket unusable.
        struct pollfd idle = {.fd = gListFd, .events = POLLIN};
        if (gListPort == cl->port && poll(&idle, 1, 0) == 0) {
            c.fd = gListFd;
            c.buf = gListBuf;
            c.cap = gListCap;
            c.lastTimeout = gListTimeout;
            gListFd = -1;
            gListBuf = NULL;
            gListCap = 0;
            gListTimeout = 0.0;
        } else {
            resetListSocket();
        }
    }
    if (c.fd < 0 && !connOpen(&c, cl->port, cl->timeout)) return NULL;
    c.deadline = now() + cl->timeout;
    char reqBuf[256];
    int reqLen = snprintf(reqBuf, sizeof reqBuf, "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: %s\r\n\r\n",
                          method, path, cl->port, keep ? "keep-alive" : "close");
    char *head = NULL;
    if (reqLen > 0 && (size_t)reqLen < sizeof reqBuf) {
        head = connSend(&c, reqBuf, (size_t)reqLen) ? connHeader(&c) : NULL;
    } else {
        Buf req = {0};
        bufStr(&req, method); bufStr(&req, " "); bufStr(&req, path);
        bufFmt(&req, " HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: %s\r\n\r\n", cl->port, keep ? "keep-alive" : "close");
        head = connSend(&c, req.p, req.n) ? connHeader(&c) : NULL;
        free(req.p);
    }
    J *out = NULL;
    if (!head) goto done;
    int status = 0;
    if (sscanf(head, "HTTP/%*d.%*d %d", &status) != 1) { setErr("Not an HTTP endpoint: 127.0.0.1:%d", cl->port); goto done; }
    bool hasLen = false;
    size_t len = 0;
    if (!parseContentLength(head, &hasLen, &len)) goto done;
    if (!hasLen) {
        int r;
        while ((r = connFill(&c, 1)) > 0) if (c.have > MAX_MESSAGE_BYTES) { setErr("CDP HTTP reply too large"); goto done; }
        if (r < 0) goto done;
        len = c.have - c.off;
    }
    char *body = connTake(&c, len);
    if (!body && len) goto done;
    if (status != 200) {
        setErr("CDP HTTP %d for %.*s: %.*s", status, (int)strcspn(path, "?"), path, (int)(len < 200 ? len : 200), body ? body : "");
        goto done;
    }
    out = wantJson ? jParse(body, len) : jNew(J_NULL);
    // Chrome serves fixed-length HTTP/1.1 JSON replies with persistent connections
    // by default. A failed request is never resent, even on a reused socket.
    if (keep && out && (out->type == J_ARR || out->type == J_OBJ) && hasLen && c.off == c.have &&
        !strncmp(head, "HTTP/1.1 ", 9) && !headerValue(head, "Connection") &&
        !headerValue(head, "Transfer-Encoding")) {
        gListPort = cl->port;
        gListFd = c.fd;
        gListTimeout = c.lastTimeout;
        if (c.cap <= (1u << 20)) {
            gListBuf = c.buf;
            gListCap = c.cap;
            c.buf = NULL;
            c.cap = 0;
        }
        c.fd = -1;
    }
done:
    connClose(&c);
    return out;
}

// ---------------------------------------------------------------- WebSocket

static void base64(const unsigned char *in, size_t n, char *out) {
    static const char set[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (size_t i = 0; i < n; i += 3) {
        uint32_t v = (uint32_t)in[i] << 16 | (i + 1 < n ? (uint32_t)in[i + 1] << 8 : 0) | (i + 2 < n ? in[i + 2] : 0);
        *out++ = set[v >> 18]; *out++ = set[v >> 12 & 63];
        *out++ = i + 1 < n ? set[v >> 6 & 63] : '=';
        *out++ = i + 2 < n ? set[v & 63] : '=';
    }
    *out = 0;
}

static bool wsOpenDl(Conn *c, const char *url, double timeout, double absDeadline) {
    *c = (Conn){.fd = -1};
    int port = 0, used = 0;
    if ((sscanf(url, "ws://127.0.0.1:%d%n", &port, &used) != 1 && sscanf(url, "ws://localhost:%d%n", &port, &used) != 1)
        || url[used] != '/' || port < 1 || port > 65535) {
        setErr("Refusing non-loopback CDP address: %s", url);
        return false;
    }
    double hsDl = absDeadline > 0 ? absDeadline : (now() + timeout);
    double rem = hsDl - now();
    if (rem <= 0) { setErr("timed out"); return false; }
    if (!connOpen(c, port, rem)) return false;
    c->deadline = hsDl;
    unsigned char nonce[16], sha[CC_SHA1_DIGEST_LENGTH];
    char key[32], joined[80], expected[32];
    arc4random_buf(nonce, sizeof nonce);
    base64(nonce, sizeof nonce, key);
    Buf req = {0};
    bufStr(&req, "GET "); bufStr(&req, url + used);
    bufFmt(&req, " HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n", port, key);
    char *head = connSend(c, req.p, req.n) ? connHeader(c) : NULL;
    free(req.p);
    if (!head) { connClose(c); return false; }
    // SHA-1 is what RFC 6455 prescribes for the handshake; it protects nothing here.
    int n = snprintf(joined, sizeof joined, "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", key);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA1(joined, (CC_LONG)n, sha);
#pragma clang diagnostic pop
    base64(sha, sizeof sha, expected);
    const char *accept = headerValue(head, "Sec-WebSocket-Accept");
    bool acceptOk = false;
    if (accept) {
        size_t alen = strcspn(accept, "\r\n");
        while (alen > 0 && (accept[alen - 1] == ' ' || accept[alen - 1] == '\t')) alen--;
        size_t elen = strlen(expected);
        acceptOk = (alen == elen && memcmp(accept, expected, elen) == 0);
    }
    bool statusOk = !strncmp(head, "HTTP/1.1 101", 12) &&
                    (head[12] == ' ' || head[12] == '\r' || head[12] == '\n');
    if (!statusOk || !acceptOk) {
        setErr("CDP WebSocket rejected: %.*s", (int)strcspn(head, "\r"), head);
        connClose(c);
        return false;
    }
    c->deadline = absDeadline;
    if (absDeadline <= 0) connSetTimeout(c, timeout);
    return true;
}

static bool wsOpen(Conn *c, const char *url, double timeout) {
    return wsOpenDl(c, url, timeout, 0);
}

static _Thread_local uint64_t gMaskRngState;

static uint32_t nextWsMask(void) {
    if (!gMaskRngState) {
        arc4random_buf(&gMaskRngState, sizeof gMaskRngState);
        if (!gMaskRngState) gMaskRngState = 0x9e3779b97f4a7c15ULL;
    }
    uint64_t z = (gMaskRngState += 0x9e3779b97f4a7c15ULL);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return (uint32_t)(z ^ (z >> 31));
}

static bool wsSendFrame(Conn *c, unsigned char opcode, const char *data, size_t n) {
    unsigned char hdr[14] = {(unsigned char)(0x80 | (opcode & 0x0F))}, mask[4];
    size_t h = 2;
    if (n < 126) hdr[1] = (unsigned char)(0x80 | n);
    else {
        int bytes = n <= 0xFFFF ? 2 : 8;
        hdr[1] = 0x80 | (bytes == 2 ? 126 : 127);
        for (int i = bytes - 1; i >= 0; i--) hdr[h++] = (unsigned char)((uint64_t)n >> (8 * i));
    }
    uint32_t m32 = nextWsMask();
    memcpy(mask, &m32, 4);
    memcpy(hdr + h, mask, 4); h += 4;
    char stackBuf[2048];
    char *frame = (h + n <= sizeof stackBuf) ? stackBuf : must(malloc(h + n));
    memcpy(frame, hdr, h);
    uint64_t m64 = (uint64_t)m32 | ((uint64_t)m32 << 32);
    size_t i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t v;
        memcpy(&v, data + i, 8);
        v ^= m64;
        memcpy(frame + h + i, &v, 8);
    }
    for (; i < n; i++) frame[h + i] = (char)(data[i] ^ mask[i & 3]);
    bool ok = connSend(c, frame, h + n);
    if (frame != stackBuf) free(frame);
    return ok;
}

static bool wsSend(Conn *c, const char *text, size_t n) { return wsSendFrame(c, 0x1, text, n); }

static bool wsRecv(Conn *c, Buf *msg) {
    msg->n = 0;
    int fragState = 0; // 0 = idle, 1 = fragmented text, 2 = fragmented binary
    for (;;) {
        unsigned char *h = (unsigned char *)connTake(c, 2);
        if (!h) return false;
        if (h[0] & 0x70) { setErr("CDP WebSocket set reserved RSV bits"); return false; }
        bool fin = (h[0] & 0x80) != 0;
        int op = h[0] & 0x0F;
        uint64_t rawLen = h[1] & 0x7F;
        if (h[1] & 0x80) { setErr("CDP WebSocket sent a masked frame"); return false; }
        uint64_t len = rawLen;
        if (rawLen >= 126) {
            int bytes = rawLen == 126 ? 2 : 8;
            if (!(h = (unsigned char *)connTake(c, (size_t)bytes))) return false;
            len = 0;
            for (int i = 0; i < bytes; i++) len = len << 8 | h[i];
            if ((rawLen == 126 && len < 126) || (rawLen == 127 && (len < 65536 || (len >> 63)))) {
                setErr("Invalid CDP WebSocket length encoding");
                return false;
            }
        }
        if (op != 0x0 && op != 0x1 && op != 0x2 && op != 0x8 && op != 0x9 && op != 0xA) {
            setErr("Unsupported CDP WebSocket opcode: %d", op);
            return false;
        }
        if (op >= 0x8 && (!fin || len > 125)) { setErr("Invalid CDP WebSocket control frame"); return false; }
        if ((op == 0x1 || op == 0x2) && fragState != 0) {
            setErr("Unexpected CDP WebSocket data frame during fragmented message");
            return false;
        }
        if (op == 0x0 && fragState == 0) {
            setErr("Unexpected CDP WebSocket continuation frame");
            return false;
        }
        size_t curUsed = (op == 0x0 && fragState == 1) ? msg->n : 0;
        if (len > MAX_MESSAGE_BYTES - curUsed) { setErr("CDP message too large"); return false; }
        char *data = connTake(c, (size_t)len);
        if (!data) return false;
        if (op == 0x8) { setErr("CDP WebSocket received close"); return false; }
        if (op == 0x9) {
            // Best-effort RFC 6455 Pong reply without discarding already-buffered frames if peer half-closed.
            if (!wsSendFrame(c, 0xA, data, (size_t)len)) gErr[0] = '\0';
            continue;
        }
        if (op == 0xA) continue;
        if (op == 0x1 || op == 0x2) {
            msg->n = 0;
            if (op == 0x1) {
                bufAdd(msg, data, (size_t)len);
                if (fin) return true;
                fragState = 1;
            } else {
                fragState = fin ? 0 : 2;
            }
        } else {
            if (fragState == 2) {
                if (fin) fragState = 0;
                continue;
            }
            bufAdd(msg, data, (size_t)len);
            if (fin) return true;
        }
    }
}

static bool parseInt(const char *s, long long *out);

static Buf gPipeCdpBuf;
static Buf gPipeEvalBuf;

// Sends one CDP command and returns its `result`, skipping events. `params` is JSON text.
static J *cdpCall(Conn *c, const char *method, const char *params, size_t paramsLen) {
    int id = ++c->nextId;
    bool useStatic = gPipeMode && pthread_main_np() != 0;
    Buf localB = {0};
    Buf *bp = useStatic ? &gPipeCdpBuf : &localB;
    bp->n = 0;
    bufFmt(bp, "{\"id\": %d, \"method\": \"%s\", \"params\": ", id, method);
    bufAdd(bp, params, paramsLen);
    bufStr(bp, "}");
    if (c->deadline > 0 && now() >= c->deadline) {
        if (!useStatic) free(bp->p);
        setErr("timed out");
        return NULL;
    }
    J *out = NULL;
    int dialogCount = 0;
    if (wsSend(c, bp->p, bp->n)) {
        while (wsRecv(c, bp)) {
            if (c->deadline > 0 && now() > c->deadline) { setErr("timed out"); out = NULL; break; }
            J *msg = jParse(bp->p, bp->n);
            if (!msg) break;
            J *mid = jGet(msg, "id");
            long long midVal = 0;
            if (!mid || mid->type != J_NUM || !parseInt(mid->s, &midVal) || midVal != id) {
                J *ev = jGet(msg, "method");
                if (ev && ev->type == J_STR && !strcmp(ev->s, "Page.javascriptDialogOpening") &&
                    strcmp(method, "Page.handleJavaScriptDialog") != 0) {
                    c->dismissedDialogs++;
                    J *prms = jGet(msg, "params");
                    const char *dt = jText(jGet(prms, "type"));
                    const char *dm = jText(jGet(prms, "message"));
                    snprintf(c->lastDialogType, sizeof c->lastDialogType, "%s", (dt && *dt) ? dt : "alert");
                    snprintf(c->lastDialogMsg, sizeof c->lastDialogMsg, "%s", dm ? dm : "");
                    int did = ++c->nextId;
                    char dmsg[128];
                    int dn = snprintf(dmsg, sizeof dmsg,
                                      "{\"id\": %d, \"method\": \"Page.handleJavaScriptDialog\", \"params\": {\"accept\": false}}",
                                      did);
                    if (dn > 0 && (size_t)dn < sizeof dmsg) (void)wsSend(c, dmsg, (size_t)dn);
                    if (++dialogCount > 3) {
                        setErr("JS dialog loop blocked %s after %d dismissed dialogs (action may have executed)", method, c->dismissedDialogs);
                        out = NULL;
                        break;
                    }
                }
                continue;
            }
            J *err = jGet(msg, "error");
            if (err) {
                Buf e = {0};
                jDump(&e, err, -1);
                setErr("CDP %s error: %s", method, e.p);
                free(e.p);
            } else {
                J *res = jGet(msg, "result");
                if (!res) {
                    setErr("CDP %s reply missing result and error", method);
                    out = NULL;
                } else {
                    if (!strcmp(method, "Page.enable")) c->pageEnabled = true;
                    out = res;
                }
            }
            break;
        }
    }
    if (useStatic) {
        if (bp->cap > (1u << 20)) { free(bp->p); *bp = (Buf){0}; }
    } else {
        free(bp->p);
    }
    if (out && c->deadline > 0 && now() > c->deadline) { setErr("timed out"); return NULL; }
    return out;
}

// Pipelines Page.enable once per page socket using a reserved non-colliding ID so Page.javascriptDialogOpening fires
// on plain click/fill/batch/press/eval/wait and --settle immediate with 0 extra RTTs and without perturbing c->nextId.
static void ensurePageEnabledPipelined(Conn *c) {
    if (!c || c->pageEnabled || c->fd < 0) return;
    c->pageEnabled = true;
    static const char msg[] = "{\"id\": 900000000, \"method\": \"Page.enable\", \"params\": {}}";
    (void)wsSend(c, msg, sizeof(msg) - 1);
}

static J *evalJs(Conn *c, const char *js, size_t n) {
    bool useStatic = gPipeMode && pthread_main_np() != 0;
    Buf localP = {0};
    Buf *pp = useStatic ? &gPipeEvalBuf : &localP;
    pp->n = 0;
    bufStr(pp, "{\"expression\": ");
    jsonString(pp, js, n);
    bufStr(pp, ", \"returnByValue\": true, \"awaitPromise\": true}");
    J *res = cdpCall(c, "Runtime.evaluate", pp->p, pp->n);
    if (useStatic) {
        if (pp->cap > (1u << 20)) { free(pp->p); *pp = (Buf){0}; }
    } else {
        free(pp->p);
    }
    if (!res) return NULL;
    J *ex = jGet(res, "exceptionDetails");
    if (ex) {
        J *desc = jGet(jGet(ex, "exception"), "description");
        setErr("JS exception: %s", jText(jTruthy(desc) ? desc : jGet(ex, "text")));
        return NULL;
    }
    J *v = jGet(jGet(res, "result"), "value");
    return v ? v : jNew(J_NULL);
}


// ---------------------------------------------------------------- files and the shared page runtime

static bool readFd(int fd, Buf *b) {
    for (;;) {
        if (b->n >= MAX_MESSAGE_BYTES) {
            char extra;
            ssize_t r;
            do r = read(fd, &extra, 1); while (r < 0 && errno == EINTR);
            if (r < 0) { setErrno(); free(b->p); *b = (Buf){0}; return false; }
            if (r == 0) { bufReserve(b, 1); b->p[b->n] = 0; return true; }
            setErr("Input exceeds maximum size");
            free(b->p); *b = (Buf){0};
            return false;
        }
        size_t rem = MAX_MESSAGE_BYTES - b->n;
        size_t chunk = rem < 65536 ? rem : 65536;
        bufReserve(b, chunk + 1);
        ssize_t r = read(fd, b->p + b->n, chunk);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) { setErrno(); free(b->p); *b = (Buf){0}; return false; }
        if (r == 0) { b->p[b->n] = 0; return true; }
        b->n += (size_t)r;
    }
}

static bool readFile(const char *path, Buf *b) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { setErrno(); return false; }
    bool ok = readFd(fd, b);
    close(fd);
    return ok;
}

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "dev"
#endif

static const char *shareDir(void) {
    const char *env = getenv("MAC_USE_SHARE_DIR");
    return env && *env ? env : DEFAULT_SHARE_DIR;
}

static const char *stateDir(char buf[PATH_MAX]) {
    const char *env = getenv("MAC_USE_STATE_DIR");
    if (env && *env) return env;
    const char *home = getenv("HOME");
    if (!home || !*home) {
        struct passwd *pw = getpwuid(getuid());
        if (pw && pw->pw_dir && *pw->pw_dir) home = pw->pw_dir;
    }
    if (home && *home) {
        int n = snprintf(buf, PATH_MAX, "%s/Library/Application Support/mac-use", home);
        if (n > 0 && (size_t)n < PATH_MAX) return buf;
    }
    setErr("Cannot determine state directory (set HOME or MAC_USE_STATE_DIR)");
    return NULL;
}

static Buf gRuntime;
static Buf gRuntimeCompact;
static Buf gRuntimeBootEscaped; // JSON-escaped inner bytes of: window.__sctlWantedBuild="...";\n<runtime>;\n
static bool gRuntimeOk;
static char gRuntimeBuild[32] = "v7-empty";

static void compactRuntimeJs(const Buf *src, Buf *dst) {
    bufReserve(dst, src->n + 1);
    const char *p = src->p, *end = src->p + src->n;
    bool inTemplate = false;
    while (p < end) {
        const char *nl = memchr(p, '\n', (size_t)(end - p));
        const char *lineEnd = nl ? nl : end;
        if (!inTemplate) {
            const char *s = p;
            while (s < lineEnd && (*s == ' ' || *s == '\t' || *s == '\r')) s++;
            if (s == lineEnd || (s + 1 < lineEnd && s[0] == '/' && s[1] == '/')) {
                p = nl ? nl + 1 : end;
                continue;
            }
            const char *e = lineEnd;
            while (e > s && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r')) e--;
            // Track backticks conservatively outside single/double quotes so multiline template literals stay untouched.
            char q = 0;
            for (const char *c = s; c < e; c++) {
                if (q) {
                    if (*c == '\\' && c + 1 < e) { c++; continue; }
                    if (*c == q) q = 0;
                } else {
                    if (*c == '\'' || *c == '"') q = *c;
                    else if (*c == '`') inTemplate = !inTemplate;
                    else if (*c == '/' && c + 1 < e && c[1] == '/') break;
                }
            }
            bufAdd(dst, s, (size_t)(e - s));
            if (nl) bufAdd(dst, "\n", 1);
        } else {
            for (const char *c = p; c < lineEnd; c++) {
                if (*c == '\\' && c + 1 < lineEnd) { c++; continue; }
                if (*c == '`') inTemplate = !inTemplate;
            }
            bufAdd(dst, p, (size_t)(lineEnd - p));
            if (nl) bufAdd(dst, "\n", 1);
        }
        p = nl ? nl + 1 : end;
    }
}

static void computeRuntimeBuild(void) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(gRuntime.p ? gRuntime.p : "", (CC_LONG)gRuntime.n, digest);
    snprintf(gRuntimeBuild, sizeof gRuntimeBuild, "v7-%02x%02x%02x%02x%02x%02x%02x%02x",
             digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7]);
}

static void buildRuntimeBootEscapedOnce(void) {
    compactRuntimeJs(&gRuntime, &gRuntimeCompact);
    Buf rawBoot = {0};
    bufReserve(&rawBoot, gRuntimeCompact.n + 64);
    bufFmt(&rawBoot, "window.__sctlWantedBuild=\"%s\";\n", gRuntimeBuild);
    bufAdd(&rawBoot, gRuntimeCompact.p, gRuntimeCompact.n);
    bufStr(&rawBoot, ";\n");
    Buf quoted = {0};
    jsonString(&quoted, rawBoot.p, rawBoot.n);
    free(rawBoot.p);
    if (quoted.n >= 2) bufAdd(&gRuntimeBootEscaped, quoted.p + 1, quoted.n - 2);
    free(quoted.p);
}

static void ensureRuntimeBootEscapedOnce(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, buildRuntimeBootEscapedOnce);
}

static J *evalJsPreEscapedRuntime(Conn *c, const Buf *tailCall, bool wrapRawRet) {
    ensureRuntimeBootEscapedOnce();
    Buf tail = {0};
    if (tailCall && tailCall->n > 0) {
        if (wrapRawRet) {
            bufStr(&tail, "(() => { window.__sctlRawRet = true; try { return ");
            bufAdd(&tail, tailCall->p, tailCall->n);
            bufStr(&tail, "; } finally { window.__sctlRawRet = false; } })()");
        } else {
            bufAdd(&tail, tailCall->p, tailCall->n);
        }
    }
    Buf tailQuoted = {0};
    jsonString(&tailQuoted, tail.p ? tail.p : "", tail.n);
    free(tail.p);
    Buf params = {0};
    bufReserve(&params, gRuntimeBootEscaped.n + tailQuoted.n + 64);
    bufStr(&params, "{\"expression\": \"");
    bufAdd(&params, gRuntimeBootEscaped.p, gRuntimeBootEscaped.n);
    if (tailQuoted.n >= 2) bufAdd(&params, tailQuoted.p + 1, tailQuoted.n - 2);
    bufStr(&params, "\", \"returnByValue\": true, \"awaitPromise\": true}");
    free(tailQuoted.p);
    J *res = cdpCall(c, "Runtime.evaluate", params.p, params.n);
    free(params.p);
    if (!res) return NULL;
    J *ex = jGet(res, "exceptionDetails");
    if (ex) {
        J *desc = jGet(jGet(ex, "exception"), "description");
        setErr("JS exception: %s", jText(jTruthy(desc) ? desc : jGet(ex, "text")));
        return NULL;
    }
    J *v = jGet(jGet(res, "result"), "value");
    return v ? v : jNew(J_NULL);
}

// Order: explicit override, the repository this binary was built in, the installed copy.
static void loadRuntimeOnce(void) {
    char exe[PATH_MAX], real[PATH_MAX], path[PATH_MAX + 64];
    uint32_t size = sizeof exe;
    const char *env = getenv("SAFARI_CTL_RUNTIME");
    if (env && *env && readFile(env, &gRuntime)) { gRuntimeOk = true; computeRuntimeBuild(); return; }
    if (!_NSGetExecutablePath(exe, &size) && realpath(exe, real)) {
        *strrchr(real, '/') = 0;
        snprintf(path, sizeof path, "%s/../src/safari-runtime.js", real);
        if (readFile(path, &gRuntime)) { gRuntimeOk = true; computeRuntimeBuild(); return; }
    }
    snprintf(path, sizeof path, "%s/safari-runtime.js", shareDir());
    gRuntimeOk = readFile(path, &gRuntime);
    if (gRuntimeOk) computeRuntimeBuild();
}

static bool ensureRuntimeLoadedOnce(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, loadRuntimeOnce);
    if (!gRuntimeOk) { setErr("safari-runtime.js not found"); return false; }
    return true;
}

static bool injectRuntime(Conn *c) {
    if (!ensureRuntimeLoadedOnce()) return false;
    return evalJsPreEscapedRuntime(c, NULL, false) != NULL;
}

// Single-RTT runtime call: executes in 1 CDP round-trip when the current runtime build is already present,
// and hot-upgrades/injects + executes in 1 combined round-trip on cold or stale pages.
// Sets window.__sctlRawRet=true so snapshot()/read() return plain JS objects directly via CDP returnByValue
// (eliminating V8 JSON.stringify + CDP double-escaping + C double-jParse).
static J *evalRuntimeOnConn(Conn *c, const Buf *call) {
    if (!ensureRuntimeLoadedOnce()) return NULL;
    Buf wrapped = {0};
    bufFmt(&wrapped, "(() => { if (!window.__sctl || window.__sctl.v !== 7 || window.__sctl.build !== \"%s\") return \"__SCTL_NEED_INIT__\"; window.__sctlRawRet = true; try { return ", gRuntimeBuild);
    bufAdd(&wrapped, call->p, call->n);
    bufStr(&wrapped, "; } finally { window.__sctlRawRet = false; } })()");
    J *raw = evalJs(c, wrapped.p, wrapped.n);
    free(wrapped.p);
    if (!raw) return NULL;
    if (jEq(raw, "__SCTL_NEED_INIT__")) {
        raw = evalJsPreEscapedRuntime(c, call, true);
    }
    return raw;
}

static bool setFastNetwork(Conn *c, bool enable) {
    // G6/C10: Restrict tracker blocks to known tracker script hosts (minimizing false-positive blocks on first-party docs/APIs).
    static const char *blocked =
        "{\"urls\":[\"*.png\",\"*.jpg\",\"*.jpeg\",\"*.gif\",\"*.webp\",\"*.svg\",\"*.ico\","
        "\"*.woff\",\"*.woff2\",\"*.ttf\",\"*.otf\",\"*.mp4\",\"*.webm\","
        "\"*://*.google-analytics.com/*\",\"*://google-analytics.com/*\","
        "\"*://*.googletagmanager.com/*\",\"*://googletagmanager.com/*\","
        "\"*://*.doubleclick.net/*\",\"*://*.segment.io/*\",\"*://cdn.segment.com/*\","
        "\"*://static.hotjar.com/*\",\"*://script.hotjar.com/*\"]}";
    if (enable) {
        return cdpCall(c, "Network.enable", "{}", 2) != NULL &&
               cdpCall(c, "Network.setBlockedURLs", blocked, strlen(blocked)) != NULL;
    }
    bool ok = cdpCall(c, "Network.setBlockedURLs", "{\"urls\":[]}", 11) != NULL;
    (void)cdpCall(c, "Network.disable", "{}", 2);
    return ok;
}

static const char *CHROME_SETTLE_ARM_JS =
    "(()=>{const w=window;"
    "try{if(w.parent&&w.parent!==w&&w.parent.document){if(w.parent.__sctlAct)w.parent.__sctlAct.inst(w);return;}}catch(x){}"
    "if(w.__sctlSettle){w.__sctlSettle.armed=false;try{w.__sctlSettle.o.disconnect();}catch(x){}}"
    "if(!w.__sctlAct){"
    "const a={internal:false,curC:null,mC:null,mK:0,mcGen:0,wid:0};"
    "const isPoll=(ch,s,n)=>{if(!ch)return false;const el=n-s.mt;return (el>350&&ch.w>=8)||(el>650&&ch.w>=4);};"
    "const isNetPoll=(ch,s,n)=>Boolean(ch&&ch.pol&&ch.nt>=3&&isPoll(ch,s,n));"
    "const bumpNT=(ch)=>{if(ch&&ch.nlw!==ch.w){ch.nlw=ch.w;ch.nt++;}};"
    "let mcP=null;try{const mc=new w.MessageChannel();mc.port1.onmessage=()=>{if(a.mC&&a.mC._g===a.mcGen){a.mC=null;a.mK=0;}};mcP=mc.port2;}catch(x){}"
    "const setMC=(c)=>{if(!c)return;const g=++a.mcGen;c._g=g;a.mC=c;a.mK=0;if(mcP)mcP.postMessage(0);"
    "else Promise.resolve().then(()=>Promise.resolve().then(()=>Promise.resolve().then(()=>{if(a.mC===c&&a.mcGen===g){a.mC=null;a.mK=0;}})));};"
    "const purgeW=(pfx)=>{const s=w.__sctlSettle;if(!s||!pfx)return;"
    "s.tids.forEach((v,k)=>{if(k.startsWith(pfx)){s.tids.delete(k);v.p=Math.max(0,v.p-1);}});"
    "const c=s.wn.get(pfx)||0;if(c>0){s.net=Math.max(0,s.net-c);s.wn.delete(pfx);}s.cw.delete(pfx);};"
    "a.purgeW=purgeW;"
    "const bumpMsg=()=>{const s=w.__sctlSettle;if(!s||!s.armed||s.mg)return;const ch=a.curC||a.mC;"
    "if(isPoll(ch,s,performance.now()))return;s.mg=true;s.quiet=Math.max(s.quiet,100);s.t=performance.now();};"
    "const trackNet=(p,st,ch,pfx,lp)=>{if(!st||!st.armed)return p;"
    "const pol=lp!==undefined?lp:isNetPoll(ch,st,performance.now());if(!pol){st.net++;if(pfx)st.wn.set(pfx,(st.wn.get(pfx)||0)+1);}let d=false;"
    "const dec=()=>{if(d)return;d=true;if(!pol){if(!pfx||st.wn.has(pfx)){st.net=Math.max(0,st.net-1);if(pfx)st.wn.set(pfx,Math.max(0,(st.wn.get(pfx)||0)-1));}"
    "const n=performance.now();if(!(lp!==undefined?lp:isNetPoll(ch,st,n)))st.t=n;}if(ch)setMC(ch);};"
    "if(p&&typeof p.then==='function')p.then(dec,dec);else dec();return p;};"
    "a.inst=(tw)=>{if(!tw||tw.__sctlInst)return;tw.__sctlInst=true;if(!tw.__sctlId)tw.__sctlId=++a.wid;"
    "const pfx=tw===w?'':(tw.__sctlId+':');const rcv=(t)=>(t==null||t===w)?tw:t;"
    "if(tw===w){tw.addEventListener('beforeunload',()=>{w.__sctlLeaving=true;});tw.addEventListener('pageshow',(ev)=>{if(ev&&ev.persisted)w.__sctlLeaving=false;});}"
    "else{tw.addEventListener('pagehide',()=>purgeW(pfx));if(w.__sctlSettle)w.__sctlSettle.cw.set(pfx,tw);}"
    "tw.addEventListener('click',(ev)=>{const s=w.__sctlSettle;if(!s||!s.armed)return;"
    "const path=ev.composedPath?ev.composedPath():[ev.target];let lnk=null,btn=null;"
    "for(let i=0;i<path.length;i++){const el=path[i];if(!el||(!el.localName&&!el.tagName))continue;const g=(el.localName||el.tagName||'').toLowerCase();"
    "if(!lnk&&(g==='a'||g==='area')&&el.getAttribute&&el.getAttribute('href')){lnk=el;break;}"
    "if(!btn&&(g==='button'||(g==='input'&&el.type!=='text'&&el.type!=='email'&&el.type!=='password')||(el.getAttribute&&el.getAttribute('role')==='button')))btn=el;}"
    "if(lnk){const hr=lnk.getAttribute('href')||'';"
    "Promise.resolve().then(()=>{if(!s.armed)return;if(ev.defaultPrevented)s.quiet=Math.max(s.quiet,100);"
    "else if(hr&&!hr.startsWith('#')&&!hr.startsWith('javascript:')&&lnk.target!=='_blank'){if(tw===w||lnk.target==='_top'||lnk.target==='_parent')s.nav=true;else s.quiet=Math.max(s.quiet,100);}});}"
    "else if(btn){const mc0=s.mc;Promise.resolve().then(()=>Promise.resolve().then(()=>Promise.resolve().then(()=>{if(s.armed&&s.o&&s.o.takeRecords&&s.hasMut&&s.hasMut(s.o.takeRecords())&&s.touch)s.touch();if(s.armed&&s.mc===mc0&&s.net===0&&s.tids.size===0)s.quiet=Math.max(s.quiet,100);})));}},true);"
    "tw.addEventListener('submit',(ev)=>{const s=w.__sctlSettle;if(s&&s.armed)"
    "Promise.resolve().then(()=>{if(!ev.defaultPrevented&&s.armed){if(tw===w)s.nav=true;else s.quiet=Math.max(s.quiet,100);}});},true);"
    "const WP=tw.WebSocket&&tw.WebSocket.prototype;if(WP&&typeof WP.send==='function'){const ows=WP.send;try{WP.send=function(){bumpMsg();return ows.apply(this,arguments);};}catch(x){}}"
    "const KP=tw.Worker&&tw.Worker.prototype;if(KP&&typeof KP.postMessage==='function'){const owp=KP.postMessage;try{KP.postMessage=function(){bumpMsg();return owp.apply(this,arguments);};}catch(x){}}"
    "const of=tw.fetch;if(typeof of==='function'){try{tw.fetch=function(){"
    "const s=w.__sctlSettle;if(!s||!s.armed)return of.apply(rcv(this),arguments);"
    "const ch=a.curC||a.mC;bumpNT(ch);const pol=isNetPoll(ch,s,performance.now());"
    "if(!pol){s.net++;if(pfx)s.wn.set(pfx,(s.wn.get(pfx)||0)+1);}let d=false;"
    "const dec=()=>{if(d)return;d=true;if(!pol){if(!pfx||s.wn.has(pfx)){s.net=Math.max(0,s.net-1);if(pfx)s.wn.set(pfx,Math.max(0,(s.wn.get(pfx)||0)-1));}"
    "const n=performance.now();if(!isNetPoll(ch,s,n))s.t=n;}if(ch)setMC(ch);};"
    "try{const p=of.apply(rcv(this),arguments);if(p&&typeof p.then==='function')p.then((r)=>{try{if(r&&r.body){r.body.__sctlS=s;r.body.__sctlC=ch;r.body.__sctlP=pfx;r.body.__sctlPol=pol;}}catch(x){}dec();},dec);else dec();return p;}catch(e){dec();throw e;}};}catch(x){}}"
    "const RP=tw.Response&&tw.Response.prototype;if(RP){const bm=['text','json','arrayBuffer','blob','formData','bytes'];"
    "for(let i=0;i<bm.length;i++){const m=bm[i],om=RP[m];if(typeof om==='function'){try{RP[m]=function(){"
    "const s=w.__sctlSettle;if(!s||!s.armed)return om.apply(this,arguments);const b=this&&this.body,ch=(b&&b.__sctlC)||a.curC||a.mC,bp=(b&&b.__sctlP)||pfx,lp=b?b.__sctlPol:undefined;return trackNet(om.apply(this,arguments),s,ch,bp,lp);};}catch(x){}}}"
    "const ocl=RP.clone;if(typeof ocl==='function'){try{RP.clone=function(){const b0=this&&this.body,st=b0&&b0.__sctlS,ch=b0&&b0.__sctlC,bp=b0&&b0.__sctlP,lp=b0&&b0.__sctlPol;"
    "const r=ocl.apply(this,arguments);try{if(st){if(this&&this.body){this.body.__sctlS=st;this.body.__sctlC=ch;this.body.__sctlP=bp;this.body.__sctlPol=lp;}"
    "if(r&&r.body){r.body.__sctlS=st;r.body.__sctlC=ch;r.body.__sctlP=bp;r.body.__sctlPol=lp;}}}catch(x){}return r;};}catch(x){}}}"
    "const RS=tw.ReadableStream&&tw.ReadableStream.prototype;if(RS){"
    "if(typeof RS.getReader==='function'){const ogr=RS.getReader;try{RS.getReader=function(){"
    "const rd=ogr.apply(this,arguments);const st0=this&&this.__sctlS,st=(st0&&st0.armed)?st0:(st0?w.__sctlSettle:null),ch=this&&this.__sctlC,bp=this&&this.__sctlP,lp=this&&this.__sctlPol;"
    "if(st&&rd&&typeof rd.read==='function'){const ord=rd.read;rd.read=function(){return trackNet(ord.apply(this,arguments),st,ch,bp,lp);};}"
    "return rd;};}catch(x){}}"
    "if(typeof RS.pipeThrough==='function'){const opt=RS.pipeThrough;try{RS.pipeThrough=function(){"
    "const out=opt.apply(this,arguments);try{if(out&&this&&this.__sctlS){out.__sctlS=this.__sctlS;out.__sctlC=this.__sctlC;out.__sctlP=this.__sctlP;out.__sctlPol=this.__sctlPol;}}catch(x){}return out;};}catch(x){}}"
    "if(typeof RS.pipeTo==='function'){const op2=RS.pipeTo;try{RS.pipeTo=function(){"
    "const st0=this&&this.__sctlS,st=(st0&&st0.armed)?st0:(st0?w.__sctlSettle:null),ch=this&&this.__sctlC,bp=this&&this.__sctlP,lp=this&&this.__sctlPol;const p=op2.apply(this,arguments);return st?trackNet(p,st,ch,bp,lp):p;};}catch(x){}}"
    "const wrapIt=(m)=>{const oi=RS[m];if(typeof oi!=='function')return;try{RS[m]=function(){"
    "const it=oi.apply(this,arguments);const st0=this&&this.__sctlS,st=(st0&&st0.armed)?st0:(st0?w.__sctlSettle:null),ch=this&&this.__sctlC,bp=this&&this.__sctlP,lp=this&&this.__sctlPol;"
    "if(st&&it&&typeof it.next==='function'){const on=it.next;it.next=function(){return trackNet(on.apply(this,arguments),st,ch,bp,lp);};}"
    "return it;};}catch(x){}};if(typeof Symbol==='function'&&Symbol.asyncIterator)wrapIt(Symbol.asyncIterator);wrapIt('values');}"
    "const XP=tw.XMLHttpRequest&&tw.XMLHttpRequest.prototype;if(XP&&typeof XP.send==='function'){const os=XP.send;try{XP.send=function(){"
    "const s=w.__sctlSettle;if(!s||!s.armed)return os.apply(this,arguments);"
    "const ch=a.curC||a.mC;bumpNT(ch);const pol=isNetPoll(ch,s,performance.now());"
    "if(!pol){s.net++;if(pfx)s.wn.set(pfx,(s.wn.get(pfx)||0)+1);}let d=false;"
    "const dec=()=>{if(d)return;d=true;if(!pol){if(!pfx||s.wn.has(pfx)){s.net=Math.max(0,s.net-1);if(pfx)s.wn.set(pfx,Math.max(0,(s.wn.get(pfx)||0)-1));}"
    "const n=performance.now();if(!isNetPoll(ch,s,n))s.t=n;}};"
    "try{this.addEventListener('loadend',dec,{once:true});}catch(x){}try{return os.apply(this,arguments);}catch(e){dec();throw e;}};}catch(x){}}"
    "const ost=tw.setTimeout,oct=tw.clearTimeout,oci=tw.clearInterval;if(typeof ost==='function'&&typeof oct==='function'){try{"
    "tw.setTimeout=function(fn,dl){const s=w.__sctlSettle;const ms=Math.max(0,Number(dl)||0);"
    "if((tw===w&&a.internal)||!s||!s.armed||typeof fn!=='function'||ms>500)return ost.apply(rcv(this),arguments);"
    "const fnS=String(fn).slice(0,120),isNat=fnS.indexOf('[native code]')>=0,cur=a.curC||a.mC;"
    "let ch=null;"
    "if(cur&&(cur.fn===fn||(!isNat&&cur.fnS===fnS)))ch=cur;"
    "else if(!a.curC&&a.mC&&a.mC.nat&&isNat&&a.mK===0){ch=a.mC;a.mK=1;}"
    "else if(!cur){const fc=s.fnC.get(fn);if(fc&&fc.p===0)ch=fc;}"
    "const ex=[];for(let i=2;i<arguments.length;i++)ex.push(arguments[i]);"
    "const pCh=ch||(cur&&cur.pol?cur:null);"
    "if(isPoll(pCh,s,performance.now())){s.scan(document);if(isPoll(pCh,s,performance.now())){"
    "const passC=pCh,mp=Boolean(ch);return ost.call(rcv(this),()=>{if(mp)passC.pol=true;const n0=performance.now();if(n0-passC.lf>=20){passC.w++;passC.lf=n0;}"
    "const pc=a.curC;a.curC=passC;try{return fn.apply(tw,ex);}finally{a.curC=pc;setMC(passC);}},dl);}}"
    "if(!ch){ch={id:++s.cid,fn:fn,fnS:fnS,nat:isNat,w:0,lf:0,p:0,nt:0,nlw:-1,pol:false};s.cc.add(ch);if(!isNat)s.fnC.set(fn,ch);}else s.cc.add(ch);"
    "let tid=0,tk='';ch.p++;const wr=()=>{s.tids.delete(tk);ch.p=Math.max(0,ch.p-1);const n0=performance.now();if(n0-ch.lf>=20){ch.w++;ch.lf=n0;}"
    "const pc=a.curC;a.curC=ch;try{return fn.apply(tw,ex);}finally{a.curC=pc;setMC(ch);const n1=performance.now();if(!isPoll(ch,s,n1))s.t=n1;}};"
    "tid=ost.call(rcv(this),wr,dl);tk=pfx+tid;s.tids.set(tk,ch);return tid;};"
    "const clr=(orig)=>function(id){const s=w.__sctlSettle;if(s){const tk=pfx+id,c=s.tids.get(tk);if(c){s.tids.delete(tk);c.p=Math.max(0,c.p-1);s.t=performance.now();}}return orig.apply(rcv(this),arguments);};"
    "tw.clearTimeout=clr(oct);if(typeof oci==='function')tw.clearInterval=clr(oci);}catch(x){}}};"
    "a.inst(w);w.__sctlAct=a;}"
    "w.__sctlLeaving=false;"
    "const now0=performance.now(),s={h:location.href,t:now0,mt:now0,mc:0,quiet:20,cid:0,armed:true,nav:false,fresh:false,mg:false,net:0,tids:new Map(),wn:new Map(),cw:new Map(),cc:new Set(),fnC:new WeakMap()};"
    "const seen=new WeakSet(),touch=()=>{const n=performance.now();s.t=n;s.mt=n;s.mc++;s.cc.forEach((c)=>{c.w=0;c.lf=0;c.nt=0;c.nlw=-1;c.pol=false;});};"
    "const hasMut=(rs)=>{if(!rs||!rs.length)return false;const aF=new Map(),cF=new Map();for(let i=0;i<rs.length;i++){const r=rs[i];if(r.type==='childList')return true;if(r.type==='attributes'){let m=aF.get(r.target);if(!m){m=new Map();aF.set(r.target,m);}if(!m.has(r.attributeName))m.set(r.attributeName,r.oldValue);}else if(r.type==='characterData'){if(!cF.has(r.target))cF.set(r.target,r.oldValue);}}let chg=false;aF.forEach((m,el)=>{if(chg)return;m.forEach((ov,at)=>{if(!chg&&(!el||!el.getAttribute||el.getAttribute(at)!==ov))chg=true;});});if(chg)return true;cF.forEach((ov,nd)=>{if(!chg&&(!nd||nd.nodeValue!==ov))chg=true;});return chg;};"
    "s.touch=touch;s.hasMut=hasMut;s.o=new MutationObserver((rs)=>{if(hasMut(rs))touch();});"
    "s.scan=(r)=>{if(!r)return;if(!seen.has(r)){seen.add(r);touch();try{s.o.observe(r,{subtree:true,childList:true,characterData:true,characterDataOldValue:true,attributes:true,attributeOldValue:true,"
    "attributeFilter:['class','hidden','disabled','open','role','href','src','value','type','required','placeholder','title','alt','label','contenteditable',"
    "'aria-label','aria-labelledby','aria-hidden','aria-expanded','aria-busy','aria-disabled','aria-required','aria-checked','aria-selected','checked','selected','id','name','for','autocomplete']});}catch(x){}}"
    "if(r.readyState&&r.readyState!=='complete')touch();"
    "const all=r.querySelectorAll?r.querySelectorAll('*'):[];for(let i=0;i<all.length;i++){const e=all[i];let c=e.shadowRoot;"
    "if(e.localName==='iframe'){try{c=e.contentDocument;if(c&&e.contentWindow){w.__sctlAct.inst(e.contentWindow);if(e.contentWindow.__sctlId)s.cw.set(e.contentWindow.__sctlId+':',e.contentWindow);}}catch(x){}}if(c)s.scan(c);}"
    "if(r===document){s.cw.forEach((cw,kp)=>{let gone=false;try{gone=cw.closed||!cw.parent||cw.parent===cw;}catch(x){gone=true;}if(gone)w.__sctlAct.purgeW(kp);});}};"
    "w.__sctlSettle=s;s.scan(document);w.__sctlAct.internal=true;setTimeout(()=>{s.armed=false;try{s.o.disconnect();}catch(x){}},30000);w.__sctlAct.internal=false;})();";

static char *addSettleOnNewDoc(Conn *c) {
    Buf p = {0};
    bufStr(&p, "{\"source\": ");
    jsonString(&p, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
    bufStr(&p, "}");
    J *res = cdpCall(c, "Page.addScriptToEvaluateOnNewDocument", p.p, p.n);
    free(p.p);
    J *id = res ? jGet(res, "identifier") : NULL;
    return (id && id->type == J_STR && id->n > 0) ? strdup(id->s) : NULL;
}

static void removeSettleOnNewDoc(Conn *c, char *id) {
    if (!id) return;
    Buf p = {0};
    bufStr(&p, "{\"identifier\": ");
    jsonString(&p, id, strlen(id));
    bufStr(&p, "}");
    (void)cdpCall(c, "Page.removeScriptToEvaluateOnNewDocument", p.p, p.n);
    free(p.p);
    free(id);
}

static bool connIsDead(const Conn *c) {
    if (c->fd < 0) return true;
    struct pollfd pfd = { .fd = c->fd, .events = POLLIN | POLLHUP | POLLERR, .revents = 0 };
    int pr = poll(&pfd, 1, 0);
    if (pr < 0) return errno != EINTR;
    if (pr == 0) return false;
    if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) return true;
    if (pfd.revents & POLLIN) {
        char b;
        ssize_t r = recv(c->fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
        if (r == 0) return true;
        if (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return true;
    }
    return false;
}

static bool waitChromeSettle(Conn *c, double maxSec) {
    if (maxSec <= 0) return false;
    Buf expr = {0};
    bufStr(&expr, "(()=>{const w=window;if(w.__sctlLeaving||document.readyState!=='complete')return false;"
                  "const s=w.__sctlSettle,n=performance.now();if(!s||!s.armed){");
    bufStr(&expr, CHROME_SETTLE_ARM_JS);
    bufStr(&expr, "if(w.__sctlSettle)w.__sctlSettle.fresh=true;return false;}"
                  "if(s.h!==location.href){s.h=location.href;s.t=n;s.quiet=Math.max(s.quiet||20,100);}"
                  "s.scan(document);"
                  "if(s.net>0||(s.tids&&s.tids.size>0))return false;"
                  "const q=Math.max(s.quiet||20,s.nav?250:(s.fresh?90:20));"
                  "if(n-s.t<q)return false;"
                  "const ok=performance.now()-s.t>=q;if(ok){s.armed=false;try{s.o.disconnect();}catch(x){}}return ok;})()");
    double tStart = now();
    double prevDl = c->deadline;
    double deadline = tStart + maxSec;
    if (prevDl > 0 && prevDl < deadline) deadline = prevDl;
    c->deadline = deadline;
    bool settled = false;
    while (now() < deadline) {
        double rem = deadline - now();
        if (rem <= 0) break;
        connSetTimeout(c, rem);
        Mark m = arenaMark();
        J *v = evalJs(c, expr.p, expr.n);
        bool ok = v && v->type == J_TRUE;
        bool dead = !v && connIsDead(c);
        arenaReset(m);
        if (now() > deadline) break;
        if (ok) { settled = true; break; }
        if (dead) break;
        nap((now() - tStart) < 0.12 ? 0.005 : 0.015);
    }
    c->deadline = prevDl;
    free(expr.p);
    return settled;
}

typedef enum { SETTLE_ADAPTIVE = 0, SETTLE_IMMEDIATE = 1 } SettleMode;

static bool parseSettleMode(const char *s, SettleMode *out) {
    if (!s || !strcmp(s, "adaptive")) { *out = SETTLE_ADAPTIVE; return true; }
    if (!strcmp(s, "immediate")) { *out = SETTLE_IMMEDIATE; return true; }
    setErr("--settle must be 'immediate' or 'adaptive', got \"%s\"", s);
    return false;
}

static long long msSince(double t0);

// Event-driven text wait (MutationObserver + open Shadow DOM / accessible iframe walk + 25 ms safety interval).
// Survives cross-document navigation context destruction by retrying on the new document until `deadline`.
static bool waitChromeUntilText(Conn *c, const char *needle, double deadline, long long *waitedMsOut, bool *desyncOut) {
    double tStart = now();
    if (waitedMsOut) *waitedMsOut = 0;
    if (desyncOut) *desyncOut = false;
    double prevDl = c->deadline;
    if (prevDl > 0 && prevDl < deadline) deadline = prevDl;
    bool matched = false;
    while (now() < deadline) {
        double rem = deadline - now();
        if (rem <= 0) break;
        long long remMs = (long long)(rem * 1000.0);
        if (remMs < 1) remMs = 1;
        Buf js = {0};
        bufStr(&js, "new Promise((resolve) => { const needle = ");
        jsonString(&js, needle, strlen(needle));
        bufFmt(&js, "; const remMs = %lld; ", remMs);
        bufStr(&js, "const t0 = performance.now();"
                    "const BLOCK = /^(ADDRESS|ARTICLE|ASIDE|BLOCKQUOTE|BR|DD|DIV|DL|DT|FIELDSET|FIGCAPTION|FIGURE|FOOTER|FORM|H1|H2|H3|H4|H5|H6|HEADER|HR|LI|MAIN|NAV|OL|P|PRE|SECTION|TABLE|TD|TH|TR|UL)$/;"
                    "const applyTransform = (s, tt) => {"
                    "  if (tt === 'uppercase') return s.toUpperCase();"
                    "  if (tt === 'lowercase') return s.toLowerCase();"
                    "  if (tt === 'capitalize') return s.replace(/(^|[\\s\\u00A0-])(\\S)/g, (m, a, b) => a + b.toUpperCase());"
                    "  return s;"
                    "};"
                    "const collectRendered = (root) => {"
                    "  if (!root) return '';"
                    "  const chunks = [];"
                    "  let lastPre = false;"
                    "  const pushNewline = () => {"
                    "    if (!lastPre && chunks.length > 0) chunks[chunks.length - 1] = chunks[chunks.length - 1].replace(/[ \\t]+$/, '');"
                    "    chunks.push('\\n');"
                    "    lastPre = false;"
                    "  };"
                    "  const seen = typeof WeakSet === 'function' ? new WeakSet() : null;"
                    "  const walk = (node, depth, wsMode, visHidden, textTransform) => {"
                    "    if (!node || depth > 24) return;"
                    "    if (node.nodeType === 3) {"
                    "      if (visHidden || !node.nodeValue) return;"
                    "      let v = applyTransform(node.nodeValue, textTransform);"
                    "      if (wsMode === 0) {"
                    "        v = v.replace(/[ \\t\\r\\n\\f]+/g, ' ');"
                    "        const prev = chunks.length > 0 ? chunks[chunks.length - 1] : '';"
                    "        if (chunks.length === 0 || /[ \\n]$/.test(prev)) v = v.replace(/^ /, '');"
                    "        if (!v) return;"
                    "      } else if (wsMode === 1) {"
                    "        v = v.replace(/\\r\\n?/g, '\\n').replace(/[ \\t\\f]+/g, ' ').replace(/ ?\\n ?/g, '\\n');"
                    "        if (v.charCodeAt(0) === 10 && !lastPre && chunks.length > 0) chunks[chunks.length - 1] = chunks[chunks.length - 1].replace(/[ \\t]+$/, '');"
                    "        const prev = chunks.length > 0 ? chunks[chunks.length - 1] : '';"
                    "        if (chunks.length === 0 || /[ \\n]$/.test(prev)) v = v.replace(/^ /, '');"
                    "        if (!v) return;"
                    "      }"
                    "      chunks.push(v);"
                    "      lastPre = (wsMode === 2);"
                    "      return;"
                    "    }"
                    "    if (node.nodeType !== 1) return;"
                    "    if (seen) { if (seen.has(node)) return; seen.add(node); }"
                    "    const tag = (node.tagName || '').toUpperCase();"
                    "    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE' || tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'OPTION') return;"
                    "    if (node.hidden || (tag === 'DIALOG' && !node.open)) return;"
                    "    const win = (node.ownerDocument && node.ownerDocument.defaultView) || window;"
                    "    let nextWsMode = wsMode;"
                    "    let nextVisHidden = Boolean(visHidden);"
                    "    let nextTransform = textTransform;"
                    "    let computedDisp = '';"
                    "    try {"
                    "      const st = win.getComputedStyle && win.getComputedStyle(node);"
                    "      if (st) {"
                    "        if (st.display === 'none' || parseFloat(st.opacity) === 0) return;"
                    "        computedDisp = st.display || '';"
                    "        if (st.visibility === 'hidden' || st.visibility === 'collapse') nextVisHidden = true;"
                    "        else if (st.visibility === 'visible') nextVisHidden = false;"
                    "        const ws = st.whiteSpace || '';"
                    "        nextWsMode = (ws === 'pre-line') ? 1 : ((ws === 'pre' || ws === 'pre-wrap' || ws === 'break-spaces') ? 2 : 0);"
                    "        nextTransform = st.textTransform || 'none';"
                    "      }"
                    "    } catch (e) {}"
                    "    if (tag === 'BR') { if (!nextVisHidden) pushNewline(); return; }"
                    "    const isBlk = computedDisp ? (!computedDisp.startsWith('inline') && computedDisp !== 'contents') : BLOCK.test(tag);"
                    "    if (!nextVisHidden && isBlk && chunks.length > 0 && !/\\n$/.test(chunks[chunks.length - 1])) pushNewline();"
                    "    if (tag === 'DETAILS' && !node.open) {"
                    "      const kids = node.children || [];"
                    "      for (let i = 0; i < kids.length; i++) {"
                    "        if ((kids[i].tagName || '').toUpperCase() === 'SUMMARY') { walk(kids[i], depth, nextWsMode, nextVisHidden, nextTransform); if (!nextVisHidden) pushNewline(); break; }"
                    "      }"
                    "      return;"
                    "    }"
                    "    if (tag === 'IFRAME') {"
                    "      if (nextVisHidden) return;"
                    "      try {"
                    "        const idoc = node.contentDocument;"
                    "        if (idoc && (idoc.body || idoc.documentElement)) {"
                    "          pushNewline();"
                    "          walk(idoc.body || idoc.documentElement, depth + 1, 0, false, 'none');"
                    "          pushNewline();"
                    "        }"
                    "      } catch (e) {}"
                    "      return;"
                    "    }"
                    "    if (node.shadowRoot) {"
                    "      const srKids = node.shadowRoot.childNodes;"
                    "      for (let i = 0; i < srKids.length; i++) walk(srKids[i], depth + 1, nextWsMode, nextVisHidden, nextTransform);"
                    "      if (!nextVisHidden && isBlk) pushNewline();"
                    "      return;"
                    "    }"
                    "    if (tag === 'SLOT' && typeof node.assignedNodes === 'function') {"
                    "      const assigned = node.assignedNodes({ flatten: true });"
                    "      if (assigned && assigned.length > 0) {"
                    "        for (let i = 0; i < assigned.length; i++) walk(assigned[i], depth, nextWsMode, nextVisHidden, nextTransform);"
                    "        return;"
                    "      }"
                    "    }"
                    "    const kids = node.childNodes;"
                    "    for (let i = 0; i < kids.length; i++) walk(kids[i], depth, nextWsMode, nextVisHidden, nextTransform);"
                    "    if (!nextVisHidden && isBlk) pushNewline();"
                    "  };"
                    "  walk(root.body || root.documentElement || root, 0, 0, false, 'none');"
                    "  return chunks.join('');"
                    "};"
                    "const hasText = () => collectRendered(document).indexOf(needle) !== -1;"
                    "if (hasText()) { resolve({matched: true, waitedMs: 0}); return; }"
                    "let done = false, obs = null, iv = 0, tm = 0;"
                    "const finish = (ok) => {"
                    "  if (done) return; done = true;"
                    "  if (tm) clearTimeout(tm); if (iv) clearInterval(iv);"
                    "  if (obs) { try { obs.disconnect(); } catch (e) {} }"
                    "  resolve({matched: ok, waitedMs: Math.round(performance.now() - t0)});"
                    "};"
                    "const check = () => { try { if (hasText()) finish(true); } catch (e) {} };"
                    "try {"
                    "  obs = new MutationObserver(check);"
                    "  const observeTree = (root) => {"
                    "    if (!root) return;"
                    "    const tgt = root.nodeType === 9 ? (root.documentElement || root) : root;"
                    "    if (tgt) { try { obs.observe(tgt, {subtree: true, childList: true, characterData: true}); } catch (e) {} }"
                    "    const all = root.querySelectorAll ? root.querySelectorAll('*') : [];"
                    "    for (let i = 0; i < all.length; i++) {"
                    "      if (all[i].shadowRoot) observeTree(all[i].shadowRoot);"
                    "      if (all[i].localName === 'iframe') { try { if (all[i].contentDocument) observeTree(all[i].contentDocument); } catch (e) {} }"
                    "    }"
                    "  };"
                    "  observeTree(document);"
                    "} catch (e) {}"
                    "iv = setInterval(check, 25);"
                    "tm = setTimeout(() => { check(); finish(false); }, Math.min(remMs, 2147483647));"
                    "})");
        c->deadline = deadline;
        connSetTimeout(c, rem);
        Mark m = arenaMark();
        J *v = evalJs(c, js.p, js.n);
        free(js.p);
        if (now() > deadline) {
            if (!v && desyncOut) *desyncOut = true;
            arenaReset(m);
            matched = false;
            break;
        }
        if (v && v->type == J_OBJ) {
            matched = jTruthy(jGet(v, "matched"));
            arenaReset(m);
            break;
        }
        bool dead = !v && connIsDead(c);
        arenaReset(m);
        if (dead || now() >= deadline) {
            if (!v && desyncOut) *desyncOut = true;
            break;
        }
        free(gErr); gErr = NULL;
        nap(0.015);
    }
    c->deadline = prevDl;
    if (waitedMsOut) *waitedMsOut = msSince(tStart);
    if (!matched) setErr("wait-until timed out waiting for \"%s\"", needle);
    return matched;
}

// Persistent warm CDP WebSocket pool + browser-level Target.setDiscoverTargets push cache used in `chrome-ctl pipe` mode.
#define PIPE_POOL_MAX 32
typedef struct {
    char *wsUrl;
    Conn conn;
    bool inUse;
} PipeSlot;

typedef struct {
    char *id;
    char *url;
    char *title;
    char *wsUrl;
} LiveTab;

static PipeSlot gPool[PIPE_POOL_MAX];
static Conn gBrowserConn = {.fd = -1};
static int gBrowserPort;
static bool gBrowserReady;
static bool gLiveDirty;
static LiveTab *gLiveTabs;
static int gLiveTabCount;
static int gLiveTabCap;

static void poolDropSlot(PipeSlot *s) {
    connClose(&s->conn);
    free(s->wsUrl);
    memset(s, 0, sizeof *s);
    s->conn.fd = -1;
}

static void liveTabsClear(void) {
    for (int i = 0; i < gLiveTabCount; i++) {
        free(gLiveTabs[i].id);
        free(gLiveTabs[i].url);
        free(gLiveTabs[i].title);
        free(gLiveTabs[i].wsUrl);
    }
    free(gLiveTabs);
    gLiveTabs = NULL;
    gLiveTabCount = 0;
    gLiveTabCap = 0;
    gLiveDirty = false;
}

static void liveTabsReserveOne(void) {
    if (gLiveTabCount < gLiveTabCap) return;
    int next = gLiveTabCap ? gLiveTabCap * 2 : 32;
    gLiveTabs = must(realloc(gLiveTabs, sizeof(LiveTab) * (size_t)next));
    gLiveTabCap = next;
}

static void browserReset(void) {
    connClose(&gBrowserConn);
    gBrowserPort = 0;
    gBrowserReady = false;
    liveTabsClear();
}

static void poolClearAll(void) {
    resetListSocket();
    free(gPipeCdpBuf.p); gPipeCdpBuf = (Buf){0};
    free(gPipeEvalBuf.p); gPipeEvalBuf = (Buf){0};
    for (int i = 0; i < PIPE_POOL_MAX; i++) {
        if (gPool[i].inUse) poolDropSlot(&gPool[i]);
    }
    browserReset();
}

static void poolDropByWs(const char *wsUrl) {
    if (!wsUrl) return;
    for (int i = 0; i < PIPE_POOL_MAX; i++) {
        if (gPool[i].inUse && !strcmp(gPool[i].wsUrl, wsUrl)) poolDropSlot(&gPool[i]);
    }
}

static void liveTabsSyncFromList(const J *tabs) {
    liveTabsClear();
    if (!tabs) return;
    for (J *t = tabs->first; t; t = t->next) {
        liveTabsReserveOne();
        LiveTab *lt = &gLiveTabs[gLiveTabCount++];
        lt->id = strdup(jText(jGet(t, "id")));
        lt->url = strdup(jText(jGet(t, "url")));
        lt->title = strdup(jText(jGet(t, "title")));
        lt->wsUrl = strdup(jText(jGet(t, "wsUrl")));
    }
}

static void browserApplyEvent(const J *msg, int port) {
    const char *method = jText(jGet(msg, "method"));
    J *params = jGet(msg, "params");
    if (!params || !*method) return;
    if (!strcmp(method, "Target.targetDestroyed")) {
        const char *tid = jText(jGet(params, "targetId"));
        if (!*tid) return;
        for (int i = 0; i < gLiveTabCount; i++) {
            if (!strcmp(gLiveTabs[i].id, tid)) {
                poolDropByWs(gLiveTabs[i].wsUrl);
                free(gLiveTabs[i].id);
                free(gLiveTabs[i].url);
                free(gLiveTabs[i].title);
                free(gLiveTabs[i].wsUrl);
                for (int k = i; k + 1 < gLiveTabCount; k++) gLiveTabs[k] = gLiveTabs[k + 1];
                gLiveTabCount--;
                break;
            }
        }
        return;
    }
    if (!strcmp(method, "Target.targetCreated") || !strcmp(method, "Target.targetInfoChanged")) {
        J *info = jGet(params, "targetInfo");
        if (!info || !jEq(jGet(info, "type"), "page")) return;
        const char *tid = jText(jGet(info, "targetId"));
        const char *url = jText(jGet(info, "url"));
        const char *title = jText(jGet(info, "title"));
        if (!*tid) return;
        for (int i = 0; i < gLiveTabCount; i++) {
            if (!strcmp(gLiveTabs[i].id, tid)) {
                free(gLiveTabs[i].url); gLiveTabs[i].url = strdup(url);
                free(gLiveTabs[i].title); gLiveTabs[i].title = strdup(title);
                return;
            }
        }
        liveTabsReserveOne();
        char ws[256];
        snprintf(ws, sizeof ws, "ws://127.0.0.1:%d/devtools/page/%s", port, tid);
        LiveTab *lt = &gLiveTabs[gLiveTabCount++];
        lt->id = strdup(tid);
        lt->url = strdup(url);
        lt->title = strdup(title);
        lt->wsUrl = strdup(ws);
    }
}

static bool connHasReadableData(const Conn *c) {
    if (c->fd < 0) return false;
    if (c->have > c->off) return true;
    struct pollfd pfd = { .fd = c->fd, .events = POLLIN | POLLHUP | POLLERR, .revents = 0 };
    int pr = poll(&pfd, 1, 0);
    return pr > 0 && (pfd.revents & (POLLIN | POLLHUP | POLLERR));
}

static bool browserDrainEventsDl(double deadline) {
    if (!gBrowserReady || gBrowserConn.fd < 0) return false;
    double rem = deadline > 0 ? (deadline - now()) : 0.25;
    if (deadline > 0 && rem <= 0) return false;
    gBrowserConn.deadline = deadline > 0 ? deadline : 0;
    connSetTimeout(&gBrowserConn, rem < 0.25 ? rem : 0.25);
    Buf msg = {0};
    while (connHasReadableData(&gBrowserConn)) {
        if (deadline > 0 && now() >= deadline) {
            free(msg.p);
            gBrowserConn.deadline = 0;
            return false;
        }
        if (gBrowserConn.have == gBrowserConn.off && connIsDead(&gBrowserConn)) {
            free(msg.p);
            browserReset();
            return false;
        }
        Mark m = arenaMark();
        bool ok = wsRecv(&gBrowserConn, &msg);
        if (ok) {
            J *ev = jParse(msg.p, msg.n);
            if (ev) browserApplyEvent(ev, gBrowserPort);
        }
        arenaReset(m);
        if (!ok) {
            free(msg.p);
            free(gErr); gErr = NULL;
            browserReset();
            return false;
        }
    }
    free(msg.p);
    gBrowserConn.deadline = 0;
    return true;
}

static J *listTabs(const Client *cl, const char *needle);
static void poolSyncTabs(const J *tabs);
static bool containsFold(const char *hay, const char *needle);

static bool browserEnsureReadyDl(const Client *cl, double deadline) {
    if (!gPipeMode) return false;
    if (gBrowserReady && gBrowserPort == cl->port && !gLiveDirty) {
        if (browserDrainEventsDl(deadline)) return true;
        if (deadline > 0 && now() >= deadline) return false;
    }
    double dl = deadline > 0 ? deadline : (now() + cl->timeout);
    if (!gBrowserReady || gBrowserPort != cl->port || connIsDead(&gBrowserConn)) {
        browserReset();
        double rem = dl - now();
        if (rem <= 0) return false;
        Client stepCl = {cl->port, rem};
        Mark m = arenaMark();
        J *ver = httpJson(&stepCl, "GET", "/json/version", true);
        const char *bws = ver ? jText(jGet(ver, "webSocketDebuggerUrl")) : "";
        char *bwsCopy = *bws ? strdup(bws) : NULL;
        arenaReset(m);
        if (!bwsCopy) { free(gErr); gErr = NULL; return false; }
        rem = dl - now();
        bool opened = rem > 0 && wsOpenDl(&gBrowserConn, bwsCopy, rem, dl);
        free(bwsCopy);
        if (!opened) { free(gErr); gErr = NULL; return false; }
        int id = ++gBrowserConn.nextId;
        Buf req = {0};
        bufFmt(&req, "{\"id\":%d,\"method\":\"Target.setDiscoverTargets\",\"params\":{\"discover\":true}}", id);
        bool sent = wsSend(&gBrowserConn, req.p, req.n);
        free(req.p);
        if (!sent) { browserReset(); free(gErr); gErr = NULL; return false; }
        Buf frame = {0};
        bool acked = false;
        gBrowserConn.deadline = dl;
        while (wsRecv(&gBrowserConn, &frame)) {
            Mark fm = arenaMark();
            J *msg = jParse(frame.p, frame.n);
            if (msg) {
                J *mid = jGet(msg, "id");
                long long midVal = 0;
                if (mid && mid->type == J_NUM && parseInt(mid->s, &midVal) && midVal == id) {
                    acked = (jGet(msg, "error") == NULL);
                    arenaReset(fm);
                    break;
                }
                browserApplyEvent(msg, cl->port);
            }
            arenaReset(fm);
        }
        free(frame.p);
        gBrowserConn.deadline = 0;
        if (!acked) { browserReset(); free(gErr); gErr = NULL; return false; }
        gBrowserPort = cl->port;
        gBrowserReady = true;
        // Target.setDiscoverTargets pushes Target.targetCreated for every open page before acking.
        // Skip the extra /json/list HTTP round trip when non-positional callers already have all targets.
        if (gLiveTabCount > 0 && !gLiveDirty) return true;
    }
    // Seed exact /json/list ordering after dirtying open/close or when discovery yielded 0 tabs.
    double remSeed = dl - now();
    if (remSeed <= 0) return false;
    Client seedCl = {cl->port, remSeed};
    Mark sm = arenaMark();
    J *seed = listTabs(&seedCl, "");
    if (seed) {
        liveTabsSyncFromList(seed);
        poolSyncTabs(seed);
        gLiveDirty = false;
    }
    arenaReset(sm);
    if (!seed) { free(gErr); gErr = NULL; return false; }
    return true;
}

static J *liveTabsToJson(const char *needle) {
    J *out = jNew(J_ARR);
    for (int i = 0; i < gLiveTabCount; i++) {
        LiveTab *lt = &gLiveTabs[i];
        if (*needle && !containsFold(lt->url, needle) && !containsFold(lt->title, needle)) continue;
        J *t = jNew(J_OBJ);
        jSet(t, "window", jInt(1)); jSet(t, "tab", jInt(i + 1)); jSet(t, "active", jBool(i == 0));
        jSet(t, "url", jStr(lt->url));
        jSet(t, "title", jStr(lt->title));
        jSet(t, "id", jStr(lt->id));
        jSet(t, "wsUrl", jStr(lt->wsUrl));
        jPush(out, t);
    }
    return out;
}

static bool isPositionalTarget(const char *target) {
    if (!*target || !strcmp(target, "active")) return true;
    size_t w = strspn(target, "0123456789");
    size_t t = target[w] == ':' ? strspn(target + w + 1, "0123456789") : 0;
    return w > 0 && t > 0 && !target[w + 1 + t];
}

static void poolSyncTabs(const J *tabs) {
    if (!gPipeMode || !tabs) return;
    // Drop pooled sockets for tabs that are no longer open.
    for (int i = 0; i < PIPE_POOL_MAX; i++) {
        if (!gPool[i].inUse) continue;
        bool stillOpen = false;
        for (J *t = tabs->first; t; t = t->next) {
            if (!strcmp(gPool[i].wsUrl, jText(jGet(t, "wsUrl")))) {
                stillOpen = true;
                break;
            }
        }
        if (!stillOpen) poolDropSlot(&gPool[i]);
    }
}

static PipeSlot *poolFindByWs(const char *wsUrl) {
    for (int i = 0; i < PIPE_POOL_MAX; i++) {
        if (gPool[i].inUse && !strcmp(gPool[i].wsUrl, wsUrl)) return &gPool[i];
    }
    return NULL;
}

static PipeSlot *poolAttachPinnedDl(const J *tab, double timeout, double deadline, PipeSlot *const *pinned, int nPinned) {
    const char *wsUrl = jText(jGet(tab, "wsUrl"));
    double rem = deadline > 0 ? (deadline - now()) : timeout;
    if (deadline > 0 && rem <= 0) { setErr("timed out"); return NULL; }
    PipeSlot *s = poolFindByWs(wsUrl);
    if (s) {
        for (int k = 0; k < nPinned; k++) if (pinned[k] == s) return NULL;
        if (!connIsDead(&s->conn)) { connSetTimeout(&s->conn, rem); return s; }
        connClose(&s->conn);
        bool ok = deadline > 0 ? wsOpenDl(&s->conn, wsUrl, rem, deadline) : wsOpen(&s->conn, wsUrl, timeout);
        if (!ok) { poolDropSlot(s); return NULL; }
        s->conn.deadline = 0;
        return s;
    }
    int freeIdx = -1;
    for (int i = 0; i < PIPE_POOL_MAX; i++) if (!gPool[i].inUse) { freeIdx = i; break; }
    if (freeIdx < 0) {
        // Evict the first slot that is not pinned by the current multi-tab job.
        for (int i = 0; i < PIPE_POOL_MAX; i++) {
            bool isPinned = false;
            for (int k = 0; k < nPinned; k++) if (pinned[k] == &gPool[i]) { isPinned = true; break; }
            if (!isPinned) { freeIdx = i; break; }
        }
        if (freeIdx < 0) return NULL; // all 32 slots pinned by this job; caller falls back to a local connection
        poolDropSlot(&gPool[freeIdx]);
    }
    s = &gPool[freeIdx];
    memset(s, 0, sizeof *s);
    s->conn.fd = -1;
    bool ok = deadline > 0 ? wsOpenDl(&s->conn, wsUrl, rem, deadline) : wsOpen(&s->conn, wsUrl, timeout);
    if (!ok) return NULL;
    s->conn.deadline = 0;
    s->wsUrl = strdup(wsUrl);
    s->inUse = true;
    return s;
}

static PipeSlot *poolAttachPinned(const J *tab, double timeout, PipeSlot *const *pinned, int nPinned) {
    return poolAttachPinnedDl(tab, timeout, 0, pinned, nPinned);
}

static PipeSlot *poolAttachDl(const J *tab, double timeout, double deadline) {
    return poolAttachPinnedDl(tab, timeout, deadline, NULL, 0);
}

// ---------------------------------------------------------------- tabs

static bool hasNonAscii(const char *s) { for (; *s; s++) if (*s & 0x80) return true; return false; }

// Case-insensitive substring. Only a non-ASCII needle needs Unicode case rules, and thereby a locale.
static bool containsFold(const char *hay, const char *needle) {
    if (!hasNonAscii(needle)) return strcasestr(hay, needle) != NULL;
    static bool ready;
    if (!ready) { setlocale(LC_CTYPE, "en_US.UTF-8"); ready = true; }
    size_t hn = strlen(hay), nn = strlen(needle);
    for (size_t i = 0, step; i < hn; i += step) {
        size_t a = i, b = 0, ua, ub;
        while (a < hn && b < nn && towlower((wint_t)utf8Next(hay + a, hn - a, &ua)) == towlower((wint_t)utf8Next(needle + b, nn - b, &ub))) { a += ua; b += ub; }
        if (b >= nn) return true;
        utf8Next(hay + i, hn - i, &step);
    }
    return false;
}

static J *listTabs(const Client *cl, const char *needle) {
    J *raw = httpJson(cl, "GET", "/json/list", true);
    if (!raw) return NULL;
    if (raw->type != J_ARR) {
        setErr("Unexpected /json/list response (expected JSON array)");
        return NULL;
    }
    J *out = jNew(J_ARR);
    int idx = 0;
    for (J *p = raw->first; p; p = p->next) {
        J *ws = jGet(p, "webSocketDebuggerUrl"), *url = jGet(p, "url"), *title = jGet(p, "title"), *id = jGet(p, "id");
        if (!jEq(jGet(p, "type"), "page") || !*jText(ws)) continue;
        idx++;
        if (*needle && !containsFold(jText(url), needle) && !containsFold(jText(title), needle)) continue;
        J *t = jNew(J_OBJ);
        jSet(t, "window", jInt(1)); jSet(t, "tab", jInt(idx)); jSet(t, "active", jBool(idx == 1));
        jSet(t, "url", jCopyStr(url)); jSet(t, "title", jCopyStr(title));
        jSet(t, "id", jCopyStr(id)); jSet(t, "wsUrl", jCopy(ws));
        jPush(out, t);
    }
    return out;
}

static int countItems(const J *arr) { int n = 0; for (J *t = arr->first; t; t = t->next) n++; return n; }

static bool parseInt(const char *s, long long *out) {
    char *end;
    errno = 0;
    *out = strtoll(s, &end, 10);
    return end != s && !*end && !errno;
}

static J *pickTabFromList(const J *tabs, const char *target, int port) {
    if (!tabs) return NULL;
    if (!tabs->first) { setErr("No Chrome page tabs on 127.0.0.1:%d", port); return NULL; }
    // A pinned tab must never fall back to a URL/title after the tab closes.
    if (!strncmp(target, "id:", 3)) {
        J *hit = NULL;
        for (J *j = tabs->first; j; j = j->next) {
            if (!target[3] || strcmp(jText(jGet(j, "id")), target + 3)) continue;
            if (hit) { setErr("Duplicate Chrome tab ID"); return NULL; }
            hit = j;
        }
        if (!hit) setErr("Pinned Chrome tab not found");
        return hit;
    }
    if (!*target || !strcmp(target, "active")) return tabs->first;
    size_t w = strspn(target, "0123456789"), t = target[w] == ':' ? strspn(target + w + 1, "0123456789") : 0;
    if (w && t && !target[w + 1 + t]) {
        for (J *j = tabs->first; j; j = j->next)
            if (atoll(target) == atoll(jGet(j, "window")->s) && atoll(target + w + 1) == atoll(jGet(j, "tab")->s)) return j;
        setErr("Tab %s not found", target);
        return NULL;
    }
    for (J *j = tabs->first; j; j = j->next)
        if (!strcmp(jText(jGet(j, "id")), target)) return j;
    const char *fields[] = {"url", "title"};
    for (int f = 0; f < 2; f++) {
        J *hit = NULL;
        int hits = 0;
        for (J *j = tabs->first; j; j = j->next) if (containsFold(jText(jGet(j, fields[f])), target)) { hits++; hit = j; }
        if (hits == 1) return hit;
        if (hits > 1) {
            setErr("Multiple tabs match \"%s\" (%d)", target, hits);
            return NULL;
        }
    }
    setErr("No Chrome tab matching \"%s\"", target);
    return NULL;
}

static J *resolveTab(const Client *cl, const char *target) {
    return pickTabFromList(listTabs(cl, ""), target, cl->port);
}

static int pickLiveTabIndex(const char *target) {
    if (gLiveTabCount <= 0) return -1;
    if (!strncmp(target, "id:", 3)) {
        if (!target[3]) return -1;
        int hit = -1;
        for (int i = 0; i < gLiveTabCount; i++) {
            if (!strcmp(gLiveTabs[i].id, target + 3)) {
                if (hit >= 0) return -1;
                hit = i;
            }
        }
        return hit;
    }
    if (!*target || !strcmp(target, "active")) return 0;
    size_t w = strspn(target, "0123456789"), t = target[w] == ':' ? strspn(target + w + 1, "0123456789") : 0;
    if (w && t && !target[w + 1 + t]) {
        if (atoll(target) != 1) return -1;
        long long idx = atoll(target + w + 1);
        return (idx >= 1 && idx <= gLiveTabCount) ? (int)(idx - 1) : -1;
    }
    for (int i = 0; i < gLiveTabCount; i++) {
        if (!strcmp(gLiveTabs[i].id, target)) return i;
    }
    int hit = -1, hits = 0;
    for (int i = 0; i < gLiveTabCount; i++) {
        if (containsFold(gLiveTabs[i].url, target)) { hits++; hit = i; }
    }
    if (hits == 1) return hit;
    if (hits > 1) return -1;
    hit = -1; hits = 0;
    for (int i = 0; i < gLiveTabCount; i++) {
        if (containsFold(gLiveTabs[i].title, target)) { hits++; hit = i; }
    }
    return hits == 1 ? hit : -1;
}

static J *liveTabToJsonOne(int i) {
    LiveTab *lt = &gLiveTabs[i];
    J *t = jNew(J_OBJ);
    jSet(t, "window", jInt(1)); jSet(t, "tab", jInt(i + 1)); jSet(t, "active", jBool(i == 0));
    jSet(t, "url", jStr(lt->url));
    jSet(t, "title", jStr(lt->title));
    jSet(t, "id", jStr(lt->id));
    jSet(t, "wsUrl", jStr(lt->wsUrl));
    return t;
}

static J *openTabDl(const Client *cl, const char *target, Conn *c, bool *borrowedOut, bool needTabIndex, double deadline) {
    *c = (Conn){.fd = -1};
    if (borrowedOut) *borrowedOut = false;
    J *tab = NULL;
    // Fast path in pipe mode: resolve explicit targets (URL/title substring, target ID, or single-tab active)
    // from the browser-WS Target.setDiscoverTargets live table with zero HTTP /json/list round-trips
    // whenever stdout does not expose positional window/tab indices.
    if (gPipeMode && !needTabIndex && browserEnsureReadyDl(cl, deadline) && (!isPositionalTarget(target) || gLiveTabCount == 1)) {
        int li = pickLiveTabIndex(target);
        if (li >= 0) tab = liveTabToJsonOne(li);
    }
    if (!tab) {
        double rem = deadline > 0 ? (deadline - now()) : cl->timeout;
        if (deadline > 0 && rem <= 0) { setErr("timed out"); return NULL; }
        Client listCl = {cl->port, rem};
        J *tabs = listTabs(&listCl, "");
        if (!tabs) return NULL;
        if (gPipeMode) {
            poolSyncTabs(tabs);
            if (gBrowserReady && gBrowserPort == cl->port) liveTabsSyncFromList(tabs);
        }
        tab = pickTabFromList(tabs, target, cl->port);
        if (!tab) return NULL;
    }
    if (gPipeMode) {
        double rem = deadline > 0 ? (deadline - now()) : cl->timeout;
        PipeSlot *slot = poolAttachDl(tab, rem, deadline);
        if (!slot) return NULL;
        *c = slot->conn;
        if (borrowedOut) *borrowedOut = true;
        return tab;
    }
    double remWs = deadline > 0 ? (deadline - now()) : cl->timeout;
    if (deadline > 0 && remWs <= 0) { setErr("timed out"); return NULL; }
    bool opened = deadline > 0 ? wsOpenDl(c, jText(jGet(tab, "wsUrl")), remWs, deadline) : wsOpen(c, jText(jGet(tab, "wsUrl")), cl->timeout);
    if (opened && deadline > 0) c->deadline = 0;
    return opened ? tab : NULL;
}

static J *openTabEx(const Client *cl, const char *target, Conn *c, bool *borrowedOut, bool needTabIndex) {
    return openTabDl(cl, target, c, borrowedOut, needTabIndex, 0);
}

static J *openTab(const Client *cl, const char *target, Conn *c, bool *borrowedOut) {
    return openTabEx(cl, target, c, borrowedOut, false);
}

static void releaseTabConn(const J *tab, Conn *c, bool borrowed, bool ok) {
    if (!borrowed) {
        connClose(c);
        return;
    }
    PipeSlot *slot = tab ? poolFindByWs(jText(jGet(tab, "wsUrl"))) : NULL;
    if (slot) {
        slot->conn = *c;
        if (!ok) poolDropSlot(slot);
    } else if (!ok) {
        connClose(c);
    }
}

// The page runtime answers with either a direct object (Chrome CDP fast path) or JSON in a string.
static J *pageJson(J *v) {
    if (!v) return NULL;
    if (v->type == J_OBJ) return v;
    if (v->type != J_STR) { setErr("Unexpected reply from the page runtime"); return NULL; }
    return jParse(v->s, v->n);
}

static J *withTab(J *data, const J *tab) {
    if (!data) return NULL;
    if (data->type != J_OBJ) { setErr("Unexpected reply from the page runtime"); return NULL; }
    jSet(data, "window", jCopy(jGet(tab, "window")));
    return jSet(data, "tab", jCopy(jGet(tab, "tab")));
}

// Calls window.__sctl.<call> in the target tab in 1 CDP RTT (2 on cold/stale page).
// Resolves via authoritative /json/list when the caller requests `tabOut` for window/tab output.
static J *runtimeCallDl(const Client *cl, const char *target, const Buf *call, J **tabOut, bool enablePage, double deadline) {
    Conn c;
    bool borrowed = false;
    Client localCl = *cl;
    if (deadline > 0) {
        double rem = deadline - now();
        if (rem <= 0) { setErr("timed out"); return NULL; }
        localCl.timeout = rem;
    }
    J *tab = openTabDl(&localCl, target, &c, &borrowed, tabOut != NULL, deadline);
    if (!tab) return NULL;
    double prevDl = c.deadline;
    if (deadline > 0) {
        double rem = deadline - now();
        if (rem <= 0) {
            setErr("timed out");
            releaseTabConn(tab, &c, borrowed, !connIsDead(&c));
            return NULL;
        }
        c.deadline = deadline;
        connSetTimeout(&c, rem);
    }
    clearDismissedDialogs(&c);
    if (enablePage) ensurePageEnabledPipelined(&c);
    J *out = pageJson(evalRuntimeOnConn(&c, call));
    attachDismissedDialogs(&c, out);
    c.deadline = prevDl;
    if (out && deadline > 0) connSetTimeout(&c, cl->timeout);
    releaseTabConn(tab, &c, borrowed, out != NULL);
    if (tabOut) *tabOut = tab;
    return out;
}

static J *runtimeCallEx(const Client *cl, const char *target, const Buf *call, J **tabOut, bool enablePage) {
    return runtimeCallDl(cl, target, call, tabOut, enablePage, 0);
}

static void enforceRequestedSnapshot(J *out) {
    if (!out || !jTruthy(jGet(out, "ok"))) return;
    J *se = jGet(out, "snapshotError");
    J *sn = jGet(out, "snapshot");
    J *snOk = (sn && sn->type == J_OBJ) ? jGet(sn, "ok") : NULL;
    if ((se && se->type == J_STR && se->n > 0) || !sn || sn->type == J_NULL || (snOk && snOk->type == J_FALSE)) {
        const char *msg = (se && se->type == J_STR && se->n > 0)
            ? se->s
            : (snOk && snOk->type == J_FALSE && jText(jGet(sn, "error"))[0]
                ? jText(jGet(sn, "error"))
                : "Snapshot failed after action");
        jSet(out, "ok", jBool(false));
        jSet(out, "error", jStr(msg));
    }
}

static void enforceRequestedRead(J *out) {
    if (!out || !jTruthy(jGet(out, "ok"))) return;
    J *re = jGet(out, "readError");
    J *rd = jGet(out, "read");
    J *rdOk = (rd && rd->type == J_OBJ) ? jGet(rd, "ok") : NULL;
    if ((re && re->type == J_STR && re->n > 0) || !rd || rd->type == J_NULL || (rdOk && rdOk->type == J_FALSE)) {
        const char *msg = (re && re->type == J_STR && re->n > 0)
            ? re->s
            : (rdOk && rdOk->type == J_FALSE && jText(jGet(rd, "error"))[0]
                ? jText(jGet(rd, "error"))
                : "Read failed after action");
        jSet(out, "ok", jBool(false));
        jSet(out, "error", jStr(msg));
    }
}

static bool jContainsNulStr(const J *v) {
    if (!v) return false;
    if (v->type == J_STR) return memchr(v->s, '\0', v->n) != NULL;
    if (v->type == J_OBJ || v->type == J_ARR) {
        for (J *c = v->first; c; c = c->next) {
            if (c->key && memchr(c->key, '\0', c->keyLen) != NULL) return true;
            if (jContainsNulStr(c)) return true;
        }
    }
    return false;
}

static bool chromeBatchHasMutating(const J *steps) {
    if (!steps || steps->type != J_ARR) return true;
    for (J *st = steps->first; st; st = st->next) {
        if (!jEq(jGet(st, "op"), "read") && !jEq(jGet(st, "op"), "snapshot")) return true;
    }
    return false;
}

// Executes a mutating action with explicit settle mode (immediate|adaptive) or wait-until text predicate,
// optionally followed by a snapshot. Callers require either `snapJs != NULL` or `waitUntil != NULL`.
// - SETTLE_IMMEDIATE (no waitUntil, with snapJs): 1 single CDP RTT (action + microtask flush + snapshot).
// - waitUntil != NULL: action -> event-driven MutationObserver wait (nav-resilient) -> optional snapshot.
// - SETTLE_ADAPTIVE (default, with snapJs): pre-armed settleArmJS + addSettleOnNewDoc -> waitChromeSettle -> snapshot.
static J *execActionWithSettleOnConn(
    Conn *c, double defaultTimeout, double deadline,
    const Buf *actionJs, const Buf *snapJs,
    SettleMode settleMode, const char *waitUntil,
    bool *connOkOut) {
    double prevDl = c->deadline;
    if (prevDl > 0 && prevDl < deadline) deadline = prevDl;
    bool connOk = true;
    J *out = NULL;
    double rem0 = deadline - now();
    if (rem0 <= 0) {
        setErr("timed out");
        connOk = false;
        goto done;
    }
    c->deadline = deadline;
    connSetTimeout(c, rem0);
    clearDismissedDialogs(c);
    ensurePageEnabledPipelined(c);

    if (!waitUntil && settleMode == SETTLE_IMMEDIATE) {
        Buf combo = {0};
        bufStr(&combo, "(async () => { const _p = (x) => typeof x === 'string' ? JSON.parse(x) : x; const act = _p(await (");
        bufAdd(&combo, actionJs->p, actionJs->n);
        bufStr(&combo, ")); if (!act || !act.ok) { if (act) { try { act.snapshot = _p(");
        bufAdd(&combo, snapJs->p, snapJs->n);
        bufStr(&combo, "); } catch (e) {} } return act; } await Promise.resolve(); act.settled = true; act.settleMs = 0; try { act.snapshot = _p(");
        bufAdd(&combo, snapJs->p, snapJs->n);
        bufStr(&combo, "); } catch (e) { act.snapshot = null; act.snapshotError = String(e); } return act; })()");
        out = pageJson(evalRuntimeOnConn(c, &combo));
        free(combo.p);
        if (!out) connOk = false;
        goto done;
    }

    if (waitUntil) {
        out = pageJson(evalRuntimeOnConn(c, actionJs));
        if (!out) { connOk = false; goto done; }
        if (!jTruthy(jGet(out, "ok"))) {
            if (snapJs && !connIsDead(c) && deadline - now() > 0.15) {
                connSetTimeout(c, deadline - now());
                J *snap = pageJson(evalRuntimeOnConn(c, snapJs));
                if (snap) jSet(out, "snapshot", snap);
                else { free(gErr); gErr = NULL; }
            }
            goto done;
        }
        long long waitedMs = 0;
        bool desync = false;
        bool matched = waitChromeUntilText(c, waitUntil, deadline, &waitedMs, &desync);
        bool priorUnverified = (jGet(out, "verified") && jGet(out, "verified")->type == J_FALSE);
        jSet(out, "waitUntilMatched", jBool(matched));
        if (!priorUnverified || !matched) jSet(out, "verified", jBool(matched));
        jSet(out, "settled", jBool(matched));
        jSet(out, "waitedMs", jInt(waitedMs));
        jSet(out, "settleMs", jInt(waitedMs));
        if (!matched) {
            jSet(out, "ok", jBool(false));
            jSet(out, "timeout", jBool(true));
            jSet(out, "error", jStr(gErr ? gErr : "wait-until timed out"));
            if (desync || connIsDead(c)) connOk = false;
            goto done;
        }
        if (snapJs) {
            double remSnap = deadline - now();
            if (remSnap <= 0) {
                jSet(out, "snapshot", jNew(J_NULL));
                jSet(out, "snapshotError", jStr("Snapshot timed out after wait-until"));
                connOk = false;
                goto done;
            }
            connSetTimeout(c, remSnap);
            J *snap = pageJson(evalRuntimeOnConn(c, snapJs));
            if (snap) jSet(out, "snapshot", snap);
            else {
                jSet(out, "snapshot", jNew(J_NULL));
                jSet(out, "snapshotError", jStr(gErr ? gErr : "Snapshot failed after wait-until"));
                connOk = false;
            }
        }
        goto done;
    }

    // Default SETTLE_ADAPTIVE path (snapJs != NULL). Page.enable was already pipelined above.
    char *settleScriptId = addSettleOnNewDoc(c);
    Buf armed = {0};
    bufStr(&armed, "(async () => { "); bufStr(&armed, CHROME_SETTLE_ARM_JS);
    bufStr(&armed, " return await ("); bufAdd(&armed, actionJs->p, actionJs->n); bufStr(&armed, "); })()");
    out = pageJson(evalRuntimeOnConn(c, &armed));
    free(armed.p);
    connOk = (out != NULL);
    if (out && jTruthy(jGet(out, "ok"))) {
        double tSettle = now();
        double rem = deadline - tSettle;
        double budget = rem < 2.0 ? rem : 2.0;
        bool settled = budget > 0 ? waitChromeSettle(c, budget) : false;
        double remSnap = deadline - now();
        if (remSnap > 0) {
            connSetTimeout(c, remSnap);
            removeSettleOnNewDoc(c, settleScriptId);
            settleScriptId = NULL;
        } else {
            free(settleScriptId);
            settleScriptId = NULL;
            connOk = false;
        }
        jSet(out, "settled", jBool(settled));
        jSet(out, "settleMs", jInt((long long)((now() - tSettle) * 1000)));
        if (remSnap <= 0) {
            jSet(out, "snapshot", jNew(J_NULL));
            jSet(out, "snapshotError", jStr("Snapshot timed out after action"));
        } else {
            J *snap = pageJson(evalRuntimeOnConn(c, snapJs));
            if (snap) jSet(out, "snapshot", snap);
            else {
                jSet(out, "snapshot", jNew(J_NULL));
                jSet(out, "snapshotError", jStr(gErr ? gErr : "Snapshot failed after action"));
                connOk = false;
            }
        }
    } else {
        if (settleScriptId) {
            double remSnap = deadline - now();
            if (remSnap > 0) {
                connSetTimeout(c, remSnap);
                removeSettleOnNewDoc(c, settleScriptId);
            } else {
                free(settleScriptId);
                connOk = false;
            }
        }
        if (out && snapJs && connOk && !connIsDead(c) && deadline - now() > 0.15) {
            connSetTimeout(c, deadline - now());
            J *snap = pageJson(evalRuntimeOnConn(c, snapJs));
            if (snap) jSet(out, "snapshot", snap);
            else { free(gErr); gErr = NULL; }
        }
    }
done:
    attachDismissedDialogs(c, out);
    c->deadline = prevDl;
    if (connOk) connSetTimeout(c, defaultTimeout);
    if (connOkOut) *connOkOut = connOk;
    return out;
}

static J *runtimeActionAndSnapshotEx(
    const Client *cl, const char *target, const Buf *actionJs, const Buf *snapJs,
    SettleMode settleMode, const char *waitUntil, double waitTimeoutSec, J **tabOut) {
    double tSec = waitTimeoutSec > 0 ? waitTimeoutSec : cl->timeout;
    double dl = now() + tSec;
    Client localCl = {cl->port, tSec};
    Conn c;
    bool borrowed = false;
    J *tab = openTabDl(&localCl, target, &c, &borrowed, tabOut != NULL, dl);
    if (!tab) return NULL;
    if (now() >= dl) {
        setErr("timed out");
        releaseTabConn(tab, &c, borrowed, !connIsDead(&c));
        return NULL;
    }
    bool connOk = true;
    J *out = execActionWithSettleOnConn(&c, cl->timeout, dl, actionJs, snapJs, settleMode, waitUntil, &connOk);
    releaseTabConn(tab, &c, borrowed, connOk);
    if (tabOut) *tabOut = tab;
    return out;
}

// ---------------------------------------------------------------- read, read-all

static void buildReadExpr(Buf *js, long long max, bool links, bool forms, bool buttons,
                          const char *selector, const char *rowsSel, long long rowLimit,
                          bool useMain, const char *findStr, long long contextLines,
                          bool compact, bool meta) {
    bufFmt(js, "window.__sctl.read({\"max\": %lld, \"links\": %s, \"forms\": %s, \"buttons\": %s", max,
           links ? "true" : "false", forms ? "true" : "false", buttons ? "true" : "false");
    if (selector && *selector) { bufStr(js, ", \"selector\": "); jsonString(js, selector, strlen(selector)); }
    if (rowsSel && *rowsSel) {
        bufStr(js, ", \"rows\": "); jsonString(js, rowsSel, strlen(rowsSel));
        if (rowLimit > 0) bufFmt(js, ", \"limit\": %lld", rowLimit);
    }
    if (useMain) bufStr(js, ", \"main\": true");
    if (findStr && *findStr) {
        bufStr(js, ", \"find\": "); jsonString(js, findStr, strlen(findStr));
        bufFmt(js, ", \"context\": %lld", contextLines);
    }
    if (compact) bufStr(js, ", \"compact\": true");
    if (meta) bufStr(js, ", \"meta\": true");
    bufStr(js, "})");
}

static J *readTabEx(Conn *c, long long max, bool links, bool forms, bool buttons,
                    const char *selector, const char *rowsSel, long long rowLimit,
                    bool useMain, const char *findStr, long long contextLines, bool compact, bool meta) {
    Buf js = {0};
    J *raw = NULL;
    bool hasScope = (selector && *selector) || (rowsSel && *rowsSel) || useMain || (findStr && *findStr);
    bool plain = !links && !forms && !buttons && !hasScope;
    if (plain) {
        if (!ensureRuntimeLoadedOnce()) return NULL;
        // Needs no injected runtime unless the page has editable areas, iframes, Shadow DOM, or meta tags requiring redaction (H7).
        bufFmt(&js, "(() => {const max=%lld,cmp=%s,meta=%s;", max, compact ? "true" : "false", meta ? "true" : "false");
        bufFmt(&js,
            "if(window.__sctl&&window.__sctl.v===7&&window.__sctl.build===\"%s\"&&window.__sctl.read){window.__sctlRawRet=true;try{return window.__sctl.read({max,links:false,forms:false,buttons:false,compact:cmp,meta});}finally{window.__sctlRawRet=false;}}",
            gRuntimeBuild);
        bufStr(&js,
            "if(meta&&document.querySelector('meta[property=\"og:description\" i],meta[name=\"description\" i]'))return '__NEED_FULL__';"
            "if(document.querySelector('[contenteditable],[role~=\"textbox\" i],[role~=\"searchbox\" i],[role~=\"spinbutton\" i],select,iframe'))return '__NEED_FULL__';"
            "if(document.documentElement){const tw=document.createTreeWalker(document.documentElement,1);for(let n=tw.currentNode;n;n=tw.nextNode()){if(n.shadowRoot)return '__NEED_FULL__';}}"
            "const fix=(s)=>{if(typeof s.toWellFormed==='function')return s.toWellFormed();let o='',l=0;for(let i=0;i<s.length;i++){const c=s.charCodeAt(i);if(c>=0xD800&&c<=0xDBFF){if(i+1<s.length){const n=s.charCodeAt(i+1);if(n>=0xDC00&&n<=0xDFFF){i++;continue;}}o+=s.slice(l,i)+'\\uFFFD';l=i+1;}else if(c>=0xDC00&&c<=0xDFFF){o+=s.slice(l,i)+'\\uFFFD';l=i+1;}}return l?o+s.slice(l):s;};"
            "const cut=(s,m)=>{if(m<=0)return '';if(s.length<=m)return fix(s);let e=m;if(e>0){const c=s.charCodeAt(e-1);if(c>=0xD800&&c<=0xDBFF)e--;}return fix(s.slice(0,e));};"
            "const raw=document.body?(document.body.innerText||''):'';"
            "const text=raw.replace(/\\n{3,}/g,'\\n\\n').trim();"
            "const title=fix(document.title||''),sliced=cut(text,max),trunc=text.length>max;"
            "const isVis=(el)=>{if(typeof el.checkVisibility==='function'){try{if(!el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))return false;}catch(e){}}const st=getComputedStyle(el);return st.display!=='none'&&st.visibility!=='hidden'&&parseFloat(st.opacity)!==0;};"
            "let h1='',vh1=[];const hs=document.querySelectorAll('h1');for(let i=0;i<hs.length&&i<16;i++){const h=hs[i];if(!isVis(h))continue;const r=h.getBoundingClientRect();if(!(r.width>0&&r.height>0))continue;const ht=fix((h.innerText||'').replace(/\\s+/g,' ').trim());if(!ht)continue;vh1.push(ht);const idl=(h.id||'').toLowerCase(),ipl=(h.getAttribute('itemprop')||'').toLowerCase();if(!h1&&(idl==='title'||ipl==='headline'||ipl==='name'))h1=ht;}if(!h1&&vh1.length)h1=vh1[0];if(h1===title)h1='';if(h1)h1=cut(h1,200);"
            "const out=h1?{ok:true,url:location.href,title,h1,readyState:document.readyState,textLength:text.length,text:sliced,truncated:trunc}:{ok:true,url:location.href,title,readyState:document.readyState,textLength:text.length,text:sliced,truncated:trunc};"
            "if(cmp){const hdr='# '+title+' | '+location.href+(trunc?' [trunc]':'');const body=h1?(sliced?('h1: '+h1+'\\n'+sliced):('h1: '+h1)):sliced;out.compact=body?(hdr+'\\n'+body):hdr;}"
            "return out;"
            "})()");
        raw = evalJs(c, js.p, js.n);
        if (!raw || !jEq(raw, "__NEED_FULL__")) { free(js.p); return pageJson(raw); }
        js.n = 0;
    }
    buildReadExpr(&js, max, links, forms, buttons, selector, rowsSel, rowLimit, useMain, findStr, contextLines, compact, meta);
    raw = plain ? (injectRuntime(c) ? evalJs(c, js.p, js.n) : NULL) : evalRuntimeOnConn(c, &js);
    free(js.p);
    return pageJson(raw);
}

static J *readTab(Conn *c, long long max, bool links, bool forms, bool buttons) {
    return readTabEx(c, max, links, forms, buttons, NULL, NULL, 0, false, NULL, 2, false, false);
}

typedef struct {
    J **tabs, **results;
    PipeSlot **pooledSlots;
    bool *pooledOk;
    int count;
    atomic_int next;
    long long max;
    long long maxRefs;
    bool interactive;
    bool compact;
    bool isSnap;
    double timeout;
    Chunk *workerArenas[READ_ALL_WORKERS];
} MultiTabJob;

typedef struct { MultiTabJob *job; int slot; } WorkerArg;

static void buildSnapshotExprEx(Buf *js, bool interactive, bool diff, bool compact,
                                const char *maxStr, long long maxVal, const char *refsStr, long long refsVal,
                                const char *selector, bool useMain, const char *queryStr) {
    bufFmt(js, "window.__sctl.snapshot({\"interactiveOnly\": %s, \"diff\": %s, \"compact\": %s",
           interactive ? "true" : "false", diff ? "true" : "false", compact ? "true" : "false");
    if (maxStr) bufFmt(js, ", \"maxText\": %lld", maxVal);
    if (refsStr) bufFmt(js, ", \"maxRefs\": %lld", refsVal);
    if (selector && *selector) { bufStr(js, ", \"selector\": "); jsonString(js, selector, strlen(selector)); }
    if (useMain) bufStr(js, ", \"main\": true");
    if (queryStr && *queryStr) { bufStr(js, ", \"query\": "); jsonString(js, queryStr, strlen(queryStr)); }
    bufStr(js, "})");
}

static void buildSnapshotExpr(Buf *js, bool interactive, bool diff, bool compact, const char *maxStr, long long maxVal, const char *refsStr, long long refsVal) {
    buildSnapshotExprEx(js, interactive, diff, compact, maxStr, maxVal, refsStr, refsVal, NULL, false, NULL);
}

static void multiTabRunLoop(MultiTabJob *r) {
    for (int i; (i = atomic_fetch_add(&r->next, 1)) < r->count;) {
        J *tab = r->tabs[i], *data = NULL;
        PipeSlot *ps = r->pooledSlots ? r->pooledSlots[i] : NULL;
        Conn local = {.fd = -1};
        Conn *cp = ps ? &ps->conn : &local;
        bool openOk = ps ? true : wsOpen(cp, jText(jGet(tab, "wsUrl")), r->timeout);
        if (openOk) {
            if (r->isSnap) {
                Buf call = {0};
                buildSnapshotExpr(&call, r->interactive, false, r->compact, "1", r->max, "1", r->maxRefs);
                data = withTab(pageJson(evalRuntimeOnConn(cp, &call)), tab);
                free(call.p);
            } else {
                data = withTab(readTab(cp, r->max, false, false, false), tab);
            }
        }
        if (ps) {
            r->pooledOk[i] = (data != NULL);
        } else {
            connClose(&local);
        }
        if (data) jSet(data, "active", jCopy(jGet(tab, "active")));
        else {
            data = jNew(J_OBJ);
            const char *keys[] = {"window", "tab", "active", "url", "title"};
            for (int k = 0; k < 5; k++) jSet(data, keys[k], jCopy(jGet(tab, keys[k])));
            jSet(data, "error", jStr(gErr ? gErr : "unknown error"));
        }
        r->results[i] = data;
    }
}

static void *multiTabWorker(void *arg) {
    WorkerArg *wa = arg;
    multiTabRunLoop(wa->job);
    // Transfer this worker's arena chunks to the main thread so arenaReset() frees them with zero leaks.
    wa->job->workerArenas[wa->slot] = gArena;
    gArena = NULL;
    free(gErr); gErr = NULL;
    return NULL;
}

static void spliceArenaChain(Chunk *head) {
    if (!head) return;
    Chunk *tail = head;
    while (tail->prev) tail = tail->prev;
    tail->prev = gArena;
    gArena = head;
}

// Non-blocking WebSocket frame decoder over c->buf[c->off .. c->have].
// Returns 1 when a full text message is ready in `msg`, 0 if more bytes are needed, -1 on close/protocol error.
static int wsTryPopFrame(Conn *c, Buf *msg, int *fragState) {
    for (;;) {
        size_t avail = c->have - c->off;
        if (avail < 2) return 0;
        const unsigned char *h = (const unsigned char *)(c->buf + c->off);
        if (h[0] & 0x70) { setErr("CDP WebSocket set reserved RSV bits"); return -1; }
        bool fin = (h[0] & 0x80) != 0;
        int op = h[0] & 0x0F;
        if (h[1] & 0x80) { setErr("CDP WebSocket sent a masked frame"); return -1; }
        uint64_t rawLen = h[1] & 0x7F;
        size_t hdrLen = 2;
        uint64_t len = rawLen;
        if (rawLen >= 126) {
            size_t bytes = rawLen == 126 ? 2 : 8;
            if (avail < 2 + bytes) return 0;
            len = 0;
            for (size_t i = 0; i < bytes; i++) len = (len << 8) | h[2 + i];
            if ((rawLen == 126 && len < 126) || (rawLen == 127 && (len < 65536 || (len >> 63)))) {
                setErr("Invalid CDP WebSocket length encoding");
                return -1;
            }
            hdrLen = 2 + bytes;
        }
        if (op != 0x0 && op != 0x1 && op != 0x2 && op != 0x8 && op != 0x9 && op != 0xA) {
            setErr("Unsupported CDP WebSocket opcode: %d", op);
            return -1;
        }
        if (op >= 0x8 && (!fin || len > 125)) { setErr("Invalid CDP WebSocket control frame"); return -1; }
        if ((op == 0x1 || op == 0x2) && *fragState != 0) {
            setErr("Unexpected CDP WebSocket data frame during fragmented message");
            return -1;
        }
        if (op == 0x0 && *fragState == 0) {
            setErr("Unexpected CDP WebSocket continuation frame");
            return -1;
        }
        size_t curUsed = (op == 0x0 && *fragState == 1) ? msg->n : 0;
        if (len > MAX_MESSAGE_BYTES - curUsed) { setErr("CDP message too large"); return -1; }
        if (avail - hdrLen < len) return 0;
        const char *data = c->buf + c->off + hdrLen;
        c->off += hdrLen + (size_t)len;
        if (c->off == c->have) c->off = c->have = 0;
        if (op == 0x8) { setErr("CDP WebSocket received close"); return -1; }
        if (op == 0x9) {
            if (!wsSendFrame(c, 0xA, data, (size_t)len)) gErr[0] = '\0';
            continue;
        }
        if (op == 0xA) continue;
        if (op == 0x1 || op == 0x2) {
            msg->n = 0;
            if (op == 0x1) {
                bufAdd(msg, data, (size_t)len);
                if (fin) return 1;
                *fragState = 1;
            } else {
                *fragState = fin ? 0 : 2;
            }
        } else {
            if (*fragState == 2) {
                if (fin) *fragState = 0;
                continue;
            }
            bufAdd(msg, data, (size_t)len);
            if (fin) { *fragState = 0; return 1; }
        }
    }
}

static int connRecvNonBlock(Conn *c) {
    if (c->off == c->have) c->off = c->have = 0;
    const size_t room = 65536;
    if (c->cap - c->have < room) {
        if (c->off) { memmove(c->buf, c->buf + c->off, c->have - c->off); c->have -= c->off; c->off = 0; }
        if (c->cap - c->have < room) { c->cap = c->have + room; c->buf = must(realloc(c->buf, c->cap)); }
    }
    for (;;) {
        ssize_t r = recv(c->fd, c->buf + c->have, c->cap - c->have, MSG_DONTWAIT);
        if (r > 0) { c->have += (size_t)r; return 1; }
        if (r == 0) { setErr("CDP connection closed"); return 0; }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return 1;
        setErrno();
        return -1;
    }
}

// Single-threaded scatter-gather multiplexer over N open CDP WebSockets using poll().
// Eliminates pthread_create/pthread_join overhead on warm multi-tab snapshots, reads, and evals.
static void multiTabEvalMux(
    int n, Conn **conns, const Buf *calls, const bool *isRuntime, const bool *enablePage,
    double deadline, J **valsOut, const char **errsOut, bool *connOkOut) {
    int *expectedIds = alloc(sizeof(int) * (size_t)n);
    int *fragStates = alloc(sizeof(int) * (size_t)n);
    int *dialogCounts = alloc(sizeof(int) * (size_t)n);
    bool *done = alloc(sizeof(bool) * (size_t)n);
    bool *reinjected = alloc(sizeof(bool) * (size_t)n);
    Buf *msgBufs = must(calloc((size_t)n, sizeof(Buf)));
    struct pollfd *pfds = alloc(sizeof(struct pollfd) * (size_t)n);
    int *pfdMap = alloc(sizeof(int) * (size_t)n);
    memset(fragStates, 0, sizeof(int) * (size_t)n);
    memset(dialogCounts, 0, sizeof(int) * (size_t)n);
    memset(done, 0, sizeof(bool) * (size_t)n);
    memset(reinjected, 0, sizeof(bool) * (size_t)n);

    // Cache the JSON-escaped Runtime.evaluate params when all tabs share an identical call expression (snapshot-all/read-all).
    Buf sharedParams = {0};
    bool canShare = (n > 1);
    for (int i = 1; i < n && canShare; i++) {
        if (isRuntime[i] != isRuntime[0] || calls[i].n != calls[0].n ||
            (calls[i].n > 0 && memcmp(calls[i].p, calls[0].p, calls[0].n) != 0)) {
            canShare = false;
        }
    }
    if (canShare) {
        Buf expr = {0};
        if (isRuntime[0]) {
            bufFmt(&expr, "(() => { if (!window.__sctl || window.__sctl.v !== 7 || window.__sctl.build !== \"%s\") return \"__SCTL_NEED_INIT__\"; window.__sctlRawRet = true; try { return ", gRuntimeBuild);
            bufAdd(&expr, calls[0].p, calls[0].n);
            bufStr(&expr, "; } finally { window.__sctlRawRet = false; } })()");
        } else {
            bufAdd(&expr, calls[0].p, calls[0].n);
        }
        bufStr(&sharedParams, "{\"expression\": ");
        jsonString(&sharedParams, expr.p, expr.n);
        bufStr(&sharedParams, ", \"returnByValue\": true, \"awaitPromise\": true}");
        free(expr.p);
    }

    int remaining = 0;
    Buf sendBuf = {0};
    for (int i = 0; i < n; i++) {
        valsOut[i] = NULL;
        errsOut[i] = NULL;
        connOkOut[i] = true;
        Conn *c = conns[i];
        clearDismissedDialogs(c);
        if (enablePage && enablePage[i]) ensurePageEnabledPipelined(c);
        int id = ++c->nextId;
        expectedIds[i] = id;
        sendBuf.n = 0;
        if (canShare) {
            bufFmt(&sendBuf, "{\"id\": %d, \"method\": \"Runtime.evaluate\", \"params\": ", id);
            bufAdd(&sendBuf, sharedParams.p, sharedParams.n);
            bufStr(&sendBuf, "}");
        } else {
            Buf expr = {0};
            if (isRuntime[i]) {
                bufFmt(&expr, "(() => { if (!window.__sctl || window.__sctl.v !== 7 || window.__sctl.build !== \"%s\") return \"__SCTL_NEED_INIT__\"; window.__sctlRawRet = true; try { return ", gRuntimeBuild);
                bufAdd(&expr, calls[i].p, calls[i].n);
                bufStr(&expr, "; } finally { window.__sctlRawRet = false; } })()");
            } else {
                bufAdd(&expr, calls[i].p, calls[i].n);
            }
            bufFmt(&sendBuf, "{\"id\": %d, \"method\": \"Runtime.evaluate\", \"params\": {\"expression\": ", id);
            jsonString(&sendBuf, expr.p, expr.n);
            bufStr(&sendBuf, ", \"returnByValue\": true, \"awaitPromise\": true}}");
            free(expr.p);
        }
        double prevDl = c->deadline;
        c->deadline = deadline;
        bool ok = wsSend(c, sendBuf.p, sendBuf.n);
        c->deadline = prevDl;
        if (!ok) {
            errsOut[i] = gErr ? jStr(gErr)->s : "CDP send failed";
            free(gErr); gErr = NULL;
            connOkOut[i] = false;
            done[i] = true;
        } else {
            remaining++;
        }
    }
    free(sharedParams.p);

    while (remaining > 0) {
        // 1. Drain any already-buffered complete frames across all pending connections.
        for (int i = 0; i < n && remaining > 0; i++) {
            if (done[i]) continue;
            Conn *c = conns[i];
            while (!done[i] && c->have > c->off) {
                int fr = wsTryPopFrame(c, &msgBufs[i], &fragStates[i]);
                if (fr == 0) break;
                if (fr < 0) {
                    errsOut[i] = gErr ? jStr(gErr)->s : "CDP WebSocket error";
                    free(gErr); gErr = NULL;
                    connOkOut[i] = false;
                    done[i] = true;
                    remaining--;
                    break;
                }
                J *msg = jParse(msgBufs[i].p, msgBufs[i].n);
                if (!msg) {
                    errsOut[i] = gErr ? jStr(gErr)->s : "Invalid CDP JSON";
                    free(gErr); gErr = NULL;
                    connOkOut[i] = false;
                    done[i] = true;
                    remaining--;
                    break;
                }
                J *mid = jGet(msg, "id");
                long long midVal = 0;
                if (!mid || mid->type != J_NUM || !parseInt(mid->s, &midVal) || midVal != expectedIds[i]) {
                    J *ev = jGet(msg, "method");
                    if (ev && ev->type == J_STR && !strcmp(ev->s, "Page.javascriptDialogOpening")) {
                        c->dismissedDialogs++;
                        J *prms = jGet(msg, "params");
                        const char *dt = jText(jGet(prms, "type"));
                        const char *dm = jText(jGet(prms, "message"));
                        snprintf(c->lastDialogType, sizeof c->lastDialogType, "%s", (dt && *dt) ? dt : "alert");
                        snprintf(c->lastDialogMsg, sizeof c->lastDialogMsg, "%s", dm ? dm : "");
                        int did = ++c->nextId;
                        char dmsg[128];
                        int dn = snprintf(dmsg, sizeof dmsg,
                                          "{\"id\": %d, \"method\": \"Page.handleJavaScriptDialog\", \"params\": {\"accept\": false}}",
                                          did);
                        if (dn > 0 && (size_t)dn < sizeof dmsg) (void)wsSend(c, dmsg, (size_t)dn);
                        if (++dialogCounts[i] > 3) {
                            setErr("JS dialog loop blocked Runtime.evaluate after %d dismissed dialogs (action may have executed)", c->dismissedDialogs);
                            errsOut[i] = jStr(gErr)->s;
                            free(gErr); gErr = NULL;
                            connOkOut[i] = false;
                            done[i] = true;
                            remaining--;
                        }
                    }
                    continue;
                }
                J *err = jGet(msg, "error");
                if (err) {
                    Buf eb = {0};
                    jDump(&eb, err, -1);
                    setErr("CDP Runtime.evaluate error: %s", eb.p);
                    free(eb.p);
                    errsOut[i] = jStr(gErr)->s;
                    free(gErr); gErr = NULL;
                    connOkOut[i] = false;
                    done[i] = true;
                    remaining--;
                    break;
                }
                J *res = jGet(msg, "result");
                if (!res) {
                    errsOut[i] = "CDP Runtime.evaluate reply missing result and error";
                    connOkOut[i] = false;
                    done[i] = true;
                    remaining--;
                    break;
                }
                J *ex = jGet(res, "exceptionDetails");
                if (ex) {
                    J *desc = jGet(jGet(ex, "exception"), "description");
                    setErr("JS exception: %s", jText(jTruthy(desc) ? desc : jGet(ex, "text")));
                    errsOut[i] = jStr(gErr)->s;
                    free(gErr); gErr = NULL;
                    connOkOut[i] = false;
                    done[i] = true;
                    remaining--;
                    break;
                }
                J *v = jGet(jGet(res, "result"), "value");
                if (!v) v = jNew(J_NULL);
                if (isRuntime[i] && !reinjected[i] && jEq(v, "__SCTL_NEED_INIT__")) {
                    reinjected[i] = true;
                    ensureRuntimeBootEscapedOnce();
                    Buf tail = {0};
                    bufStr(&tail, "(() => { window.__sctlRawRet = true; try { return ");
                    bufAdd(&tail, calls[i].p, calls[i].n);
                    bufStr(&tail, "; } finally { window.__sctlRawRet = false; } })()");
                    Buf tailQuoted = {0};
                    jsonString(&tailQuoted, tail.p, tail.n);
                    free(tail.p);
                    int id2 = ++c->nextId;
                    expectedIds[i] = id2;
                    sendBuf.n = 0;
                    bufReserve(&sendBuf, gRuntimeBootEscaped.n + tailQuoted.n + 128);
                    bufFmt(&sendBuf, "{\"id\": %d, \"method\": \"Runtime.evaluate\", \"params\": {\"expression\": \"", id2);
                    bufAdd(&sendBuf, gRuntimeBootEscaped.p, gRuntimeBootEscaped.n);
                    if (tailQuoted.n >= 2) bufAdd(&sendBuf, tailQuoted.p + 1, tailQuoted.n - 2);
                    bufStr(&sendBuf, "\", \"returnByValue\": true, \"awaitPromise\": true}}");
                    free(tailQuoted.p);
                    double prevDl = c->deadline;
                    c->deadline = deadline;
                    bool ok2 = wsSend(c, sendBuf.p, sendBuf.n);
                    c->deadline = prevDl;
                    if (!ok2) {
                        errsOut[i] = gErr ? jStr(gErr)->s : "CDP inject send failed";
                        free(gErr); gErr = NULL;
                        connOkOut[i] = false;
                        done[i] = true;
                        remaining--;
                    }
                    continue;
                }
                valsOut[i] = v;
                done[i] = true;
                remaining--;
            }
        }
        if (remaining == 0) break;

        double rem = deadline - now();
        if (rem <= 0) {
            for (int i = 0; i < n; i++) {
                if (!done[i]) {
                    errsOut[i] = "timed out";
                    connOkOut[i] = false;
                    done[i] = true;
                }
            }
            break;
        }
        int nActive = 0;
        for (int i = 0; i < n; i++) {
            if (!done[i]) {
                pfds[nActive] = (struct pollfd){.fd = conns[i]->fd, .events = POLLIN, .revents = 0};
                pfdMap[nActive] = i;
                nActive++;
            }
        }
        int waitMs = (int)(rem * 1000.0);
        if (waitMs < 1) waitMs = 1;
        int pr = poll(pfds, (nfds_t)nActive, waitMs);
        if (pr < 0) {
            if (errno == EINTR) continue;
            setErrno();
            const char *pe = jStr(gErr)->s;
            free(gErr); gErr = NULL;
            for (int i = 0; i < n; i++) {
                if (!done[i]) { errsOut[i] = pe; connOkOut[i] = false; done[i] = true; }
            }
            break;
        }
        if (pr == 0) {
            if (now() >= deadline) {
                for (int i = 0; i < n; i++) {
                    if (!done[i]) { errsOut[i] = "timed out"; connOkOut[i] = false; done[i] = true; }
                }
                break;
            }
            continue;
        }
        for (int k = 0; k < nActive; k++) {
            if (!(pfds[k].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) continue;
            int idx = pfdMap[k];
            int rr = connRecvNonBlock(conns[idx]);
            if (rr <= 0) {
                errsOut[idx] = gErr ? jStr(gErr)->s : "CDP connection closed";
                free(gErr); gErr = NULL;
                connOkOut[idx] = false;
                done[idx] = true;
                remaining--;
            }
        }
    }

    free(sendBuf.p);
    for (int i = 0; i < n; i++) free(msgBufs[i].p);
    free(msgBufs);
}

static J *runMultiTab(const Client *cl, const char *needle, bool isSnap, long long max, long long maxRefs, bool interactive, bool compact) {
    // Always fetch authoritative /json/list ordering so `1:N` tab indices and `active` flags match
    // subsequent positional commands even after external opens or focus switches, while still reusing
    // warm persistent page WebSockets from gPool in pipe mode.
    J *tabs = listTabs(cl, needle);
    if (!tabs) return NULL;
    if (gPipeMode && (!needle || !*needle)) {
        poolSyncTabs(tabs);
        if (gBrowserReady && gBrowserPort == cl->port) liveTabsSyncFromList(tabs);
    }
    MultiTabJob r = {.count = countItems(tabs), .max = max, .maxRefs = maxRefs, .interactive = interactive, .compact = compact, .isSnap = isSnap, .timeout = cl->timeout};
    r.tabs = alloc(sizeof(J *) * (size_t)(r.count + 1));
    r.results = alloc(sizeof(J *) * (size_t)(r.count + 1));
    int i = 0;
    for (J *t = tabs->first; t; t = t->next) r.tabs[i++] = t;
    bool allPooled = (gPipeMode && r.count > 0);
    if (gPipeMode && r.count > 0) {
        r.pooledSlots = alloc(sizeof(PipeSlot *) * (size_t)(r.count + 1));
        r.pooledOk = alloc(sizeof(bool) * (size_t)(r.count + 1));
        memset(r.pooledSlots, 0, sizeof(PipeSlot *) * (size_t)(r.count + 1));
        memset(r.pooledOk, 0, sizeof(bool) * (size_t)(r.count + 1));
        for (i = 0; i < r.count; i++) {
            PipeSlot *slot = poolAttachPinned(r.tabs[i], r.timeout, r.pooledSlots, i);
            if (slot) r.pooledSlots[i] = slot;
            else { allPooled = false; free(gErr); gErr = NULL; }
        }
    }
    if (allPooled && r.count > 1 && ensureRuntimeLoadedOnce()) {
        Buf sharedCall = {0};
        if (r.isSnap) buildSnapshotExpr(&sharedCall, r.interactive, false, r.compact, "1", r.max, "1", r.maxRefs);
        else buildReadExpr(&sharedCall, r.max, false, false, false, NULL, NULL, 0, false, NULL, 2, false, false);
        Conn **conns = alloc(sizeof(Conn *) * (size_t)r.count);
        Buf *calls = alloc(sizeof(Buf) * (size_t)r.count);
        bool *isRt = alloc(sizeof(bool) * (size_t)r.count);
        J **vals = alloc(sizeof(J *) * (size_t)r.count);
        const char **errs = alloc(sizeof(const char *) * (size_t)r.count);
        for (i = 0; i < r.count; i++) {
            conns[i] = &r.pooledSlots[i]->conn;
            calls[i] = sharedCall;
            isRt[i] = true;
        }
        multiTabEvalMux(r.count, conns, calls, isRt, NULL, now() + r.timeout, vals, errs, r.pooledOk);
        free(sharedCall.p);
        for (i = 0; i < r.count; i++) {
            J *tab = r.tabs[i];
            J *data = NULL;
            if (vals[i]) {
                data = withTab(pageJson(vals[i]), tab);
                if (!data) r.pooledOk[i] = false;
            }
            if (data) {
                jSet(data, "active", jCopy(jGet(tab, "active")));
            } else {
                data = jNew(J_OBJ);
                const char *keys[] = {"window", "tab", "active", "url", "title"};
                for (int k = 0; k < 5; k++) jSet(data, keys[k], jCopy(jGet(tab, keys[k])));
                jSet(data, "error", jStr(errs[i] ? errs[i] : (gErr ? gErr : "unknown error")));
                free(gErr); gErr = NULL;
            }
            r.results[i] = data;
        }
    } else {
        pthread_t threads[READ_ALL_WORKERS];
        WorkerArg wargs[READ_ALL_WORKERS];
        int started = 0;
        while (started < READ_ALL_WORKERS && started < r.count - 1) {
            wargs[started] = (WorkerArg){&r, started};
            if (pthread_create(&threads[started], NULL, multiTabWorker, &wargs[started]) != 0) break;
            started++;
        }
        multiTabRunLoop(&r);
        for (int s = 0; s < started; s++) {
            pthread_join(threads[s], NULL);
            spliceArenaChain(r.workerArenas[s]);
        }
    }
    if (r.pooledSlots) {
        for (i = 0; i < r.count; i++) {
            if (r.pooledSlots[i] && !r.pooledOk[i]) poolDropSlot(r.pooledSlots[i]);
        }
    }
    J *list = jNew(J_ARR);
    for (i = 0; i < r.count; i++) jPush(list, r.results[i]);
    return jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "count", jInt(r.count)), "tabs", list);
}

// ---------------------------------------------------------------- parallel multi-tab execution

#define PARALLEL_MAX_TASKS 64

typedef struct {
    int indices[PARALLEL_MAX_TASKS];
    int count;
    J *tab;       // NULL for "open" groups
    bool isOpen;
} ParallelGroup;

typedef struct {
    const Client *cl;
    J **tasks;
    J **results;
    ParallelGroup *groups;
    PipeSlot **pooledSlots;
    bool *pooledOk;
    int groupCount;
    atomic_int nextGroup;
    bool allowSubmit;
    bool compact;
    double timeout;
    double deadline;
    Chunk *workerArenas[READ_ALL_WORKERS];
} ParallelJob;

typedef struct { ParallelJob *job; int slot; } ParallelWorkerArg;

static long long jIntOr(const J *obj, const char *key, long long defVal) {
    J *v = jGet(obj, key);
    if (!v || v->type != J_NUM) return defVal;
    long long out = defVal;
    return parseInt(v->s, &out) ? out : defVal;
}

static bool jStrictBool(const J *obj, const char *key) {
    J *v = jGet(obj, key);
    return v && v->type == J_TRUE;
}

static void buildTaskSnapExpr(const J *task, Buf *snapJs, bool forSnapshotOp, bool forceCompact) {
    bool interactive = jStrictBool(task, "interactiveOnly") || jStrictBool(task, "interactive");
    bool diff = jStrictBool(task, "diff");
    bool compact = jStrictBool(task, "compact") || forceCompact;
    J *mt = jGet(task, "maxText"); if (!mt) mt = jGet(task, "max");
    J *mr = jGet(task, "maxRefs");
    long long maxVal = mt && mt->type == J_NUM ? jIntOr(task, mt == jGet(task, "maxText") ? "maxText" : "max", 4000) : 0;
    long long refsVal = mr && mr->type == J_NUM ? jIntOr(task, "maxRefs", 150) : 0;
    J *selN = forSnapshotOp ? (jGet(task, "selector") ? jGet(task, "selector") : jGet(task, "scope"))
                            : (jGet(task, "snapshotSelector") ? jGet(task, "snapshotSelector") : jGet(task, "snapshotScope"));
    const char *sel = (selN && selN->type == J_STR && selN->n > 0) ? selN->s : NULL;
    bool useMain = forSnapshotOp ? jStrictBool(task, "main") : jStrictBool(task, "snapshotMain");
    J *qN = forSnapshotOp ? jGet(task, "query") : jGet(task, "snapshotQuery");
    const char *qStr = (qN && qN->type == J_STR && qN->n > 0) ? qN->s : NULL;
    buildSnapshotExprEx(snapJs, interactive, diff, compact, mt ? "1" : NULL, maxVal, mr ? "1" : NULL, refsVal, sel, useMain, qStr);
}

static void buildTaskReadExpr(const J *task, Buf *readJs, bool forceCompact) {
    J *mN = jGet(task, "max");
    const char *mKey = "max";
    if (!mN) { mN = jGet(task, "maxText"); mKey = "maxText"; }
    long long max = mN ? jIntOr(task, mKey, 12000) : 12000;
    J *selN = jGet(task, "selector"); if (!selN) selN = jGet(task, "scope");
    const char *sel = (selN && selN->type == J_STR && selN->n > 0) ? selN->s : NULL;
    J *rowsN = jGet(task, "rows");
    const char *rowsSel = (rowsN && rowsN->type == J_STR && rowsN->n > 0) ? rowsN->s : NULL;
    long long rowLimit = jIntOr(task, "limit", 0);
    J *fN = jGet(task, "find"); if (!fN) fN = jGet(task, "grep");
    const char *fStr = (fN && fN->type == J_STR && fN->n > 0) ? fN->s : NULL;
    long long ctxLines = jIntOr(task, "context", rowsSel ? 0 : 2);
    buildReadExpr(readJs, max, jStrictBool(task, "links"), jStrictBool(task, "forms"), jStrictBool(task, "buttons"),
                  sel, rowsSel, rowLimit, jStrictBool(task, "main"), fStr, ctxLines, jStrictBool(task, "compact") || forceCompact, jStrictBool(task, "meta"));
}

static J *openUrlEx(const Client *cl, const char *url, bool wait, bool fast, const Buf *snapCall, bool snapIsRead, SettleMode settleMode, const char *waitUntil, double deadline);
static J *navigateOnConn(Conn *c, const J *tab, const char *url, bool wait, bool fast, const Buf *snapCall, bool snapIsRead, SettleMode settleMode, const char *waitUntil, double defaultTimeout, double deadline, bool *connOkOut);
static J *execBatchOnConn(Conn *c, const J *tab, double defaultTimeout, const J *steps, bool allowSubmit, const Buf *snapJs, SettleMode settleMode, const char *waitUntil, const J *doneWhen, int stepOffset, double dl, double timeoutSec, bool explicitTimeout, bool *connOkOut, bool *waitDesyncOut);
static bool waitLoaded(Conn *c, const char *url, const char *navTok, double deadline);
static bool checkNavigateError(J *navRes, const char *url);

static J *execParallelTaskOnConn(const ParallelJob *job, int idx, const J *task, const J *tab, Conn *c, bool *connOkOut) {
    if (connOkOut) *connOkOut = true;
    double t0 = now();
    const char *op = jText(jGet(task, "op"));
    bool wantSnap = jStrictBool(task, "snapshot") &&
                    (!strcmp(op, "open") || !strcmp(op, "navigate") || !strcmp(op, "click") || !strcmp(op, "fill") || !strcmp(op, "batch"));
    bool wantRead = jStrictBool(task, "read") && (!strcmp(op, "open") || !strcmp(op, "navigate"));
    bool stepAllow = job->allowSubmit && jStrictBool(task, "allowSubmit");
    SettleMode taskSettle = SETTLE_ADAPTIVE;
    J *settleNode = jGet(task, "settle");
    if (settleNode && settleNode->type == J_STR) (void)parseSettleMode(settleNode->s, &taskSettle);
    J *wuNode = jGet(task, "waitUntil");
    const char *taskWaitUntil = (wuNode && wuNode->type == J_STR && wuNode->n > 0) ? wuNode->s : NULL;
    J *res = NULL;

    if (!strcmp(op, "open")) {
        double rem = job->deadline - now();
        if (rem <= 0) {
            setErr("PARALLEL_TIMEOUT");
        } else {
            const char *url = jText(jGet(task, "url"));
            bool fast = jStrictBool(task, "fast");
            bool wait = jStrictBool(task, "wait") || fast || wantSnap || wantRead || taskWaitUntil != NULL;
            Buf postJs = {0};
            if (wantSnap) buildTaskSnapExpr(task, &postJs, false, job->compact);
            else if (wantRead) buildTaskReadExpr(task, &postJs, job->compact);
            Client localCl = {job->cl->port, rem};
            res = openUrlEx(&localCl, url, wait, fast, (wantSnap || wantRead) ? &postJs : NULL, wantRead, taskSettle, taskWaitUntil, job->deadline);
            free(postJs.p);
        }
    } else if (!strcmp(op, "navigate")) {
        const char *url = jText(jGet(task, "url"));
        bool fast = jStrictBool(task, "fast");
        bool doWait = jStrictBool(task, "wait") || fast || wantSnap || wantRead || taskWaitUntil != NULL;
        Buf postJs = {0};
        if (wantSnap) buildTaskSnapExpr(task, &postJs, false, job->compact);
        else if (wantRead) buildTaskReadExpr(task, &postJs, job->compact);
        res = navigateOnConn(c, tab, url, doWait, fast, (wantSnap || wantRead) ? &postJs : NULL, wantRead, taskSettle, taskWaitUntil, job->timeout, job->deadline, connOkOut);
        free(postJs.p);
    } else if (!strcmp(op, "read")) {
        J *mN = jGet(task, "max");
        const char *mKey = "max";
        if (!mN) { mN = jGet(task, "maxText"); mKey = "maxText"; }
        long long max = mN ? jIntOr(task, mKey, 12000) : 12000;
        J *selN = jGet(task, "selector"); if (!selN) selN = jGet(task, "scope");
        const char *sel = (selN && selN->type == J_STR && selN->n > 0) ? selN->s : NULL;
        J *rowsN = jGet(task, "rows");
        const char *rowsSel = (rowsN && rowsN->type == J_STR && rowsN->n > 0) ? rowsN->s : NULL;
        long long rowLimit = jIntOr(task, "limit", 0);
        J *fN = jGet(task, "find"); if (!fN) fN = jGet(task, "grep");
        const char *fStr = (fN && fN->type == J_STR && fN->n > 0) ? fN->s : NULL;
        long long ctxLines = jIntOr(task, "context", rowsSel ? 0 : 2);
        res = withTab(readTabEx(c, max, jStrictBool(task, "links"), jStrictBool(task, "forms"), jStrictBool(task, "buttons"),
                                sel, rowsSel, rowLimit, jStrictBool(task, "main"), fStr, ctxLines, jStrictBool(task, "compact") || job->compact, jStrictBool(task, "meta")), tab);
    } else if (!strcmp(op, "snapshot")) {
        Buf snapJs = {0}; buildTaskSnapExpr(task, &snapJs, true, job->compact);
        res = withTab(pageJson(evalRuntimeOnConn(c, &snapJs)), tab);
        free(snapJs.p);
    } else if (!strcmp(op, "eval")) {
        J *jsNode = jGet(task, "js");
        clearDismissedDialogs(c);
        ensurePageEnabledPipelined(c);
        J *v = evalJs(c, jsNode->s, jsNode->n);
        if (v) {
            res = withTab(jSet(jNew(J_OBJ), "ok", jBool(true)), tab);
            jSet(res, "value", jCopy(v));
            attachDismissedDialogs(c, res);
        }
    } else if (!strcmp(op, "wait")) {
        J *exprNode = jGet(task, "expr");
        double lim = job->timeout;
        bool zeroTimeout = false;
        J *tv = jGet(task, "timeout");
        if (tv && tv->type == J_NUM) {
            double d = strtod(tv->s, NULL);
            if (d == 0.0) { lim = 0.0; zeroTimeout = true; }
            else if (d > 0.0) lim = d;
        }
        double waitDl = zeroTimeout ? job->deadline : (t0 + lim);
        if (job->deadline < waitDl) waitDl = job->deadline;
        double prevDl = c->deadline;
        c->deadline = waitDl;
        clearDismissedDialogs(c);
        ensurePageEnabledPipelined(c);
        Buf js = {0};
        bufStr(&js, "(async () => { try { const v = await ("); bufAdd(&js, exprNode->s, exprNode->n);
        bufStr(&js, "); return { truthy: Boolean(v), value: v === undefined ? null : v }; } catch (e) { return { truthy: false, err: String(e) }; } })()");
        long long polls = 0;
        for (;;) {
            double remWait = waitDl - now();
            if (remWait <= 0) { setErr("wait timed out after %gs (%lld polls)", zeroTimeout ? 0.0 : (waitDl - t0), polls); appendDialogToErr(c); break; }
            connSetTimeout(c, remWait);
            Mark m = arenaMark();
            polls++;
            J *r = evalJs(c, js.p, js.n);
            if (!r) { appendDialogToErr(c); break; }
            if (!zeroTimeout && now() > waitDl) { arenaReset(m); setErr("wait timed out after %gs (%lld polls)", waitDl - t0, polls); appendDialogToErr(c); break; }
            if (jTruthy(jGet(r, "truthy"))) {
                J *v = jGet(r, "value");
                res = withTab(jSet(jNew(J_OBJ), "ok", jBool(true)), tab);
                jSet(res, "polls", jInt(polls));
                jSet(res, "waitedMs", jInt(msSince(t0)));
                jSet(res, "value", v ? jCopy(v) : jNew(J_NULL));
                attachDismissedDialogs(c, res);
                break;
            }
            arenaReset(m);
            if (zeroTimeout || now() >= waitDl) { setErr("wait timed out after %gs (%lld polls)", zeroTimeout ? 0.0 : (waitDl - t0), polls); appendDialogToErr(c); break; }
            nap(WAIT_POLL_SEC);
        }
        c->deadline = prevDl;
        free(js.p);
    } else if (!strcmp(op, "click") || !strcmp(op, "fill") || !strcmp(op, "batch")) {
        if (!strcmp(op, "batch")) {
            // C1/G1: Share execBatchOnConn so parallel batch tasks get the same adaptive CHROME_SETTLE_ARM_JS + waitChromeSettle
            // mid-batch settle (timers, fetch, navigation, hidden tabs, and settled:false propagation).
            J *steps = jGet(task, "steps");
            SettleMode effSettle = chromeBatchHasMutating(steps) ? taskSettle : SETTLE_IMMEDIATE;
            Buf snapJs = {0};
            if (wantSnap) buildTaskSnapExpr(task, &snapJs, false, job->compact);
            bool bConnOk = true, bWaitDesync = false;
            res = execBatchOnConn(c, tab, job->timeout, steps, stepAllow, wantSnap ? &snapJs : NULL,
                                  effSettle, taskWaitUntil, NULL, 0, job->deadline, job->timeout, true, &bConnOk, &bWaitDesync);
            free(snapJs.p);
            if (connOkOut && (!bConnOk || bWaitDesync)) *connOkOut = false;
            if (res && tab) withTab(res, tab);
            if (res && res->type == J_OBJ &&
                jTruthy(jGet(res, "blocked")) && jEq(jGet(res, "reason"), "SUBMIT_GUARD")) {
                jSet(res, "hint", jStr("Pass --allow-submit on CLI, \"allowSubmit\": true on this parallel task, AND \"allowSubmit\": true on this step"));
            }
        } else {
        Buf actJs = {0};
        if (!strcmp(op, "click")) {
            J *refN = jGet(task, "ref");
            J *qN = jGet(task, "query");
            J *txtN = jGet(task, "text");
            J *selN = jGet(task, "selector");
            bool hasRef = (refN && refN->type == J_STR && refN->n > 0);
            bool hasExplicitText = (qN && qN->type == J_STR && qN->n > 0) || (txtN && txtN->type == J_STR && txtN->n > 0);
            bool hasSel = (selN && selN->type == J_STR && selN->n > 0);
            J *qn = hasRef ? refN : (qN ? qN : (txtN ? txtN : selN));
            const char *q = jText(qn);
            bool isCss = (jStrictBool(task, "css") || (hasSel && !hasRef && !hasExplicitText)) && strncmp(q, "@e", 2);
            const char *scopeSel = (hasSel && (hasRef || hasExplicitText)) ? selN->s : "";
            bufStr(&actJs, "window.__sctl.click("); jsonString(&actJs, q, strlen(q));
            bufFmt(&actJs, ", %s, %s, '', false, {\"literalText\": %s, \"strict\": %s, \"heal\": %s, \"doubleClick\": %s, \"scopeSelector\": ",
                   isCss ? "true" : "false", stepAllow ? "true" : "false",
                   (jStrictBool(task, "literalText") || jStrictBool(task, "literal")) ? "true" : "false",
                   jStrictBool(task, "strict") ? "true" : "false",
                   jStrictBool(task, "heal") ? "true" : "false",
                   (jStrictBool(task, "double") || jStrictBool(task, "doubleClick")) ? "true" : "false");
            jsonString(&actJs, scopeSel, strlen(scopeSel));
            bufStr(&actJs, "})");
        } else {
            bufStr(&actJs, "(() => { const ss = window.__sctl.safeStringify || JSON.stringify; const f = JSON.parse(window.__sctl.fill(");
            jDump(&actJs, jGet(task, "values"), -1);
            bufStr(&actJs, ", {}, ");
            J *chk = jGet(task, "checks");
            if (chk && chk->type == J_ARR) jDump(&actJs, chk, -1);
            else bufStr(&actJs, "[]");
            bufFmt(&actJs, ", %s)); if (!f.ok) return ss(f);", stepAllow ? "true" : "false");
            J *clk = jGet(task, "click");
            if (clk && clk->type == J_STR && clk->n > 0) {
                bool isCss = jStrictBool(task, "css") && strncmp(clk->s, "@e", 2);
                bufStr(&actJs, " const uv = Object.values(f.filled || {}).some(x => x && x.verified === false) || Object.values(f.checked || {}).some(x => x && x.verified === false); if (uv) { f.ok = false; f.error = 'UNVERIFIED_ASYNC_CHECK'; return ss(f); }");
                bufStr(&actJs, " const c = JSON.parse(window.__sctl.click(");
                jsonString(&actJs, clk->s, clk->n);
                bufFmt(&actJs, ", %s, %s, '', false, {})); f.click = c; if (!c.ok) { f.ok = false; if (c.blocked) f.blocked = true; if (c.reason) f.reason = c.reason; return ss(f); }",
                       isCss ? "true" : "false", stepAllow ? "true" : "false");
            }
            bufStr(&actJs, " return ss(f); })()");
        }
        if (wantSnap || taskWaitUntil) {
            Buf snapJs = {0};
            if (wantSnap) buildTaskSnapExpr(task, &snapJs, false, job->compact);
            res = execActionWithSettleOnConn(c, job->timeout, job->deadline, &actJs, wantSnap ? &snapJs : NULL, taskSettle, taskWaitUntil, connOkOut);
            free(snapJs.p);
        } else {
            clearDismissedDialogs(c);
            ensurePageEnabledPipelined(c);
            res = pageJson(evalRuntimeOnConn(c, &actJs));
            attachDismissedDialogs(c, res);
        }
        free(actJs.p);
        if (res && tab) withTab(res, tab);
        }
    }

    if (wantSnap) enforceRequestedSnapshot(res);
    if (wantRead) enforceRequestedRead(res);

    if (!res) {
        if (connOkOut) *connOkOut = false;
        res = jNew(J_OBJ);
        jSet(res, "ok", jBool(false));
        if (tab) { jSet(res, "window", jCopy(jGet(tab, "window"))); jSet(res, "tab", jCopy(jGet(tab, "tab"))); }
        jSet(res, "error", jStr(gErr ? gErr : "Task failed"));
    }
    jSet(res, "index", jInt(idx));
    jSet(res, "op", jStr(op));
    jSet(res, "ms", jInt(msSince(t0)));
    return res;
}

static void parallelRunLoop(ParallelJob *job) {
    for (int g; (g = atomic_fetch_add(&job->nextGroup, 1)) < job->groupCount;) {
        ParallelGroup *grp = &job->groups[g];
        if (grp->isOpen) {
            int idx = grp->indices[0];
            free(gErr); gErr = NULL;
            job->results[idx] = execParallelTaskOnConn(job, idx, job->tasks[idx], NULL, NULL, NULL);
        } else {
            PipeSlot *ps = job->pooledSlots ? job->pooledSlots[g] : NULL;
            Conn local = {.fd = -1};
            Conn *cp = ps ? &ps->conn : &local;
            double remConn = job->deadline - now();
            bool connected = ps ? (remConn > 0) : (remConn > 0 && wsOpenDl(&local, jText(jGet(grp->tab, "wsUrl")), remConn, job->deadline));
            bool slotHealthy = true;
            for (int k = 0; k < grp->count; k++) {
                int idx = grp->indices[k];
                double remTask = job->deadline - now();
                if (!connected || remTask <= 0) {
                    J *errObj = jNew(J_OBJ);
                    jSet(errObj, "ok", jBool(false));
                    jSet(errObj, "index", jInt(idx));
                    jSet(errObj, "op", jStr(jText(jGet(job->tasks[idx], "op"))));
                    jSet(errObj, "window", jCopy(jGet(grp->tab, "window")));
                    jSet(errObj, "tab", jCopy(jGet(grp->tab, "tab")));
                    jSet(errObj, "error", jStr(remTask <= 0 ? "PARALLEL_TIMEOUT" : (gErr ? gErr : "Failed to connect to tab WebSocket")));
                    jSet(errObj, "ms", jInt(0));
                    job->results[idx] = errObj;
                    if (ps && !connected) slotHealthy = false;
                    continue;
                }
                free(gErr); gErr = NULL;
                connSetTimeout(cp, remTask);
                bool connOk = true;
                job->results[idx] = execParallelTaskOnConn(job, idx, job->tasks[idx], grp->tab, cp, &connOk);
                if (!connOk || connIsDead(cp)) {
                    if (ps) {
                        slotHealthy = false;
                        // Fall back to a fresh local connection for remaining tasks in this group.
                        ps = NULL;
                        cp = &local;
                        connected = false;
                    } else {
                        connClose(&local);
                        connected = false;
                    }
                    if (k + 1 < grp->count) {
                        double r2 = job->deadline - now();
                        connected = r2 > 0 && wsOpenDl(&local, jText(jGet(grp->tab, "wsUrl")), r2, job->deadline);
                    }
                }
            }
            if (job->pooledSlots && job->pooledSlots[g]) job->pooledOk[g] = slotHealthy;
            if (local.fd >= 0) connClose(&local);
        }
    }
}

static void *parallelWorker(void *arg) {
    ParallelWorkerArg *wa = arg;
    parallelRunLoop(wa->job);
    wa->job->workerArenas[wa->slot] = gArena;
    gArena = NULL;
    free(gErr); gErr = NULL;
    return NULL;
}

// ---------------------------------------------------------------- open, navigate, wait

static long long msSince(double t0) { return (long long)((now() - t0) * 1000); }

// Polls until the new document (when navTok != NULL) is complete, returning false on timeout or disconnect.
static bool waitLoaded(Conn *c, const char *url, const char *navTok, double deadline) {
    bool expectNonBlank = strncmp(url, "about:", 6) != 0;
    Buf js = {0};
    if (navTok && *navTok) {
        bufFmt(&js, "({rs: document.readyState, href: location.href, sameDoc: window.__sctlNavTok === \"%s\"})", navTok);
    } else {
        bufStr(&js, "({rs: document.readyState, href: location.href, sameDoc: false})");
    }
    while (now() < deadline) {
        double rem = deadline - now();
        connSetTimeout(c, rem);
        Mark m = arenaMark();
        J *st = evalJs(c, js.p, js.n);
        if (!st) {
            bool dead = connIsDead(c);
            arenaReset(m);
            if (dead) { free(js.p); return false; }
            nap(LOAD_POLL_SEC);
            continue;
        }
        J *href = jGet(st, "href");
        bool sameDoc = jTruthy(jGet(st, "sameDoc"));
        bool done = !sameDoc && jEq(jGet(st, "rs"), "complete") && (!expectNonBlank || (jTruthy(href) && !jEq(href, "about:blank")));
        arenaReset(m);
        if (done) { free(js.p); return true; }
        nap(LOAD_POLL_SEC);
    }
    free(js.p);
    setErr("Timed out waiting for page load: %s", url);
    return false;
}

static bool checkNavigateError(J *navRes, const char *url) {
    if (!navRes) return false;
    J *errTxt = jGet(navRes, "errorText");
    if (jTruthy(errTxt)) {
        setErr("Navigation failed for %s: %s", url, jText(errTxt));
        return false;
    }
    return true;
}

static J *openUrlEx(const Client *cl, const char *url, bool wait, bool fast, const Buf *snapCall, bool snapIsRead, SettleMode settleMode, const char *waitUntil, double deadline) {
    double t0 = now();
    bool doWait = wait || fast || snapCall != NULL || waitUntil != NULL;
    bool needAdaptive = (snapCall != NULL && settleMode == SETTLE_ADAPTIVE && !waitUntil);
    bool viaNavigate = fast || needAdaptive;
    const char *initUrl = viaNavigate ? "about:blank" : url;
    Buf path = {0};
    bufStr(&path, "/json/new?");
    for (const char *p = initUrl; *p; p++) {
        if (isalnum((unsigned char)*p) || strchr("-._~", *p)) bufAdd(&path, p, 1);
        else bufFmt(&path, "%%%02X", (unsigned char)*p);
    }
    J *info = httpJson(cl, "PUT", path.p, true);
    free(path.p);
    if (!info) return NULL;
    J *ws = jGet(info, "webSocketDebuggerUrl"), *id = jGet(info, "id"), *got = jGet(info, "url");
    long long waited = 0;
    bool settled = true;
    long long settleMs = 0;
    J *snap = NULL;
    char *snapErr = NULL;
    int openDlgCount = 0;
    char openDlgType[24] = "";
    char openDlgMsg[256] = "";
    if (doWait && !jTruthy(ws)) {
        if (id && jTruthy(id)) setErr("Opened tab missing webSocketDebuggerUrl (opened tab id=%s url=%s)", jText(id), url);
        else setErr("Opened tab missing webSocketDebuggerUrl for %s", url);
        return NULL;
    }
    if (doWait) {
        Conn c = {.fd = -1};
        double remOpen = deadline - now();
        bool ok = false;
        if (remOpen <= 0) setErr("Timed out opening %s", url);
        else ok = wsOpenDl(&c, jText(ws), remOpen, deadline);
        bool fastEnabled = false;
        char *settleScriptId = NULL;
        if (ok && viaNavigate) {
            if (fast) { ok = setFastNetwork(&c, true); fastEnabled = ok; }
            if (ok) ok = cdpCall(&c, "Page.enable", "{}", 2) != NULL;
            if (ok && needAdaptive) settleScriptId = addSettleOnNewDoc(&c);
            if (ok) {
                double remNav = deadline - now();
                if (remNav <= 0) { setErr("Timed out opening %s", url); ok = false; }
                else {
                    connSetTimeout(&c, remNav);
                    Buf navP = {0};
                    bufStr(&navP, "{\"url\": "); jsonString(&navP, url, strlen(url)); bufStr(&navP, "}");
                    J *navRes = cdpCall(&c, "Page.navigate", navP.p, navP.n);
                    free(navP.p);
                    ok = checkNavigateError(navRes, url);
                }
            }
        }
        if (ok) {
            if (!viaNavigate) ensurePageEnabledPipelined(&c);
            if (now() >= deadline) { setErr("Timed out waiting for page load: %s", url); ok = false; }
            else ok = waitLoaded(&c, url, NULL, deadline);
        }
        if (ok && waitUntil != NULL) {
            long long wuMs = 0;
            bool matched = waitChromeUntilText(&c, waitUntil, deadline, &wuMs, NULL);
            settled = matched;
            settleMs = wuMs;
            if (!matched) ok = false;
        }
        if (!ok && id && jTruthy(id)) {
            // C5: Always include created tab id/url on post-create failure so callers don't open duplicate tabs.
            char *prevErr = strdup(gErr ? gErr : "Failed while loading opened tab");
            setErr("%s (opened tab id=%s url=%s)", prevErr, jText(id), url);
            free(prevErr);
        }
        if (!ok) appendDialogToErr(&c);
        char *savedErr = (!ok && gErr) ? strdup(gErr) : NULL;
        if (now() < deadline) {
            removeSettleOnNewDoc(&c, settleScriptId);
            if (fastEnabled) (void)setFastNetwork(&c, false);
        } else {
            free(settleScriptId);
        }
        if (savedErr) { setErr("%s", savedErr); free(savedErr); }
        if (ok && snapCall != NULL) {
            if (needAdaptive) {
                // Adaptive settle: pre-armed before load via addScriptToEvaluateOnNewDocument (~20ms when idle, waits for fetch/XHR/timers).
                double tSettle = now();
                double rem = deadline - tSettle;
                double budget = rem < 2.0 ? rem : 2.0;
                settled = budget > 0 ? waitChromeSettle(&c, budget) : false;
                settleMs = (long long)((now() - tSettle) * 1000);
            }
            double remAfter = deadline - now();
            if (remAfter > 0) connSetTimeout(&c, remAfter);
            snap = pageJson(evalRuntimeOnConn(&c, snapCall));
            if (!snap) snapErr = strdup(gErr ? gErr : (snapIsRead ? "Read failed after open" : "Snapshot failed after open"));
        }
        openDlgCount = c.dismissedDialogs;
        snprintf(openDlgType, sizeof openDlgType, "%s", c.lastDialogType);
        snprintf(openDlgMsg, sizeof openDlgMsg, "%s", c.lastDialogMsg);
        connClose(&c);
        if (!ok) { free(snapErr); return NULL; }
        waited = msSince(t0);
    }
    J *out = jSet(jNew(J_OBJ), "ok", jBool(true));
    jSet(out, "id", id ? jCopy(id) : jStr(""));
    jSet(out, "url", viaNavigate ? jStr(url) : (got ? jCopy(got) : jStr(url)));
    if (fast) jSet(out, "fast", jBool(true));
    if (waitUntil != NULL) jSet(out, "verified", jBool(true));
    if (openDlgCount > 0) {
        J *dlg = jNew(J_OBJ);
        jSet(dlg, "count", jInt(openDlgCount));
        jSet(dlg, "type", jStr(openDlgType[0] ? openDlgType : "alert"));
        jSet(dlg, "message", jStr(openDlgMsg));
        jSet(dlg, "accepted", jBool(false));
        jSet(out, "dialogDismissed", dlg);
    }
    if (snapCall != NULL) {
        jSet(out, "settled", jBool(settled));
        jSet(out, "settleMs", jInt(settleMs));
        jSet(out, snapIsRead ? "read" : "snapshot", snap ? snap : jNew(J_NULL));
        if (snapErr) jSet(out, snapIsRead ? "readError" : "snapshotError", jStr(snapErr));
    }
    free(snapErr);
    return jSet(out, "waitedMs", jInt(waited));
}

static J *openUrl(const Client *cl, const char *url, bool wait, bool fast, const Buf *snapCall, bool snapIsRead, SettleMode settleMode, const char *waitUntil, double timeoutSec) {
    double tSec = timeoutSec > 0 ? timeoutSec : cl->timeout;
    Client localCl = {cl->port, tSec};
    J *out = openUrlEx(&localCl, url, wait, fast, snapCall, snapIsRead, settleMode, waitUntil, now() + tSec);
    if (gPipeMode && out) gLiveDirty = true;
    return out;
}

static J *navigateOnConn(Conn *c, const J *tab, const char *url, bool wait, bool fast, const Buf *snapCall, bool snapIsRead, SettleMode settleMode, const char *waitUntil, double defaultTimeout, double deadline, bool *connOkOut) {
    bool doWait = wait || fast || snapCall != NULL || waitUntil != NULL;
    bool needAdaptive = (snapCall != NULL && settleMode == SETTLE_ADAPTIVE && !waitUntil);
    double prevDl = c->deadline;
    if (prevDl > 0 && prevDl < deadline) deadline = prevDl;
    double t0 = now();
    char navTok[32] = "";
    bool ok = true;
    bool fastEnabled = false;
    bool desync = false;
    char *settleScriptId = NULL;
    double rem0 = deadline - t0;
    if (rem0 <= 0) {
        setErr("Timed out navigating to %s", url);
        if (connOkOut) *connOkOut = false;
        return NULL;
    }
    c->deadline = deadline;
    connSetTimeout(c, rem0);
    clearDismissedDialogs(c);
    if (doWait) {
        snprintf(navTok, sizeof navTok, "nt%u%u", arc4random(), arc4random());
        Buf markJs = {0};
        bufFmt(&markJs, "window.__sctlNavTok=\"%s\"", navTok);
        (void)evalJs(c, markJs.p, markJs.n);
        free(markJs.p);
        if (now() >= deadline) { setErr("Timed out navigating to %s", url); ok = false; desync = true; }
    }
    // Arm the current document before Page.navigate so same-document #hash / SPA navigations are tracked from t=0.
    if (ok && needAdaptive) (void)evalJs(c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
    if (ok && fast) { ok = setFastNetwork(c, true); fastEnabled = ok; }
    if (ok) ok = cdpCall(c, "Page.enable", "{}", 2) != NULL;
    if (ok && needAdaptive) settleScriptId = addSettleOnNewDoc(c);
    Buf p = {0};
    bufStr(&p, "{\"url\": ");
    jsonString(&p, url, strlen(url));
    bufStr(&p, "}");
    J *navRes = NULL;
    if (ok) ok = (navRes = cdpCall(c, "Page.navigate", p.p, p.n)) != NULL &&
                 checkNavigateError(navRes, url);
    free(p.p);
    if (ok && doWait) {
        // CDP includes loaderId for cross-document navigations (even with #hash) and omits it for same-document hash jumps.
        bool expectNewDoc = jTruthy(jGet(navRes, "loaderId"));
        if (now() >= deadline) { setErr("Timed out waiting for page load: %s", url); ok = false; desync = true; }
        else ok = waitLoaded(c, url, expectNewDoc ? navTok : NULL, deadline);
    }
    bool settled = true;
    long long settleMs = 0;
    if (ok && waitUntil != NULL) {
        long long wuMs = 0;
        bool matched = waitChromeUntilText(c, waitUntil, deadline, &wuMs, &desync);
        settled = matched;
        settleMs = wuMs;
        if (!matched) ok = false;
    }
    bool connOk = !desync && (ok || (!connIsDead(c) && now() < deadline));
    char *savedErr = (!ok && gErr) ? strdup(gErr) : NULL;
    if (connOk && now() < deadline) {
        if (settleScriptId) removeSettleOnNewDoc(c, settleScriptId);
        if (fastEnabled) {
            if (!setFastNetwork(c, false)) connOk = false;
        }
    } else {
        free(settleScriptId);
        connOk = false;
    }
    if (savedErr) { setErr("%s", savedErr); free(savedErr); }
    J *snap = NULL;
    char *snapErr = NULL;
    if (ok && snapCall != NULL) {
        if (needAdaptive) {
            // Adaptive settle: pre-armed before load via addScriptToEvaluateOnNewDocument (~20ms when idle, waits for fetch/XHR/timers).
            double tSettle = now();
            double rem = deadline - tSettle;
            double budget = rem < 2.0 ? rem : 2.0;
            settled = budget > 0 ? waitChromeSettle(c, budget) : false;
            settleMs = (long long)((now() - tSettle) * 1000);
        }
        double remAfter = deadline - now();
        if (remAfter <= 0) {
            snapErr = strdup(snapIsRead ? "Read timed out after navigate" : "Snapshot timed out after navigate");
            connOk = false;
        } else {
            connSetTimeout(c, remAfter);
            snap = pageJson(evalRuntimeOnConn(c, snapCall));
            if (!snap) {
                snapErr = strdup(gErr ? gErr : (snapIsRead ? "Read failed after navigate" : "Snapshot failed after navigate"));
                connOk = false;
            }
        }
    }
    c->deadline = prevDl;
    if (connOk) connSetTimeout(c, defaultTimeout);
    if (connOkOut) *connOkOut = connOk;
    if (!ok) { appendDialogToErr(c); free(snapErr); return NULL; }
    J *out = withTab(jSet(jNew(J_OBJ), "ok", jBool(true)), tab);
    jSet(out, "url", jStr(url));
    if (fast) jSet(out, "fast", jBool(true));
    if (waitUntil != NULL) jSet(out, "verified", jBool(true));
    attachDismissedDialogs(c, out);
    if (snapCall != NULL) {
        jSet(out, "settled", jBool(settled));
        jSet(out, "settleMs", jInt(settleMs));
        jSet(out, snapIsRead ? "read" : "snapshot", snap ? snap : jNew(J_NULL));
        if (snapErr) jSet(out, snapIsRead ? "readError" : "snapshotError", jStr(snapErr));
    }
    free(snapErr);
    return jSet(out, "waitedMs", jInt(doWait ? msSince(t0) : 0));
}

static J *navigate(const Client *cl, const char *target, const char *url, bool wait, bool fast, const Buf *snapCall, bool snapIsRead, SettleMode settleMode, const char *waitUntil, double timeoutSec) {
    double tSec = timeoutSec > 0 ? timeoutSec : cl->timeout;
    double dl = now() + tSec;
    Client localCl = {cl->port, tSec};
    Conn c;
    bool borrowed = false;
    J *tab = openTabDl(&localCl, target, &c, &borrowed, true, dl);
    if (!tab) return NULL;
    if (now() >= dl) {
        setErr("Timed out navigating to %s", url);
        releaseTabConn(tab, &c, borrowed, !connIsDead(&c));
        return NULL;
    }
    bool connOk = true;
    J *out = navigateOnConn(&c, tab, url, wait, fast, snapCall, snapIsRead, settleMode, waitUntil, cl->timeout, dl, &connOk);
    releaseTabConn(tab, &c, borrowed, connOk);
    return out;
}

static J *waitFor(const Client *cl, const char *target, const char *expr, double timeout) {
    Conn c;
    bool borrowed = false;
    J *tab = openTab(cl, target, &c, &borrowed);
    if (!tab) return NULL;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    double t0 = now();
    double dl = t0 + timeout;
    double prevDl = c.deadline;
    long long polls = 0;
    Buf js = {0};
    bufStr(&js, "(async () => { try { const v = await ("); bufStr(&js, expr);
    bufStr(&js, "); return { truthy: Boolean(v), value: v === undefined ? null : v }; } catch (e) { return { truthy: false, err: String(e) }; } })()");
    J *out = NULL;
    for (;;) {
        double effDl = (polls == 0 && timeout == 0) ? (t0 + cl->timeout) : dl;
        double rem = effDl - now();
        if (rem <= 0) { setErr("wait timed out after %gs (%lld polls): %s", timeout, polls, expr); break; }
        c.deadline = effDl;
        connSetTimeout(&c, rem);
        Mark m = arenaMark();
        polls++;
        J *res = evalJs(&c, js.p, js.n);
        if (!res) {
            if (now() >= effDl) setErr("wait timed out after %gs (%lld polls): %s", timeout, polls, expr);
            break;
        }
        if (timeout > 0 && now() > dl) { arenaReset(m); setErr("wait timed out after %gs (%lld polls): %s", timeout, polls, expr); break; }
        if (jTruthy(jGet(res, "truthy"))) {
            J *v = jGet(res, "value");
            out = jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "polls", jInt(polls));
            jSet(jSet(out, "waitedMs", jInt(msSince(t0))), "value", v ? jCopy(v) : jNew(J_NULL));
            attachDismissedDialogs(&c, out);
            break;
        }
        arenaReset(m);
        if (now() >= dl) { setErr("wait timed out after %gs (%lld polls): %s", timeout, polls, expr); break; }
        nap(WAIT_POLL_SEC);
    }
    if (!out) appendDialogToErr(&c);
    c.deadline = prevDl;
    if (out) connSetTimeout(&c, cl->timeout);
    free(js.p);
    releaseTabConn(tab, &c, borrowed, out != NULL);
    return out;
}

// ---------------------------------------------------------------- launch, status, stop

static J *status(const Client *cl) {
    J *ver = httpJson(cl, "GET", "/json/version", true), *tabs = ver ? listTabs(cl, "") : NULL;
    J *out = jSet(jNew(J_OBJ), "ok", jBool(true));
    jSet(out, "running", jBool(tabs != NULL));
    jSet(out, "port", jInt(cl->port));
    if (tabs) jSet(out, "browser", jStr(jText(jGet(ver, "Browser"))));
    return jSet(out, "tabCount", jInt(tabs ? countItems(tabs) : 0));
}

static bool makeDirs(const char *path) {
    char tmp[PATH_MAX];
    if (snprintf(tmp, sizeof tmp, "%s", path) >= (int)sizeof tmp) { errno = ENAMETOOLONG; setErrno(); return false; }
    for (char *p = tmp + 1; *p; p++) if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
    struct stat st;
    if ((mkdir(tmp, 0755) && errno != EEXIST) || stat(tmp, &st) || !S_ISDIR(st.st_mode)) { setErrno(); return false; }
    return true;
}

static bool pidPath(int port, char out[PATH_MAX]) {
    char sbuf[PATH_MAX];
    const char *st = stateDir(sbuf);
    if (!st) return false;
    int n = snprintf(out, PATH_MAX, "%s/chrome-%d.pid", st, port);
    if (n <= 0 || n >= PATH_MAX) { errno = ENAMETOOLONG; setErrno(); return false; }
    return true;
}

static J *mergeStatus(J *out, const J *st) {
    for (J *m = st->first; m; m = m->next) jSet(out, m->key, jCopy(m));
    return out;
}

static pid_t gSpawnedChromePids[64];
static int gSpawnedChromeCount = 0;

static void reapAllSpawnedChrome(void) {
    int out = 0;
    for (int i = 0; i < gSpawnedChromeCount; i++) {
        pid_t p = gSpawnedChromePids[i];
        int st = 0;
        pid_t r = waitpid(p, &st, WNOHANG);
        if (r == 0) gSpawnedChromePids[out++] = p;
    }
    gSpawnedChromeCount = out;
}

static void trackSpawnedChrome(pid_t pid) {
    reapAllSpawnedChrome();
    if (pid <= 1) return;
    for (int i = 0; i < gSpawnedChromeCount; i++) {
        if (gSpawnedChromePids[i] == pid) return;
    }
    if (gSpawnedChromeCount < (int)(sizeof(gSpawnedChromePids) / sizeof(gSpawnedChromePids[0]))) {
        gSpawnedChromePids[gSpawnedChromeCount++] = pid;
    }
}

static bool isPidAliveReaping(pid_t pid) {
    if (pid <= 1) return false;
    for (int i = 0; i < gSpawnedChromeCount; i++) {
        if (gSpawnedChromePids[i] == pid) {
            int st = 0;
            pid_t r = waitpid(pid, &st, WNOHANG);
            if (r == 0) return true;
            // Reaped or ECHILD -> dead; remove from tracked list
            gSpawnedChromePids[i] = gSpawnedChromePids[--gSpawnedChromeCount];
            return false;
        }
    }
    if (kill(pid, 0) != 0 && errno != EPERM) return false;
    // Treat zombies owned by another parent (e.g. a separate chrome-ctl pipe) as exited.
    struct kinfo_proc kp;
    size_t ksz = sizeof kp;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    if (sysctl(mib, 4, &kp, &ksz, NULL, 0) == 0 && ksz == sizeof kp && kp.kp_proc.p_stat == SZOMB) {
        return false;
    }
    return true;
}

static J *launchChrome(int port, bool headless, const char *profile, const char *url) {
    reapAllSpawnedChrome();
    Client probe = {port, 2.0};
    J *st = status(&probe);
    if (jTruthy(jGet(st, "running")))
        return mergeStatus(jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "alreadyRunning", jBool(true)), st);
    const char *bin = getenv("CHROME_BIN");
    if (!bin || !*bin) bin = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
    if (access(bin, X_OK)) { setErr("Google Chrome not found at %s", bin); return NULL; }
    char prof[PATH_MAX], sbuf[PATH_MAX], portArg[64], profArg[PATH_MAX + 32], pidFile[PATH_MAX];
    const char *stDir = stateDir(sbuf);
    if (!stDir || !pidPath(port, pidFile)) return NULL;
    if (profile) snprintf(prof, sizeof prof, "%s", profile);
    else if (port == 9222) snprintf(prof, sizeof prof, "%s/chrome-profile", stDir);
    else snprintf(prof, sizeof prof, "%s/chrome-profile-%d", stDir, port);
    if (!makeDirs(stDir) || !makeDirs(prof)) return NULL;
    chmod(prof, 0700);
    snprintf(portArg, sizeof portArg, "--remote-debugging-port=%d", port);
    snprintf(profArg, sizeof profArg, "--user-data-dir=%s", prof);
    const char *argv[16];
    int n = 0;
    argv[n++] = bin; argv[n++] = portArg; argv[n++] = profArg;
    argv[n++] = "--no-first-run"; argv[n++] = "--no-default-browser-check";
    if (headless) {
        argv[n++] = "--headless=new"; argv[n++] = "--disable-gpu";
        argv[n++] = "--disable-background-timer-throttling";
        argv[n++] = "--disable-backgrounding-occluded-windows";
        argv[n++] = "--disable-renderer-backgrounding";
    }
    argv[n++] = url; argv[n] = NULL;
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    for (int fd = 0; fd < 3; fd++) posix_spawn_file_actions_addopen(&fa, fd, "/dev/null", fd ? O_WRONLY : O_RDONLY, 0);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid;
    int rc = posix_spawn(&pid, bin, &fa, &attr, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    if (rc) { errno = rc; setErrno(); return NULL; }
    bool wrotePid = false;
    int fd = open(pidFile, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) { setErrno(); goto spawn_cleanup; }
    fchmod(fd, 0600);
    if (dprintf(fd, "%d\n", pid) < 0) { int e = errno; close(fd); errno = e; setErrno(); unlink(pidFile); goto spawn_cleanup; }
    if (close(fd) != 0) { setErrno(); unlink(pidFile); goto spawn_cleanup; }
    wrotePid = true;
    probe.timeout = 1.0;
    for (double deadline = now() + 10.0; now() < deadline; nap(0.05)) {
        st = status(&probe);
        if (!jTruthy(jGet(st, "running"))) continue;
        trackSpawnedChrome(pid);
        J *out = jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "alreadyRunning", jBool(false));
        jSet(jSet(jSet(out, "pid", jInt(pid)), "headless", jBool(headless)), "profile", jStr(prof));
        return mergeStatus(out, st);
    }
    setErr("Chrome CDP did not start on 127.0.0.1:%d within 10s", port);
spawn_cleanup:
    kill(pid, SIGTERM);
    for (double dl = now() + 2.0; now() < dl; nap(0.02)) {
        if (waitpid(pid, NULL, WNOHANG) != 0 || kill(pid, 0) != 0) break;
    }
    if (kill(pid, 0) == 0) {
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    }
    if (wrotePid) unlink(pidFile);
    return NULL;
}

// A pid file can outlive its Chrome and the number can be reused, so only trust a process started with our port.
static bool isOurChrome(pid_t pid, int port) {
    int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t size = 0;
    if (pid <= 1 || sysctl(mib, 3, NULL, &size, NULL, 0) || !size) return false;
    char *args = must(malloc(size)), want[64];
    int n = snprintf(want, sizeof want, "--remote-debugging-port=%d", port) + 1;
    bool ok = !sysctl(mib, 3, args, &size, NULL, 0) && memmem(args, size, want, (size_t)n);
    free(args);
    return ok;
}

static J *stopChrome(int port) {
    reapAllSpawnedChrome();
    Client probe = {port, 2.0};
    char path[PATH_MAX];
    Buf text = {0};
    pid_t pid = 0;
    bool hasPidPath = pidPath(port, path);
    if (hasPidPath && readFile(path, &text)) {
        pid = (pid_t)atoi(text.p);
        free(text.p);
        text = (Buf){0};
    }
    if (!isOurChrome(pid, port)) pid = 0;
    J *ver = httpJson(&probe, "GET", "/json/version", true);
    Conn c = {.fd = -1};
    bool closed = ver && wsOpen(&c, jText(jGet(ver, "webSocketDebuggerUrl")), probe.timeout) && cdpCall(&c, "Browser.close", "{}", 2);
    connClose(&c);
    if (pid && !closed) kill(pid, SIGTERM);
    bool exited = true;
    if (pid) {
        exited = false;
        for (double deadline = now() + 3.0; now() < deadline; nap(0.025)) {
            if (!isPidAliveReaping(pid)) { exited = true; break; }
        }
        if (!exited) exited = !isPidAliveReaping(pid);
    }
    if (hasPidPath && exited) unlink(path);
    if (pid && !exited) {
        setErr("Chrome PID %d on port %d did not exit within 3s", (int)pid, port);
        return NULL;
    }
    J *out = jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "stopped", jBool((closed || pid) && exited));
    return jSet(jSet(out, "port", jInt(port)), "pid", pid ? jInt(pid) : jNew(J_NULL));
}

// ---------------------------------------------------------------- command line

typedef struct { int argc; char **argv; const char **pos; int npos; const char **flags; int nflags; } Args;

static bool flag(const Args *a, const char *name) {
    for (int i = 0; i < a->nflags; i++) if (!strcmp(a->flags[i], name)) return true;
    return false;
}

static bool isNegativeNumber(const char *s) {
    if (s[0] != '-' || !s[1]) return false;
    char *end = NULL;
    (void)strtod(s, &end);
    return end && *end == '\0';
}

// Splits positionals from flags. `valued` lists flags that take a value; the last value of each is stored in `values`.
// Values of valued flags are never recorded in `a->flags`, so `--wait-until "--allow-submit"` cannot set boolean flags.
static bool parseArgs(int argc, char **argv, const char *const *valued, const char **values, Args *out) {
    Args a = {
        argc, argv,
        alloc(sizeof(char *) * (size_t)(argc + 1)), 0,
        alloc(sizeof(char *) * (size_t)(argc + 1)), 0
    };
    bool stopFlags = false;
    for (int i = 0; i < argc; i++) {
        if (!stopFlags && !strcmp(argv[i], "--")) { stopFlags = true; continue; }
        if (!stopFlags) {
            int v = 0;
            while (valued[v] && strcmp(argv[i], valued[v])) v++;
            if (valued[v]) {
                if (i + 1 >= argc) { setErr("%s requires a value", argv[i]); return false; }
                values[v] = argv[++i];
                continue;
            }
            if (argv[i][0] == '-' && argv[i][1] != '\0' && !isNegativeNumber(argv[i])) {
                a.flags[a.nflags++] = argv[i];
                continue;
            }
        }
        a.pos[a.npos++] = argv[i];
    }
    *out = a;
    return true;
}

static bool strInList(const char *s, const char *const *list) {
    for (int k = 0; list && list[k]; k++) {
        if (!strcmp(s, list[k])) return true;
    }
    return false;
}

static bool validateCmdFlags(const char *cmd, const Args *a, const char *const *valued, const char **values) {
    static const char *const noFlags[] = {NULL};
    static const char *const fLaunch[] = {"--headless", "--profile", NULL};
    static const char *const fTabs[] = {"--tsv", "--urls", "--compact", "--resolve", NULL};
    static const char *const fRead[] = {"--max", "--max-text", "--compact", "--links", "--forms", "--buttons", "--selector", "--scope", "--rows", "--limit", "--main", "--meta", "--find", "--grep", "--context", NULL};
    static const char *const fReadAll[] = {"--max", "--max-text", "--compact", NULL};
    static const char *const fSnap[] = {"--max", "--max-text", "--max-refs", "--compact", "--diff", "--interactive", "--interactive-only", "--selector", "--scope", "--main", "--query", NULL};
    static const char *const fSnapAll[] = {"--max", "--max-text", "--max-refs", "--compact", "--interactive", "--interactive-only", NULL};
    static const char *const fClick[] = {"--css", "--selector", "--scope", "--text", "--strict", "--heal", "--double", "--count", "--hold-ms", "--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fHover[] = {"--css", "--selector", "--scope", "--text", "--strict", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fDrag[] = {"--css", "--steps", "--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fSelect[] = {"--css", "--selector", "--scope", "--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fFill[] = {"--click", "--press", "--set", "--css", "--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fBatch[] = {"--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", "--done-when", "--checkpoint", NULL};
    static const char *const fInspectResume[] = {"--compact", NULL};
    static const char *const fResume[] = {"--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", "--done-when", NULL};
    static const char *const fPress[] = {"--allow-submit", "--meta", "--ctrl", "--alt", "--shift", "--count", "--hold-ms", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fScroll[] = {"--selector", "--scope", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fOpen[] = {"--wait", "--fast", "--snapshot", "--read", "--meta", "--compact", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--selector", "--scope", "--rows", "--limit", "--main", "--find", "--grep", "--context", "--links", "--forms", "--buttons", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fNav[] = {"--wait", "--fast", "--snapshot", "--read", "--meta", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--selector", "--scope", "--rows", "--limit", "--main", "--find", "--grep", "--context", "--links", "--forms", "--buttons", "--settle", "--wait-until", "--timeout", NULL};
    static const char *const fClose[] = {"--force", NULL};
    static const char *const fParallel[] = {"--allow-submit", "--compact", "--timeout", NULL};
    static const char *const fWait[] = {"--ms", "--timeout", NULL};
    static const char *const fScreenshot[] = {"--selector", "--full-page", "--timeout", NULL};
    static const char *const fClickXY[] = {"--selector", "--double", "--right", "--hold-ms", "--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--timeout", NULL};
    static const char *const fDragXY[] = {"--selector", "--steps", "--allow-submit", "--snapshot", "--compact", "--diff", "--interactive", "--interactive-only", "--max", "--max-text", "--max-refs", "--settle", "--timeout", NULL};
    static const char *const fObstacles[] = {"--timeout", NULL};
    static const char *const fDismiss[] = {"--allow-submit", "--timeout", NULL};

    const char *const *allowed = NULL;
    if (!strcmp(cmd, "launch")) allowed = fLaunch;
    else if (!strcmp(cmd, "stop") || !strcmp(cmd, "status") || !strcmp(cmd, "eval")) allowed = noFlags;
    else if (!strcmp(cmd, "scroll")) allowed = fScroll;
    else if (!strcmp(cmd, "tabs") || !strcmp(cmd, "list")) allowed = fTabs;
    else if (!strcmp(cmd, "read") || !strcmp(cmd, "text")) allowed = fRead;
    else if (!strcmp(cmd, "read-all")) allowed = fReadAll;
    else if (!strcmp(cmd, "snapshot")) allowed = fSnap;
    else if (!strcmp(cmd, "snapshot-all")) allowed = fSnapAll;
    else if (!strcmp(cmd, "click")) allowed = fClick;
    else if (!strcmp(cmd, "hover")) allowed = fHover;
    else if (!strcmp(cmd, "drag")) allowed = fDrag;
    else if (!strcmp(cmd, "select") || !strcmp(cmd, "check") || !strcmp(cmd, "uncheck")) allowed = fSelect;
    else if (!strcmp(cmd, "fill")) allowed = fFill;
    else if (!strcmp(cmd, "batch")) allowed = fBatch;
    else if (!strcmp(cmd, "inspect-resume")) allowed = fInspectResume;
    else if (!strcmp(cmd, "resume")) allowed = fResume;
    else if (!strcmp(cmd, "press")) allowed = fPress;
    else if (!strcmp(cmd, "open")) allowed = fOpen;
    else if (!strcmp(cmd, "navigate") || !strcmp(cmd, "goto") || !strcmp(cmd, "reload")) allowed = fNav;
    else if (!strcmp(cmd, "close")) allowed = fClose;
    else if (!strcmp(cmd, "parallel")) allowed = fParallel;
    else if (!strcmp(cmd, "wait")) allowed = fWait;
    else if (!strcmp(cmd, "screenshot")) allowed = fScreenshot;
    else if (!strcmp(cmd, "click-xy")) allowed = fClickXY;
    else if (!strcmp(cmd, "drag-xy")) allowed = fDragXY;
    else if (!strcmp(cmd, "obstacles")) allowed = fObstacles;
    else if (!strcmp(cmd, "dismiss")) allowed = fDismiss;
    else { setErr("Unknown command: %s", cmd); return false; }

    for (int i = 0; i < a->nflags; i++) {
        if (!strInList(a->flags[i], allowed)) {
            setErr("Unknown flag: %s", a->flags[i]);
            return false;
        }
    }
    for (int v = 0; valued[v]; v++) {
        if (values[v] && !strInList(valued[v], allowed)) {
            setErr("Unknown flag: %s", valued[v]);
            return false;
        }
    }
    return true;
}

static bool intArg(const char *name, const char *s, long long *out) {
    if (!s || parseInt(s, out)) return true;
    setErr("%s needs a whole number, got \"%s\"", name, s);
    return false;
}

static void addStr(Buf *b, const char *s) { jsonString(b, s, strlen(s)); }
static const char *boolText(bool v) { return v ? "true" : "false"; }

static int failCode(int code) {
    Buf b = {0};
    bufStr(&b, "{\"ok\": false, \"error\": ");
    addStr(&b, gErr ? gErr : "unknown error");
    bufStr(&b, "}\n");
    errWrite(b.p, b.n);
    free(b.p);
    return code;
}

static int fail(void) { return failCode(2); }
static int usageFail(void) { return failCode(1); }
static int usageErr(const char *usage) { setErr("Usage: chrome-ctl %s", usage); return usageFail(); }
static int show(const J *j) { return j ? printJson(j) : fail(); }

static void printUsage(void) {
    const char *u =
        "Usage: chrome-ctl [--port 9222] <command> [args...]\n"
        "Commands: launch [--headless] [--profile DIR] [url], status, stop, pipe,\n"
        "          tabs [--compact | --resolve TARGET... (pin as id:ID)], read [--selector CSS] [--rows CSS] [--limit N] [--main] [--meta] [--find STR] [--context N] [--compact], read-all [--compact],\n"
        "          snapshot [--selector CSS] [--main] [--query STR] [--compact] [--diff], snapshot-all [--compact],\n"
        "          click [--css] [--double] [--count N] [--hold-ms MS] [--heal] [--compact] [--snapshot], hover <t> <q> [--snapshot], drag <t> <from> <to> [--steps 10] [--snapshot],\n"
        "          select <t> <q> <opt> [--snapshot], check/uncheck <t> <q> [--snapshot],\n"
        "          fill [<json>|--set K=V] [--press KEY] [--click Q] [--snapshot],\n"
        "          press [--meta|--ctrl|--alt|--shift] [--count N] [--hold-ms MS] [--snapshot], scroll <t> <dir|px|@eN|sel> [px] [--selector CSS] [--snapshot], batch [--done-when JSON] [--checkpoint ID] [--compact] [--snapshot], inspect-resume <id>, resume <id>, parallel [--compact], eval, wait [<expr>|--ms MS],\n"
        "          screenshot [--selector CSS] [--full-page], click-xy [--hold-ms MS], drag-xy (activates hidden tabs), obstacles, dismiss [--allow-submit],\n"
        "          open [--wait] [--fast] [--snapshot|--read [--main] [--rows CSS] [--find STR] [--meta] [--compact]],\n"
        "          navigate/reload [--wait] [--fast] [--snapshot|--read [--main] [--rows CSS] [--find STR] [--meta] [--compact]], close\n"
        "Options:  --settle immediate|adaptive, --wait-until STR, --timeout SEC\n"
        "Connects to Chrome/Chromium over CDP WebSockets (--remote-debugging-port).\n";
    outWrite(u, strlen(u));
}

static void printBatchHelp(void) {
    const char *u =
        "Usage: chrome-ctl batch <target> <json-array|-> [--done-when JSON] [--checkpoint ID] [--allow-submit] [--compact] [--snapshot [--interactive] [--compact] [--diff]] [--wait-until STR] [--timeout SEC]\n"
        "Step ops: click, dblclick, check, uncheck, fill (inline click/press/modifiers), select, press, scroll, read (selector/rows/main/find/compact), snapshot, wait, sleep, navigate, click-xy, drag-xy, drag, hover, screenshot\n"
        "Wait op:  {\"op\":\"wait\",\"text\":\"Saved\"|\"selector\":\"#ok\",\"state\":\"visible|enabled|gone|present\",\"timeout\":5}\n"
        "Done-when: --done-when '{\"text\":\"Saved\",\"absent\":\"Loading\",\"selector\":\"#ok\",\"url\":\"/done\",\"timeout\":5}'\n"
        "Resume:   --checkpoint <id>, then chrome-ctl inspect-resume <id> [--compact] or chrome-ctl resume <id> [--allow-submit] [--compact] [--snapshot]\n"
        "Submits require BOTH --allow-submit on CLI and \"allowSubmit\":true on the step.\n";
    outWrite(u, strlen(u));
}

static void printSubcmdHelp(const char *cmd) {
    const char *u = NULL;
    if (!strcmp(cmd, "batch")) { printBatchHelp(); return; }
    else if (!strcmp(cmd, "tabs") || !strcmp(cmd, "list")) u = "Usage: chrome-ctl tabs [needle] [--urls] [--compact|--tsv]\n       chrome-ctl tabs --resolve TARGET...\nResolve 1 to 16 distinct targets to a JSON array of tab IDs. Use id:ID for exact matching.\n";
    else if (!strcmp(cmd, "inspect-resume")) u = "Usage: chrome-ctl inspect-resume <checkpoint-id> [--compact]\nInspects saved batch progress without sending browser input.\n";
    else if (!strcmp(cmd, "resume")) u = "Usage: chrome-ctl resume <checkpoint-id> [--allow-submit] [--done-when JSON] [--compact] [--snapshot [--interactive] [--compact] [--diff]] [--timeout SEC]\nResumes only uncompleted steps (or re-checks done-when) from a saved checkpoint.\n";
    else if (!strcmp(cmd, "drag-xy")) u = "Usage: chrome-ctl drag-xy <target> <x1> <y1> <x2> <y2> [--selector CSS] [--steps 10] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]] [--settle immediate|adaptive] [--timeout SEC]\n";
    else if (!strcmp(cmd, "drag")) u = "Usage: chrome-ctl drag <target> <from> <to> [--css] [--steps 10] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]] [--timeout SEC]\n";
    else if (!strcmp(cmd, "hover")) u = "Usage: chrome-ctl hover <target> (<@eN|text|css>|--selector CSS) [--css] [--selector CSS] [--text] [--strict] [--snapshot [--interactive] [--compact] [--diff]] [--timeout SEC]\n";
    else if (!strcmp(cmd, "click-xy")) u = "Usage: chrome-ctl click-xy <target> <x> <y> [--selector CSS] [--double] [--right] [--hold-ms MS] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]] [--settle immediate|adaptive] [--timeout SEC]\n";
    else if (!strcmp(cmd, "screenshot")) u = "Usage: chrome-ctl screenshot <target> <out.png> [--selector CSS] [--full-page] [--timeout SEC]\n";
    else if (!strcmp(cmd, "select")) u = "Usage: chrome-ctl select <target> <@eN|query|css> <option> [--css] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]]\n";
    else if (!strcmp(cmd, "check") || !strcmp(cmd, "uncheck")) u = "Usage: chrome-ctl check|uncheck <target> <@eN|query|css> [--css] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]]\n";
    else if (!strcmp(cmd, "read") || !strcmp(cmd, "text")) u = "Usage: chrome-ctl read <target> [--selector CSS|--rows CSS [--limit 50]|--main] [--find \"a|b\" [--context 2]] [--meta] [--links] [--forms] [--buttons] [--max 12000] [--compact]\n";
    else if (!strcmp(cmd, "snapshot")) u = "Usage: chrome-ctl snapshot <target> [--interactive] [--compact] [--diff] [--selector CSS|--main] [--query STR] [--max 4000] [--max-refs 150]\n";
    else if (!strcmp(cmd, "click")) u = "Usage: chrome-ctl click <target> (<@eN|text|css>|--selector CSS) [--css] [--selector CSS] [--text] [--strict] [--heal] [--double] [--count N] [--hold-ms MS] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]] [--wait-until STR]\n";
    else if (!strcmp(cmd, "fill")) u = "Usage: chrome-ctl fill <target> (<json|->|--set K=V ...) [--press KEY] [--click Q] [--css] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]]\n";
    else if (!strcmp(cmd, "press")) u = "Usage: chrome-ctl press <target> <key|Control+Shift+Y> [selector] [--meta|--ctrl|--alt|--shift] [--count N] [--hold-ms MS] [--allow-submit] [--snapshot [--interactive] [--compact] [--diff]]\n";
    else if (!strcmp(cmd, "scroll")) u = "Usage: chrome-ctl scroll <target> <down|up|left|right|top|bottom|start|end|px|@eN|selector> [px] [--selector CSS] [--snapshot [--interactive] [--compact] [--diff]]\n";
    else if (!strcmp(cmd, "wait")) u = "Usage: chrome-ctl wait <target> (<js-expr>|--ms MS) [--timeout 15]\n";
    else if (!strcmp(cmd, "reload")) u = "Usage: chrome-ctl reload <target> [--wait] [--fast] [--snapshot|--read [--main|--selector CSS|--rows CSS [--limit 50]] [--find STR] [--context 2] [--meta] [--compact] [--diff]]\n";
    else if (!strcmp(cmd, "parallel")) u = "Usage: chrome-ctl parallel <json-array|-> [--allow-submit] [--compact] [--timeout SEC]\nOps: open, navigate, read, snapshot, eval, wait, click, fill, batch\n";
    else if (!strcmp(cmd, "open")) u = "Usage: chrome-ctl open <url> [--wait] [--fast] [--snapshot|--read [--main|--selector CSS|--rows CSS [--limit 50]] [--find STR] [--context 2] [--meta] [--compact]]\n";
    else if (!strcmp(cmd, "navigate") || !strcmp(cmd, "goto")) u = "Usage: chrome-ctl navigate <target> <url> [--wait] [--fast] [--snapshot|--read [--main|--selector CSS|--rows CSS [--limit 50]] [--find STR] [--context 2] [--meta] [--compact] [--diff]]\n";
    if (u) outWrite(u, strlen(u));
    else printUsage();
}
static int showOk(const J *j) { return !j ? fail() : printJson(j) || jTruthy(jGet(j, "ok")) ? 0 : 3; }

static int showCompactSnap(const J *snap, const char *prefix) {
    if (!snap) return fail();
    J *c = jGet(snap, "compact");
    if (c && c->type == J_STR) {
        if (prefix && *prefix) { outStr(prefix); outChar('\n'); }
        outWrite(c->s, c->n);
        outChar('\n');
        return 0;
    }
    return printJson(snap);
}

static bool mapHasUnverified(const J *obj) {
    if (!obj || obj->type != J_OBJ) return false;
    for (J *e = obj->first; e; e = e->next) {
        if (e->type == J_OBJ) {
            J *v = jGet(e, "verified");
            if (v && v->type == J_FALSE) return true;
        }
    }
    return false;
}

static bool receiptHasUnverified(const J *arr) {
    if (!arr || arr->type != J_ARR) return false;
    for (J *st = arr->first; st; st = st->next) {
        if (st->type == J_OBJ) {
            J *sv = jGet(st, "verified");
            if (sv && sv->type == J_FALSE) return true;
            if (mapHasUnverified(jGet(st, "filled")) || mapHasUnverified(jGet(st, "checked"))) return true;
        }
    }
    return false;
}

static bool receiptHasDataStep(const J *arr) {
    if (!arr || arr->type != J_ARR) return false;
    for (J *st = arr->first; st; st = st->next) {
        if (st->type == J_OBJ && (jEq(jGet(st, "op"), "read") || jEq(jGet(st, "op"), "snapshot"))) {
            return true;
        }
    }
    return false;
}

static void appendActionWarnings(Buf *pfx, const J *out, bool includeUnverified) {
    J *sv = jGet(out, "settled");
    if (sv && sv->type == J_FALSE) {
        if (pfx->n > 0) bufStr(pfx, " ");
        bufStr(pfx, "[unsettled]");
    }
    J *topVer = jGet(out, "verified");
    if (includeUnverified && ((topVer && topVer->type == J_FALSE && jGet(out, "checked") != NULL) ||
        mapHasUnverified(jGet(out, "filled")) || mapHasUnverified(jGet(out, "checked")) ||
        receiptHasUnverified(jGet(out, "receipt")))) {
        if (pfx->n > 0) bufStr(pfx, " ");
        bufStr(pfx, "[unverified-async-check]");
    }
    J *dw = jGet(out, "doneWhen");
    if (dw && dw->type == J_OBJ && jTruthy(jGet(dw, "passed"))) {
        if (pfx->n > 0) bufStr(pfx, " ");
        bufStr(pfx, "[done-when ok]");
    }
    J *dlg = jGet(out, "dialogDismissed");
    if (dlg && dlg->type == J_OBJ) {
        if (pfx->n > 0) bufStr(pfx, " ");
        bufFmt(pfx, "[dialog-dismissed:%s", jText(jGet(dlg, "type")));
        const char *dm = jText(jGet(dlg, "message"));
        if (dm && *dm) { bufStr(pfx, " "); jsonString(pfx, dm, strlen(dm)); }
        bufStr(pfx, "]");
    }
}

static int showCompactActionLine(const J *out, const char *lead) {
    Buf pfx = {0};
    if (lead && *lead) bufStr(&pfx, lead);
    appendActionWarnings(&pfx, out, pfx.n > 0);
    if (pfx.n > 0) outWrite(pfx.p, pfx.n);
    else outStr("ok");
    outChar('\n');
    free(pfx.p);
    return 0;
}

static int showCompactActionSnap(const J *out, const char *lead) {
    Buf pfx = {0};
    if (lead && *lead) bufStr(&pfx, lead);
    appendActionWarnings(&pfx, out, true);
    int rc = showCompactSnap(jGet(out, "snapshot"), pfx.n ? pfx.p : NULL);
    free(pfx.p);
    return rc;
}

static int showCompactActionRead(const J *out) {
    Buf pfx = {0};
    appendActionWarnings(&pfx, out, false);
    int rc = showCompactSnap(jGet(out, "read"), pfx.n ? pfx.p : NULL);
    free(pfx.p);
    return rc;
}

static int cmdTabs(const Client *cl, const Args *a) {
    bool urls = flag(a, "--urls");
    bool tsv = flag(a, "--tsv");
    bool compact = flag(a, "--compact");
    if (flag(a, "--resolve")) {
        if (urls || tsv || compact || !a->npos || a->npos > 16)
            return usageErr("tabs --resolve TARGET... (1 to 16 distinct tabs)");
        J *all = listTabs(cl, ""), *ids = jNew(J_ARR);
        if (!all) return fail();
        for (int i = 0; i < a->npos; i++) {
            const char *target = a->pos[i];
            if (!*target) return usageErr("tabs --resolve requires nonempty targets");
            char pinned[36];
            if (strlen(target) == 32 && strspn(target, "0123456789ABCDEFabcdef") == 32) {
                snprintf(pinned, sizeof pinned, "id:%s", target);
                target = pinned;
            }
            J *tab = pickTabFromList(all, target, cl->port);
            if (!tab) return fail();
            const char *id = jText(jGet(tab, "id"));
            if (!*id) { setErr("Chrome tab has no ID"); return fail(); }
            for (J *other = all->first; other; other = other->next)
                if (other != tab && jEq(jGet(other, "id"), id)) { setErr("Duplicate Chrome tab ID"); return fail(); }
            for (J *prior = ids->first; prior; prior = prior->next)
                if (jEq(prior, id)) { setErr("Multiple targets resolve to the same tab"); return fail(); }
            jPush(ids, jStr(id));
        }
        return printJson(ids);
    }
    if (tsv && compact) { setErr("Cannot combine --tsv and --compact"); return usageFail(); }
    J *tabs = listTabs(cl, a->npos ? a->pos[0] : "");
    if (!tabs) return fail();
    if (gPipeMode && (!a->npos || !*a->pos[0])) {
        poolSyncTabs(tabs);
        if (gBrowserReady && gBrowserPort == cl->port) liveTabsSyncFromList(tabs);
    }
    if (compact) {
        for (J *t = tabs->first; t; t = t->next) {
            J *url = jGet(t, "url"), *title = jGet(t, "title");
            outStr(jGet(t, "window")->s); outChar(':'); outStr(jGet(t, "tab")->s);
            if (jTruthy(jGet(t, "active"))) outChar('*');
            outChar(' ');
            printCompactText(jText(url), url->n, false);
            if (!urls && title && title->n > 0) printCompactText(jText(title), title->n, true);
            outChar('\n');
        }
        return 0;
    }
    if (tsv) {
        for (J *t = tabs->first; t; t = t->next) {
            J *url = jGet(t, "url"), *title = jGet(t, "title");
            outStr(jGet(t, "window")->s); outChar(':'); outStr(jGet(t, "tab")->s); outChar('\t');
            if (!urls) { outStr(jTruthy(jGet(t, "active")) ? "*" : ""); outChar('\t'); }
            printText(jText(url), url->n);
            if (!urls) { outChar('\t'); printText(jText(title), title->n); }
            outChar('\n');
        }
        return 0;
    }
    J *list = jNew(J_ARR);
    const char *full[] = {"window", "tab", "active", "url", "title", "id", NULL};
    const char *brief[] = {"window", "tab", "url", NULL};
    const char **fields = urls ? brief : full;
    for (J *t = tabs->first; t; t = t->next) {
        J *o = jNew(J_OBJ);
        for (int k = 0; fields[k]; k++) jSet(o, fields[k], jCopy(jGet(t, fields[k])));
        jPush(list, o);
    }
    return printJson(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "count", jInt(countItems(list))), "tabs", list));
}

static int cmdEval(const Client *cl, const Args *a) {
    Buf js = {0};
    if (strcmp(a->pos[1], "-")) bufStr(&js, a->pos[1]);
    else if (gPipeMode) bufAdd(&js, gPipeStdin ? gPipeStdin : "", gPipeStdinLen);
    else if (!readFd(STDIN_FILENO, &js)) return fail();
    Conn c;
    bool borrowed = false;
    J *tab = openTab(cl, a->pos[0], &c, &borrowed);
    if (tab) ensurePageEnabledPipelined(&c);
    J *v = tab ? evalJs(&c, js.p, js.n) : NULL;
    releaseTabConn(tab, &c, borrowed, v != NULL);
    free(js.p);
    if (!v) return fail();
    if (v->type == J_STR) printText(v->s, v->n);
    else { Buf b = {0}; jDump(&b, v, -1); outWrite(b.p, b.n); free(b.p); }
    outChar('\n');
    return 0;
}

static int cmdClose(const Client *cl, const Args *a) {
    const char *target = a->npos ? a->pos[0] : "active";
    bool force = flag(a, "--force");
    if ((!*target || !strcmp(target, "active")) && !force) { setErr("Refusing to close active tab without --force"); return fail(); }
    J *tab = resolveTab(cl, target);
    if (!tab) return fail();
    if (!force && jTruthy(jGet(tab, "active"))) { setErr("Refusing to close active tab without --force"); return fail(); }
    const char *closedId = jText(jGet(tab, "id"));
    Buf path = {0};
    bufStr(&path, "/json/close/"); bufStr(&path, closedId);
    if (!httpJson(cl, "GET", path.p, false)) { free(path.p); return fail(); }
    free(path.p);
    // Chrome's /json/close/<id> replies "Target is closing" asynchronously before
    // /json/list drops the target. Poll briefly so an immediate follow-up `tabs`
    // call (or pipe command) never sees the closing zombie tab.
    bool confirmed = false;
    bool sawValidList = false;
    double waitCap = cl->timeout < 1.0 ? cl->timeout : 1.0;
    double deadline = now() + waitCap;
    while (now() < deadline) {
        double remSec = deadline - now();
        if (remSec <= 0) break;
        Client pollCl = {cl->port, remSec < 0.25 ? remSec : 0.25};
        J *rem = httpJson(&pollCl, "GET", "/json/list", true);
        if (!rem || rem->type != J_ARR) {
            free(gErr); gErr = NULL;
            nap(0.02);
            continue;
        }
        sawValidList = true;
        bool still = false;
        for (J *t = rem->first; t; t = t->next) {
            if (!strcmp(jText(jGet(t, "id")), closedId)) { still = true; break; }
        }
        if (!still) { confirmed = true; break; }
        nap(0.01);
    }
    if (gPipeMode) {
        poolDropByWs(jText(jGet(tab, "wsUrl")));
        gLiveDirty = true;
    }
    if (!confirmed) {
        setErr(sawValidList
            ? "Tab %s remained listed after /json/close (close not confirmed)"
            : "Could not confirm tab %s closed (/json/list failed)", closedId);
        return fail();
    }
    J *out = jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "closed", jCopy(jGet(tab, "id")));
    return printJson(jSet(out, "url", jCopy(jGet(tab, "url"))));
}

static bool isAsyncBatchOp(const char *op) {
    return !strcmp(op, "wait") || !strcmp(op, "sleep") || !strcmp(op, "navigate") ||
           !strcmp(op, "click-xy") || !strcmp(op, "drag-xy") || !strcmp(op, "drag") ||
           !strcmp(op, "hover") || !strcmp(op, "screenshot");
}

static double jNumVal(const J *obj, const char *k);
static bool dispatchCdpMouse(Conn *c, const char *type, double x, double y, const char *button, int buttons, int clickCount);
static J *evalRuntimeJsonOnConn(Conn *c, const Buf *call);
static void ensureTabVisibleForInput(Conn *c);
static J *execScreenshotOnConn(Conn *c, const char *outPath, const char *selector, bool fullPage, bool *connOkOut);
static J *execClickXYOnConn(Conn *c, double x, double y, const char *selector, bool isDouble, bool isRight, long long holdMs, bool allowSubmit, int *failCodeOut, bool *connOkOut);
static J *execDragXYOnConn(Conn *c, double x1, double y1, double x2, double y2, const char *selector, int steps, bool allowSubmit, int *failCodeOut, bool *connOkOut);

static bool batchHasAsyncStep(const J *st) {
    if (!st || st->type != J_ARR) return false;
    for (J *step = st->first; step; step = step->next) {
        if (isAsyncBatchOp(jText(jGet(step, "op")))) return true;
    }
    return false;
}

static bool validateBatchSteps(const J *st, const char *ctxPrefix, bool allowEmpty, bool allowAsync) {
    if (!st || st->type != J_ARR || (!allowEmpty && !st->first)) {
        setErr("%s requires %sarray 'steps'", ctxPrefix, allowEmpty ? "" : "non-empty ");
        return false;
    }
    static const char *const stepStrKeys[] = {"ref", "query", "text", "selector", "scope", "rows", "find", "grep", "fallback", "target", "dir", "key", "click", "press", "option", "value", "state", "url", "path", "from", "to", NULL};
    static const char *const stepBoolKeys[] = {"allowSubmit", "css", "fallbackCss", "literalText", "strict", "heal", "double", "doubleClick", "right", "fullPage", "interactiveOnly", "interactive", "diff", "compact", "links", "forms", "buttons", "main", "meta", "fast", NULL};
    static const struct { const char *k; double lo; double hi; } stepNumBounds[] = {
        {"px", -100000.0, 100000.0}, {"max", 0.0, 500000.0}, {"maxText", 0.0, 500000.0},
        {"maxRefs", 1.0, 5000.0}, {"limit", 1.0, 200.0}, {"context", 0.0, 20.0}, {"timeout", 0.0, 60.0}, {"ms", 0.0, 10000.0},
        {"x", -100000.0, 100000.0}, {"y", -100000.0, 100000.0},
        {"x1", -100000.0, 100000.0}, {"y1", -100000.0, 100000.0},
        {"x2", -100000.0, 100000.0}, {"y2", -100000.0, 100000.0},
        {"steps", 1.0, 60.0}, {"count", 1.0, 200.0}, {NULL, 0, 0}
    };
    int si = 0;
    for (J *step = st->first; step; step = step->next, si++) {
        if (step->type != J_OBJ) { setErr("%s step %d must be an object", ctxPrefix, si); return false; }
        if (jContainsNulStr(step)) { setErr("%s step %d must not contain embedded NUL bytes", ctxPrefix, si); return false; }
        J *sopN = jGet(step, "op");
        if (!sopN || sopN->type != J_STR || sopN->n == 0) { setErr("%s step %d missing string 'op'", ctxPrefix, si); return false; }
        for (int ki = 0; stepStrKeys[ki]; ki++) {
            J *sv = jGet(step, stepStrKeys[ki]);
            if (sv && sv->type != J_STR) { setErr("%s step %d '%s' must be a string", ctxPrefix, si, stepStrKeys[ki]); return false; }
        }
        for (int ki = 0; stepBoolKeys[ki]; ki++) {
            J *bv = jGet(step, stepBoolKeys[ki]);
            if (bv && bv->type != J_TRUE && bv->type != J_FALSE) { setErr("%s step %d '%s' must be a boolean", ctxPrefix, si, stepBoolKeys[ki]); return false; }
        }
        for (int ki = 0; stepNumBounds[ki].k; ki++) {
            J *nv = jGet(step, stepNumBounds[ki].k);
            if (nv) {
                char *end = NULL;
                double dv = (nv->type == J_NUM && nv->s) ? strtod(nv->s, &end) : 0.0;
                if (nv->type != J_NUM || !end || *end != '\0' || !isfinite(dv) || dv < stepNumBounds[ki].lo || dv > stepNumBounds[ki].hi) {
                    setErr("%s step %d '%s' must be a number between %.0f and %.0f", ctxPrefix, si, stepNumBounds[ki].k, stepNumBounds[ki].lo, stepNumBounds[ki].hi);
                    return false;
                }
            }
        }
        const char *sop = sopN->s;
        if (jGet(step, "count") && strcmp(sop, "click") && strcmp(sop, "dblclick") && strcmp(sop, "press")) {
            setErr("%s step %d (%s) does not support 'count'", ctxPrefix, si, sop);
            return false;
        }
        if (!strcmp(sop, "click") || !strcmp(sop, "dblclick") || !strcmp(sop, "check") || !strcmp(sop, "uncheck")) {
            J *q = jGet(step, "ref"); if (!q) q = jGet(step, "query"); if (!q) q = jGet(step, "text"); if (!q) q = jGet(step, "selector");
            if (!q || q->type != J_STR || q->n == 0) { setErr("%s step %d (%s) requires ref/query/text/selector", ctxPrefix, si, sop); return false; }
            J *cntN = jGet(step, "count");
            if (cntN) {
                double cv = strtod(cntN->s, NULL);
                if (floor(cv) != cv) { setErr("%s step %d (%s) 'count' must be an integer between 1 and 200", ctxPrefix, si, sop); return false; }
                if (cv > 1.0 && jTruthy(jGet(step, "allowSubmit"))) { setErr("%s step %d (%s) count > 1 cannot be combined with allowSubmit", ctxPrefix, si, sop); return false; }
            }
        } else if (!strcmp(sop, "select")) {
            J *q = jGet(step, "ref"); if (!q) q = jGet(step, "query"); if (!q) q = jGet(step, "selector");
            J *ov = jGet(step, "option"); if (!ov) ov = jGet(step, "value");
            if (!q || q->type != J_STR || q->n == 0 || !ov || ov->type != J_STR || ov->n == 0) {
                setErr("%s step %d (select) requires ref/query/selector and option/value", ctxPrefix, si);
                return false;
            }
        } else if (!strcmp(sop, "fill")) {
            if (jGet(step, "files") || jGet(step, "_filesData")) { setErr("%s step %d (fill) 'files' upload is not supported in batch", ctxPrefix, si); return false; }
            J *fv = jGet(step, "values");
            J *fc = jGet(step, "checks");
            if (fv && fv->type != J_OBJ) { setErr("%s step %d (fill) 'values' must be an object", ctxPrefix, si); return false; }
            if (fc) {
                if (fc->type != J_ARR) { setErr("%s step %d (fill) 'checks' must be an array of strings", ctxPrefix, si); return false; }
                for (J *ci = fc->first; ci; ci = ci->next) {
                    if (ci->type != J_STR || ci->n == 0) { setErr("%s step %d (fill) 'checks' entries must be non-empty strings", ctxPrefix, si); return false; }
                }
            }
            if (!fv && (!fc || !fc->first)) { setErr("%s step %d (fill) requires 'values' or non-empty 'checks'", ctxPrefix, si); return false; }
            J *fmod = jGet(step, "modifiers");
            if (fmod) {
                if (fmod->type != J_OBJ) { setErr("%s step %d (fill) 'modifiers' must be a JSON object", ctxPrefix, si); return false; }
                for (J *mv = fmod->first; mv; mv = mv->next) {
                    if (mv->type != J_TRUE && mv->type != J_FALSE) {
                        setErr("%s step %d (fill) 'modifiers' values must be JSON booleans", ctxPrefix, si);
                        return false;
                    }
                }
            }
        } else if (!strcmp(sop, "press")) {
            J *k = jGet(step, "key");
            if (!k || k->type != J_STR || k->n == 0) { setErr("%s step %d (press) requires string 'key'", ctxPrefix, si); return false; }
            J *cntN = jGet(step, "count");
            if (cntN) {
                double cv = strtod(cntN->s, NULL);
                if (floor(cv) != cv) { setErr("%s step %d (press) 'count' must be an integer between 1 and 200", ctxPrefix, si); return false; }
                if (cv > 1.0 && jTruthy(jGet(step, "allowSubmit"))) { setErr("%s step %d (press) count > 1 cannot be combined with allowSubmit", ctxPrefix, si); return false; }
            }
            J *mod = jGet(step, "modifiers");
            if (mod) {
                if (mod->type != J_OBJ) { setErr("%s step %d (press) 'modifiers' must be a JSON object", ctxPrefix, si); return false; }
                for (J *mv = mod->first; mv; mv = mv->next) {
                    if (mv->type != J_TRUE && mv->type != J_FALSE) {
                        setErr("%s step %d (press) 'modifiers' values must be JSON booleans", ctxPrefix, si);
                        return false;
                    }
                }
            }
        } else if (!strcmp(sop, "scroll") || !strcmp(sop, "read") || !strcmp(sop, "snapshot")) {
            // Validated above via stepStrKeys/stepBoolKeys/stepNumBounds.
        } else if (allowAsync && !strcmp(sop, "wait")) {
            J *wt = jGet(step, "text");
            J *ws = jGet(step, "selector");
            if ((!wt || wt->n == 0) && (!ws || ws->n == 0)) {
                setErr("%s step %d (wait) requires non-empty 'text' or 'selector'", ctxPrefix, si);
                return false;
            }
            J *wst = jGet(step, "state");
            if (wst && strcmp(wst->s, "visible") && strcmp(wst->s, "enabled") && strcmp(wst->s, "gone") && strcmp(wst->s, "hidden") && strcmp(wst->s, "present")) {
                setErr("%s step %d (wait) 'state' must be visible|enabled|gone|hidden|present", ctxPrefix, si);
                return false;
            }
        } else if (allowAsync && !strcmp(sop, "sleep")) {
            if (!jGet(step, "ms")) { setErr("%s step %d (sleep) requires 'ms'", ctxPrefix, si); return false; }
        } else if (allowAsync && !strcmp(sop, "navigate")) {
            J *u = jGet(step, "url");
            if (!u || u->n == 0) { setErr("%s step %d (navigate) requires non-empty 'url'", ctxPrefix, si); return false; }
        } else if (allowAsync && !strcmp(sop, "click-xy")) {
            if (!jGet(step, "x") || !jGet(step, "y")) { setErr("%s step %d (click-xy) requires numeric 'x' and 'y'", ctxPrefix, si); return false; }
        } else if (allowAsync && !strcmp(sop, "drag-xy")) {
            if (!jGet(step, "x1") || !jGet(step, "y1") || !jGet(step, "x2") || !jGet(step, "y2")) {
                setErr("%s step %d (drag-xy) requires numeric 'x1','y1','x2','y2'", ctxPrefix, si);
                return false;
            }
        } else if (allowAsync && !strcmp(sop, "drag")) {
            J *fr = jGet(step, "from"), *to = jGet(step, "to");
            if (!fr || fr->n == 0 || !to || to->n == 0) {
                setErr("%s step %d (drag) requires non-empty string 'from' and 'to'", ctxPrefix, si);
                return false;
            }
        } else if (allowAsync && !strcmp(sop, "hover")) {
            J *q = jGet(step, "ref"); if (!q) q = jGet(step, "query"); if (!q) q = jGet(step, "text"); if (!q) q = jGet(step, "selector");
            if (!q || q->type != J_STR || q->n == 0) {
                setErr("%s step %d (hover) requires ref/query/text/selector", ctxPrefix, si);
                return false;
            }
        } else if (allowAsync && !strcmp(sop, "screenshot")) {
            J *sp = jGet(step, "path");
            if (!sp || sp->n == 0) { setErr("%s step %d (screenshot) requires non-empty 'path'", ctxPrefix, si); return false; }
        } else {
            setErr("%s step %d has unsupported op \"%s\"", ctxPrefix, si, sop);
            return false;
        }
    }
    return true;
}

static bool isBatchMutatingOp(const char *op) {
    return !strcmp(op, "click") || !strcmp(op, "dblclick") || !strcmp(op, "fill") ||
           !strcmp(op, "select") || !strcmp(op, "press") || !strcmp(op, "check") ||
           !strcmp(op, "uncheck") || !strcmp(op, "upload") ||
           !strcmp(op, "click-xy") || !strcmp(op, "drag-xy") ||
           !strcmp(op, "drag") || !strcmp(op, "hover");
}

static bool hasPendingReadOrShot(const J *cur) {
    for (const J *st = cur; st; st = st->next) {
        const char *op = jText(jGet(st, "op"));
        if (!strcmp(op, "read") || !strcmp(op, "snapshot") || !strcmp(op, "screenshot")) return true;
        if (!strcmp(op, "wait") || !strcmp(op, "sleep") || !strcmp(op, "navigate")) return false;
    }
    return false;
}

static bool batchHasMidReadAfterMut(const J *steps) {
    bool sawMut = false;
    for (J *st = steps ? steps->first : NULL; st; st = st->next) {
        const char *op = jText(jGet(st, "op"));
        if (isBatchMutatingOp(op)) sawMut = true;
        else if (sawMut && (!strcmp(op, "read") || !strcmp(op, "snapshot") || !strcmp(op, "screenshot"))) return true;
        else if (!strcmp(op, "wait") || !strcmp(op, "sleep") || !strcmp(op, "navigate")) sawMut = false;
    }
    return false;
}

static bool validateCheckpointId(const char *id) {
    if (!id || !*id) { setErr("checkpoint id must be non-empty"); return false; }
    size_t n = strlen(id);
    if (n > 64 || !strcmp(id, ".") || !strcmp(id, "..")) {
        setErr("invalid checkpoint id \"%s\" (use 1-64 chars from [A-Za-z0-9._-])", id);
        return false;
    }
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)id[i];
        if (!(isalnum(c) || c == '.' || c == '_' || c == '-')) {
            setErr("invalid checkpoint id \"%s\" (use 1-64 chars from [A-Za-z0-9._-])", id);
            return false;
        }
    }
    return true;
}

static bool parseDoneWhenSpec(const char *raw, J **outSpec) {
    *outSpec = NULL;
    if (!raw || !*raw) { setErr("--done-when requires a JSON object"); return false; }
    J *spec = jParse(raw, strlen(raw));
    if (!spec || spec->type != J_OBJ) { setErr("--done-when must be a JSON object"); return false; }
    if (jContainsNulStr(spec)) { setErr("--done-when must not contain embedded NUL bytes"); return false; }
    static const char *const allowed[] = {"text", "absent", "selector", "url", "state", "timeout", NULL};
    bool hasCond = false;
    for (J *c = spec->first; c; c = c->next) {
        if (!c->key || !strInList(c->key, allowed)) {
            setErr("--done-when has unsupported key \"%s\"", c->key ? c->key : "");
            return false;
        }
        if (!strcmp(c->key, "text") || !strcmp(c->key, "absent") || !strcmp(c->key, "selector") || !strcmp(c->key, "url")) {
            if (c->type != J_STR || c->n == 0) {
                setErr("--done-when '%s' must be a non-empty string", c->key);
                return false;
            }
            hasCond = true;
        } else if (!strcmp(c->key, "state")) {
            if (c->type != J_STR || (strcmp(c->s, "visible") && strcmp(c->s, "enabled") && strcmp(c->s, "gone") && strcmp(c->s, "hidden") && strcmp(c->s, "present"))) {
                setErr("--done-when 'state' must be visible|enabled|gone|hidden|present");
                return false;
            }
        } else if (!strcmp(c->key, "timeout")) {
            char *end = NULL;
            double d = (c->type == J_NUM && c->s) ? strtod(c->s, &end) : -1.0;
            if (c->type != J_NUM || !end || *end != '\0' || !isfinite(d) || d < 0.0 || d > 60.0) {
                setErr("--done-when 'timeout' must be a number between 0 and 60");
                return false;
            }
        }
    }
    if (jGet(spec, "state") && !jGet(spec, "selector")) {
        setErr("--done-when 'state' requires 'selector'");
        return false;
    }
    if (!hasCond) {
        setErr("--done-when requires at least one of 'text', 'absent', 'selector', or 'url'");
        return false;
    }
    *outSpec = spec;
    return true;
}

static bool ensureDir0700(const char *path, bool createDir) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (!createDir) { setErr("checkpoint dir does not exist: %s", path); return false; }
        if (mkdir(path, 0700) != 0 && errno != EEXIST) {
            setErr("cannot create checkpoint dir %s: %s", path, strerror(errno));
            return false;
        }
    }
    int dfd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dfd < 0) { setErr("checkpoint path is not a safe directory: %s", path); return false; }
    struct stat fst;
    if (fstat(dfd, &fst) != 0 || !S_ISDIR(fst.st_mode) || fst.st_uid != getuid()) {
        close(dfd);
        setErr("checkpoint dir not owned by current user: %s", path);
        return false;
    }
    if ((fst.st_mode & 077) != 0) {
        if (createDir) {
            if (fchmod(dfd, 0700) != 0) {
                close(dfd);
                setErr("cannot tighten checkpoint dir mode to 0700: %s", path);
                return false;
            }
        } else {
            close(dfd);
            setErr("refusing insecure checkpoint dir permissions (expected 0700): %s", path);
            return false;
        }
    }
    close(dfd);
    return true;
}

static void sanitizeCheckpointUrl(const char *url, char *out, size_t outSz) {
    if (!out || outSz == 0) return;
    out[0] = '\0';
    if (!url || !*url) return;
    const char *q = strpbrk(url, "?#");
    size_t n = q ? (size_t)(q - url) : strlen(url);
    // Strip userinfo (scheme://user:pass@host -> scheme://host)
    const char *schemeEnd = strstr(url, "://");
    if (schemeEnd && (size_t)(schemeEnd - url) < n) {
        const char *authStart = schemeEnd + 3;
        const char *pathStart = memchr(authStart, '/', n - (size_t)(authStart - url));
        const char *authEnd = pathStart ? pathStart : (url + n);
        const char *at = memchr(authStart, '@', (size_t)(authEnd - authStart));
        if (at) {
            size_t pfxLen = (size_t)(authStart - url);
            size_t restLen = (size_t)((url + n) - (at + 1));
            if (pfxLen + restLen >= outSz) restLen = (pfxLen < outSz - 1) ? (outSz - 1 - pfxLen) : 0;
            if (pfxLen < outSz - 1) {
                memcpy(out, url, pfxLen);
                if (restLen) memcpy(out + pfxLen, at + 1, restLen);
                out[pfxLen + restLen] = '\0';
            }
            return;
        }
    }
    if (n >= outSz) n = outSz - 1;
    memcpy(out, url, n);
    out[n] = '\0';
}

static bool resolveCheckpointPath(const char *id, bool createDir, char *outPath, size_t outSz) {
    if (!validateCheckpointId(id)) return false;
    char base[PATH_MAX];
    const char *stateDir = getenv("MAC_USE_STATE_DIR");
    if (stateDir && *stateDir) {
        if (snprintf(base, sizeof(base), "%s", stateDir) >= (int)sizeof(base)) { setErr("checkpoint path too long"); return false; }
        if (!ensureDir0700(base, createDir)) return false;
    } else {
        const char *home = getenv("HOME");
        if (!home || !*home) { setErr("HOME not set for checkpoint storage"); return false; }
        char cacheDir[PATH_MAX];
        if (snprintf(cacheDir, sizeof(cacheDir), "%s/.cache", home) >= (int)sizeof(cacheDir)) { setErr("checkpoint path too long"); return false; }
        if (createDir) (void)mkdir(cacheDir, 0700);
        if (snprintf(base, sizeof(base), "%s/.cache/mac-use", home) >= (int)sizeof(base)) { setErr("checkpoint path too long"); return false; }
        if (!ensureDir0700(base, createDir)) return false;
    }
    char cpDir[PATH_MAX];
    if (snprintf(cpDir, sizeof(cpDir), "%s/checkpoints", base) >= (int)sizeof(cpDir)) { setErr("checkpoint path too long"); return false; }
    if (!ensureDir0700(cpDir, createDir)) return false;
    if (snprintf(outPath, outSz, "%s/chrome-%s.json", cpDir, id) >= (int)outSz) { setErr("checkpoint path too long"); return false; }
    return true;
}

static bool writeFileAtomic0600(const char *destPath, const char *data, size_t len) {
    char tmpPath[PATH_MAX];
    if (snprintf(tmpPath, sizeof(tmpPath), "%s.tmp.XXXXXX", destPath) >= (int)sizeof(tmpPath)) {
        setErr("checkpoint temp path too long");
        return false;
    }
    int fd = mkstemp(tmpPath);
    if (fd < 0) { setErr("mkstemp failed for checkpoint: %s", strerror(errno)); return false; }
    (void)fchmod(fd, 0600);
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w > 0) off += (size_t)w;
        else if (w < 0 && errno == EINTR) continue;
        else { close(fd); unlink(tmpPath); setErr("checkpoint write failed: %s", strerror(errno)); return false; }
    }
    if (close(fd) != 0) { unlink(tmpPath); setErr("checkpoint close failed"); return false; }
    if (rename(tmpPath, destPath) != 0) { unlink(tmpPath); setErr("checkpoint rename failed: %s", strerror(errno)); return false; }
    return true;
}

static J *loadCheckpointFile(const char *id, int *failCodeOut) {
    *failCodeOut = 2;
    if (!validateCheckpointId(id)) { *failCodeOut = 1; return NULL; }
    char path[PATH_MAX];
    if (!resolveCheckpointPath(id, false, path, sizeof(path))) {
        if (gErr && strstr(gErr, "does not exist")) {
            setErr("CHECKPOINT_NOT_FOUND: %s", id);
            *failCodeOut = 2;
        } else {
            *failCodeOut = 1;
        }
        return NULL;
    }
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        if (errno == ENOENT) { setErr("CHECKPOINT_NOT_FOUND: %s", id); *failCodeOut = 2; }
        else { setErr("cannot open checkpoint %s: %s", id, strerror(errno)); *failCodeOut = 1; }
        return NULL;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid()) {
        close(fd);
        setErr("refusing non-regular or foreign-owned checkpoint: %s", id);
        *failCodeOut = 1;
        return NULL;
    }
    if ((st.st_mode & 077) != 0) {
        close(fd);
        setErr("refusing insecure checkpoint file permissions (expected 0600): %s", id);
        *failCodeOut = 1;
        return NULL;
    }
    if (st.st_size <= 0 || st.st_size > 4 * 1024 * 1024) {
        close(fd);
        setErr("invalid checkpoint file size: %s", id);
        *failCodeOut = 1;
        return NULL;
    }
    size_t cap = (size_t)st.st_size;
    char *buf = (char *)malloc(cap + 1);
    if (!buf) { close(fd); setErr("oom reading checkpoint"); *failCodeOut = 2; return NULL; }
    size_t got = 0;
    while (got < cap) {
        ssize_t r = read(fd, buf + got, cap - got);
        if (r > 0) got += (size_t)r;
        else if (r == 0) break;
        else if (errno == EINTR) continue;
        else { free(buf); close(fd); setErr("read error on checkpoint %s", id); *failCodeOut = 2; return NULL; }
    }
    close(fd);
    buf[got] = '\0';
    J *doc = jParse(buf, got);
    free(buf);
    if (!doc || doc->type != J_OBJ) {
        setErr("corrupt checkpoint JSON: %s", id);
        *failCodeOut = 1;
        return NULL;
    }
    return doc;
}

static void sanitizeCheckpointTarget(const char *target, char *out, size_t outSz) {
    if (!out || outSz == 0) return;
    out[0] = '\0';
    if (!target || !*target) { snprintf(out, outSz, "active"); return; }
    // G4: If target looks like a URL or contains query/fragment/userinfo, strip secrets via sanitizeCheckpointUrl.
    if (strstr(target, "://") || strchr(target, '?') || strchr(target, '#') || strchr(target, '@')) {
        sanitizeCheckpointUrl(target, out, outSz);
        if (!out[0]) snprintf(out, outSz, "active");
        return;
    }
    snprintf(out, outSz, "%s", target);
}

// G20: Non-blocking per-checkpoint advisory lock covering load + running transition.
// Returns fd >= 0 on success, -2 if already locked by another run, -1 on I/O error.
static int lockChromeCheckpoint(const char *id) {
    char path[PATH_MAX];
    if (!resolveCheckpointPath(id, true, path, sizeof(path))) return -1;
    char lpath[PATH_MAX];
    int n = snprintf(lpath, sizeof(lpath), "%s.lock", path);
    if (n <= 0 || (size_t)n >= sizeof(lpath)) { setErr("checkpoint lock path too long"); return -1; }
    int fd = open(lpath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) { setErr("cannot open checkpoint lock '%s': %s", lpath, strerror(errno)); return -1; }
    (void)fchmod(fd, 0600);
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int e = errno;
        close(fd);
        if (e == EWOULDBLOCK || e == EAGAIN) return -2;
        setErr("cannot lock checkpoint '%s': %s", id, strerror(e));
        return -1;
    }
    return fd;
}

static void unlockChromeCheckpoint(int fd) {
    if (fd >= 0) {
        (void)flock(fd, LOCK_UN);
        close(fd);
    }
}

static void sanitizeCheckpointError(const char *err, char *out, size_t outSz) {
    if (!out || outSz == 0) return;
    out[0] = '\0';
    if (!err || !*err) return;
    if (!strncmp(err, "wait-until timed out", 20)) {
        snprintf(out, outSz, "wait-until timed out");
        return;
    }
    // G4/C8: Omit raw URLs from saved navigation errors completely (prevents leaks via spaces, uppercase HTTP://, or exotic params).
    if (!strncmp(err, "Navigation failed for ", 22)) {
        const char *ne = strstr(err, "net::");
        if (ne) {
            size_t n = 0;
            while (ne[n] && !isspace((unsigned char)ne[n]) && n < 120) n++;
            snprintf(out, outSz, "Navigation failed: %.*s", (int)n, ne);
        } else {
            snprintf(out, outSz, "Navigation failed");
        }
        return;
    }
    if (!strncmp(err, "Timed out navigating to ", 24) || !strncmp(err, "Navigation timed out", 20)) {
        snprintf(out, outSz, "Navigation timed out");
        return;
    }
    // Generic fallback: case-insensitively scrub query/fragment/userinfo from any embedded URL.
    size_t di = 0;
    const char *p = err;
    while (*p && di + 1 < outSz) {
        const char *u = NULL;
        const char *h1 = strcasestr(p, "https://");
        const char *h2 = strcasestr(p, "http://");
        const char *h3 = strcasestr(p, "file://");
        if (h1 && (!u || h1 < u)) u = h1;
        if (h2 && (!u || h2 < u)) u = h2;
        if (h3 && (!u || h3 < u)) u = h3;
        if (!u) {
            size_t rem = strlen(p);
            if (rem > outSz - 1 - di) rem = outSz - 1 - di;
            memcpy(out + di, p, rem);
            di += rem;
            break;
        }
        size_t pre = (size_t)(u - p);
        if (pre > outSz - 1 - di) pre = outSz - 1 - di;
        memcpy(out + di, p, pre);
        di += pre;
        const char *ue = u;
        while (*ue && !isspace((unsigned char)*ue) && *ue != '"') ue++;
        size_t ulen = (size_t)(ue - u);
        char rawU[1024], cleanU[1024];
        if (ulen >= sizeof(rawU)) ulen = sizeof(rawU) - 1;
        memcpy(rawU, u, ulen);
        rawU[ulen] = '\0';
        sanitizeCheckpointUrl(rawU, cleanU, sizeof(cleanU));
        size_t clen = strlen(cleanU);
        if (clen > outSz - 1 - di) clen = outSz - 1 - di;
        memcpy(out + di, cleanU, clen);
        di += clen;
        p = ue;
    }
    out[di] = '\0';
}

static int computeCompletedSteps(const J *out, int stepOffset) {
    J *rec = jGet(out, "receipt");
    if (!rec || rec->type != J_ARR) return 0;
    bool hasFailedStep = false;
    long long failedStep = -1;
    J *fs = jGet(out, "failedStep");
    if (fs && fs->type == J_NUM && fs->s) {
        hasFailedStep = true;
        failedStep = strtoll(fs->s, NULL, 10);
    }
    int okSteps = 0;
    J *lastOk = NULL;
    for (J *ri = rec->first; ri; ri = ri->next) {
        long long stIdx = jIntOr(ri, "step", (long long)(stepOffset + okSteps));
        // C6/G6: When failedStep is set, trust it as the cutoff so an earlier verified:false
        // step that was subsequently verified by a following wait step never causes later clicks to replay.
        if (hasFailedStep && stIdx >= failedStep) break;
        if (!jTruthy(jGet(ri, "ok"))) break;
        okSteps++;
        lastOk = ri;
    }
    // C20/G6: Only hold back a trailing unverified step when the batch did NOT succeed overall (out.ok is false),
    // so a completed single-step ARIA check stays consistent (completedSteps == totalSteps == 1).
    if (!hasFailedStep && !jTruthy(jGet(out, "ok")) && lastOk && okSteps > 0) {
        bool isUvErr = !strcmp(jText(jGet(out, "error")), "UNVERIFIED_ASYNC_CHECK");
        J *sv = jGet(lastOk, "verified");
        bool lastUnverified = (sv && sv->type == J_FALSE) ||
                              mapHasUnverified(jGet(lastOk, "filled")) ||
                              mapHasUnverified(jGet(lastOk, "checked"));
        if (isUvErr || lastUnverified) okSteps--;
    }
    return okSteps;
}

static bool saveChromeCheckpoint(const char *id, const char *target, const char *tabId, const J *allSteps, int completedSteps,
                                 const J *completedReceipt, const J *out, const J *doneWhen, const char *waitUntil, bool isRunning) {
    char path[PATH_MAX];
    if (!resolveCheckpointPath(id, true, path, sizeof(path))) return false;
    int totalSteps = 0;
    for (const J *st = allSteps ? allSteps->first : NULL; st; st = st->next) totalSteps++;
    bool ok = !isRunning && out && jTruthy(jGet(out, "ok"));
    bool indet = !isRunning && out && jTruthy(jGet(out, "indeterminate"));
    const char *errStr = (!isRunning && out) ? jText(jGet(out, "error")) : "";
    bool hasPostCond = (doneWhen != NULL) || (waitUntil && *waitUntil);
    const char *status = isRunning ? "running"
                       : (indet ? "indeterminate"
                          : (ok ? "completed"
                             : (!strcmp(errStr, "DONE_WHEN_FAILED") || (completedSteps >= totalSteps && hasPostCond) ? "done_when_failed" : "failed")));
    const char *nextAct = (isRunning || indet) ? "inspect"
                        : (ok ? "completed" : (completedSteps >= totalSteps && hasPostCond ? "verify-done" : "resume"));

    const char *rawUrl = (!isRunning && out) ? jText(jGet(out, "url")) : "";
    for (const J *ri = completedReceipt ? completedReceipt->first : NULL; ri; ri = ri->next) {
        J *ru = jGet(ri, "url");
        if (ru && ru->type == J_STR && ru->n > 0) rawUrl = ru->s;
    }
    char safeUrl[1024];
    sanitizeCheckpointUrl(rawUrl, safeUrl, sizeof(safeUrl));
    char safeTarget[1024];
    sanitizeCheckpointTarget(target, safeTarget, sizeof(safeTarget));

    J *cp = jNew(J_OBJ);
    jSet(cp, "version", jInt(1));
    jSet(cp, "tool", jStr("chrome-ctl"));
    jSet(cp, "checkpointId", jStr(id));
    jSet(cp, "status", jStr(status));
    jSet(cp, "target", jStr(safeTarget));
    if (tabId && *tabId) jSet(cp, "tabId", jStr(tabId));
    if (safeUrl[0]) jSet(cp, "url", jStr(safeUrl));
    jSet(cp, "totalSteps", jInt(totalSteps));
    jSet(cp, "completedSteps", jInt(completedSteps));
    if (!ok && !isRunning && out) {
        J *fs = jGet(out, "failedStep");
        if (fs && fs->type == J_NUM) jSet(cp, "failedStep", jCopy(fs));
        if (errStr && *errStr) {
            char safeErr[1024];
            sanitizeCheckpointError(errStr, safeErr, sizeof(safeErr));
            if (safeErr[0]) jSet(cp, "error", jStr(safeErr));
        }
    }
    jSet(cp, "nextAction", jStr(nextAct));
    // G4: Clear raw doneWhen / waitUntil / remainingSteps once completed so no sensitive values linger on disk.
    if (!ok) {
        if (doneWhen) jSet(cp, "doneWhen", jCopy(doneWhen));
        if (waitUntil && *waitUntil) jSet(cp, "waitUntil", jStr(waitUntil));
    }
    if (!isRunning && out && jGet(out, "doneWhen") && jGet(out, "doneWhen")->type == J_OBJ) {
        J *dwr = jGet(out, "doneWhen");
        J *safeDw = jNew(J_OBJ);
        if (jGet(dwr, "passed")) jSet(safeDw, "passed", jCopy(jGet(dwr, "passed")));
        if (jGet(dwr, "waitedMs")) jSet(safeDw, "waitedMs", jCopy(jGet(dwr, "waitedMs")));
        if (jGet(dwr, "polls")) jSet(safeDw, "polls", jCopy(jGet(dwr, "polls")));
        if (jGet(dwr, "failedChecks")) jSet(safeDw, "failedChecks", jCopy(jGet(dwr, "failedChecks")));
        jSet(cp, "doneWhenResult", safeDw);
    }

    J *recArr = jNew(J_ARR);
    int recCount = 0;
    for (const J *ri = completedReceipt ? completedReceipt->first : NULL; ri && recCount < completedSteps; ri = ri->next, recCount++) {
        J *rc = jNew(J_OBJ);
        if (jGet(ri, "step")) jSet(rc, "step", jCopy(jGet(ri, "step")));
        if (jGet(ri, "op")) jSet(rc, "op", jCopy(jGet(ri, "op")));
        if (jGet(ri, "ok")) jSet(rc, "ok", jCopy(jGet(ri, "ok")));
        J *ru = jGet(ri, "url");
        if (ru && ru->type == J_STR && ru->n > 0) {
            char su[1024];
            sanitizeCheckpointUrl(ru->s, su, sizeof(su));
            if (su[0]) jSet(rc, "url", jStr(su));
        }
        jPush(recArr, rc);
    }
    jSet(cp, "completedReceipt", recArr);

    J *remArr = jNew(J_ARR);
    if (!ok && allSteps) {
        int idx = 0;
        for (const J *st = allSteps->first; st; st = st->next, idx++) {
            if (idx >= completedSteps) jPush(remArr, jCopy(st));
        }
    }
    jSet(cp, "remainingSteps", remArr);

    Buf b = {0};
    jDump(&b, cp, 0);
    bufStr(&b, "\n");
    bool saved = writeFileAtomic0600(path, b.p, b.n);
    free(b.p);
    return saved;
}

static J *waitChromeDoneWhen(Conn *c, const J *doneWhen, double batchDl, bool *connOkOut, bool *desyncOut) {
    double stLim = 5.0;
    bool zeroTimeout = false;
    J *tv = jGet(doneWhen, "timeout");
    if (tv && tv->type == J_NUM && tv->s) {
        double d = strtod(tv->s, NULL);
        if (d == 0.0) { stLim = 0.0; zeroTimeout = true; }
        else if (d > 0.0) stLim = d;
    }
    double wt0 = now();
    double wdl = zeroTimeout ? batchDl : (wt0 + stLim);
    if (wdl > batchDl) wdl = batchDl;
    Buf djs = {0};
    bufStr(&djs, "window.__sctl.checkDoneWhen(");
    jDump(&djs, doneWhen, -1);
    bufStr(&djs, ")");
    double savedDl = c->deadline;
    c->deadline = wdl;
    bool passed = false;
    long long polls = 0;
    J *lastRes = NULL;
    for (;;) {
        double rem = wdl - now();
        if (rem <= 0) break;
        connSetTimeout(c, rem);
        polls++;
        J *v = pageJson(evalRuntimeOnConn(c, &djs));
        if (!v) {
            if (connIsDead(c)) { if (connOkOut) *connOkOut = false; break; }
            if (zeroTimeout || now() >= wdl) { if (desyncOut) *desyncOut = true; break; }
            free(gErr); gErr = NULL;
            nap(0.025);
            continue;
        }
        lastRes = v;
        if (jTruthy(jGet(v, "invalidSelector"))) break;
        if (!zeroTimeout && now() > wdl) break;
        if (jTruthy(jGet(v, "ok"))) { passed = true; break; }
        if (zeroTimeout || now() >= wdl) break;
        nap(0.025);
    }
    c->deadline = savedDl;
    free(djs.p);
    J *dw = jNew(J_OBJ);
    jSet(dw, "passed", jBool(passed));
    jSet(dw, "waitedMs", jInt(msSince(wt0)));
    jSet(dw, "polls", jInt(polls));
    if (lastRes && jGet(lastRes, "failedChecks")) jSet(dw, "failedChecks", jCopy(jGet(lastRes, "failedChecks")));
    else if (!passed) { J *fc = jNew(J_ARR); jPush(fc, jStr("timeout")); jSet(dw, "failedChecks", fc); }
    if (lastRes && jGet(lastRes, "url")) jSet(dw, "url", jCopy(jGet(lastRes, "url")));
    return dw;
}

static J *execBatchOnConn(Conn *c, const J *tab, double defaultTimeout, const J *steps, bool allowSubmit,
                          const Buf *snapJs, SettleMode settleMode, const char *waitUntil, const J *doneWhen, int stepOffset,
                          double dl, double timeoutSec, bool explicitTimeout, bool *connOkOut, bool *waitDesyncOut) {
    double prevDl = c->deadline;
    c->deadline = dl;
    clearDismissedDialogs(c);
    ensurePageEnabledPipelined(c);

    J *allReceipt = jNew(J_ARR);
    J *out = NULL;
    bool connOk = true;
    bool waitDesync = false;
    bool trailingHandled = false;
    bool anyUnsettled = false;
    bool needBatchAdaptive = ((snapJs && snapJs->n > 0) || doneWhen != NULL) && settleMode == SETTLE_ADAPTIVE && !(waitUntil && *waitUntil);
    bool batchSettleArmed = false;
    char *batchSettleScriptId = NULL;
    J *lastChunkUrl = NULL;
    int domChunks = 0;
    long long firstCoalesced = 0;
    bool sawAsyncOp = false;
    int stepIdx = stepOffset;
    J *cur = steps ? steps->first : NULL;
    while (cur) {
        const char *op = jText(jGet(cur, "op"));
        if (!isAsyncBatchOp(op)) {
            // Coalesce contiguous synchronous DOM steps into a single 1-RTT runDomBatch call.
            // Under SETTLE_ADAPTIVE, break before read/snapshot after a mutating step (or when batchSettleArmed is already set
            // by an earlier click-xy/drag-xy) so real adaptive settle (timers/fetch/nav) runs first.
            int chunkStartIdx = stepIdx;
            J *chunk = jNew(J_ARR);
            bool chunkSawMut = false;
            while (cur && !isAsyncBatchOp(jText(jGet(cur, "op")))) {
                const char *cop = jText(jGet(cur, "op"));
                if (settleMode == SETTLE_ADAPTIVE && (chunkSawMut || batchSettleArmed) && chunk->first &&
                    (!strcmp(cop, "read") || !strcmp(cop, "snapshot"))) break;
                if (isBatchMutatingOp(cop)) chunkSawMut = true;
                J *cp = jCopy(cur);
                jSet(cp, "_stepIdx", jInt(stepIdx));
                jPush(chunk, cp);
                cur = cur->next;
                stepIdx++;
            }
            double rem = dl - now();
            if (rem <= 0) {
                setErr("batch timed out");
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(chunkStartIdx)), "receipt", allReceipt);
                break;
            }
            Buf js = {0};
            bufStr(&js, "window.__sctl.runDomBatchAsync(");
            jDump(&js, chunk, -1);
            bufFmt(&js, ", %s)", boolText(allowSubmit));
            bool chunkMut = chromeBatchHasMutating(chunk);
            bool isFinalChunk = (cur == NULL);
            bool pendingReadOrShot = (settleMode == SETTLE_ADAPTIVE && hasPendingReadOrShot(cur));
            // C1/G1/C10/C11/G21: If a preceding mutation or gesture armed adaptive settle and this chunk starts with read/snapshot,
            // wait for DOM/timer/fetch/nav settle first and propagate settled:false if the settle budget expired.
            bool chunkMidUnsettled = false;
            if (batchSettleArmed && chunk->first && (jEq(jGet(chunk->first, "op"), "read") || jEq(jGet(chunk->first, "op"), "snapshot"))) {
                double remS = dl - now();
                double budget = remS < 2.0 ? remS : 2.0;
                bool midSettled = (budget > 0) ? waitChromeSettle(c, budget) : false;
                batchSettleArmed = false;
                if (!midSettled) {
                    anyUnsettled = true;
                    chunkMidUnsettled = true;
                }
            }
            // C25/G7: When an earlier mutation/navigate already armed adaptive settle and this final chunk is read-only,
            // let the chunk execute plainly so the post-loop waitChromeSettle + snapshot preserves pending timers.
            bool wantTrailing = (doneWhen == NULL) && isFinalChunk && ((waitUntil && *waitUntil) || ((snapJs && snapJs->n > 0) && (!batchSettleArmed || chunkMut)));
            J *cr = NULL;
            if (wantTrailing) {
                if (batchSettleScriptId) {
                    removeSettleOnNewDoc(c, batchSettleScriptId);
                    batchSettleScriptId = NULL;
                    batchSettleArmed = false;
                }
                SettleMode effSettle = chunkMut ? settleMode : SETTLE_IMMEDIATE;
                cr = execActionWithSettleOnConn(c, defaultTimeout, dl, &js, (snapJs && snapJs->n > 0) ? snapJs : NULL, effSettle, waitUntil, &connOk);
                trailingHandled = true;
            } else {
                connSetTimeout(c, rem);
                if (!batchSettleArmed && (needBatchAdaptive || pendingReadOrShot) && chunkMut) {
                    if (!batchSettleScriptId) batchSettleScriptId = addSettleOnNewDoc(c);
                    Buf armed = {0};
                    bufStr(&armed, "(() => { ");
                    bufStr(&armed, CHROME_SETTLE_ARM_JS);
                    bufStr(&armed, " return ");
                    bufAdd(&armed, js.p, js.n);
                    bufStr(&armed, "; })()");
                    cr = pageJson(evalRuntimeOnConn(c, &armed));
                    free(armed.p);
                    if (cr) batchSettleArmed = true;
                } else {
                    cr = pageJson(evalRuntimeOnConn(c, &js));
                }
                if (!cr) connOk = false;
            }
            free(js.p);
            if (!cr) {
                connOk = false;
                const char *emsg = gErr ? gErr : "batch step failed";
                J *fe = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(chunkStartIdx)), "op", jStr("batch")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, fe);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(chunkStartIdx)), "receipt", allReceipt);
                // C16: A dropped/timed-out mutating chunk has an indeterminate effect; refuse blind replay on resume.
                if (chunkMut) jSet(out, "indeterminate", jBool(true));
                break;
            }
            J *crUrl = jGet(cr, "url");
            if (crUrl && crUrl->type == J_STR && crUrl->n > 0) lastChunkUrl = crUrl;
            domChunks++;
            if (domChunks == 1) firstCoalesced = jIntOr(cr, "coalesced", 0);
            J *rec = jGet(cr, "receipt");
            if (rec && rec->type == J_ARR) {
                for (J *ri = rec->first; ri; ri = ri->next) {
                    J *rcp = jCopy(ri);
                    if (chunkMidUnsettled && (jEq(jGet(rcp, "op"), "read") || jEq(jGet(rcp, "op"), "snapshot"))) {
                        jSet(rcp, "settled", jBool(false));
                        chunkMidUnsettled = false;
                    }
                    jPush(allReceipt, rcp);
                }
            }
            if (!jTruthy(jGet(cr, "ok"))) {
                jSet(cr, "receipt", allReceipt);
                out = cr;
                break;
            }
            // C17: Allow a following `wait` step to verify an async checkbox/switch (matches Safari batch behavior).
            if (!isFinalChunk && strcmp(jText(jGet(cur, "op")), "wait") != 0 && receiptHasUnverified(rec)) {
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("UNVERIFIED_ASYNC_CHECK")),
                                "failedStep", jInt(stepIdx - 1)), "receipt", allReceipt);
                break;
            }
            if (wantTrailing) {
                jSet(cr, "receipt", allReceipt);
                if (anyUnsettled) jSet(cr, "settled", jBool(false));
                out = cr;
                break;
            }
            continue;
        }
        int thisIdx = stepIdx++;
        sawAsyncOp = true;
        J *step = cur;
        cur = cur->next;
        if (!strcmp(op, "sleep")) {
            double ms = strtod(jGet(step, "ms")->s, NULL);
            double st0 = now();
            double targetEnd = st0 + (ms / 1000.0);
            bool cutShort = (targetEnd > dl);
            double endT = cutShort ? dl : targetEnd;
            while (now() < endT) nap(0.01);
            long long sleptMs = msSince(st0);
            if (cutShort) {
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("sleep")), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT"));
                jSet(entry, "ms", jInt(sleptMs));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            J *entry = jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("sleep")), "ok", jBool(true));
            jSet(entry, "ms", jInt(sleptMs));
            jPush(allReceipt, entry);
        } else if (!strcmp(op, "wait")) {
            double stLim = explicitTimeout ? timeoutSec : (timeoutSec < 10.0 ? timeoutSec : 10.0);
            bool zeroTimeout = false;
            J *tv = jGet(step, "timeout");
            if (tv && tv->type == J_NUM && tv->s) {
                double d = strtod(tv->s, NULL);
                if (d == 0.0) { stLim = 0.0; zeroTimeout = true; }
                else if (d > 0.0) stLim = d;
            }
            double wt0 = now();
            double wdl = zeroTimeout ? dl : (wt0 + stLim);
            if (wdl > dl) wdl = dl;
            Buf wjs = {0};
            bufStr(&wjs, "window.__sctl.checkWaitState(");
            jDump(&wjs, step, -1);
            bufStr(&wjs, ")");
            double savedDl = c->deadline;
            c->deadline = wdl;
            bool matched = false;
            long long polls = 0;
            for (;;) {
                double rem = wdl - now();
                if (rem <= 0) break;
                connSetTimeout(c, rem);
                polls++;
                J *v = evalRuntimeOnConn(c, &wjs);
                if (!v) {
                    if (connIsDead(c)) { connOk = false; break; }
                    if (zeroTimeout || now() >= wdl) { waitDesync = true; break; }
                    free(gErr); gErr = NULL;
                    nap(0.025);
                    continue;
                }
                if (!zeroTimeout && now() > wdl) break;
                if (jTruthy(v)) { matched = true; break; }
                if (zeroTimeout || now() >= wdl) break;
                nap(0.025);
            }
            c->deadline = savedDl;
            free(wjs.p);
            if (!connOk) {
                const char *emsg = gErr ? gErr : "wait connection lost";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("wait")), "ok", jBool(false)), "error", jStr(emsg));
                jSet(entry, "polls", jInt(polls));
                jSet(entry, "waitedMs", jInt(msSince(wt0)));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            J *entry = jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("wait")), "ok", jBool(matched));
            jSet(entry, "polls", jInt(polls));
            jSet(entry, "waitedMs", jInt(msSince(wt0)));
            if (!matched) jSet(entry, "error", jStr("WAIT_TIMEOUT"));
            jPush(allReceipt, entry);
            if (!matched) {
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("WAIT_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
        } else if (!strcmp(op, "navigate")) {
            const char *url = jText(jGet(step, "url"));
            bool fastNav = jStrictBool(step, "fast");
            if (needBatchAdaptive) {
                if (!batchSettleScriptId) batchSettleScriptId = addSettleOnNewDoc(c);
                // G28: Also arm the current document so same-document hash navigations still track delayed SPA updates.
                if (!batchSettleArmed && dl - now() > 0.05) {
                    connSetTimeout(c, dl - now());
                    (void)evalJs(c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
                    free(gErr); gErr = NULL;
                }
            }
            bool navOk = true;
            J *nr = navigateOnConn(c, tab, url, true, fastNav, NULL, false, SETTLE_IMMEDIATE, NULL, timeoutSec, dl, &navOk);
            if (!nr) {
                if (!navOk) connOk = false;
                const char *emsg = gErr ? gErr : "navigate failed";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("navigate")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            if (needBatchAdaptive) batchSettleArmed = true;
            J *entry = jCopy(nr);
            jSet(entry, "step", jInt(thisIdx));
            jSet(entry, "op", jStr("navigate"));
            jPush(allReceipt, entry);
            if (!jTruthy(jGet(nr, "ok"))) {
                if (!navOk) connOk = false;
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(jText(jGet(nr, "error")))),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            if (!navOk) {
                connOk = false;
                if (cur != NULL) {
                    const char *emsg = gErr ? gErr : "CDP connection degraded after navigate";
                    out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                    "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                    break;
                }
            }
        } else if (!strcmp(op, "click-xy")) {
            double rem = dl - now();
            if (rem <= 0) {
                setErr("batch timed out");
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            connSetTimeout(c, rem);
            bool pendingReadOrShot = (settleMode == SETTLE_ADAPTIVE && hasPendingReadOrShot(cur));
            if (!batchSettleArmed && (needBatchAdaptive || pendingReadOrShot) && dl - now() > 0.05) {
                if (!batchSettleScriptId) batchSettleScriptId = addSettleOnNewDoc(c);
                (void)evalJs(c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
                free(gErr); gErr = NULL;
                batchSettleArmed = true;
            }
            int fc = 0; bool stepConnOk = true;
            bool stepAllow = allowSubmit && jStrictBool(step, "allowSubmit");
            J *selN = jGet(step, "selector");
            J *cr = execClickXYOnConn(c, jNumVal(step, "x"), jNumVal(step, "y"),
                                      (selN && selN->type == J_STR && selN->n > 0) ? selN->s : NULL,
                                      jStrictBool(step, "double") || jStrictBool(step, "doubleClick"),
                                      jStrictBool(step, "right"), 0, stepAllow, &fc, &stepConnOk);
            if (!stepConnOk) connOk = false;
            if (!cr) {
                const char *emsg = gErr ? gErr : "click-xy failed";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("click-xy")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                // C19/G23: Missing/out-of-bounds selector leaves stepConnOk==true (no mouse input sent) so resume stays allowed.
                if (!stepConnOk) jSet(out, "indeterminate", jBool(true));
                break;
            }
            J *entry = jCopy(cr);
            jSet(entry, "step", jInt(thisIdx));
            jSet(entry, "op", jStr("click-xy"));
            jPush(allReceipt, entry);
            if (!jTruthy(jGet(cr, "ok"))) {
                out = jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "failedStep", jInt(thisIdx));
                if (jGet(cr, "error")) jSet(out, "error", jCopy(jGet(cr, "error")));
                if (jGet(cr, "blocked")) jSet(out, "blocked", jCopy(jGet(cr, "blocked")));
                if (jGet(cr, "reason")) jSet(out, "reason", jCopy(jGet(cr, "reason")));
                if (jGet(cr, "label")) jSet(out, "label", jCopy(jGet(cr, "label")));
                // G23: A blocked double-click that already delivered click 1 cannot be safely replayed.
                if (jIntOr(cr, "clicksDelivered", 0) > 0) jSet(out, "indeterminate", jBool(true));
                jSet(out, "receipt", allReceipt);
                if (jTruthy(jGet(cr, "blocked")) && jEq(jGet(cr, "reason"), "SUBMIT_GUARD")) {
                    jSet(out, "hint", jStr("Pass --allow-submit on CLI AND \"allowSubmit\": true on this step"));
                }
                break;
            }
        } else if (!strcmp(op, "drag-xy")) {
            double rem = dl - now();
            if (rem <= 0) {
                setErr("batch timed out");
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            connSetTimeout(c, rem);
            bool pendingReadOrShot = (settleMode == SETTLE_ADAPTIVE && hasPendingReadOrShot(cur));
            if (!batchSettleArmed && (needBatchAdaptive || pendingReadOrShot) && dl - now() > 0.05) {
                if (!batchSettleScriptId) batchSettleScriptId = addSettleOnNewDoc(c);
                (void)evalJs(c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
                free(gErr); gErr = NULL;
                batchSettleArmed = true;
            }
            int fc = 0; bool stepConnOk = true;
            bool stepAllow = allowSubmit && jStrictBool(step, "allowSubmit");
            J *selN = jGet(step, "selector");
            int dSteps = (int)jIntOr(step, "steps", 10);
            if (dSteps < 1) dSteps = 1;
            if (dSteps > 60) dSteps = 60;
            J *dr = execDragXYOnConn(c, jNumVal(step, "x1"), jNumVal(step, "y1"), jNumVal(step, "x2"), jNumVal(step, "y2"),
                                     (selN && selN->type == J_STR && selN->n > 0) ? selN->s : NULL,
                                     dSteps, stepAllow, &fc, &stepConnOk);
            if (!stepConnOk) connOk = false;
            if (!dr) {
                const char *emsg = gErr ? gErr : "drag-xy failed";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("drag-xy")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                if (!stepConnOk) jSet(out, "indeterminate", jBool(true));
                break;
            }
            J *entry = jCopy(dr);
            jSet(entry, "step", jInt(thisIdx));
            jSet(entry, "op", jStr("drag-xy"));
            jPush(allReceipt, entry);
            if (!jTruthy(jGet(dr, "ok"))) {
                out = jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "failedStep", jInt(thisIdx));
                if (jGet(dr, "error")) jSet(out, "error", jCopy(jGet(dr, "error")));
                if (jGet(dr, "blocked")) jSet(out, "blocked", jCopy(jGet(dr, "blocked")));
                if (jGet(dr, "reason")) jSet(out, "reason", jCopy(jGet(dr, "reason")));
                if (jGet(dr, "label")) jSet(out, "label", jCopy(jGet(dr, "label")));
                jSet(out, "receipt", allReceipt);
                if (jTruthy(jGet(dr, "blocked")) && jEq(jGet(dr, "reason"), "SUBMIT_GUARD")) {
                    jSet(out, "hint", jStr("Pass --allow-submit on CLI AND \"allowSubmit\": true on this step"));
                }
                break;
            }
        } else if (!strcmp(op, "drag")) {
            double rem = dl - now();
            if (rem <= 0) {
                setErr("batch timed out");
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            connSetTimeout(c, rem);
            bool pendingReadOrShot = (settleMode == SETTLE_ADAPTIVE && hasPendingReadOrShot(cur));
            if (!batchSettleArmed && (needBatchAdaptive || pendingReadOrShot) && dl - now() > 0.05) {
                if (!batchSettleScriptId) batchSettleScriptId = addSettleOnNewDoc(c);
                (void)evalJs(c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
                free(gErr); gErr = NULL;
                batchSettleArmed = true;
            }
            Buf pairCall = {0};
            bufStr(&pairCall, "window.__sctl.locatePairForOs("); addStr(&pairCall, jText(jGet(step, "from")));
            bufStr(&pairCall, ", "); addStr(&pairCall, jText(jGet(step, "to")));
            bufFmt(&pairCall, ", %s)", boolText(jStrictBool(step, "css")));
            J *pr = evalRuntimeJsonOnConn(c, &pairCall);
            free(pairCall.p);
            if (!pr || pr->type != J_OBJ || !jTruthy(jGet(pr, "ok"))) {
                const char *emsg = (pr && jGet(pr, "error")) ? jText(jGet(pr, "error")) : (gErr ? gErr : "drag locate failed");
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("drag")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                if (!pr) connOk = false;
                break;
            }
            J *fromObj = jGet(pr, "from"), *toObj = jGet(pr, "to");
            double x1 = jNumVal(fromObj, "vx"), y1 = jNumVal(fromObj, "vy");
            double x2 = jGet(pr, "dropX") ? jNumVal(pr, "dropX") : jNumVal(toObj, "vx");
            double y2 = jGet(pr, "dropY") ? jNumVal(pr, "dropY") : jNumVal(toObj, "vy");
            int fc = 0; bool stepConnOk = true;
            bool stepAllow = allowSubmit && jStrictBool(step, "allowSubmit");
            int dSteps = (int)jIntOr(step, "steps", 10);
            if (dSteps < 1) dSteps = 1;
            if (dSteps > 60) dSteps = 60;
            J *dr = execDragXYOnConn(c, x1, y1, x2, y2, NULL, dSteps, stepAllow, &fc, &stepConnOk);
            if (!stepConnOk) connOk = false;
            if (!dr) {
                const char *emsg = gErr ? gErr : "drag failed";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("drag")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                if (!stepConnOk) jSet(out, "indeterminate", jBool(true));
                break;
            }
            J *entry = jCopy(dr);
            jSet(entry, "step", jInt(thisIdx));
            jSet(entry, "op", jStr("drag"));
            jPush(allReceipt, entry);
            if (!jTruthy(jGet(dr, "ok"))) {
                out = jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "failedStep", jInt(thisIdx));
                if (jGet(dr, "error")) jSet(out, "error", jCopy(jGet(dr, "error")));
                if (jGet(dr, "blocked")) jSet(out, "blocked", jCopy(jGet(dr, "blocked")));
                if (jGet(dr, "reason")) jSet(out, "reason", jCopy(jGet(dr, "reason")));
                if (jGet(dr, "label")) jSet(out, "label", jCopy(jGet(dr, "label")));
                jSet(out, "receipt", allReceipt);
                if (jTruthy(jGet(dr, "blocked")) && jEq(jGet(dr, "reason"), "SUBMIT_GUARD")) {
                    jSet(out, "hint", jStr("Pass --allow-submit on CLI AND \"allowSubmit\": true on this step"));
                }
                break;
            }
        } else if (!strcmp(op, "hover")) {
            double rem = dl - now();
            if (rem <= 0) {
                setErr("batch timed out");
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            connSetTimeout(c, rem);
            if (!batchSettleArmed && settleMode == SETTLE_ADAPTIVE && dl - now() > 0.05) {
                if (!batchSettleScriptId) batchSettleScriptId = addSettleOnNewDoc(c);
                (void)evalJs(c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
                free(gErr); gErr = NULL;
                batchSettleArmed = true;
            }
            J *qN = jGet(step, "ref"); if (!qN) qN = jGet(step, "query"); if (!qN) qN = jGet(step, "text"); if (!qN) qN = jGet(step, "selector");
            const char *qArg = jText(qN);
            bool useCss = (jStrictBool(step, "css") || (jGet(step, "selector") != NULL && !jGet(step, "ref") && !jGet(step, "query") && !jGet(step, "text"))) && strncmp(qArg, "@e", 2);
            ensureTabVisibleForInput(c);
            Buf locCall = {0};
            bufStr(&locCall, "window.__sctl.locateForOs("); addStr(&locCall, qArg);
            bufFmt(&locCall, ", %s, false, {\"literalText\": %s, \"strict\": %s, \"dispatchHover\": true})",
                   boolText(useCss), boolText(jStrictBool(step, "literalText")), boolText(jStrictBool(step, "strict")));
            J *loc = evalRuntimeJsonOnConn(c, &locCall);
            free(locCall.p);
            if (!loc || loc->type != J_OBJ || !jTruthy(jGet(loc, "ok"))) {
                const char *emsg = (loc && jGet(loc, "error")) ? jText(jGet(loc, "error")) : (gErr ? gErr : "hover failed");
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("hover")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                if (!loc) connOk = false;
                break;
            }
            double vx = jNumVal(loc, "vx"), vy = jNumVal(loc, "vy");
            if (!dispatchCdpMouse(c, "mouseMoved", vx, vy, "none", 0, 0)) {
                connOk = false;
                const char *emsg = gErr ? gErr : "hover mouseMoved failed";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("hover")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            if (settleMode == SETTLE_ADAPTIVE && cur != NULL) {
                double remS = dl - now();
                bool hSettled = (remS > 0.05) ? waitChromeSettle(c, remS < 1.5 ? remS : 1.5) : false;
                batchSettleArmed = false;
                if (!hSettled) anyUnsettled = true;
                free(gErr); gErr = NULL;
            }
            J *entry = jNew(J_OBJ);
            jSet(entry, "step", jInt(thisIdx));
            jSet(entry, "op", jStr("hover"));
            jSet(entry, "ok", jBool(true));
            jSet(entry, "hovered", jStr(jText(jGet(loc, "label"))));
            jPush(allReceipt, entry);
        } else if (!strcmp(op, "screenshot")) {
            bool shotUnsettled = false;
            if (batchSettleArmed) {
                double remS = dl - now();
                double budget = remS < 2.0 ? remS : 2.0;
                bool midSettled = (budget > 0) ? waitChromeSettle(c, budget) : false;
                batchSettleArmed = false;
                if (!midSettled) {
                    anyUnsettled = true;
                    shotUnsettled = true;
                }
            }
            double rem = dl - now();
            if (rem <= 0) {
                setErr("batch timed out");
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr("BATCH_TIMEOUT")),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            connSetTimeout(c, rem);
            bool stepConnOk = true;
            J *selN = jGet(step, "selector");
            J *sr = execScreenshotOnConn(c, jText(jGet(step, "path")),
                                         (selN && selN->type == J_STR && selN->n > 0) ? selN->s : NULL,
                                         jStrictBool(step, "fullPage"), &stepConnOk);
            if (!stepConnOk) connOk = false;
            if (!sr) {
                const char *emsg = gErr ? gErr : "screenshot failed";
                J *entry = jSet(jSet(jSet(jSet(jNew(J_OBJ), "step", jInt(thisIdx)), "op", jStr("screenshot")), "ok", jBool(false)), "error", jStr(emsg));
                jPush(allReceipt, entry);
                out = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(emsg)),
                                "failedStep", jInt(thisIdx)), "receipt", allReceipt);
                break;
            }
            J *entry = jCopy(sr);
            jSet(entry, "step", jInt(thisIdx));
            jSet(entry, "op", jStr("screenshot"));
            if (shotUnsettled) jSet(entry, "settled", jBool(false));
            jPush(allReceipt, entry);
        }
    }

    if (out && !jTruthy(jGet(out, "ok")) && snapJs && snapJs->n > 0 && !jGet(out, "snapshot") && connOk && !waitDesync && !connIsDead(c) && dl - now() > 0.15) {
        connSetTimeout(c, dl - now());
        J *sn = pageJson(evalRuntimeOnConn(c, snapJs));
        if (sn) jSet(out, "snapshot", sn);
        else { free(gErr); gErr = NULL; }
    }

    if (!out && !trailingHandled) {
        out = jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "receipt", allReceipt);
        if (lastChunkUrl) jSet(out, "url", jCopy(lastChunkUrl));
        if (!sawAsyncOp && domChunks == 1 && firstCoalesced > 0) jSet(out, "coalesced", jInt(firstCoalesced));
        if (anyUnsettled) jSet(out, "settled", jBool(false));
        if (waitUntil && *waitUntil) {
            // G5: Evaluate --wait-until BEFORE --done-when so absent/postcondition checks inspect the post-wait state.
            if (!connOk || waitDesync) {
                const char *emsg = gErr ? gErr : "CDP connection degraded before wait-until";
                jSet(out, "ok", jBool(false));
                jSet(out, "error", jStr(emsg));
            } else {
                Buf noop = {0};
                bufStr(&noop, "JSON.stringify({ok:true})");
                const Buf *wuSnap = (doneWhen == NULL && snapJs && snapJs->n > 0) ? snapJs : NULL;
                J *wr = execActionWithSettleOnConn(c, defaultTimeout, dl, &noop, wuSnap, settleMode, waitUntil, &connOk);
                free(noop.p);
                batchSettleArmed = false;
                if (!wr) {
                    connOk = false;
                    jSet(out, "ok", jBool(false));
                    jSet(out, "error", jStr(gErr ? gErr : "wait-until failed"));
                } else {
                    if (!jTruthy(jGet(wr, "ok"))) {
                        jSet(out, "ok", jBool(false));
                        if (jGet(wr, "error")) jSet(out, "error", jCopy(jGet(wr, "error")));
                    }
                    if (jGet(wr, "settled")) jSet(out, "settled", jBool(!anyUnsettled && jTruthy(jGet(wr, "settled"))));
                    if (jGet(wr, "settleMs")) jSet(out, "settleMs", jCopy(jGet(wr, "settleMs")));
                    if (jGet(wr, "verified")) jSet(out, "verified", jCopy(jGet(wr, "verified")));
                    if (jGet(wr, "waitedMs")) jSet(out, "waitedMs", jCopy(jGet(wr, "waitedMs")));
                    if (jGet(wr, "timeout")) jSet(out, "timeout", jCopy(jGet(wr, "timeout")));
                    if (jGet(wr, "snapshot")) jSet(out, "snapshot", jCopy(jGet(wr, "snapshot")));
                    if (jGet(wr, "snapshotError")) jSet(out, "snapshotError", jCopy(jGet(wr, "snapshotError")));
                }
            }
        }
        if (jTruthy(jGet(out, "ok")) && doneWhen) {
            // C4/G9: Never silently skip doneWhen when the connection degraded; fail explicitly with DONE_WHEN_FAILED.
            if (!connOk || waitDesync) {
                J *dwRes = jNew(J_OBJ);
                jSet(dwRes, "passed", jBool(false));
                jSet(dwRes, "waitedMs", jInt(0));
                jSet(dwRes, "polls", jInt(0));
                J *fc = jNew(J_ARR); jPush(fc, jStr("connection_lost"));
                jSet(dwRes, "failedChecks", fc);
                jSet(out, "doneWhen", dwRes);
                jSet(out, "ok", jBool(false));
                jSet(out, "error", jStr("DONE_WHEN_FAILED"));
            } else {
                if (batchSettleArmed) {
                    double remS = dl - now();
                    double budget = remS < 2.0 ? remS : 2.0;
                    bool midSettled = (budget > 0) ? waitChromeSettle(c, budget) : false;
                    batchSettleArmed = false;
                    if (!midSettled) anyUnsettled = true;
                }
                J *dwRes = waitChromeDoneWhen(c, doneWhen, dl, &connOk, &waitDesync);
                jSet(out, "doneWhen", dwRes);
                J *dwUrl = jGet(dwRes, "url");
                if (dwUrl && dwUrl->type == J_STR && dwUrl->n > 0) jSet(out, "url", jCopy(dwUrl));
                if (!jTruthy(jGet(dwRes, "passed"))) {
                    jSet(out, "ok", jBool(false));
                    jSet(out, "error", jStr("DONE_WHEN_FAILED"));
                    if (snapJs && snapJs->n > 0 && connOk && !waitDesync && !connIsDead(c) && dl - now() > 0.15) {
                        connSetTimeout(c, dl - now());
                        J *sn = pageJson(evalRuntimeOnConn(c, snapJs));
                        if (sn) jSet(out, "snapshot", sn);
                        else { free(gErr); gErr = NULL; }
                    }
                }
            }
        }
        if (!jTruthy(jGet(out, "ok"))) {
            // waitUntil or doneWhen failed; trailing snapshot on error already handled above
        } else if (!connOk || waitDesync) {
            if (snapJs && snapJs->n > 0 && !jGet(out, "snapshot")) {
                const char *emsg = gErr ? gErr : "CDP connection degraded before trailing snapshot";
                jSet(out, "ok", jBool(false));
                jSet(out, "error", jStr(emsg));
                jSet(out, "settled", jBool(false));
                jSet(out, "snapshot", jNew(J_NULL));
                jSet(out, "snapshotError", jStr(emsg));
            }
        } else if (snapJs && snapJs->n > 0 && !jGet(out, "snapshot")) {
            bool settled = !anyUnsettled;
            long long settleMs = 0;
            if (batchSettleArmed) {
                double tSettle = now();
                double remS = dl - tSettle;
                double budget = remS < 2.0 ? remS : 2.0;
                settled = (budget > 0 ? waitChromeSettle(c, budget) : false) && !anyUnsettled;
                settleMs = (long long)((now() - tSettle) * 1000.0);
                if (batchSettleScriptId) {
                    if (dl - now() > 0) {
                        connSetTimeout(c, dl - now());
                        removeSettleOnNewDoc(c, batchSettleScriptId);
                    } else {
                        free(batchSettleScriptId);
                        connOk = false;
                    }
                    batchSettleScriptId = NULL;
                }
            }
            double rem = dl - now();
            if (rem <= 0) {
                jSet(out, "settled", jBool(false));
                jSet(out, "settleMs", jInt(settleMs));
                jSet(out, "snapshot", jNew(J_NULL));
                jSet(out, "snapshotError", jStr("timed out before trailing snapshot"));
                connOk = false;
            } else {
                connSetTimeout(c, rem);
                J *sn = pageJson(evalRuntimeOnConn(c, snapJs));
                jSet(out, "settled", jBool(sn != NULL && settled));
                jSet(out, "settleMs", jInt(settleMs));
                if (sn) jSet(out, "snapshot", sn);
                else {
                    connOk = false;
                    jSet(out, "snapshot", jNew(J_NULL));
                    jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
                }
            }
        }
    }
    if (batchSettleScriptId) {
        if (connOk && !waitDesync && dl - now() > 0.05) {
            connSetTimeout(c, dl - now());
            removeSettleOnNewDoc(c, batchSettleScriptId);
        } else {
            free(batchSettleScriptId);
        }
        batchSettleScriptId = NULL;
    }
    if (out && anyUnsettled) jSet(out, "settled", jBool(false));
    if (out) attachDismissedDialogs(c, out);
    c->deadline = prevDl;
    if (out && connOk && !waitDesync) connSetTimeout(c, defaultTimeout);
    if (connOkOut) *connOkOut = connOk;
    if (waitDesyncOut) *waitDesyncOut = waitDesync;
    return out;
}

static J *openTabExactIdDl(const Client *cl, const char *tabId, Conn *c, bool *borrowedOut, double deadline) {
    *c = (Conn){.fd = -1};
    if (borrowedOut) *borrowedOut = false;
    double rem = deadline > 0 ? (deadline - now()) : cl->timeout;
    if (deadline > 0 && rem <= 0) { setErr("timed out"); return NULL; }
    Client listCl = {cl->port, rem};
    J *tabs = listTabs(&listCl, "");
    if (!tabs) return NULL;
    if (gPipeMode) {
        poolSyncTabs(tabs);
        if (gBrowserReady && gBrowserPort == cl->port) liveTabsSyncFromList(tabs);
    }
    J *tab = NULL;
    for (J *t = tabs->first; t; t = t->next) {
        if (!strcmp(jText(jGet(t, "id")), tabId)) { tab = t; break; }
    }
    if (!tab) {
        setErr("Checkpoint tab '%s' is no longer open", tabId);
        return NULL;
    }
    if (gPipeMode) {
        double remP = deadline > 0 ? (deadline - now()) : cl->timeout;
        PipeSlot *slot = poolAttachDl(tab, remP, deadline);
        if (!slot) return NULL;
        *c = slot->conn;
        if (borrowedOut) *borrowedOut = true;
        return tab;
    }
    double remWs = deadline > 0 ? (deadline - now()) : cl->timeout;
    if (deadline > 0 && remWs <= 0) { setErr("timed out"); return NULL; }
    bool opened = deadline > 0 ? wsOpenDl(c, jText(jGet(tab, "wsUrl")), remWs, deadline) : wsOpen(c, jText(jGet(tab, "wsUrl")), cl->timeout);
    if (opened && deadline > 0) c->deadline = 0;
    return opened ? tab : NULL;
}

static double computeBatchTimeout(const J *steps, const J *doneWhen, double baseTimeout) {
    double declared = 0.0;
    for (const J *st = steps ? steps->first : NULL; st; st = st->next) {
        const char *sop = jText(jGet(st, "op"));
        if (!strcmp(sop, "sleep")) {
            J *mv = jGet(st, "ms");
            if (mv && mv->type == J_NUM && mv->s) declared += strtod(mv->s, NULL) / 1000.0;
        } else if (!strcmp(sop, "wait")) {
            J *tv = jGet(st, "timeout");
            declared += (tv && tv->type == J_NUM && tv->s) ? strtod(tv->s, NULL) : 10.0;
        } else if (!strcmp(sop, "navigate")) {
            declared += 15.0;
        }
    }
    if (doneWhen) {
        J *dtv = jGet(doneWhen, "timeout");
        declared += (dtv && dtv->type == J_NUM && dtv->s) ? strtod(dtv->s, NULL) : 5.0;
    }
    if (declared + 5.0 > baseTimeout) {
        return (declared + 5.0 < 120.0) ? (declared + 5.0) : 120.0;
    }
    return baseTimeout;
}

static J *execAsyncBatch(const Client *cl, const char *target, const J *steps, bool allowSubmit,
                         const Buf *snapJs, SettleMode settleMode, const char *waitUntil, const J *doneWhen, int stepOffset,
                         double timeoutSec, bool explicitTimeout, char *resolvedTabIdOut, size_t resolvedTabIdSz) {
    if (resolvedTabIdOut && resolvedTabIdSz > 0) resolvedTabIdOut[0] = '\0';
    double dl = now() + timeoutSec;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return NULL;
    if (resolvedTabIdOut && resolvedTabIdSz > 0) {
        const char *tid = jText(jGet(tab, "id"));
        if (tid && *tid) snprintf(resolvedTabIdOut, resolvedTabIdSz, "%s", tid);
    }
    bool connOk = true, waitDesync = false;
    J *out = execBatchOnConn(&c, tab, cl->timeout, steps, allowSubmit, snapJs, settleMode, waitUntil, doneWhen, stepOffset, dl, timeoutSec, explicitTimeout, &connOk, &waitDesync);
    releaseTabConn(tab, &c, borrowed, connOk && !waitDesync && out != NULL);
    return out;
}

static void inspectBatchDataSteps(const J *steps, bool *hasDataOut, bool *hasStructOut) {
    *hasDataOut = false;
    *hasStructOut = false;
    for (const J *st = steps ? steps->first : NULL; st; st = st->next) {
        if (jEq(jGet(st, "op"), "snapshot")) {
            *hasDataOut = true;
            if (!jStrictBool(st, "compact")) *hasStructOut = true;
        } else if (jEq(jGet(st, "op"), "read")) {
            *hasDataOut = true;
            if (!jStrictBool(st, "compact") &&
                (jGet(st, "find") || jGet(st, "grep") || jStrictBool(st, "meta"))) {
                *hasStructOut = true;
            }
            if (!jGet(st, "rows") &&
                (jStrictBool(st, "links") || jStrictBool(st, "forms") || jStrictBool(st, "buttons"))) {
                *hasStructOut = true;
            }
        }
    }
}

static int formatChromeBatchOutput(const J *out, const J *steps, bool compact, bool wantSnap,
                                   bool isResume, const char *cpId, int completedSteps, long long totalSteps) {
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    bool hasDataStep = false, hasStructuredDataStep = false;
    inspectBatchDataSteps(steps, &hasDataStep, &hasStructuredDataStep);
    if (wantSnap && compact && !hasDataStep && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        return showCompactActionSnap(out, NULL);
    }
    if (compact && !hasStructuredDataStep) {
        J *rec = jGet(out, "receipt");
        int nSteps = 0;
        const char *lastUrl = jText(jGet(out, "url"));
        if (rec && rec->type == J_ARR) {
            for (J *ri = rec->first; ri; ri = ri->next) {
                nSteps++;
                J *ru = jGet(ri, "url");
                if (ru && ru->type == J_STR && ru->n > 0) lastUrl = ru->s;
            }
        }
        Buf lead = {0};
        if (isResume) bufFmt(&lead, "resume ok (%s %d/%lld steps)", cpId ? cpId : "", completedSteps, totalSteps);
        else bufFmt(&lead, "batch ok (%d steps)", nSteps);
        if (lastUrl && *lastUrl) { bufStr(&lead, " | "); bufStr(&lead, lastUrl); }
        appendActionWarnings(&lead, out, true);
        outWrite(lead.p, lead.n);
        outChar('\n');
        free(lead.p);
        if (hasDataStep && rec && rec->type == J_ARR) {
            for (J *ri = rec->first; ri; ri = ri->next) {
                const char *rop = jText(jGet(ri, "op"));
                if (strcmp(rop, "read") && strcmp(rop, "snapshot")) continue;
                J *cs = jGet(ri, "compact");
                if (cs && cs->type == J_STR && cs->n > 0) {
                    outWrite(cs->s, cs->n);
                    outChar('\n');
                } else {
                    J *tx = jGet(ri, "text");
                    if (tx && tx->type == J_STR && tx->n > 0) {
                        outWrite(tx->s, tx->n);
                        outChar('\n');
                    }
                }
            }
        }
        if (wantSnap && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            J *sc = jGet(jGet(out, "snapshot"), "compact");
            if (sc && sc->type == J_STR && sc->n > 0) {
                outWrite(sc->s, sc->n);
                outChar('\n');
            }
        }
        return 0;
    }
    return showOk(out);
}

static int cmdParallel(const Client *cl, const Args *a, const char *timeoutStr) {
    if (a->npos < 1) return usageErr("parallel <json|-> [--allow-submit] [--compact] [--timeout SEC] (tasks are independent; use batch or fill+click for dependent steps; submits need both --allow-submit and task allowSubmit:true)");
    double timeout = cl->timeout;
    if (timeoutStr) {
        char *end;
        timeout = strtod(timeoutStr, &end);
        if (end == timeoutStr || *end || !(timeout > 0)) { setErr("--timeout needs positive seconds, got \"%s\"", timeoutStr); return fail(); }
    }
    Buf raw = {0};
    if (strcmp(a->pos[0], "-")) bufStr(&raw, a->pos[0]);
    else if (gPipeMode) bufAdd(&raw, gPipeStdin ? gPipeStdin : "", gPipeStdinLen);
    else if (!readFd(STDIN_FILENO, &raw)) return fail();
    J *arr = jParse(raw.p, raw.n);
    free(raw.p);
    if (!arr || arr->type != J_ARR || !arr->first) {
        setErr("parallel payload must be a non-empty JSON array of task objects");
        return fail();
    }
    int count = countItems(arr);
    if (count > PARALLEL_MAX_TASKS) {
        setErr("parallel supports at most %d tasks per call (got %d)", PARALLEL_MAX_TASKS, count);
        return fail();
    }

    J **tasks = alloc(sizeof(J *) * (size_t)count);
    bool needTabList = false;
    int i = 0;
    for (J *t = arr->first; t; t = t->next, i++) {
        if (t->type != J_OBJ) { setErr("parallel task %d must be a JSON object", i); return fail(); }
        if (jContainsNulStr(t)) { setErr("parallel task %d must not contain embedded NUL bytes", i); return fail(); }
        J *tgtCheck = jGet(t, "target");
        if (tgtCheck && tgtCheck->type != J_STR) { setErr("parallel task %d 'target' must be a string", i); return fail(); }
        J *maxCheck = jGet(t, "max");
        if (maxCheck && (maxCheck->type != J_NUM || jIntOr(t, "max", -1) < 0)) { setErr("parallel task %d 'max' must be a non-negative integer", i); return fail(); }
        J *mtCheck = jGet(t, "maxText");
        if (mtCheck && (mtCheck->type != J_NUM || jIntOr(t, "maxText", -1) < 0)) { setErr("parallel task %d 'maxText' must be a non-negative integer", i); return fail(); }
        J *mrCheck = jGet(t, "maxRefs");
        if (mrCheck && (mrCheck->type != J_NUM || jIntOr(t, "maxRefs", 0) < 1)) { setErr("parallel task %d 'maxRefs' must be a positive integer", i); return fail(); }
        J *ctxCheck = jGet(t, "context");
        if (ctxCheck) {
            long long cv = (ctxCheck->type == J_NUM) ? jIntOr(t, "context", -1) : -1;
            if (ctxCheck->type != J_NUM || cv < 0 || cv > 20) { setErr("parallel task %d 'context' must be an integer between 0 and 20", i); return fail(); }
        }
        J *rowsCheck = jGet(t, "rows");
        if (rowsCheck && rowsCheck->type != J_STR) { setErr("parallel task %d 'rows' must be a string", i); return fail(); }
        J *limCheck = jGet(t, "limit");
        if (limCheck) {
            long long lv = (limCheck->type == J_NUM) ? jIntOr(t, "limit", -1) : -1;
            if (limCheck->type != J_NUM || lv < 1 || lv > 200) { setErr("parallel task %d 'limit' must be an integer between 1 and 200", i); return fail(); }
        }
        static const char *const parBoolKeys[] = {"read", "snapshot", "main", "meta", "compact", "fast", "wait", "diff", "interactive", "interactiveOnly", "links", "forms", "buttons", "allowSubmit", NULL};
        for (int bk = 0; parBoolKeys[bk]; bk++) {
            J *bv = jGet(t, parBoolKeys[bk]);
            if (bv && bv->type != J_TRUE && bv->type != J_FALSE) { setErr("parallel task %d '%s' must be a boolean", i, parBoolKeys[bk]); return fail(); }
        }
        J *opN = jGet(t, "op");
        if (!opN || opN->type != J_STR || opN->n == 0) { setErr("parallel task %d missing string 'op'", i); return fail(); }
        const char *op = opN->s;
        J *settleN = jGet(t, "settle");
        if (settleN) {
            SettleMode dummy = SETTLE_ADAPTIVE;
            if (settleN->type != J_STR || !parseSettleMode(settleN->s, &dummy)) {
                if (!gErr) setErr("parallel task %d 'settle' must be 'immediate' or 'adaptive'", i);
                return fail();
            }
            if (strcmp(op, "open") && strcmp(op, "navigate") && strcmp(op, "click") && strcmp(op, "fill") && strcmp(op, "batch")) {
                setErr("parallel task %d 'settle' is not supported for op '%s'", i, op);
                return fail();
            }
        }
        J *wuN = jGet(t, "waitUntil");
        if (wuN) {
            if (wuN->type != J_STR || wuN->n == 0) { setErr("parallel task %d 'waitUntil' must be a non-empty string", i); return fail(); }
            if (strcmp(op, "open") && strcmp(op, "navigate") && strcmp(op, "click") && strcmp(op, "fill") && strcmp(op, "batch")) {
                setErr("parallel task %d 'waitUntil' is not supported for op '%s'", i, op);
                return fail();
            }
        }
        if (!strcmp(op, "open")) {
            J *u = jGet(t, "url");
            if (!u || u->type != J_STR || u->n == 0) { setErr("parallel task %d (open) requires string 'url'", i); return fail(); }
            if (jStrictBool(t, "read") && jStrictBool(t, "snapshot")) { setErr("parallel task %d (open) cannot combine 'read' and 'snapshot'", i); return fail(); }
        } else if (!strcmp(op, "navigate")) {
            J *u = jGet(t, "url");
            if (!u || u->type != J_STR || u->n == 0) { setErr("parallel task %d (navigate) requires string 'url'", i); return fail(); }
            if (jStrictBool(t, "read") && jStrictBool(t, "snapshot")) { setErr("parallel task %d (navigate) cannot combine 'read' and 'snapshot'", i); return fail(); }
            needTabList = true;
        } else if (!strcmp(op, "read") || !strcmp(op, "snapshot")) {
            needTabList = true;
        } else if (!strcmp(op, "eval")) {
            J *j = jGet(t, "js");
            if (!j || j->type != J_STR) { setErr("parallel task %d (eval) requires string 'js'", i); return fail(); }
            needTabList = true;
        } else if (!strcmp(op, "wait")) {
            J *e = jGet(t, "expr");
            if (!e || e->type != J_STR || e->n == 0) { setErr("parallel task %d (wait) requires string 'expr'", i); return fail(); }
            J *wt = jGet(t, "timeout");
            if (wt) {
                char *end = NULL;
                double dv = (wt->type == J_NUM && wt->s) ? strtod(wt->s, &end) : -1.0;
                if (wt->type != J_NUM || !end || *end != '\0' || dv < 0.0 || dv > 300.0) {
                    setErr("parallel task %d (wait) 'timeout' must be a number between 0 and 300", i);
                    return fail();
                }
            }
            needTabList = true;
        } else if (!strcmp(op, "click")) {
            J *q = jGet(t, "ref"); if (!q) q = jGet(t, "query"); if (!q) q = jGet(t, "text"); if (!q) q = jGet(t, "selector");
            if (!q || q->type != J_STR || q->n == 0) { setErr("parallel task %d (click) requires 'ref', 'query', 'text', or 'selector'", i); return fail(); }
            needTabList = true;
        } else if (!strcmp(op, "fill")) {
            J *v = jGet(t, "values");
            if (!v || v->type != J_OBJ) { setErr("parallel task %d (fill) requires object 'values'", i); return fail(); }
            J *clkCheck = jGet(t, "click");
            if (clkCheck && clkCheck->type != J_STR) { setErr("parallel task %d (fill) 'click' must be a string", i); return fail(); }
            J *chkCheck = jGet(t, "checks");
            if (chkCheck) {
                if (chkCheck->type != J_ARR) { setErr("parallel task %d (fill) 'checks' must be an array of strings", i); return fail(); }
                for (J *ci = chkCheck->first; ci; ci = ci->next) {
                    if (ci->type != J_STR || ci->n == 0) { setErr("parallel task %d (fill) 'checks' entries must be non-empty strings", i); return fail(); }
                }
            }
            if (jGet(t, "files")) { setErr("parallel task %d (fill) 'files' upload is not supported in parallel; use single-tab fill/upload", i); return fail(); }
            needTabList = true;
        } else if (!strcmp(op, "batch")) {
            char pfx[64];
            snprintf(pfx, sizeof pfx, "parallel task %d batch", i);
            if (!validateBatchSteps(jGet(t, "steps"), pfx, false, false)) return fail();
            needTabList = true;
        } else {
            setErr("parallel task %d has unsupported op \"%s\"", i, op);
            return fail();
        }
        tasks[i] = t;
    }

    if (!ensureRuntimeLoadedOnce()) return fail();

    double tStart = now();
    double deadline = tStart + timeout;
    Client parCl = {cl->port, timeout};
    bool compactMode = flag(a, "--compact");
    bool usedLiveTabs = false;
    J *tabs = NULL;
    if (needTabList && gPipeMode && compactMode) {
        bool allNonPos = true;
        for (i = 0; i < count; i++) {
            if (!strcmp(jText(jGet(tasks[i], "op")), "open")) continue;
            J *tgtN = jGet(tasks[i], "target");
            const char *tgt = (tgtN && tgtN->type == J_STR) ? tgtN->s : "active";
            if (isPositionalTarget(tgt)) { allNonPos = false; break; }
        }
        if (allNonPos && browserEnsureReadyDl(&parCl, deadline)) {
            J *live = liveTabsToJson("");
            bool allHit = true;
            for (i = 0; i < count; i++) {
                if (!strcmp(jText(jGet(tasks[i], "op")), "open")) continue;
                J *tgtN = jGet(tasks[i], "target");
                const char *tgt = (tgtN && tgtN->type == J_STR) ? tgtN->s : "active";
                if (!pickTabFromList(live, tgt, cl->port)) { allHit = false; free(gErr); gErr = NULL; break; }
            }
            if (allHit) { tabs = live; usedLiveTabs = true; }
        }
    }
    if (needTabList && !tabs) {
        tabs = listTabs(&parCl, "");
        if (!tabs) return fail();
        if (gPipeMode && gBrowserReady && gBrowserPort == cl->port) liveTabsSyncFromList(tabs);
    }
    if (now() >= deadline) { setErr("PARALLEL_TIMEOUT"); return fail(); }

    // Group tasks by resolved tab ID so distinct tabs run in parallel while same-tab tasks stay strictly ordered.
    ParallelGroup *groups = alloc(sizeof(ParallelGroup) * (size_t)count);
    memset(groups, 0, sizeof(ParallelGroup) * (size_t)count);
    int nGroups = 0;
    for (i = 0; i < count; i++) {
        const char *op = jText(jGet(tasks[i], "op"));
        if (!strcmp(op, "open")) {
            groups[nGroups].isOpen = true;
            groups[nGroups].indices[0] = i;
            groups[nGroups].count = 1;
            nGroups++;
            continue;
        }
        J *tgtN = jGet(tasks[i], "target");
        const char *tgt = (tgtN && tgtN->type == J_STR) ? tgtN->s : "active";
        J *tab = pickTabFromList(tabs, tgt, cl->port);
        if (!tab) return fail();
        const char *tabId = jText(jGet(tab, "id"));
        int found = -1;
        for (int g = 0; g < nGroups; g++) {
            if (!groups[g].isOpen && !strcmp(jText(jGet(groups[g].tab, "id")), tabId)) { found = g; break; }
        }
        if (found >= 0) {
            groups[found].indices[groups[found].count++] = i;
        } else {
            groups[nGroups].tab = tab;
            groups[nGroups].indices[0] = i;
            groups[nGroups].count = 1;
            nGroups++;
        }
    }

    ParallelJob job = {
        .cl = cl, .tasks = tasks, .results = alloc(sizeof(J *) * (size_t)count),
        .groups = groups, .groupCount = nGroups, .allowSubmit = flag(a, "--allow-submit"),
        .compact = compactMode, .timeout = timeout, .deadline = deadline,
    };
    bool allPooled = (gPipeMode && nGroups > 0);
    if (gPipeMode && nGroups > 0) {
        if (tabs && !usedLiveTabs) poolSyncTabs(tabs);
        job.pooledSlots = alloc(sizeof(PipeSlot *) * (size_t)nGroups);
        job.pooledOk = alloc(sizeof(bool) * (size_t)nGroups);
        memset(job.pooledSlots, 0, sizeof(PipeSlot *) * (size_t)nGroups);
        memset(job.pooledOk, 0, sizeof(bool) * (size_t)nGroups);
        for (int g = 0; g < nGroups; g++) {
            if (groups[g].isOpen || !groups[g].tab) { allPooled = false; continue; }
            if (now() >= deadline) { allPooled = false; break; }
            PipeSlot *slot = poolAttachPinnedDl(groups[g].tab, timeout, deadline, job.pooledSlots, g);
            if (slot) job.pooledSlots[g] = slot;
            else { allPooled = false; free(gErr); gErr = NULL; }
        }
    }
    bool canMux = allPooled && nGroups > 1;
    for (int g = 0; g < nGroups && canMux; g++) {
        if (groups[g].count != 1) { canMux = false; break; }
        const char *op = jText(jGet(tasks[groups[g].indices[0]], "op"));
        if (strcmp(op, "snapshot") && strcmp(op, "read") && strcmp(op, "eval")) canMux = false;
    }
    if (canMux) {
        Conn **conns = alloc(sizeof(Conn *) * (size_t)nGroups);
        Buf *calls = must(calloc((size_t)nGroups, sizeof(Buf)));
        bool *isRt = alloc(sizeof(bool) * (size_t)nGroups);
        bool *enPage = alloc(sizeof(bool) * (size_t)nGroups);
        J **vals = alloc(sizeof(J *) * (size_t)nGroups);
        const char **errs = alloc(sizeof(const char *) * (size_t)nGroups);
        for (int g = 0; g < nGroups; g++) {
            int idx = groups[g].indices[0];
            J *task = tasks[idx];
            const char *op = jText(jGet(task, "op"));
            conns[g] = &job.pooledSlots[g]->conn;
            if (!strcmp(op, "snapshot")) {
                buildTaskSnapExpr(task, &calls[g], true, job.compact);
                isRt[g] = true;
                enPage[g] = false;
            } else if (!strcmp(op, "read")) {
                buildTaskReadExpr(task, &calls[g], job.compact);
                isRt[g] = true;
                enPage[g] = false;
            } else {
                J *jsNode = jGet(task, "js");
                bufAdd(&calls[g], jsNode->s, jsNode->n);
                isRt[g] = false;
                enPage[g] = true;
            }
        }
        multiTabEvalMux(nGroups, conns, calls, isRt, enPage, deadline, vals, errs, job.pooledOk);
        long long elapsedMs = msSince(tStart);
        for (int g = 0; g < nGroups; g++) {
            free(calls[g].p);
            int idx = groups[g].indices[0];
            J *task = tasks[idx];
            J *tab = groups[g].tab;
            const char *op = jText(jGet(task, "op"));
            J *res = NULL;
            if (vals[g]) {
                if (!strcmp(op, "eval")) {
                    res = withTab(jSet(jNew(J_OBJ), "ok", jBool(true)), tab);
                    jSet(res, "value", jCopy(vals[g]));
                    attachDismissedDialogs(conns[g], res);
                } else {
                    res = withTab(pageJson(vals[g]), tab);
                    if (!res) job.pooledOk[g] = false;
                }
            }
            if (!res) {
                res = jNew(J_OBJ);
                jSet(res, "ok", jBool(false));
                if (tab) { jSet(res, "window", jCopy(jGet(tab, "window"))); jSet(res, "tab", jCopy(jGet(tab, "tab"))); }
                jSet(res, "error", jStr(errs[g] ? errs[g] : (gErr ? gErr : "Task failed")));
                free(gErr); gErr = NULL;
            }
            jSet(res, "index", jInt(idx));
            jSet(res, "op", jStr(op));
            jSet(res, "ms", jInt(elapsedMs));
            job.results[idx] = res;
        }
        free(calls);
    } else {
        pthread_t threads[READ_ALL_WORKERS];
        ParallelWorkerArg wargs[READ_ALL_WORKERS];
        int started = 0;
        while (started < READ_ALL_WORKERS && started < nGroups - 1) {
            wargs[started] = (ParallelWorkerArg){&job, started};
            if (pthread_create(&threads[started], NULL, parallelWorker, &wargs[started]) != 0) break;
            started++;
        }
        parallelRunLoop(&job);
        for (int s = 0; s < started; s++) {
            pthread_join(threads[s], NULL);
            spliceArenaChain(job.workerArenas[s]);
        }
    }
    if (job.pooledSlots) {
        for (int g = 0; g < nGroups; g++) {
            if (job.pooledSlots[g] && !job.pooledOk[g]) poolDropSlot(job.pooledSlots[g]);
        }
    }
    if (gPipeMode) {
        for (int g = 0; g < nGroups; g++) {
            if (groups[g].isOpen) { gLiveDirty = true; break; }
        }
    }

    J *resArr = jNew(J_ARR);
    int succeeded = 0, failed = 0;
    for (i = 0; i < count; i++) {
        if (jTruthy(jGet(job.results[i], "ok"))) succeeded++;
        else failed++;
        jPush(resArr, job.results[i]);
    }
    if (flag(a, "--compact")) {
        for (i = 0; i < count; i++) {
            J *r = job.results[i];
            const char *rop = jText(jGet(r, "op"));
            if (i > 0) outChar('\n');
            if (!jTruthy(jGet(r, "ok"))) {
                Buf hdr = {0};
                bufFmt(&hdr, "=== [%d] %s FAILED ===\n", i, rop);
                outWrite(hdr.p, hdr.n);
                free(hdr.p);
                Buf jb = {0};
                jDump(&jb, r, -1);
                outWrite(jb.p, jb.n);
                outChar('\n');
                free(jb.p);
                continue;
            }
            Buf warn = {0};
            appendActionWarnings(&warn, r, true);
            J *subRead = jGet(r, "read");
            J *subSnap = jGet(r, "snapshot");
            bool subReadStructured = subRead && subRead->type == J_OBJ &&
                (jGet(subRead, "links") || jGet(subRead, "forms") || jGet(subRead, "buttons"));
            bool topReadStructured = (jGet(r, "links") || jGet(r, "forms") || jGet(r, "buttons"));
            bool batchHasData = (!strcmp(rop, "batch") && receiptHasDataStep(jGet(r, "receipt")));
            J *cStr = (!topReadStructured && !batchHasData) ? jGet(r, "compact") : NULL;
            if (!cStr && subRead && subRead->type == J_OBJ && !subReadStructured && !batchHasData) cStr = jGet(subRead, "compact");
            if (!cStr && subSnap && subSnap->type == J_OBJ && !batchHasData) cStr = jGet(subSnap, "compact");
            if (cStr && cStr->type == J_STR && cStr->n > 0) {
                Buf hdr = {0};
                bufFmt(&hdr, "=== [%d] %s (%lldms)%s%s ===\n", i, rop, jIntOr(r, "ms", 0),
                       warn.n ? " " : "", warn.n ? warn.p : "");
                outWrite(hdr.p, hdr.n);
                free(hdr.p);
                outWrite(cStr->s, cStr->n);
                outChar('\n');
            } else if (subRead && subRead->type == J_OBJ && !subReadStructured &&
                       jGet(subRead, "text") && jGet(subRead, "text")->type == J_STR) {
                Buf hdr = {0};
                bufFmt(&hdr, "=== [%d] %s (%lldms)%s%s | %s | %s ===\n", i, rop, jIntOr(r, "ms", 0),
                       warn.n ? " " : "", warn.n ? warn.p : "",
                       jText(jGet(subRead, "title")), jText(jGet(subRead, "url")));
                outWrite(hdr.p, hdr.n);
                free(hdr.p);
                J *tx = jGet(subRead, "text");
                outWrite(tx->s, tx->n);
                outChar('\n');
            } else if (!topReadStructured && jGet(r, "text") && jGet(r, "text")->type == J_STR) {
                Buf hdr = {0};
                bufFmt(&hdr, "=== [%d] %s (%lldms)%s%s | %s | %s ===\n", i, rop, jIntOr(r, "ms", 0),
                       warn.n ? " " : "", warn.n ? warn.p : "",
                       jText(jGet(r, "title")), jText(jGet(r, "url")));
                outWrite(hdr.p, hdr.n);
                free(hdr.p);
                J *tx = jGet(r, "text");
                outWrite(tx->s, tx->n);
                outChar('\n');
            } else {
                Buf hdr = {0};
                bufFmt(&hdr, "=== [%d] %s (%lldms)%s%s ===\n", i, rop, jIntOr(r, "ms", 0),
                       warn.n ? " " : "", warn.n ? warn.p : "");
                outWrite(hdr.p, hdr.n);
                free(hdr.p);
                Buf jb = {0};
                jDump(&jb, r, -1);
                outWrite(jb.p, jb.n);
                outChar('\n');
                free(jb.p);
            }
            free(warn.p);
        }
        return failed == 0 ? 0 : 3;
    }
    J *out = jNew(J_OBJ);
    jSet(out, "ok", jBool(failed == 0));
    jSet(out, "count", jInt(count));
    jSet(out, "succeeded", jInt(succeeded));
    jSet(out, "failed", jInt(failed));
    jSet(out, "wallMs", jInt(msSince(tStart)));
    jSet(out, "results", resArr);
    printJson(out);
    return failed == 0 ? 0 : 3;
}

static int b64Val(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static unsigned char *b64Decode(const char *in, size_t inLen, size_t *outLen) {
    size_t cap = (inLen / 4 + 1) * 3 + 4;
    unsigned char *out = malloc(cap);
    if (!out) { setErr("Out of memory decoding base64 screenshot"); return NULL; }
    size_t n = 0;
    uint32_t buf = 0;
    int bits = 0;
    for (size_t i = 0; i < inLen; i++) {
        unsigned char ch = (unsigned char)in[i];
        if (ch == '=' || ch == '\r' || ch == '\n' || ch == ' ' || ch == '\t') continue;
        int v = b64Val(ch);
        if (v < 0) { free(out); setErr("Invalid base64 data from Page.captureScreenshot"); return NULL; }
        buf = ((buf << 6) | (uint32_t)v) & 0xFFFFu;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[n++] = (unsigned char)((buf >> bits) & 0xFFu);
        }
    }
    *outLen = n;
    return out;
}

static bool writeBytesAtomic(const char *path, const unsigned char *data, size_t len) {
    if (!path || !*path) { setErr("Screenshot path cannot be empty"); return false; }
    Buf tmp = {0};
    bufFmt(&tmp, "%s.tmp.XXXXXX", path);
    int fd = mkstemp(tmp.p);
    if (fd < 0) { setErr("Cannot create temp file for %s: %s", path, strerror(errno)); free(tmp.p); return false; }
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            setErr("Write failed on %s: %s", path, strerror(errno));
            close(fd); unlink(tmp.p); free(tmp.p);
            return false;
        }
        off += (size_t)w;
    }
    if (close(fd) != 0 || rename(tmp.p, path) != 0) {
        setErr("Failed to finalize %s: %s", path, strerror(errno));
        unlink(tmp.p); free(tmp.p);
        return false;
    }
    free(tmp.p);
    return true;
}

static bool doubleArg(const char *name, const char *s, double *out) {
    if (!s || !*s) { setErr("%s needs a finite number", name); return false; }
    char *end = NULL;
    double v = strtod(s, &end);
    if (end == s || *end != '\0' || !isfinite(v)) {
        setErr("%s needs a finite number, got \"%s\"", name, s);
        return false;
    }
    *out = v;
    return true;
}

static J *resolveElementRectOnConn(Conn *c, const char *selector, bool skipTransparent) {
    Buf js = {0};
    bufStr(&js, "(() => { let els = null; try { els = document.querySelectorAll(");
    addStr(&js, selector);
    bufStr(&js, "); } catch(e) { return {ok:false, error:'INVALID_SELECTOR'}; } if (!els || !els.length) return {ok:false, error:'NOT_FOUND'};"
                "const isOp=(c)=>{if(typeof c.checkVisibility==='function'){try{if(!c.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))return false;}catch(e){}}const st=getComputedStyle(c);return st.display!=='none'&&st.visibility!=='hidden'&&parseFloat(st.opacity)!==0;};"
                "const isLay=(c)=>{if(typeof c.checkVisibility==='function'){try{if(!c.checkVisibility({checkVisibilityCSS:true}))return false;}catch(e){}}const st=getComputedStyle(c);return st.display!=='none'&&st.visibility!=='hidden';};"
                "let el = null, fb = null; for (let i = 0; i < els.length; i++) { const c = els[i]; const r0 = c.getBoundingClientRect(); if (!(r0 && r0.width > 0 && r0.height > 0)) continue; if (isOp(c)) { el = c; break; }");
    if (!skipTransparent) {
        bufStr(&js, " if (!fb && isLay(c)) fb = c;");
    }
    bufStr(&js, " } if (!el) el = fb; if (!el) return {ok:false, error:'EMPTY_RECT'};"
                "try { el.scrollIntoView({behavior:'instant', block:'center', inline:'center'}); } catch(e) {}"
                "const r = el.getBoundingClientRect();"
                "if (!r || !(r.width > 0) || !(r.height > 0)) return {ok:false, error:'EMPTY_RECT'};"
                "return {ok:true, tag:(el.tagName||'').toUpperCase(), x:r.left, y:r.top, px:r.left+window.scrollX, py:r.top+window.scrollY, width:r.width, height:r.height, dpr:window.devicePixelRatio||1}; })()");
    J *res = evalJs(c, js.p, js.n);
    free(js.p);
    if (!res || res->type != J_OBJ) return NULL;
    if (!jTruthy(jGet(res, "ok"))) {
        setErr("Selector \"%s\" failed: %s", selector, jText(jGet(res, "error")));
        return NULL;
    }
    return res;
}

static double jNumVal(const J *obj, const char *k) {
    J *v = jGet(obj, k);
    return (v && v->type == J_NUM && v->s) ? strtod(v->s, NULL) : 0.0;
}

static bool dispatchCdpMouse(Conn *c, const char *type, double x, double y, const char *button, int buttons, int clickCount) {
    Buf p = {0};
    bufFmt(&p, "{\"type\": "); addStr(&p, type);
    bufFmt(&p, ", \"x\": %.2f, \"y\": %.2f, \"button\": ", x, y); addStr(&p, button);
    bufFmt(&p, ", \"buttons\": %d, \"clickCount\": %d}", buttons, clickCount);
    J *r = cdpCall(c, "Input.dispatchMouseEvent", p.p, p.n);
    free(p.p);
    return r != NULL;
}

static J *evalRuntimeJsonOnConn(Conn *c, const Buf *call) {
    J *raw = evalRuntimeOnConn(c, call);
    if (!raw) return NULL;
    if (raw->type == J_STR) return jParse(raw->s, raw->n);
    return raw;
}

static int guardPointOnConn(Conn *c, double vx, double vy, bool allowSubmit, J **blockedOut) {
    if (allowSubmit) return 0;
    Buf call = {0};
    bufFmt(&call, "window.__sctl.guardAtPoint(%.2f, %.2f, false)", vx, vy);
    J *res = evalRuntimeJsonOnConn(c, &call);
    free(call.p);
    if (!res || res->type != J_OBJ) return -1;
    if (!jTruthy(jGet(res, "ok"))) {
        if (blockedOut) *blockedOut = res;
        return 1;
    }
    return 0;
}

static void finishTabConn(const Client *cl, J *tab, Conn *c, bool borrowed, bool keep) {
    c->deadline = 0;
    if (borrowed && keep) connSetTimeout(c, cl->timeout);
    releaseTabConn(tab, c, borrowed, keep);
}

static void ensureTabVisibleForInput(Conn *c) {
    // C22/C29: Only call Page.bringToFront when the tab is hidden so Input.dispatchMouseEvent avoids 5s hidden-compositor stalls without disturbing already-visible tabs.
    J *vis = evalJs(c, "document.visibilityState", 24);
    if (vis && vis->type == J_STR && vis->n == 6 && !memcmp(vis->s, "hidden", 6)) {
        (void)cdpCall(c, "Page.bringToFront", "{}", 2);
    }
}

static J *execScreenshotOnConn(Conn *c, const char *outPath, const char *selector, bool fullPage, bool *connOkOut) {
    if (connOkOut) *connOkOut = true;
    Buf params = {0};
    J *rect = NULL;
    J *dprNode = NULL;
    J *smallNode = NULL;
    int scale = 1;
    if (selector && *selector) {
        rect = resolveElementRectOnConn(c, selector, true);
        if (!rect) return NULL;
        dprNode = jGet(rect, "dpr");
        double px = jNumVal(rect, "px"), py = jNumVal(rect, "py");
        double rw = jNumVal(rect, "width"), rh = jNumVal(rect, "height");
        const char *rtag = jText(jGet(rect, "tag"));
        scale = (rtag && !strcmp(rtag, "IMG") && rw < 200.0 && rh < 200.0) ? 4 : 1;
        bufFmt(&params, "{\"format\":\"png\",\"captureBeyondViewport\":true,\"clip\":{\"x\":%.2f,\"y\":%.2f,\"width\":%.2f,\"height\":%.2f,\"scale\":%d}}", px, py, rw, rh, scale);
    } else {
        static const char kShotMetaJs[] =
            "(() => { const dpr = window.devicePixelRatio || 1; const vw = window.innerWidth || 0, vh = window.innerHeight || 0; let small = null;"
            "const isVis=(el)=>{if(typeof el.checkVisibility==='function'){try{if(!el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))return false;}catch(e){}}const st=getComputedStyle(el);return st.display!=='none'&&st.visibility!=='hidden'&&parseFloat(st.opacity)!==0;};"
            "if (vw >= 600 && vh >= 400 && document.body) { const kids = document.body.children; const vis = []; let x1 = Infinity, y1 = Infinity, x2 = -Infinity, y2 = -Infinity;"
            "for (let i = 0; i < kids.length && i < 32; i++) { const k = kids[i]; const tag = (k.tagName || '').toUpperCase();"
            "if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'LINK') continue; if (!isVis(k)) continue; const r = k.getBoundingClientRect();"
            "if (!(r.width > 0 && r.height > 0)) continue; vis.push({ el: k, r });"
            "if (r.left < x1) x1 = r.left; if (r.top < y1) y1 = r.top; if (r.right > x2) x2 = r.right; if (r.bottom > y2) y2 = r.bottom; }"
            "const bw = x2 - x1, bh = y2 - y1;"
            "if (vis.length > 0 && bw > 0 && bh > 0 && bw < 400 && bh < 400 && bw < vw * 0.35 && bh < vh * 0.5) {"
            "for (let i = 0; i < vis.length; i++) { const id = vis[i].el.id || ''; if (/^[A-Za-z_][A-Za-z0-9_-]*$/.test(id)) {"
            "small = { selector: '#' + id, width: Math.round(vis[i].r.width), height: Math.round(vis[i].r.height) }; break; } }"
            "if (small) { const imgs = document.querySelectorAll('img'); let firstVis = null; for (let i = 0; i < imgs.length && i < 32; i++) {"
            "const im = imgs[i]; if (!isVis(im)) continue; const ir = im.getBoundingClientRect();"
            "if (!(ir.width > 0 && ir.height > 0)) continue; if (!firstVis) firstVis = { im, ir };"
            "if (ir.width < 200 && ir.height < 200) {"
            "let imSel = ''; if (firstVis.im === im) imSel = 'img';"
            "else if (im.id && /^[A-Za-z_][A-Za-z0-9_-]*$/.test(im.id) && document.querySelector('#' + im.id) === im) imSel = '#' + im.id;"
            "else if (im.parentElement && im.parentElement.id && /^[A-Za-z_][A-Za-z0-9_-]*$/.test(im.parentElement.id)) { const ps = '#' + im.parentElement.id + ' > img'; if (document.querySelector(ps) === im) imSel = ps; }"
            "if (imSel) { small.imgSelector = imSel; small.imgWidth = Math.round(ir.width); small.imgHeight = Math.round(ir.height); break; } } } } } }"
            "return { dpr, small }; })()";
        J *meta = evalJs(c, kShotMetaJs, sizeof(kShotMetaJs) - 1);
        if (meta && meta->type == J_OBJ) {
            J *dn = jGet(meta, "dpr");
            if (dn && dn->type == J_NUM) dprNode = dn;
            J *sn = jGet(meta, "small");
            if (!fullPage && sn && sn->type == J_OBJ) smallNode = sn;
        }
        if (fullPage) {
            bufStr(&params, "{\"format\":\"png\",\"captureBeyondViewport\":true}");
        } else {
            bufStr(&params, "{\"format\":\"png\"}");
        }
    }
    J *shot = cdpCall(c, "Page.captureScreenshot", params.p, params.n);
    free(params.p);
    if (!shot) { if (connOkOut) *connOkOut = false; return NULL; }
    J *dataNode = jGet(shot, "data");
    if (!dataNode || dataNode->type != J_STR || dataNode->n == 0) {
        setErr("Page.captureScreenshot returned no image data");
        return NULL;
    }
    size_t pngLen = 0;
    unsigned char *png = b64Decode(dataNode->s, dataNode->n, &pngLen);
    if (!png) return NULL;
    bool wrote = writeBytesAtomic(outPath, png, pngLen);
    free(png);
    if (!wrote) return NULL;
    double baseDpr = (dprNode && dprNode->type == J_NUM && dprNode->s) ? strtod(dprNode->s, NULL) : 1.0;
    if (!(baseDpr > 0.0)) baseDpr = 1.0;
    double effDpr = baseDpr * (double)scale;
    char dprBuf[32];
    if (floor(effDpr) == effDpr) snprintf(dprBuf, sizeof(dprBuf), "%.0f", effDpr);
    else snprintf(dprBuf, sizeof(dprBuf), "%.3g", effDpr);
    J *out = jNew(J_OBJ);
    jSet(out, "ok", jBool(true));
    jSet(out, "path", jStr(outPath));
    jSet(out, "bytes", jInt((long long)pngLen));
    jSet(out, "dpr", jParse(dprBuf, strlen(dprBuf)));
    if (smallNode) jSet(out, "smallContent", jCopy(smallNode));
    if (rect) {
        J *clip = jNew(J_OBJ);
        J *fx = jGet(rect, "x"), *fy = jGet(rect, "y"), *fw = jGet(rect, "width"), *fh = jGet(rect, "height");
        if (fx) jSet(clip, "x", jCopy(fx));
        if (fy) jSet(clip, "y", jCopy(fy));
        if (fw) jSet(clip, "width", jCopy(fw));
        if (fh) jSet(clip, "height", jCopy(fh));
        jSet(clip, "scale", jInt(scale));
        jSet(clip, "dpr", jParse(dprBuf, strlen(dprBuf)));
        jSet(out, "clip", clip);
    }
    return out;
}

static int cmdScreenshot(const Client *cl, const char *target, const char *outPath, const char *selector, bool fullPage, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    bool connOk = true;
    J *out = execScreenshotOnConn(&c, outPath, selector, fullPage, &connOk);
    finishTabConn(cl, tab, &c, borrowed, out != NULL && connOk);
    if (!out) return (selector && *selector && connOk) ? failCode(3) : fail();
    return show(out);
}

static bool sleepBounded(double deadline, long long ms) {
    if (ms <= 0) return true;
    double end = now() + (double)ms / 1000.0;
    while (true) {
        double t = now();
        if (t >= end) return true;
        if (deadline > 0 && t >= deadline) return false;
        double step = end - t;
        if (deadline > 0 && deadline - t < step) step = deadline - t;
        if (step > 0.025) step = 0.025;
        if (step > 0) nap(step);
    }
}

static bool dispatchCdpKey(Conn *c, const char *type, const char *key, const char *code, int vk, int mods, const char *text) {
    Buf p = {0};
    bufFmt(&p, "{\"type\": "); addStr(&p, type);
    bufStr(&p, ", \"key\": "); addStr(&p, key);
    bufStr(&p, ", \"code\": "); addStr(&p, code);
    bufFmt(&p, ", \"windowsVirtualKeyCode\": %d, \"nativeVirtualKeyCode\": %d, \"modifiers\": %d", vk, vk, mods);
    if (text && *text) {
        bufStr(&p, ", \"text\": "); addStr(&p, text);
        bufStr(&p, ", \"unmodifiedText\": "); addStr(&p, text);
    }
    bufStr(&p, "}");
    J *r = cdpCall(c, "Input.dispatchKeyEvent", p.p, p.n);
    free(p.p);
    return r != NULL;
}

static void mapCdpKey(const char *rawKey, bool shift, bool hasNonShiftMod,
                      char *outKey, size_t ksz, char *outCode, size_t csz, int *outVk,
                      char *outText, size_t tsz) {
    outText[0] = '\0';
    *outVk = 0;
    struct KeyDef { const char *name; const char *key; const char *code; int vk; const char *text; };
    static const struct KeyDef table[] = {
        {"Enter", "Enter", "Enter", 13, "\r"},
        {"Escape", "Escape", "Escape", 27, ""},
        {"Esc", "Escape", "Escape", 27, ""},
        {"Tab", "Tab", "Tab", 9, ""},
        {"Backspace", "Backspace", "Backspace", 8, ""},
        {"Delete", "Delete", "Delete", 46, ""},
        {"Space", " ", "Space", 32, " "},
        {" ", " ", "Space", 32, " "},
        {"ArrowUp", "ArrowUp", "ArrowUp", 38, ""},
        {"ArrowDown", "ArrowDown", "ArrowDown", 40, ""},
        {"ArrowLeft", "ArrowLeft", "ArrowLeft", 37, ""},
        {"ArrowRight", "ArrowRight", "ArrowRight", 39, ""},
        {"Home", "Home", "Home", 36, ""},
        {"End", "End", "End", 35, ""},
        {"PageUp", "PageUp", "PageUp", 33, ""},
        {"PageDown", "PageDown", "PageDown", 34, ""},
        {"Control", "Control", "ControlLeft", 17, ""},
        {"Shift", "Shift", "ShiftLeft", 16, ""},
        {"Alt", "Alt", "AltLeft", 18, ""},
        {"Meta", "Meta", "MetaLeft", 91, ""},
        {NULL, NULL, NULL, 0, NULL}
    };
    for (int i = 0; table[i].name; i++) {
        if (!strcmp(rawKey, table[i].name)) {
            snprintf(outKey, ksz, "%s", table[i].key);
            snprintf(outCode, csz, "%s", table[i].code);
            *outVk = table[i].vk;
            if (!hasNonShiftMod && table[i].text[0]) snprintf(outText, tsz, "%s", table[i].text);
            return;
        }
    }
    if (rawKey[0] == 'F' && rawKey[1] >= '1' && rawKey[1] <= '9') {
        long fn = strtol(rawKey + 1, NULL, 10);
        if (fn >= 1 && fn <= 12) {
            snprintf(outKey, ksz, "%s", rawKey);
            snprintf(outCode, csz, "%s", rawKey);
            *outVk = 111 + (int)fn;
            return;
        }
    }
    if (strlen(rawKey) == 1) {
        unsigned char ch = (unsigned char)rawKey[0];
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
            char upper = (char)(ch >= 'a' ? (ch - 'a' + 'A') : ch);
            char lower = (char)(ch >= 'A' && ch <= 'Z' ? (ch - 'A' + 'a') : ch);
            char emit = shift ? upper : lower;
            snprintf(outKey, ksz, "%c", emit);
            snprintf(outCode, csz, "Key%c", upper);
            *outVk = (int)upper;
            if (!hasNonShiftMod) snprintf(outText, tsz, "%c", emit);
            return;
        }
        if (ch >= '0' && ch <= '9') {
            snprintf(outKey, ksz, "%c", (char)ch);
            snprintf(outCode, csz, "Digit%c", (char)ch);
            *outVk = (int)ch;
            if (!hasNonShiftMod) snprintf(outText, tsz, "%c", (char)ch);
            return;
        }
        snprintf(outKey, ksz, "%c", (char)ch);
        snprintf(outCode, csz, "%c", (char)ch);
        *outVk = (int)ch;
        if (!hasNonShiftMod) snprintf(outText, tsz, "%c", (char)ch);
        return;
    }
    snprintf(outKey, ksz, "%s", rawKey);
    snprintf(outCode, csz, "%s", rawKey);
}

static J *execClickXYOnConn(Conn *c, double x, double y, const char *selector, bool isDouble, bool isRight, long long holdMs, bool allowSubmit, int *failCodeOut, bool *connOkOut) {
    if (failCodeOut) *failCodeOut = 2;
    if (connOkOut) *connOkOut = true;
    ensureTabVisibleForInput(c);
    double vx = x, vy = y;
    if (selector && *selector) {
        J *rect = resolveElementRectOnConn(c, selector, false);
        if (!rect) { if (failCodeOut) *failCodeOut = 3; return NULL; }
        double rx = jNumVal(rect, "x"), ry = jNumVal(rect, "y");
        double rw = jNumVal(rect, "width"), rh = jNumVal(rect, "height");
        if (x < 0 || y < 0 || x > rw || y > rh) {
            setErr("click-xy (%.1f, %.1f) outside selector \"%s\" bounds (%.1fx%.1f)", x, y, selector, rw, rh);
            if (failCodeOut) *failCodeOut = 1;
            return NULL;
        }
        vx = rx + x;
        vy = ry + y;
    }
    const char *btn = isRight ? "right" : "left";
    int btnMask = isRight ? 2 : 1;
    // G1: Move mouse first so hover-triggered DOM swaps are visible, then guard before EVERY press (including 2nd click of --double).
    bool ok = dispatchCdpMouse(c, "mouseMoved", vx, vy, "none", 0, 0);
    int clicks = isDouble ? 2 : 1;
    for (int k = 1; ok && k <= clicks; k++) {
        J *blocked = NULL;
        int gRc = guardPointOnConn(c, vx, vy, allowSubmit, &blocked);
        if (gRc != 0) {
            if (gRc > 0 && blocked) {
                if (isDouble) jSet(blocked, "clicksDelivered", jInt(k - 1));
                if (failCodeOut) *failCodeOut = 3;
                return blocked;
            }
            if (connOkOut) *connOkOut = false;
            return NULL;
        }
        ok = dispatchCdpMouse(c, "mousePressed", vx, vy, btn, btnMask, k);
        if (ok) {
            bool holdOk = true;
            if (holdMs > 0) {
                double releaseReserve = (c->deadline > 0) ? (c->deadline - 0.25) : 0;
                holdOk = sleepBounded(releaseReserve, holdMs);
            }
            double savedDl = c->deadline;
            if (!holdOk && savedDl > 0) c->deadline = now() + 0.5;
            bool relOk = dispatchCdpMouse(c, "mouseReleased", vx, vy, btn, 0, k);
            c->deadline = savedDl;
            if (!holdOk) {
                setErr("click-xy hold timed out after deadline");
                ok = false;
            } else {
                ok = relOk;
            }
        }
    }
    if (!ok) { if (connOkOut) *connOkOut = false; return NULL; }
    Buf resBuf = {0};
    bufFmt(&resBuf, "{\"ok\": true, \"action\": \"click-xy\", \"x\": %.2f, \"y\": %.2f, \"viewportX\": %.2f, \"viewportY\": %.2f, \"double\": %s, \"right\": %s",
           x, y, vx, vy, boolText(isDouble), boolText(isRight));
    if (holdMs > 0) bufFmt(&resBuf, ", \"holdMs\": %lld", holdMs);
    bufStr(&resBuf, "}");
    J *out = jParse(resBuf.p, resBuf.n);
    free(resBuf.p);
    return out;
}

static int cmdClickXY(const Client *cl, const char *target, double x, double y, const char *selector, bool isDouble, bool isRight, long long holdMs, bool allowSubmit,
                      const Buf *snapJs, bool wantSnap, bool compact, SettleMode settleMode, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    bool doSettle = wantSnap && settleMode == SETTLE_ADAPTIVE;
    char *settleScriptId = NULL;
    if (doSettle) {
        settleScriptId = addSettleOnNewDoc(&c);
        (void)evalJs(&c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
        free(gErr); gErr = NULL;
    }
    int fc = 2; bool connOk = true;
    J *out = execClickXYOnConn(&c, x, y, selector, isDouble, isRight, holdMs, allowSubmit, &fc, &connOk);
    if (out && jTruthy(jGet(out, "ok")) && wantSnap && snapJs && snapJs->n > 0) {
        if (doSettle) {
            double rem = dl - now();
            double settleBudget = rem - 0.25;
            if (settleBudget > 3.0) settleBudget = 3.0;
            bool settled = false;
            if (settleBudget > 0.05) {
                settled = waitChromeSettle(&c, settleBudget);
                free(gErr); gErr = NULL;
            }
            jSet(out, "settled", jBool(settled));
        }
        J *snap = evalRuntimeJsonOnConn(&c, snapJs);
        if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
        else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
    }
    if (settleScriptId) {
        removeSettleOnNewDoc(&c, settleScriptId);
    }
    if (out) attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, connOk);
    if (!out) return failCode(fc);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        return showCompactActionSnap(out, "clicked-xy");
    }
    return show(out);
}

static J *execDragXYOnConn(Conn *c, double x1, double y1, double x2, double y2, const char *selector, int steps, bool allowSubmit, int *failCodeOut, bool *connOkOut) {
    if (failCodeOut) *failCodeOut = 2;
    if (connOkOut) *connOkOut = true;
    ensureTabVisibleForInput(c);
    double vx1 = x1, vy1 = y1, vx2 = x2, vy2 = y2;
    if (selector && *selector) {
        J *rect = resolveElementRectOnConn(c, selector, false);
        if (!rect) { if (failCodeOut) *failCodeOut = 3; return NULL; }
        double rx = jNumVal(rect, "x"), ry = jNumVal(rect, "y");
        double rw = jNumVal(rect, "width"), rh = jNumVal(rect, "height");
        if (x1 < 0 || y1 < 0 || x1 > rw || y1 > rh || x2 < 0 || y2 < 0 || x2 > rw || y2 > rh) {
            setErr("drag-xy coordinates outside selector \"%s\" bounds (%.1fx%.1f)", selector, rw, rh);
            if (failCodeOut) *failCodeOut = 1;
            return NULL;
        }
        vx1 = rx + x1; vy1 = ry + y1;
        vx2 = rx + x2; vy2 = ry + y2;
    }
    // G1: Move to start point before guard check so hover-swapped controls at drag start are caught.
    if (!dispatchCdpMouse(c, "mouseMoved", vx1, vy1, "none", 0, 0)) {
        if (connOkOut) *connOkOut = false;
        return NULL;
    }
    J *blocked = NULL;
    int g1 = guardPointOnConn(c, vx1, vy1, allowSubmit, &blocked);
    if (g1 != 0) {
        if (g1 > 0 && blocked) { if (failCodeOut) *failCodeOut = 3; return blocked; }
        if (connOkOut) *connOkOut = false;
        return NULL;
    }
    int g2 = guardPointOnConn(c, vx2, vy2, allowSubmit, &blocked);
    if (g2 != 0) {
        if (g2 > 0 && blocked) { if (failCodeOut) *failCodeOut = 3; return blocked; }
        if (connOkOut) *connOkOut = false;
        return NULL;
    }
    bool ok = dispatchCdpMouse(c, "mousePressed", vx1, vy1, "left", 1, 1);
    bool pressed = ok;
    double lastX = vx1, lastY = vy1;
    for (int s = 1; ok && s <= steps; s++) {
        double frac = (double)s / (double)steps;
        double mx = vx1 + (vx2 - vx1) * frac;
        double my = vy1 + (vy2 - vy1) * frac;
        ok = dispatchCdpMouse(c, "mouseMoved", mx, my, "left", 1, 0);
        if (ok) { lastX = mx; lastY = my; }
    }
    if (pressed) {
        if (ok) {
            ok = dispatchCdpMouse(c, "mouseReleased", vx2, vy2, "left", 0, 1);
        } else {
            // C22: Best-effort mouse release so a mid-drag error never leaves the button stuck pressed.
            char *savedErr = gErr ? strdup(gErr) : NULL;
            double savedDl = c->deadline;
            c->deadline = now() + 0.5;
            (void)dispatchCdpMouse(c, "mouseReleased", lastX, lastY, "left", 0, 1);
            c->deadline = savedDl;
            free(gErr);
            gErr = savedErr;
        }
    }
    if (!ok) { if (connOkOut) *connOkOut = false; return NULL; }
    Buf resBuf = {0};
    bufFmt(&resBuf, "{\"ok\": true, \"action\": \"drag-xy\", \"from\": [%.2f, %.2f], \"to\": [%.2f, %.2f], \"steps\": %d}", x1, y1, x2, y2, steps);
    J *out = jParse(resBuf.p, resBuf.n);
    free(resBuf.p);
    return out;
}

static int cmdDragXY(const Client *cl, const char *target, double x1, double y1, double x2, double y2, const char *selector, int steps, bool allowSubmit,
                     const Buf *snapJs, bool wantSnap, bool compact, SettleMode settleMode, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    bool doSettle = wantSnap && settleMode == SETTLE_ADAPTIVE;
    char *settleScriptId = NULL;
    if (doSettle) {
        settleScriptId = addSettleOnNewDoc(&c);
        (void)evalJs(&c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
        free(gErr); gErr = NULL;
    }
    int fc = 2; bool connOk = true;
    J *out = execDragXYOnConn(&c, x1, y1, x2, y2, selector, steps, allowSubmit, &fc, &connOk);
    if (out && jTruthy(jGet(out, "ok")) && wantSnap && snapJs && snapJs->n > 0) {
        if (doSettle) {
            double rem = dl - now();
            double settleBudget = rem - 0.25;
            if (settleBudget > 3.0) settleBudget = 3.0;
            bool settled = false;
            if (settleBudget > 0.05) {
                settled = waitChromeSettle(&c, settleBudget);
                free(gErr); gErr = NULL;
            }
            jSet(out, "settled", jBool(settled));
        }
        J *snap = evalRuntimeJsonOnConn(&c, snapJs);
        if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
        else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
    }
    if (settleScriptId) {
        removeSettleOnNewDoc(&c, settleScriptId);
    }
    if (out) attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, connOk);
    if (!out) return failCode(fc);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        return showCompactActionSnap(out, "dragged-xy");
    }
    return show(out);
}

static int cmdHover(const Client *cl, const char *target, const char *qArg, bool useCss, bool literalText, bool strict,
                    const Buf *snapJs, bool wantSnap, bool compact, SettleMode settleMode, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    ensureTabVisibleForInput(&c);
    bool doSettle = wantSnap && settleMode == SETTLE_ADAPTIVE;
    if (doSettle) {
        (void)evalJs(&c, CHROME_SETTLE_ARM_JS, strlen(CHROME_SETTLE_ARM_JS));
        free(gErr); gErr = NULL;
    }
    Buf locCall = {0};
    bufStr(&locCall, "window.__sctl.locateForOs("); addStr(&locCall, qArg);
    bufFmt(&locCall, ", %s, false, {\"literalText\": %s, \"strict\": %s, \"dispatchHover\": true})",
           boolText(useCss), boolText(literalText), boolText(strict));
    J *loc = evalRuntimeJsonOnConn(&c, &locCall);
    free(locCall.p);
    if (!loc || loc->type != J_OBJ) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    if (!jTruthy(jGet(loc, "ok"))) {
        attachDismissedDialogs(&c, loc);
        finishTabConn(cl, tab, &c, borrowed, true);
        printJson(loc);
        return 3;
    }
    double vx = jNumVal(loc, "vx"), vy = jNumVal(loc, "vy");
    bool ok = dispatchCdpMouse(&c, "mouseMoved", vx, vy, "none", 0, 0);
    if (!ok) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    J *out = jNew(J_OBJ);
    jSet(out, "ok", jBool(true));
    jSet(out, "action", jStr("hover"));
    jSet(out, "hovered", jStr(jText(jGet(loc, "label"))));
    jSet(out, "tag", jStr(jText(jGet(loc, "tag"))));
    jSet(out, "vx", jCopy(jGet(loc, "vx")));
    jSet(out, "vy", jCopy(jGet(loc, "vy")));
    if (wantSnap && snapJs && snapJs->n > 0) {
        if (doSettle) {
            double rem = dl - now();
            if (rem > 0.05) (void)waitChromeSettle(&c, rem < 2.0 ? rem : 2.0);
            free(gErr); gErr = NULL;
        }
        J *snap = evalRuntimeJsonOnConn(&c, snapJs);
        if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
        else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
    }
    attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, true);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        Buf lead = {0}; bufStr(&lead, "hovered:"); bufStr(&lead, jText(jGet(out, "hovered")));
        int rc = showCompactActionSnap(out, lead.p);
        free(lead.p);
        return rc;
    }
    return showOk(out);
}

static int cmdDrag(const Client *cl, const char *target, const char *fromArg, const char *toArg, bool useCss, int steps,
                   bool allowSubmit, const Buf *snapJs, bool wantSnap, bool compact, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    ensureTabVisibleForInput(&c);
    Buf pairCall = {0};
    bufStr(&pairCall, "window.__sctl.locatePairForOs("); addStr(&pairCall, fromArg);
    bufStr(&pairCall, ", "); addStr(&pairCall, toArg);
    bufFmt(&pairCall, ", %s)", boolText(useCss));
    J *pr = evalRuntimeJsonOnConn(&c, &pairCall);
    free(pairCall.p);
    if (!pr || pr->type != J_OBJ) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    if (!jTruthy(jGet(pr, "ok"))) {
        attachDismissedDialogs(&c, pr);
        finishTabConn(cl, tab, &c, borrowed, true);
        printJson(pr);
        return 3;
    }
    J *fromObj = jGet(pr, "from");
    J *toObj = jGet(pr, "to");
    double x1 = jNumVal(fromObj, "vx"), y1 = jNumVal(fromObj, "vy");
    double x2 = jGet(pr, "dropX") ? jNumVal(pr, "dropX") : jNumVal(toObj, "vx");
    double y2 = jGet(pr, "dropY") ? jNumVal(pr, "dropY") : jNumVal(toObj, "vy");
    int fc = 2; bool connOk = true;
    J *out = execDragXYOnConn(&c, x1, y1, x2, y2, NULL, steps, allowSubmit, &fc, &connOk);
    if (!out) {
        finishTabConn(cl, tab, &c, borrowed, connOk);
        return failCode(fc);
    }
    if (jTruthy(jGet(out, "ok"))) {
        jSet(out, "action", jStr("drag"));
        if (jGet(pr, "fromLabel")) jSet(out, "fromLabel", jCopy(jGet(pr, "fromLabel")));
        if (jGet(pr, "toLabel")) jSet(out, "toLabel", jCopy(jGet(pr, "toLabel")));
        if (wantSnap && snapJs && snapJs->n > 0) {
            nap(0.03);
            J *snap = evalRuntimeJsonOnConn(&c, snapJs);
            if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
            else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
        }
    }
    attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, connOk);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        return showCompactActionSnap(out, "dragged");
    }
    return showOk(out);
}

static int cmdClickHold(const Client *cl, const char *target, const char *qArg, bool useCss, bool literalText, bool strict,
                        long long holdMs, bool allowSubmit, const Buf *snapJs, bool wantSnap, bool compact, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    Buf locCall = {0};
    bufStr(&locCall, "window.__sctl.locateForOs("); addStr(&locCall, qArg);
    bufFmt(&locCall, ", %s, %s, {\"literalText\": %s, \"strict\": %s, \"checkSubmit\": true, \"checkHitPoint\": true})",
           boolText(useCss), boolText(allowSubmit), boolText(literalText), boolText(strict));
    J *loc = evalRuntimeJsonOnConn(&c, &locCall);
    free(locCall.p);
    if (!loc || loc->type != J_OBJ) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    if (!jTruthy(jGet(loc, "ok"))) {
        attachDismissedDialogs(&c, loc);
        finishTabConn(cl, tab, &c, borrowed, true);
        printJson(loc);
        return 3;
    }
    double vx = jNumVal(loc, "vx"), vy = jNumVal(loc, "vy");
    int fc = 2; bool connOk = true;
    J *out = execClickXYOnConn(&c, vx, vy, NULL, false, false, holdMs, allowSubmit, &fc, &connOk);
    if (!out) {
        finishTabConn(cl, tab, &c, borrowed, connOk);
        return failCode(fc);
    }
    if (jTruthy(jGet(out, "ok"))) {
        jSet(out, "action", jStr("click"));
        jSet(out, "clicked", jStr(jText(jGet(loc, "label"))));
        jSet(out, "tag", jStr(jText(jGet(loc, "tag"))));
        if (wantSnap && snapJs && snapJs->n > 0) {
            nap(0.03);
            J *snap = evalRuntimeJsonOnConn(&c, snapJs);
            if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
            else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
        }
    }
    attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, connOk);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        Buf lead = {0}; bufStr(&lead, "clicked:"); bufStr(&lead, jText(jGet(out, "clicked")));
        int rc = showCompactActionSnap(out, lead.p);
        free(lead.p);
        return rc;
    }
    return showOk(out);
}

static int cmdPressCdp(const Client *cl, const char *target, const char *keyArg, const char *selArg,
                       bool meta, bool ctrl, bool alt, bool shift, bool allowSubmit, long long count, long long holdMs,
                       const Buf *snapJs, bool wantSnap, bool compact, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    Buf prepJs = {0};
    bufStr(&prepJs, "window.__sctl.preparePressForCdp("); addStr(&prepJs, keyArg);
    bufStr(&prepJs, ", "); addStr(&prepJs, selArg ? selArg : "");
    bufFmt(&prepJs, ", {\"meta\": %s, \"ctrl\": %s, \"alt\": %s, \"shift\": %s}, %s)",
           boolText(meta), boolText(ctrl), boolText(alt), boolText(shift), boolText(allowSubmit));
    J *prep = evalRuntimeJsonOnConn(&c, &prepJs);
    free(prepJs.p);
    if (!prep || prep->type != J_OBJ) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    if (!jTruthy(jGet(prep, "ok"))) {
        attachDismissedDialogs(&c, prep);
        finishTabConn(cl, tab, &c, borrowed, true);
        printJson(prep);
        return 3;
    }
    // Keep contenteditable Ctrl/Meta+A/B on the runtime editShortcut path when not holding.
    if (jTruthy(jGet(prep, "editorKey")) && holdMs == 0) {
        Buf rtJs = {0};
        bufStr(&rtJs, "window.__sctl.press("); addStr(&rtJs, keyArg);
        bufStr(&rtJs, ", "); addStr(&rtJs, selArg ? selArg : "");
        bufFmt(&rtJs, ", {\"meta\": %s, \"ctrl\": %s, \"alt\": %s, \"shift\": %s}, %s, %lld)",
               boolText(meta), boolText(ctrl), boolText(alt), boolText(shift), boolText(allowSubmit), count);
        J *out = evalRuntimeJsonOnConn(&c, &rtJs);
        free(rtJs.p);
        if (out && jTruthy(jGet(out, "ok")) && wantSnap && snapJs && snapJs->n > 0) {
            J *snap = evalRuntimeJsonOnConn(&c, snapJs);
            if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
            else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
        }
        if (out) attachDismissedDialogs(&c, out);
        finishTabConn(cl, tab, &c, borrowed, out != NULL);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        return showOk(out);
    }
    ensureTabVisibleForInput(&c);
    const char *baseKey = jText(jGet(prep, "key"));
    J *modsObj = jGet(prep, "mods");
    bool mCtrl = jTruthy(jGet(modsObj, "ctrl"));
    bool mAlt = jTruthy(jGet(modsObj, "alt"));
    bool mShift = jTruthy(jGet(modsObj, "shift"));
    bool mMeta = jTruthy(jGet(modsObj, "meta"));
    struct ModInfo { bool active; const char *key; const char *code; int vk; int bit; };
    struct ModInfo modList[4] = {
        {mCtrl, "Control", "ControlLeft", 17, 2},
        {mAlt, "Alt", "AltLeft", 18, 1},
        {mShift, "Shift", "ShiftLeft", 16, 8},
        {mMeta, "Meta", "MetaLeft", 91, 4},
    };
    char kStr[64], cStr[64], tStr[8];
    int vk = 0;
    mapCdpKey(baseKey, mShift, mCtrl || mAlt || mMeta, kStr, sizeof(kStr), cStr, sizeof(cStr), &vk, tStr, sizeof(tStr));
    bool ok = true;
    for (long long rep = 0; ok && rep < count; rep++) {
        int mask = 0;
        int pressedMods[4];
        int nPressed = 0;
        for (int mi = 0; ok && mi < 4; mi++) {
            if (!modList[mi].active) continue;
            mask |= modList[mi].bit;
            ok = dispatchCdpKey(&c, "rawKeyDown", modList[mi].key, modList[mi].code, modList[mi].vk, mask, NULL);
            if (ok) {
                pressedMods[nPressed++] = mi;
                nap(0.015);
            }
        }
        bool mainPressed = false;
        if (ok) {
            const char *downType = tStr[0] ? "keyDown" : "rawKeyDown";
            ok = dispatchCdpKey(&c, downType, kStr, cStr, vk, mask, tStr[0] ? tStr : NULL);
            mainPressed = ok;
        }
        bool holdOk = true;
        if (ok) {
            if (holdMs > 0) {
                double releaseReserve = (c.deadline > 0) ? (c.deadline - 0.25) : 0;
                holdOk = sleepBounded(releaseReserve, holdMs);
            } else {
                nap(0.015);
            }
        }
        double savedDl = c.deadline;
        if ((!ok || !holdOk) && savedDl > 0) c.deadline = now() + 0.5;
        if (mainPressed) {
            bool upOk = dispatchCdpKey(&c, "keyUp", kStr, cStr, vk, mask, NULL);
            if (!upOk) ok = false;
        }
        for (int pi = nPressed - 1; pi >= 0; pi--) {
            int mi = pressedMods[pi];
            mask &= ~modList[mi].bit;
            if (!dispatchCdpKey(&c, "keyUp", modList[mi].key, modList[mi].code, modList[mi].vk, mask, NULL)) ok = false;
        }
        c.deadline = savedDl;
        if (!holdOk) {
            setErr("press hold timed out after deadline");
            ok = false;
        }
    }
    if (!ok) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    J *out = jNew(J_OBJ);
    jSet(out, "ok", jBool(true));
    jSet(out, "key", jStr(kStr));
    jSet(out, "code", jStr(cStr));
    jSet(out, "tag", jStr(jText(jGet(prep, "tag"))));
    jSet(out, "id", jStr(jText(jGet(prep, "id"))));
    jSet(out, "cdp", jBool(true));
    if (count > 1) jSet(out, "count", jInt(count));
    if (holdMs > 0) jSet(out, "holdMs", jInt(holdMs));
    if (wantSnap && snapJs && snapJs->n > 0) {
        nap(0.03);
        J *snap = evalRuntimeJsonOnConn(&c, snapJs);
        if (snap && snap->type == J_OBJ) jSet(out, "snapshot", snap);
        else jSet(out, "snapshotError", jStr(gErr ? gErr : "snapshot failed"));
    }
    attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, true);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        return showCompactActionSnap(out, NULL);
    }
    return showOk(out);
}

static int cmdReload(const Client *cl, const char *target, bool wait, bool fast, const Buf *postJs, bool wantRead,
                     bool wantSnap, bool compact, SettleMode settleMode, const char *waitUntil, double timeout) {
    double dl = now() + timeout;
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    double t0 = now();
    J *rel = cdpCall(&c, "Page.reload", "{}", 2);
    if (!rel) {
        finishTabConn(cl, tab, &c, borrowed, false);
        return fail();
    }
    bool doWait = wait || wantSnap || wantRead || fast || waitUntil != NULL;
    if (doWait) {
        nap(0.08);
        while (now() < dl) {
            J *rs = evalJs(&c, "document.readyState", 19);
            if (rs && rs->type == J_STR && (!strcmp(rs->s, "complete") || (fast && !strcmp(rs->s, "interactive")))) break;
            nap(0.04);
        }
        if (waitUntil && *waitUntil) {
            Buf wjs = {0};
            bufStr(&wjs, "window.__sctl.checkWaitState({\"text\":"); addStr(&wjs, waitUntil); bufStr(&wjs, ",\"state\":\"visible\"})");
            while (now() < dl) {
                J *wr = evalRuntimeOnConn(&c, &wjs);
                if (wr && jTruthy(wr)) break;
                nap(0.05);
            }
            free(wjs.p);
        }
        (void)settleMode;
    }
    J *urlJ = evalJs(&c, "location.href", 13);
    J *titleJ = evalJs(&c, "document.title", 14);
    J *out = jNew(J_OBJ);
    jSet(out, "ok", jBool(true));
    jSet(out, "action", jStr("reload"));
    jSet(out, "url", jStr(urlJ && urlJ->type == J_STR ? urlJ->s : ""));
    jSet(out, "title", jStr(titleJ && titleJ->type == J_STR ? titleJ->s : ""));
    jSet(out, "waitedMs", jInt(doWait ? msSince(t0) : 0));
    if ((wantSnap || wantRead) && postJs && postJs->n > 0) {
        J *post = evalRuntimeJsonOnConn(&c, postJs);
        if (post && post->type == J_OBJ) jSet(out, wantRead ? "read" : "snapshot", post);
        else jSet(out, wantRead ? "readError" : "snapshotError", jStr(gErr ? gErr : "post-reload read failed"));
    }
    attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, true);
    if (wantSnap) enforceRequestedSnapshot(out);
    if (wantRead) enforceRequestedRead(out);
    if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
    if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
        return showCompactActionSnap(out, NULL);
    }
    if (wantRead && compact && jGet(out, "read") && jGet(out, "read")->type == J_OBJ) {
        return showCompactActionRead(out);
    }
    return showOk(out);
}

static int cmdDismiss(const Client *cl, const char *target, bool allowSubmit, double dl) {
    Conn c; bool borrowed = false;
    J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
    if (!tab) return fail();
    c.deadline = dl;
    clearDismissedDialogs(&c);
    ensurePageEnabledPipelined(&c);
    Buf call = {0};
    bufFmt(&call, "window.__sctl.dismiss({\"allowSubmit\": %s})", boolText(allowSubmit));
    J *out = evalRuntimeJsonOnConn(&c, &call);
    free(call.p);
    // C9/C21/G24: Poll the specific dismissed element via dismissStatus() so stacked async modals report dismissed:true.
    if (out && out->type == J_OBJ && jTruthy(jGet(out, "ok")) && !jTruthy(jGet(out, "dismissed")) && jGet(out, "method") != NULL) {
        double pollDl = now() + 0.25;
        if (dl > 0 && pollDl > dl) pollDl = dl;
        Buf stCall = {0};
        bufStr(&stCall, "window.__sctl.dismissStatus()");
        while (now() < pollDl) {
            nap(0.02);
            J *st = evalRuntimeJsonOnConn(&c, &stCall);
            if (!st || st->type != J_OBJ) break;
            J *remNode = jGet(st, "remainingObstacles");
            if (remNode && remNode->type == J_NUM && remNode->s) {
                jSet(out, "remainingObstacles", jInt(strtoll(remNode->s, NULL, 10)));
            }
            if (jTruthy(jGet(st, "dismissed"))) {
                jSet(out, "dismissed", jBool(true));
                break;
            }
        }
        free(stCall.p);
    }
    attachDismissedDialogs(&c, out);
    finishTabConn(cl, tab, &c, borrowed, out != NULL);
    return showOk(out);
}

static int run(int port, const char *cmd, int argc, char **argv) {
    for (int k = 0; k < argc; k++) {
        if (!strcmp(argv[k], "--")) break;
        if (!strcmp(argv[k], "-h") || !strcmp(argv[k], "--help")) {
            printSubcmdHelp(cmd);
            return 0;
        }
    }
    Client client = {port, CDP_TIMEOUT_SEC}, *cl = &client;
    static const char *const commonValued[] = {
        "--max", "--max-text", "--max-refs", "--timeout", "--profile", "--click", "--settle", "--wait-until",
        "--selector", "--steps", "--scope", "--find", "--grep", "--context", "--query", "--press", "--set",
        "--rows", "--limit", "--done-when", "--checkpoint", "--hold-ms", "--count", "--ms", NULL
    };
    const char *values[24] = {NULL};
    Args a;
    if (!parseArgs(argc, argv, commonValued, values, &a)) return usageFail();
    if (!validateCmdFlags(cmd, &a, commonValued, values)) return usageFail();
    const char *maxStr = values[1] ? values[1] : values[0];
    const char *refsStr = values[2];
    const char *timeoutStr = values[3];
    const char *profileStr = values[4];
    const char *clickStr = values[5];
    const char *settleStr = values[6];
    const char *waitUntilStr = values[7];
    const char *selectorStr = values[8] ? values[8] : values[10];
    const char *stepsStr = values[9];
    const char *findStr = values[11] ? values[11] : values[12];
    const char *contextStr = values[13];
    const char *queryStr = values[14];
    const char *pressStr = values[15];
    const char *setStr = values[16];
    const char *rowsStr = values[17];
    const char *limitStr = values[18];
    const char *doneWhenStr = values[19];
    const char *checkpointStr = values[20];
    const char *holdMsStr = values[21];
    const char *countStr = values[22];
    const char *msStr = values[23];
    SettleMode settleMode = SETTLE_ADAPTIVE;
    if (settleStr && !parseSettleMode(settleStr, &settleMode)) return fail();
    if (waitUntilStr && !*waitUntilStr) { setErr("--wait-until requires non-empty text"); return fail(); }
    double cmdTimeout = cl->timeout;
    if (timeoutStr && strcmp(cmd, "wait") && strcmp(cmd, "parallel")) {
        char *end = NULL;
        cmdTimeout = strtod(timeoutStr, &end);
        if (end == timeoutStr || *end || !(cmdTimeout > 0)) { setErr("--timeout needs positive seconds, got \"%s\"", timeoutStr); return fail(); }
    }
    const char *target = a.npos ? a.pos[0] : "active";
    bool compact = flag(&a, "--compact");
    bool diff = flag(&a, "--diff");
    bool interactive = flag(&a, "--interactive") || flag(&a, "--interactive-only");
    bool wantSnap = flag(&a, "--snapshot");
    bool fast = flag(&a, "--fast");
    Buf js = {0};

    if (!strcmp(cmd, "launch")) return show(launchChrome(port, flag(&a, "--headless"), profileStr, a.npos ? a.pos[0] : "about:blank"));
    if (!strcmp(cmd, "stop")) { if (gPipeMode) poolClearAll(); return show(stopChrome(port)); }
    if (!strcmp(cmd, "status")) return show(status(cl));
    if (!strcmp(cmd, "tabs") || !strcmp(cmd, "list")) return cmdTabs(cl, &a);
    if (!strcmp(cmd, "read") || !strcmp(cmd, "text")) {
        long long max = 12000;
        long long ctxLines = (contextStr || !rowsStr) ? 2 : 0;
        long long rowLimit = 0;
        if (!intArg("--max", maxStr, &max) || !intArg("--context", contextStr, &ctxLines) || !intArg("--limit", limitStr, &rowLimit)) return fail();
        if (max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (ctxLines < 0 || ctxLines > 20) { setErr("--context must be between 0 and 20, got %lld", ctxLines); return usageFail(); }
        if (limitStr && (rowLimit < 1 || rowLimit > 200)) { setErr("--limit must be between 1 and 200, got %lld", rowLimit); return usageFail(); }
        if (limitStr && !rowsStr) { setErr("--limit requires --rows"); return usageFail(); }
        bool useMain = flag(&a, "--main");
        bool wantMeta = flag(&a, "--meta");
        Conn c; bool borrowed = false;
        J *tab = openTabEx(cl, target, &c, &borrowed, !compact);
        J *out = tab ? withTab(readTabEx(&c, max, flag(&a, "--links"), flag(&a, "--forms"), flag(&a, "--buttons"),
                                         selectorStr, rowsStr, rowLimit, useMain, findStr, ctxLines, compact, wantMeta), tab) : NULL;
        releaseTabConn(tab, &c, borrowed, out != NULL);
        if (out) {
            J *okN = jGet(out, "ok");
            if (okN && okN->type == J_FALSE) return showOk(out);
        }
        if (out && compact) {
            J *cs = jGet(out, "compact");
            if (cs && cs->type == J_STR && (rowsStr || (!flag(&a, "--links") && !flag(&a, "--forms") && !flag(&a, "--buttons")))) {
                outWrite(cs->s, cs->n);
                outChar('\n');
                return 0;
            }
            outStr("# "); outStr(jText(jGet(out, "title"))); outStr(" | "); outStr(jText(jGet(out, "url")));
            if (jTruthy(jGet(out, "truncated"))) outStr(" [truncated]");
            outChar('\n');
            J *md = jGet(out, "metaDescription");
            if (md && md->type == J_STR && md->n > 0) {
                outStr("meta: "); outWrite(md->s, md->n); outChar('\n');
            }
            outStr(jText(jGet(out, "text")));
            J *links = jGet(out, "links");
            if (links && links->type == J_ARR && links->first) {
                outStr("\n## links");
                for (J *l = links->first; l; l = l->next) {
                    outStr("\n- "); outStr(jText(jGet(l, "text"))); outStr(" | "); outStr(jText(jGet(l, "href")));
                }
            }
            J *forms = jGet(out, "forms");
            if (forms && forms->type == J_ARR && forms->first) {
                outStr("\n## forms");
                for (J *f = forms->first; f; f = f->next) {
                    const char *fid = jText(jGet(f, "id"));
                    const char *fname = jText(jGet(f, "name"));
                    const char *ftype = jText(jGet(f, "type"));
                    bool isCheck = !strcmp(ftype, "checkbox") || !strcmp(ftype, "radio");
                    outStr("\n- "); outStr(jText(jGet(f, "tag"))); outChar('('); outStr(ftype); outStr(") ");
                    if (*fid) { outChar('#'); outStr(fid); }
                    else if (*fname) { outChar('['); outStr(fname); outChar(']'); }
                    outChar(' '); outStr(jText(jGet(f, "label"))); outChar(' ');
                    if (isCheck) outStr(jTruthy(jGet(f, "checked")) ? "[checked]" : "[unchecked]");
                    else { outStr("val="); outStr(jText(jGet(f, "value"))); }
                    if (jTruthy(jGet(f, "required"))) outStr(" req");
                }
            }
            J *btns = jGet(out, "buttons");
            if (btns && btns->type == J_ARR && btns->first) {
                outStr("\n## buttons");
                for (J *b = btns->first; b; b = b->next) {
                    outStr("\n- "); outStr(jText(jGet(b, "tag"))); outStr(" #"); outStr(jText(jGet(b, "id")));
                    outChar(' '); outStr(jText(jGet(b, "text")));
                    if (jTruthy(jGet(b, "disabled"))) outStr(" [dis]");
                }
            }
            outChar('\n');
            return 0;
        }
        return show(out);
    }
    if (!strcmp(cmd, "read-all")) {
        long long max = 4000;
        if (!intArg("--max", maxStr, &max)) return fail();
        if (max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        J *res = runMultiTab(cl, a.npos ? a.pos[0] : "", false, max, 0, false, false);
        if (res && compact) {
            J *tabs = jGet(res, "tabs");
            for (J *t = tabs ? tabs->first : NULL; t; t = t->next) {
                outStr("=== "); outStr(jGet(t, "window")->s); outChar(':'); outStr(jGet(t, "tab")->s);
                if (jTruthy(jGet(t, "active"))) outStr(" *");
                J *err = jGet(t, "error");
                if (err) { outStr(" | "); outStr(jText(jGet(t, "url"))); outStr(" ===\nERROR: "); outStr(jText(err)); outStr("\n\n"); }
                else { outChar(' '); outStr(jText(jGet(t, "title"))); outStr(" | "); outStr(jText(jGet(t, "url"))); outStr(" ===\n"); outStr(jText(jGet(t, "text"))); outStr("\n\n"); }
            }
            return 0;
        }
        return show(res);
    }
    if (!strcmp(cmd, "snapshot-all")) {
        long long max = 2000, refs = 80;
        if (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs)) return fail();
        if (max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        J *res = runMultiTab(cl, a.npos ? a.pos[0] : "", true, max, refs, interactive, compact);
        if (res && compact) {
            J *tabs = jGet(res, "tabs");
            for (J *t = tabs ? tabs->first : NULL; t; t = t->next) {
                outStr("=== "); outStr(jGet(t, "window")->s); outChar(':'); outStr(jGet(t, "tab")->s);
                if (jTruthy(jGet(t, "active"))) outStr(" *");
                outStr(" ===\n");
                J *cs = jGet(t, "compact");
                if (cs && cs->type == J_STR) { outWrite(cs->s, cs->n); outStr("\n\n"); }
                else { outStr("ERROR: "); outStr(jText(jGet(t, "error"))); outStr("\n\n"); }
            }
            return 0;
        }
        return show(res);
    }
    if (!strcmp(cmd, "snapshot")) {
        long long max = 0, refs = 0;
        if (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs)) return fail();
        if (maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        buildSnapshotExprEx(&js, interactive, diff, compact, maxStr, max, refsStr, refs, selectorStr, flag(&a, "--main"), queryStr);
        J *tab = NULL, *out = runtimeCallEx(cl, target, &js, compact ? NULL : &tab, false);
        free(js.p);
        if (out) {
            J *okN = jGet(out, "ok");
            if (okN && okN->type == J_FALSE) return showOk(out);
        }
        if (out && compact) return showCompactSnap(out, NULL);
        return show(withTab(out, tab));
    }
    if (!strcmp(cmd, "click")) {
        if (a.npos < 2 && !selectorStr) return usageErr("click <target> <@eN|text|css> (or --selector CSS)");
        long long max = 0, refs = 0, clickCount = 1, holdMs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        if (countStr && !intArg("--count", countStr, &clickCount)) return usageFail();
        if (clickCount < 1 || clickCount > 200) { setErr("--count must be 1..200, got %lld", clickCount); return usageFail(); }
        if (holdMsStr && !intArg("--hold-ms", holdMsStr, &holdMs)) return usageFail();
        if (holdMs < 0 || holdMs > 15000) { setErr("--hold-ms must be 0..15000, got %lld", holdMs); return usageFail(); }
        if (clickCount > 1 && flag(&a, "--allow-submit")) { setErr("--count > 1 cannot be combined with --allow-submit"); return usageFail(); }
        if (holdMs > 0 && (clickCount > 1 || flag(&a, "--double"))) { setErr("--hold-ms cannot be combined with --double or --count > 1"); return usageFail(); }
        const char *qArg = a.npos >= 2 ? a.pos[1] : selectorStr;
        bool useCssClick = (a.npos >= 2 ? flag(&a, "--css") : true) && strncmp(qArg, "@e", 2);
        const char *scopeOpt = (a.npos >= 2 && selectorStr) ? selectorStr : "";
        if (holdMs > 0) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            double effTimeout = cmdTimeout;
            if (!timeoutStr && (double)holdMs / 1000.0 + 5.0 > effTimeout) effTimeout = (double)holdMs / 1000.0 + 5.0;
            int rc = cmdClickHold(cl, target, qArg, useCssClick, flag(&a, "--text"), flag(&a, "--strict"),
                                  holdMs, flag(&a, "--allow-submit"), wantSnap ? &snapJs : NULL, wantSnap, compact, effTimeout);
            free(snapJs.p);
            return rc;
        }
        Buf clickJs = {0};
        bufStr(&clickJs, "window.__sctl.click("); addStr(&clickJs, qArg);
        bufFmt(&clickJs, ", %s, %s, '', false, {\"literalText\": %s, \"strict\": %s, \"heal\": %s, \"doubleClick\": %s, \"count\": %lld, \"scopeSelector\": ",
               boolText(useCssClick),
               boolText(flag(&a, "--allow-submit")), boolText(flag(&a, "--text")), boolText(flag(&a, "--strict")),
               boolText(flag(&a, "--heal")), boolText(flag(&a, "--double")), clickCount);
        addStr(&clickJs, scopeOpt);
        bufStr(&clickJs, "})");
        if (!wantSnap && !waitUntilStr) {
            J *out = runtimeCallDl(cl, target, &clickJs, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
            free(clickJs.p);
            if (!out) return fail();
            if (compact && jTruthy(jGet(out, "ok"))) {
                Buf lead = {0}; bufStr(&lead, "clicked:"); bufStr(&lead, jText(jGet(out, "clicked")));
                int rc = showCompactActionLine(out, lead.p);
                free(lead.p);
                return rc;
            }
            return showOk(out);
        }
        Buf snapJs = {0};
        if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
        J *out = runtimeActionAndSnapshotEx(cl, target, &clickJs, wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, cmdTimeout, NULL);
        free(clickJs.p); free(snapJs.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            Buf lead = {0}; bufStr(&lead, "clicked:"); bufStr(&lead, jText(jGet(out, "clicked")));
            int rc = showCompactActionSnap(out, lead.p);
            free(lead.p);
            return rc;
        }
        if (compact) {
            Buf lead = {0}; bufStr(&lead, "clicked:"); bufStr(&lead, jText(jGet(out, "clicked")));
            int rc = showCompactActionLine(out, lead.p);
            free(lead.p);
            return rc;
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "hover")) {
        if (a.npos < 2 && !selectorStr) return usageErr("hover <target> <@eN|text|css> (or --selector CSS)");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        const char *qArg = a.npos >= 2 ? a.pos[1] : selectorStr;
        bool useCssHover = (a.npos >= 2 ? flag(&a, "--css") : true) && strncmp(qArg, "@e", 2);
        Buf snapJs = {0};
        if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
        int rc = cmdHover(cl, target, qArg, useCssHover, flag(&a, "--text"), flag(&a, "--strict"),
                          wantSnap ? &snapJs : NULL, wantSnap, compact, settleMode, cmdTimeout);
        free(snapJs.p);
        return rc;
    }
    if (!strcmp(cmd, "drag")) {
        if (a.npos < 3) return usageErr("drag <target> <from> <to> [--css] [--steps 10] [--allow-submit]");
        long long max = 0, refs = 0, steps = 10;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        if (stepsStr && !intArg("--steps", stepsStr, &steps)) return usageFail();
        if (steps < 1 || steps > 60) { setErr("--steps must be 1..60, got %lld", steps); return usageFail(); }
        Buf snapJs = {0};
        if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
        int rc = cmdDrag(cl, target, a.pos[1], a.pos[2], flag(&a, "--css"), (int)steps, flag(&a, "--allow-submit"),
                         wantSnap ? &snapJs : NULL, wantSnap, compact, cmdTimeout);
        free(snapJs.p);
        return rc;
    }
    if (!strcmp(cmd, "select")) {
        if (selectorStr && a.npos >= 3) { setErr("Cannot combine positional query with --selector on select"); return usageFail(); }
        const char *qArg = (selectorStr && a.npos == 2) ? selectorStr : (a.npos >= 3 ? a.pos[1] : NULL);
        const char *optArg = (selectorStr && a.npos == 2) ? a.pos[1] : (a.npos >= 3 ? a.pos[2] : NULL);
        if (!qArg || !optArg) return usageErr("select <target> <@eN|query|css> <option>");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        bool useCssSel = (flag(&a, "--css") || (selectorStr && a.npos == 2)) && strncmp(qArg, "@e", 2);
        Buf selJs = {0};
        bufStr(&selJs, "window.__sctl.select("); addStr(&selJs, qArg);
        bufFmt(&selJs, ", %s, ", boolText(useCssSel));
        addStr(&selJs, optArg);
        bufFmt(&selJs, ", %s)", boolText(flag(&a, "--allow-submit")));
        J *out = NULL;
        if (wantSnap || waitUntilStr) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            out = runtimeActionAndSnapshotEx(cl, target, &selJs, wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, cmdTimeout, NULL);
            free(snapJs.p);
        } else {
            out = runtimeCallDl(cl, target, &selJs, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
        }
        free(selJs.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        if (compact) {
            Buf lead = {0}; bufStr(&lead, "selected:"); bufStr(&lead, jText(jGet(out, "value")));
            int rc = showCompactActionLine(out, lead.p);
            free(lead.p);
            return rc;
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "check") || !strcmp(cmd, "uncheck")) {
        const char *qArg = a.npos >= 2 ? a.pos[1] : selectorStr;
        if (!qArg) return usageErr("check|uncheck <target> <@eN|query|css>");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        bool useCssChk = (a.npos >= 2 ? flag(&a, "--css") : true) && strncmp(qArg, "@e", 2);
        const char *scopeOpt = (a.npos >= 2 && selectorStr) ? selectorStr : "";
        Buf chkJs = {0};
        bufStr(&chkJs, "window.__sctl.setChecked("); addStr(&chkJs, qArg);
        bufFmt(&chkJs, ", %s, %s, %s, ",
               boolText(useCssChk),
               boolText(!strcmp(cmd, "check")),
               boolText(flag(&a, "--allow-submit")));
        addStr(&chkJs, scopeOpt);
        bufStr(&chkJs, ")");
        J *out = NULL;
        if (wantSnap || waitUntilStr) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            out = runtimeActionAndSnapshotEx(cl, target, &chkJs, wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, cmdTimeout, NULL);
            free(snapJs.p);
        } else {
            out = runtimeCallDl(cl, target, &chkJs, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
        }
        free(chkJs.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        if (compact) {
            Buf lead = {0}; bufStr(&lead, !strcmp(cmd, "check") ? "checked:" : "unchecked:"); bufStr(&lead, jText(jGet(out, "label")));
            int rc = showCompactActionLine(out, lead.p);
            free(lead.p);
            return rc;
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "batch")) {
        if (a.npos < 2) return usageErr("batch <target> <json|->");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        Buf batchRaw = {0};
        if (strcmp(a.pos[1], "-")) bufStr(&batchRaw, a.pos[1]);
        else if (gPipeMode) bufAdd(&batchRaw, gPipeStdin ? gPipeStdin : "", gPipeStdinLen);
        else if (!readFd(STDIN_FILENO, &batchRaw)) return fail();
        J *parsedBatch = jParse(batchRaw.p, batchRaw.n);
        free(batchRaw.p);
        if (!parsedBatch) return fail();
        if (parsedBatch->type != J_ARR) {
            setErr("batch payload must be a JSON array");
            return usageFail();
        }
        if (!validateBatchSteps(parsedBatch, "batch", true, true)) return usageFail();
        J *doneWhenSpec = NULL;
        if (doneWhenStr && !parseDoneWhenSpec(doneWhenStr, &doneWhenSpec)) return usageFail();
        if (checkpointStr && !validateCheckpointId(checkpointStr)) return usageFail();
        int cpLockFd = -1;
        if (checkpointStr) {
            cpLockFd = lockChromeCheckpoint(checkpointStr);
            if (cpLockFd == -2) {
                J *lk = jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "checkpointId", jStr(checkpointStr)),
                             "error", jStr("CHECKPOINT_LOCKED"));
                printJson(lk);
                return 3;
            }
            if (cpLockFd < 0) return fail();
        }
        J *out = NULL;
        char resolvedTabId[256] = "";
        if (checkpointStr != NULL || doneWhenSpec != NULL || batchHasAsyncStep(parsedBatch) || (settleMode == SETTLE_ADAPTIVE && batchHasMidReadAfterMut(parsedBatch))) {
            double effBatchTimeout = timeoutStr ? cmdTimeout : computeBatchTimeout(parsedBatch, doneWhenSpec, cmdTimeout);
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            if (checkpointStr) {
                // C8/G7: Connect to the target tab BEFORE writing 'running' so missing Chrome/tab never leaves a stale running lock.
                double dl = now() + effBatchTimeout;
                Conn c; bool borrowed = false;
                J *tab = openTabDl(cl, target, &c, &borrowed, false, dl);
                if (!tab) {
                    free(snapJs.p);
                    unlockChromeCheckpoint(cpLockFd);
                    return fail();
                }
                const char *tid = jText(jGet(tab, "id"));
                if (tid && *tid) snprintf(resolvedTabId, sizeof(resolvedTabId), "%s", tid);
                if (!saveChromeCheckpoint(checkpointStr, target, resolvedTabId, parsedBatch, 0, NULL, NULL, doneWhenSpec, waitUntilStr, true)) {
                    releaseTabConn(tab, &c, borrowed, true);
                    free(snapJs.p);
                    unlockChromeCheckpoint(cpLockFd);
                    return fail();
                }
                bool connOk = true, waitDesync = false;
                out = execBatchOnConn(&c, tab, cl->timeout, parsedBatch, flag(&a, "--allow-submit"),
                                      wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, doneWhenSpec, 0, dl, effBatchTimeout, timeoutStr != NULL,
                                      &connOk, &waitDesync);
                releaseTabConn(tab, &c, borrowed, connOk && !waitDesync && out != NULL);
            } else {
                out = execAsyncBatch(cl, target, parsedBatch, flag(&a, "--allow-submit"),
                                     wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, doneWhenSpec, 0, effBatchTimeout, timeoutStr != NULL,
                                     resolvedTabId, sizeof(resolvedTabId));
            }
            free(snapJs.p);
        } else {
            bufStr(&js, "window.__sctl.runDomBatchAsync(");
            jDump(&js, parsedBatch, -1);
            bufFmt(&js, ", %s)", boolText(flag(&a, "--allow-submit")));
            if (wantSnap || waitUntilStr) {
                Buf snapJs = {0};
                if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
                SettleMode effSettle = chromeBatchHasMutating(parsedBatch) ? settleMode : SETTLE_IMMEDIATE;
                out = runtimeActionAndSnapshotEx(cl, target, &js, wantSnap ? &snapJs : NULL, effSettle, waitUntilStr, cmdTimeout, NULL);
                free(snapJs.p);
            } else {
                out = runtimeCallDl(cl, target, &js, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
            }
            free(js.p);
        }
        if (!out) {
            if (checkpointStr) {
                J *errObj = jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(gErr ? gErr : "batch failed")),
                                 "indeterminate", jBool(chromeBatchHasMutating(parsedBatch)));
                (void)saveChromeCheckpoint(checkpointStr, target, resolvedTabId, parsedBatch, 0, NULL, errObj, doneWhenSpec, waitUntilStr, false);
                unlockChromeCheckpoint(cpLockFd);
            }
            return fail();
        }
        if (wantSnap) enforceRequestedSnapshot(out);
        if (checkpointStr) {
            int okSteps = computeCompletedSteps(out, 0);
            J *rec = jGet(out, "receipt");
            bool saved = saveChromeCheckpoint(checkpointStr, target, resolvedTabId, parsedBatch, okSteps, rec, out, doneWhenSpec, waitUntilStr, false);
            unlockChromeCheckpoint(cpLockFd);
            if (!saved) {
                jSet(out, "ok", jBool(false));
                jSet(out, "checkpointError", jStr(gErr ? gErr : "failed to save checkpoint"));
                jSet(out, "completedSteps", jInt(okSteps));
                printJson(out);
                return 2;
            }
            jSet(out, "checkpointId", jStr(checkpointStr));
        }
        return formatChromeBatchOutput(out, parsedBatch, compact, wantSnap, false, checkpointStr, 0, 0);
    }
    if (!strcmp(cmd, "inspect-resume")) {
        if (a.npos < 1) return usageErr("inspect-resume <checkpoint-id> [--compact]");
        int fc = 2;
        J *doc = loadCheckpointFile(a.pos[0], &fc);
        if (!doc) return failCode(fc);
        const char *status = jText(jGet(doc, "status"));
        const char *nextAct = jText(jGet(doc, "nextAction"));
        char safeTarget[1024];
        sanitizeCheckpointTarget(jText(jGet(doc, "target")), safeTarget, sizeof(safeTarget));
        const char *cpTarget = safeTarget;
        const char *cpTabId = jText(jGet(doc, "tabId"));
        char safeUrl[1024];
        sanitizeCheckpointUrl(jText(jGet(doc, "url")), safeUrl, sizeof(safeUrl));
        char safeErrBuf[1024];
        sanitizeCheckpointError(jText(jGet(doc, "error")), safeErrBuf, sizeof(safeErrBuf));
        const char *cpErr = safeErrBuf;
        long long totalSteps = jIntOr(doc, "totalSteps", 0);
        long long doneSteps = jIntOr(doc, "completedSteps", 0);
        // G4: Secret-safe view: never expose raw remainingSteps values, raw doneWhen values, raw waitUntil text, or URL query params.
        J *remOps = jNew(J_ARR);
        J *remSteps = jGet(doc, "remainingSteps");
        long long rIdx = doneSteps;
        if (remSteps && remSteps->type == J_ARR) {
            for (J *rs = remSteps->first; rs; rs = rs->next, rIdx++) {
                J *ro = jSet(jSet(jNew(J_OBJ), "step", jInt(rIdx)), "op", jStr(jText(jGet(rs, "op"))));
                jPush(remOps, ro);
            }
        }
        J *dwKeys = NULL;
        J *savedDw = jGet(doc, "doneWhen");
        if (savedDw && savedDw->type == J_OBJ) {
            dwKeys = jNew(J_ARR);
            for (J *dk = savedDw->first; dk; dk = dk->next) {
                if (dk->key) jPush(dwKeys, jStr(dk->key));
            }
        }
        bool hasWu = (jGet(doc, "waitUntil") && jGet(doc, "waitUntil")->type == J_STR && jGet(doc, "waitUntil")->n > 0);
        if (compact) {
            Buf b = {0};
            bufFmt(&b, "checkpoint %s status=%s completed=%lld/%lld next=%s target=%s",
                   a.pos[0], status, doneSteps, totalSteps, nextAct, cpTarget);
            if (safeUrl[0]) { bufStr(&b, " | "); bufStr(&b, safeUrl); }
            if (cpErr && *cpErr) { bufStr(&b, " error="); bufStr(&b, cpErr); }
            bufStr(&b, "\n");
            outWrite(b.p, b.n);
            free(b.p);
            return 0;
        }
        J *view = jNew(J_OBJ);
        jSet(view, "ok", jBool(true));
        jSet(view, "checkpointId", jStr(a.pos[0]));
        jSet(view, "status", jStr(status));
        jSet(view, "target", jStr(cpTarget));
        if (cpTabId && *cpTabId) jSet(view, "tabId", jStr(cpTabId));
        if (safeUrl[0]) jSet(view, "url", jStr(safeUrl));
        jSet(view, "totalSteps", jInt(totalSteps));
        jSet(view, "completedSteps", jInt(doneSteps));
        if (jGet(doc, "failedStep")) jSet(view, "failedStep", jCopy(jGet(doc, "failedStep")));
        if (cpErr && *cpErr) jSet(view, "error", jStr(cpErr));
        jSet(view, "nextAction", jStr(nextAct));
        if (dwKeys) jSet(view, "doneWhenKeys", dwKeys);
        if (hasWu) jSet(view, "hasWaitUntil", jBool(true));
        if (jGet(doc, "doneWhenResult")) jSet(view, "doneWhenResult", jCopy(jGet(doc, "doneWhenResult")));
        if (jGet(doc, "completedReceipt")) jSet(view, "completedReceipt", jCopy(jGet(doc, "completedReceipt")));
        jSet(view, "remainingStepOps", remOps);
        return show(view);
    }
    if (!strcmp(cmd, "resume")) {
        if (a.npos < 1) return usageErr("resume <checkpoint-id> [--allow-submit] [--done-when JSON] [--compact] [--snapshot [--interactive] [--compact] [--diff]] [--timeout SEC]");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        J *overrideDw = NULL;
        if (doneWhenStr && !parseDoneWhenSpec(doneWhenStr, &overrideDw)) return usageFail();
        const char *cpId = a.pos[0];
        if (!validateCheckpointId(cpId)) return usageFail();
        // G20: Lock checkpoint across load and running transition so two concurrent resumes cannot replay the same steps.
        int cpLockFd = lockChromeCheckpoint(cpId);
        if (cpLockFd == -2) {
            J *lk = jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "checkpointId", jStr(cpId)),
                         "error", jStr("CHECKPOINT_LOCKED"));
            printJson(lk);
            return 3;
        }
        if (cpLockFd < 0) return fail();
        int fc = 2;
        J *doc = loadCheckpointFile(cpId, &fc);
        if (!doc) { unlockChromeCheckpoint(cpLockFd); return failCode(fc); }
        const char *cpStatus = jText(jGet(doc, "status"));
        const char *cpTarget = jText(jGet(doc, "target"));
        const char *cpTabId = jText(jGet(doc, "tabId"));
        long long totalSteps = jIntOr(doc, "totalSteps", 0);
        long long prevDone = jIntOr(doc, "completedSteps", 0);
        if (!strcmp(cpStatus, "running") || !strcmp(cpStatus, "indeterminate")) {
            unlockChromeCheckpoint(cpLockFd);
            const char *errCode = !strcmp(cpStatus, "running") ? "CHECKPOINT_INTERRUPTED" : "CHECKPOINT_INDETERMINATE";
            J *intr = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "checkpointId", jStr(cpId)),
                                "error", jStr(errCode)), "status", jStr(cpStatus));
            jSet(intr, "completedSteps", jInt(prevDone));
            jSet(intr, "totalSteps", jInt(totalSteps));
            jSet(intr, "hint", jStr("Previous mutating step outcome is unknown; inspect live state before retrying"));
            printJson(intr);
            return 3;
        }
        if (!strcmp(cpStatus, "completed") && !overrideDw && !waitUntilStr) {
            unlockChromeCheckpoint(cpLockFd);
            if (compact) {
                Buf b = {0};
                bufFmt(&b, "resume ok (%s already completed %lld/%lld)\n", cpId, prevDone, totalSteps);
                outWrite(b.p, b.n);
                free(b.p);
                return 0;
            }
            J *already = jSet(jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "checkpointId", jStr(cpId)),
                                        "alreadyCompleted", jBool(true)), "completedSteps", jInt(prevDone)), "totalSteps", jInt(totalSteps));
            if (jGet(doc, "url")) jSet(already, "url", jCopy(jGet(doc, "url")));
            return show(already);
        }
        J *remSteps = jGet(doc, "remainingSteps");
        if (!remSteps || remSteps->type != J_ARR) remSteps = jNew(J_ARR);
        if (remSteps->first && !validateBatchSteps(remSteps, "resume", true, true)) {
            unlockChromeCheckpoint(cpLockFd);
            return usageFail();
        }
        J *effDw = overrideDw ? overrideDw : jGet(doc, "doneWhen");
        if (effDw && effDw->type != J_OBJ) effDw = NULL;
        const char *effWu = waitUntilStr ? waitUntilStr : NULL;
        if (!effWu) {
            J *swu = jGet(doc, "waitUntil");
            if (swu && swu->type == J_STR && swu->n > 0) effWu = swu->s;
        }
        J *fullSteps = jNew(J_ARR);
        for (int pi = 0; pi < (int)prevDone; pi++) jPush(fullSteps, jSet(jNew(J_OBJ), "op", jStr("completed")));
        for (J *rs = remSteps->first; rs; rs = rs->next) jPush(fullSteps, jCopy(rs));
        J *prevRec = jGet(doc, "completedReceipt");
        double effBatchTimeout = timeoutStr ? cmdTimeout : computeBatchTimeout(remSteps, effDw, cmdTimeout);
        // G1/C8/G7: Open the exact saved CDP tabId (no URL/title fallback) BEFORE writing 'running',
        // so a closed tab or missing Chrome leaves the prior resumable checkpoint untouched.
        double dl = now() + effBatchTimeout;
        Conn c; bool borrowed = false;
        J *tab = (cpTabId && *cpTabId)
            ? openTabExactIdDl(cl, cpTabId, &c, &borrowed, dl)
            : openTabDl(cl, (cpTarget && *cpTarget) ? cpTarget : "active", &c, &borrowed, false, dl);
        if (!tab) {
            unlockChromeCheckpoint(cpLockFd);
            return fail();
        }
        char resolvedTabId[256] = "";
        const char *tid = jText(jGet(tab, "id"));
        if (tid && *tid) snprintf(resolvedTabId, sizeof(resolvedTabId), "%s", tid);
        const char *saveTabId = resolvedTabId[0] ? resolvedTabId : cpTabId;
        if (!saveChromeCheckpoint(cpId, cpTarget, saveTabId, fullSteps, (int)prevDone, prevRec, NULL, effDw, effWu, true)) {
            releaseTabConn(tab, &c, borrowed, true);
            unlockChromeCheckpoint(cpLockFd);
            return fail();
        }
        Buf snapJs = {0};
        if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
        bool connOk = true, waitDesync = false;
        J *out = execBatchOnConn(&c, tab, cl->timeout, remSteps, flag(&a, "--allow-submit"),
                                 wantSnap ? &snapJs : NULL, settleMode, effWu, effDw, (int)prevDone, dl, effBatchTimeout, timeoutStr != NULL,
                                 &connOk, &waitDesync);
        releaseTabConn(tab, &c, borrowed, connOk && !waitDesync && out != NULL);
        free(snapJs.p);
        if (!out) {
            J *errObj = jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(false)), "error", jStr(gErr ? gErr : "resume failed")),
                             "indeterminate", jBool(chromeBatchHasMutating(remSteps)));
            (void)saveChromeCheckpoint(cpId, cpTarget, saveTabId, fullSteps, (int)prevDone, prevRec, errObj, effDw, effWu, false);
            unlockChromeCheckpoint(cpLockFd);
            return fail();
        }
        if (wantSnap) enforceRequestedSnapshot(out);

        int newOkCount = computeCompletedSteps(out, (int)prevDone);
        int newCompleted = (int)prevDone + newOkCount;
        J *mergedRec = jNew(J_ARR);
        int prevOkCount = 0;
        if (prevRec && prevRec->type == J_ARR) {
            for (J *ri = prevRec->first; ri && prevOkCount < (int)prevDone; ri = ri->next, prevOkCount++) {
                jPush(mergedRec, jCopy(ri));
            }
        }
        J *newRec = jGet(out, "receipt");
        int addedNew = 0;
        if (newRec && newRec->type == J_ARR) {
            for (J *ri = newRec->first; ri && addedNew < newOkCount; ri = ri->next, addedNew++) {
                jPush(mergedRec, jCopy(ri));
            }
        }
        bool saved = saveChromeCheckpoint(cpId, cpTarget, saveTabId, fullSteps, newCompleted, mergedRec, out, effDw, effWu, false);
        unlockChromeCheckpoint(cpLockFd);
        if (!saved) {
            jSet(out, "ok", jBool(false));
            jSet(out, "checkpointError", jStr(gErr ? gErr : "failed to save checkpoint"));
            jSet(out, "resumedFromStep", jInt(prevDone));
            jSet(out, "completedSteps", jInt(newCompleted));
            jSet(out, "totalSteps", jInt(totalSteps));
            printJson(out);
            return 2;
        }
        jSet(out, "checkpointId", jStr(cpId));
        jSet(out, "resumedFromStep", jInt(prevDone));
        jSet(out, "completedSteps", jInt(newCompleted));
        jSet(out, "totalSteps", jInt(totalSteps));
        return formatChromeBatchOutput(out, remSteps, compact, wantSnap, true, cpId, newCompleted, totalSteps);
    }
    if (!strcmp(cmd, "fill")) {
        if (a.npos < 2 && setStr == NULL) return usageErr("fill <target> <json|-> (or --set @e1=value)");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        J *parsedVals = NULL;
        if (setStr != NULL) {
            if (a.npos >= 2) {
                setErr("Cannot combine --set with a JSON payload");
                return usageFail();
            }
            parsedVals = jNew(J_OBJ);
            bool stopFlags = false;
            for (int ai = 0; ai < argc; ai++) {
                if (!stopFlags && !strcmp(argv[ai], "--")) { stopFlags = true; continue; }
                if (!stopFlags) {
                    int v = 0;
                    while (commonValued[v] && strcmp(argv[ai], commonValued[v])) v++;
                    if (commonValued[v]) {
                        if (!strcmp(argv[ai], "--set") && ai + 1 < argc) {
                            const char *kv = argv[++ai];
                            const char *eq = NULL;
                            int bracketDepth = 0;
                            char quote = 0;
                            for (const char *p = kv; *p; p++) {
                                if (quote) {
                                    if (*p == '\\' && p[1]) { p++; continue; }
                                    if (*p == quote) quote = 0;
                                    continue;
                                }
                                if (bracketDepth > 0 && (*p == '\'' || *p == '"')) { quote = *p; continue; }
                                if (*p == '[') { bracketDepth++; continue; }
                                if (*p == ']' && bracketDepth > 0) { bracketDepth--; continue; }
                                if (*p == '=' && bracketDepth == 0) { eq = p; break; }
                            }
                            if (!eq || eq == kv) { setErr("--set requires KEY=VALUE (e.g. --set @e1=hello)"); return usageFail(); }
                            jSetN(parsedVals, kv, (size_t)(eq - kv), jStr(eq + 1));
                        } else if (ai + 1 < argc) {
                            ai++;
                        }
                        continue;
                    }
                }
            }
        } else {
            Buf fillRaw = {0};
            if (strcmp(a.pos[1], "-")) bufStr(&fillRaw, a.pos[1]);
            else if (gPipeMode) bufAdd(&fillRaw, gPipeStdin ? gPipeStdin : "", gPipeStdinLen);
            else if (!readFd(STDIN_FILENO, &fillRaw)) return fail();
            parsedVals = jParse(fillRaw.p, fillRaw.n);
            free(fillRaw.p);
            if (!parsedVals) {
                setErr("%s (tip: pass --set @e1=value or JSON '{\"@e1\":\"value\"}')", gErr ? gErr : "Invalid JSON");
                return fail();
            }
        }
        if (parsedVals->type != J_OBJ) {
            setErr("fill payload must be a JSON object");
            return usageFail();
        }
        if (jContainsNulStr(parsedVals)) {
            setErr("fill payload must not contain embedded NUL bytes");
            return usageFail();
        }
        bufStr(&js, "(() => { const ss = window.__sctl.safeStringify || JSON.stringify; const f = JSON.parse(window.__sctl.fill(");
        jDump(&js, parsedVals, -1);
        bufFmt(&js, ", {}, [], %s)); if (!f.ok) return ss(f);", boolText(flag(&a, "--allow-submit")));
        if (clickStr && *clickStr) {
            bufStr(&js, " const uv = Object.values(f.filled || {}).some(x => x && x.verified === false) || Object.values(f.checked || {}).some(x => x && x.verified === false); if (uv) { f.ok = false; f.error = 'UNVERIFIED_ASYNC_CHECK'; return ss(f); }");
            bufStr(&js, " const c = JSON.parse(window.__sctl.click("); addStr(&js, clickStr);
            bufFmt(&js, ", %s, %s, '', false, {})); f.click = c; if (!c.ok) { f.ok = false; if (c.blocked) f.blocked = true; if (c.reason) f.reason = c.reason; return ss(f); }",
                   boolText(flag(&a, "--css") && strncmp(clickStr, "@e", 2)), boolText(flag(&a, "--allow-submit")));
        }
        if (pressStr && *pressStr) {
            bufStr(&js, " const uvP = Object.values(f.filled || {}).some(x => x && x.verified === false) || Object.values(f.checked || {}).some(x => x && x.verified === false); if (uvP) { f.ok = false; f.error = 'UNVERIFIED_ASYNC_CHECK'; return ss(f); }");
            bufStr(&js, " const p = JSON.parse(window.__sctl.press("); addStr(&js, pressStr);
            bufFmt(&js, ", '', {}, %s)); f.press = p; if (!p.ok) { f.ok = false; if (p.blocked) f.blocked = true; if (p.reason) f.reason = p.reason; return ss(f); }",
                   boolText(flag(&a, "--allow-submit")));
        }
        bufStr(&js, " return ss(f); })()");
        J *out = NULL;
        if (wantSnap || waitUntilStr) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            out = runtimeActionAndSnapshotEx(cl, target, &js, wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, cmdTimeout, NULL);
            free(snapJs.p);
        } else {
            out = runtimeCallDl(cl, target, &js, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
        }
        free(js.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "press")) {
        if (a.npos < 2) return usageErr("press <target> <key> [selector]");
        long long max = 0, refs = 0, pressCount = 1, holdMs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        if (countStr && !intArg("--count", countStr, &pressCount)) return usageFail();
        if (pressCount < 1 || pressCount > 200) { setErr("--count must be 1..200, got %lld", pressCount); return usageFail(); }
        if (holdMsStr && !intArg("--hold-ms", holdMsStr, &holdMs)) return usageFail();
        if (holdMs < 0 || holdMs > 15000) { setErr("--hold-ms must be 0..15000, got %lld", holdMs); return usageFail(); }
        if (pressCount > 1 && flag(&a, "--allow-submit")) { setErr("--count > 1 cannot be combined with --allow-submit"); return usageFail(); }
        if (holdMs > 0 && pressCount > 1) { setErr("--hold-ms cannot be combined with --count > 1"); return usageFail(); }
        bool mMeta = flag(&a, "--meta"), mCtrl = flag(&a, "--ctrl"), mAlt = flag(&a, "--alt"), mShift = flag(&a, "--shift");
        bool isChordStr = strlen(a.pos[1]) > 1 && strchr(a.pos[1], '+') != NULL;
        bool useCdp = mMeta || mCtrl || mAlt || mShift || isChordStr || holdMs > 0;
        if (useCdp) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            double effTimeout = cmdTimeout;
            if (!timeoutStr && (double)holdMs / 1000.0 + 5.0 > effTimeout) effTimeout = (double)holdMs / 1000.0 + 5.0;
            int rc = cmdPressCdp(cl, target, a.pos[1], a.npos > 2 ? a.pos[2] : "",
                                 mMeta, mCtrl, mAlt, mShift, flag(&a, "--allow-submit"), pressCount, holdMs,
                                 wantSnap ? &snapJs : NULL, wantSnap, compact, effTimeout);
            free(snapJs.p);
            return rc;
        }
        bufStr(&js, "window.__sctl.press("); addStr(&js, a.pos[1]); bufStr(&js, ", "); addStr(&js, a.npos > 2 ? a.pos[2] : "");
        bufFmt(&js, ", {\"meta\": %s, \"ctrl\": %s, \"alt\": %s, \"shift\": %s}, %s, %lld)",
               boolText(mMeta), boolText(mCtrl), boolText(mAlt), boolText(mShift),
               boolText(flag(&a, "--allow-submit")), pressCount);
        J *out = NULL;
        if (wantSnap || waitUntilStr) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            out = runtimeActionAndSnapshotEx(cl, target, &js, wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, cmdTimeout, NULL);
            free(snapJs.p);
        } else {
            out = runtimeCallDl(cl, target, &js, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
        }
        free(js.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "scroll")) {
        if (a.npos < 2) return usageErr("scroll <target> <down|up|left|right|top|bottom|start|end|px|@eN|selector> [px] [--selector CSS]");
        long long max = 0, refs = 0;
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        long long px = 0;
        bool isPx = parseInt(a.pos[1], &px);
        bool hasExtraPx = !isPx && a.npos >= 3;
        if (hasExtraPx && !intArg("px", a.pos[2], &px)) return usageFail();
        bufStr(&js, "window.__sctl.scroll("); addStr(&js, isPx ? "down" : a.pos[1]);
        if (isPx || hasExtraPx) bufFmt(&js, ", %lld", px);
        else bufStr(&js, ", null");
        if (selectorStr && *selectorStr) { bufStr(&js, ", "); addStr(&js, selectorStr); }
        bufStr(&js, ")");
        J *out = NULL;
        if (wantSnap || waitUntilStr) {
            Buf snapJs = {0};
            if (wantSnap) buildSnapshotExpr(&snapJs, interactive, diff, compact, maxStr, max, refsStr, refs);
            out = runtimeActionAndSnapshotEx(cl, target, &js, wantSnap ? &snapJs : NULL, settleMode, waitUntilStr, cmdTimeout, NULL);
            free(snapJs.p);
        } else {
            out = runtimeCallDl(cl, target, &js, NULL, true, timeoutStr ? (now() + cmdTimeout) : 0);
        }
        free(js.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "eval")) return a.npos < 2 ? usageErr("eval <target> <js|->") : cmdEval(cl, &a);
    if (!strcmp(cmd, "open")) {
        if (a.npos < 1) return usageErr("open <url> [--wait] [--fast] [--settle immediate|adaptive] [--wait-until STR] [--snapshot|--read [--main|--selector CSS|--rows CSS [--limit 50]] [--find STR] [--meta] [--compact]]");
        bool wantRead = flag(&a, "--read");
        if (wantSnap && wantRead) { setErr("Cannot combine --read and --snapshot on open"); return usageFail(); }
        if (!wantRead && (findStr || contextStr || rowsStr || limitStr || flag(&a, "--meta") || flag(&a, "--links") || flag(&a, "--forms") || flag(&a, "--buttons"))) {
            setErr("--find/--context/--rows/--limit/--meta/--links/--forms/--buttons require --read on open");
            return usageFail();
        }
        if (!wantRead && !wantSnap && (flag(&a, "--main") || selectorStr != NULL)) {
            setErr("--main/--selector require --read or --snapshot on open");
            return usageFail();
        }
        if (wantRead && (interactive || refsStr)) {
            setErr("--interactive/--max-refs cannot be combined with --read on open");
            return usageFail();
        }
        long long max = wantRead ? 12000 : 0, refs = 0, ctxLines = (contextStr || !rowsStr) ? 2 : 0, rowLimit = 0;
        if ((wantSnap || wantRead) && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs) || !intArg("--context", contextStr, &ctxLines) || !intArg("--limit", limitStr, &rowLimit))) return fail();
        if ((wantSnap || wantRead) && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        if (wantRead && (ctxLines < 0 || ctxLines > 20)) { setErr("--context must be between 0 and 20, got %lld", ctxLines); return usageFail(); }
        if (wantRead && limitStr && (rowLimit < 1 || rowLimit > 200)) { setErr("--limit must be between 1 and 200, got %lld", rowLimit); return usageFail(); }
        if (wantRead && limitStr && !rowsStr) { setErr("--limit requires --rows on open"); return usageFail(); }
        Buf postJs = {0};
        if (wantSnap) buildSnapshotExprEx(&postJs, interactive, false, compact, maxStr, max, refsStr, refs, selectorStr, flag(&a, "--main"), NULL);
        else if (wantRead) buildReadExpr(&postJs, max, flag(&a, "--links"), flag(&a, "--forms"), flag(&a, "--buttons"),
                                         selectorStr, rowsStr, rowLimit, flag(&a, "--main"), findStr, ctxLines, compact, flag(&a, "--meta"));
        J *out = openUrl(cl, a.pos[0], flag(&a, "--wait") || wantSnap || wantRead || fast || waitUntilStr != NULL, fast,
                         (wantSnap || wantRead) ? &postJs : NULL, wantRead, settleMode, waitUntilStr, cmdTimeout);
        free(postJs.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (wantRead) enforceRequestedRead(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        if (wantRead && compact && jGet(out, "read") && jGet(out, "read")->type == J_OBJ &&
            (rowsStr || (!flag(&a, "--links") && !flag(&a, "--forms") && !flag(&a, "--buttons")))) {
            return showCompactActionRead(out);
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "navigate") || !strcmp(cmd, "goto")) {
        if (a.npos < 2) return usageErr("navigate <target> <url> [--wait] [--fast] [--settle immediate|adaptive] [--wait-until STR] [--snapshot|--read [--main|--selector CSS|--rows CSS [--limit 50]] [--find STR] [--meta] [--compact] [--diff]]");
        bool wantRead = flag(&a, "--read");
        if (wantSnap && wantRead) { setErr("Cannot combine --read and --snapshot on navigate"); return usageFail(); }
        if (!wantRead && (findStr || contextStr || rowsStr || limitStr || flag(&a, "--meta") || flag(&a, "--links") || flag(&a, "--forms") || flag(&a, "--buttons"))) {
            setErr("--find/--context/--rows/--limit/--meta/--links/--forms/--buttons require --read on navigate");
            return usageFail();
        }
        if (!wantRead && !wantSnap && (flag(&a, "--main") || selectorStr != NULL)) {
            setErr("--main/--selector require --read or --snapshot on navigate");
            return usageFail();
        }
        if (wantRead && (interactive || refsStr || diff)) {
            setErr("--interactive/--max-refs/--diff cannot be combined with --read on navigate");
            return usageFail();
        }
        long long max = wantRead ? 12000 : 0, refs = 0, ctxLines = (contextStr || !rowsStr) ? 2 : 0, rowLimit = 0;
        if ((wantSnap || wantRead) && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs) || !intArg("--context", contextStr, &ctxLines) || !intArg("--limit", limitStr, &rowLimit))) return fail();
        if ((wantSnap || wantRead) && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        if (wantRead && (ctxLines < 0 || ctxLines > 20)) { setErr("--context must be between 0 and 20, got %lld", ctxLines); return usageFail(); }
        if (wantRead && limitStr && (rowLimit < 1 || rowLimit > 200)) { setErr("--limit must be between 1 and 200, got %lld", rowLimit); return usageFail(); }
        if (wantRead && limitStr && !rowsStr) { setErr("--limit requires --rows on navigate"); return usageFail(); }
        Buf postJs = {0};
        if (wantSnap) buildSnapshotExprEx(&postJs, interactive, diff, compact, maxStr, max, refsStr, refs, selectorStr, flag(&a, "--main"), NULL);
        else if (wantRead) buildReadExpr(&postJs, max, flag(&a, "--links"), flag(&a, "--forms"), flag(&a, "--buttons"),
                                         selectorStr, rowsStr, rowLimit, flag(&a, "--main"), findStr, ctxLines, compact, flag(&a, "--meta"));
        J *out = navigate(cl, target, a.pos[1], flag(&a, "--wait") || wantSnap || wantRead || fast || waitUntilStr != NULL, fast,
                          (wantSnap || wantRead) ? &postJs : NULL, wantRead, settleMode, waitUntilStr, cmdTimeout);
        free(postJs.p);
        if (!out) return fail();
        if (wantSnap) enforceRequestedSnapshot(out);
        if (wantRead) enforceRequestedRead(out);
        if (!jTruthy(jGet(out, "ok"))) { printJson(out); return 3; }
        if (wantSnap && compact && jGet(out, "snapshot") && jGet(out, "snapshot")->type == J_OBJ) {
            return showCompactActionSnap(out, NULL);
        }
        if (wantRead && compact && jGet(out, "read") && jGet(out, "read")->type == J_OBJ &&
            (rowsStr || (!flag(&a, "--links") && !flag(&a, "--forms") && !flag(&a, "--buttons")))) {
            return showCompactActionRead(out);
        }
        return showOk(out);
    }
    if (!strcmp(cmd, "reload")) {
        bool wantRead = flag(&a, "--read");
        if (wantSnap && wantRead) { setErr("Cannot combine --read and --snapshot on reload"); return usageFail(); }
        long long max = wantRead ? 12000 : 0, refs = 0, ctxLines = (contextStr || !rowsStr) ? 2 : 0, rowLimit = 0;
        if ((wantSnap || wantRead) && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs) || !intArg("--context", contextStr, &ctxLines) || !intArg("--limit", limitStr, &rowLimit))) return fail();
        if ((wantSnap || wantRead) && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        Buf postJs = {0};
        if (wantSnap) buildSnapshotExprEx(&postJs, interactive, diff, compact, maxStr, max, refsStr, refs, selectorStr, flag(&a, "--main"), NULL);
        else if (wantRead) buildReadExpr(&postJs, max, flag(&a, "--links"), flag(&a, "--forms"), flag(&a, "--buttons"),
                                         selectorStr, rowsStr, rowLimit, flag(&a, "--main"), findStr, ctxLines, compact, flag(&a, "--meta"));
        int rc = cmdReload(cl, target, flag(&a, "--wait"), fast, (wantSnap || wantRead) ? &postJs : NULL, wantRead,
                           wantSnap, compact, settleMode, waitUntilStr, cmdTimeout);
        free(postJs.p);
        return rc;
    }
    if (!strcmp(cmd, "close")) return cmdClose(cl, &a);
    if (!strcmp(cmd, "parallel")) return cmdParallel(cl, &a, timeoutStr);
    if (!strcmp(cmd, "screenshot")) {
        if (a.npos < 2) return usageErr("screenshot <target> <out.png> [--selector CSS] [--full-page]");
        return cmdScreenshot(cl, target, a.pos[1], selectorStr, flag(&a, "--full-page"), cmdTimeout);
    }
    if (!strcmp(cmd, "click-xy")) {
        if (a.npos < 3) return usageErr("click-xy <target> <x> <y> [--selector CSS] [--double] [--right] [--hold-ms MS] [--allow-submit] [--snapshot [--compact] [--diff]]");
        double x = 0, y = 0;
        long long holdMs = 0, max = 0, refs = 0;
        if (!doubleArg("x", a.pos[1], &x) || !doubleArg("y", a.pos[2], &y)) return usageFail();
        if (holdMsStr && !intArg("--hold-ms", holdMsStr, &holdMs)) return usageFail();
        if (holdMs < 0 || holdMs > 15000) { setErr("--hold-ms must be 0..15000, got %lld", holdMs); return usageFail(); }
        if (holdMs > 0 && flag(&a, "--double")) { setErr("--hold-ms cannot be combined with --double"); return usageFail(); }
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        double effTimeout = cmdTimeout;
        if (!timeoutStr && (double)holdMs / 1000.0 + 5.0 > effTimeout) effTimeout = (double)holdMs / 1000.0 + 5.0;
        Buf postJs = {0};
        if (wantSnap) buildSnapshotExpr(&postJs, interactive, diff, compact, maxStr, max, refsStr, refs);
        int rc = cmdClickXY(cl, target, x, y, selectorStr, flag(&a, "--double"), flag(&a, "--right"), holdMs, flag(&a, "--allow-submit"), wantSnap ? &postJs : NULL, wantSnap, compact, settleMode, effTimeout);
        free(postJs.p);
        return rc;
    }
    if (!strcmp(cmd, "drag-xy")) {
        if (a.npos < 5) return usageErr("drag-xy <target> <x1> <y1> <x2> <y2> [--selector CSS] [--steps 10] [--allow-submit] [--snapshot [--compact] [--diff]]");
        double x1 = 0, y1 = 0, x2 = 0, y2 = 0;
        long long steps = 10, max = 0, refs = 0;
        if (!doubleArg("x1", a.pos[1], &x1) || !doubleArg("y1", a.pos[2], &y1) ||
            !doubleArg("x2", a.pos[3], &x2) || !doubleArg("y2", a.pos[4], &y2)) return usageFail();
        if (stepsStr && !intArg("--steps", stepsStr, &steps)) return usageFail();
        if (steps < 1 || steps > 60) { setErr("--steps must be 1..60, got %lld", steps); return usageFail(); }
        if (wantSnap && (!intArg("--max", maxStr, &max) || !intArg("--max-refs", refsStr, &refs))) return fail();
        if (wantSnap && maxStr && max < 0) { setErr("--max must be >= 0, got %lld", max); return usageFail(); }
        if (wantSnap && refsStr && refs < 1) { setErr("--max-refs must be >= 1, got %lld", refs); return usageFail(); }
        Buf postJs = {0};
        if (wantSnap) buildSnapshotExpr(&postJs, interactive, diff, compact, maxStr, max, refsStr, refs);
        int rc = cmdDragXY(cl, target, x1, y1, x2, y2, selectorStr, (int)steps, flag(&a, "--allow-submit"), wantSnap ? &postJs : NULL, wantSnap, compact, settleMode, cmdTimeout);
        free(postJs.p);
        return rc;
    }
    if (!strcmp(cmd, "obstacles")) {
        bufStr(&js, "window.__sctl.obstacles()");
        J *out = runtimeCallDl(cl, target, &js, NULL, false, timeoutStr ? (now() + cmdTimeout) : 0);
        free(js.p);
        return showOk(out);
    }
    if (!strcmp(cmd, "dismiss")) {
        return cmdDismiss(cl, target, flag(&a, "--allow-submit"), timeoutStr ? (now() + cmdTimeout) : 0);
    }
    if (!strcmp(cmd, "wait")) {
        double timeout = CDP_TIMEOUT_SEC;
        if (msStr) {
            if (a.npos >= 2) { setErr("Cannot combine js-expr with --ms on wait"); return usageFail(); }
            long long ms = 0;
            if (!intArg("--ms", msStr, &ms)) return usageFail();
            if (ms < 1 || ms > 30000) { setErr("--ms must be 1..30000, got %lld", ms); return usageFail(); }
            double t0 = now();
            double dl = timeoutStr ? (t0 + strtod(timeoutStr, NULL)) : (t0 + (double)ms / 1000.0 + 5.0);
            if (!sleepBounded(dl, ms)) { setErr("wait --ms timed out"); return fail(); }
            J *out = jNew(J_OBJ);
            jSet(out, "ok", jBool(true));
            jSet(out, "waitedMs", jInt(msSince(t0)));
            return show(out);
        }
        if (a.npos < 2) return usageErr("wait <target> (<js-expr>|--ms MS) [--timeout 15]");
        if (timeoutStr) {
            char *end;
            timeout = strtod(timeoutStr, &end);
            if (end == timeoutStr || *end || !(timeout >= 0)) { setErr("--timeout needs seconds, got \"%s\"", timeoutStr); return fail(); }
        }
        return show(waitFor(cl, target, a.pos[1], timeout));
    }
    setErr("Unknown command: %s", cmd);
    return usageFail();
}

static int runPipe(int port) {
    gPipeMode = true;
    char *line = NULL;
    size_t cap = 0;
    ssize_t nread;
    Buf capOut = {0}, capErr = {0}, reply = {0};
    while ((nread = getline(&line, &cap, stdin)) >= 0) {
        size_t len = (size_t)nread;
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) len--;
        size_t s = 0;
        while (s < len && (line[s] == ' ' || line[s] == '\t')) s++;
        if (s == len) continue;

        Mark m = arenaMark();
        capOut.n = 0;
        capErr.n = 0;
        gCapOut = &capOut;
        gCapErr = &capErr;
        gPipeStdin = NULL;
        gPipeStdinLen = 0;
        free(gErr); gErr = NULL;

        int rc = 1;
        J *req = jParse(line + s, len - s);
        J *argsArr = NULL;
        bool reqValid = false;
        if (req && req->type == J_ARR) {
            argsArr = req;
            reqValid = true;
        } else if (req && req->type == J_OBJ) {
            reqValid = true;
            for (J *m = req->first; m; m = m->next) {
                if (m->keyLen == 4 && !memcmp(m->key, "args", 4)) {
                    if (argsArr || m->type != J_ARR) { reqValid = false; break; }
                    argsArr = m;
                } else if (m->keyLen == 5 && !memcmp(m->key, "stdin", 5)) {
                    if (gPipeStdin || m->type != J_STR || memchr(m->s, '\0', m->n) != NULL) { reqValid = false; break; }
                    gPipeStdin = m->s; gPipeStdinLen = m->n;
                } else {
                    reqValid = false; break;
                }
            }
            if (!argsArr) reqValid = false;
        }

        if (!reqValid || !argsArr || !argsArr->first) {
            setErr("Invalid pipe NDJSON command (expected JSON string array or {args,stdin})");
            rc = fail();
        } else {
            int argc = countItems(argsArr);
            char **argv = alloc(sizeof(char *) * (size_t)(argc + 1));
            bool okTypes = true;
            int idx = 0;
            for (J *it = argsArr->first; it; it = it->next) {
                if (it->type != J_STR || memchr(it->s, '\0', it->n) != NULL) { okTypes = false; break; }
                argv[idx++] = (char *)it->s;
            }
            argv[idx] = NULL;
            if (!okTypes || argc < 1) {
                setErr("Pipe args must be non-empty JSON string array without embedded NUL bytes");
                rc = fail();
            } else {
                rc = run(port, argv[0], argc - 1, argv + 1);
            }
        }

        gCapOut = NULL;
        gCapErr = NULL;
        reply.n = 0;
        bufFmt(&reply, "{\"exit\":%d,\"stdout\":", rc);
        jsonString(&reply, capOut.p ? capOut.p : "", capOut.n);
        bufStr(&reply, ",\"stderr\":");
        jsonString(&reply, capErr.p ? capErr.p : "", capErr.n);
        bufStr(&reply, "}\n");
        fwrite(reply.p, 1, reply.n, stdout);
        fflush(stdout);
        // Keep buffers warm across requests, but release oversized buffers (>1 MiB) to bound RSS.
        if (reply.cap > (1u << 20)) { free(reply.p); reply = (Buf){0}; }
        if (capOut.cap > (1u << 20)) { free(capOut.p); capOut = (Buf){0}; }
        if (capErr.cap > (1u << 20)) { free(capErr.p); capErr = (Buf){0}; }
        arenaReset(m);
    }
    free(reply.p); free(capOut.p); free(capErr.p);
    free(line);
    poolClearAll();
    gPipeMode = false;
    return 0;
}

int main(int argc, char **argv) {
    const char *portText = getenv("CHROME_CDP_PORT");
    bool explicitPort = false;
    long long port = 9222;
    int i = 1;
    if (argc >= 2 && !strcmp(argv[1], "--port")) {
        if (argc < 3) { setErr("--port requires a value"); return usageFail(); }
        portText = argv[2];
        explicitPort = true;
        i = 3;
    }
    if (i >= argc || !strcmp(argv[i], "-h") || !strcmp(argv[i], "--help") || !strcmp(argv[i], "help")) {
        printUsage();
        return 0;
    }
    if (!strcmp(argv[i], "--version") || !strcmp(argv[i], "-v") || !strcmp(argv[i], "version")) {
        for (int k = i + 1; k < argc; k++) {
            if (!strcmp(argv[k], "-h") || !strcmp(argv[k], "--help")) { printUsage(); return 0; }
        }
        if (i + 1 < argc) {
            setErr("Unknown argument: %s", argv[i + 1]);
            return usageFail();
        }
        J *v = jSet(jSet(jSet(jSet(jNew(J_OBJ), "ok", jBool(true)), "tool", jStr("chrome-ctl")), "version", jStr(MAC_USE_VERSION)), "backend", jStr("cdp"));
        return printJson(v);
    }
    if ((explicitPort && (!portText || !*portText)) || (portText && *portText && (!parseInt(portText, &port) || port < 1 || port > 65535))) {
        setErr("Port must be 1 to 65535, got \"%s\"", portText ? portText : "");
        return fail();
    }
    if (!strcmp(argv[i], "pipe")) {
        for (int k = i + 1; k < argc; k++) {
            if (!strcmp(argv[k], "-h") || !strcmp(argv[k], "--help")) { printUsage(); return 0; }
        }
        if (i + 1 < argc) {
            setErr("Unknown flag: %s", argv[i + 1]);
            return usageFail();
        }
        return runPipe((int)port);
    }
    return run((int)port, argv[i], argc - i - 1, argv + i + 1);
}
