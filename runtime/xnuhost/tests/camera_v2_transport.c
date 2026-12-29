// SPDX-License-Identifier: MIT
// Independent Linux camera wire fixture. Real sockets, FD passing and immutable
// leased slots, but no Android HAL, Apple frameworks, camera or video codec.
// Run camera-v2.sh; --bench adds an optional ABBA synthetic transport benchmark.
#define _GNU_SOURCE
#include <endian.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef F_SEAL_FUTURE_WRITE
#define F_SEAL_FUTURE_WRITE 0x10
#endif
#define SEALS (F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_FUTURE_WRITE | F_SEAL_SEAL)
#define CHECK(x)                                                                                             \
    do {                                                                                                     \
        if (!(x)) {                                                                                          \
            fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #x, errno);                        \
            exit(1);                                                                                         \
        }                                                                                                    \
    } while (0)
enum { SLOTS = 4, OFFER = 4, FRAME = 5, READY = 0x26, RELEASE = 0x27, BAD = 1, CLOSED = 2 };
static int socket_bytes = 128 * 1024;

static uint64_t now_ns(void) {
    struct timespec t;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &t) == 0);
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}
static uint64_t pts(uint64_t seq, unsigned fps) { return 1000000000 + seq * 1000000000 / fps; }
static uint64_t u64(const void *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return le64toh(v);
}
static uint32_t u32(const void *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return le32toh(v);
}
static void w64(void *p, uint64_t v) {
    v = htole64(v);
    memcpy(p, &v, 8);
}
static void w32(void *p, uint32_t v) {
    v = htole32(v);
    memcpy(p, &v, 4);
}
static void put(int fd, const void *data, size_t n) {
    const uint8_t *p = data;
    while (n) {
        ssize_t s = send(fd, p, n, MSG_NOSIGNAL);
        if (s < 0 && errno == EINTR)
            continue;
        CHECK(s > 0);
        p += s;
        n -= (size_t)s;
    }
}
static void get(int fd, void *data, size_t n) {
    uint8_t *p = data;
    while (n) {
        ssize_t s = recv(fd, p, n, 0);
        if (s < 0 && errno == EINTR)
            continue;
        CHECK(s > 0);
        p += s;
        n -= (size_t)s;
    }
}
static size_t slot_bytes(uint32_t w, uint32_t h) {
    uint32_t lo = w < h ? w : h, hi = w < h ? h : w;
    return lo < 2 || lo > 3072 || hi > 4096 || ((w | h) & 1) ? 0 : (size_t)w * h * 3 / 2;
}
static uint8_t *source(size_t n) {
    uint8_t *p = malloc(n);
    CHECK(p);
    for (size_t i = 0; i < n; i++)
        p[i] = (uint8_t)i;
    return p;
}
static void markers(size_t n, size_t off[5]) {
    size_t y = n * 2 / 3;
    CHECK(y >= 16 && n - y >= 8);
    off[0] = 0;
    off[1] = y / 2;
    off[2] = y - 8;
    off[3] = y;
    off[4] = n - 8;
}
static void mark(uint8_t *p, size_t n, uint64_t seq) {
    size_t off[5];
    markers(n, off);
    for (unsigned i = 0; i < 5; i++)
        w64(p + off[i], seq);
}
static void check_mark(const uint8_t *p, size_t n, uint64_t seq) {
    size_t off[5];
    markers(n, off);
    for (unsigned i = 0; i < 5; i++)
        CHECK(u64(p + off[i]) == seq);
}
static void exact(const uint8_t *p, size_t n, uint64_t seq) {
    uint8_t *expected = source(n);
    mark(expected, n, seq);
    CHECK(!memcmp(p, expected, n));
    free(expected);
}
static void pair(int fd[2]) {
    CHECK(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fd) == 0);
    struct timeval timeout = {8, 0};
    for (unsigned i = 0; i < 2; i++) {
        CHECK(!setsockopt(fd[i], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)));
        CHECK(!setsockopt(fd[i], SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)));
    }
    CHECK(!setsockopt(fd[0], SOL_SOCKET, SO_SNDBUF, &socket_bytes, sizeof(socket_bytes)));
}
static void quiet(int fd) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    int rc;
    do {
        rc = poll(&p, 1, 50);
    } while (rc < 0 && errno == EINTR);
    CHECK(!rc);
}
static size_t ready(uint8_t *p, uint64_t epoch) {
    p[0] = READY;
    p[1] = 8;
    w64(p + 2, epoch);
    return 10;
}
static size_t release(uint8_t *p, uint64_t epoch, uint64_t seq, uint32_t slot) {
    p[0] = RELEASE;
    p[1] = 20;
    w64(p + 2, epoch);
    w64(p + 10, seq);
    w32(p + 18, slot);
    return 22;
}

struct command {
    unsigned kind;
    uint64_t epoch, seq;
    uint32_t slot;
};
struct parser {
    uint8_t buf[22];
    size_t n;
};
// Consume exactly one READY/RELEASE at a time without relying on recv boundaries.
typedef int (*handler)(void *, const struct command *);
static int feed(struct parser *s, const uint8_t *p, size_t n, handler handle, void *ctx) {
    for (size_t i = 0; i < n; i++) {
        if (s->n >= sizeof(s->buf))
            return BAD;
        s->buf[s->n++] = p[i];
        if (s->n < 2)
            continue;
        uint8_t *b = s->buf, op = b[0], len = b[1];
        if (!((op == READY && len == 8) || (op == RELEASE && len == 20)))
            return BAD;
        if (s->n != (size_t)len + 2)
            continue;
        struct command c = {.kind = op, .epoch = u64(b + 2)};
        if (op == RELEASE) {
            c.seq = u64(b + 10);
            c.slot = u32(b + 18);
        }
        s->n = 0;
        int result = handle(ctx, &c);
        if (result)
            return result;
    }
    return 0;
}
struct peer {
    int fd, ro;
    unsigned fps, w, h, high;
    uint64_t epoch, last, held[SLOTS];
    uint8_t *map;
    size_t bytes;
    bool ready, retired, declined;
    struct parser parser;
};
static void make_sender(struct peer *s, int fd, unsigned w, unsigned h, unsigned fps, uint64_t epoch) {
    *s = (struct peer){
        .fd = fd, .w = w, .h = h, .fps = fps, .epoch = epoch, .bytes = slot_bytes(w, h), .ro = -1};
    CHECK(s->bytes);
    size_t n = SLOTS * s->bytes;
    int mem = memfd_create("oneios-v2-wire-test", MFD_ALLOW_SEALING | MFD_CLOEXEC);
    CHECK(mem >= 0 && !ftruncate(mem, (off_t)n));
    s->map = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED, mem, 0);
    CHECK(s->map != MAP_FAILED);
    CHECK(!fcntl(mem, F_ADD_SEALS, SEALS));
    char path[64];
    snprintf(path, sizeof(path), "/proc/self/fd/%d", mem);
    s->ro = open(path, O_RDONLY | O_CLOEXEC);
    CHECK(s->ro >= 0);
    CHECK(!close(mem));
}
static void arena_close(struct peer *s) {
    if (s->map)
        CHECK(!munmap(s->map, SLOTS * s->bytes));
    if (s->ro >= 0)
        CHECK(!close(s->ro));
}
static void dims(int fd, unsigned w, unsigned h, unsigned sw, unsigned sh) {
    uint8_t b[16];
    w32(b, w);
    w32(b + 4, h);
    w32(b + 8, sw);
    w32(b + 12, sh);
    put(fd, b, sizeof(b));
}
static void pass_fd(int sock, int fd) {
    char tag = OFFER;
    struct iovec iov = {.iov_base = &tag, .iov_len = 1};
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(int))];
    } control = {0};
    struct msghdr msg = {
        .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.buf, .msg_controllen = sizeof(control.buf)};
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(fd));
    memcpy(CMSG_DATA(c), &fd, sizeof(fd));
    CHECK(sendmsg(sock, &msg, MSG_NOSIGNAL) == 1);
}
static int take_fd(int sock) {
    uint8_t tag = 0;
    struct iovec iov = {.iov_base = &tag, .iov_len = 1};
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(2 * sizeof(int))];
    } control = {0};
    struct msghdr msg = {
        .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.buf, .msg_controllen = sizeof(control.buf)};
    CHECK(recvmsg(sock, &msg, MSG_CMSG_CLOEXEC) == 1);
    CHECK(!(msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) && tag == OFFER);
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    CHECK(c && c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS &&
          c->cmsg_len == CMSG_LEN(sizeof(int)));
    CHECK(!CMSG_NXTHDR(&msg, c));
    int fd = -1;
    memcpy(&fd, CMSG_DATA(c), sizeof(fd));
    return fd;
}
static void send_offer(struct peer *s) {
    uint8_t b[16];
    w64(b, s->epoch);
    w32(b + 8, (uint32_t)s->bytes);
    w32(b + 12, SLOTS);
    pass_fd(s->fd, s->ro);
    put(s->fd, b, sizeof(b));
}
static int on_control(void *ctx, const struct command *c) {
    struct peer *s = ctx;
    if (c->kind == READY && !c->epoch && !s->ready && !s->declined) {
        s->declined = s->retired = true;
        return 0;
    }
    if (c->epoch != s->epoch)
        return BAD;
    if (c->kind == READY) {
        if (s->ready || s->retired || s->last)
            return BAD;
        s->ready = true;
    } else {
        if (c->slot >= SLOTS || !s->held[c->slot] || s->held[c->slot] != c->seq)
            return BAD;
        s->held[c->slot] = 0;
    }
    return 0;
}
static int control(struct peer *s) {
    uint8_t b[4096];
    ssize_t n;
    do {
        n = recv(s->fd, b, sizeof(b), 0);
    } while (n < 0 && errno == EINTR);
    if (!n)
        return CLOSED;
    CHECK(n > 0);
    return feed(&s->parser, b, (size_t)n, on_control, s);
}
static void offer(struct peer *s) {
    dims(s->fd, s->w, s->h, s->w, s->h);
    send_offer(s);
    while (!s->ready && !s->declined)
        CHECK(!control(s));
}
static unsigned held(const struct peer *s) {
    unsigned count = 0;
    for (unsigned i = 0; i < SLOTS; i++)
        if (s->held[i])
            count++;
    return count;
}
struct timing {
    uint64_t wait, copy, write, read;
};
static int publish(struct peer *s, const uint8_t *p, size_t n, uint64_t seq, struct timing *t) {
    if (!s->ready || s->retired || seq <= s->last || n != s->bytes)
        return BAD;
    uint64_t a = now_ns();
    while (held(s) == SLOTS) {
        int e = control(s);
        if (e)
            return e;
    }
    unsigned slot = 0;
    while (s->held[slot])
        slot++;
    s->held[slot] = s->last = seq;
    if (held(s) > s->high)
        s->high = held(s);
    uint64_t b = now_ns();
    memcpy(s->map + slot * n, p, n);
    uint64_t c = now_ns();
    uint8_t d[29];
    d[0] = FRAME;
    w64(d + 1, s->epoch);
    w64(d + 9, seq);
    w32(d + 17, slot);
    w64(d + 21, pts(seq, s->fps));
    put(s->fd, d, sizeof(d));
    if (t) {
        t->wait = b - a;
        t->copy = c - b;
        t->write = now_ns() - c;
    }
    return 0;
}
static int drain(struct peer *s) {
    while (held(s)) {
        int e = control(s);
        if (e)
            return e;
    }
    return 0;
}
static int receive_offer(struct peer *r, int fd, unsigned fps) {
    uint8_t b[16];
    get(fd, b, sizeof(b));
    *r = (struct peer){.fd = fd, .ro = -1, .fps = fps, .w = u32(b), .h = u32(b + 4)};
    r->bytes = slot_bytes(r->w, r->h);
    if (!r->bytes)
        return BAD;
    int passed = take_fd(fd);
    get(fd, b, sizeof(b));
    r->epoch = u64(b);
    if (!r->epoch || u32(b + 8) != r->bytes || u32(b + 12) != SLOTS) {
        CHECK(!close(passed));
        return BAD;
    }
    int flags = fcntl(passed, F_GETFL);
    CHECK(flags >= 0 && (flags & O_ACCMODE) == O_RDONLY);
    struct stat st;
    CHECK(!fstat(passed, &st) && st.st_size == (off_t)(SLOTS * r->bytes));
    int seals = fcntl(passed, F_GET_SEALS);
    CHECK(seals >= 0 && (seals & SEALS) == SEALS);
    CHECK(mmap(NULL, SLOTS * r->bytes, PROT_WRITE, MAP_SHARED, passed, 0) == MAP_FAILED &&
          (errno == EPERM || errno == EACCES));
    r->map = mmap(NULL, SLOTS * r->bytes, PROT_READ, MAP_SHARED, passed, 0);
    CHECK(r->map != MAP_FAILED);
    CHECK(!close(passed));
    uint8_t ack[10];
    ready(ack, r->epoch);
    put(fd, ack, 1);
    put(fd, ack + 1, 3);
    put(fd, ack + 4, 6);
    return 0;
}
static unsigned frame(struct peer *r, uint64_t expected) {
    uint8_t b[29];
    get(r->fd, b, sizeof(b));
    unsigned slot = u32(b + 17);
    uint64_t seq = u64(b + 9);
    CHECK(b[0] == FRAME && u64(b + 1) == r->epoch && slot < SLOTS && !r->held[slot] && seq > r->last);
    CHECK(seq == expected && u64(b + 21) == pts(seq, r->fps));
    r->held[slot] = r->last = seq;
    return slot;
}
static const uint8_t *view(struct peer *r, unsigned slot) {
    CHECK(slot < SLOTS && r->held[slot]);
    return r->map + slot * r->bytes;
}
static size_t ack_bytes(struct peer *r, uint8_t *b, unsigned slot) {
    CHECK(slot < SLOTS && r->held[slot]);
    size_t n = release(b, r->epoch, r->held[slot], slot);
    r->held[slot] = 0;
    return n;
}
static void ack(struct peer *r, unsigned slot) {
    uint8_t b[22];
    size_t n = ack_bytes(r, b, slot);
    put(r->fd, b, n);
}
static void raw_frame(int fd, const uint8_t *p, size_t n, uint64_t stamp) {
    uint8_t b[9] = {0};
    w64(b + 1, stamp);
    put(fd, b, sizeof(b));
    put(fd, p, n);
}
static void raw_read(int fd, uint8_t *p, size_t n, uint64_t stamp) {
    uint8_t b[9];
    get(fd, b, sizeof(b));
    CHECK(b[0] == 0 && u64(b + 1) == stamp);
    get(fd, p, n);
}

struct expected_parse {
    unsigned next;
};
static int parsed(void *ctx, const struct command *c) {
    unsigned i = ((struct expected_parse *)ctx)->next++;
    CHECK(i < 3 && c->epoch == 21);
    if (!i)
        CHECK(c->kind == READY);
    else
        CHECK(c->kind == RELEASE && c->seq == i + 2 && c->slot == i - 1);
    return 0;
}
static void test_parser(void) {
    uint8_t cmds[54];
    CHECK(ready(cmds, 21) == 10 && release(cmds + 10, 21, 3, 0) == 22 && release(cmds + 32, 21, 4, 1) == 22);
    for (size_t split = 0; split <= sizeof(cmds); split++) {
        struct parser p = {0};
        struct expected_parse exp = {0};
        CHECK(!feed(&p, cmds, split, parsed, &exp));
        CHECK(!feed(&p, cmds + split, sizeof(cmds) - split, parsed, &exp));
        CHECK(exp.next == 3 && p.n == 0);
    }
    uint8_t invalid[][2] = {{READY, 7}, {RELEASE, 19}, {0x28, 1}};
    for (unsigned i = 0; i < 3; i++) {
        struct parser p = {0};
        CHECK(feed(&p, invalid[i], 2, parsed, NULL) == BAD);
    }
}

struct scenario {
    int type;
    unsigned w, h, fps;
    uint64_t epoch, bad_epoch, bad_seq;
};
enum { BOUNDED, RETIRE, DYNAMIC, DECLINE, END_OF_FILE, INVALID_RELEASE, DUPLICATE };
static void produce(int fd, const struct scenario *c) {
    struct peer s;
    make_sender(&s, fd, c->w, c->h, c->fps, c->epoch);
    uint8_t *p = source(s.bytes);
    offer(&s);
    if (c->type == DECLINE) {
        mark(p, s.bytes, 1);
        CHECK(s.declined && !s.ready && publish(&s, p, s.bytes, 1, NULL) == BAD);
        raw_frame(fd, p, s.bytes, pts(1, s.fps));
    } else {
        CHECK(s.ready && !s.declined);
        unsigned n = c->type == BOUNDED                                 ? 7
                     : c->type == DYNAMIC                               ? 2
                     : (c->type == END_OF_FILE || c->type == DUPLICATE) ? SLOTS + 1
                                                                        : 1;
        for (unsigned i = 1; i <= n; i++) {
            mark(p, s.bytes, i);
            int rc = publish(&s, p, s.bytes, i, NULL);
            if (c->type == END_OF_FILE && i == n)
                CHECK(rc == CLOSED);
            else
                CHECK(!rc);
        }
        if (c->type == RETIRE) {
            s.retired = true;
            mark(p, s.bytes, 2);
            CHECK(publish(&s, p, s.bytes, 2, NULL) == BAD);
            raw_frame(fd, p, s.bytes, pts(2, s.fps));
            CHECK(s.last == 1);
        }
        if (c->type != END_OF_FILE) {
            int rc = drain(&s);
            CHECK(rc == ((c->type == DUPLICATE || c->type == INVALID_RELEASE) ? BAD : 0));
        }
        if (c->type == BOUNDED)
            CHECK(s.high == SLOTS);
    }
    free(p);
    arena_close(&s);
}
static void consume(int fd, const struct scenario *c) {
    if (c->type == DECLINE) {
        uint8_t b[16];
        get(fd, b, 16);
        CHECK(u32(b) == c->w && u32(b + 4) == c->h && u32(b + 8) == c->w && u32(b + 12) == c->h);
        int ro = take_fd(fd);
        struct stat st;
        CHECK(!fstat(ro, &st) && st.st_size == (off_t)(SLOTS * slot_bytes(c->w, c->h)));
        get(fd, b, 16);
        CHECK(u64(b) == c->epoch && u32(b + 8) == slot_bytes(c->w, c->h) && u32(b + 12) == SLOTS);
        CHECK(!close(ro));
        ready(b, 0);
        put(fd, b, 10);
        size_t n = slot_bytes(c->w, c->h);
        uint8_t *p = malloc(n);
        CHECK(p);
        raw_read(fd, p, n, pts(1, c->fps));
        exact(p, n, 1);
        free(p);
        return;
    }
    struct peer r;
    CHECK(!receive_offer(&r, fd, c->fps));
    CHECK(r.w == c->w && r.h == c->h);
    unsigned slots[SLOTS];
    if (c->type == BOUNDED || c->type == END_OF_FILE || c->type == DUPLICATE) {
        for (unsigned i = 0; i < SLOTS; i++)
            slots[i] = frame(&r, i + 1);
        CHECK(held(&r) == SLOTS);
        if (c->type == BOUNDED) {
            for (unsigned i = 0; i < SLOTS; i++)
                exact(view(&r, slots[i]), r.bytes, i + 1);
            quiet(fd);
            uint8_t b[44];
            CHECK(ack_bytes(&r, b, slots[0]) == 22);
            put(fd, b, 11);
            quiet(fd);
            // Even the locally-released slot is immutable until the *complete* RELEASE arrives.
            exact(r.map + slots[0] * r.bytes, r.bytes, 1);
            for (unsigned i = 1; i < SLOTS; i++)
                exact(view(&r, slots[i]), r.bytes, i + 1);
            put(fd, b + 11, 11);
            unsigned s = frame(&r, 5);
            CHECK(s == slots[0]);
            exact(view(&r, s), r.bytes, 5);
            CHECK(ack_bytes(&r, b, slots[1]) == 22 && ack_bytes(&r, b + 22, slots[2]) == 22);
            put(fd, b, sizeof(b));
            unsigned mask = 0;
            for (unsigned i = 6; i <= 7; i++) {
                s = frame(&r, i);
                mask |= 1u << s;
                exact(view(&r, s), r.bytes, i);
            }
            CHECK(mask == ((1u << slots[1]) | (1u << slots[2])));
            exact(view(&r, slots[3]), r.bytes, 4);
            for (unsigned j = 0; j < SLOTS; j++)
                ack(&r, j);
        } else if (c->type == DUPLICATE) {
            ack(&r, slots[0]);
            CHECK(frame(&r, SLOTS + 1) == slots[0]);
            uint8_t b[22];
            release(b, r.epoch, 1, slots[0]);
            put(fd, b, sizeof(b));
        } else {
            CHECK(!shutdown(fd, SHUT_RDWR));
        }
    } else if (c->type == DYNAMIC) {
        CHECK(r.bytes == (size_t)c->w * c->h * 3 / 2);
        slots[0] = frame(&r, 1);
        slots[1] = frame(&r, 2);
        for (unsigned i = 2; i; i--) {
            exact(view(&r, slots[i - 1]), r.bytes, i);
            ack(&r, slots[i - 1]);
        }
    } else if (c->type == RETIRE) {
        unsigned s = frame(&r, 1);
        uint8_t *p = malloc(r.bytes);
        CHECK(p);
        raw_read(fd, p, r.bytes, pts(2, c->fps));
        exact(p, r.bytes, 2);
        free(p);
        exact(view(&r, s), r.bytes, 1);
        ack(&r, s);
    } else {
        unsigned s = frame(&r, 1);
        uint8_t b[22];
        release(b, c->bad_epoch, c->bad_seq, s);
        put(fd, b, sizeof(b));
    }
    arena_close(&r);
}
static int joined(pid_t pid) {
    int status;
    pid_t child;
    do {
        child = waitpid(pid, &status, 0);
    } while (child < 0 && errno == EINTR);
    return child == pid && WIFEXITED(status) && !WEXITSTATUS(status);
}
static void scenario(struct scenario c) {
    int fd[2];
    pair(fd);
    fflush(NULL);
    pid_t producer = fork();
    CHECK(producer >= 0);
    if (!producer) {
        close(fd[1]);
        produce(fd[0], &c);
        close(fd[0]);
        _exit(0);
    }
    close(fd[0]);
    consume(fd[1], &c);
    close(fd[1]);
    CHECK(joined(producer));
}
static void test_dynamic(void) {
    unsigned modes[][3] = {{640, 480, 30},   {1280, 720, 120}, {1920, 1080, 24}, {1920, 1080, 25},
                           {1920, 1080, 60}, {1080, 1920, 30}, {3840, 2160, 24}, {3840, 2160, 30},
                           {3840, 2160, 60}, {4000, 3000, 30}, {3072, 4096, 30}};
    for (unsigned i = 0; i < sizeof(modes) / sizeof(modes[0]); i++)
        scenario((struct scenario){
            .type = DYNAMIC, .w = modes[i][0], .h = modes[i][1], .fps = modes[i][2], .epoch = 1000 + i});
}
static void test_dimensions(void) {
    unsigned modes[][2] = {{0, 1080},
                           {1920, 0},
                           {1279, 720},
                           {1280, 719},
                           {4098, 2},
                           {3200, 3200},
                           {UINT32_MAX - 1, UINT32_MAX - 1}};
    for (unsigned i = 0; i < sizeof(modes) / sizeof(modes[0]); i++) {
        int fd[2];
        pair(fd);
        dims(fd[0], modes[i][0], modes[i][1], 1920, 1080);
        struct peer r;
        CHECK(receive_offer(&r, fd[1], 60) == BAD);
        close(fd[0]);
        close(fd[1]);
    }
}
static void test_still_dimensions(void) {
    int fd[2];
    pair(fd);
    struct peer s, r;
    make_sender(&s, fd[0], 1920, 1080, 60, 920);
    dims(fd[0], 1280, 720, 1920, 1080);
    send_offer(&s);
    CHECK(receive_offer(&r, fd[1], 60) == BAD);
    arena_close(&s);
    close(fd[0]);
    close(fd[1]);
}
static void run_tests(void) {
    test_parser();
    scenario((struct scenario){.type = BOUNDED, .w = 3840, .h = 2160, .fps = 60, .epoch = 31});
    scenario((struct scenario){.type = RETIRE, .w = 3840, .h = 2160, .fps = 60, .epoch = 32});
    test_dynamic();
    test_dimensions();
    test_still_dimensions();
    scenario((struct scenario){.type = DECLINE, .w = 640, .h = 480, .fps = 60, .epoch = 921});
    scenario((struct scenario){.type = END_OF_FILE, .w = 3840, .h = 2160, .fps = 60, .epoch = 33});
    uint64_t bad[][2] = {{33, 1}, {34, 0}, {34, 99}};
    for (unsigned i = 0; i < 3; i++)
        scenario((struct scenario){.type = INVALID_RELEASE,
                                   .w = 3840,
                                   .h = 2160,
                                   .fps = 60,
                                   .epoch = 34,
                                   .bad_epoch = bad[i][0],
                                   .bad_seq = bad[i][1]});
    scenario((struct scenario){.type = DUPLICATE, .w = 3840, .h = 2160, .fps = 60, .epoch = 35});
    puts("camera-v2 wire: all 10 test groups passed, including 11 geometry/cadence cases");
}

// Offline ABBA microbenchmark: shared mailbox only holds measurements. Actual
// frame bytes still travel using the tested transport, never through this mailbox.
struct bench {
    uint64_t end;
    struct timing t[];
};
static int order_time(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}
static void print_stat(const char *label, const struct timing *t, unsigned frames, unsigned field) {
    uint64_t *a = calloc(frames, sizeof(*a));
    CHECK(a);
    for (unsigned i = 0; i < frames; i++)
        a[i] = field == 0 ? t[i].copy : field == 1 ? t[i].write : field == 2 ? t[i].wait : t[i].read;
    qsort(a, frames, sizeof(*a), order_time);
    double median = ((double)a[(frames - 1) / 2] + (double)a[frames / 2]) / 2000000.0;
    printf(" %s p50/p95=%.3f/%.3fms", label, median, a[((size_t)frames * 95 + 99) / 100 - 1] / 1e6);
    free(a);
}
static void benchmark(bool shared, unsigned frames) {
    const unsigned warm = 8, total = warm + frames, w = 3840, h = 2160;
    size_t n = slot_bytes(w, h);
    int fd[2];
    pair(fd);
    size_t z = sizeof(struct bench) + (size_t)total * sizeof(struct timing);
    struct bench *b = mmap(NULL, z, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    CHECK(b != MAP_FAILED);
    fflush(NULL);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        close(fd[1]);
        uint8_t *src = source(n), *staging = NULL;
        struct peer s;
        if (shared) {
            make_sender(&s, fd[0], w, h, 60, 100);
            offer(&s);
            CHECK(s.ready);
        } else {
            staging = malloc(n);
            CHECK(staging);
            dims(fd[0], w, h, w, h);
        }
        for (unsigned i = 0; i < total; i++) {
            uint64_t seq = (uint64_t)i + 1;
            mark(src, n, seq);
            if (shared)
                CHECK(!publish(&s, src, n, seq, b->t + i));
            else {
                uint64_t a = now_ns();
                memcpy(staging, src, n);
                uint64_t c = now_ns();
                raw_frame(fd[0], staging, n, pts(seq, 60));
                b->t[i].copy = c - a;
                b->t[i].write = now_ns() - c;
            }
        }
        if (shared)
            CHECK(!drain(&s));
        b->end = now_ns();
        if (shared)
            arena_close(&s);
        free(src);
        free(staging);
        close(fd[0]);
        _exit(0);
    }
    close(fd[0]);
    struct peer r;
    uint8_t *raw = NULL;
    if (shared)
        CHECK(!receive_offer(&r, fd[1], 60));
    else {
        uint8_t hdr[16];
        get(fd[1], hdr, 16);
        CHECK(u32(hdr) == w && u32(hdr + 4) == h && u32(hdr + 8) == w && u32(hdr + 12) == h);
        raw = malloc(n);
        CHECK(raw);
    }
    uint64_t start = 0;
    for (unsigned i = 0; i < total; i++) {
        uint64_t seq = (uint64_t)i + 1, t = now_ns();
        if (i == warm)
            start = t;
        if (shared) {
            unsigned slot = frame(&r, seq);
            check_mark(view(&r, slot), n, seq);
            ack(&r, slot);
        } else {
            raw_read(fd[1], raw, n, pts(seq, 60));
            check_mark(raw, n, seq);
        }
        b->t[i].read = now_ns() - t;
    }
    uint64_t end = now_ns();
    close(fd[1]);
    CHECK(joined(child));
    if (shared)
        arena_close(&r);
    free(raw);
    if (b->end > end)
        end = b->end;
    printf("%s synthetic=%.1f frames/s", shared ? "shared" : "legacy", frames * 1e9 / (double)(end - start));
    print_stat("ring-copy", b->t + warm, frames, 0);
    print_stat("write", b->t + warm, frames, 1);
    print_stat("ack wait", b->t + warm, frames, 2);
    print_stat("receive+consume", b->t + warm, frames, 3);
    printf(" pixel bytes on wire=%" PRIu64 "\n", shared ? UINT64_C(0) : (uint64_t)frames * n);
    CHECK(!munmap(b, z));
}
static unsigned positive(const char *s, unsigned limit) {
    char *end = NULL;
    errno = 0;
    long n = strtol(s, &end, 10);
    CHECK(!errno && end != s && !*end && n > 0 && (unsigned long)n <= limit);
    return (unsigned)n;
}
int main(int argc, char **argv) {
    bool bench = false;
    unsigned frames = 80;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--bench"))
            bench = true;
        else if (!strcmp(argv[i], "--frames") && i + 1 < argc)
            frames = positive(argv[++i], UINT_MAX - 8u);
        else if (!strcmp(argv[i], "--socket-bytes") && i + 1 < argc)
            socket_bytes = (int)positive(argv[++i], INT_MAX);
        else {
            fprintf(stderr, "usage: camera-v2.sh [--bench] [--frames N] [--socket-bytes N]\n");
            return 2;
        }
    }
    run_tests();
    if (bench) {
        puts("ABBA synthetic transport benchmark; no HAL, Fig, or encoder; not device FPS.");
        benchmark(false, frames);
        benchmark(true, frames);
        benchmark(true, frames);
        benchmark(false, frames);
    }
    return 0;
}
