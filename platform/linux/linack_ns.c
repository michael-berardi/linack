// SPDX-License-Identifier: Apache-2.0
// Linack guest agent: PID 1 of the microVM. Freestanding (no C library), so any clang and ld.lld can build it.
// It loads the kernel modules, mounts image layers and shares, and runs containers in Linux namespaces for the
// host, which talks to it over a virtio socket. Frame: type (1 byte), length (4 bytes, little endian), payload.
//   host to guest: R request, I standard input, E end of input, W window size, K signal
//   guest to host: O standard output, e standard error, T layer tar, S started, M error text, X exit code
// A request is a list of NUL-ended "key=value" texts.
#if defined(LINACK_GUEST)

typedef unsigned char u8; typedef unsigned short u16; typedef unsigned int u32; typedef unsigned long u64; typedef long i64;
#define NULL ((void *)0)
#define PORT 5555
#define FRAME 65536
#define ARENA (64ul << 20)
#define LOG_MAX (16l << 20)

// ---- System calls ----
static inline i64 sc6(i64 n, i64 a, i64 b, i64 c, i64 d, i64 e, i64 f) {
    register i64 x8 __asm__("x8") = n; register i64 x0 __asm__("x0") = a; register i64 x1 __asm__("x1") = b;
    register i64 x2 __asm__("x2") = c; register i64 x3 __asm__("x3") = d; register i64 x4 __asm__("x4") = e;
    register i64 x5 __asm__("x5") = f;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory", "cc");
    return x0;
}
#define SC(n, a, b, c, d, e) sc6(n, (i64)(a), (i64)(b), (i64)(c), (i64)(d), (i64)(e), 0)
#define AT_CWD (-100)
#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 0100
#define O_EXCL 0200
#define O_NOCTTY 0400
#define O_TRUNC 01000
#define O_APPEND 02000
#define O_NONBLOCK 04000
#define O_DIRECTORY 040000
#define O_NOFOLLOW 0100000
#define O_CLOEXEC 02000000
#define O_PATH 010000000
#define NOFOLLOW 0x100
#define EMPTY_PATH 0x1000
#define S_IFMT 0170000
#define S_IFSOCK 0140000
#define S_IFLNK 0120000
#define S_IFREG 0100000
#define S_IFBLK 0060000
#define S_IFDIR 0040000
#define S_IFCHR 0020000
#define S_IFIFO 0010000
#define MS_RDONLY 1
#define MS_NOSUID 2
#define MS_NODEV 4
#define MS_NOEXEC 8
#define MS_BIND 4096
#define MS_MOVE 8192
#define MS_REC 16384
#define MS_PRIVATE (1 << 18)
#define NEWNS 0x20000
#define NEWUTS 0x4000000
#define NEWIPC 0x8000000
#define NEWPID 0x20000000
#define NEWNET 0x40000000
#define ENOENT 2
#define EINTR 4
#define EAGAIN 11
#define EACCES 13
#define EEXIST 17
#define ENOTDIR 20
#define EISDIR 21
#define EPIPE 32
#define SIGKILL 9
#define SIGPIPE 13
#define SIGCHLD 17

struct st { u64 dev, ino; u32 mode, nlink, uid, gid; u64 rdev, pad; i64 size; int blksize, pad2; i64 blocks, atime; u64 atn; i64 mtime; u64 mtn; i64 ctime; u64 ctn; u32 un[2]; };
struct pfd { int fd; short ev, rev; };
struct ts { i64 s, n; };
struct dent { u64 ino; i64 off; u16 len; u8 type; char name[]; };

static i64 openat_(int d, const char *p, int f, int m) { return SC(56, d, p, f, m, 0); }
static i64 open_(const char *p, int f, int m) { return openat_(AT_CWD, p, f | O_CLOEXEC, m); }
static void close_(int fd) { if (fd >= 0) SC(57, fd, 0, 0, 0, 0); }
static i64 read_(int fd, void *b, u64 n) { i64 r; do r = SC(63, fd, b, n, 0, 0); while (r == -EINTR); return r; }
static i64 write_(int fd, const void *b, u64 n) { i64 r; do r = SC(64, fd, b, n, 0, 0); while (r == -EINTR); return r; }
static i64 mkdir_(const char *p, int m) { return SC(34, AT_CWD, p, m, 0, 0); }
static i64 mount_(const char *s, const char *t, const char *fs, u64 fl, const char *o) { return SC(40, s, t, fs, fl, o); }
static i64 statat(int d, const char *p, struct st *s, int fl) { return SC(79, d, p, s, fl, 0); }
static i64 fork_(u64 fl) { return SC(220, fl | SIGCHLD, 0, 0, 0, 0); }
static void __attribute__((noreturn)) exit_(int c) { for (;;) SC(94, c, 0, 0, 0, 0); }
static i64 wait_(i64 pid, int *s, int fl) { i64 r; do r = SC(260, pid, s, fl, 0, 0); while (r == -EINTR); return r; }
static i64 kill_(i64 pid, int s) { return SC(129, pid, s, 0, 0, 0); }
static i64 poll_(struct pfd *p, int n, i64 ms) { struct ts t = {ms / 1000, (ms % 1000) * 1000000}; return SC(73, p, n, ms < 0 ? NULL : &t, 0, 0); }
static i64 unlink_(const char *p) { return SC(35, AT_CWD, p, 0, 0, 0); }
static void sleep_ms(i64 ms) { poll_(NULL, 0, ms); }
static i64 now_s(void) { struct ts t = {0, 0}; SC(113, 0, &t, 0, 0, 0); return t.s; }
static i64 now_ms(void) { struct ts t = {0, 0}; SC(113, 1, &t, 0, 0, 0); return t.s * 1000 + t.n / 1000000; }
static void signal_(int s, u64 h) { u64 a[4] = {h, 0, 0, 0}; SC(134, s, a, 0, 8, 0); }

// ---- Memory and text ----
typedef u64 u64_u __attribute__((aligned(1)));
void *memcpy(void *d, const void *s, u64 n) {
    u8 *a = d; const u8 *b = s;
    while (n >= 32) {
        ((u64_u *)a)[0] = ((const u64_u *)b)[0]; ((u64_u *)a)[1] = ((const u64_u *)b)[1];
        ((u64_u *)a)[2] = ((const u64_u *)b)[2]; ((u64_u *)a)[3] = ((const u64_u *)b)[3];
        a += 32; b += 32; n -= 32;
    }
    while (n >= 8) { *(u64_u *)a = *(const u64_u *)b; a += 8; b += 8; n -= 8; }
    while (n--) *a++ = *b++;
    return d;
}
void *memmove(void *d, const void *s, u64 n) {
    u8 *a = d; const u8 *b = s;
    if (a < b || a >= b + n) return memcpy(d, s, n);
    while (n >= 8) { n -= 8; *(u64_u *)(a + n) = *(const u64_u *)(b + n); }
    while (n--) a[n] = b[n];
    return d;
}
void *memset(void *d, int c, u64 n) {
    u8 *a = d; u64 v = (u8)c; v |= v << 8; v |= v << 16; v |= v << 32;
    while (n >= 32) { ((u64_u *)a)[0] = v; ((u64_u *)a)[1] = v; ((u64_u *)a)[2] = v; ((u64_u *)a)[3] = v; a += 32; n -= 32; }
    while (n >= 8) { *(u64_u *)a = v; a += 8; n -= 8; }
    while (n--) *a++ = (u8)c;
    return d;
}
int memcmp(const void *a, const void *b, u64 n) { const u8 *x = a, *y = b; for (; n; n--, x++, y++) if (*x != *y) return *x - *y; return 0; }
u64 strlen(const char *s) { u64 n = 0; while (s[n]) n++; return n; }
static int eq(const char *a, const char *b) { while (*a && *a == *b) a++, b++; return *a == *b; }
static const char *after(const char *s, const char *pre) { while (*pre) if (*s++ != *pre++) return NULL; return s; }
static char *chr(const char *s, char c) { for (; *s; s++) if (*s == c) return (char *)s; return NULL; }
static char *rchr(const char *s, char c) { char *r = NULL; for (; *s; s++) if (*s == c) r = (char *)s; return r; }
static i64 num(const char *s) { i64 v = 0; int neg = *s == '-'; if (neg) s++; while (*s >= '0' && *s <= '9') v = v * 10 + (*s++ - '0'); return neg ? -v : v; }
static i64 oct(const char *s) { i64 v = 0; while (*s >= '0' && *s <= '7') v = v * 8 + (*s++ - '0'); return v; }

static u8 arena[ARENA] __attribute__((aligned(16)));
// Per-entry scratch grows up; hard-link records needed throughout one archive grow down.
static u64 used, limit = ARENA;
static void fatal(const char *why);
static void *alloc(u64 n) { n = (n + 15) & ~15ul; if (n > limit - used) fatal("the guest agent is out of memory"); void *p = arena + used; used += n; return p; }

static char *put_num(char *p, i64 v) { char t[24]; int n = 0; if (v < 0) { *p++ = '-'; v = -v; } do t[n++] = (char)('0' + v % 10); while (v /= 10); while (n) *p++ = t[--n]; *p = 0; return p; }
// Joins texts up to a final NULL.
static char *cat(const char *a, ...) {
    __builtin_va_list l; u64 n = strlen(a); const char *s;
    __builtin_va_start(l, a); while ((s = __builtin_va_arg(l, const char *))) n += strlen(s); __builtin_va_end(l);
    char *r = alloc(n + 1), *p = r;
    memcpy(p, a, strlen(a)); p += strlen(a);
    __builtin_va_start(l, a); while ((s = __builtin_va_arg(l, const char *))) { memcpy(p, s, strlen(s)); p += strlen(s); } __builtin_va_end(l);
    *p = 0; return r;
}
static char *str(i64 v) { char *p = alloc(24); put_num(p, v); return p; }
static const char *reason(i64 e) {
    if (e < 0) e = -e;
    switch (e) {
    case 1: return "operation not permitted"; case 2: return "no such file or directory"; case 5: return "input/output error";
    case 8: return "exec format error"; case 12: return "out of memory"; case 13: return "permission denied"; case 16: return "device or resource busy";
    case 17: return "file exists"; case 20: return "not a directory"; case 21: return "is a directory"; case 22: return "invalid argument";
    case 28: return "no space left on device"; case 30: return "read-only file system"; case 40: return "too many symbolic links";
    }
    return cat("error ", str(e), NULL);
}
static i64 write_all(int fd, const void *b, u64 n) { const u8 *p = b; while (n) { i64 r = write_(fd, p, n); if (r <= 0) return r ? r : -5; p += r; n -= r; } return 0; }
static i64 read_all(int fd, void *b, u64 n) { u8 *p = b; u64 got = 0; while (got < n) { i64 r = read_(fd, p + got, n - got); if (r < 0) return r; if (!r) break; got += r; } return got; }
static char *slurp(const char *path, u64 max, u64 *len) {
    int fd = (int)open_(path, 0, 0); if (fd < 0) return NULL;
    char *b = alloc(max + 1); i64 n = read_all(fd, b, max); close_(fd);
    if (n < 0) n = 0;
    b[n] = 0; if (len) *len = n; return b;
}
static i64 spill(const char *path, const char *text, u64 n) { int fd = (int)open_(path, O_WRONLY | O_CREAT | O_TRUNC, 0644); if (fd < 0) return fd; i64 r = write_all(fd, text, n); close_(fd); return r; }
static i64 spill_text(const char *path, const char *text) { return spill(path, text, strlen(text)); }
// mkdir -p; follows symbolic links the way the kernel does under the current root.
static i64 mkdirs(const char *path, int mode) {
    char *p = cat(path, NULL); i64 r = 0;
    for (char *s = p + 1;; s++) if (*s == '/' || !*s) { char c = *s; *s = 0; if (*p && !(p[0] == '/' && !p[1])) r = mkdir_(p, mode); *s = c; if (!c) break; }
    struct st st;
    if (r == -EEXIST) r = statat(AT_CWD, path, &st, 0) ? -ENOENT : (st.mode & S_IFMT) == S_IFDIR ? 0 : -ENOTDIR;
    return r;
}

static void say(const char *m) { write_all(2, m, strlen(m)); write_all(2, "\n", 1); }

// ---- Frames ----
static int conn = -1;
static void frame(u8 type, const void *b, u32 n) {
    if (conn < 0) return;
    static u8 out[FRAME + 5];
    while (1) {
        u32 k = n > FRAME ? FRAME : n;
        out[0] = type; memcpy(out + 1, &k, 4); if (k) memcpy(out + 5, b, k);
        if (write_all(conn, out, k + 5) < 0) { close_(conn); conn = -1; return; }
        b = (const u8 *)b + k; n -= k;
        if (!n) return;
    }
}
static void frame_text(u8 type, const char *s) { frame(type, s, (u32)strlen(s)); }
static void frame_exit(int code) { frame('X', &code, 4); }
// Ends after the host has read everything: closing with unread input could discard what is still on its way.
static void __attribute__((noreturn)) leave(void) {
    static u8 b[4096]; struct pfd p = {conn, 1, 0};
    if (conn >= 0) { SC(210, conn, 1, 0, 0, 0); while (poll_(&p, 1, 1000) > 0 && read_(conn, b, sizeof b) > 0) {} }
    exit_(0);
}
static void cleanup_container(void);
static void fatal(const char *why) { cleanup_container(); if (conn >= 0) { frame_text('M', why); frame_exit(125); leave(); } else { write_all(2, "linack: ", 8); write_all(2, why, strlen(why)); write_all(2, "\n", 1); } exit_(125); }

// ---- Tar output ----
static int tar_fd = -1;  // -1: 'T' frames
static u8 *tar_buf; static u32 tar_n;
static void tar_flush(void) { if (tar_n) { if (tar_fd < 0) frame('T', tar_buf, tar_n); else if (write_all(tar_fd, tar_buf, tar_n) < 0) exit_(1); } tar_n = 0; }
static void tar_out(const void *b, u64 n) { const u8 *p = b; while (n) { u32 k = FRAME - tar_n; if (k > n) k = (u32)n; memcpy(tar_buf + tar_n, p, k); tar_n += k; p += k; n -= k; if (tar_n == FRAME) tar_flush(); } }
static void tar_pad(u64 size) { static const u8 zero[512]; if (size & 511) tar_out(zero, 512 - (size & 511)); }
static void put_oct(char *p, int w, u64 v) { p[--w] = 0; while (w) { p[--w] = (char)('0' + (v & 7)); v >>= 3; } }
static void tar_head(const char *name, char type, u32 mode, u32 uid, u32 gid, u64 size, i64 mtime, const char *link, u64 rdev) {
    char h[512]; memset(h, 0, 512);
    u64 n = strlen(name); memcpy(h, name, n > 100 ? 100 : n);
    put_oct(h + 100, 8, mode & 07777); put_oct(h + 108, 8, uid & 07777777); put_oct(h + 116, 8, gid & 07777777);
    put_oct(h + 124, 12, size & 077777777777ul); put_oct(h + 136, 12, mtime < 0 ? 0 : (u64)mtime);
    memset(h + 148, ' ', 8); h[156] = type;
    n = strlen(link); memcpy(h + 157, link, n > 100 ? 100 : n);
    memcpy(h + 257, "ustar\00000", 8);
    put_oct(h + 329, 8, (rdev >> 8) & 0xfff); put_oct(h + 337, 8, (rdev & 0xff) | ((rdev >> 12) & 0xfff00));
    u32 sum = 0; for (int i = 0; i < 512; i++) sum += (u8)h[i];
    put_oct(h + 148, 7, sum); h[155] = ' ';
    tar_out(h, 512);
}
static u8 *pax; static u64 pax_n;
static void pax_add(const char *key, const void *v, u64 n) {
    u64 body = strlen(key) + n + 3, len = body + 1, was = 0;  // length, blank, key, '=', value, newline
    while (len != was) { was = len; char t[24]; len = body + (put_num(t, (i64)was) - t); }
    if (pax_n + len > FRAME * 4) fatal("the extended attributes of a file are too large");
    char *p = put_num((char *)pax + pax_n, (i64)len); *p++ = ' '; memcpy(p, key, strlen(key)); p += strlen(key); *p++ = '='; memcpy(p, v, n); p[n] = '\n';
    pax_n += len;
}
struct seen { u64 dev, ino, dst_dev, dst_ino; const char *path; struct seen *next; };
static struct seen *seen_list[1024];
static struct seen *remember_link(const char *path) {
    u64 len = strlen(path) + 1, bytes = (sizeof(struct seen) + len + 15) & ~15ul;
    if (bytes > limit - used) fatal("too many hard links in the archive");
    limit -= bytes;
    struct seen *entry = (struct seen *)(arena + limit);
    memcpy(entry + 1, path, len);
    entry->path = (const char *)(entry + 1);
    return entry;
}

// Writes what `dir`/`name` is under the archive name `as`. `layer`: overlay marks become the whiteouts of an image layer.
// Reopen parents relative to a pinned root, without following symlinks.
// A directory entry cookie is not a byte offset. Keep the unread part of
// each getdents block and the post-block cookie while visiting a child.
static int diff_base=-1;
static int tar_entry(int dir,const char *name,const char *as,int layer);
static void tar_children(int root,const char *prefix,int layer) {
    struct level {struct level *up; u64 mark; i64 size,at,next; const char *path; char buf[4096];};
    u64 start=used;
    struct level *level=alloc(sizeof *level); int fd=root;
    level->path="";level->up=NULL;level->at=level->size=0;
    for (;;) {
        if (level->at==level->size) {
            level->size=SC(61,fd,level->buf,sizeof level->buf,0,0);level->at=0;
            if (level->size<0) fatal("cannot read archive directory");
            if (!level->size) {
                if (!level->up) break;
                close_(fd);used=level->mark;level=level->up;fd=root;
                if (level->up) {
                    u64 how[3]={O_DIRECTORY|O_CLOEXEC,0,12};
                    fd=SC(437,root,level->path,how,24,0);
                    if (fd<0 || SC(62,fd,level->next,0,0,0)<0) fatal("archive directory changed");
                }
                continue;
            }
            level->next=SC(62,fd,0,1,0,0);
        }
        struct dent *d=(void *)(level->buf+level->at);level->at+=d->len;
        if (eq(d->name,".") || eq(d->name,"..")) continue;
        u64 mark=used;
        char *path=*level->path ? cat(level->path,"/",d->name,NULL) : cat(d->name,NULL);
        const char *sub=*prefix ? cat(prefix,"/",path,NULL) : path;
        u64 scratch=used;
        int child=-1;
        if (!layer || !(eq(sub,"etc/resolv.conf") || eq(sub,"etc/hosts") || eq(sub,"etc/hostname"))) child=tar_entry(fd,d->name,sub,layer);
        if (child<0) {used=mark;continue;}
        if (fd!=root) close_(fd);
        fd=child; used=scratch;
        struct level *down=alloc(sizeof *down);
        down->up=level;down->path=path;down->mark=mark;down->at=down->size=0;level=down;
    }
    used=start;
}
static void tar_node(int dir,const char *name,const char *as,int layer) {
    int fd=tar_entry(dir,name,as,layer);
    if (fd>=0) {tar_children(fd,as,layer);close_(fd);}
}
static int tar_entry(int dir,const char *name,const char *as,int layer) {
    struct st s; i64 r = statat(dir, name, &s, NOFOLLOW);
    if (r < 0) fatal(cat("cannot read ", as, ": ", reason(r), NULL));
    u32 kind = s.mode & S_IFMT;
    if (diff_base>=0) {
        u64 how[3]={O_PATH|O_CLOEXEC|O_NOFOLLOW,0,12};
        int before=SC(437,diff_base,as,how,24,0);
        int deleted=kind==S_IFCHR && !s.rdev;
        if (!deleted || before>=0) {
            char *row=cat(deleted?"D /":before>=0?"C /":"A /",as,NULL);
            frame('O',row,strlen(row)+1);
        }
        close_(before);
        return kind==S_IFDIR ? (int)SC(56,dir,name,O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC,0,0) : -1;
    }
    if (kind == S_IFSOCK) return -1;
    if (layer && kind == S_IFCHR && s.rdev == 0) {
        const char *cut = rchr(as, '/'); char *w;
        if (cut) { char *base = cat(as, NULL); base[cut - as] = 0; w = cat(base, "/.wh.", cut + 1, NULL); } else w = cat(".wh.", as, NULL);
        if (strlen(w) > 100) { pax_n = 0; pax_add("path", w, strlen(w)); tar_head("pax", 'x', 0644, 0, 0, pax_n, 0, "", 0); tar_out(pax, pax_n); tar_pad(pax_n); }
        tar_head(w, '0', 0, 0, 0, 0, s.mtime, "", 0); return -1;
    }
    char *link = ""; char type = '0'; int opaque = 0;
    if (kind == S_IFLNK) { link = alloc(4097); i64 n = SC(78, dir, name, link, 4096, 0); link[n < 0 ? 0 : n] = 0; type = '2'; }
    else if (kind == S_IFDIR) type = '5'; else if (kind == S_IFCHR) type = '3'; else if (kind == S_IFBLK) type = '4'; else if (kind == S_IFIFO) type = '6';
    if (kind != S_IFDIR && s.nlink > 1) {
        struct seen **b = &seen_list[(s.ino ^ s.dev) & 1023], *x = *b;
        while (x && (x->ino != s.ino || x->dev != s.dev)) x = x->next;
        if (x) { type = '1'; link = (char *)x->path; }
        else { x = remember_link(as); x->dev = s.dev; x->ino = s.ino; x->next = *b; *b = x; }
    }
    int fd = -1;
    if (type == '0' || type == '5') { fd = (int)openat_(dir, name, O_CLOEXEC | O_NOFOLLOW | (type == '5' ? O_DIRECTORY : 0), 0); if (fd < 0) fatal(cat("cannot open ", as, ": ", reason(fd), NULL)); }
    char *shown = type == '5' ? cat(as, "/", NULL) : (char *)as;
    pax_n = 0;
    if (strlen(shown) > 100) pax_add("path", shown, strlen(shown));
    if (strlen(link) > 100) pax_add("linkpath", link, strlen(link));
    if (s.uid > 07777777) { char *t = str(s.uid); pax_add("uid", t, strlen(t)); }
    if (s.gid > 07777777) { char *t = str(s.gid); pax_add("gid", t, strlen(t)); }
    if (type == '0' && s.size > 077777777777l) { char *t = str(s.size); pax_add("size", t, strlen(t)); }
    if (type != '1') {
        // Through /proc, because a link itself cannot be opened for its attributes.
        char *at = cat("/proc/self/fd/", str(dir), "/", name, NULL), *names = alloc(4096), *value = alloc(65536);
        i64 n = SC(12, at, names, 4096, 0, 0);
        for (i64 i = 0; i < n; i += (i64)strlen(names + i) + 1) {
            const char *k = names + i;
            i64 v = SC(9, at, k, value, 65536, 0); if (v < 0) continue;
            if (after(k, "trusted.overlay.")) { if (eq(k, "trusted.overlay.opaque") && v == 1 && value[0] == 'y') opaque = 1; continue; }
            pax_add(cat("SCHILY.xattr.", k, NULL), value, v);
        }
    }
    if (pax_n) { tar_head("pax", 'x', 0644, 0, 0, pax_n, 0, "", 0); tar_out(pax, pax_n); tar_pad(pax_n); }
    tar_head(shown, type, s.mode, s.uid, s.gid, type == '0' ? (u64)s.size : 0, s.mtime, link, kind == S_IFCHR || kind == S_IFBLK ? s.rdev : 0);
    if (type == '0') {
        i64 left = s.size; static u8 b[FRAME];
        while (left > 0) { i64 n = read_(fd, b, left > FRAME ? FRAME : left); if (n <= 0) fatal(cat(as, " changed while it was read", NULL)); tar_out(b, n); left -= n; }
        tar_pad(s.size);
    }
    if (type == '5') {
        if (layer && opaque) {
            char *opq = cat(as, "/.wh..wh..opq", NULL);
            if (strlen(opq) > 100) { pax_n = 0; pax_add("path", opq, strlen(opq)); tar_head("pax", 'x', 0644, 0, 0, pax_n, 0, "", 0); tar_out(pax, pax_n); tar_pad(pax_n); }
            tar_head(opq, '0', 0, 0, 0, 0, s.mtime, "", 0);
        }
        return fd;
    }
    close_(fd); return -1;
}
static void tar_begin(int fd) { tar_fd = fd; tar_buf = alloc(FRAME); pax = alloc(FRAME * 4 + 64); tar_n = 0; }
static void tar_end(void) { static const u8 zero[1024]; tar_out(zero, 1024); tar_flush(); limit = ARENA; memset(seen_list, 0, sizeof seen_list); }

// ---- Tar input, for files copied into a container. Names are relative to the folder `dir`. ----
static int all_zero(const void *p, u64 n) { const u8 *b = p; for (u64 i = 0; i < n; i++) if (b[i]) return 0; return 1; }
static void check_rel_path(const char *n) {
    for (const char *p = n; p; p = chr(p, '/') ? chr(p, '/') + 1 : NULL)
        if (p[0] == '.' && p[1] == '.' && (!p[2] || p[2] == '/')) fatal("the archive names a file outside of its folder");
}
// Walks parent directories of `path` below `root` with O_NOFOLLOW so symlinks cannot escape `root`.
// Returns an open fd for the parent directory (caller closes if != root), and writes the leaf name to `*base`.
static int walk_parent_nofollow(int root, const char *path, int create, const char **base) {
    char *copy = cat(path, NULL);
    int cur = root;
    char *p = copy;
    for (;;) {
        while (*p == '/') p++;
        char *slash = chr(p, '/');
        if (!slash) { *base = p; return cur; }
        *slash = 0;
        if (*p && !eq(p, ".")) {
            if (eq(p, "..")) { if (cur != root) close_(cur); fatal("the archive names a file outside of its folder"); }
            if (create) SC(34, cur, p, 0755, 0, 0);
            int next = (int)openat_(cur, p, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0);
            if (cur != root) close_(cur);
            if (next < 0) return next;
            cur = next;
        }
        p = slash + 1;
    }
}
static void parse_pax_in(const char *buf, i64 len, char **path, char **link, i64 *psize) {
    i64 at = 0;
    while (at < len) {
        i64 rec = 0, i = at;
        while (i < len && buf[i] >= '0' && buf[i] <= '9') rec = rec * 10 + (buf[i++] - '0');
        if (rec <= 0 || i >= len || buf[i] != ' ' || at + rec > len) break;
        const char *kv = buf + i + 1, *end = buf + at + rec;
        if (end > kv && end[-1] == '\n') end--;
        const char *eqp = kv; while (eqp < end && *eqp != '=') eqp++;
        if (eqp < end) {
            u64 kl = (u64)(eqp - kv), vl = (u64)(end - (eqp + 1));
            const char *v = eqp + 1;
            if (kl == 4 && !memcmp(kv, "path", 4)) { char *c = alloc(vl + 1); memcpy(c, v, vl); c[vl] = 0; *path = c; }
            else if (kl == 8 && !memcmp(kv, "linkpath", 8)) { char *c = alloc(vl + 1); memcpy(c, v, vl); c[vl] = 0; *link = c; }
            else if (kl == 4 && !memcmp(kv, "size", 4)) { char *c = alloc(vl + 1); memcpy(c, v, vl); c[vl] = 0; *psize = num(c); }
        }
        at += rec;
    }
}
static void tar_in(int in_fd, int dir) {
    char h[512], *name = NULL, *link = NULL, *gname = NULL, *glink = NULL;
    i64 psize = -1, gsize = -1;
    static u8 b[FRAME];
    u64 entry_mark = used;
    while (read_all(in_fd, h, 512) == 512) {
        if (all_zero(h, 512)) break;
        i64 size = oct(h + 124); char type = h[156];
        if (type == 'L' || type == 'K' || type == 'x' || type == 'g') {
            if (size < 0 || size > (4l << 20)) fatal("a header of the archive is too large");
            i64 padded = (size + 511) & ~511l;
            char *tmp = alloc((u64)padded + 1);
            if (read_all(in_fd, tmp, (u64)padded) != padded) fatal("the archive ended early");
            tmp[size] = 0;
            if (type == 'L') name = tmp;
            else if (type == 'K') link = tmp;
            else if (type == 'x') parse_pax_in(tmp, size, &name, &link, &psize);
            else if (type == 'g') { parse_pax_in(tmp, size, &gname, &glink, &gsize); entry_mark = used; }
            continue;
        }
        if (psize >= 0) size = psize; else if (gsize >= 0) size = gsize;
        char *n = name ? name : gname;
        if (!n) {
            char nm[101]; memcpy(nm, h, 100); nm[100] = 0;
            if (!memcmp(h + 257, "ustar", 5) && h[345]) {
                char pre[156]; memcpy(pre, h + 345, 155); pre[155] = 0;
                n = cat(pre, "/", nm, NULL);
            } else n = cat(nm, NULL);
        }
        char *lnk = link ? link : glink;
        name = NULL; link = NULL; psize = -1;
        while (*n == '/') n++;
        check_rel_path(n);
        u64 l = strlen(n); while (l > 1 && n[l - 1] == '/') n[--l] = 0;
        u32 mode = (u32)oct(h + 100); i64 r = 0;
        if (!*n || eq(n, ".")) {
            for (i64 left = (size + 511) & ~511l; left > 0;) { i64 k = read_all(in_fd, b, (u64)(left > FRAME ? FRAME : left)); if (k <= 0) fatal("the archive ended early"); left -= k; }
            used = entry_mark; continue;
        }
        const char *leaf = NULL;
        int pfd = walk_parent_nofollow(dir, n, 1, &leaf);
        if (pfd < 0) r = pfd;
        else if (type == '5') {
            r = SC(34, pfd, leaf, mode, 0, 0); if (r == -EEXIST) r = 0; else if (r == 0) SC(53, pfd, leaf, mode, 0, 0);
        } else if (type == '2') {
            char t[101]; memcpy(t, h + 157, 100); t[100] = 0;
            SC(35, pfd, leaf, 0, 0, 0); r = SC(36, lnk ? lnk : t, pfd, leaf, 0, 0);
        } else if (type == '1') {
            char t[101]; memcpy(t, h + 157, 100); t[100] = 0;
            const char *tgt = lnk ? lnk : t;
            while (*tgt == '/') tgt++;
            check_rel_path(tgt);
            const char *tleaf = NULL;
            int tpfd = walk_parent_nofollow(dir, tgt, 0, &tleaf);
            if (tpfd < 0) r = tpfd;
            else {
                SC(35, pfd, leaf, 0, 0, 0);
                r = SC(37, tpfd, tleaf, pfd, leaf, 0);
                if (tpfd != dir) close_(tpfd);
            }
        } else {
            SC(35, pfd, leaf, 0, 0, 0);
            int fd = (int)openat_(pfd, leaf, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode); r = fd < 0 ? fd : 0;
            for (i64 left = (size + 511) & ~511l, data = size; left > 0;) {
                i64 k = read_all(in_fd, b, (u64)(left > FRAME ? FRAME : left)); if (k <= 0) fatal("the archive ended early");
                i64 w = data > k ? k : data; if (w > 0 && r == 0) r = write_all(fd, b, (u64)w);
                data -= w; left -= k;
            }
            if (fd >= 0) { SC(52, fd, mode, 0, 0, 0); close_(fd); }
        }
        if (pfd >= 0 && pfd != dir) close_(pfd);
        if (r < 0) { write_all(2, "linack: ", 8); char *m = cat("cannot write ", n, ": ", reason(r), "\n", NULL); write_all(2, m, strlen(m)); exit_(1); }
        used = entry_mark;
    }
}

// ---- Copying for COPY ----
static u32 own_uid, own_gid; static const char *own_mode;
static const char *patterns[64], *source_prefix; static int npatterns;
static int match(const char *,const char *);
static int excluded(const char *path,const char *name) {
    if (!npatterns) return 0;
    const char *rel=after(path,source_prefix); if (!rel) rel=path;
    while (*rel=='/') rel++;
    for (int i=0;i<npatterns;i++) {
        const char *p=patterns[i]; while (*p=='/') p++;
        if (match(p,rel) || (!chr(p,'/') && match(p,name)) || (after(p,"**/") && match(p+3,name))) return 1;
    }
    return 0;
}
static void __attribute__((noreturn)) stop(const char *m) { say(cat("linack: ", m, NULL)); exit_(1); }
static u32 copy_mode(u32 orig) {
    u32 mode=orig&07777;
    if (!own_mode) return mode;
    if (*own_mode>='0' && *own_mode<='7') return oct(own_mode);
    for (const char *p=own_mode; *p;) {
        u32 who=0;
        while (*p && chr("ugoa",*p)) {who |= *p=='u'?04700:*p=='g'?02070:*p=='o'?01007:07777;p++;}
        if (!who) who=07777;
        if (!*p || !chr("+-=",*p)) stop("invalid symbolic chmod");
        do {
            char op=*p++;u32 bits=0;
            while (*p && !chr(",+-=",*p)) {
                switch (*p++) {
                case 'r':bits|=0444;break;case 'w':bits|=0222;break;case 'x':bits|=0111;break;
                case 'X':if ((orig&S_IFMT)==S_IFDIR || (mode&0111)) bits|=0111;break;
                case 's':bits|=06000;break;case 't':bits|=01000;break;
                case 'u':bits|=((mode>>6)&7)*0111;break;case 'g':bits|=((mode>>3)&7)*0111;break;case 'o':bits|=(mode&7)*0111;break;
                default:stop("invalid symbolic chmod");
                }
            }
            bits&=who;
            mode=op=='='?(mode&~who)|bits:op=='+'?mode|bits:mode&~bits;
        } while (*p && *p!=',');
        if (*p) p++;
    }
    return mode;
}
static void copy_node(int from, const char *name, int to, const char *as,const char *path);
// Preserve application attributes only. Never import kernel-owned
// overlay markers, security labels, capabilities or trusted attributes.
static void copy_attrs(int src,int dst) {
    static char names[65536],value[65536];
    i64 n=SC(13,src,names,sizeof names,0,0);
    if (n<0 && n!=-95) stop("cannot list source attributes");
    for (i64 i=0;i<n;i+=strlen(names+i)+1) {
        char *key=names+i;
        if (!after(key,"user.") || after(key,"user.overlay.")) continue;
        i64 size=SC(10,src,key,value,sizeof value,0);
        if (size<0 || SC(7,dst,key,value,size,0)) stop("cannot copy user attribute");
    }
}
static void copy_children(int from, int to,const char *path) {
    char *buf = alloc(4096); i64 n;
    while ((n = SC(61, from, buf, 4096, 0, 0)) > 0)
        for (i64 at = 0; at < n;) { struct dent *d = (struct dent *)(buf + at); at += d->len; if (!eq(d->name, ".") && !eq(d->name, "..")) {u64 mark=used;copy_node(from,d->name,to,d->name,cat(path,"/",d->name,NULL));used=mark;} }
    if (n < 0) stop(cat("cannot read a source folder: ", reason(n), NULL));
}
static void copy_node(int from, const char *name, int to, const char *as,const char *path) {
    if (excluded(path,name)) return;
    u64 mark = used; struct st s, t; i64 r = statat(from, name, &s, NOFOLLOW); if (r < 0) stop(cat(name, ": ", reason(r), NULL));
    u32 kind = s.mode & S_IFMT, mode = copy_mode(s.mode);
    struct ts times[2] = {{s.mtime, 0}, {s.mtime, 0}};
    if (kind == S_IFDIR) {
        r = SC(34, to, as, mode, 0, 0); if (r < 0 && r != -EEXIST) stop(cat("cannot make ", as, ": ", reason(r), NULL));
        int f = (int)openat_(from, name, O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0), g = (int)openat_(to, as, O_DIRECTORY | O_CLOEXEC, 0);
        if (f < 0 || g < 0) stop(cat("cannot open ", as, ": ", reason(f < 0 ? f : g), NULL));
        if (r == 0) { SC(55, g, own_uid, own_gid, 0, 0); SC(52, g, mode, 0, 0, 0); }
        copy_attrs(f,g);copy_children(f, g,path); if (r == 0) SC(88, g, NULL, times, 0, 0);
        close_(f); close_(g);
    } else {
        if (statat(to, as, &t, NOFOLLOW) == 0) { if ((t.mode & S_IFMT) == S_IFDIR) stop(cat("cannot replace the folder ", as, " with a file", NULL)); SC(35, to, as, 0, 0, 0); }
        if (kind == S_IFLNK) { char *l = alloc(4097); i64 n = SC(78, from, name, l, 4096, 0); l[n < 0 ? 0 : n] = 0; r = SC(36, l, to, as, 0, 0); }
        else if (kind == S_IFREG) {
            struct seen **bucket=&seen_list[(s.ino^s.dev)&1023];
            if (s.nlink>1) for (struct seen *x=*bucket;x;x=x->next) {
                if (x->ino!=s.ino || x->dev!=s.dev) continue;
                if (!statat(AT_CWD,x->path,&t,NOFOLLOW) && t.ino==x->dst_ino && t.dev==x->dst_dev) {
                    if (SC(37,AT_CWD,x->path,to,as,0)) stop("cannot preserve COPY hard link");
                    used=mark;return;
                }
            }
            int f = (int)openat_(from, name, O_CLOEXEC | O_NOFOLLOW, 0), g = (int)openat_(to, as, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
            if (f < 0 || g < 0) stop(cat("cannot copy ", as, ": ", reason(f < 0 ? f : g), NULL));
            static u8 b[FRAME]; i64 n; r = 0;
            while ((n = read_(f, b, FRAME)) > 0 && (r = write_all(g, b, n)) == 0) {}
            if (n < 0) r = n;
            copy_attrs(f,g);
            if (s.nlink>1 && !statat(g,"",&t,EMPTY_PATH)) {
                struct seen *x=remember_link(path);
                x->dev=s.dev;x->ino=s.ino;x->dst_dev=t.dev;x->dst_ino=t.ino;x->next=*bucket;*bucket=x;
            }
            SC(55, g, own_uid, own_gid, 0, 0); SC(52, g, mode, 0, 0, 0); SC(88, g, NULL, times, 0, 0);
            close_(f); close_(g);
        } else r = SC(33, to, as, s.mode, s.rdev, 0);
        if (r < 0) stop(cat("cannot copy ", as, ": ", reason(r), NULL));
        if (kind != S_IFREG) SC(54, to, as, own_uid, own_gid, NOFOLLOW);
    }
    used = mark;
}
static int match(const char *p, const char *s) {
    const char *sp = NULL, *ss = NULL;
    while (*s) {
        if (*p == '*') { while (*p == '*') p++; sp = p; ss = s; continue; }
        if (*p == '[') {
            const char *q = p + 1; int no = (*q == '^' || *q == '!'), hit = 0; q += no;
            for (; *q && *q != ']'; q++) {
                if (q[1] == '-' && q[2] && q[2] != ']') { if (*s >= q[0] && *s <= q[2]) hit = 1; q += 2; }
                else if (*q == *s) hit = 1;
            }
            if (*q == ']' && hit != no) { p = q + 1; s++; continue; }
        } else if (*p == '?' || *p == *s) { p++; s++; continue; }
        if (sp) { p = sp; s = ++ss; continue; }
        return 0;
    }
    while (*p == '*') p++;
    return !*p;
}
static i64 mkdirs_own(const char *path, int mode, int chown_new, u32 uid, u32 gid) {
    char *p = cat(path, NULL); i64 r = 0;
    for (char *s = p + 1;; s++) if (*s == '/' || !*s) {
        char c = *s; *s = 0;
        if (*p && !(p[0] == '/' && !p[1])) {
            r = mkdir_(p, mode);
            if (r == 0 && chown_new) SC(54, AT_CWD, p, uid, gid, NOFOLLOW);
        }
        *s = c; if (!c) break;
    }
    struct st st;
    if (r == -EEXIST) r = statat(AT_CWD, path, &st, 0) ? -ENOENT : (st.mode & S_IFMT) == S_IFDIR ? 0 : -ENOTDIR;
    return r;
}
// Opens `path` below the folder `root`, where also absolute links stay inside.
static int open_in(int root, const char *path, int flags) { u64 how[3] = {(u64)(flags | O_CLOEXEC), 0, 0x10}; return (int)SC(437, root, path, how, 24, 0); }

// ---- Requests ----
#define MAX_ITEMS 4096
struct req {
    const char *peer, *caps, *rlimits, *parents, *input, *execid, *interval, *timeout, *period, *retries, *maxretry;
    const char *probe[256]; int nprobe;
    const char *credit, *dns, *since, *networks, *aliases, *hosts, *meta, *policy, *sig, *grace, *tail;
    const char *init, *readonly, *memory, *quota, *pids, *follow, *timestamps, *udp;
    const char *tmpfs[64], *binds[64], *secrets[64]; int ntmp, nbind, nsecret, groups[65], ngroups;
    const char *op, *name, *cwd, *user, *internal, *net, *host, *info, *own, *mode, *dst;
    const char *layers[256], *from[256], *vols[64], *src[1024], *args[MAX_ITEMS], *env[MAX_ITEMS];
    int nl, nf, nv, ns, na, ne, tty, detach, keep, export, loose, priv; int rows, cols, port; i64 time;
};
static struct req q;
static void set_env(const char *kv) {
    const char *e = chr(kv, '='); if (!e) return;
    for (int i = 0; i < q.ne; i++) if (!memcmp(q.env[i], kv, e - kv + 1)) { q.env[i] = kv; return; }
    if (q.ne < MAX_ITEMS - 2) q.env[q.ne++] = kv;
}
static const char *get_env(const char *key) { for (int i = 0; i < q.ne; i++) { const char *v = after(q.env[i], key); if (v && *v == '=') return v + 1; } return NULL; }
static void parse(char *b, u64 n) {
    for (u64 at = 0; at < n; at += strlen(b + at) + 1) {
        char *k = b + at, *v = chr(k, '='); if (!v) continue;
        *v++ = 0; at += strlen(k) + 1;
#define TEXT(f) else if (eq(k, #f)) q.f = v
#define LIST(key, f, c, max) else if (eq(k, key)) { if (q.c >= (max)) fatal("the request has too many entries: " key); q.f[q.c++] = v; }
        if (0) {} TEXT(op); TEXT(name); TEXT(cwd); TEXT(user); TEXT(internal); TEXT(net); TEXT(host); TEXT(info); TEXT(own); TEXT(mode); TEXT(dst);
        TEXT(peer); TEXT(caps); TEXT(rlimits); TEXT(parents); TEXT(input); TEXT(execid); TEXT(interval); TEXT(timeout); TEXT(period); TEXT(retries); TEXT(maxretry);
        else if (eq(k,"exclude")) {if (npatterns>=64) fatal("too many COPY exclusions");patterns[npatterns++]=v;}
        LIST("probe",probe,nprobe,256)
        TEXT(credit); TEXT(dns); TEXT(since); TEXT(networks); TEXT(aliases); TEXT(hosts); TEXT(meta); TEXT(policy); TEXT(sig); TEXT(grace); TEXT(tail);
        TEXT(init); TEXT(readonly); TEXT(memory); TEXT(quota); TEXT(pids); TEXT(follow); TEXT(timestamps); TEXT(udp);
        else if (eq(k, "group")) { if (q.ngroups == 64) fatal("too many mount sources"); q.groups[q.ngroups++] = q.nf; }
        LIST("secret", secrets, nsecret, 64)
        LIST("tmpfs", tmpfs, ntmp, 64) LIST("bind", binds, nbind, 64)
        LIST("layer", layers, nl, 256) LIST("from", from, nf, 256) LIST("vol", vols, nv, 64) LIST("src", src, ns, 1024) LIST("arg", args, na, MAX_ITEMS - 1)
        else if (eq(k, "env")) set_env(v);
        else if (eq(k, "tty")) q.tty = 1; else if (eq(k, "detach")) q.detach = 1; else if (eq(k, "keep")) q.keep = 1; else if (eq(k, "export")) q.export = 1; else if (eq(k, "loose")) q.loose = 1; else if (eq(k, "priv")) q.priv = 1;
        else if (eq(k, "rows")) q.rows = (int)num(v); else if (eq(k, "cols")) q.cols = (int)num(v); else if (eq(k, "time")) q.time = num(v); else if (eq(k, "port")) q.port = (int)num(v);
    }
}
static int plain_name(const char *s) { if (!*s || *s == '.') return 0; for (; *s; s++) if (!((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z') || (*s >= '0' && *s <= '9') || *s == '-' || *s == '_' || *s == '.')) return 0; return 1; }

// ---- Layers ----
struct loop_info { u64 dev, ino, rdev, off, limit; u32 number, enc, keylen, flags; u8 name[64], crypt[64], key[32]; u64 init[2]; };
struct loop_config { u32 fd, block; struct loop_info info; u64 res[8]; };
static const char *mount_layer(const char *id) {
    if (!plain_name(id)) fatal("a layer has a bad name");
    char *at = cat("/run/l/", id, NULL); struct st s;
    struct st parent; statat(AT_CWD,"/run/l",&parent,0);
    if (statat(AT_CWD, at, &s, 0) == 0 && s.dev!=parent.dev) return at;
    int back = (int)open_(cat("/run/store/", id, ".sqfs", NULL), 0, 0);
    if (back < 0) fatal(cat("layer ", id, " is not in the store: ", reason(back), NULL));
    int ctl = (int)open_("/dev/loop-control", O_RDWR, 0); i64 r = ctl;
    for (int tries = 0; tries < 64 && ctl >= 0; tries++) {
        i64 n = SC(29, ctl, 0x4C82, 0, 0, 0); if (n < 0) { r = n; break; }
        char *dev = cat("/dev/loop", str(n), NULL); int fd = (int)open_(dev, 0, 0);
        if (fd < 0) { r = fd; sleep_ms(1); continue; }
        static struct loop_config c; memset(&c, 0, sizeof c); c.fd = (u32)back; c.block = 4096; c.info.flags = 1 | 4;
        r = SC(29, fd, 0x4C0A, &c, 0, 0);
        if (r == -16) { close_(fd); continue; }
        if (r == 0) { char *tmp = cat(at, ".tmp", NULL); mkdir_(tmp, 0755); r = mount_(dev, tmp, "squashfs", MS_RDONLY, NULL); if (r == 0) { mkdir_(at, 0755); r = mount_(tmp, at, NULL, MS_MOVE, NULL); } SC(35, AT_CWD, tmp, 0x200, 0, 0); }
        close_(fd); break;
    }
    close_(ctl); close_(back);
    if (r < 0) { SC(35, AT_CWD, at, 0x200, 0, 0); fatal(cat("cannot mount layer ", id, ": ", reason(r), NULL)); }
    return at;
}
static void lock_run(const char *file, int *fd) { *fd = (int)open_(file, O_RDWR | O_CREAT, 0600); SC(32, *fd, 2, 0, 0, 0); }
static int layer_gate;
static void trim_layers(void) {
    int gate,lock;lock_run("/run/layer-gate",&gate); lock_run("/run/layers.lock",&lock);
    if (gate<0 || lock<0) fatal("cannot lock mount cache");
    int d=open_("/run/l",O_DIRECTORY,0); char buf[8192]; i64 n;
    u64 mark=used;
    while (d>=0 && (n=SC(61,d,buf,sizeof buf,0,0))>0) for (int i=0;i<n;) {
        struct dent *e=(void *)(buf+i);i+=e->len;
        if (!plain_name(e->name)) continue;
        used=mark;
        // Leave the empty mount point: a private namespace may still be
        // using the mount attached to that dentry.
        SC(39,cat("/run/l/",e->name,NULL),2,0,0,0);
    }
    close_(d);close_(lock);close_(gate);frame_exit(0);leave();
}
static void mount_layers(void) {
    layer_gate=open_("/run/layer-gate",O_RDWR|O_CREAT,0600);
    if (layer_gate<0 || SC(32,layer_gate,1,0,0,0)) fatal("cannot lock layer cache");
    int l=-1; struct st st,dir; statat(AT_CWD,"/run/l",&dir,0);
    for (int i=0; i<q.nl+q.nf; i++) {
        const char *id=i<q.nl ? q.layers[i] : q.from[i-q.nl];
        if (!plain_name(id)) fatal("bad layer");
        if (statat(AT_CWD,cat("/run/l/",id,NULL),&st,0) || st.dev==dir.dev) { lock_run("/run/layers.lock",&l); break; }
    }
    if (l<0) {
        for (int i=0; i<q.nl; i++) q.layers[i]=cat("/run/l/",q.layers[i],NULL);
        for (int i=0; i<q.nf; i++) q.from[i]=cat("/run/l/",q.from[i],NULL);
        return;
    }
    for (int i = 0; i < q.nl; i++) q.layers[i] = mount_layer(q.layers[i]);
    for (int i = 0; i < q.nf; i++) q.from[i] = mount_layer(q.from[i]);
    close_(l);
}
// Lower layers are listed top first; requests list them bottom first.
static char *lower_of(const char **v, int n) {
    // Legacy mount(2) takes a single page. Short aliases live only in this
    // private mount namespace, and overlayfs pins its resolved lowers.
    int compact=n>40;
    if (compact && mount_("tmpfs","/mnt","tmpfs",0,"mode=700")) fatal("cannot alias layers");
    char *r="lowerdir=";
    for (int i=n-1; i>=0; --i) {
        const char *path=v[i];
        if (compact) {
            char *at=cat("/mnt/",str(i),NULL);
            if (mkdir_(at,0700) || mount_(path,at,NULL,MS_BIND,NULL)) fatal("cannot alias layer");
            path=at;
        }
        r=cat(r,path,i ? ":" : "",NULL);
    }
    return r;
}

// ---- The network ----
static void net_up(const char *name) { u8 ifr[40]; int fd = (int)SC(198, 2, 2, 0, 0, 0); memset(ifr, 0, 40); memcpy(ifr, name, strlen(name)); SC(29, fd, 0x8913, ifr, 0, 0); ifr[16] |= 1; SC(29, fd, 0x8914, ifr, 0, 0); close_(fd); }
// Every address on the internet is made local to this network namespace, and a small BPF program hands each connection to one
// socket of the agent, which passes it to the Mac over a virtio socket. The Mac then connects like any other program there, so
// containers use whatever network it has, also through a VPN. Echo requests use datagram ICMP sockets on the Mac.
#define NET_PORT 5557
static u8 OWN[4] = {10, 0, 2, 15};
static i64 bpf(int cmd, void *attr, u64 n) { return SC(280, cmd, attr, n, 0, 0); }
static void set_opt(int fd, int level, int name, int v) { SC(208, fd, level, name, &v, 4); }
struct insn { u8 code, regs; short off; int imm; };
static i64 catch_all(int tcp, int udp,int t6,int u6) {
    struct { u32 type, key, value, max, flags; } m = {15, 4, 4, 4, 0}; int map = (int)bpf(0, &m, sizeof m); if (map < 0) return map;
    for (u32 k = 0; k < 4; k++) { u32 fd = (u32)(k==3 ? u6 : k==2 ? t6 : k ? udp : tcp); struct { u32 map, pad; u64 key, value, flags; } u = {(u32)map, 0, (u64)&k, (u64)&fd, 0}; i64 r = bpf(2, &u, sizeof u); if (r < 0) { close_(map); return r; } }
    int own; memcpy(&own, OWN, 4);
    struct insn p[] = {
        {0xbf,0x16,0,0}, {0x61,0x62,8,0}, {0x15,0x02,7,10}, // family 10 -> IPv6
        {0x61,0x62,40,0}, {0xbf,0x23,0,0}, {0x57,0x03,0,255}, {0x15,0x03,0,127},
        {0x16,0x02,0,own}, {0xb7,0x03,0,0}, {0x05,0,4,0}, // v4 keys 0/1
        {0x61,0x62,44,0}, {0x57,0x02,0,224}, {0x55,0x02,0,32}, // global unicast 2000::/3
        {0xb7,0x03,0,2}, // v6 keys 2/3
        {0x61,0x62,12,0}, {0x15,0x02,1,6}, {0x07,0x03,0,1}, {0x63,0x3a,-4,0},
        {0x18,0x11,0,map}, {0,0,0,0}, {0xbf,0xa2,0,0}, {0x07,0x02,0,-4}, {0x85,0,0,1},
        {0x15,0x00,0,0}, {0xbf,0x07,0,0}, {0xbf,0x61,0,0}, {0xbf,0x72,0,0}, {0xb7,0x03,0,0}, {0x85,0,0,124},
        {0xbf,0x71,0,0}, {0x85,0,0,86}, {0xb7,0x00,0,1}, {0x95,0,0,0}};
    int n=sizeof p/sizeof *p,end=n-2;
    p[6].off=end-7;p[7].off=end-8;p[12].off=end-13;p[23].off=end-24;
    static char log[4096];
    struct { u32 type, cnt; u64 insns, lic; u32 lvl, lsz; u64 lbuf; u32 kern, flags; char name[16]; u32 ifi, expect; } a; memset(&a, 0, sizeof a);
    a.type = 30; a.cnt = (u32)n; a.insns = (u64)p; a.lic = (u64)"Apache-2.0"; a.expect = 36; a.lvl = 1; a.lsz = sizeof log; a.lbuf = (u64)log;
    int prog = (int)bpf(5, &a, sizeof a); if (prog < 0) { say(log); close_(map); return prog; }
    int ns = (int)open_("/proc/self/ns/net", 0, 0); struct { u32 prog, target, type, flags; } l = {(u32)prog, (u32)ns, 36, 0}; i64 link = bpf(28, &l, sizeof l);
    close_(ns); close_(prog); close_(map); return link;
}
static i64 add_route(void) {
    struct { u32 len; u16 type, flags; u32 seq, pid; u8 family, dst, src, tos, table, proto, scope, kind; u32 rflags; u16 l1, t1; u32 oif; u16 l2, t2; u8 from[4]; } m;
    memset(&m, 0, sizeof m); m.len = sizeof m; m.type = 24; m.flags = 1 | 4 | 0x100 | 0x400; m.family = 2; m.table = 255; m.proto = 4; m.scope = 254; m.kind = 2; m.l1 = 8; m.t1 = 4; m.oif = 1; m.l2 = 8; m.t2 = 7; memcpy(m.from, OWN, 4);
    int fd = (int)SC(198, 16, 3 | O_CLOEXEC, 0, 0, 0); i64 r = write_(fd, &m, sizeof m); int back[64]; memset(back, 0, sizeof back); if (r > 0) r = read_(fd, back, sizeof back); close_(fd);
    return r < 0 ? r : back[4];
}
// The supervisor owns its endpoint until teardown. The table is private to this VM.
// Names are space separated; only endpoints sharing a network are visible.
static char *ip_text(const u8 *ip) { return cat(str(ip[0]), ".", str(ip[1]), ".", str(ip[2]), ".", str(ip[3]), NULL); }
static char *endpoint;
static void register_ip(const char *dir) {
    if (!q.networks || !*q.networks) return;
    mkdir_("/run/ips", 0700);
    u32 id = (u32)SC(172, 0, 0, 0, 0, 0);
    for (int i = 0; i < 65534; i++, id++) {
        u32 k = id % 65534 + 1;
        OWN[0] = 10; OWN[1] = 89; OWN[2] = k >> 8; OWN[3] = k;
        char *ip = ip_text(OWN), *at = cat("/run/ips/", ip, NULL);
        int f = (int)open_(at, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (f == -EEXIST) continue;
        if (f < 0) fatal("cannot allocate network address");
        endpoint = at;
        char *record = cat(q.networks, "\n", q.name, "\n", q.name, " ", q.aliases ? q.aliases : "", NULL);
        write_all(f, record, strlen(record)); close_(f);
        spill_text(cat(dir, "/ip", NULL), ip);
        return;
    }
    fatal("no more network addresses");
}
static int shared_net(char *nets) {
    if (!q.networks || !*q.networks) return 0;
    for (char *a = nets, *b; a; a = b) {
        b = chr(a, ','); if (b) *b++ = 0;
        for (const char *n = q.networks; n;) {
            const char *x = after(n, a);
            if (x && (!*x || *x == ',')) return 1;
            n = chr(n, ','); if (n) n++;
        }
    }
    return 0;
}
static char *lookup_ip(const char *ip, char **names) {
    char *nets = slurp(cat("/run/ips/", ip, NULL), 4096, NULL);
    char *name = nets ? chr(nets, '\n') : NULL; if (!name) return NULL; *name++ = 0;
    char *a = chr(name, '\n'); if (!a) return NULL; *a++ = 0;
    if (!shared_net(nets)) return NULL;
    if (names) *names = a;
    return slurp(cat("/run/c/", name, "/pid", NULL), 24, NULL);
}
static int dns_table(int f) {
    char *out = alloc(65536); u32 len = 0;
    int d = (int)open_("/run/ips", O_DIRECTORY, 0); char *buf = alloc(32768); i64 n;
    u64 mark = used;
    while (q.networks && d >= 0 && (n = SC(61, d, buf, 32768, 0, 0)) > 0) for (i64 at = 0; at < n;) {
        struct dent *e = (struct dent *)(buf + at); at += e->len; if (e->name[0] == '.') continue;
        used = mark;
        char *names; if (!lookup_ip(e->name, &names)) continue;
        char *row = cat(e->name, " ", names, "\n", NULL); u64 bytes = strlen(row);
        if (len + bytes <= 65535) { memcpy(out + len, row, bytes); len += bytes; }
    }
    close_(d);
    return write_all(f, &len, 2) || write_all(f, out, len);
}
// Change only the forwarding worker's namespace. The accepted socket remains
// in the source namespace. Never send a stale or foreign peer IP to the host.
static int peer_socket(const u8 *to, int kind) {
    char *pid = lookup_ip(ip_text(to + 4), NULL);
    if (!pid || num(pid) < 2) return -1;
    int ns = (int)open_(cat("/proc/", pid, "/ns/net", NULL), 0, 0);
    if (ns < 0 || SC(268, ns, 0, 0, 0, 0) < 0) return -1;
    close_(ns);
    int fd = (int)SC(198, 2, kind | O_CLOEXEC, 0, 0, 0);
    if (fd < 0 || SC(203, fd, to, 16, 0, 0) < 0) { close_(fd); return -1; }
    return fd;
}
static int to_mac(u8 proto, const u8 *addr) {  // addr: struct sockaddr_in
    int fd = (int)SC(198, 40, 1 | O_CLOEXEC, 0, 0, 0); u32 a[4] = {40, NET_PORT, 2, 0}; u8 h[7] = {proto, addr[4], addr[5], addr[6], addr[7], addr[2], addr[3]};
    if (addr[0]==10) h[0]|=64;
    int dns = addr[4] == 10 && !addr[5] && addr[6] == 2 && addr[7] == 3 && !addr[2] && addr[3] == 53;
    if (dns) h[0] |= 128;
    if (fd < 0 || SC(203, fd, a, 16, 0, 0) < 0 || write_all(fd, h, 7) < 0 || (addr[0]==10 && write_all(fd,addr+8,16)) || (dns && dns_table(fd))) { close_(fd); return -1; }
    return fd;
}
static void one_way(int from, int to) { static u8 b[262144]; i64 n; while ((n = read_(from, b, sizeof b)) > 0) if (write_all(to, b, (u64)n) < 0) break; SC(210, to, 1, 0, 0, 0); }
static void __attribute__((noreturn)) both_ways(int a, int b) {
    i64 pid = fork_(0); if (!pid) { SC(167,1,SIGKILL,0,0,0); one_way(a, b); exit_(0); }
    one_way(b, a); int st; wait_(pid, &st, 0); exit_(0);
}
// Hold outbound SYNs at LOCAL_OUT until the real peer has answered. Only
// the SYN is queued. On failure repeat the hook with a mark so the kernel
// generates a normal TCP refusal. No packet synthesis or data path in NFQUEUE.
struct xt_head { u16 size; char name[29]; u8 rev; };
struct ip_rule {
    u32 src, dst, smask, dmask; u8 iface[64]; u16 proto; u8 flags, inv;
    u32 cache; u16 target, next; u32 origin; u64 counters[2];
};
static int syn_rules(int fd) {
    struct {
        char name[32]; u32 hooks, count, size, entry[5], policy[5], old; u64 counters;
        u8 data[1536];
    } table = { .name="filter", .hooks=14, .old=4 };
    // INPUT and FORWARD policies, then OUTPUT: accept loopback and
    // self, reject marked SYNs, queue new connections, accept the rest.
    for (int i=0; i<7; i++) {
        if (i < 3) table.entry[i+1] = table.size;
        if (i < 2 || i == 6) table.policy[i < 2 ? i+1 : 3] = table.size;
        struct ip_rule *e = (void *)(table.data + table.size);
        if (i==2) { e->dst=127; e->dmask=255; }
        if (i==3) { memcpy(&e->dst, OWN, 4); e->dmask=~0u; }
        e->target=sizeof *e;
        if (i==4 || i==5) {
            struct xt_head *m = (void *)(e+1); e->proto=6;
            if (i==4) {
                *m=(struct xt_head){48,"mark",1}; u32 *v=(void *)(m+1); v[0]=0x4c4e; v[1]=~0u;
            } else {
                *m=(struct xt_head){48,"tcp",0}; u8 *v=(void *)(m+1);
                v[2]=v[3]=v[6]=v[7]=255; v[9]=0x16; v[10]=2;
            }
            e->target+=m->size;
        }
        struct xt_head *t=(void *)((u8 *)e+e->target);
        *t=(struct xt_head){40,"",0}; int *value=(void *)(t+1); *value=-2;
        if (i==4) { memcpy(t->name,"REJECT",7); *value=7; }
        if (i==5) { memcpy(t->name,"NFQUEUE",8); *value=0; }
        e->next=e->target+t->size; table.size+=e->next; table.count++;
    }
    u64 prev[8]; table.counters=(u64)prev;
    return SC(208,fd,0,64,&table,96+table.size);
}
struct nfmsg { u32 len; u16 type, flags; u32 seq, pid; u8 family, version; u16 queue; u16 size, attr; u32 value, extra; };
static int syn_queue(void) {
    int fd=SC(198,16,3|O_CLOEXEC,12,0,0);
    if (fd<0) return fd;
    set_opt(fd,1,8,1<<20);
    for (int i=0; i<2; i++) {
        struct nfmsg cfg={i ? 32 : 28, 0x302, 5, 1,0, 0,0,0, i ? 9 : 8, i+1, i ? __builtin_bswap32(128) : 1, 2};
        int reply[64];
        if (write_(fd,&cfg,cfg.len)<0 || read_(fd,reply,sizeof reply)<20) return -1;
        if (reply[4]) return reply[4];
    }
    return fd;
}
static void verdict(int fd, u32 id, int accept) {
    struct { struct nfmsg v; u16 size, type; u32 mark; } msg={
        {accept ? 32 : 40,0x301,1,0,0,2,0,0,12,2,__builtin_bswap32(accept ? 1 : 4),id},
        8,3,__builtin_bswap32(0x4c4e)};
    write_(fd,&msg,msg.v.len);
}
// At most 256 simultaneous outbound connections per namespace. Two
// nonblocking directions with independent half-close and back pressure.
#define FLOWS 256
struct stream { int fd, eof; u32 at, len; u8 buf[32768]; };
struct flow { struct stream io[2]; u32 id; int state, peer; u8 tuple[12]; i64 until; };
static struct flow flows[FLOWS];
static void nonblock(int fd) { SC(25,fd,4,O_NONBLOCK,0,0); }
static void finish_flow(struct flow *f) {
    close_(f->io[0].fd); close_(f->io[1].fd); f->state=0;
}
static void new_syn(int nf, int ns) {
    u8 msg[1024], *ip=NULL; u32 id=0; int len=read_(nf,msg,sizeof msg);
    for (int i=20; i+4<=len;) {
        u16 size, type; memcpy(&size,msg+i,2); memcpy(&type,msg+i+2,2);
        if (size<4 || i+size>len) break;
        if (type==1 && size>=8) memcpy(&id,msg+i+4,4);
        if (type==10 && size>=44) ip=msg+i+4;
        i+=(size+3)&~3;
    }
    if (!ip || ip[0]!=0x45 || ip[9]!=6) { if (id) verdict(nf,id,0); return; }
    struct flow *f=NULL;
    for (int i=0; i<FLOWS; i++) {
        struct flow *x=&flows[i];
        if (!x->state) { if (!f) f=x; continue; }
        if (x->state!=4 && !memcmp(x->tuple,ip+12,12)) {
            if (x->state==1) { /* drop retransmit, keep the original queued */
                struct nfmsg drop={32,0x301,1,0,0,2,0,0,12,2,0,id}; write_(nf,&drop,32);
            }
            else verdict(nf,id,1);
            return;
        }
    }
    if (!f) { verdict(nf,id,0); return; }
    u8 to[16]={2,0,ip[22],ip[23]}; memcpy(to+4,ip+16,4);
    f->peer = to[4]==10 && to[5]==89;
    int upstream = f->peer ? ((q.networks && *q.networks) ? peer_socket(to,1) : -1) : to_mac(6,to);
    if (f->peer && SC(268,ns,0,0,0,0)<0) exit_(1);
    if (upstream<0) { verdict(nf,id,0); return; }
    nonblock(upstream);
    f->io[0].fd=-1; f->io[1].fd=upstream; f->id=id; f->state=f->peer ? 2 : 1;
    memcpy(f->tuple,ip+12,12); f->until=now_ms()+31000;
    if (f->peer) verdict(nf,id,1);
}
static int transfer(struct stream *a, struct stream *b, int read_ready, int write_ready) {
    if (read_ready && !a->eof && !a->len) {
        i64 n=read_(a->fd,a->buf,sizeof a->buf);
        if (n<0 && n!=-EAGAIN) return -1;
        if (!n) { a->eof=1; SC(210,b->fd,1,0,0,0); }
        if (n>0) { a->len=n; a->at=0; write_ready=1; }
    }
    if (write_ready && a->len) {
        i64 n=write_(b->fd,a->buf+a->at,a->len);
        if (n<0 && n!=-EAGAIN) return -1;
        if (n>0) { a->at+=n; a->len-=n; }
    }
    return 0;
}
static void __attribute__((noreturn)) tcp_out(int s, int nf,int six) {
    signal_(SIGPIPE,1); nonblock(s); int ns=open_("/proc/self/ns/net",0,0);
    u64 mark=used;
    for (;;) {
        used=mark;
        struct pfd p[3+2*FLOWS]={{nf,1,0},{s,1,0}}; int idx[FLOWS], count=0, timeout=-1;
        for (int i=0; i<FLOWS; i++) if (flows[i].state) {
            struct flow *f=&flows[i]; idx[count]=i;
            if (f->state!=3) timeout=500;
            for (int j=0; j<2; j++) {
                struct stream *a=&f->io[j], *b=&f->io[1-j];
                int ev=f->state==4 ? j : f->state==1 ? 1 : f->state==2 ? 0 : (!a->len && !a->eof) | (b->len ? 4 : 0);
                p[2+2*count+j]=(struct pfd){ev ? a->fd : -1,ev,0};
            }
            count++;
        }
        p[2+2*count]=(struct pfd){six,1,0};
        if (poll_(p,3+2*count,timeout)<0) continue;
        if (p[2+2*count].rev) {
            int c=SC(242,six,0,0,O_CLOEXEC|O_NONBLOCK,0);u8 dst[28];u32 len=28;
            if (c>=0 && !SC(204,c,dst,&len,0,0)) for (int i=0;i<FLOWS;i++) if (!flows[i].state) {
                int up=to_mac(6,dst);if (up<0) break;
                nonblock(up);struct flow *f=&flows[i];f->state=4;f->until=now_ms()+31000;
                f->io[0].fd=c;f->io[1].fd=up;c=-1;
                for (int j=0;j<2;j++) f->io[j].eof=f->io[j].len=0;
                break;
            }
            close_(c);
        }
        for (int i=0; i<count; i++) {
            struct flow *f=&flows[idx[i]]; int a=p[2+i*2].rev, b=p[3+i*2].rev;
            if (f->state==3) {
                if (transfer(f->io,f->io+1,a&~4,b&4) || transfer(f->io+1,f->io,b&~4,a&4) || (f->io[0].eof && f->io[1].eof)) finish_flow(f);
            } else if (f->state==4 && b) {
                u8 err;if (read_(f->io[1].fd,&err,1)==1 && !err) f->state=3; else finish_flow(f);
            } else if (f->state==1 && b) {
                u8 error=1; int ok=read_(f->io[1].fd,&error,1)==1 && !error;
                verdict(nf,f->id,ok); if (ok) f->state=2; else finish_flow(f);
            } else if (now_ms()>f->until) {
                if (f->state==1) verdict(nf,f->id,0);
                finish_flow(f);
            }
        }
        if (p[0].rev) new_syn(nf,ns);
        if (p[1].rev) {
            u8 src[16], dst[16]; u32 len=16;
            int c=SC(242,s,src,&len,O_CLOEXEC|O_NONBLOCK,0); if (c<0) continue;
            SC(204,c,dst,&len,0,0);
            for (int i=0; i<FLOWS; i++) {
                struct flow *f=&flows[i]; u8 *t=f->tuple;
                if (f->state!=2 || memcmp(t,src+4,4) || memcmp(t+4,dst+4,4) || memcmp(t+8,src+2,2) || memcmp(t+10,dst+2,2)) continue;
                f->state=3; f->io[0].fd=c;
                for (int j=0; j<2; j++) f->io[j].eof=f->io[j].len=0;
                c=-1; break;
            }
            close_(c);
        }
    }
}
// One bounded UDP table per namespace, not one process per query. Replies
// originate at the requested address via a connected transparent socket.
struct datagram { int guest, upstream, local, dns; i64 expires; u8 tuple[56]; };
static void __attribute__((noreturn)) udp_out(int s,int six) {
    signal_(SIGPIPE,1);
    static struct datagram flows[FLOWS]; static u8 b[65538];
    int ns=open_("/proc/self/ns/net",0,0); u64 mark=used;
    for (;;) {
        used=mark; struct pfd p[FLOWS*2+2]={{s,1,0}}; int count=0, idx[FLOWS];
        for (int i=0; i<FLOWS; i++) if (flows[i].guest) {
            idx[count]=i;
            p[1+2*count]=(struct pfd){flows[i].guest,1,0};
            p[2+2*count]=(struct pfd){flows[i].upstream,1,0}; count++;
        }
        p[1+2*count]=(struct pfd){six,1,0};
        if (poll_(p,2+count*2,count ? 200 : -1)<0) continue;
        i64 now=now_ms();
        for (int i=0; i<count; i++) {
            struct datagram *f=&flows[idx[i]];
            if (p[1+2*i].rev) {
                i64 n=read_(f->guest,b+2,65535);
                if (n<0) goto discard;
                memcpy(b,&n,2);
                if (f->local ? write_(f->upstream,b+2,n)<0 : write_all(f->upstream,b,n+2)) goto discard;
                f->expires=now+(f->dns?3000:60000);
            }
            if (p[2+2*i].rev) {
                i64 n;
                if (f->local) n=read_(f->upstream,b,65535);
                else {
                    u16 size; if (read_all(f->upstream,&size,2)!=2) goto discard;
                    n=read_all(f->upstream,b,size); if (n!=size) goto discard;
                }
                if (n<0 || write_(f->guest,b,n)<0) goto discard;
                f->expires=now+(f->dns?200:60000);
            }
            if (now<f->expires) continue;
        discard:
            close_(f->guest); close_(f->upstream); f->guest=0;
        }
        int v6=p[1+2*count].rev!=0,len=v6?28:16;
        if (!p[0].rev && !v6) continue;
        u8 who[28]={0},ctl[64],to[28]={0}; struct {void *b; u64 n;} v={b+2,65535};
        struct {void *name; u32 nl,p1; void *iov; u64 ni; void *ctl; u64 cl; int fl,p2;} m={who,len,0,&v,1,ctl,64,0,0};
        i64 n=SC(212,v6?six:s,&m,0,0,0); if (n<0 || m.cl<16u+len) continue;
        memcpy(to,ctl+16,len);
        struct datagram *f=NULL;
        for (int i=0; i<FLOWS; i++) {
            if (!flows[i].guest) {if (!f) f=&flows[i]; continue;}
            if (!memcmp(flows[i].tuple,who,28) && !memcmp(flows[i].tuple+28,to,28)) {f=&flows[i]; break;}
        }
        if (!f) continue;
        if (!f->guest) {
            int c=SC(198,v6?10:2,2|O_CLOEXEC,0,0,0); set_opt(c,1,2,1); set_opt(c,v6?41:0,v6?75:19,1);
            if (SC(200,c,to,len,0,0)<0 || SC(203,c,who,len,0,0)<0) {close_(c); continue;}
            f->local = !v6 && to[4]==10 && to[5]==89;
            f->upstream = f->local ? ((q.networks && *q.networks) ? peer_socket(to,2) : -1) : to_mac(17,to);
            if (f->local && SC(268,ns,0,0,0,0)<0) exit_(1);
            if (f->upstream<0) {close_(c); continue;}
            f->guest=c; f->dns=!to[2] && to[3]==53;
            memcpy(f->tuple,who,28); memcpy(f->tuple+28,to,28);
        }
        memcpy(b,&n,2);
        if (f->local) write_(f->upstream,b+2,n); else write_all(f->upstream,b,n+2);
        f->expires=now+(f->dns?3000:60000);
    }
}
// Assign a private source, then route global unicast to the lookup hook.
static int setup6(int fd) {
    struct {u8 addr[16];u32 prefix,index;} a={{0xfd,0x42},128,1};a.addr[15]=1;
    if (SC(29,fd,0x8916,&a,0,0)<0) return -1;
    struct {u32 len;u16 type,flags;u32 seq,pid;u8 family,dst,src,tos,table,proto,scope,kind;u32 rflags;
        u16 l1,t1;u32 oif;u16 l2,t2;u8 to[16];} m={sizeof m,24,0x505,1,0,10,3,0,0,255,4,0,2,0,8,4,1,20,1,{32}};
    int n=SC(198,16,3|O_CLOEXEC,0,0,0),reply[64];
    int rc=write_(n,&m,m.len)<0 || read_(n,reply,sizeof reply)<20 ? -1:reply[4];close_(n);return rc;
}
static u16 checksum(u8 *b,int n) {
    u32 sum=0;for (int i=0;i<n;i+=2) sum+=b[i]+(i+1<n?b[i+1]*256:0);
    while (sum>>16) sum=(sum&65535)+(sum>>16);return ~sum;
}
struct echo_req { int up, v6, n; i64 until; u8 addr[28], dst[16], pkt[1500]; };
static void echo_reply(int raw, int raw6, struct echo_req *e) {
    if (!e->v6) {
        u16 size = (u16)(e->n - 20);
        memcpy(e->pkt+16, e->pkt+12, 4); memcpy(e->pkt+12, e->addr+4, 4); memcpy(e->addr+4, e->pkt+16, 4);
        e->pkt[20]=e->pkt[22]=e->pkt[23]=0; u16 sum=checksum(e->pkt+20, size); memcpy(e->pkt+22, &sum, 2);
        sc6(206, raw, (i64)e->pkt, e->n, 0, (i64)e->addr, 16);
    } else if (raw6 >= 0) {
        e->pkt[0]=129; e->pkt[1]=e->pkt[2]=e->pkt[3]=0;
        struct { u64 len; int lvl, typ; u8 addr[16]; u32 ifi; } out_c={36,41,50,{0},1};
        memcpy(out_c.addr, e->dst, 16);
        struct {void *b; u64 n;} oiv={e->pkt,(u64)e->n};
        struct {void *name; u32 nl,p1; void *iov; u64 ni; void *ctl; u64 cl; int fl,p2;} om={e->addr,28,0,&oiv,1,&out_c,40,0,0};
        SC(211, raw6, &om, 0, 0, 0);
    }
}
static void echo_out(void) {
    int raw=SC(198,2,3|O_CLOEXEC,1,0,0);
    int raw6=SC(198,10,3|O_CLOEXEC,58,0,0);
    if (raw<0) exit_(1);
    set_opt(raw,0,3,1);
    if (raw6>=0) { set_opt(raw6,41,49,1); set_opt(raw6,41,78,1); }
    static struct echo_req pend[16];
    static u8 ip[1500];
    for (;;) {
        struct pfd w[18]={{raw,1,0},{raw6>=0?raw6:-1,1,0}};
        int idx[16], cnt=0;
        for (int i=0;i<16;i++) if (pend[i].up>=0 && pend[i].n>0) { idx[cnt]=i; w[2+cnt]=(struct pfd){pend[i].up,1,0}; cnt++; }
        if (poll_(w, 2+cnt, cnt ? 200 : -1)<0) continue;
        i64 now=now_ms();
        for (int i=0;i<cnt;i++) {
            struct echo_req *e=&pend[idx[i]];
            if (w[2+i].rev) {
                u8 ok=0; if (read_(e->up,&ok,1)==1 && ok) echo_reply(raw,raw6,e);
                close_(e->up); e->up=-1; e->n=0;
            } else if (now>=e->until) { close_(e->up); e->up=-1; e->n=0; }
        }
        if (w[0].rev) {
            int n=read_(raw,ip,sizeof ip);if (n<0) exit_(0);
            if (n>=28 && ip[0]==0x45 && ip[20]==8 && !ip[21] && !checksum(ip+20,n-20) && !(ip[16]==10 && ip[17]==89)) {
                int slot=-1; for (int i=0;i<16;i++) if (!pend[i].n) { slot=i; break; }
                if (slot>=0) {
                    u8 addr[16]={2};memcpy(addr+4,ip+16,4);
                    int up=to_mac(2,addr);
                    if (up>=0) {
                        u16 size=(u16)(n-20);
                        if (!write_all(up,&size,2) && !write_all(up,ip+20,size)) {
                            struct echo_req *e=&pend[slot];
                            e->up=up; e->v6=0; e->n=n; e->until=now_ms()+3000;
                            memcpy(e->addr,addr,16); memcpy(e->pkt,ip,(u64)n);
                        } else close_(up);
                    }
                }
            }
        }
        if (raw6>=0 && w[1].rev) {
            u8 src[28]={0}, ctl[128]={0}, dst[16]={0};
            struct {void *b; u64 n;} iv={ip,sizeof ip};
            struct {void *name; u32 nl,p1; void *iov; u64 ni; void *ctl; u64 cl; int fl,p2;} m={src,28,0,&iv,1,ctl,sizeof ctl,0,0};
            i64 n=SC(212,raw6,&m,0,0,0);
            if (n<8 || n>(i64)sizeof ip || ip[0]!=128 || ip[1]) continue;
            int got_dst=0;
            for (u64 off=0; off+36<=m.cl;) {
                u64 clen; int clvl, ctyp;
                memcpy(&clen,ctl+off,8); memcpy(&clvl,ctl+off+8,4); memcpy(&ctyp,ctl+off+12,4);
                if (clen<16 || off+clen>m.cl) break;
                if (clvl==41 && ctyp==50 && clen>=36) { memcpy(dst,ctl+off+16,16); got_dst=1; break; }
                off += (clen+7)&~7ull;
            }
            if (!got_dst) continue;
            u8 lo6[16]={0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1};
            u8 own6[16]={0xfd,0x42,0,0,0,0,0,0,0,0,0,0,0,0,0,1};
            if (!memcmp(dst,lo6,16) || !memcmp(dst,own6,16)) {
                struct echo_req tmp; tmp.v6=1; tmp.n=(int)n;
                memcpy(tmp.addr,src,28); memcpy(tmp.dst,dst,16); memcpy(tmp.pkt,ip,(u64)n);
                echo_reply(raw,raw6,&tmp);
            } else if ((dst[0]&0xe0)==0x20) {
                int slot=-1; for (int i=0;i<16;i++) if (!pend[i].n) { slot=i; break; }
                if (slot>=0) {
                    u8 addr6[28]={10,0}; memcpy(addr6+8,dst,16);
                    int up=to_mac(2,addr6);
                    if (up>=0) {
                        u16 size=(u16)n;
                        if (!write_all(up,&size,2) && !write_all(up,ip,size)) {
                            struct echo_req *e=&pend[slot];
                            e->up=up; e->v6=1; e->n=(int)n; e->until=now_ms()+3000;
                            memcpy(e->addr,src,28); memcpy(e->dst,dst,16); memcpy(e->pkt,ip,(u64)n);
                        } else close_(up);
                    }
                }
            }
        }
    }
}
// Sets up the current network namespace. Its workers end with this one.
static const char *net_user(void) {
    net_up("lo"); u8 r[40]; int f = (int)SC(198, 2, 2 | O_CLOEXEC, 0, 0, 0); memset(r, 0, 40); memcpy(r, "lo:0", 4); r[16] = 2; memcpy(r + 20, OWN, 4); SC(29, f, 0x8916, r, 0, 0); memset(r + 16, 0, 24); r[16] = 2; memset(r + 20, 255, 4); SC(29, f, 0x891C, r, 0, 0); close_(f);
    i64 e = add_route(); if (e < 0) return cat("route: ", reason(e), NULL);
    spill_text("/proc/sys/net/ipv4/icmp_echo_ignore_all", "1");
    spill_text("/proc/sys/net/ipv6/icmp/echo_ignore_all", "1");
    u8 any[16] = {2, 0, 0, 0, 127, 254, 254, 254}; int t = (int)SC(198, 2, 1 | O_CLOEXEC, 0, 0, 0), u = (int)SC(198, 2, 2 | O_CLOEXEC, 0, 0, 0); set_opt(u, 0, 20, 1); set_opt(u, 1, 8, 4 << 20);
    if ((e = SC(200, t, any, 16, 0, 0)) < 0 || (e = SC(201, t, 4096, 0, 0, 0)) < 0 || (e = SC(200, u, any, 16, 0, 0)) < 0) { close_(t); close_(u); return cat("sockets: ", reason(e), NULL); }
    int nf = syn_queue();
    if (nf < 0) return cat("SYN queue: ", reason(nf), NULL);
    if ((e=syn_rules(t)) < 0) return cat("SYN rules: ",reason(e),NULL);
    int t6=SC(198,10,1|O_CLOEXEC,0,0,0),u6=SC(198,10,2|O_CLOEXEC,0,0,0);
    u8 any6[28]={10,0,0,0, 0,0,0,0, 0xfd,0x42,0,0,0,0,0,0,0,0,0,0,0,0,0,1};set_opt(t6,41,26,1);set_opt(t6,41,78,1);set_opt(u6,41,26,1);set_opt(u6,41,78,1);set_opt(u6,41,74,1);
    if ((e=setup6(t6)) || (e=SC(200,t6,any6,28,0,0)) || (e=SC(201,t6,512,0,0,0)) || (e=SC(200,u6,any6,28,0,0))) return cat("IPv6: ",reason(e),NULL);
    i64 link = catch_all(t, u,t6,u6);
    if (link < 0) { close_(t); close_(u); return cat("BPF: ", reason(link), NULL); }
    for (int i = 0; i < 3; i++) if (!fork_(0)) { SC(167, 1, SIGKILL, 0, 0, 0); close_(conn); conn = -1; if (i) { close_(nf); close_(t); close_(t6); close_((int)link); if (i==2) {close_(u);close_(u6);echo_out();} udp_out(u,u6); } close_(u);close_(u6);tcp_out(t,nf,t6); }
    close_(t6);close_(u6);close_(nf); close_(t); close_(u); close_((int)link); return NULL;
}
#define USER_DNS "nameserver 10.0.2.3\n"
// A connection from the Mac to a port of a container, for --publish.
static void op_dial(void) {
    if (q.name && *q.name) { if (!plain_name(q.name)) fatal("bad container name"); char *pid = slurp(cat("/run/c/", q.name, "/pid", NULL), 32, NULL); int ns = pid ? (int)open_(cat("/proc/", pid, "/ns/net", NULL), 0, 0) : -1; if (ns < 0 || SC(268, ns, 0, 0, 0, 0) < 0) exit_(0); close_(ns); }
    if (q.name && *q.name) {
        char *p = slurp(cat("/run/c/", q.name, "/ip", NULL), 24, NULL);
        for (int i = 0; p && i < 4; i++) { OWN[i] = num(p); p = chr(p, '.'); if (p) p++; }
    }
    if (q.udp) {
        u8 to[16] = {2, 0, (u8)(q.port >> 8), (u8)q.port}; memcpy(to+4, OWN, 4);
        int f = (int)SC(198, 2, 2 | O_CLOEXEC, 0, 0, 0);
        if (SC(203, f, to, 16, 0, 0) < 0) exit_(1);
        static u8 b[65535]; frame('S', "", 0);
        for (;;) {
            struct pfd p[2] = {{conn, 1, 0}, {f, 1, 0}};
            if (poll_(p, 2, 30000) <= 0) exit_(0);
            if (p[0].rev) {
                u16 size;
                if (read_all(conn, &size, 2) != 2 || read_all(conn, b, size) != size || write_(f, b, size) < 0) exit_(0);
            }
            if (p[1].rev) {
                i64 n = read_(f, b, sizeof b);
                if (n < 0 || write_all(conn, &n, 2) || write_all(conn, b, n)) exit_(0);
            }
        }
    }
    u8 to[16] = {2, 0, (u8)(q.port >> 8), (u8)q.port, 127, 0, 0, 1}; int c = (int)SC(198, 2, 1 | O_CLOEXEC, 0, 0, 0); if (SC(203, c, to, 16, 0, 0) < 0) { memcpy(to + 4, OWN, 4); close_(c); c = (int)SC(198, 2, 1 | O_CLOEXEC, 0, 0, 0); if (SC(203, c, to, 16, 0, 0) < 0) exit_(0); }
    frame('S', "", 0); both_ways(c, conn);
}
static void op_wait(void) {
    if (!plain_name(q.name)) fatal("bad container name");
    char *dir = cat("/run/c/", q.name, NULL), *pid = slurp(cat(dir, "/pid", NULL), 32, NULL); struct st s; if (statat(AT_CWD, dir, &s, 0)) fatal(cat("no container is named ", q.name, NULL));
    u64 mark = used;
    while (!statat(AT_CWD, dir, &s, 0)) {
        char *x = slurp(cat(dir, "/exit", NULL), 16, NULL);
        if (x && *x) { frame_exit((int)num(x)); leave(); }
        int p = pid ? (int)SC(434, num(pid), 0, 0, 0, 0) : -1;
        struct pfd w[2] = {{p, 1, 0}, {conn, 0, 0}};
        poll_(w, 2, p >= 0 ? -1 : 10); close_(p);
        if (w[1].rev) exit_(0);
        used = mark;
        pid = slurp(cat(dir, "/pid", NULL), 32, NULL);
    }
    frame_exit(0); leave();
}

// ---- Container setup, inside the child ----
static int tell = -1, hear = -1;  // to and from the parent
static void __attribute__((noreturn)) refuse(int code, const char *m) { char c = (char)code; write_(tell, "F", 1); write_(tell, &c, 1); write_all(tell, m, strlen(m)); exit_(code); }
static void node(const char *p, int major, int minor) { SC(33, AT_CWD, p, S_IFCHR | 0666, (major << 8) | minor, 0); SC(53, AT_CWD, p, 0666, 0, 0); }
struct tree { int fd; const char *to; int file; };
static struct tree trees[196]; static int ntrees;
static struct tree seeds[16]; static int nseeds;
static void apply_seeds(void) { for (int i = 0; i < nseeds; i++) { mkdirs(seeds[i].to, 0755); int d = (int)open_(seeds[i].to, O_DIRECTORY, 0); if (d >= 0) { tar_in(seeds[i].fd, d); close_(d); } close_(seeds[i].fd); } nseeds = 0; }
static void take_tree(const char *path, const char *to, int ro) {
    i64 fd = SC(428, AT_CWD, path, 1 | O_CLOEXEC, 0, 0); struct st s;
    if (fd < 0 || statat(AT_CWD, path, &s, 0)) fatal(cat("cannot share ", to, ": ", reason(fd), NULL));
    if (ro) { u64 a[4] = {1, 0, 0, 0}; i64 r = SC(442, fd, "", EMPTY_PATH, a, 32); if (r < 0) fatal(cat("cannot make ", to, " read-only: ", reason(r), NULL)); }
    trees[ntrees].fd = (int)fd; trees[ntrees].to = to; trees[ntrees++].file = (s.mode & S_IFMT) != S_IFDIR;
}
static void place_trees(void) {
    for (int i = 0; i < ntrees; i++) {
        const char *to = trees[i].to; struct st s; i64 r = 0;
        if (trees[i].file) {
            char *up = cat(to, NULL), *cut = rchr(up, '/'); if (cut && cut != up) { *cut = 0; mkdirs(up, 0755); }
            if (statat(AT_CWD, to, &s, 0)) { unlink_(to); int fd = (int)open_(to, O_WRONLY | O_CREAT, 0644); r = fd < 0 ? fd : 0; close_(fd); }
        } else r = mkdirs(to, 0755);
        if (r == 0) r = SC(429, trees[i].fd, "", AT_CWD, to, 4 | 0x20);
        if (r < 0) refuse(125, cat("cannot mount ", to, ": ", reason(r), NULL));
        close_(trees[i].fd);
    }
}
static void temporary_mounts(void) {
    for (int i = 0; i < q.ntmp; i++) {
        char *to = cat(q.tmpfs[i], NULL), *opts = chr(to, ':');
        if (opts) *opts++ = 0;
        u64 flags = MS_NODEV | MS_NOSUID;
        char *data = "";
        while (opts && *opts) {
            char *o = opts; opts = chr(o, ','); if (opts) *opts++ = 0;
            if (eq(o, "ro")) flags |= MS_RDONLY;
            else if (eq(o, "noexec")) flags |= MS_NOEXEC;
            else if (chr(o, '=')) data = cat(data, *data ? "," : "", o, NULL);
        }
        if (*to != '/' || mkdirs(to, 0755) < 0 || mount_("tmpfs", to, "tmpfs", flags, data) < 0)
            refuse(125, cat("cannot mount tmpfs at ", to, NULL));
    }
}
static void container_mounts(void) {
    mkdir_("/proc", 0555); mkdir_("/sys", 0555); mkdir_("/dev", 0755); mkdir_("/tmp", 01777); mkdir_("/etc", 0755);
    i64 r = mount_("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    if (r < 0) refuse(125, cat("cannot mount /proc: ", reason(r), NULL));
    mount_("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC | (q.priv ? 0 : MS_RDONLY), NULL);
    if (q.priv) { mkdir_("/sys/fs/cgroup", 0755); mount_("cgroup2", "/sys/fs/cgroup", "cgroup2", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL); mount_("binfmt_misc", "/proc/sys/fs/binfmt_misc", "binfmt_misc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL); }
    mount_("tmpfs", "/dev", "tmpfs", MS_NOSUID, "mode=755,size=65536k");
    node("/dev/null", 1, 3); node("/dev/zero", 1, 5); node("/dev/full", 1, 7); node("/dev/random", 1, 8); node("/dev/urandom", 1, 9); node("/dev/tty", 5, 0);
    mkdir_("/dev/pts", 0755); mkdir_("/dev/shm", 01777); mkdir_("/dev/mqueue", 01777);
    mount_("devpts", "/dev/pts", "devpts", MS_NOSUID | MS_NOEXEC, "newinstance,ptmxmode=0666,mode=620,gid=5");
    mount_("shm", "/dev/shm", "tmpfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, "mode=1777"); mount_("mqueue", "/dev/mqueue", "mqueue", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    SC(36, "pts/ptmx", AT_CWD, "/dev/ptmx", 0, 0); SC(36, "/proc/self/fd", AT_CWD, "/dev/fd", 0, 0);
    SC(36, "/proc/self/fd/0", AT_CWD, "/dev/stdin", 0, 0); SC(36, "/proc/self/fd/1", AT_CWD, "/dev/stdout", 0, 0); SC(36, "/proc/self/fd/2", AT_CWD, "/dev/stderr", 0, 0);
}
// One field of a colon-separated line.
static char *field(const char *line, int n) { while (n--) { line = chr(line, ':'); if (!line) return cat("", NULL); line++; } char *c = cat(line, NULL), *e = chr(c, ':'); if (e) *e = 0; return c; }
static char *next_line(char **at) { char *l = *at; if (!l || !*l) return NULL; char *e = chr(l, '\n'); if (e) { *e = 0; *at = e + 1; } else *at = NULL; return l; }
static void find_user(const char *spec, u32 *uid, u32 *gid, u32 *groups, int *ng, const char **home) {
    char *u = cat(spec, NULL), *g = chr(u, ':'), *name = NULL; if (g) *g++ = 0;
    int is_num = *u >= '0' && *u <= '9', found = 0; if (is_num) *uid = (u32)num(u);
    char *at = slurp("/etc/passwd", 1 << 20, NULL), *l;
    while ((l = next_line(&at))) if (is_num ? (*field(l, 2) && (u32)num(field(l, 2)) == *uid) : eq(field(l, 0), u)) { *uid = (u32)num(field(l, 2)); *gid = (u32)num(field(l, 3)); *home = field(l, 5); name = field(l, 0); found = 1; break; }
    if (!found && is_num) *home = "/";
    if (!found && !is_num) refuse(125, cat("the image has no user ", u, NULL));
    at = slurp("/etc/group", 1 << 20, NULL); int g_num = g && *g >= '0' && *g <= '9', g_found = !g || g_num; if (g_num) *gid = (u32)num(g);
    while ((l = next_line(&at))) {
        u32 id = (u32)num(field(l, 2)); if (g && !g_num && eq(field(l, 0), g)) { *gid = id; g_found = 1; }
        if (!g && name) for (char *m = field(l, 3); m && *m;) { char *c = chr(m, ','); if (c) *c++ = 0; if (eq(m, name) && *ng < 63) groups[(*ng)++] = id; m = c; }
    }
    if (!g_found) refuse(125, cat("the image has no group ", g, NULL));
}
static void expand_glob(int from, const char *prefix, const char *rest, const char **list, int *n) {
    while (*rest == '/') rest++;
    if (!*rest) {
        if (*n >= 8191) stop("COPY matches too many files");
        list[(*n)++] = *prefix ? prefix : ".";
        return;
    }
    const char *slash = chr(rest, '/');
    char *seg = cat(rest, NULL);
    const char *tail = NULL;
    if (slash) { seg[slash - rest] = 0; tail = slash + 1; while (*tail == '/') tail++; if (!*tail) tail = NULL; }
    if (!chr(seg, '*') && !chr(seg, '?') && !chr(seg, '[')) {
        const char *next = *prefix ? cat(prefix, "/", seg, NULL) : seg;
        int chk = open_in(from, next, O_PATH | O_NOFOLLOW);
        if (chk < 0) return;
        close_(chk);
        if (!tail) { if (*n >= 8191) stop("COPY matches too many files"); list[(*n)++] = next; }
        else expand_glob(from, next, tail, list, n);
        return;
    }
    int d = open_in(from, *prefix ? prefix : ".", O_DIRECTORY);
    if (d < 0) return;
    char buf[4096]; i64 k;
    while ((k = SC(61, d, buf, sizeof buf, 0, 0)) > 0) {
        for (i64 at = 0; at < k;) {
            struct dent *e = (struct dent *)(buf + at); at += e->len;
            if (eq(e->name, ".") || eq(e->name, "..")) continue;
            if (!match(seg, e->name)) continue;
            const char *next = *prefix ? cat(prefix, "/", e->name, NULL) : cat(e->name, NULL);
            if (!tail) {
                if (*n >= 8191) stop("COPY matches too many files");
                list[(*n)++] = next;
            } else {
                struct st st;
                if (statat(d, e->name, &st, 0) == 0 && (st.mode & S_IFMT) == S_IFDIR) expand_glob(from, next, tail, list, n);
            }
        }
    }
    close_(d);
}
static void do_copy(int from) {
    const char *dst = q.dst; u64 dl = strlen(dst); struct st s; int is_dir = dl && dst[dl - 1] == '/';
    int has_own = q.own && *q.own;
    if (has_own) {
        u32 g[64]; int gn = 0; const char *h;
        own_uid = 0; own_gid = 0;
        find_user(q.own, &own_uid, &own_gid, g, &gn, &h);
        if (!chr(q.own, ':') && own_gid == 0 && own_uid != 0 && eq(h, "/")) own_gid = own_uid;
    }
    if (q.mode && *q.mode) own_mode=q.mode;
    const char **list = alloc(sizeof(char *) * 8192); int n = 0;
    for (int i = 0; i < q.ns; i++) {
        const char *p = q.src[i]; while (*p == '/') p++;
        if (!chr(p, '*') && !chr(p, '?') && !chr(p, '[')) {
            if (n >= 8191) stop("COPY matches too many files");
            list[n++] = *p ? p : "."; continue;
        }
        int was = n;
        expand_glob(from, "", p, list, &n);
        if (n == was) stop(cat("COPY: nothing matches ", q.src[i], NULL));
    }
    if (n > 1 && !is_dir) stop("COPY of several files needs a folder ending in / as its target");
    if (!is_dir && statat(AT_CWD, dst, &s, 0) == 0 && (s.mode & S_IFMT) == S_IFDIR) is_dir = 1;
    for (int i = 0; i < n; i++) {
        dst=q.dst; source_prefix=dst;
        if (q.parents) {
            const char *rel=list[i];
            for (const char *p=rel; *p; p++) {
                if (after(p,"/./")) rel=p+3;
                if ((p==list[i] || p[-1]=='/') && after(p,"..") && (!p[2] || p[2]=='/')) stop("invalid COPY --parents path");
            }
            dst=cat(q.dst,"/",rel,NULL);
        }
        int f = open_in(from, list[i], O_PATH); if (f < 0) stop(cat("COPY: ", list[i], ": ", reason(f), NULL));
        statat(f, "", &s, EMPTY_PATH);
        if ((s.mode & S_IFMT) == S_IFDIR) {
            i64 r = mkdirs_own(dst, 0755, has_own, own_uid, own_gid); if (r < 0) stop(cat("cannot make ", dst, ": ", reason(r), NULL));
            int a = open_in(from, list[i], O_DIRECTORY), b = (int)open_(dst, O_DIRECTORY, 0); if (a < 0 || b < 0) stop(cat("cannot open ", list[i], NULL));
            if (own_mode && SC(52,b,copy_mode(s.mode),0,0,0)) stop("cannot set directory mode");
            source_prefix=dst;copy_children(a, b,dst); close_(a); close_(b);
        } else {
            const char *b = rchr(list[i], '/'); b = b ? b + 1 : list[i]; const char *to = is_dir && !q.parents ? cat(dst, "/", b, NULL) : dst;
            char *up = cat(to, NULL), *cut = rchr(up, '/'); if (cut && cut != up) { *cut = 0; i64 r = mkdirs_own(up, 0755, has_own, own_uid, own_gid); if (r < 0) stop(cat("cannot make ", up, ": ", reason(r), NULL)); }
            int d = (int)open_(cut && cut != up ? up : "/", O_DIRECTORY, 0); char *sp = cat(list[i], NULL), *sc = rchr(sp, '/'); int sd = from;
            if (sc) { *sc = 0; sd = open_in(from, sp, O_DIRECTORY); }
            if (d < 0 || sd < 0) stop(cat("cannot open the folder of ", to, NULL));
            struct st ls; char *tail = rchr(to, '/'); tail = tail ? tail + 1 : (char *)to;
            if (statat(sd, b, &ls, NOFOLLOW) == 0 && (ls.mode & S_IFMT) == S_IFLNK) {
                int in = open_in(from, list[i], 0);
                if (in < 0) stop(cat("cannot copy ", list[i], ": ", reason(in), NULL));
                struct st ts; statat(in, "", &ts, EMPTY_PATH);
                if ((ts.mode & S_IFMT) == S_IFDIR) {
                    close_(in);
                    i64 r = mkdirs_own(to, 0755, has_own, own_uid, own_gid); if (r < 0) stop(cat("cannot make ", to, ": ", reason(r), NULL));
                    int a = open_in(from, list[i], O_DIRECTORY), dstfd = (int)open_(to, O_DIRECTORY, 0);
                    if (a < 0 || dstfd < 0) stop(cat("cannot open ", list[i], NULL));
                    copy_children(a, dstfd,to); close_(a); close_(dstfd);
                } else {
                    if (statat(d, tail, &ls, NOFOLLOW) == 0) SC(35, d, tail, 0, 0, 0);
                    int out = (int)openat_(d, tail, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600); static u8 bb[FRAME]; i64 k;
                    if (out < 0) { close_(in); stop(cat("cannot copy ", list[i], ": ", reason(out), NULL)); }
                    while ((k = read_(in, bb, FRAME)) > 0) if (write_all(out, bb, (u64)k)) stop("cannot write: no space left on device");
                    if (k < 0) { close_(in); close_(out); SC(35, d, tail, 0, 0, 0); stop(cat("cannot copy ", list[i], ": ", reason(k), NULL)); }
                    SC(55, out, own_uid, own_gid, 0, 0); SC(52, out, copy_mode(ts.mode), 0, 0, 0);
                    close_(in); close_(out);
                }
            } else copy_node(sd, b, d, tail,to);
            if (sc) close_(sd);
            close_(d);
        }
        close_(f);
    }
}
// A minimal PID 1 for --init. Only async-signal-safe syscalls in handlers.
static volatile int init_child;
static void forward_signal(int sig) { if (init_child > 1) kill_(init_child, sig); }
static void reaper(void) {
    int child = (int)fork_(0);
    if (child < 0) refuse(125, "cannot fork init child");
    if (!child) return;
    init_child = child;
    for (int i = 1; i < 32; i++) if (i != 9 && i != 19 && i != SIGCHLD) signal_(i, (u64)forward_signal);
    close_(tell);
    for (;;) {
        int st = 0; i64 p = wait_(-1, &st, 0);
        if (p < 0) exit_(125);
        if (p == child) exit_((st & 127) ? 128 + (st & 127) : (st >> 8) & 255);
    }
}
static void __attribute__((noreturn)) run_child(int in, int out, int err, int from) {
    SC(157, 0, 0, 0, 0, 0);
    for (int s = 1; s < 32; s++) if (s != 9 && s != 19) signal_(s, 0);
    if (q.tty) {
        int m = (int)openat_(AT_CWD, "/dev/pts/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC, 0), zero = 0, n = 0;
        if (m < 0) refuse(125, cat("cannot open a terminal: ", reason(m), NULL));
        SC(29, m, 0x40045431, &zero, 0, 0); SC(29, m, 0x80045430, &n, 0, 0);
        u16 ws[4] = {(u16)q.rows, (u16)q.cols, 0, 0}; SC(29, m, 0x5414, ws, 0, 0);
        in = out = err = (int)openat_(AT_CWD, cat("/dev/pts/", str(n), NULL), O_RDWR | O_NOCTTY | O_CLOEXEC, 0);
        if (in < 0) refuse(125, cat("cannot open a terminal: ", reason(in), NULL));
        char ack; write_(tell, "P", 1); write_all(tell, &m, 4); read_(hear, &ack, 1); close_(m);
        SC(29, in, 0x540E, 0, 0, 0);
    }
    close_(hear);
    SC(24, in, 0, 0, 0, 0); SC(24, out, 1, 0, 0, 0); SC(24, err, 2, 0, 0, 0);
    if (q.internal) {
        SC(166, 022, 0, 0, 0, 0); close_(tell);
        if (eq(q.internal, "copy")) do_copy(from);
        else if (eq(q.internal, "mkdir")) { i64 r = mkdirs(q.dst, 0755); if (r < 0) stop(cat("cannot make ", q.dst, ": ", reason(r), NULL)); }
        else if (eq(q.internal, "tarout")) {
            struct st s; char *p = cat(q.dst, NULL); u64 l = strlen(p); while (l > 1 && p[l - 1] == '/') p[--l] = 0;
            i64 r = statat(AT_CWD, p, &s, NOFOLLOW); if (r < 0) stop(cat(p, ": ", reason(r), NULL));
            tar_begin(1); char *b = rchr(p, '/');
            if (eq(p, "/")) { int fd = (int)open_("/", O_DIRECTORY, 0); tar_children(fd, "", 0); } else tar_node(AT_CWD, p, b ? b + 1 : p, 0);
            tar_end();
        } else if (eq(q.internal,"pathstat")) {
            struct st s; if (statat(AT_CWD,q.dst,&s,NOFOLLOW)) exit_(1);
            u32 mode=s.mode&0777; char link[4097]={0};
            if ((s.mode&S_IFMT)==S_IFDIR) mode|=1u<<31;
            if ((s.mode&S_IFMT)==S_IFLNK) {mode|=1u<<27; if (SC(78,AT_CWD,q.dst,link,4096,0)<0) exit_(1);}
            char *data=cat(str(mode)," ",str(s.size)," ",str(s.mtime),"\n",link,NULL);
            write_all(1,data,strlen(data));
        } else if (eq(q.internal, "tarin")) {
            struct st s; int d; if (statat(AT_CWD, q.dst, &s, 0) || (s.mode & S_IFMT) != S_IFDIR) stop(cat(q.dst, ": no such folder in the container", NULL));
            d = (int)open_(q.dst, O_DIRECTORY, 0); tar_in(0, d);
        } else if (eq(q.internal, "isdir")) { struct st s; exit_(statat(AT_CWD, q.dst, &s, 0) == 0 && (s.mode & S_IFMT) == S_IFDIR ? 0 : 1); }
        exit_(0);
    }
    u32 uid = 0, gid = 0, groups[64]; int ng = 0; const char *home = "/root";
    if (q.user && *q.user) find_user(q.user, &uid, &gid, groups, &ng, &home); else { groups[ng++] = 0; }
    if (!get_env("PATH")) set_env("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    if (!get_env("HOME")) set_env(cat("HOME=", *home ? home : "/", NULL));
    if (q.host && !get_env("HOSTNAME")) set_env(cat("HOSTNAME=", q.host, NULL));
    const char *cwd = q.cwd && *q.cwd ? q.cwd : "/"; i64 r;
    if (*cwd != '/') cwd = cat("/", cwd, NULL);
    mkdirs(cwd, 0755); if ((r = SC(49, cwd, 0, 0, 0, 0)) < 0) refuse(125, cat("cannot enter ", cwd, ": ", reason(r), NULL));
    for (const char *p=q.rlimits;p;) {
        const char *a=chr(p,':'), *b=a?chr(a+1,':'):NULL;
        if (!b) refuse(125,"bad ulimit");
        u64 pair[2]={num(a+1),num(b+1)};
        if (SC(261,0,num(p),pair,0,0)) refuse(125,"cannot set ulimit");
        p=chr(b,','); if (p) p++;
    }
    // Drop from the bounding set before setuid; exec recomputes the root
    // permitted/effective sets from this bound. Keep setup privileges until then.
    if (q.caps) {
        u64 mask=num(q.caps);
        for (int i=0;i<64 && SC(167,23,i,0,0,0)>=0;i++) {
            if (!(mask&(1ULL<<i)) && SC(167,24,i,0,0,0)) refuse(125,"cannot restrict capabilities");
        }
    }
    if (q.tty) SC(55, 0, uid, 5, 0, 0);
    if (SC(159, ng, groups, 0, 0, 0) < 0 || SC(144, gid, 0, 0, 0, 0) < 0 || SC(146, uid, 0, 0, 0, 0) < 0) refuse(125, "cannot change to the user");
    q.args[q.na] = NULL; q.env[q.ne] = NULL; SC(166, 022, 0, 0, 0, 0);
    if (q.init) reaper();
    if (!q.na) refuse(125, "there is no command to run");
    const char *cmd = q.args[0]; r = -ENOENT;
    if (chr(cmd, '/')) r = SC(221, cmd, q.args, q.env, 0, 0);
    else for (const char *p = get_env("PATH"); p;) {
        char *d = cat(p, NULL), *e = chr(d, ':'); if (e) *e = 0;
        i64 x = SC(221, cat(*d ? d : ".", "/", cmd, NULL), q.args, q.env, 0, 0); if (x != -ENOENT && x != -ENOTDIR) r = x;
        e = chr(p, ':'); p = e ? e + 1 : NULL;
    }
    refuse(r == -ENOENT ? 127 : 126, r == -ENOENT ? cat(cmd, ": command not found", NULL) : cat("cannot run ", cmd, ": ", reason(r), NULL));
}

// ---- The parent of a container: moves its input and output, and reports how it ended ----
// Store the UTC receipt time with each line at capture, not at logs -t.
// A 31-byte fixed prefix makes stripping timestamps independent of framing.
#define STAMP 31
static char *log_stamp(void) {
    struct ts t; SC(113, 0, &t, 0, 0, 0);
    int day = t.s / 86400, year = 1970, month = 0;
    int days[] = {31,28,31,30,31,30,31,31,30,31,30,31};
    for (;;) {
        int leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
        if (day < 365 + leap) { days[1] += leap; break; }
        day -= 365 + leap; year++;
    }
    while (month < 11 && day >= days[month]) day -= days[month++];
    static char stamp[] = "0000-00-00T00:00:00.000000000Z ";
    int fields[] = {year, month + 1, day + 1, t.s / 3600 % 24, t.s / 60 % 60, t.s % 60, t.n};
    int pos = 0;
    for (int i = 0; i < 7; i++) {
        int width = !i ? 4 : i == 6 ? 9 : 2;
        for (int j = width; j > 0; j--) { stamp[pos+j-1] = '0' + fields[i] % 10; fields[i] /= 10; }
        pos += width + 1;
    }
    return stamp;
}
static int log_fd = -1; static i64 log_n; static char *log_path;
static void log_chunk(const u8 *b, u32 n) {
    if (log_fd >= 0) {
        if (log_n + (i64)n > LOG_MAX) {
            static u8 tmpb[FRAME];
            i64 keep = LOG_MAX / 2;
            if ((i64)n >= LOG_MAX) { b += n - LOG_MAX; n = LOG_MAX; keep = 0; }
            else if (keep + (i64)n > LOG_MAX) keep = LOG_MAX - (i64)n;
            if (keep > log_n) keep = log_n;
            char *ltmp = log_path ? cat(log_path, ".tmp", NULL) : NULL;
            int nfd = ltmp ? (int)open_(ltmp, O_RDWR | O_CREAT | O_TRUNC, 0600) : -1;
            if (nfd >= 0) {
                if (keep > 0) {
                    SC(62, log_fd, log_n - keep, 0, 0, 0);
                    i64 left = keep;
                    while (left > 0) {
                        i64 k = read_(log_fd, tmpb, (u64)(left > FRAME ? FRAME : left));
                        if (k <= 0) break;
                        write_all(nfd, tmpb, (u64)k);
                        left -= k;
                    }
                    keep -= left;
                }
                write_all(nfd, b, n);
                SC(38, AT_CWD, ltmp, AT_CWD, log_path, 0);
                close_(log_fd);
                log_fd = nfd;
                log_n = keep + (i64)n;
                return;
            }
            SC(46, log_fd, 0, 0, 0, 0); SC(62, log_fd, 0, 0, 0, 0); log_n = 0;
        }
        write_all(log_fd, b, n); log_n += n;
    }
}
static void output(u8 type, const u8 *b, u32 n) {
    if (log_fd < 0) { frame(type, b, n); return; }
    static int line = 1;
    static u8 out[FRAME];
    char *stamp = log_stamp(); u32 at = 0;
    for (u32 i = 0; i < n; i++) {
        if (at + STAMP + 1 > FRAME) { log_chunk(out, at); at = 0; }
        if (line) { memcpy(out + at, stamp, STAMP); at += STAMP; }
        out[at++] = b[i]; line = b[i] == '\n';
    }
    if (at) log_chunk(out, at);
}
#define PEND_CAP (FRAME * 4)
static i64 recv_nb(int fd, void *buf, u64 n) {
    i64 r; do r = sc6(207, fd, (i64)buf, (i64)n, 0x40, 0, 0); while (r == -EINTR);
    return r;
}
static int supervise(i64 pid, int in, int out, int err) {
    static u8 b[FRAME], pend[PEND_CAP], ctrl[FRAME];
    u32 pn = 0, po = 0; int owe=0;
    u8 in_h[5]; u32 ih = 0, want = 0, ib = 0;
    int pidfd = (int)SC(434, pid, 0, 0, 0, 0), eof = 0, gone = 0, status = 0;
    char *end_input=q.detach && !q.tty && in>=0 ? cat("/run/c/",q.name,"/eof",NULL) : NULL;
    if (in >= 0) SC(25, in, 4, O_NONBLOCK | O_RDWR, 0, 0);
    while (!gone || out >= 0 || err >= 0) {
        if (po > 0 && po == pn) pn = po = 0;
        else if (po > 0 && ih == 5 && in_h[0] == 'I' && pn + want > PEND_CAP) { memmove(pend, pend + po, pn - po); pn -= po; po = 0; }
        if (owe && pn==po) { frame('A',"",0); owe=0; }
        int can_read = !(ih == 5 && in_h[0] == 'I' && in >= 0 && (pn - po) + want > PEND_CAP);
        int want_out = in >= 0 && (pn > po || (eof && q.tty));
        struct pfd p[5] = {{conn, can_read ? 1 : 0, 0}, {out, 1, 0}, {err, 1, 0}, {gone ? -1 : pidfd, 1, 0}, {want_out ? in : -1, 4, 0}};
        i64 r = poll_(p, 5, gone ? 50 : end_input ? 100 : -1);
        if (end_input && !unlink_(end_input)) {close_(in); in=-1; end_input=NULL;}
        if (r == -EINTR) continue;
        if (gone && r == 0) break;
        for (int i = 1; i <= 2; i++) if (p[i].rev) {
            int *fd = i == 1 ? &out : &err;
            i64 n = read_(*fd, b, FRAME);
            if (n > 0) output(i == 1 ? 'O' : 'e', b, (u32)n);
            else if (n != -EAGAIN) { if (*fd != in) close_(*fd); *fd = -1; }
        }
        if (p[4].rev && in >= 0) {
            if (pn > po) {
                i64 n = write_(in, pend + po, pn - po);
                if (n > 0) po += (u32)n;
                else if (n != -EAGAIN) { po = pn = 0; eof = 0; if (in != out) close_(in); in = -1; }
                if (po == pn) pn = po = 0;
            }
            if (pn == po && eof && in >= 0) {
                if (q.tty) {
                    i64 w = write_(in, "\4", 1);
                    if (w == 1) eof = 0;
                    else if (w != -EAGAIN) { eof = 0; if (in != out) close_(in); in = -1; }
                } else { if (in != out) close_(in); in = -1; eof = 0; }
            }
        } else if (pn == po && eof && in >= 0 && !q.tty) {
            if (in != out) close_(in); in = -1; eof = 0;
        }
        if (p[0].rev && conn >= 0) {
            if ((p[0].rev & (8 | 16)) && !(p[0].rev & 1)) { close_(conn); conn = -1; kill_(pid, SIGKILL); }
            while (conn >= 0) {
                if (ih < 5) {
                    i64 k = recv_nb(conn, in_h + ih, 5 - ih);
                    if (k == -EAGAIN) break;
                    if (k <= 0) { close_(conn); conn = -1; kill_(pid, SIGKILL); break; }
                    ih += (u32)k;
                    if (ih < 5) break;
                    memcpy(&want, in_h + 1, 4); ib = 0;
                    if (want > FRAME) { close_(conn); conn = -1; kill_(pid, SIGKILL); break; }
                }
                if (in_h[0] == 'I' && in >= 0) {
                    if (po > 0 && pn + want > PEND_CAP) { memmove(pend, pend + po, pn - po); pn -= po; po = 0; }
                    if (pn + want > PEND_CAP) break;
                }
                if (ib < want) {
                    u8 *dst = ctrl + ib;
                    i64 k = recv_nb(conn, dst, want - ib);
                    if (k == -EAGAIN) break;
                    if (k <= 0) { close_(conn); conn = -1; kill_(pid, SIGKILL); break; }
                    ib += (u32)k;
                    if (ib < want) break;
                }
                u8 ft = in_h[0]; u32 flen = want;
                ih = 0; want = 0; ib = 0;
                if (ft == 'I') { if (q.credit) owe=1; if (in >= 0) { memcpy(pend+pn,ctrl,flen); pn += flen; } }
                else if (ft == 'E') {
                    eof = 1;
                    if (pn == po && in >= 0 && !q.tty) { if (in != out) close_(in); in = -1; eof = 0; }
                } else if (ft == 'W' && flen == 4 && in >= 0) {
                    u16 ws[4] = {0, 0, 0, 0}; memcpy(ws, ctrl, 4); SC(29, in, 0x5414, ws, 0, 0);
                } else if (ft == 'K' && flen == 1) {
                    kill_(pid, ctrl[0]);
                }
            }
        }
        if (p[3].rev && !gone) { wait_(pid, &status, 0); gone = 1; }
    }
    if (in >= 0) { close_(in); if (out == in) out = -1; }
    if (out >= 0) close_(out);
    if (err >= 0) close_(err);
    close_(pidfd);
    return (status & 127) ? 128 + (status & 127) : (status >> 8) & 255;
}
// Iterative postorder. Reopen parents below the pinned root, not via ..
// (a concurrent rename must not redirect deletion outside the upper).
static void discard_children(int root) {
    struct level {struct level *up; u64 mark; i64 size,at,next; const char *path,*name; char buf[4096];};
    u64 start=used;
    struct level *level=alloc(sizeof *level); int fd=root;
    level->path="";level->up=NULL;level->at=level->size=0;
    for (;;) {
        if (level->at==level->size) {
            level->size=SC(61,fd,level->buf,sizeof level->buf,0,0);level->at=0;
            if (level->size<=0) {
                if (!level->up) break;
                const char *leaf=level->name;
                close_(fd);used=level->mark;level=level->up;fd=root;
                if (level->up) {
                    u64 how[3]={O_DIRECTORY|O_CLOEXEC,0,12};
                    fd=SC(437,root,level->path,how,24,0);
                    if (fd<0 || SC(62,fd,level->next,0,0,0)<0) {close_(fd);break;}
                }
                SC(35,fd,leaf,0x200,0,0);continue;
            }
            level->next=SC(62,fd,0,1,0,0);
        }
        struct dent *e=(void *)(level->buf+level->at);level->at+=e->len;
        if (eq(e->name,".") || eq(e->name,"..")) continue;
        int child=openat_(fd,e->name,O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC,0);
        if (child<0) {SC(35,fd,e->name,0,0,0);continue;}
        if (fd!=root) close_(fd);
        fd=child; u64 mark=used;
        struct level *down=alloc(sizeof *down);
        down->up=level;down->path=*level->path ? cat(level->path,"/",e->name,NULL) : cat(e->name,NULL);
        down->name=e->name;down->mark=mark;down->at=down->size=0;level=down;
    }
    used=start;
}
static void forget(const char *dir) {
    int rw=open_(cat(dir,"/rw",NULL),O_DIRECTORY|O_NOFOLLOW,0);
    if (rw>=0) { discard_children(rw); close_(rw); }
    for (int i = 0; i < q.nsecret; i++) unlink_(cat(dir, "/secret", str(i), NULL));
    const char *f[] = {"/pid", "/exit", "/info", "/defaults", "/log", "/log.tmp", "/resolv", "/hosts", "/hostname", "/ip", "/meta", "/request", "/guard", "/result", "/terminal", "/eof", "/health", "/health.tmp", "/stop", "/restart"};
    for (u64 i = 0; i < sizeof f / sizeof *f; i++) unlink_(cat(dir, f[i], NULL));
    const char *d[] = {"/rw", "/root", "/from", ""}; for (int i = 0; i < 4; i++) SC(35, AT_CWD, cat(dir, d[i], NULL), 0x200, 0, 0);
}
static int resuming;
static char *c_dir, *c_root, *c_rw, *c_from;
static void close_sockets(void);
static void cleanup_container(void) {
    close_sockets();
    if (c_dir && endpoint) unlink_(endpoint);
    if (c_from) { SC(39, c_from, 2, 0, 0, 0); c_from = NULL; }
    if (c_root) { SC(39, c_root, 2, 0, 0, 0); c_root = NULL; }
    if (c_rw) { SC(39, c_rw, 2, 0, 0, 0); c_rw = NULL; }
    if (c_dir) { SC(35, AT_CWD, cat("/sys/fs/cgroup/linack/", q.name, NULL), 0x200, 0, 0); if (resuming) spill_text(cat(c_dir,"/exit",NULL),"125"); else forget(c_dir); c_dir = NULL; }
}
static void wait_net(void) {
    struct st s; for (int i = 0; i < 3000; i++) { if (!statat(AT_CWD, "/run/net-ready", &s, 0)) return; if (!statat(AT_CWD, "/run/net-failed", &s, 0)) fatal("the microVM got no network address; use --network none to run without a network"); sleep_ms(5); }
    fatal("the microVM got no network address in 15 seconds");
}
static char mounted_tags[64][65]; static int nmounted_tags;
// Sparse ext filesystem for Linux ownership, hard links and case-sensitive
// names on named volumes. Fixed layout: 32 groups, 4 KiB blocks, 8192
// 256-byte inodes/group. A 16 MiB internal JBD2 journal in group zero. Only initialize
// a new, exclusive file. Existing images are never reformatted.
static int block_write(int fd, u32 index, void *page) {
    return SC(68,fd,page,4096,(u64)index*4096,0)!=4096;
}
static int format_volume(int fd, int block_device) {
    enum { groups=32, blocks=32768, inodes=8192, first=4+inodes/16 };
    // 12 direct, 1024 indirect and 3060 doubly indirect data blocks.
    enum { journal=first+1, count=4096, indirect=journal+count, extra=count+5 };
    static u8 sb[4096], desc[4096], buf[4096];
    memset(sb,0,sizeof sb); memset(desc,0,sizeof desc);
    if (!block_device && SC(46,fd,(u64)groups*blocks*4096,0,0,0)) return -1;
    u32 *s=(void *)sb;
    s[0]=groups*inodes; s[1]=groups*blocks; s[3]=groups*(blocks-first)-1-extra; s[4]=groups*inodes-10;
    s[6]=s[7]=2; s[8]=s[9]=blocks; s[10]=inodes; s[12]=now_s();
    s[13]=0xffff0000; s[14]=0x1ef53; s[15]=1; s[16]=now_s(); s[19]=1; s[21]=11; s[22]=256;
    s[23]=4; s[56]=8; s[24]=2; s[25]=2; SC(278,s+26,16,0,0,0);
    for (int g=0; g<groups; g++) {
        u32 base=g*blocks, *d=(void *)(desc+g*32);
        d[0]=base+2; d[1]=base+3; d[2]=base+4;
        d[3]=(blocks-first-(g?0:1+extra)) | ((inodes-(g?0:10))<<16); d[4]=!g;
    }
    for (int g=0; g<groups; g++) {
        u32 base=g*blocks; s[22]=256 | (g<<16);
        if (g && block_write(fd,base,sb)) return -1;
        if (block_write(fd,base+1,desc)) return -1;
        memset(buf,0,sizeof buf);
        for (int i=0; i<first+(g?0:1+extra); i++) buf[i/8]|=1<<(i%8);
        if (block_write(fd,base+2,buf)) return -1;
        memset(buf,0,sizeof buf); memset(buf+inodes/8,255,4096-inodes/8);
        if (!g) { buf[0]=255; buf[1]=3; }
        if (block_write(fd,base+3,buf)) return -1;
    }
    memset(buf,0,sizeof buf); u32 *inode=(void *)(buf+256);
    inode[0]=0040755; inode[1]=4096; inode[2]=inode[3]=inode[4]=now_s(); inode[6]=2<<16; inode[7]=8; inode[10]=first;
    u32 *j=(void *)(buf+7*256); // inode 8
    j[0]=0100600; j[1]=count*4096; j[2]=j[3]=j[4]=now_s(); j[6]=1<<16; j[7]=extra*8;
    for (int i=0;i<12;i++) j[10+i]=journal+i;
    j[22]=indirect; j[23]=indirect+1;
    if (block_write(fd,4,buf)) return -1;
    u32 *p=(void *)buf;
    for (int i=0;i<1024;i++) p[i]=journal+12+i;
    if (block_write(fd,indirect,buf)) return -1;
    memset(buf,0,sizeof buf);
    for (int i=0;i<3;i++) p[i]=indirect+2+i;
    if (block_write(fd,indirect+1,buf)) return -1;
    for (int i=0;i<3;i++) {
        for (int k=0;k<1024;k++) {int n=1036+1024*i+k;p[k]=n<count?journal+n:0;}
        if (block_write(fd,indirect+2+i,buf)) return -1;
    }
    // A clean journal superblock, all fields in network byte order.
    memset(buf,0,sizeof buf);
    p[0]=__builtin_bswap32(0xc03b3998);p[1]=__builtin_bswap32(4);
    p[3]=p[4]=__builtin_bswap32(count);p[5]=p[6]=p[16]=__builtin_bswap32(1);
    memcpy(p+12,s+26,16);
    if (block_write(fd,journal,buf)) return -1;
    memset(buf,0,sizeof buf); u32 *dir=(void *)buf;
    dir[0]=2; dir[1]=0x0201000c; dir[2]='.'; dir[3]=2; dir[4]=0x02020ff4; dir[5]=0x2e2e;
    if (block_write(fd,first,buf)) return -1;
    s[22]=256;
    return SC(68,fd,sb,1024,1024,0)==1024 && !SC(82,fd,0,0,0,0) ? 0 : -1;
}
static char *disk_mounts[64]; static int ndisks;
static void flush_volumes(void) {
    while (ndisks) {
        char *at=disk_mounts[--ndisks];
        int fd=open_(at,O_DIRECTORY,0);
        if (fd>=0) { SC(267,fd,0,0,0,0); close_(fd); }
        SC(39,at,0,0,0,0);
    }
}
static int disk_has_journal(int fd) {
    u8 sb[1024];
    if (SC(67, fd, sb, sizeof sb, 1024, 0) != sizeof sb) return -1;
    u16 magic; u32 compat;
    memcpy(&magic, sb + 56, 2);
    memcpy(&compat, sb + 92, 4);
    if (magic != 0xef53) return -1;
    return (compat & 4) ? 1 : 0;
}
struct mig_link { u64 dev, ino; char *rel; struct mig_link *next; };
static struct mig_link *mig_links[1024];
static int mig_copy_xattrs(int src, int dst) {
    static char names[65536], val[65536];
    i64 n = SC(13, src, names, sizeof names, 0, 0);
    if (n == -95 || n == 0) return 0;
    if (n < 0) return -1;
    for (i64 i = 0; i < n; i += strlen(names + i) + 1) {
        char *key = names + i;
        i64 sz = SC(10, src, key, val, sizeof val, 0);
        if (sz < 0) return -1;
        i64 r = SC(7, dst, key, val, sz, 0);
        if (r < 0 && r != -95) return -1;
    }
    return 0;
}
static int mig_copy_dir(int dst_root, int sdir, int ddir, const char *rel, u64 *copied) {
    u8 *buf = alloc(8192);
    i64 n;
    while ((n = SC(61, sdir, buf, 8192, 0, 0)) > 0) {
        for (i64 at = 0; at < n;) {
            struct dent *e = (struct dent *)(buf + at);
            at += e->len;
            if (eq(e->name, ".") || eq(e->name, "..")) continue;
            if (!*rel && eq(e->name, "lost+found")) continue;
            u64 mark = used;
            struct st s;
            if (statat(sdir, e->name, &s, NOFOLLOW) < 0) return -1;
            u32 kind = s.mode & S_IFMT;
            u32 mode = s.mode & 07777;
            struct ts times[2] = {{s.atime, (i64)s.atn}, {s.mtime, (i64)s.mtn}};
            char *child_rel = *rel ? cat(rel, "/", e->name, NULL) : cat(e->name, NULL);
            if (kind == S_IFDIR) {
                i64 r = SC(34, ddir, e->name, mode & 0777, 0, 0);
                if (r < 0 && r != -EEXIST) return -1;
                int sf = (int)openat_(sdir, e->name, O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0);
                int df = (int)openat_(ddir, e->name, O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0);
                if (sf < 0 || df < 0) { close_(sf); close_(df); return -1; }
                if (mig_copy_dir(dst_root, sf, df, child_rel, copied) < 0) { close_(sf); close_(df); return -1; }
                if (mig_copy_xattrs(sf, df) < 0) { close_(sf); close_(df); return -1; }
                SC(55, df, s.uid, s.gid, 0, 0);
                SC(52, df, mode, 0, 0, 0);
                SC(88, df, NULL, times, 0, 0);
                close_(sf); close_(df);
                (*copied)++;
            } else if (kind == S_IFLNK) {
                char *lnk = alloc(4097);
                i64 l = SC(78, sdir, e->name, lnk, 4096, 0);
                if (l < 0) return -1;
                lnk[l] = 0;
                if (SC(36, lnk, ddir, e->name, 0, 0) < 0) return -1;
                SC(54, ddir, e->name, s.uid, s.gid, NOFOLLOW);
                SC(88, ddir, e->name, times, NOFOLLOW, 0);
                (*copied)++;
            } else if (kind == S_IFREG) {
                int linked = 0;
                if (s.nlink > 1) {
                    struct mig_link **bkt = &mig_links[(s.ino ^ s.dev) & 1023];
                    for (struct mig_link *x = *bkt; x; x = x->next) {
                        if (x->ino == s.ino && x->dev == s.dev) {
                            if (SC(37, dst_root, x->rel, ddir, e->name, 0) < 0) return -1;
                            linked = 1;
                            break;
                        }
                    }
                    if (!linked) {
                        int sf = (int)openat_(sdir, e->name, O_CLOEXEC | O_NOFOLLOW, 0);
                        int df = (int)openat_(ddir, e->name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
                        if (sf < 0 || df < 0) { close_(sf); close_(df); return -1; }
                        static u8 fb[FRAME]; i64 k;
                        while ((k = read_(sf, fb, FRAME)) > 0) if (write_all(df, fb, (u64)k)) { close_(sf); close_(df); return -1; }
                        if (k < 0 || mig_copy_xattrs(sf, df) < 0) { close_(sf); close_(df); return -1; }
                        SC(55, df, s.uid, s.gid, 0, 0);
                        SC(52, df, mode, 0, 0, 0);
                        SC(88, df, NULL, times, 0, 0);
                        close_(sf); close_(df);
                        // Persist hardlink target in arena beyond this iteration's mark
                        u64 rlen = strlen(child_rel) + 1;
                        struct mig_link *node = (struct mig_link *)(void *)alloc(sizeof(*node) + rlen);
                        node->dev = s.dev; node->ino = s.ino; node->rel = (char *)(node + 1);
                        memcpy(node->rel, child_rel, rlen);
                        node->next = *bkt; *bkt = node;
                        (*copied)++;
                        continue; // keep node in arena
                    }
                } else {
                    int sf = (int)openat_(sdir, e->name, O_CLOEXEC | O_NOFOLLOW, 0);
                    int df = (int)openat_(ddir, e->name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
                    if (sf < 0 || df < 0) { close_(sf); close_(df); return -1; }
                    static u8 fb[FRAME]; i64 k;
                    while ((k = read_(sf, fb, FRAME)) > 0) if (write_all(df, fb, (u64)k)) { close_(sf); close_(df); return -1; }
                    if (k < 0 || mig_copy_xattrs(sf, df) < 0) { close_(sf); close_(df); return -1; }
                    SC(55, df, s.uid, s.gid, 0, 0);
                    SC(52, df, mode, 0, 0, 0);
                    SC(88, df, NULL, times, 0, 0);
                    close_(sf); close_(df);
                }
                (*copied)++;
            } else {
                if (SC(33, ddir, e->name, s.mode, s.rdev, 0) < 0) return -1;
                SC(54, ddir, e->name, s.uid, s.gid, NOFOLLOW);
                SC(53, ddir, e->name, mode, 0, 0);
                SC(88, ddir, e->name, times, NOFOLLOW, 0);
                (*copied)++;
            }
            used = mark;
        }
    }
    return n < 0 ? -1 : 0;
}
static int attach_loop(int back_fd, int ro, char **out_dev) {
    int ctl = open_("/dev/loop-control", O_RDWR, 0);
    if (ctl < 0) return -1;
    for (int tries = 0; tries < 64; tries++) {
        i64 n = SC(29, ctl, 0x4C82, 0, 0, 0);
        if (n < 0) break;
        char *dev = cat("/dev/loop", str(n), NULL);
        int fd = open_(dev, ro ? 0 : O_RDWR, 0);
        if (fd < 0) { sleep_ms(1); continue; }
        struct loop_config c = {.fd = (u32)back_fd, .block = 4096, .info.flags = (u32)(4 | (ro ? 1 : 0))};
        i64 r = SC(29, fd, 0x4C0A, &c, 0, 0);
        if (r == -16) { close_(fd); continue; }
        if (!r) { close_(ctl); *out_dev = dev; return fd; }
        close_(fd);
        break;
    }
    close_(ctl);
    return -1;
}
static int migrate_ext_mounts(const char *old_dev, const char *new_dev, int new_fd, const char *old_mnt, const char *new_mnt) {
    mkdir_(old_mnt, 0700); mkdir_(new_mnt, 0700);
    if (mount_(old_dev, old_mnt, "ext4", MS_RDONLY | MS_NODEV | MS_NOSUID, NULL)) return -1;
    if (mount_(new_dev, new_mnt, "ext4", MS_NODEV | MS_NOSUID, "errors=remount-ro")) {
        SC(39, old_mnt, 0, 0, 0, 0);
        return -1;
    }
    int sfd = (int)open_(old_mnt, O_DIRECTORY | O_CLOEXEC, 0);
    int dfd = (int)open_(new_mnt, O_DIRECTORY | O_CLOEXEC, 0);
    memset(mig_links, 0, sizeof mig_links);
    u64 copied = 0;
    int rc = (sfd >= 0 && dfd >= 0) ? mig_copy_dir(dfd, sfd, dfd, "", &copied) : -1;
    if (rc == 0) {
        struct st rs;
        if (!statat(sfd, "", &rs, EMPTY_PATH)) {
            SC(55, dfd, rs.uid, rs.gid, 0, 0);
            SC(52, dfd, rs.mode & 07777, 0, 0, 0);
        }
        if (SC(267, dfd, 0, 0, 0, 0)) rc = -1;
    }
    close_(sfd); close_(dfd);
    if (SC(39, new_mnt, 0, 0, 0, 0)) rc = -1;
    SC(39, old_mnt, 0, 0, 0, 0);
    if (rc == 0 && new_fd >= 0 && (SC(82, new_fd, 0, 0, 0, 0) || disk_has_journal(new_fd) != 1)) rc = -1;
    if (rc == 0) {
        // Prove the new journaled ext4 disk mounts cleanly after sync and unmount.
        if (mount_(new_dev, new_mnt, "ext4", MS_NODEV | MS_NOSUID, "errors=remount-ro")) return -1;
        int check = (int)open_(new_mnt, O_DIRECTORY | O_CLOEXEC, 0);
        if (check < 0) { SC(39, new_mnt, 0, 0, 0, 0); return -1; }
        close_(check);
        if (SC(39, new_mnt, 0, 0, 0, 0)) return -1;
    }
    return rc;
}

static char *linux_volume(char *at, int ro) {
    char *path=cat(at,"/data.ext",NULL);
    int back=open_(path,O_RDWR|O_NOFOLLOW|O_CREAT|O_EXCL,0600);
    if (back>=0) {
        if (format_volume(back,0)) { unlink_(path); fatal("cannot initialize volume"); }
    } else if (back==-EEXIST) {
        back=open_(path,(ro ? 0 : O_RDWR)|O_NOFOLLOW,0600);
        if (back>=0 && !ro && disk_has_journal(back)==0) {
            char *mig=cat(at,"/data.ext.migrating",NULL);
            unlink_(mig);
            int nfd=open_(mig,O_RDWR|O_NOFOLLOW|O_CREAT|O_EXCL,0600);
            char *odev=NULL, *ndev=NULL;
            int olfd = -1, nlfd = -1;
            int ok = nfd>=0 && !format_volume(nfd,0) && (olfd=attach_loop(back,1,&odev))>=0 && (nlfd=attach_loop(nfd,0,&ndev))>=0 &&
                !migrate_ext_mounts(odev,ndev,nfd,"/run/vol/mig-old","/run/vol/mig-new");
            close_(olfd); close_(nlfd); close_(nfd);
            if (!ok) { unlink_(mig); close_(back); fatal("cannot migrate unjournaled volume; kept original disk"); }
            close_(back);
            if (SC(38,AT_CWD,mig,AT_CWD,path,0)<0) { unlink_(mig); fatal("cannot swap migrated volume; kept original disk"); }
            back=open_(path,O_RDWR|O_NOFOLLOW,0600);
        }
    }
    if (back<0) fatal(cat("cannot open volume: ",reason(back),NULL));
    char *mnt=cat("/run/vol/d",str(ntrees),NULL); mkdir_(mnt,0700);
    char *dev=NULL;
    int lfd = attach_loop(back, ro, &dev);
    i64 r = lfd < 0 ? -1 : mount_(dev,mnt,"ext4",(ro ? MS_RDONLY : 0)|MS_NODEV|MS_NOSUID,ro ? NULL : "errors=remount-ro");
    close_(lfd); close_(back);
    if (r) fatal(cat("cannot mount volume: ",reason(r),NULL));
    disk_mounts[ndisks++]=mnt; return mnt;
}
// Unix socket mounts live outside the layer. A per-request opaque token
// selects a host-approved endpoint; never expose a host directory.
static int socket_workers[64], nworkers;
static void close_sockets(void) {
    for (int i=0;i<nworkers;i++) {
        int status; kill_(socket_workers[i],SIGKILL); wait_(socket_workers[i],&status,0);
    }
    nworkers=0;
}
static void socket_tree(const char *token,const char *to) {
    if (strlen(token)!=48 || !plain_name(token) || *to!='/') fatal(cat("invalid socket mount: ",str(strlen(token))," to ",to,NULL));
    char *path=cat("/run/sock-",token,NULL); unlink_(path);
    struct {u16 family; char path[108];} addr={1,{0}};
    memcpy(addr.path,path,strlen(path));
    int listener=SC(198,1,1|O_CLOEXEC,0,0,0);
    if (listener<0 || SC(200,listener,&addr,sizeof addr,0,0)<0 || SC(201,listener,64,0,0,0)<0 || SC(53,AT_CWD,path,0600,0,0)<0) fatal("cannot bind forwarded socket");
    take_tree(path,to,0);
    int worker=fork_(0);
    if (worker<0) fatal("cannot start socket forwarder");
    if (worker) {socket_workers[nworkers++]=worker; close_(listener); return;}
    SC(167,1,SIGKILL,0,0,0); close_(conn); signal_(SIGCHLD,1);
    for (;;) {
        int c=SC(242,listener,0,0,O_CLOEXEC,0);
        if (c<0) exit_(0);
        if (!fork_(0)) {
            SC(167,1,SIGKILL,0,0,0); signal_(SIGCHLD,0);close_(listener);
            u8 addr[16]={0}; int fd=to_mac(1,addr);
            if (fd<0 || write_all(fd,token,48)) exit_(1);
            both_ways(c,fd);
        }
        close_(c);
    }
}
static void mount_volume(const char *v) {  // tag|name in the share|guest path|ro or rw
    char *tag = cat(v, NULL), *name = chr(tag, '|'); if (!name) fatal("bad volume"); *name++ = 0;
    char *to = chr(name, '|'); if (!to) fatal("bad volume"); *to++ = 0; char *how = rchr(to, '|'); if (!how) fatal("bad volume"); *how++ = 0;
    if (eq(tag,"socket")) {socket_tree(name,to);return;}
    if (!plain_name(tag) || strlen(tag) > 64) fatal("bad volume");
    if (*name) check_rel_path(name);
    char *at = cat("/run/vol/", tag, NULL); mkdirs("/run/vol", 0700); mkdir_(at, 0700);
    int already = 0;
    for (int i = 0; i < nmounted_tags; i++) if (eq(mounted_tags[i], tag)) { already = 1; break; }
    if (!already) {
        i64 r = mount_(tag, at, "virtiofs", 0, NULL);
        if (r < 0) fatal(cat("cannot mount the shared folder for ", to, ": ", reason(r), NULL));
        if (nmounted_tags < 64) memcpy(mounted_tags[nmounted_tags++], tag, strlen(tag) + 1);
    }
    if (*name) at = cat(at, "/", name, NULL);
    if (eq(how, "seed")) { if (nseeds >= 16) fatal("too many archive seeds"); int fd = (int)open_(at, O_CLOEXEC, 0); if (fd < 0) fatal("cannot open archive seed"); seeds[nseeds].fd = fd; seeds[nseeds].to = to; seeds[nseeds++].file = 1; return; }
    if (eq(how,"disk") || eq(how,"diskro")) at=linux_volume(at, eq(how,"diskro"));
    take_tree(at, to, eq(how, "ro") || eq(how,"diskro"));
}

// Bind just the selected path, resolving absolute symlinks within the source
// stage rather than in the supervisor's filesystem.
static void bind_sources(const char *dir) {
    char *at = cat(dir, "/from", NULL); mkdir_(at, 0755);
    q.groups[q.ngroups] = q.nf;
    for (int g = 0; g < q.ngroups; g++) {
        int n = q.groups[g+1] - q.groups[g];
        const char **layers = q.from + q.groups[g];
        if (!n) fatal("empty mount source");
        i64 r = n == 1 ? mount_(layers[0], at, NULL, MS_BIND, NULL) : mount_("overlay", at, "overlay", MS_RDONLY, lower_of(layers, n));
        if (r < 0) fatal(cat("cannot mount build source: ", reason(r), NULL));
        c_from = at;
        int root = (int)open_(at, O_PATH | O_DIRECTORY, 0);
        for (int i = 0; i < q.nbind; i++) if (num(q.binds[i]) == g) {
            const char *p = chr(q.binds[i], '|'); if (!p) fatal("bad mount");
            char *src = cat(p+1, NULL), *to = chr(src, '|'); if (!to) fatal("bad mount"); *to++ = 0;
            int d = open_in(root, src, O_PATH);
            if (d < 0) fatal(cat("missing mount source: ", src, NULL));
            take_tree(cat("/proc/self/fd/", str(d), NULL), to, 1); close_(d);
        }
        close_(root); SC(39, at, 2, 0, 0, 0); c_from = NULL;
    }
}
// Secret bytes travel only in this step's private request, never via a
// directory share or the image store. Unlink as soon as the child is mounted.
static void secret_tree(const char *dir, int index, const char *encoded) {
    char *target = cat(encoded, NULL), *src = chr(target, '|');
    if (!src) fatal("invalid secret");
    *src++ = 0;
    u8 *bytes = (u8 *)src; int n = 0, bits = 0; u32 acc = 0;
    const char *abc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (; *src && *src != '='; src++) {
        const char *digit = chr(abc, *src); if (!digit) fatal("bad secret encoding");
        acc = (acc << 6) | (u32)(digit - abc); bits += 6;
        if (bits >= 8) { bits -= 8; bytes[n++] = (u8)(acc >> bits); }
    }
    char *path = cat(dir, "/secret", str(index), NULL);
    int fd = (int)open_(path, O_CREAT | O_WRONLY | O_EXCL, 0400);
    if (fd < 0 || write_all(fd, bytes, n)) fatal("cannot stage build secret");
    close_(fd); memset(bytes, 0, n); take_tree(path, target, 1);
}

#define CG "/sys/fs/cgroup/linack"
static void setup_groups(void) {
    mkdir_("/sys/fs/cgroup", 0755);
    if (mount_("cgroup2", "/sys/fs/cgroup", "cgroup2", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL)) return;
    mkdir_(CG, 0755);
    const char *ctrl[] = {"+cpu", "+memory", "+pids"};
    for (int i = 0; i < 3; i++) {
        spill_text("/sys/fs/cgroup/cgroup.subtree_control", ctrl[i]);
        spill_text(CG "/cgroup.subtree_control", ctrl[i]);
    }
}
static void join_group(int inside) {
    char *path = cat(CG "/", q.name, NULL);
    int required = q.memory || q.pids || q.quota;
    if (!inside) {
        mkdir_(path, 0755);
        if ((q.memory && spill_text(cat(path, "/memory.max", NULL), q.memory)) ||
            (q.pids && spill_text(cat(path, "/pids.max", NULL), q.pids)) ||
            (q.quota && spill_text(cat(path, "/cpu.max", NULL), q.quota))) refuse(125, "cannot apply cgroup limit");
    }
    if (spill_text(cat(path, "/cgroup.procs", NULL), "0")) {
        int joined = 0;
        if (inside) {
            char *cpid = slurp(cat("/run/c/", q.name, "/pid", NULL), 32, NULL);
            char *cg = cpid ? slurp(cat("/proc/", cpid, "/cgroup", NULL), 4096, NULL) : NULL;
            if (cg) {
                const char *sub = after(cg, "0::");
                if (sub) { char *copy = cat(sub, NULL); char *nl = chr(copy, '\n'); if (nl) *nl = 0; if (!spill_text(cat("/sys/fs/cgroup", copy, "/cgroup.procs", NULL), "0")) joined = 1; }
            }
        }
        if (!joined && (required || inside)) refuse(125, "cannot join cgroup");
    }
}
static char *request_data; static u32 request_size;
// Retain the immutable request and upper in /run. Volume handles are
// short-lived: the host supplies fresh share tags on each start.
static void restore_request(const char *dir) {
    u64 size=0; char *raw=slurp(cat(dir,"/request",NULL),4<<20,&size);
    if (!raw || !size) fatal("missing container request");
    struct req now=q; memset(&q,0,sizeof q); parse(raw,size);
    if (!q.name || !eq(now.name,q.name) || !q.detach || !q.keep || !q.nl) fatal("invalid restart request");
    q.nv=now.nv; memcpy(q.vols,now.vols,sizeof q.vols);
}
// The supervisor owns the PTY master / pipe, and is outside the payload's
// PID and mount namespaces. Reopen its descriptor only from another agent.
static char *terminal_path(void) {
    if (q.execid && plain_name(q.execid)) return cat("/run/exec-",q.execid,NULL);
    if (!q.name || !plain_name(q.name)) fatal("invalid container");
    return cat("/run/c/",q.name,"/terminal",NULL);
}
static int terminal_input(void) {
    char *line=slurp(terminal_path(),80,NULL);
    if (!line || !chr(line,' ')) return -1;
    int p=SC(434,num(line),0,0,0,0); if (p<0) return -1;
    int fd=SC(438,p,num(chr(line,' ')+1),0,0,0); close_(p); return fd;
}
static void op_run(int inside);
static void probe_state(const char *dir,const char *status,int failures) {
    u64 mark=used;
    char *tmp=cat(dir,"/health.tmp",NULL);
    if (!spill_text(tmp,cat(status," ",str(failures),NULL))) SC(38,AT_CWD,tmp,AT_CWD,cat(dir,"/health",NULL),0);
    used=mark;
}
static void monitor(const char *dir) {
    SC(167,1,SIGKILL,0,0,0);
    // Do not retain pipe ends or host sockets while the payload exits.
    SC(436,3,~0u,0,0,0); conn=-1; log_fd=-1;
    c_dir=c_root=c_rw=c_from=NULL;
    i64 started=now_ms(), every=num(q.interval), timeout=num(q.timeout), period=num(q.period);
    int failures=0, healthy=0, retries=num(q.retries);
    for (;;) {
        sleep_ms(every);
        int child=fork_(0), status=-1;
        if (!child) {
            SC(167,1,SIGKILL,0,0,0);
            struct req check={.op="exec",.name=q.name,.na=q.nprobe};
            for (int i=0; i<q.nprobe; i++) check.args[i]=q.probe[i];
            q=check; op_run(1); exit_(125);
        }
        if (child>0) {
            int p=SC(434,child,0,0,0,0); struct pfd w={p,1,0};
            if (p<0 || poll_(&w,1,timeout)<=0) kill_(child,SIGKILL);
            wait_(child,&status,0); close_(p);
        }
        if (!status) {healthy=1; failures=0;}
        else if (healthy || now_ms()-started>=period) failures++;
        probe_state(dir,failures>=retries ? "unhealthy" : healthy ? "healthy" : "starting",failures);
    }
}
static void op_run(int inside) {
    int stopped_copy=0, guard=-1;
    const char *internal=q.internal, *dst=q.dst;
    if (eq(q.op,"resume") || (inside && internal)) {
        if (!q.name || !plain_name(q.name)) fatal("bad container name");
        char *dir=cat("/run/c/",q.name,NULL); struct st st;
        if (eq(q.op,"resume") || !statat(AT_CWD,cat(dir,"/exit",NULL),&st,0)) {
            lock_run(cat(dir,"/guard",NULL),&guard);
            if (guard<0 || statat(AT_CWD,cat(dir,"/exit",NULL),&st,0)) fatal("not an exited container");
            restore_request(dir);
            inside=0;
            if (internal) {
                stopped_copy=1; q.internal=internal; q.dst=dst; q.tty=q.detach=0; q.net="none"; q.ntmp=0;
            } else resuming=1;
        }
    }
    int base = !inside && !q.nl, from = -1; char *dir = NULL; i64 r; int ns[5], nns = 0; char *upper = NULL, *root = NULL;
    if (base && q.name) fatal("cannot run image without filesystem layers");
    if (q.net && eq(q.net, "nat")) wait_net();
    if (inside) {
        if (!plain_name(q.name)) fatal("bad container name");
        dir = cat("/run/c/", q.name, NULL); char *pid = slurp(cat(dir, "/pid", NULL), 32, NULL); struct st s;
        if (q.loose && statat(AT_CWD, dir, &s, 0)) {  // not a container: a command for the guest itself
            for (int i = q.na; i > 0; i--) q.args[i] = q.args[i - 1];
            q.args[0] = q.name; q.na++; inside = 0; base = 1; goto start;
        }
        if (!pid || !*pid || !statat(AT_CWD, cat(dir, "/exit", NULL), &s, 0)) fatal(cat("no running container is named ", q.name, " (use --vm to run in the microVM)", NULL));
        const char *kinds[] = {"uts", "ipc", "net", "pid", "mnt"};
        for (int i = 0; i < 5; i++) { ns[nns] = (int)open_(cat("/proc/", pid, "/ns/", kinds[i], NULL), 0, 0); if (ns[nns] < 0) { for (int j = 0; j < nns; j++) close_(ns[j]); fatal(cat("container ", q.name, " has just ended", NULL)); } nns++; }
        // The container's own settings first, then those of the request.
        struct req now = q; u64 n; char *d = slurp(cat(dir, "/defaults", NULL), 1 << 20, &n); q.ne = 0; q.cwd = q.user = q.host = NULL; if (d) parse(d, n);
        for (int i = 0; i < now.ne; i++) set_env(now.env[i]);
        if (now.cwd) q.cwd = now.cwd;
        if (now.user) q.user = now.user;
    } else if (!base) {
        mount_layers();
        if (!plain_name(q.name)) fatal("bad container name");
        mkdir_("/run/c", 0700); dir = cat("/run/c/", q.name, NULL); r = (resuming || stopped_copy) ? 0 : mkdir_(dir, 0700);
        if (r == -EEXIST) fatal(cat("a container named ", q.name, " already exists; remove it with: linack rm -f ", q.name, NULL));
        if (r < 0) fatal(cat("cannot make the container folder: ", reason(r), NULL));
        if (!stopped_copy) c_dir = dir;
        if (resuming) { unlink_(cat(dir,"/stop",NULL)); unlink_(cat(dir,"/exit",NULL)); close_(guard); }
        if (!stopped_copy && !resuming && q.detach && q.keep && spill(cat(dir,"/request",NULL),request_data,request_size)) fatal("cannot save request");
        if (!stopped_copy && q.meta) spill_text(cat(dir, "/meta", NULL), q.meta);
        const char *host = q.host ? q.host : q.name; q.host = host;
        char *d = alloc(1 << 20), *p = d;
        if (q.caps) {char *line=cat("caps=",q.caps,NULL); memcpy(p,line,strlen(line)+1); p+=strlen(line)+1;}
        if (q.rlimits) {
            if (strlen(q.rlimits)>4096) fatal("too many ulimits");
            char *line=cat("rlimits=",q.rlimits,NULL); memcpy(p,line,strlen(line)+1); p+=strlen(line)+1;
        }
        for (int i = -3; i < q.ne; i++) {
            const char *k = i == -3 ? "host=" : i == -2 ? "cwd=" : i == -1 ? "user=" : "env=";
            const char *v = i == -3 ? host : i == -2 ? (q.cwd ? q.cwd : "") : i == -1 ? (q.user ? q.user : "") : q.env[i];
            if ((u64)(p - d) + strlen(v) + 8 > 1 << 20) break;
            memcpy(p, k, strlen(k)); p += strlen(k); memcpy(p, v, strlen(v) + 1); p += strlen(v) + 1;
        }
        spill(cat(dir, "/defaults", NULL), d, p - d); spill_text(cat(dir, "/info", NULL), q.info ? q.info : "");
        int share=q.peer && !stopped_copy;
        if (share) {
            if (!plain_name(q.peer)) fatal("invalid network peer");
            char *other=cat("/run/c/",q.peer,NULL), *path=cat(other,"/pid",NULL);
            char *pid=slurp(path,32,NULL);
            int fd=pid?(int)open_(cat("/proc/",pid,"/ns/net",NULL),0,0):-1;
            char *check=slurp(path,32,NULL);
            if (fd<0 || !check || !eq(pid,check) || SC(268,fd,NEWNET,0,0,0)<0) fatal("network peer is not running");
            close_(fd);q.dns=slurp(cat(other,"/resolv",NULL),65536,NULL);
            char *ip=slurp(cat(other,"/ip",NULL),64,NULL);if (ip) spill_text(cat(dir,"/ip",NULL),ip);
        }
        u64 flags = NEWNS | NEWUTS | NEWIPC | (share || (q.net && eq(q.net, "nat")) ? 0 : NEWNET);
        if ((r = SC(97, flags, 0, 0, 0, 0)) < 0) fatal(cat("cannot make namespaces: ", reason(r), NULL));
        if (mount_(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL)) fatal("cannot privatize layer mounts");
        close_(layer_gate);
        int user = q.net && eq(q.net, "user"); if (user && !share) { register_ip(dir); const char *bad = net_user(); if (bad) fatal(cat("cannot set up the network: ", bad, NULL)); } else if (flags & NEWNET) net_up("lo");
        SC(161, host, strlen(host), 0, 0, 0);
        char *rw = cat(dir, "/rw", NULL); root = cat(dir, "/root", NULL); upper = cat(rw, "/up", NULL); char *work = cat(rw, "/work", NULL);
        // Files that a container writes live in memory and may move to the swap disk: up to 90% of both together.
        u64 si[14]; memset(si, 0, sizeof si); SC(179, si, 0, 0, 0, 0); u64 unit = ((u32 *)si)[26] ? ((u32 *)si)[26] : 1, room = (si[4] * unit / 10 * 6 + si[8] * unit / 10 * 9) >> 20;
        mkdir_(rw, 0755); mkdir_(root, 0755);
        if (!(q.detach && q.keep) && !stopped_copy && (r = mount_("tmpfs", rw, "tmpfs", 0, cat("mode=755,nr_inodes=4194304,size=", str((i64)room), "m", NULL))) < 0) fatal(cat("cannot mount the writable layer: ", reason(r), NULL));
        c_rw = (q.detach && q.keep) || stopped_copy ? NULL : rw;
        mkdir_(upper, 0755); mkdir_(work, 0755);
        if ((r = mount_("overlay", root, "overlay", 0, cat(lower_of(q.layers, q.nl), ",upperdir=", upper, ",workdir=", work, NULL))) < 0) fatal(cat("cannot mount the image: ", reason(r), NULL));
        c_root = root;
        if (stopped_copy) goto start;
        if (q.nf && !q.nbind) {
            char *f = cat(dir, "/from", NULL); mkdir_(f, 0755);
            r = q.nf == 1 ? mount_(q.from[0], f, NULL, MS_BIND, NULL) : mount_("overlay", f, "overlay", MS_RDONLY, lower_of(q.from, q.nf));
            if (r < 0) fatal(cat("cannot mount the source of COPY: ", reason(r), NULL));
            c_from = f;
            from = (int)open_(f, O_PATH | O_DIRECTORY, 0);
        }
        if (q.nbind) bind_sources(dir);
        for (int i = 0; i < q.nsecret; i++) secret_tree(dir, i, q.secrets[i]);
        const char *res = q.dns ? q.dns : user ? USER_DNS : slurp("/etc/resolv.conf", 65536, NULL); spill_text(cat(dir, "/resolv", NULL), res ? res : "");
        spill_text(cat(dir, "/hosts", NULL), cat("127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n", endpoint ? ip_text(OWN) : "127.0.1.1", "\t", host, user ? "\n10.0.2.2\thost.linack.internal host.docker.internal\n" : "\n", q.hosts ? q.hosts : "", NULL)); spill_text(cat(dir, "/hostname", NULL), cat(host, "\n", NULL));

    }
start:;
    int started = 0, retries=0;
    if (q.detach) log_path = cat(dir, "/log", NULL);
    u64 run_mark = used;
again:;
    used = run_mark;
    if (upper && !stopped_copy) {
        if (started) ntrees = 0;
        for (int i = 0; i < q.nv; i++) mount_volume(q.vols[i]);
        take_tree(cat(dir, "/resolv", NULL), "/etc/resolv.conf", 0);
        take_tree(cat(dir, "/hosts", NULL), "/etc/hosts", 0);
        take_tree(cat(dir, "/hostname", NULL), "/etc/hostname", 0);
    }
    int pi[2] = {-1, -1}, po[2] = {-1, -1}, pe[2] = {-1, -1}, pt[2], ph[2];
    SC(59, pt, O_CLOEXEC, 0, 0, 0); SC(59, ph, O_CLOEXEC, 0, 0, 0);
    if (!q.tty) { SC(59, pi, O_CLOEXEC, 0, 0, 0); SC(59, po, O_CLOEXEC, 0, 0, 0); SC(59, pe, O_CLOEXEC, 0, 0, 0); }
    // Not the mount namespace yet: /proc of the container would hide the paths of this process.
    for (int i = 0; i < nns - 1; i++) if ((r = SC(268, ns[i], 0, 0, 0, 0)) < 0) fatal(cat("cannot join the container: ", reason(r), NULL));
    i64 pid = fork_(!inside && !base ? NEWPID | NEWNS : 0);
    if (pid < 0) fatal(cat("cannot start a process: ", reason(pid), NULL));
    if (!pid) {
        c_dir = c_root = c_rw = c_from = NULL; nworkers=0;
        tell = pt[1]; hear = ph[0]; close_(pt[0]); close_(ph[1]); close_(pi[1]); close_(po[0]); close_(pe[0]);
        SC(167, 1, SIGKILL, 0, 0, 0);
        if (conn >= 0) { close_(conn); conn = -1; }
        if (!base && !stopped_copy) join_group(inside);
        if (inside) { r = SC(268, ns[4], 0, 0, 0, 0); for (int i = 0; i < nns; i++) close_(ns[i]); if (r < 0) refuse(125, cat("cannot join the container: ", reason(r), NULL)); }
        else if (!base) {
            if ((r = SC(49, root, 0, 0, 0, 0)) < 0 || (r = mount_(".", "/", NULL, MS_MOVE, NULL)) < 0 || (r = SC(51, ".", 0, 0, 0, 0)) < 0 || (r = SC(49, "/", 0, 0, 0, 0)) < 0) refuse(125, cat("cannot enter the image: ", reason(r), NULL));
            if (!stopped_copy) { container_mounts(); temporary_mounts(); place_trees(); apply_seeds(); }
            if (q.readonly && mount_(NULL, "/", NULL, 32 | MS_BIND | MS_RDONLY, NULL) < 0) refuse(125, "cannot make root read-only");
        }
        run_child(pi[0], po[1], pe[1], from);
    }
    for (int i = 0; i < nns; i++) close_(ns[i]);
    close_(pt[1]); close_(ph[0]); close_(pi[0]); close_(po[1]); close_(pe[1]); if (from >= 0) close_(from);
    for (int i = 0; i < ntrees; i++) close_(trees[i].fd);
    for (int i = 0; i < nseeds; i++) close_(seeds[i].fd);
    nseeds = 0;
    int in = pi[1], out = po[0], err = pe[0]; char c; i64 n;
    while ((n = read_(pt[0], &c, 1)) == 1) {
        if (c == 'P') { int m = -1, p; read_all(pt[0], &m, 4); p = (int)SC(434, pid, 0, 0, 0, 0); in = out = (int)SC(438, p, m, 0, 0, 0); err = -1; close_(p); write_(ph[1], "k", 1); if (in < 0) { kill_(pid, SIGKILL); fatal("cannot take over the terminal"); } continue; }
        char code = 125, *m = alloc(4097); read_(pt[0], &code, 1); n = read_all(pt[0], m, 4096); m[n < 0 ? 0 : n] = 0; int st; wait_(pid, &st, 0);
        frame_text('M', m); frame_exit((u8)code);
        cleanup_container();
        leave();
    }
    close_(pt[0]); close_(ph[1]);
    if (upper && !stopped_copy) spill_text(cat(dir, "/pid", NULL), str(pid));
    for (int i = 0; i < q.nsecret; i++) unlink_(cat(dir, "/secret", str(i), NULL));
    if (q.detach && !q.tty && !q.input) { close_(in); in = -1; }
    char *term=NULL;
    if (in>=0 && (q.detach || q.execid)) {
        if (q.detach) unlink_(cat(dir,"/eof",NULL));
        term=terminal_path();
        if (spill_text(term,cat(str(SC(172,0,0,0,0,0))," ",str(in),NULL))) {kill_(pid,SIGKILL); fatal("cannot register terminal");}
    }
    int watcher=-1;
    if (q.nprobe && q.detach && q.interval && q.timeout && q.period && q.retries) {
        probe_state(dir,"starting",0);
        watcher=fork_(0); if (!watcher) monitor(dir);
        if (watcher<0) {kill_(pid,SIGKILL); fatal("cannot start health monitor");}
    }
    if (q.detach && !started) { started = 1; log_fd = (int)open_(log_path, O_RDWR | O_CREAT | (resuming ? 0 : O_TRUNC), 0600); log_n=SC(62,log_fd,0,2,0,0); frame('S', "", 0); frame_exit(0); close_(conn); conn = -1; }
    int code = supervise(pid, in, out, err);
    close_sockets();
    for (int i=0;i<q.nv;i++) if (after(q.vols[i],"socket|")) {char *path=cat("/run/sock-",q.vols[i]+7,NULL); *chr(path,'|')=0; unlink_(path);}
    if (term) unlink_(term);
    if (watcher>0) {int st; kill_(watcher,SIGKILL); wait_(watcher,&st,0);}
    if (inside && conn<0) exit_(code);
    flush_volumes();
    if (stopped_copy) { frame_exit(code); leave(); }
    if (upper) {
        unlink_(cat(dir, "/pid", NULL));
        SC(35, AT_CWD, cat(CG "/", q.name, NULL), 0x200, 0, 0);
        struct st st; int requested = unlink_(cat(dir, "/restart", NULL)) == 0;
        int automatic = q.policy && (eq(q.policy, "always") || eq(q.policy, "unless-stopped") || (code && eq(q.policy, "on-failure") && (!q.maxretry || retries++<num(q.maxretry))));
        if (q.detach && (requested || automatic) && statat(AT_CWD, cat(dir, "/stop", NULL), &st, 0)) {
            if (!requested) sleep_ms(200);
            if (statat(AT_CWD,"/run/shutdown",&st,0) && statat(AT_CWD, cat(dir, "/stop", NULL), &st, 0)) goto again;
        }
    }
    if (q.export && code == 0) {
        int d = (int)open_(upper, O_DIRECTORY, 0);
        // Newly created file mount points (notably secrets) are not layers.
        for (int i = 0; i < ntrees; i++) if (trees[i].file) {
            const char *to = trees[i].to; while (*to == '/') to++;
            const char *leaf; int parent = walk_parent_nofollow(d, to, 0, &leaf);
            if (parent >= 0) {
                struct st st;
                if (!statat(parent, leaf, &st, NOFOLLOW) && (st.mode & S_IFMT) == S_IFREG && !st.size)
                    SC(35, parent, leaf, 0, 0, 0);
                if (parent != d) close_(parent);
            }
        }
        tar_begin(-1); tar_children(d, "", 1); tar_end(); close_(d);
    }
    if (upper) {
        if (endpoint) unlink_(endpoint);

        if (c_from) { SC(39, c_from, 2, 0, 0, 0); c_from = NULL; }
        SC(39, root, 2, 0, 0, 0); if (c_rw) SC(39, c_rw, 2, 0, 0, 0);
        c_root = c_rw = NULL;
        if (q.detach && q.keep) { spill_text(cat(dir,"/result",NULL),str(code)); SC(38,AT_CWD,cat(dir,"/result",NULL),AT_CWD,cat(dir,"/exit",NULL),0); }
        else forget(dir);
        c_dir = NULL;
    }
    frame_exit(code); leave();
}
// Never act on a PID from a previous boot. Only requests retained by -d
// without --rm survive; interrupted ephemeral builds are discarded.
static int sweep(int boot, int sig) {
    int d=open_("/run/c",O_DIRECTORY,0), active=0; char buf[8192]; i64 n;
    u64 mark=used;
    while (d>=0 && (n=SC(61,d,buf,sizeof buf,0,0))>0) for (int i=0;i<n;) {
        struct dent *e=(void *)(buf+i); i+=e->len;
        if (!plain_name(e->name)) continue;
        used=mark;
        char *dir=cat("/run/c/",e->name,NULL), *pid=cat(dir,"/pid",NULL), *ex=cat(dir,"/exit",NULL);
        struct st st;
        if (boot) {
            if (statat(AT_CWD,cat(dir,"/request",NULL),&st,0)) {
                int fd=open_(dir,O_DIRECTORY|O_NOFOLLOW,0);
                if (fd>=0) {discard_children(fd); close_(fd); SC(35,d,e->name,0x200,0,0);}
                continue;
            }
            unlink_(pid); unlink_(cat(dir,"/terminal",NULL)); unlink_(cat(dir,"/eof",NULL)); unlink_(cat(dir,"/ip",NULL)); unlink_(cat(dir,"/restart",NULL));
            if (statat(AT_CWD,ex,&st,0) && spill_text(ex,"137")) fatal("cannot recover container state");
        } else if (statat(AT_CWD,ex,&st,0)) {
            active++;
            char *p=slurp(pid,32,NULL);
            if (sig && p && num(p)>1) kill_(num(p),sig);
        }
    }
    used=mark; close_(d); return active;
}
static void op_list(void) {
    int d = (int)open_("/run/c", O_DIRECTORY, 0); char *buf = alloc(32768); i64 n; struct st s;
    while (d >= 0 && (n = SC(61, d, buf, 32768, 0, 0)) > 0) for (i64 at = 0; at < n;) {
        struct dent *e = (struct dent *)(buf + at); at += e->len; if (e->name[0] == '.') continue;
        char *dir = cat("/run/c/", e->name, NULL), *x = slurp(cat(dir, "/exit", NULL), 16, NULL), *i = slurp(cat(dir, "/info", NULL), 4096, NULL);
        statat(AT_CWD, dir, &s, 0); frame_text('O', cat(e->name, "\t", x ? cat("exited ", x, NULL) : "running", "\t", str(now_s() - s.ctime), "\t", i ? i : "", "\n", NULL));
    }
    frame_exit(0); leave();
}
static void op_remove(void) {
    if (!plain_name(q.name)) fatal("bad container name");
    char *dir = cat("/run/c/", q.name, NULL); struct st s; if (statat(AT_CWD, dir, &s, 0)) fatal(cat("no container is named ", q.name, NULL));
    if (statat(AT_CWD, cat(dir, "/exit", NULL), &s, 0)) {
        if (!q.keep) fatal(cat("container ", q.name, " is running; use: linack rm -f ", q.name, NULL));
        spill_text(cat(dir, "/stop", NULL), "");
        char *pid = slurp(cat(dir, "/pid", NULL), 32, NULL); if (pid && num(pid) > 1) kill_(num(pid), SIGKILL);
        for (int i = 0; i < 1000 && !statat(AT_CWD, dir, &s, 0) && statat(AT_CWD, cat(dir, "/exit", NULL), &s, 0); i++) sleep_ms(5);
    }
    if (statat(AT_CWD,dir,&s,0)) { frame_exit(0); leave(); }
    int guard; lock_run(cat(dir,"/guard",NULL),&guard);
    if (statat(AT_CWD,cat(dir,"/exit",NULL),&s,0)) fatal("container still running");
    forget(dir); if (!statat(AT_CWD, dir, &s, 0)) fatal(cat("container ", q.name, " could not be removed", NULL));
    frame_exit(0); leave();
}
// Reconstruct a read-only view directly from the retained layer and
// its lowers, never from /proc/PID/root (which includes live mounts).
static void snapshot(char *dir,int diff) {
    int guard; lock_run(cat(dir,"/guard",NULL),&guard);
    restore_request(dir);
    mount_layers();
    if (SC(97,NEWNS,0,0,0,0) || mount_(NULL,"/",NULL,MS_REC|MS_PRIVATE,NULL)) fatal("cannot isolate snapshot");
    close_(layer_gate);
    char *upper=cat(dir,"/rw/up",NULL), *root=cat(dir,"/root",NULL);
    const char *layers[257]; memcpy(layers,q.layers,q.nl*sizeof(char *)); layers[q.nl]=upper;
    if (diff && q.nl==1 ? mount_(layers[0],root,NULL,MS_BIND,NULL) : mount_("overlay",root,"overlay",MS_RDONLY,lower_of(layers,q.nl+!diff))) fatal("cannot mount snapshot");
    int fd=open_(root,O_DIRECTORY,0); if (fd<0) fatal("cannot open snapshot");
    if (diff) {
        diff_base=fd; int changes=open_(upper,O_DIRECTORY,0);
        if (changes<0) fatal("cannot open writable layer");
        tar_children(changes,"",1); close_(changes);
    } else {tar_begin(-1); tar_children(fd,"",0); tar_end();}
    close_(fd);
}
static void processes(void) {
    char *list=slurp(cat(CG "/",q.name,"/cgroup.procs",NULL),1<<20,NULL);
    if (!list) fatal("container not running");
    u64 mark=used;
    for (char *p=list,*next;p && *p;p=next) {
        used=mark; next=chr(p,'\n'); if (next) *next++=0;
        char *path=cat("/proc/",p,NULL), *status=slurp(cat(path,"/status",NULL),8192,NULL);
        if (!status) continue;
        i64 parent=0,uid=0;
        for (char *a=status;a;a=chr(a,'\n')?chr(a,'\n')+1:NULL) {
            if (after(a,"PPid:\t")) parent=num(a+6);
            if (after(a,"Uid:\t")) uid=num(a+5);
        }
        u64 n=0; char *cmd=slurp(cat(path,"/cmdline",NULL),8192,&n);
        if (!cmd) continue;
        for (u64 j=0;j+1<n;j++) if (cmd[j]<32) cmd[j]=' ';
        frame_text('O',cat(str(uid),"\t",p,"\t",str(parent),"\t",cmd,"\n",NULL));
    }
}
static void op_manage(void) {
    if (!q.name || !plain_name(q.name)) fatal("bad name");
    char *dir = cat("/run/c/", q.name, NULL);
    char *pid = slurp(cat(dir, "/pid", NULL), 32, NULL);
    if (eq(q.op,"top")) processes();
    else if (eq(q.op,"export") || eq(q.op,"diff")) snapshot(dir,eq(q.op,"diff"));
    else if (eq(q.op,"commit")) {
        int fd=open_(cat(dir,"/rw/up",NULL),O_DIRECTORY,0);
        if (fd<0) fatal("no retained layer to commit");
        tar_begin(-1); tar_children(fd,"",1); tar_end(); close_(fd);
    } else if (eq(q.op,"pause") || eq(q.op,"unpause")) {
        if (!pid || spill_text(cat(CG "/",q.name,"/cgroup.freeze",NULL),eq(q.op,"pause")?"1":"0")) fatal("cannot change freezer state");
    } else if (eq(q.op,"health")) {
        char *state=slurp(cat(dir,"/health",NULL),64,NULL); if (state) frame_text('O',state);
    } else if (eq(q.op,"manual")) {
        struct st st; if (!statat(AT_CWD,cat(dir,"/stop",NULL),&st,0)) frame_text('O',"yes");
    } else if (eq(q.op, "meta")) {
        char *meta = slurp(cat(dir, "/meta", NULL), 2 << 20, NULL);
        char *ip = slurp(cat(dir, "/ip", NULL), 24, NULL);
        if (!meta) fatal("no container metadata");
        frame_text('O', cat(ip ? ip : "", "\n", meta, NULL));
    } else if (eq(q.op, "stats")) {
        char *g = cat(CG "/", q.name, NULL);
        char *cpu = slurp(cat(g, "/cpu.stat", NULL), 4096, NULL);
        char *mem = slurp(cat(g, "/memory.stat", NULL), 4096, NULL);
        char *count = slurp(cat(g, "/pids.current", NULL), 32, NULL);
        i64 rss = 0;
        if (mem && after(mem, "anon ")) rss = num(mem + 5);
        else if (pid) {
            char *stat = slurp(cat("/proc/", pid, "/statm", NULL), 256, NULL);
            if (stat && chr(stat, ' ')) rss = num(chr(stat, ' ') + 1) * 4096;
        }
        frame_text('O', cat(str(cpu && after(cpu, "usage_usec ") ? num(cpu + 11) : 0), " ", str(rss), " ", str(count ? num(count) : 0), NULL));
    } else {
        int sig = q.sig ? (int)num(q.sig) : 15;
        int fd = pid && num(pid) > 1 ? (int)SC(434, num(pid), 0, 0, 0, 0) : -1;
        if (fd < 0 && q.grace && !pid) {
            struct st st;
            if (!statat(AT_CWD,dir,&st,0) && statat(AT_CWD,cat(dir,"/exit",NULL),&st,0)) {
                spill_text(cat(dir,"/stop",NULL), ""); frame_exit(0); leave();
            }
        }
        if (fd < 0 || sig < 1 || sig > 64) fatal("no running container or invalid signal");
        if (eq(q.op, "restart")) spill_text(cat(dir, "/restart", NULL), "");
        else if (q.grace || sig == SIGKILL) spill_text(cat(dir, "/stop", NULL), "");
        if (SC(424, fd, sig, 0, 0, 0) < 0) fatal("cannot signal container");
        if (q.grace || sig == SIGKILL) {
            struct pfd w = {fd, 1, 0};
            if (poll_(&w, 1, q.grace ? num(q.grace)*1000 : 0) <= 0) SC(424, fd, SIGKILL, 0, 0, 0);
            poll_(&w, 1, 3000);
            struct st st; u64 mark = used;
            for (int i = 0; i < 600 && !statat(AT_CWD, dir, &st, 0); i++) {
                used = mark;
                if (!statat(AT_CWD, cat(dir, "/exit", NULL), &st, 0)) break;
                char *p = slurp(cat(dir, "/pid", NULL), 32, NULL); if (p && *p && !eq(pid, p)) break;
                sleep_ms(5);
            }
        }
        close_(fd);
    }
    frame_exit(0); leave();
}
static void resize(int fd,u16 rows,u16 cols) {
    u16 ws[4]={rows,cols,0,0};
    if (fd<0 || SC(29,fd,0x5414,ws,0,0)<0) fatal("terminal unavailable");
}
static void attached_frame(int *in) {
    u8 h[5]; static u8 data[FRAME]; u32 n;
    if (read_all(conn,h,5)!=5) exit_(0);
    memcpy(&n,h+1,4);
    if (n>FRAME || read_all(conn,data,n)!=n) fatal("invalid input frame");
    if (h[0]=='W' && n==4 && *in>=0) {u16 ws[2]; memcpy(ws,data,4); resize(*in,ws[0],ws[1]);}
    if (h[0]=='K' && n==1) {char *p=slurp(cat("/run/c/",q.name,"/pid",NULL),24,NULL); if (p && num(p)>1) kill_(num(p),data[0]);}
    if (h[0]=='I' && *in>=0) {
        u32 off=0;
        while (off<n) {
            i64 k=write_(*in,data+off,n-off);
            if (k>0) off+=k;
            else if (k==-EAGAIN) {
                struct pfd w[2]={{*in,4,0},{conn,0,0}}; poll_(w,2,-1);
                if (w[1].rev) exit_(0);
            } else break;
        }
        frame('A',"",0);
    }
    if (h[0]=='E' && *in>=0) {
        if (q.tty) write_(*in,"\4",1);
        else spill_text(cat("/run/c/",q.name,"/eof",NULL),"");
        close_(*in); *in=-1;
    }
}
static void op_logs(void) {
    if (!plain_name(q.name)) fatal("bad container name");
    char *dir = cat("/run/c/", q.name, NULL), *path = cat(dir, "/log", NULL), *ended = cat(dir, "/exit", NULL);
    int fd = (int)open_(path, 0, 0); static u8 b[FRAME]; i64 n;
    if (fd < 0) fatal(cat("no detached container is named ", q.name, NULL));
    if (q.tail) {
        i64 pos = SC(62, fd, 0, 2, 0, 0), end = pos, lines = num(q.tail);
        while (lines > 0 && pos > 0) {
            i64 take = pos > FRAME ? FRAME : pos; pos -= take;
            SC(62, fd, pos, 0, 0, 0); if (read_all(fd, b, take) != take) break;
            while (take > 0) { --take; if (b[take] == '\n' && pos + take + 1 < end && !--lines) { pos += take + 1; break; } }
        }
        SC(62, fd, pos, 0, 0, 0);
    }
    int in=q.input ? terminal_input() : -1;
    if (q.input && in<0) {struct st st; if (statat(AT_CWD,ended,&st,0)) fatal("stdin not open; start with -i");}
    int skip = STAMP, emit=1; char stamp[STAMP];
    // tail=0 can start halfway through an unterminated line.
    i64 off=SC(62,fd,0,1,0,0); u8 prev;
    if (off>0 && SC(67,fd,&prev,1,off-1,0)==1 && prev!='\n') skip=0;
    for (;;) {
        struct st st, cur; int done = !statat(AT_CWD, ended, &st, 0);
        while ((n = read_(fd, b, FRAME)) > 0) {
            if (!q.since && q.timestamps) frame('O', b, n);
            else {
                i64 at = 0;
                for (i64 i = 0; i < n; i++) {
                    if (skip) {
                        stamp[STAMP-skip]=b[i]; skip--;
                        if (!skip && q.since) {
                            emit=memcmp(stamp,q.since,19)>=0;
                            if (emit && q.timestamps) { if (at) frame('O',b,at); at=0; frame('O',stamp,STAMP); }
                        }
                        continue;
                    }
                    if (emit) b[at++] = b[i];
                    if (b[i] == '\n') skip = STAMP;
                }
                if (at) frame('O', b, at);
            }
        }
        if (!q.follow || done || conn < 0 || statat(AT_CWD, path, &st, 0)) break;
        if (!statat(fd, "", &cur, EMPTY_PATH) && cur.ino != st.ino) {
            close_(fd); fd = (int)open_(path, 0, 0); SC(62, fd, LOG_MAX/2, 0, 0, 0);
        }
        struct pfd p = {conn, in>=0 ? 1 : 0, 0};
        if (poll_(&p,1,in>=0 ? 10 : 100)>0) {
            if (!(p.rev&1)) break;
            attached_frame(&in);
        }
    }
    frame_exit(0); leave();
}
static void serve(void) {
    signal_(SIGCHLD, 0); signal_(SIGPIPE, 1);
    u8 h[5]; u32 n; if (read_all(conn, h, 5) != 5 || h[0] != 'R') exit_(0);
    memcpy(&n, h + 1, 4); if (n > 4u << 20) fatal("the request is too large");
    char *b = alloc(n + 1); if (read_all(conn, b, n) != n) exit_(0);
    request_data=alloc(n); request_size=n; memcpy(request_data,b,n);
    b[n] = 0; q.rows = 24; q.cols = 80; parse(b, n); if (!q.op) fatal("the request names no operation");
    // The clock stops while the Mac sleeps.
    if (q.time) { i64 d = q.time - now_s(); if (d > 1 || d < -1) { struct ts t = {q.time, 0}; SC(112, 0, &t, 0, 0, 0); } }
    if (eq(q.op,"trim")) trim_layers();
    if (eq(q.op,"shutdown")) {
        spill_text("/run/shutdown","");
        for (int i=0; i<400 && sweep(0,i==0 ? 15 : i>=100 ? SIGKILL : 0); i++) sleep_ms(10);
        SC(81,0,0,0,0,0);
        i64 rc=SC(39,"/run/c",0,0,0,0);
        if (rc && rc!=-22 && rc!=-ENOENT) fatal("profile disk still busy at shutdown");
        frame_exit(0);
        // Linux selects the firmware mechanism (PSCI on VZ arm64).
        SC(142,0xfee1dead,672274793,0x4321fedc,0,0); leave();
    }
    if (eq(q.op,"sync")) { SC(81,0,0,0,0,0); frame_exit(0); leave(); }
    if (eq(q.op, "ping")) { char *up = slurp("/run/boot-ms", 32, NULL), *ip = slurp("/run/net-ready", 64, NULL); frame_text('O', cat(up ? up : "", "\t", ip ? ip : "", NULL)); frame_exit(0); leave(); }
    if (eq(q.op, "run") || eq(q.op,"resume")) {
        struct st st; if (!statat(AT_CWD,"/run/shutdown",&st,0)) fatal("VM shutting down");
        op_run(0);
    }
    if (eq(q.op, "exec")) op_run(1);
    if (eq(q.op, "list")) op_list();
    if (eq(q.op, "remove")) op_remove();
    if (eq(q.op,"resize")) {resize(terminal_input(),q.rows,q.cols); frame_exit(0); leave();}
    if (eq(q.op, "logs")) op_logs();
    if (eq(q.op,"top") || eq(q.op,"export") || eq(q.op,"diff") || eq(q.op,"health") || eq(q.op,"manual") || eq(q.op,"commit") || eq(q.op,"pause") || eq(q.op,"unpause") || eq(q.op, "meta") || eq(q.op, "stats") || eq(q.op, "signal") || eq(q.op, "restart")) op_manage();
    if (eq(q.op, "wait")) op_wait();
    if (eq(q.op, "dial")) op_dial();
    fatal("unknown operation");
}

// ---- Boot ----
static void note(const char *m) { say(cat("linack: ", m, NULL)); }
static int spawn_wait(const char **argv, int out) {
    const char *env[] = {"PATH=/usr/sbin:/usr/bin:/sbin:/bin", NULL}; i64 pid = fork_(0); int st = -1;
    if (!pid) { signal_(SIGCHLD, 0); if (out >= 0) SC(24, out, 1, 0, 0, 0); SC(221, argv[0], argv, env, 0, 0); exit_(127); }
    wait_(pid, &st, 0); return st;
}
static void load(const char *path) {
    int fd; struct st s;
    if (statat(AT_CWD, path, &s, 0) && !statat(AT_CWD, cat(path, ".gz", NULL), &s, 0)) { path = cat(path, ".gz", NULL); fd = (int)open_("/run/module.ko", O_RDWR | O_CREAT | O_TRUNC, 0600); const char *a[] = {"/bin/busybox", "gunzip", "-c", path, NULL}; spawn_wait(a, fd); close_(fd); fd = (int)open_("/run/module.ko", 0, 0); }
    else fd = (int)open_(path, 0, 0);
    i64 r = fd < 0 ? fd : SC(273, fd, "", 0, 0, 0); close_(fd);
    if (r < 0 && r != -EEXIST) note(cat("module ", path, ": ", reason(r), NULL));
}
static void load_list(const char *list, const char *pre) { char *at = slurp(list, 65536, NULL), *l; while ((l = next_line(&at))) if (*l) load(cat(pre, l, NULL)); }
static void swap_disk(const char *dev) {
    int fd = (int)open_(dev, O_RDWR, 0); if (fd < 0) return;
    u64 bytes = 0; SC(29, fd, 0x80081272, &bytes, 0, 0); if (bytes < 1 << 20) { close_(fd); return; }
    static u8 page[4096]; u32 h[3] = {1, (u32)(bytes / 4096 - 1), 0}; memcpy(page + 1024, h, 12); memcpy(page + 4086, "SWAPSPACE2", 10);
    write_all(fd, page, 4096); close_(fd); i64 r = SC(224, dev, 0x10000, 0, 0, 0); if (r < 0) note(cat("swap: ", reason(r), NULL));
}
// A small DHCP client: the usual one waits a whole second before it asks again, which is longer than the rest of the start.
static void ip_ioctl(int fd, i64 what, const u8 *ip) { u8 r[40]; memset(r, 0, 40); memcpy(r, "eth0", 4); r[16] = 2; memcpy(r + 20, ip, 4); SC(29, fd, what, r, 0, 0); }
static char *dotted(const u8 *p) { return cat(str(p[0]), ".", str(p[1]), ".", str(p[2]), ".", str(p[3]), NULL); }
struct lease { u8 ip[4], mask[4], router[4], dns[3][4], server[4]; int ndns, type; u32 secs; };
static void rand_xid(u8 xid[4], const u8 *mac) {
    if (SC(278, xid, 4, 0, 0, 0) != 4) { u32 v = (u32)(now_ms() ^ ((u32)mac[2] << 24) ^ ((u32)mac[3] << 16) ^ ((u32)mac[4] << 8) ^ mac[5]); memcpy(xid, &v, 4); }
}
static int dhcp_send(int fd, const u8 *mac, const u8 *xid, u8 type, const struct lease *l, int again) {
    u8 m[300]; memset(m, 0, 300); m[0] = 1; m[1] = 1; m[2] = 6; memcpy(m + 4, xid, 4); m[10] = 0x80; memcpy(m + 28, mac, 6);
    u8 *o = m + 236; memcpy(o, "\x63\x82\x53\x63", 4); o += 4; *o++ = 53; *o++ = 1; *o++ = type;
    if (type == 3) { *o++ = 50; *o++ = 4; memcpy(o, l->ip, 4); o += 4; if (!again) { *o++ = 54; *o++ = 4; memcpy(o, l->server, 4); o += 4; } }
    memcpy(o, "\x37\x04\x01\x03\x06\x33", 6); o += 6; *o = 255;
    u8 to[16] = {2, 0, 0, 67, 255, 255, 255, 255}; return (int)sc6(206, fd, (i64)m, 300, 0, (i64)to, 16);
}
static int dhcp_get(int fd, const u8 *mac, const u8 *xid, u8 type, struct lease *l, i64 ms) {
    static u8 m[1500]; i64 end = now_ms() + ms;
    for (i64 left; (left = end - now_ms()) > 0;) {
        struct pfd p = {fd, 1, 0}; if (poll_(&p, 1, left) <= 0) return 0;
        i64 n = read_(fd, m, sizeof m);
        if (n < 244 || m[0] != 2 || memcmp(m + 4, xid, 4) || memcmp(m + 28, mac, 6) || memcmp(m + 236, "\x63\x82\x53\x63", 4)) continue;
        struct lease g; memset(&g, 0, sizeof g); memcpy(g.ip, m + 16, 4); memcpy(g.mask, "\xff\xff\xff", 3); g.secs = 3600;
        for (i64 i = 240; i + 1 < n && m[i] != 255; i += m[i] ? 2 + m[i + 1] : 1) {
            const u8 *v = m + i + 2; int k = m[i], len = m[i] ? m[i + 1] : 0; if (!k) continue;
            if (i + 2 + len > n) break;
            if (k == 53 && len == 1) g.type = v[0];
            if (len >= 4) { if (k == 1) memcpy(g.mask, v, 4); if (k == 3) memcpy(g.router, v, 4); if (k == 54) memcpy(g.server, v, 4); if (k == 51) g.secs = (u32)v[0] << 24 | (u32)v[1] << 16 | (u32)v[2] << 8 | v[3]; }
            if (k == 6) for (int d = 0; d + 4 <= len && g.ndns < 3; d += 4) memcpy(g.dns[g.ndns++], v + d, 4);
        }
        if (g.type == type) { *l = g; return 1; }
    }
    return 0;
}
static void dhcp_apply(int fd, const struct lease *l) {
    u64 mark = used;
    ip_ioctl(fd, 0x8916, l->ip); ip_ioctl(fd, 0x891C, l->mask);
    u8 rt[120]; memset(rt, 0, 120); rt[8] = rt[24] = rt[40] = 2; memcpy(rt + 28, l->router, 4); rt[56] = 3;
    i64 e = SC(29, fd, 0x890B, rt, 0, 0); if (e < 0 && e != -EEXIST) say(cat("linack: default route: ", reason(e), NULL));
    char *conf = ""; for (int i = 0; i < l->ndns; i++) conf = cat(conf, "nameserver ", dotted(l->dns[i]), "\n", NULL);
    if (!l->ndns) conf = cat("nameserver ", dotted(l->router), "\n", NULL);
    spill_text("/etc/resolv.conf", conf); spill_text("/run/net-tmp", dotted(l->ip)); SC(38, AT_CWD, "/run/net-tmp", AT_CWD, "/run/net-ready", 0);
    used = mark;
}
static int dhcp_discover(int fd, const u8 *mac, struct lease *out, i64 budget_ms) {
    u8 xid[4]; rand_xid(xid, mac);
    i64 end = now_ms() + budget_ms;
    for (i64 wait = 20; now_ms() < end; wait = wait < 500 ? wait * 2 : 500) {
        struct lease offer, ack; memset(&offer, 0, sizeof offer);
        dhcp_send(fd, mac, xid, 1, &offer, 0);
        if (!dhcp_get(fd, mac, xid, 2, &offer, wait)) continue;
        dhcp_send(fd, mac, xid, 3, &offer, 0);
        if (dhcp_get(fd, mac, xid, 5, &ack, 1000)) { *out = ack; return 1; }
    }
    return 0;
}
static void dhcp(void) {
    signal_(SIGCHLD, 0); net_up("eth0"); int fd = (int)SC(198, 2, 2 | O_CLOEXEC, 0, 0, 0), one = 1; u8 r[40]; memset(r, 0, 40); memcpy(r, "eth0", 4); SC(29, fd, 0x8927, r, 0, 0);
    u8 mac[6], any[16] = {2, 0, 0, 68}; memcpy(mac, r + 18, 6); SC(208, fd, 1, 2, &one, 4); SC(208, fd, 1, 6, &one, 4); SC(208, fd, 1, 25, "eth0", 5); SC(200, fd, any, 16, 0, 0);
    struct lease l; memset(&l, 0, sizeof l);
    if (!dhcp_discover(fd, mac, &l, 12000)) { spill_text("/run/net-failed", ""); exit_(1); }
    dhcp_apply(fd, &l);
    for (;;) {
        u32 s = l.secs / 2; if (s < 60) s = 60; if (s > 43200) s = 43200;
        sleep_ms((i64)s * 1000);
        struct lease a; u8 xid[4]; rand_xid(xid, mac); int renewed = 0;
        for (int i = 0; i < 5; i++) { dhcp_send(fd, mac, xid, 3, &l, 1); if (dhcp_get(fd, mac, xid, 5, &a, 2000)) { renewed = 1; break; } }
        if (!renewed) renewed = dhcp_discover(fd, mac, &a, 12000);
        if (renewed) { l = a; dhcp_apply(fd, &l); }
    }
}
__attribute__((used)) void agent_main(void) {
    mount_("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, NULL); int c = (int)open_("/dev/hvc0", O_RDWR | O_NOCTTY, 0); if (c >= 0) for (int i = 0; i < 3; i++) SC(24, c, i, 0, 0, 0);
    mount_("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL); mount_("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount_("tmpfs", "/run", "tmpfs", MS_NOSUID, "mode=755,size=16g,nr_inodes=4194304"); mount_("tmpfs", "/tmp", "tmpfs", MS_NOSUID, "mode=1777"); mkdir_("/dev/pts", 0755); mkdir_("/dev/shm", 01777);
    mount_("devpts", "/dev/pts", "devpts", MS_NOSUID | MS_NOEXEC, "ptmxmode=0666,mode=620,gid=5"); mount_("shm", "/dev/shm", "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777");
    SC(36, "/proc/self/fd", AT_CWD, "/dev/fd", 0, 0); net_up("lo"); SC(161, "linack", 6, 0, 0, 0);
    setup_groups();
    char *cmd = slurp("/proc/cmdline", 4096, NULL); int disk=0, net = 0, ros = 0; if (cmd) for (char *p = cmd; p; p = chr(p, ' ') ? chr(p, ' ') + 1 : NULL) { if (after(p,"linack.disk=")) disk=num(p+12); if (after(p, "linack.net=1")) net = 1; if (after(p, "linack.net=2")) net = 2; if (after(p, "linack.rosetta=1")) ros = 1; }
    if (net==1) load_list("/lib/linack/net", "");
    load_list("/lib/linack/first", "");
    mkdir_("/run/modloop", 0755); mkdir_("/run/store", 0755); mkdir_("/run/l", 0755); i64 r = -1; for (int i = 0; i < 200 && (r = mount_("/dev/vda", "/run/modloop", "squashfs", MS_RDONLY, NULL)) < 0; i++) sleep_ms(1);
    if (r < 0) note(cat("the module disk: ", reason(r), NULL));
    load_list("/lib/linack/second", "/run/modloop/");
    char *rel = slurp("/proc/sys/kernel/osrelease", 128, NULL); if (rel && chr(rel, '\n')) *chr(rel, '\n') = 0;
    if (r == 0 && rel) mount_(cat("/run/modloop/modules/", rel, NULL), cat("/lib/modules/", rel, NULL), NULL, MS_BIND, NULL);  // for modprobe
    if (disk) {
        mkdir_("/run/c",0700);
        if (disk==2 || disk==3) {
            int fd=open_("/dev/vdc",O_RDWR,0);
            if (fd<0 || format_volume(fd,1)) { note("cannot format new profile disk"); sleep_ms(20); SC(142,0xfee1dead,672274793,0x4321fedc,0,0); }
            if (disk==3) {
                if (migrate_ext_mounts("/dev/vdd","/dev/vdc",fd,"/run/c-old","/run/c-new")) { close_(fd); note("cannot migrate unjournaled profile disk; kept original disk"); sleep_ms(20); SC(142,0xfee1dead,672274793,0x4321fedc,0,0); }
            }
            close_(fd);
        }
        if (mount_("/dev/vdc","/run/c","ext4",MS_NODEV|MS_NOSUID,"errors=remount-ro")) { note("cannot mount profile disk; not reformatting"); sleep_ms(20); SC(142,0xfee1dead,672274793,0x4321fedc,0,0); }
        sweep(1,0);
    }
    if (!fork_(0)) {swap_disk("/dev/vdb"); exit_(0);}
    if ((r = mount_("store", "/run/store", "virtiofs", MS_RDONLY, NULL)) < 0) note(cat("the image store: ", reason(r), NULL));
    if (ros) {
        mkdir_("/run/rosetta", 0755); r = mount_("rosetta", "/run/rosetta", "virtiofs", 0, NULL); if (r == 0) r = mount_("binfmt_misc", "/proc/sys/fs/binfmt_misc", "binfmt_misc", 0, NULL);
        if (r == 0) r = spill_text("/proc/sys/fs/binfmt_misc/register", ":rosetta:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:/run/rosetta/rosetta:OCF");
        if (r < 0) note(cat("Rosetta: ", reason(r), NULL));
    }
    if (net == 1 && !fork_(0)) dhcp();
    if (net == 2 && !statat(AT_CWD,"/bin/sh",&(struct st){0},0)) { const char *bad = net_user(); if (bad) note(cat("the network: ", bad, NULL)); spill_text("/etc/resolv.conf", USER_DNS); }
    int s = (int)SC(198, 40, 1 | O_CLOEXEC, 0, 0, 0); u32 addr[4] = {40, PORT, 0xffffffffu, 0};
    if (s < 0 || SC(200, s, addr, 16, 0, 0) < 0 || SC(201, s, 128, 0, 0, 0) < 0) { note("cannot listen for the host"); sleep_ms(100); SC(142, 0xfee1dead, 672274793, 0x4321fedc, 0, 0); }
    spill_text("/run/boot-ms", str(now_ms())); signal_(SIGCHLD, 1);
    for (;;) { i64 f = SC(242, s, 0, 0, O_CLOEXEC, 0); if (f < 0) { if (f != -EINTR) sleep_ms(5); continue; } i64 pid = fork_(0); if (!pid) { close_(s); conn = (int)f; serve(); exit_(0); } close_((int)f); }
}
__asm__(".globl _start\n_start:\n mov x29, xzr\n mov x30, xzr\n b agent_main\n");
#else  // The command itself on Linux: images can be pulled and listed there, the microVM needs a Mac.
#include "linack_platform.h"
static const char only_mac[] = "Linack runs its microVMs with Apple's Virtualization framework, so it needs a Mac with Apple silicon";
ClackString lk_vm_info(void) { return clack_str_from_cstr("{\"supported\":false,\"rosetta\":\"notSupported\"}"); }
ClackString lk_vm_start(ClackString config) { (void)config; return clack_str_from_cstr(only_mac); }
int64_t lk_vm_connect(int64_t port) { (void)port; return -1; }
int64_t lk_vm_accept(void) { return -1; }
ClackString lk_vm_share(ClackString tag, ClackString path, int64_t ro) { (void)tag; (void)path; (void)ro; return clack_str_from_cstr(only_mac); }
int64_t lk_vm_running(void) { return 0; }
void lk_vm_stop(void) {}
#endif
