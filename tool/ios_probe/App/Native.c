#include "Native.h"
#include <CommonCrypto/CommonDigest.h>
#include <Security/SecureTransport.h>
#include <arpa/inet.h>
#include <errno.h>
#include <mach/mach.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e6;
}

Resources resources(void) {
    Resources r = {0};
    task_vm_info_data_t vm;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (!task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n)) r.footprint = vm.phys_footprint;
    task_power_info_data_t energy;
    n = TASK_POWER_INFO_COUNT;
    bool power = !task_info(mach_task_self(), TASK_POWER_INFO, (task_info_t)&energy, &n);
    if (power) r.wakeups = energy.task_interrupt_wakeups;
    struct rusage u;
    if (!getrusage(RUSAGE_SELF, &u)) {
        r.cpu = (u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000.0 +
                (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1000.0;
        r.valid = power && r.footprint > 0;
    }
    return r;
}

static struct addrinfo *resolve(const char *host, int port, int type) {
    char service[12];
    snprintf(service, sizeof service, "%d", port);
    struct addrinfo hints = {.ai_socktype = type}, *result = NULL;
    return getaddrinfo(host, service, &hints, &result) ? NULL : result;
}

bool resolves(const char *name, const char *expected) {
    struct addrinfo *list = resolve(name, 80, SOCK_STREAM);
    bool matched = false;
    for (struct addrinfo *p = list; p; p = p->ai_next) {
        char host[NI_MAXHOST];
        if (!getnameinfo(p->ai_addr, p->ai_addrlen, host, sizeof host, NULL, 0, NI_NUMERICHOST)
            && !strcmp(host, expected)) matched = true;
    }
    if (list) freeaddrinfo(list);
    return matched;
}

static int dial(const char *host, int port, int type, double *dns) {
    double start = now();
    struct addrinfo *list = resolve(host, port, type);
    if (dns) *dns = now() - start;
    int fd = -1;
    for (struct addrinfo *p = list; p; p = p->ai_next) {
        fd = socket(p->ai_family, type, 0);
        if (fd < 0) continue;
        int on = 1, seconds = 8;
        struct timeval t = {.tv_sec = seconds};
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t);
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, sizeof t);
        if (type == SOCK_STREAM) {
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
            setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, sizeof seconds);
        }
        if (connect(fd, p->ai_addr, p->ai_addrlen) == 0) break;
        close(fd);
        fd = -1;
    }
    if (list) freeaddrinfo(list);
    return fd;
}

static bool send_all(int fd, const void *bytes, size_t len) {
    while (len) {
        ssize_t n = send(fd, bytes, len, 0);
        if (n <= 0) return false;
        len -= n;
        bytes = (const char *)bytes + n;
    }
    return true;
}

static size_t destination(uint8_t *buf, const char *host, int port) {
    size_t n = 1;
    if (inet_pton(AF_INET, host, buf + 1) == 1) { buf[0] = 1; n += 4; }
    else if (inet_pton(AF_INET6, host, buf + 1) == 1) { buf[0] = 4; n += 16; }
    else {
        size_t length = strlen(host);
        if (!length || length > 253) return 0;
        buf[0] = 3;
        buf[1] = (uint8_t)length;
        memcpy(buf + 2, host, length);
        n += 1 + length;
    }
    buf[n++] = port >> 8;
    buf[n++] = port;
    return n;
}

static int open_path(const char *host, int port, int socks, int *relay, double *dns) {
    if (!socks) return dial(host, port, SOCK_STREAM, dns);
    int fd = dial("127.0.0.1", socks, SOCK_STREAM, NULL);
    if (fd < 0) return -1;
    uint8_t msg[264] = {5, relay ? 3 : 1, 0}, reply[264];
    size_t size = destination(msg + 3, host, port);
    if (size && send_all(fd, "\x05\x01\x00", 3) && recv(fd, reply, 2, MSG_WAITALL) == 2 &&
        reply[0] == 5 && !reply[1] && send_all(fd, msg, size + 3) &&
        recv(fd, reply, 4, MSG_WAITALL) == 4 && reply[0] == 5 && !reply[1]) {
        int len = reply[3] == 1 ? 4 : reply[3] == 4 ? 16 : 0;
        if (reply[3] == 3 && recv(fd, reply, 1, 0) == 1) len = reply[0];
        if (len && recv(fd, reply, len + 2, MSG_WAITALL) == len + 2) {
            if (relay) *relay = (reply[len] << 8) | reply[len + 1];
            return fd;
        }
    }
    close(fd);
    return -1;
}

int echo_connect(const char *host, int port, int socks) {
    return open_path(host, port, socks, NULL, NULL);
}

static EchoResult echo_failure(void) {
    return errno == EAGAIN || errno == EWOULDBLOCK || errno == ETIMEDOUT ? ECHO_TIMEOUT : ECHO_TRANSPORT;
}

EchoResult echo_block(int fd, uint64_t token, uint64_t sequence) {
    uint64_t frame[ECHO_BYTES / sizeof(uint64_t)] = {token, sequence};
    uint8_t reply[ECHO_BYTES];
    if (!send_all(fd, frame, sizeof frame)) return echo_failure();
    for (size_t got = 0; got < sizeof reply;) {
        ssize_t n = recv(fd, reply + got, sizeof reply - got, MSG_WAITALL);
        if (n < 0) return echo_failure();
        if (!n) return ECHO_TRANSPORT;
        got += n;
    }
    return memcmp(frame, reply, sizeof frame) ? ECHO_PAYLOAD : ECHO_OK;
}

int tcp_check(const char *host, int port, int socks, bool banner) {
    int fd = open_path(host, port, socks, NULL, NULL);
    if (fd < 0) return 1;
    uint8_t nonce[24], reply[24];
    arc4random_buf(nonce, sizeof nonce);
    bool ok = banner ? recv(fd, reply, sizeof reply, 0) > 0 :
        send_all(fd, nonce, sizeof nonce) && recv(fd, reply, sizeof reply, MSG_WAITALL) == sizeof nonce &&
        !memcmp(nonce, reply, sizeof nonce);
    close(fd);
    return ok ? 0 : 2;
}

int datagrams(const char *host, int port, int socks, const char *expected,
              int count, double *milliseconds, double *first) {
    uint8_t packet[320] = {0}, reply[512];
    int relay = 0, control = -1;
    size_t prefix = 0;
    if (socks) {
        size_t size = destination(packet + 3, host, port);
        if (!size) return 1;
        prefix = 3 + size;
        control = open_path("0.0.0.0", 0, socks, &relay, NULL);
        if (control < 0) return 1;
    }
    int fd = socks ? dial("127.0.0.1", relay, SOCK_DGRAM, NULL) : dial(host, port, SOCK_DGRAM, NULL);
    int status = 1;
    if (fd < 0) goto done;
    double sent[300];
    if (count < 1 || count > 300) goto done;
    for (int i = 0; i < count; i++) milliseconds[i] = -1;
    memcpy(packet + prefix, "FCP1", 4);
    arc4random_buf(packet + prefix + 4, 26);
    int tx = 0, rx = 0;
    double next = now();
    while (rx < count) {
        if (tx < count && now() >= next) {
            packet[prefix + 30] = tx >> 8;
            packet[prefix + 31] = tx;
            sent[tx++] = now();
            if (send(fd, packet, prefix + 32, 0) < 0) goto done;
            next += 50;
        }
        double left = (tx < count ? next : sent[count - 1] + 1500) - now();
        if (tx == count && left <= 0) break;
        struct pollfd p = {fd, POLLIN, 0};
        if (poll(&p, 1, left > 0 ? (int)left + 1 : 0) <= 0) continue;
        ssize_t n = recv(fd, reply, sizeof reply, 0);
        if (n < 0) goto done;
        int off = 0;
        if (socks) {
            if (n < 10 || reply[0] || reply[1] || reply[2]) continue;
            off = reply[3] == 1 ? 10 : reply[3] == 4 ? 22 : reply[3] == 3 ? 7 + reply[4] : 0;
            if (!off) continue;
        }
        if (n < off + 32 || memcmp(packet + prefix, reply + off, 30)) continue;
        if (*expected && (n != off + 32 + (ssize_t)strlen(expected) ||
                          memcmp(reply + off + 32, expected, strlen(expected)))) { status = 3; goto done; }
        int seq = (reply[off + 30] << 8) | reply[off + 31];
        if (seq < tx && milliseconds[seq] < 0) {
            double arrived = now();
            if (rx == 0) *first = arrived - sent[0];
            milliseconds[seq] = arrived - sent[seq];
            rx++;
        }
    }
    status = rx ? 0 : 2;
done:
    if (control >= 0) close(control);
    if (fd >= 0) close(fd);
    return status;
}

// SecureTransport accepts an already negotiated SOCKS stream; the client never asks the OS to choose a proxy.
typedef struct { int fd; SSLContextRef ssl; } Channel;

void *channel(void) {
    Channel *c = calloc(1, sizeof(Channel));
    if (c) c->fd = -1;
    return c;
}

void dispose(void *ctx) {
    Channel *c = ctx;
    if (!c) return;
    if (c->ssl) CFRelease(c->ssl);
    if (c->fd >= 0) close(c->fd);
    free(c);
}

static OSStatus read_tls(SSLConnectionRef ref, void *data, size_t *length) {
    ssize_t n = recv(((Channel *)ref)->fd, data, *length, MSG_WAITALL);
    if (n == (ssize_t)*length) return noErr;
    *length = n > 0 ? n : 0;
    return errSSLClosedAbort;
}

static OSStatus write_tls(SSLConnectionRef ref, const void *data, size_t *length) {
    if (send_all(((Channel *)ref)->fd, data, *length)) return noErr;
    *length = 0;
    return errSSLClosedAbort;
}

static bool secure(Channel *c, const char *pin) {
    c->ssl = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
    if (!c->ssl || SSLSetConnection(c->ssl, c) || SSLSetIOFuncs(c->ssl, read_tls, write_tls) ||
        SSLSetProtocolVersionMin(c->ssl, kTLSProtocol12) ||
        SSLSetSessionOption(c->ssl, kSSLSessionOptionBreakOnServerAuth, true) ||
        SSLHandshake(c->ssl) != errSSLServerAuthCompleted) return false;
    SecTrustRef trust = NULL;
    if (SSLCopyPeerTrust(c->ssl, &trust) || !trust) return false;
    CFArrayRef chain = SecTrustCopyCertificateChain(trust);
    CFRelease(trust);
    if (!chain) return false;
    bool valid = false;
    if (CFArrayGetCount(chain)) {
        CFDataRef leaf = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(chain, 0));
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(CFDataGetBytePtr(leaf), (CC_LONG)CFDataGetLength(leaf), digest);
        CFRelease(leaf);
        char hex[65];
        for (int i = 0; i < 32; i++) snprintf(hex + 2*i, 3, "%02x", digest[i]);
        valid = !strcmp(hex, pin);
    }
    CFRelease(chain);
    return valid && !SSLHandshake(c->ssl);
}

static bool write_http(Channel *c, const void *data, size_t size) {
    size_t n;
    return !SSLWrite(c->ssl, data, size, &n) && n == size;
}

static int exchange(Channel *c, const char *expected, const char *token, int down, int up,
                    Timing *t, double start) {
    char text[1024];
    int length = snprintf(text, sizeof text,
        "POST /%d HTTP/1.1\r\nHost: probe\r\nX-Trial: %s\r\nContent-Length: %d\r\n\r\n", down, token, up);
    if (length < 0 || length >= sizeof text || !write_http(c, text, length)) return 4;
    static const char zeros[16384];
    for (int left = up; left > 0; left -= sizeof zeros)
        if (!write_http(c, zeros, left < (int)sizeof zeros ? left : sizeof zeros)) return 4;
    char buffer[16384];
    size_t n = 0;
    if (SSLRead(c->ssl, buffer, 1, &n) || n != 1) return 4;
    t->first = now() - start;
    size_t used = 1;
    while (used < 4 || memcmp(buffer + used - 4, "\r\n\r\n", 4)) {
        if (used >= sizeof buffer - 1 || SSLRead(c->ssl, buffer + used, 1, &n) || n != 1) return 4;
        used++;
    }
    buffer[used] = 0;
    if (strncmp(buffer, "HTTP/1.1 200 ", 13)) return 5;
    snprintf(text, sizeof text, "\r\nX-Exit: %s\r\n", expected);
    if (!strstr(buffer, text)) return 6;
    snprintf(text, sizeof text, "\r\nContent-Length: %d\r\n", down);
    if (!strstr(buffer, text)) return 5;
    while (down > 0) {
        if (SSLRead(c->ssl, buffer, down < (int)sizeof buffer ? down : sizeof buffer, &n) || !n) return 4;
        down -= (int)n;
    }
    return 0;
}

Timing request(void *ctx, const char *host, int port, int socks, const char *pin,
               const char *expected, const char *token, int download, int upload) {
    Channel *c = ctx;
    double start = now();
    Timing t = { .status = 1 };
    if (!c) return t;
    errno = 0;
    if (!c->ssl) {
        c->fd = open_path(host, port, socks, NULL, &t.dns);
        if (c->fd < 0) goto done;
        t.connect = now() - start - t.dns;
        t.status = 3;
        if (!secure(c, pin)) goto done;
        t.tls = now() - start - t.dns - t.connect;
    }
    t.status = exchange(c, expected, token, download, upload, &t, start);
done:
    if (t.status && (errno == ETIMEDOUT || errno == EAGAIN)) t.status = 2;
    t.total = now() - start;
    return t;
}
