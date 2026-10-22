// UDP clock exchange (NTP-style 4 timestamps) with kernel receive timestamps.
//
// Wire format, little-endian:
//   request  (20 B): u32 magic | u8 type=1 | u8 version | u16 0 | u32 seq | i64 t0
//   response (36 B): u32 magic | u8 type=2 | u8 version | u16 0 | u32 seq | i64 t0 | i64 t1 | i64 t2
// t1/t3 are kernel receive timestamps (SO_TIMESTAMP_MONOTONIC delivers mach_absolute_time ticks).
//
// The server replies from the exact local address each request was sent to (IPV6_RECVPKTINFO on the
// dual-stack socket, IPV6_PKTINFO / IP_PKTINFO on the reply): the Speaker's socket is connected to
// that address and drops datagrams from any other, and a multi-homed Host would otherwise answer
// from whatever source address the route back to the Speaker picks.

#include "SyncCore.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <netinet/in.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

enum {
    kMagic = 0x3153414D, // "MAS1"
    kTypeRequest = 1,
    kTypeResponse = 2,
    kVersion = 1,
    kRequestSize = 20,
    kResponseSize = 36,
    kTrafficClassVoice = 0xB8, // DSCP EF: voice access category on Wi-Fi
    kMaxDatagramsPerWake = 64,
    // RFC 3542 IPV6_RECVPKTINFO / IPV6_PKTINFO (netinet6/in6.h). The header only declares them
    // when __APPLE_USE_RFC_3542 is defined before it is included, but SwiftPM builds this file
    // with Clang modules and the precompiled system module ignores that macro, so they are
    // spelled out. The kernel accepts them whatever the header selection.
    kIPv6RecvPktInfo = 61,
    kIPv6PktInfo = 46,
};

// MARK: - Encoding

static void put_u32(uint8_t *p, uint32_t v) {
    v = OSSwapHostToLittleInt32(v);
    memcpy(p, &v, sizeof v);
}

static void put_i64(uint8_t *p, int64_t v) {
    uint64_t u = OSSwapHostToLittleInt64((uint64_t)v);
    memcpy(p, &u, sizeof u);
}

static uint32_t get_u32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof v);
    return OSSwapLittleToHostInt32(v);
}

static int64_t get_i64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, sizeof v);
    return (int64_t)OSSwapLittleToHostInt64(v);
}

static void put_header(uint8_t *p, uint8_t type, uint32_t seq) {
    put_u32(p, kMagic);
    p[4] = type;
    p[5] = kVersion;
    p[6] = 0;
    p[7] = 0;
    put_u32(p + 8, seq);
}

static bool header_ok(const uint8_t *p, uint8_t type) {
    return get_u32(p) == kMagic && p[4] == type && p[5] == kVersion;
}

// MARK: - Socket helpers

static void configure_socket(int fd, int family) {
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, &one, sizeof one);
    // Voice priority (WMM AC_VO on Wi-Fi) keeps queueing delay — and thus RTT jitter — low.
    // Best effort: failures are harmless.
    int service = NET_SERVICE_TYPE_VO;
    (void)setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, sizeof service);
    int tclass = kTrafficClassVoice;
    if (family == AF_INET6) {
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tclass, sizeof tclass);
    }
    (void)setsockopt(fd, IPPROTO_IP, IP_TOS, &tclass, sizeof tclass);
}

static void set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

/// Non-blocking receive of one datagram. *rxNs = kernel receive time in local ns, or "now" when
/// the timestamp control message is missing. When `dst` is non-NULL, *haveDst tells whether the
/// datagram's destination address and arrival interface (IPV6_PKTINFO) were stored in *dst.
/// Returns the datagram length, or -1 (errno set).
static ssize_t recv_timestamped(int fd, uint8_t *buf, size_t cap,
                                struct sockaddr_storage *from, socklen_t *fromLen, int64_t *rxNs,
                                struct in6_pktinfo *dst, bool *haveDst) {
    struct iovec iov = { .iov_base = buf, .iov_len = cap };
    union {
        struct cmsghdr align;
        char bytes[CMSG_SPACE(sizeof(uint64_t)) + CMSG_SPACE(sizeof(struct in6_pktinfo)) + 64];
    } control;
    struct msghdr msg;
    memset(&msg, 0, sizeof msg);
    msg.msg_name = from;
    msg.msg_namelen = from ? (socklen_t)sizeof *from : 0;
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.bytes;
    msg.msg_controllen = (socklen_t)sizeof control.bytes;

    ssize_t n;
    do {
        n = recvmsg(fd, &msg, MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        return -1;
    }

    bool stamped = false;
    if (haveDst) {
        *haveDst = false;
    }
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c != NULL; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_TIMESTAMP_MONOTONIC &&
            c->cmsg_len >= CMSG_LEN(sizeof(uint64_t))) {
            uint64_t ticks;
            memcpy(&ticks, CMSG_DATA(c), sizeof ticks);
            *rxNs = sc_ticks_to_ns(ticks);
            stamped = true;
        } else if (dst != NULL && haveDst != NULL && c->cmsg_level == IPPROTO_IPV6 &&
                   c->cmsg_type == kIPv6PktInfo && c->cmsg_len >= CMSG_LEN(sizeof(struct in6_pktinfo))) {
            memcpy(dst, CMSG_DATA(c), sizeof *dst);
            *haveDst = true;
        }
    }
    if (!stamped) {
        *rxNs = sc_now_ns();
    }
    if (fromLen) {
        *fromLen = msg.msg_namelen;
    }
    return n;
}

void sc_timesync_server_request_stop(volatile int32_t *stopFlag) {
    if (stopFlag != NULL) {
        __atomic_store_n(stopFlag, 1, __ATOMIC_RELEASE);
    }
}

static bool stop_requested(volatile int32_t *stopFlag) {
    return __atomic_load_n(stopFlag, __ATOMIC_ACQUIRE) != 0;
}

// MARK: - Server

int sc_timesync_server_open(uint16_t port, uint16_t *boundPort) {
    int fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        return -1;
    }
    set_cloexec(fd);
    int off = 0;
    (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof off);

    struct sockaddr_in6 addr;
    memset(&addr, 0, sizeof addr);
    addr.sin6_len = sizeof addr;
    addr.sin6_family = AF_INET6;
    addr.sin6_port = htons(port);
    addr.sin6_addr = in6addr_any;
    if (bind(fd, (const struct sockaddr *)&addr, sizeof addr) != 0) {
        close(fd);
        return -1;
    }
    configure_socket(fd, AF_INET6);
    // Destination address + arrival interface of every request (IPv4 ones as v4-mapped addresses),
    // so the reply can leave from the address the Speaker sent to. Without it replies still work
    // on single-homed Hosts, so a failure here is not fatal.
    int on = 1;
    (void)setsockopt(fd, IPPROTO_IPV6, kIPv6RecvPktInfo, &on, sizeof on);

    struct sockaddr_in6 bound;
    socklen_t boundLen = sizeof bound;
    if (getsockname(fd, (struct sockaddr *)&bound, &boundLen) != 0) {
        close(fd);
        return -1;
    }
    if (boundPort) {
        *boundPort = ntohs(bound.sin6_port);
    }
    return fd;
}

typedef union {
    struct cmsghdr align;
    char bytes[CMSG_SPACE(sizeof(struct in6_pktinfo))];
} source_control;

/// Fills `control` with a control message that makes a reply leave from `dst->ipi6_addr` (the
/// request's destination). Returns the control length, or 0 when that address is not a unicast one
/// a reply may come from.
static socklen_t make_source_control(source_control *control, const struct in6_pktinfo *dst) {
    memset(control, 0, sizeof *control);
    struct cmsghdr *c = (struct cmsghdr *)control->bytes;
    if (IN6_IS_ADDR_V4MAPPED(&dst->ipi6_addr)) {
        struct in_pktinfo info;
        memset(&info, 0, sizeof info);
        memcpy(&info.ipi_spec_dst, &dst->ipi6_addr.s6_addr[12], sizeof info.ipi_spec_dst);
        uint32_t host = ntohl(info.ipi_spec_dst.s_addr);
        if (host == INADDR_ANY || host == INADDR_BROADCAST || IN_MULTICAST(host)) {
            return 0;
        }
        // An IPv4 request on the dual-stack socket: XNU sends the reply through the IPv4 path,
        // which reads IP_PKTINFO. ipi_ifindex stays 0 (a non-zero index makes it ignore
        // ipi_spec_dst); the route is then scoped to the interface owning that source address.
        c->cmsg_level = IPPROTO_IP;
        c->cmsg_type = IP_PKTINFO;
        c->cmsg_len = CMSG_LEN(sizeof info);
        memcpy(CMSG_DATA(c), &info, sizeof info);
        return (socklen_t)CMSG_SPACE(sizeof info);
    }
    if (IN6_IS_ADDR_UNSPECIFIED(&dst->ipi6_addr) || IN6_IS_ADDR_MULTICAST(&dst->ipi6_addr)) {
        return 0;
    }
    // Source address + arrival interface (which also carries a link-local address' scope).
    c->cmsg_level = IPPROTO_IPV6;
    c->cmsg_type = kIPv6PktInfo;
    c->cmsg_len = CMSG_LEN(sizeof *dst);
    memcpy(CMSG_DATA(c), dst, sizeof *dst);
    return (socklen_t)CMSG_SPACE(sizeof *dst);
}

static void serve_pending(int fd) {
    for (int i = 0; i < kMaxDatagramsPerWake; i++) {
        uint8_t buf[64];
        struct sockaddr_storage from;
        socklen_t fromLen = 0;
        int64_t t1;
        struct in6_pktinfo dst;
        bool haveDst = false;
        ssize_t n = recv_timestamped(fd, buf, sizeof buf, &from, &fromLen, &t1, &dst, &haveDst);
        if (n < 0) {
            return; // EAGAIN (drained) or a transient socket error; poll again.
        }
        if (n != kRequestSize || !header_ok(buf, kTypeRequest) || fromLen == 0) {
            continue;
        }
        uint8_t reply[kResponseSize];
        put_header(reply, kTypeResponse, get_u32(buf + 8));
        memcpy(reply + 12, buf + 12, 8); // t0 echo
        put_i64(reply + 20, t1);

        struct iovec iov = { .iov_base = reply, .iov_len = sizeof reply };
        source_control control;
        struct msghdr msg;
        memset(&msg, 0, sizeof msg);
        msg.msg_name = &from;
        msg.msg_namelen = fromLen;
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        socklen_t controlLen = haveDst ? make_source_control(&control, &dst) : 0;
        if (controlLen > 0) {
            msg.msg_control = control.bytes;
            msg.msg_controllen = controlLen;
        }

        put_i64(reply + 28, sc_now_ns()); // t2, as late as possible
        if (sendmsg(fd, &msg, 0) < 0 && controlLen > 0) {
            // The pinned source is unusable (e.g. the address just went away, or a scope the
            // kernel won't combine with the destination): answer the way a wildcard socket would.
            put_i64(reply + 28, sc_now_ns());
            (void)sendto(fd, reply, sizeof reply, 0, (const struct sockaddr *)&from, fromLen);
        }
    }
}

void sc_timesync_server_run(int fd, volatile int32_t *stopFlag) {
    if (fd < 0 || stopFlag == NULL) {
        return;
    }
    while (!stop_requested(stopFlag)) {
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int r = poll(&pfd, 1, 100);
        if (r < 0) {
            if (errno == EINTR || errno == EAGAIN) {
                continue;
            }
            return;
        }
        if (r == 0) {
            continue;
        }
        if (pfd.revents & POLLNVAL) {
            return;
        }
        serve_pending(fd);
    }
}

// MARK: - Client

int sc_timesync_client_open(const struct sockaddr *host, socklen_t hostLen) {
    if (host == NULL) {
        return -1;
    }
    int family = host->sa_family;
    socklen_t minLen;
    if (family == AF_INET) {
        minLen = sizeof(struct sockaddr_in);
    } else if (family == AF_INET6) {
        minLen = sizeof(struct sockaddr_in6);
    } else {
        return -1;
    }
    if (hostLen < minLen) {
        return -1;
    }
    int fd = socket(family, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        return -1;
    }
    set_cloexec(fd);
    if (connect(fd, host, hostLen) != 0) {
        close(fd);
        return -1;
    }
    configure_socket(fd, family);
    return fd;
}

/// Discards queued datagrams (late replies to earlier, timed-out queries) and pending socket errors.
static void drain(int fd) {
    for (int i = 0; i < kMaxDatagramsPerWake; i++) {
        uint8_t buf[64];
        ssize_t n;
        do {
            n = recv(fd, buf, sizeof buf, MSG_DONTWAIT);
        } while (n < 0 && errno == EINTR);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return;
        }
    }
}

int sc_timesync_client_query(int fd, uint32_t seq, int timeoutMs, sc_time_sample *out) {
    if (fd < 0 || out == NULL) {
        return -1;
    }
    if (timeoutMs < 0) {
        timeoutMs = 0;
    }
    drain(fd);

    uint8_t request[kRequestSize];
    put_header(request, kTypeRequest, seq);
    int64_t t0 = sc_now_ns();
    put_i64(request + 12, t0);
    ssize_t sent;
    do {
        sent = send(fd, request, sizeof request, 0);
    } while (sent < 0 && errno == EINTR);
    if (sent != (ssize_t)sizeof request) {
        return -1;
    }

    // Timeouts are not sync timestamps: measure them on the unperturbed clock.
    int64_t deadline = sc_real_now_ns() + (int64_t)timeoutMs * 1000000;
    for (;;) {
        int64_t remaining = deadline - sc_real_now_ns();
        if (remaining <= 0) {
            return -1;
        }
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int r = poll(&pfd, 1, (int)((remaining + 999999) / 1000000));
        if (r < 0) {
            if (errno == EINTR || errno == EAGAIN) {
                continue;
            }
            return -1;
        }
        if (r == 0) {
            continue;
        }
        if (pfd.revents & POLLNVAL) {
            return -1;
        }

        uint8_t buf[64];
        int64_t t3;
        ssize_t n = recv_timestamped(fd, buf, sizeof buf, NULL, NULL, &t3, NULL, NULL);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                continue;
            }
            return -1; // e.g. ECONNREFUSED: nobody listens on the host port.
        }
        if (n != kResponseSize || !header_ok(buf, kTypeResponse) ||
            get_u32(buf + 8) != seq || get_i64(buf + 12) != t0) {
            continue; // stale or foreign reply
        }
        out->t0 = t0;
        out->t1 = get_i64(buf + 20);
        out->t2 = get_i64(buf + 28);
        out->t3 = t3;
        return 0;
    }
}

void sc_timesync_close(int fd) {
    if (fd >= 0) {
        close(fd);
    }
}
