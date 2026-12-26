// SPDX-License-Identifier: Apache-2.0
// What the Clack code asks of the system, and the part of it that is the same on macOS and Linux.
#ifndef LINACK_PLATFORM_H
#define LINACK_PLATFORM_H
#include "clack_rt.h"
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <termios.h>
#include <unistd.h>

// The virtual machine; there is one in a process. Texts are errors, empty when it worked.
ClackString lk_vm_info(void);                                             // JSON: supported, rosetta
ClackString lk_vm_start(ClackString config);                              // JSON, see src/vm.cl
int64_t lk_vm_connect(int64_t port);                                      // a descriptor, or -1
int64_t lk_vm_accept(void);                                               // waits for the next connection from the guest
ClackString lk_vm_share(ClackString tag, ClackString path, int64_t ro);   // puts a folder into a free slot
int64_t lk_vm_running(void);
void lk_vm_stop(void);

// Up to `max` bytes into `out`; 0 at the end, negative on an error.
int64_t lk_read(int64_t fd, ClackVec *out, int64_t max) {
    clack_vec_clear(out); clack_vec_reserve(out, (size_t)max);
    ssize_t n; do n = read((int)fd, out->data, (size_t)max); while (n < 0 && errno == EINTR);
    if (n > 0) out->len = (size_t)n;
    return n;
}
// Exactly `max` bytes unless the input ends.
int64_t lk_read_full(int64_t fd, ClackVec *out, int64_t max) {
    clack_vec_clear(out); clack_vec_reserve(out, (size_t)max);
    while (out->len < (size_t)max) {
        ssize_t n = read((int)fd, out->data + out->len, (size_t)max - out->len);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return -1;
        if (!n) break;
        out->len += (size_t)n;
    }
    return (int64_t)out->len;
}
static int lk_put(int fd, const uint8_t *p, size_t n) {
    while (n) { ssize_t k = write(fd, p, n); if (k < 0 && errno == EINTR) continue; if (k <= 0) return -1; p += k; n -= (size_t)k; }
    return 0;
}
int64_t lk_write(int64_t fd, const ClackVec *data) { return lk_put((int)fd, data->data, data->len); }
// One frame of the protocol in linack_ns.c. Threads may send on the same connection.
int64_t lk_frame(int64_t fd, int64_t type, const ClackVec *data) {
    static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
    uint32_t n = (uint32_t)data->len; uint8_t head[5] = {(uint8_t)type, (uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24)};
    pthread_mutex_lock(&one); int r = lk_put((int)fd, head, 5); if (!r && n) r = lk_put((int)fd, data->data, n); pthread_mutex_unlock(&one);
    return r;
}
void lk_append(ClackVec *to, const ClackVec *from) { clack_vec_reserve(to, from->len); if (from->len) memcpy(to->data + to->len, from->data, from->len); to->len += from->len; }
void lk_close(int64_t fd) { if (fd >= 0) close((int)fd); }
void lk_shutdown(int64_t fd) { shutdown((int)fd, SHUT_RDWR); }
void lk_no_more(int64_t fd) { shutdown((int)fd, SHUT_WR); }
// A UDP socket that talks to one address and gives up after a minute of silence.
int64_t lk_udp(ClackString host, ClackString port) {
    ClackCStr h, p; struct addrinfo want = {.ai_socktype = SOCK_DGRAM, .ai_flags = AI_NUMERICHOST | AI_NUMERICSERV}, *a = NULL; int fd = -1;
    if (!clack_cstr_open(&h, host)) return -1;
    if (clack_cstr_open(&p, port)) {
        if (!getaddrinfo(h.p, p.p, &want, &a) && a && (fd = socket(a->ai_family, SOCK_DGRAM, 0)) >= 0) {
            struct timeval t = {60, 0}; fcntl(fd, F_SETFD, FD_CLOEXEC); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t);
            if (connect(fd, a->ai_addr, a->ai_addrlen)) { close(fd); fd = -1; }
        }
        if (a) freeaddrinfo(a);
        clack_cstr_close(&p);
    }
    clack_cstr_close(&h); return fd;
}
int64_t lk_keep(int64_t fd) { return fcntl((int)fd, F_DUPFD_CLOEXEC, 3); }
void lk_quiet_pipes(void) { signal(SIGPIPE, SIG_IGN); }
int64_t lk_alive(int64_t pid) { return pid > 1 && (kill((pid_t)pid, 0) == 0 || errno == EPERM); }
int64_t lk_kill(int64_t pid, int64_t sig) { return pid > 1 ? kill((pid_t)pid, (int)sig) : -1; }

static struct termios lk_before; static int lk_is_raw;
static void lk_cooked(void) { if (lk_is_raw) tcsetattr(0, TCSAFLUSH, &lk_before); lk_is_raw = 0; }
static void lk_cooked_end(int s) { lk_cooked(); signal(s, SIG_DFL); raise(s); }
int64_t lk_tty_raw(int64_t on) {
    if (!on) { lk_cooked(); return 0; }
    if (tcgetattr(0, &lk_before)) return -1;
    struct termios raw = lk_before; cfmakeraw(&raw); if (tcsetattr(0, TCSANOW, &raw)) return -1;
    if (!lk_is_raw) { atexit(lk_cooked); signal(SIGTERM, lk_cooked_end); signal(SIGHUP, lk_cooked_end); }
    lk_is_raw = 1; return 0;
}
int64_t lk_tty_size(void) { struct winsize w; if (ioctl(1, TIOCGWINSZ, &w) && ioctl(0, TIOCGWINSZ, &w)) return (24 << 16) | 80; return ((int64_t)w.ws_row << 16) | w.ws_col; }

static const uint8_t lk_agent[] = {
#include "linack_agent.inc"
};
void lk_agent_bytes(ClackVec *out) { clack_vec_clear(out); clack_vec_reserve(out, sizeof lk_agent); memcpy(out->data, lk_agent, sizeof lk_agent); out->len = sizeof lk_agent; }
#endif
