// SPDX-License-Identifier: Apache-2.0
// What the Clack code asks of the system, and the part of it that is the same on macOS and Linux.
#ifndef LINACK_PLATFORM_H
#define LINACK_PLATFORM_H
#include "clack_rt.h"
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <sys/time.h>
#include <time.h>
#include <termios.h>
#include <unistd.h>

// The virtual machine; there is one in a process. Texts are errors, empty when it worked.
ClackString lk_vm_info(void);                                             // JSON: supported, rosetta
ClackString lk_vm_start(ClackString config);                              // JSON, see src/vm.cl
int64_t lk_vm_connect(int64_t port);                                      // a descriptor, or -1
int64_t lk_vm_connect_timeout(int64_t port, int64_t timeout_ms);          // bounded connect, or -1
#if !defined(__APPLE__)
int64_t lk_vm_connect_timeout(int64_t port, int64_t timeout_ms) { (void)port; (void)timeout_ms; return -1; }
#endif
int64_t lk_vm_accept(void);                                               // waits for the next connection from the guest, or -1 on stop
ClackString lk_vm_share(ClackString tag, ClackString path, int64_t ro);   // adds or removes a shared folder entry
int64_t lk_vm_running(void);
void lk_vm_stop(void);

// Up to `max` bytes into `out`; 0 at the end, negative on an error.
int64_t lk_read(int64_t fd, ClackVec *out, int64_t max) {
    clack_vec_clear(out); clack_vec_reserve(out, (size_t)max);
    ssize_t n; do n = read((int)fd, out->data, (size_t)max); while (n < 0 && errno == EINTR);
    if (n > 0) out->len = (size_t)n;
    return n;
}
static int64_t lk_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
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
// Reads up to `max` bytes with optional stop_fd (>=0) and timeout_ms (>0).
// Returns bytes read (>=0, <max on EOF), -2 if stop_fd fired, -3 on timeout, -1 on error.
int64_t lk_read_full_wait(int64_t fd, ClackVec *out, int64_t max, int64_t stop_fd, int64_t timeout_ms) {
    clack_vec_clear(out);
    if (max <= 0) return 0;
    clack_vec_reserve(out, (size_t)max);
    int64_t deadline = timeout_ms > 0 ? lk_mono_ms() + timeout_ms : 0;
    while (out->len < (size_t)max) {
        if (stop_fd >= 0 || timeout_ms > 0) {
            struct pollfd p[2] = { { (int)fd, POLLIN, 0 }, { (int)stop_fd, POLLIN, 0 } };
            nfds_t nfds = stop_fd >= 0 ? 2 : 1;
            int wait_ms = -1;
            if (timeout_ms > 0) {
                int64_t left = deadline - lk_mono_ms();
                if (left <= 0) return -3;
                wait_ms = left > 2147483647 ? 2147483647 : (int)left;
            }
            int r = poll(p, nfds, wait_ms);
            if (r < 0 && errno == EINTR) continue;
            if (r < 0) return -1;
            if (r == 0) return -3;
            if (stop_fd >= 0 && p[1].revents) return -2;
            if (!(p[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) continue;
        }
        ssize_t n = read((int)fd, out->data + out->len, (size_t)max - out->len);
        if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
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
int64_t lk_send_dgram(int64_t fd, const ClackVec *data) {
    static const uint8_t empty = 0;
    ssize_t k;
    do k = send((int)fd, data->len ? (const void *)data->data : (const void *)&empty, data->len, 0);
    while (k < 0 && errno == EINTR);
    return k < 0 ? -1 : 0;
}

// System address lookup delegates split DNS, interface policy, VPN changes
// and positive/negative caching to the native resolver, not a private TTL cache.
int64_t lk_lookup(ClackString name,int64_t v6,ClackVec *out) {
    ClackCStr host; if (!clack_cstr_open(&host,name)) return -1;
    struct addrinfo hints={.ai_family=AF_UNSPEC,.ai_socktype=SOCK_STREAM},*list=NULL;
    int rc=getaddrinfo(host.p,NULL,&hints,&list);clack_cstr_close(&host);
    if (rc) return rc==EAI_NONAME ? 0:-1;
    size_t width=v6?16:4;clack_vec_reserve(out,8*width);
    for (struct addrinfo *a=list;a && out->len<8*width;a=a->ai_next) {
        if (a->ai_family!=(v6?AF_INET6:AF_INET)) continue;
        if (v6 && ((struct sockaddr_in6 *)a->ai_addr)->sin6_scope_id) continue;
        const void *address=v6?(void *)&((struct sockaddr_in6 *)a->ai_addr)->sin6_addr:(void *)&((struct sockaddr_in *)a->ai_addr)->sin_addr;
        memcpy((uint8_t *)out->data+out->len,address,width);out->len+=width;
    }
    freeaddrinfo(list);return out->len/width;
}

// Unprivileged datagram ICMP only. Confirm the exact target, id, sequence and payload.
void lk_echo(int64_t fd,const ClackVec *h) {
    uint16_t size; uint8_t query[4096],reply[4200];
    if (h->len!=7) return;
    int v6 = ((uint8_t *)h->data)[0] == 66;
    uint8_t addr6[16];
    if (v6 && recv(fd,addr6,16,MSG_WAITALL)!=16) return;
    if (recv(fd,&size,2,MSG_WAITALL)!=2 || size<8 || size>sizeof query ||
        recv(fd,query,size,MSG_WAITALL)!=size) return;
    if (v6) {
        if (query[0]!=128 || query[1]) return;
        struct sockaddr_in6 target={.sin6_family=AF_INET6};memcpy(&target.sin6_addr,addr6,16);
        int s=socket(AF_INET6,SOCK_DGRAM,IPPROTO_ICMPV6); if (s<0) return;
        fcntl(s,F_SETFD,FD_CLOEXEC);struct pollfd p={s,POLLIN,0};
        if (!connect(s,(void *)&target,sizeof target) && send(s,query,size,0)==size && poll(&p,1,2200)>0) {
            ssize_t n=recv(s,reply,sizeof reply,0);
            if (n==size && reply[0]==129 && !reply[1] && !memcmp(query+4,reply+4,size-4)) lk_put(fd,(uint8_t *)"\1",1);
        }
        close(s);
        return;
    }
    if (query[0]!=8 || query[1]) return;
    struct sockaddr_in target={.sin_family=AF_INET};memcpy(&target.sin_addr,(uint8_t *)h->data+1,4);
    int s=socket(AF_INET,SOCK_DGRAM,IPPROTO_ICMP); if (s<0) return;
    fcntl(s,F_SETFD,FD_CLOEXEC);struct pollfd p={s,POLLIN,0};
    if (!connect(s,(void *)&target,sizeof target) && send(s,query,size,0)==size && poll(&p,1,2200)>0) {
        ssize_t n=recv(s,reply,sizeof reply,0);
        int off=n>=20 && reply[0]>>4==4 ? (reply[0]&15)*4 : 0;
        if (n==off+size && !reply[off] && !reply[off+1] && !memcmp(query+4,reply+off+4,size-4)) lk_put(fd,(uint8_t *)"\1",1);
    }
    close(s);
}

// Transfer ownership to a single poll loop after the (possibly blocking)
// connect handshake. Only the loop touches live descriptors and buffers.
#define LK_FLOWS 512
struct lk_flow {
    int fd[2],eof[2],udp; uint64_t expires;
    size_t off[2],len[2],have;
    uint8_t buf[2][65538];
};
static int lk_jobs[2]={-1,-1};
static pthread_once_t lk_pool_once=PTHREAD_ONCE_INIT;
static int lk_again(void) {return errno==EAGAIN || errno==EWOULDBLOCK || errno==EINTR;}
static int lk_progress(struct lk_flow *f,struct pollfd *p,uint64_t now) {
    if (f->udp && now>=f->expires) return -1;
    for (int i=0;i<2;i++) {
        if (p[i].revents&(POLLERR|POLLNVAL)) return -1;
        if (!(p[i].revents&(POLLIN|POLLHUP)) || f->len[i] || f->eof[i]) continue;
        uint8_t *b=f->buf[i];ssize_t n;
        if (f->udp && !i) {
            // A guest datagram can span any number of vsock reads. Keep the
            // framing bytes until send succeeds, including for empty payloads.
            size_t need=f->have<2?2:2+b[0]+256*b[1];
            n=read(f->fd[i],b+f->have,need-f->have);
            if (n<0 && lk_again()) continue;
            if (n<=0) return -1;
            f->have+=n;
            if (f->have<2 || f->have!=2u+b[0]+256u*b[1]) continue;
            n=f->have; f->have=0;
        } else if (f->udp) {
            n=recv(f->fd[i],b+2,65535,0);
            if (n<0 && lk_again()) continue;
            if (n<0) return -1;
            b[0]=n;b[1]=n>>8;n+=2;
        } else {
            n=read(f->fd[i],b,sizeof f->buf[i]);
            if (n<0 && lk_again()) continue;
            if (n<0) return -1;
            if (!n) {f->eof[i]=1;shutdown(f->fd[1-i],SHUT_WR);continue;}
        }
        f->expires=now+60; f->off[i]=0; f->len[i]=n;
    }
    for (int i=0;i<2;i++) if (f->len[i]) {
        int dst=f->fd[1-i];
        if (f->udp && !i) {
            ssize_t n=send(dst,f->buf[i]+2,f->len[i]-2,0);
            if (n<0 && lk_again()) continue;
            if (n<0 || n+2!=(ssize_t)f->len[i]) return -1;
            f->len[i]=0;continue;
        }
        ssize_t n=write(dst,f->buf[i]+f->off[i],f->len[i]);
        if (n<0 && lk_again()) continue;
        if (n<=0) return -1;
        f->off[i]+=n;f->len[i]-=n;
    }
    return f->eof[0] && f->eof[1] ? -1:0;
}
static void *lk_poll_flows(void *arg) {
    struct lk_flow *flows[LK_FLOWS]; struct pollfd p[1+2*LK_FLOWS]; int count=0;
    (void)arg;
    for (;;) {
        p[0]=(struct pollfd){lk_jobs[0],POLLIN,0};int timeout=-1;
        for (int j=0;j<count;j++) {
            struct lk_flow *f=flows[j]; if (f->udp) timeout=1000;
            for (int i=0;i<2;i++) {
                int events=(!f->len[i]&&!f->eof[i]?POLLIN:0)|(f->len[1-i]?POLLOUT:0);
                p[1+2*j+i]=(struct pollfd){events?f->fd[i]:-1,events,0};
            }
        }
        if (poll(p,1+2*count,timeout)<0) continue;
        struct timespec ts;clock_gettime(CLOCK_MONOTONIC,&ts);
        for (int j=count-1;j>=0;j--) {
            struct lk_flow *f=flows[j];
            if (lk_progress(f,p+1+2*j,ts.tv_sec)) {
                close(f->fd[0]);close(f->fd[1]);free(f);flows[j]=flows[--count];
            }
        }
        if (p[0].revents) for (int i=0;i<64;i++) {
            int job[3];if (read(lk_jobs[0],job,sizeof job)!=sizeof job) break;
            struct lk_flow *f=count<LK_FLOWS?calloc(1,sizeof *f):NULL;
            if (!f) {close(job[0]);close(job[1]);continue;}
            f->fd[0]=job[0];f->fd[1]=job[1];f->udp=job[2];f->expires=ts.tv_sec+60;
            flows[count++]=f;
        }
    }
    return NULL;
}
static void lk_pool_init(void) {
    if (pipe(lk_jobs)) return;
    for (int i=0;i<2;i++) {fcntl(lk_jobs[i],F_SETFD,FD_CLOEXEC);fcntl(lk_jobs[i],F_SETFL,O_NONBLOCK);}
    pthread_t worker;
    if (!pthread_create(&worker,NULL,lk_poll_flows,NULL)) {pthread_detach(worker);return;}
    close(lk_jobs[0]);close(lk_jobs[1]);lk_jobs[0]=lk_jobs[1]=-1;
}
void lk_relay(int64_t a,int64_t b,int64_t udp) {
    pthread_once(&lk_pool_once,lk_pool_init);
    int job[3]={(int)a,(int)b,(int)udp};
    if (lk_jobs[1]>=0 && fcntl(a,F_SETFL,O_NONBLOCK)==0 && fcntl(b,F_SETFL,O_NONBLOCK)==0 &&
        write(lk_jobs[1],job,sizeof job)==sizeof job) return;
    close(a);close(b);
}

// Per-FD striped mutexes so a slow client never stalls other connections.
#define LK_FD_LOCKS 256
static pthread_mutex_t lk_fd_locks[LK_FD_LOCKS];
static pthread_once_t lk_fd_locks_once = PTHREAD_ONCE_INIT;
static void lk_fd_locks_init(void) {
    for (int i = 0; i < LK_FD_LOCKS; i++) pthread_mutex_init(&lk_fd_locks[i], NULL);
}
// One frame of the protocol in linack_ns.c. Threads may send on the same connection.
static int lk_put_until(int fd, const uint8_t *p, size_t n, int64_t deadline) {
    while (n) {
        int64_t left = deadline - lk_mono_ms();
        if (left <= 0) return -1;
        struct pollfd pf = { fd, POLLOUT, 0 };
        int pr = poll(&pf, 1, left > 2147483647 ? 2147483647 : (int)left);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) return -1;
        if (pf.revents & (POLLERR | POLLHUP | POLLNVAL)) return -1;
        ssize_t k = send(fd, p, n, MSG_DONTWAIT);
        if (k < 0 && errno == ENOTSOCK) k = write(fd, p, n);
        if (k < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (k <= 0) return -1;
        p += k; n -= (size_t)k;
    }
    return 0;
}
int64_t lk_frame(int64_t fd, int64_t type, const ClackVec *data) {
    if (fd < 0) return -1;
    pthread_once(&lk_fd_locks_once, lk_fd_locks_init);
    pthread_mutex_t *m = &lk_fd_locks[((unsigned int)fd) & (LK_FD_LOCKS - 1)];
    uint32_t n = (uint32_t)data->len;
    uint8_t head[5] = {(uint8_t)type, (uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24)};
    pthread_mutex_lock(m);
    int r = lk_put((int)fd, head, 5);
    if (!r && n) r = lk_put((int)fd, data->data, n);
    pthread_mutex_unlock(m);
    return r;
}
int64_t lk_frame_timeout(int64_t fd, int64_t type, const ClackVec *data, int64_t timeout_ms) {
    if (fd < 0) return -1;
    if (timeout_ms <= 0) return lk_frame(fd, type, data);
    pthread_once(&lk_fd_locks_once, lk_fd_locks_init);
    pthread_mutex_t *m = &lk_fd_locks[((unsigned int)fd) & (LK_FD_LOCKS - 1)];
    int64_t deadline = lk_mono_ms() + timeout_ms;
    while (pthread_mutex_trylock(m) != 0) {
        if (lk_mono_ms() >= deadline) return -1;
        struct timespec ts = { 0, 5000000 };
        nanosleep(&ts, NULL);
    }
    uint32_t n = (uint32_t)data->len;
    uint8_t head[5] = {(uint8_t)type, (uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24)};
    int r = lk_put_until((int)fd, head, 5, deadline);
    if (!r && n) r = lk_put_until((int)fd, data->data, n, deadline);
    pthread_mutex_unlock(m);
    return r;
}
void lk_append(ClackVec *to, const ClackVec *from) { clack_vec_reserve(to, from->len); if (from->len) memcpy(to->data + to->len, from->data, from->len); to->len += from->len; }
void lk_close(int64_t fd) { if (fd >= 0) close((int)fd); }
void lk_shutdown(int64_t fd) { if (fd >= 0) shutdown((int)fd, SHUT_RDWR); }
void lk_no_more(int64_t fd) { if (fd >= 0) shutdown((int)fd, SHUT_WR); }
// Creates a close-on-exec pipe; returns (read_fd << 32) | write_fd, or -1.
int64_t lk_pipe_open(void) {
    int p[2];
    if (pipe(p) < 0) return -1;
    fcntl(p[0], F_SETFD, FD_CLOEXEC);
    fcntl(p[1], F_SETFD, FD_CLOEXEC);
    return ((int64_t)(uint32_t)p[0] << 32) | (int64_t)(uint32_t)p[1];
}
// Waits on `fd` or `stop_fd`. Returns bytes read (>0), 0 on EOF, -2 if stopped, -1 on error.
int64_t lk_poll_read(int64_t fd, int64_t stop_fd, ClackVec *out, int64_t max) {
    for (;;) {
        struct pollfd p[2] = { { (int)stop_fd, POLLIN, 0 }, { (int)fd, POLLIN, 0 } };
        int r = poll(p, 2, -1);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) return -1;
        if (p[0].revents) return -2;
        if (p[1].revents) return lk_read(fd, out, max);
    }
}
// A UDP socket that talks to one address and gives up after `timeout_ms` of silence.
int64_t lk_udp_timeout(ClackString host, ClackString port, int64_t timeout_ms) {
    ClackCStr h, p; struct addrinfo want = {.ai_socktype = SOCK_DGRAM, .ai_flags = AI_NUMERICHOST | AI_NUMERICSERV}, *a = NULL; int fd = -1;
    if (!clack_cstr_open(&h, host)) return -1;
    if (clack_cstr_open(&p, port)) {
        if (!getaddrinfo(h.p, p.p, &want, &a) && a && (fd = socket(a->ai_family, SOCK_DGRAM, 0)) >= 0) {
            struct timeval t = { (time_t)(timeout_ms / 1000), (suseconds_t)((timeout_ms % 1000) * 1000) };
            fcntl(fd, F_SETFD, FD_CLOEXEC); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t);
            if (connect(fd, a->ai_addr, a->ai_addrlen)) { close(fd); fd = -1; }
        }
        if (a) freeaddrinfo(a);
        clack_cstr_close(&p);
    }
    clack_cstr_close(&h); return fd;
}
int64_t lk_udp(ClackString host, ClackString port) { return lk_udp_timeout(host, port, 60000); }
int64_t lk_udp_bind(ClackString host, ClackString port) {
    ClackCStr h, p; struct addrinfo want = {.ai_socktype = SOCK_DGRAM, .ai_flags = AI_NUMERICHOST | AI_NUMERICSERV | AI_PASSIVE}, *a = NULL; int fd = -1;
    if (!clack_cstr_open(&h, host)) return -1;
    if (clack_cstr_open(&p, port)) {
        if (!getaddrinfo(h.p, p.p, &want, &a) && a && (fd = socket(a->ai_family, SOCK_DGRAM, 0)) >= 0) {
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            if (bind(fd, a->ai_addr, a->ai_addrlen)) { close(fd); fd = -1; }
        }
        if (a) freeaddrinfo(a);
        clack_cstr_close(&p);
    }
    clack_cstr_close(&h); return fd;
}
int64_t lk_udp_port(int64_t fd) {
    struct sockaddr_storage local;
    socklen_t size = sizeof local;
    if (getsockname((int)fd, (struct sockaddr *)&local, &size)) return -1;
    if (local.ss_family == AF_INET6) return ntohs(((struct sockaddr_in6 *)&local)->sin6_port);
    if (local.ss_family == AF_INET) return ntohs(((struct sockaddr_in *)&local)->sin_port);
    return -1;
}
int64_t lk_udp_recvfrom(int64_t fd, ClackVec *out, ClackVec *peer, int64_t timeout_ms) {
    struct pollfd p = { (int)fd, POLLIN, 0 };
    int pr = poll(&p, 1, (int)timeout_ms);
    if (pr == 0) return -2;
    if (pr < 0) return errno == EINTR ? -2 : -1;
    clack_vec_clear(out); clack_vec_reserve(out, 65535);
    clack_vec_clear(peer); clack_vec_reserve(peer, sizeof(struct sockaddr_storage));
    socklen_t alen = sizeof(struct sockaddr_storage);
    ssize_t n;
    do n = recvfrom((int)fd, out->data, 65535, 0, (struct sockaddr *)peer->data, &alen);
    while (n < 0 && errno == EINTR);
    if (n < 0) return -1;
    out->len = (size_t)n;
    peer->len = (size_t)alen;
    return (int64_t)n;
}
int64_t lk_udp_sendto(int64_t fd, const ClackVec *data, const ClackVec *peer) {
    static const uint8_t empty = 0;
    ssize_t k;
    do k = sendto((int)fd, data->len ? (const void *)data->data : (const void *)&empty, data->len, 0, (const struct sockaddr *)peer->data, (socklen_t)peer->len);
    while (k < 0 && errno == EINTR);
    return k < 0 ? -1 : 0;
}
ClackString lk_password(void) {
    char *pass = getpass("Password: ");
    ClackString result = clack_str_from_cstr(pass ? pass : "");
    if (pass) memset(pass, 0, strlen(pass));
    return result;
}
// Create auth files owner-only, including the temporary file before rename.
int64_t lk_secret_open(ClackString path) {
    ClackCStr p;
    if (!clack_cstr_open(&p, path)) return -1;
    int fd = open(p.p, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    clack_cstr_close(&p);
    return fd;
}
int64_t lk_keep(int64_t fd) { return fcntl((int)fd, F_DUPFD_CLOEXEC, 3); }
void lk_quiet_pipes(void) { signal(SIGPIPE, SIG_IGN); }
int64_t lk_alive(int64_t pid) { return pid > 1 && (kill((pid_t)pid, 0) == 0 || errno == EPERM); }
int64_t lk_kill(int64_t pid, int64_t sig) { return pid > 1 ? kill((pid_t)pid, (int)sig) : -1; }
int64_t lk_redirect_stderr(ClackString path) {
    ClackCStr p;
    if (!clack_cstr_open(&p, path)) return -1;
    int fd = open(p.p, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    clack_cstr_close(&p);
    if (fd < 0) return -1;
    int r = dup2(fd, 2);
    close(fd);
    return r < 0 ? -1 : 0;
}
int64_t lk_touch(ClackString path, int64_t mtime_secs) {
    ClackCStr p;
    if (!clack_cstr_open(&p, path)) return -1;
    int r;
    if (mtime_secs < 0) {
        r = utimes(p.p, NULL);
    } else {
        struct timeval tv[2] = {{(time_t)mtime_secs, 0}, {(time_t)mtime_secs, 0}};
        r = utimes(p.p, tv);
    }
    clack_cstr_close(&p);
    return r == 0 ? 0 : -1;
}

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

// Self-pipe signal delivery for foreground client sessions (SIGINT/SIGTERM/SIGWINCH).
static volatile int lk_sig_w = -1;
static int lk_sig_r = -1;
static int lk_sig_active = 0;
static int lk_sig_tty = 0;
static struct sigaction lk_old_int, lk_old_term, lk_old_winch;
static void lk_sig_handler(int s) {
    int e = errno;
    int w = lk_sig_w;
    if (w >= 0) { uint8_t b = (uint8_t)s; ssize_t _r = write(w, &b, 1); (void)_r; }
    errno = e;
}
int64_t lk_sig_watch(int64_t tty) {
    if (lk_sig_active) return lk_sig_r;
    int p[2];
    if (pipe(p) < 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(p[i], F_SETFD, FD_CLOEXEC);
        int fl = fcntl(p[i], F_GETFL, 0);
        if (fl >= 0) fcntl(p[i], F_SETFL, fl | O_NONBLOCK);
    }
    lk_sig_r = p[0]; lk_sig_w = p[1]; lk_sig_tty = (int)tty; lk_sig_active = 1;
    struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_handler = lk_sig_handler; sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, &lk_old_term);
    if (!tty) sigaction(SIGINT, &sa, &lk_old_int);
    else sigaction(SIGWINCH, &sa, &lk_old_winch);
    return lk_sig_r;
}
void lk_sig_unwatch(void) {
    if (!lk_sig_active) return;
    sigaction(SIGTERM, &lk_old_term, NULL);
    if (!lk_sig_tty) sigaction(SIGINT, &lk_old_int, NULL);
    else sigaction(SIGWINCH, &lk_old_winch, NULL);
    int w = lk_sig_w; lk_sig_w = -1;
    if (w >= 0) close(w);
    if (lk_sig_r >= 0) { close(lk_sig_r); lk_sig_r = -1; }
    lk_sig_active = 0;
}
// Returns signal number (>0), 0 on timeout, -2 if stop_fd fired, -1 on error.
int64_t lk_poll_event(int64_t sig_fd, int64_t stop_fd, int64_t ms) {
    struct pollfd p[2] = { { (int)stop_fd, POLLIN, 0 }, { (int)sig_fd, POLLIN, 0 } };
    int nfds = sig_fd >= 0 ? 2 : 1;
    int r = poll(p, (nfds_t)nfds, (int)ms);
    if (r < 0) return errno == EINTR ? 0 : -1;
    if (r == 0) return 0;
    if (p[0].revents) return -2;
    if (nfds == 2 && (p[1].revents & POLLIN)) {
        uint8_t b = 0;
        ssize_t n = read((int)sig_fd, &b, 1);
        if (n == 1) return (int64_t)b;
    }
    return 0;
}

static const uint8_t lk_agent[] = {
#include "linack_agent.inc"
};
static const char lk_agent_sha256[] =
#include "linack_agent_sha.inc"
;
void lk_agent_bytes(ClackVec *out) { clack_vec_clear(out); clack_vec_reserve(out, sizeof lk_agent); memcpy(out->data, lk_agent, sizeof lk_agent); out->len = sizeof lk_agent; }
ClackString lk_agent_sha(void) { return clack_str_from_cstr(lk_agent_sha256); }
int64_t lk_lz4_compress_raw(const uint8_t *src, int64_t src_len, uint8_t *dst, int64_t dst_cap);
int64_t lk_lz4_decompress_raw(const uint8_t *src, int64_t src_len, uint8_t *dst, int64_t dst_cap);
int64_t lk_lz4_compress(const ClackVec *src, ClackVec *dst) {
    clack_vec_clear(dst);
    if (src->len < 256) return 0;
    size_t cap = src->len - (src->len / 16) - 1;
    if (cap < 1) return 0;
    clack_vec_reserve(dst, cap);
    int64_t n = lk_lz4_compress_raw(src->data, (int64_t)src->len, dst->data, (int64_t)cap);
    if (n > 0) dst->len = (size_t)n;
    return n;
}
int64_t lk_lz4_decompress(const ClackVec *src, ClackVec *dst, int64_t want) {
    clack_vec_clear(dst);
    if (want < 0) return -1;
    clack_vec_reserve(dst, (size_t)want);
    int64_t n = lk_lz4_decompress_raw(src->data, (int64_t)src->len, dst->data, want);
    if (n == want) { dst->len = (size_t)n; return n; }
    return -1;
}
#endif
