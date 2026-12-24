// Internet sockets: Winsock ones, always non-blocking for Windows, with their state watched through WSAEventSelect()
// so that poll and epoll see them. Unlike pipes they belong to the process; a child gets a duplicate of the handle.
#include "inet.h"
#pragma comment(lib, "ws2_32.lib")
#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif

static int linux_error(int e) {
    switch (e) {
    case 0: return 0;
    case WSAEWOULDBLOCK: return E_AGAIN;
    case WSAEINPROGRESS: return E_INPROGRESS;
    case WSAEALREADY: return E_ALREADY;
    case WSAENOTSOCK: return E_NOTSOCK;
    case WSAEDESTADDRREQ: return E_DESTADDRREQ;
    case WSAEMSGSIZE: return E_MSGSIZE;
    case WSAEPROTOTYPE: return E_PROTOTYPE;
    case WSAENOPROTOOPT: return E_NOPROTOOPT;
    case WSAEPROTONOSUPPORT: return E_PROTONOSUPPORT;
    case WSAESOCKTNOSUPPORT: return E_SOCKTNOSUPPORT;
    case WSAEOPNOTSUPP: return E_OPNOTSUPP;
    case WSAEAFNOSUPPORT: return E_AFNOSUPPORT;
    case WSAEADDRINUSE: return E_ADDRINUSE;
    case WSAEADDRNOTAVAIL: return E_ADDRNOTAVAIL;
    case WSAENETDOWN: return E_NETDOWN;
    case WSAENETUNREACH: return E_NETUNREACH;
    case WSAENETRESET: return E_NETRESET;
    case WSAECONNABORTED: return E_CONNABORTED;
    case WSAECONNRESET: return E_CONNRESET;
    case WSAENOBUFS: return E_NOBUFS;
    case WSAEISCONN: return E_ISCONN;
    case WSAENOTCONN: return E_NOTCONN;
    case WSAESHUTDOWN: return E_PIPE;
    case WSAETIMEDOUT: return E_TIMEDOUT;
    case WSAECONNREFUSED: return E_CONNREFUSED;
    case WSAEHOSTDOWN: return E_HOSTDOWN;
    case WSAEHOSTUNREACH: return E_HOSTUNREACH;
    case WSAEACCES: return E_ACCES;
    case WSAEFAULT: return E_FAULT;
    case WSAEMFILE: return E_MFILE;
    case WSAEINTR: return E_INTR;
    default: return E_INVAL;
    }
}

static i64 error() { return -linux_error(WSAGetLastError()); }

// Linux and Windows differ only in the number of the IPv6 family.
struct Address {
    sockaddr_storage a = {};
    int n = sizeof(sockaddr_storage);
};

static bool from_linux(const void *p, u64 n, Address &o) {
    if (n < 2 || n > sizeof o.a) return false;
    memcpy(&o.a, p, n);
    o.n = (int)n;
    if (o.a.ss_family == 10) o.a.ss_family = AF_INET6;
    return o.a.ss_family == AF_INET && n >= 16 || o.a.ss_family == AF_INET6 && n >= 28;
}

static void to_linux(Address &o, void *p, u32 *n) {
    if (!p || !n) return;
    if (o.a.ss_family == AF_INET6) o.a.ss_family = 10;
    memcpy(p, &o.a, std::min<u32>(*n, o.n));
    *n = o.n;
}

// What Windows reported is kept in f.ready; `news` counts the reports, see forget().
static void CALLBACK on_news(void *p, BOOLEAN) {
    File &f = *(File *)p;
    WSANETWORKEVENTS e;
    if (WSAEnumNetworkEvents((SOCKET)f.h, f.event, &e)) return;
    IoLock g;
    f.news++;
    auto failed = [&](int bit) { return e.lNetworkEvents & 1 << bit && e.iErrorCode[bit]; };
    if (e.lNetworkEvents & (FD_READ | FD_ACCEPT)) f.ready |= IN_;
    if (e.lNetworkEvents & FD_WRITE) f.ready |= OUT_;
    if (e.lNetworkEvents & FD_CONNECT) {
        if (failed(FD_CONNECT_BIT)) {
            f.error = linux_error(e.iErrorCode[FD_CONNECT_BIT]);
            f.ready |= IN_ | OUT_ | ERR_ | HUP_;
        } else {
            f.ready |= OUT_;
        }
        f.connecting = false;
    }
    if (e.lNetworkEvents & FD_CLOSE) {
        f.ready |= IN_ | RDHUP_;
        f.ended = true;
        if (failed(FD_CLOSE_BIT)) {
            f.error = linux_error(e.iErrorCode[FD_CLOSE_BIT]);
            f.ready |= OUT_ | ERR_ | HUP_;
        }
    }
    io_ready(f);
}

void inet_attach(File &f) {
    static int started = [] {
        WSADATA d;
        return WSAStartup(0x202, &d);
    }();
    f.event = CreateEventW(0, FALSE, FALSE, 0);
    WSAEventSelect((SOCKET)f.h, f.event, FD_READ | FD_WRITE | FD_ACCEPT | FD_CONNECT | FD_CLOSE);
    RegisterWaitForSingleObject(&f.wait, f.event, on_news, &f, INFINITE, WT_EXECUTEDEFAULT);
    f.borrowed = true;
    f.on_close = [&f] {
        UnregisterWaitEx(f.wait, INVALID_HANDLE_VALUE);
        closesocket((SOCKET)f.h);
        CloseHandle(f.event);
    };
}

static FileP wrap(SOCKET s, int type, int flags, u32 ready) {
    auto f = std::make_shared<File>();
    f->kind = File::Inet;
    f->path = "socket:[inet]";
    f->h = (HANDLE)s;
    f->type = type;
    f->flags = flags & O_NONBLOCK_ | 2;
    f->ready = ready;
    inet_attach(*f);
    return f;
}

// Runs `op` until it has a result. When Windows has nothing now, the socket is not ready until the next news; news
// that came since `op` started counts.
static i64 until_ready(File &f, u32 bit, int flags, i64 timeout, const std::function<i64()> &op) {
    for (;;) {
        u32 seen;
        {
            IoLock g;
            seen = f.news;
        }
        i64 r = op();
        if (r != -E_AGAIN) return r;
        {
            IoLock g;
            if (f.news == seen && !f.ended && !f.error) f.ready &= ~bit;
        }
        if (flags & DONTWAIT_ || f.flags & O_NONBLOCK_) return r;
        r = io_wait(
            self(), {&f}, timeout ? timeout : -1, [&](bool &) -> i64 { return f.ready & (bit | ERR_) ? 1 : 0; },
            -E_AGAIN);
        if (r < 0) return r;
    }
}

static i64 receive(File &f, void *buf, u64 n, int flags, Address *from, bool *cut) {
    n = std::min<u64>(n, 1 << 30);
    u64 all = 0;
    for (;;) {
        i64 r = until_ready(f, IN_, flags, f.receive_timeout, [&]() -> i64 {
            Address a;
            vm_touch(buf, n);
            int k = recvfrom((SOCKET)f.h, (char *)buf + all, (int)(n - all), flags & PEEK_ ? MSG_PEEK : 0,
                             (sockaddr *)&a.a, &a.n);
            if (k < 0 && WSAGetLastError() == WSAEMSGSIZE) {
                k = (int)n;
                if (cut) *cut = true;
            }
            if (k < 0) {
                i64 e = error();
                if (e == -E_CONNRESET) {
                    IoLock g;
                    f.error = 0;
                    f.ended = true;
                }
                return e == -E_NOTCONN && f.type != 1 ? -E_AGAIN : e;
            }
            if (from) {
                if (f.type == 1) a.n = 0;
                *from = a;
            }
            if (!(flags & PEEK_)) {
                IoLock g;
                u_long left = 0;
                if (f.type == 1 && !f.ended && !ioctlsocket((SOCKET)f.h, FIONREAD, &left) && !left) f.ready &= ~IN_;
            }
            return k;
        });
        if (r <= 0) return all ? all : r;
        all += r;
        if (!(flags & WAITALL_) || flags & PEEK_ || f.type != 1 || all >= n) return all;
    }
}

static i64 transmit(File &f, const void *buf, u64 n, int flags, const Address *to) {
    u64 all = 0;
    do {
        i64 r = until_ready(f, OUT_, flags, f.send_timeout, [&]() -> i64 {
            vm_touch(buf, n);
            int k = sendto((SOCKET)f.h, (const char *)buf + all, (int)std::min<u64>(n - all, 1 << 30), 0,
                           to ? (sockaddr *)&to->a : 0, to ? to->n : 0);
            return k < 0 ? error() : k;
        });
        if (r == -E_CONNABORTED || r == -E_CONNRESET && f.ended) r = -E_PIPE;
        if (r < 0) {
            if (r == -E_PIPE && !(flags & NOSIGNAL_)) signal_send(self(), LX_SIGPIPE);
            return all ? all : r;
        }
        all += r;
    } while (f.type == 1 && all < n && !(f.flags & O_NONBLOCK_ || flags & DONTWAIT_));
    return all;
}

i64 inet_read(File &f, void *buf, u64 n) { return receive(f, buf, n, 0, nullptr, nullptr); }

i64 inet_write(File &f, const void *buf, u64 n) { return transmit(f, buf, n, 0, nullptr); }

// ---- options: (level, name) of Linux to Windows ----
static bool option(u64 level, u64 name, int &l, int &n) {
    static const int map[][4] = {{LX_SOCKET, LX_SO_BROADCAST, SOL_SOCKET, SO_BROADCAST},
                                 {LX_SOCKET, LX_SO_SNDBUF, SOL_SOCKET, SO_SNDBUF},
                                 {LX_SOCKET, LX_SO_RCVBUF, SOL_SOCKET, SO_RCVBUF},
                                 {LX_SOCKET, LX_SO_KEEPALIVE, SOL_SOCKET, SO_KEEPALIVE},
                                 {LX_TCP, LX_TCP_NODELAY, IPPROTO_TCP, TCP_NODELAY},
                                 {LX_TCP, LX_TCP_KEEPIDLE, IPPROTO_TCP, TCP_KEEPIDLE},
                                 {LX_TCP, LX_TCP_KEEPINTVL, IPPROTO_TCP, TCP_KEEPINTVL},
                                 {LX_TCP, LX_TCP_KEEPCNT, IPPROTO_TCP, TCP_KEEPCNT},
                                 {LX_IP, LX_IP_TOS, IPPROTO_IP, IP_TOS},
                                 {LX_IP, LX_IP_TTL, IPPROTO_IP, IP_TTL},
                                 {LX_IP, LX_IP_MULTICAST_IF, IPPROTO_IP, IP_MULTICAST_IF},
                                 {LX_IP, LX_IP_MULTICAST_TTL, IPPROTO_IP, IP_MULTICAST_TTL},
                                 {LX_IP, LX_IP_MULTICAST_LOOP, IPPROTO_IP, IP_MULTICAST_LOOP},
                                 {LX_IP, LX_IP_ADD_MEMBERSHIP, IPPROTO_IP, IP_ADD_MEMBERSHIP},
                                 {LX_IP, LX_IP_DROP_MEMBERSHIP, IPPROTO_IP, IP_DROP_MEMBERSHIP},
                                 {LX_IPV6, LX_IPV6_V6ONLY, IPPROTO_IPV6, IPV6_V6ONLY},
                                 {LX_IPV6, LX_IPV6_UNICAST_HOPS, IPPROTO_IPV6, IPV6_UNICAST_HOPS},
                                 {LX_IPV6, LX_IPV6_MULTICAST_IF, IPPROTO_IPV6, IPV6_MULTICAST_IF},
                                 {LX_IPV6, LX_IPV6_MULTICAST_HOPS, IPPROTO_IPV6, IPV6_MULTICAST_HOPS},
                                 {LX_IPV6, LX_IPV6_MULTICAST_LOOP, IPPROTO_IPV6, IPV6_MULTICAST_LOOP},
                                 {LX_IPV6, LX_IPV6_ADD_MEMBERSHIP, IPPROTO_IPV6, IPV6_ADD_MEMBERSHIP},
                                 {LX_IPV6, LX_IPV6_DROP_MEMBERSHIP, IPPROTO_IPV6, IPV6_DROP_MEMBERSHIP}};
    for (auto &m : map) {
        if (m[0] == (int)level && m[1] == (int)name) {
            l = m[2];
            n = m[3];
            return true;
        }
    }
    return false;
}

static i64 set_option(File &f, u64 level, u64 name, const int *v, u64 n) {
    int l, o;
    if (level == LX_SOCKET && (name == LX_SO_RCVTIMEO || name == LX_SO_SNDTIMEO) && n >= 16) {
        i64 t = ((i64 *)v)[0] * 1000000000 + ((i64 *)v)[1] * 1000;
        (name == LX_SO_RCVTIMEO ? f.receive_timeout : f.send_timeout) = t;
        return 0;
    }
    if (level == LX_SOCKET && name == LX_SO_LINGER && n >= 8) {
        linger x = {(u_short)v[0], (u_short)v[1]};
        return setsockopt((SOCKET)f.h, SOL_SOCKET, SO_LINGER, (char *)&x, sizeof x) ? error() : 0;
    }
    // The rest are hints; SO_REUSEADDR would let others take the port on Windows, and is not needed after a close
    if (!option(level, name, l, o)) return 0;
    return setsockopt((SOCKET)f.h, l, o, (const char *)v, (int)n) ? error() : 0;
}

static i64 get_option(File &f, u64 level, u64 name, int *v, int *n) {
    int l, o;
    auto give = [&](int x) -> i64 {
        if (*n >= 4) {
            *v = x;
            *n = 4;
        }
        return 0;
    };
    Address a;
    if (level == LX_SOCKET) {
        switch (name) {
        case LX_SO_TYPE: return give(f.type);
        case LX_SO_ERROR: {
            IoLock g;
            int e = f.error;
            f.error = 0;
            if (e && !f.ended) f.ready &= ~ERR_;
            return give(e);
        }
        case LX_SO_ACCEPTCONN: return give(f.listening);
        case LX_SO_PROTOCOL: return give(f.type == 1 ? 6 : 17);
        case LX_SO_DOMAIN: {
            WSAPROTOCOL_INFOW i;
            int k = sizeof i;
            getsockopt((SOCKET)f.h, SOL_SOCKET, SO_PROTOCOL_INFOW, (char *)&i, &k);
            return give(i.iAddressFamily == AF_INET6 ? 10 : 2);
        }
        case LX_SO_RCVTIMEO:
        case LX_SO_SNDTIMEO: {
            i64 t = name == LX_SO_RCVTIMEO ? f.receive_timeout : f.send_timeout;
            if (*n >= 16) ((i64 *)v)[0] = t / 1000000000, ((i64 *)v)[1] = t % 1000000000 / 1000, *n = 16;
            return 0;
        }
        case LX_SO_LINGER: {
            linger x;
            int k = sizeof x;
            getsockopt((SOCKET)f.h, SOL_SOCKET, SO_LINGER, (char *)&x, &k);
            if (*n >= 8) {
                v[0] = x.l_onoff;
                v[1] = x.l_linger;
                *n = 8;
            }
            return 0;
        }
        }
    }
    if (level == LX_TCP && name == LX_TCP_MAXSEG) return give(1460);
    if (!option(level, name, l, o)) {
        if (level == LX_SOCKET) return give(0);
        return -E_NOPROTOOPT;
    }
    int x = 0, k = sizeof x;
    if (getsockopt((SOCKET)f.h, l, o, (char *)&x, &k)) return error();
    return give(k == 1 ? *(u8 *)&x : x);
}

i64 inet_socket_for(HANDLE process, int family, int type, int protocol, std::string &info) {
    if (family != AF_INET && family != AF_INET6 || type != SOCK_STREAM && type != SOCK_DGRAM ||
        protocol != 0 && protocol != IPPROTO_TCP && protocol != IPPROTO_UDP)
        return -E_PERM;
    WSADATA d;
    static int started = WSAStartup(0x202, &d);
    SOCKET s = WSASocketW(family, type, protocol, 0, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    if (s == INVALID_SOCKET) return error();
    WSAPROTOCOL_INFOW i;
    i64 r = WSADuplicateSocketW(s, GetProcessId(process), &i) ? error() : 0;
    closesocket(s);
    info.assign((char *)&i, sizeof i);
    return r;
}

static SOCKET new_socket(int family, int type, int protocol) {
    if (!boxed) return WSASocketW(family, type, protocol, 0, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    i64 e;
    std::string s = told(N_SOCKET, family, type, protocol, &e);
    if (s.size() != sizeof(WSAPROTOCOL_INFOW)) {
        WSASetLastError(e == -E_AFNOSUPPORT ? WSAEAFNOSUPPORT : e == -E_MFILE ? WSAEMFILE : WSAEACCES);
        return INVALID_SOCKET;
    }
    return WSASocketW(FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, (WSAPROTOCOL_INFOW *)s.data(), 0,
                      WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
}

// What Windows' network library reads and opens once (its list of protocols, the driver's helper for connections that
// nobody waits for), as long as this process still may
void inet_before_box() {
    WSADATA d;
    WSAStartup(0x202, &d);
    HANDLE event = CreateEventW(0, FALSE, FALSE, 0);
    for (int family : {AF_INET, AF_INET6}) {
        for (int type : {SOCK_STREAM, SOCK_DGRAM}) {
            SOCKET s = WSASocketW(family, type, 0, 0, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
            if (s == INVALID_SOCKET) continue;
            WSAEventSelect(s, event, FD_CONNECT | FD_READ);
            sockaddr_storage to = {};
            to.ss_family = (short)family;
            if (family == AF_INET)
                ((sockaddr_in &)to).sin_addr.s_addr = htonl(INADDR_LOOPBACK), ((sockaddr_in &)to).sin_port = htons(9);
            else
                ((sockaddr_in6 &)to).sin6_addr = in6addr_loopback, ((sockaddr_in6 &)to).sin6_port = htons(9);
            connect(s, (sockaddr *)&to, family == AF_INET ? sizeof(sockaddr_in) : sizeof(sockaddr_in6));
            closesocket(s);
        }
    }
    CloseHandle(event);
}

// ---- system calls ----
static i64 send_msg(File &f, MsgHdr *m, int flags) {
    Address to;
    if (m->name && m->namelen && !from_linux(m->name, m->namelen, to)) return -E_AFNOSUPPORT;
    const Address *t = m->name && m->namelen ? &to : nullptr;
    if (m->iovlen == 1) return transmit(f, m->iov[0].p, m->iov[0].n, flags, t);
    std::string b;
    for (u64 i = 0; i < m->iovlen; i++)
        b.append((char *)m->iov[i].p, m->iov[i].n);
    return transmit(f, b.data(), b.size(), flags, t);
}

static i64 recv_msg(File &f, MsgHdr *m, int flags) {
    u64 room = 0;
    for (u64 i = 0; i < m->iovlen; i++)
        room += m->iov[i].n;
    Address from;
    bool cut = false;
    i64 n;
    from.n = 0;
    if (m->iovlen == 1) {
        n = receive(f, m->iov[0].p, room, flags, &from, &cut);
    } else {
        std::string b(std::min<u64>(room, 1 << 22), 0);
        n = receive(f, b.data(), b.size(), flags, &from, &cut);
        for (u64 i = 0, at = 0; i < m->iovlen && (i64)at < n; i++) {
            u64 k = std::min<u64>(m->iov[i].n, n - at);
            memcpy(m->iov[i].p, b.data() + at, k);
            at += k;
        }
    }
    if (n < 0) return n;
    if (m->name && from.n)
        to_linux(from, m->name, &m->namelen);
    else
        m->namelen = 0;
    m->controllen = 0;
    m->flags = cut ? TRUNC_ : 0;
    return n;
}

static i64 open_socket(const u64 *a) {
    // Netlink and others
    if (a[0] != 2 && a[0] != 10) return -E_AFNOSUPPORT;
    int type = (int)a[1] & 15, af = a[0] == 2 ? AF_INET : AF_INET6;
    WSADATA d;
    static int started = WSAStartup(0x202, &d);
    if (type != 1 && type != 2) return -E_PERM;
    SOCKET s = new_socket(af, type == 1 ? SOCK_STREAM : SOCK_DGRAM, a[2] == 1 || a[2] == 58 ? 0 : (int)a[2]);
    if (s == INVALID_SOCKET) return error();
    DWORD off = 0, n;
    if (af == AF_INET6) setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *)&off, 4);
    if (type == 2) WSAIoctl(s, SIO_UDP_CONNRESET, &off, 4, 0, 0, &n, 0, 0);
    return fd_put(wrap(s, type, (int)a[1], type == 2 ? OUT_ : 0), a[1] & O_CLOEXEC_);
}

static i64 connect_socket(File &f, const u64 *a) {
    SOCKET s = (SOCKET)f.h;
    Address x;
    if (*(u16 *)a[1] == 0 && f.type == 2) {
        sockaddr z = {};
        connect(s, &z, sizeof z);
        return 0;
    }
    if (!from_linux((void *)a[1], a[2], x)) return -E_AFNOSUPPORT;
    {
        IoLock g;
        if (f.type == 1) {
            if (f.connecting) return -E_ALREADY;
            if (f.error) return -std::exchange(f.error, 0);
        }
        f.connecting = f.type == 1;
    }
    // On this computer an answer is immediate; without this Windows asks a closed port again for 2 seconds
    auto &v4 = (sockaddr_in &)x.a;
    auto &v6 = (sockaddr_in6 &)x.a;
    if (f.type == 1 &&
        (v4.sin_family == AF_INET ? v4.sin_addr.S_un.S_un_b.s_b1 == 127
                                  : IN6_IS_ADDR_LOOPBACK(&v6.sin6_addr) ||
                                        (IN6_IS_ADDR_V4MAPPED(&v6.sin6_addr) && v6.sin6_addr.s6_addr[12] == 127))) {
        TCP_INITIAL_RTO_PARAMETERS once = {TCP_INITIAL_RTO_UNSPECIFIED_RTT, TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS};
        DWORD n;
        WSAIoctl(s, SIO_TCP_INITIAL_RTO, &once, sizeof once, 0, 0, &n, 0, 0);
    }
    if (!connect(s, (sockaddr *)&x.a, x.n)) {
        IoLock g;
        f.connecting = false;
        f.ready |= OUT_;
        return 0;
    }
    if (i64 e = error(); e != -E_AGAIN) {
        IoLock g;
        f.connecting = false;
        return e;
    }
    if (f.flags & O_NONBLOCK_) return -E_INPROGRESS;
    i64 r = io_wait(self(), {&f}, -1, [&](bool &) -> i64 { return f.connecting ? 0 : f.error ? -f.error : 1; }, 0);
    if (r > 0) return 0;
    if (r != -E_INTR) {
        IoLock g;
        f.error = 0;
    }
    return r;
}

bool inet_syscall(Thread *, u32 nr, const u64 *a, i64 &ret) {
    if (nr == NR_socket) {
        if (a[0] == 1) return false;
        ret = open_socket(a);
        return true;
    }
    if (nr != NR_ioctl && (nr < NR_connect || nr > NR_getsockopt || nr == NR_socketpair) && nr != NR_accept4 &&
        nr != NR_recvmmsg && nr != NR_sendmmsg)
        return false;
    FileP p = fd_get((int)a[0]);
    if (!p || p->kind != File::Inet) return false;
    File &f = *p;
    SOCKET s = (SOCKET)f.h;
    Address x;
    ret = 0;
    switch (nr) {
    case NR_connect: ret = connect_socket(f, a); return true;
    case NR_accept:
    case NR_accept4: {
        int flags = nr == NR_accept4 ? (int)a[3] : 0;
        ret = until_ready(f, IN_, 0, f.receive_timeout, [&]() -> i64 {
            x.n = sizeof x.a;
            SOCKET n = accept(s, (sockaddr *)&x.a, &x.n);
            if (n == INVALID_SOCKET) return error();
            return fd_put(wrap(n, 1, flags, OUT_), flags & O_CLOEXEC_);
        });
        if (ret >= 0) {
            to_linux(x, (void *)a[1], (u32 *)a[2]);
            IoLock g;
            fd_set r = {1, {s}};
            timeval now = {};
            if (!select(0, &r, 0, 0, &now)) f.ready &= ~IN_;
        }
        return true;
    }
    case NR_sendto:
        if (a[4] && a[5] && !from_linux((void *)a[4], a[5], x))
            ret = -E_AFNOSUPPORT;
        else
            ret = transmit(f, (void *)a[1], a[2], (int)a[3], a[4] && a[5] ? &x : nullptr);
        return true;
    case NR_recvfrom:
        x.n = 0;
        ret = receive(f, (void *)a[1], a[2], (int)a[3], &x, nullptr);
        if (ret >= 0 && a[4] && a[5]) {
            if (x.n)
                to_linux(x, (void *)a[4], (u32 *)a[5]);
            else
                *(u32 *)a[5] = 0;
        }
        return true;
    case NR_sendmsg: ret = send_msg(f, (MsgHdr *)a[1], (int)a[2]); return true;
    case NR_recvmsg: ret = recv_msg(f, (MsgHdr *)a[1], (int)a[2]); return true;
    case NR_recvmmsg:
    case NR_sendmmsg: {

        struct Many {
            MsgHdr m;
            int pad;
            u32 n;
        } *v = (Many *)a[1];

        static_assert(sizeof(Many) == 64);
        u64 k = 0;
        for (; k < a[2]; k++) {
            i64 r = nr == NR_recvmmsg ? recv_msg(f, &v[k].m, (int)a[3] | (k ? DONTWAIT_ : 0))
                                      : send_msg(f, &v[k].m, (int)a[3]);
            if (r < 0) {
                if (!k) ret = r;
                break;
            }
            v[k].n = (u32)r;
        }
        if (k) ret = k;
        return true;
    }
    case NR_shutdown:
        if (shutdown(s, (int)a[1])) {
            ret = error();
        } else if (a[1] != 1) {
            IoLock g;
            f.ended = true;
            f.ready |= IN_ | RDHUP_;
            io_ready(f);
        }
        return true;
    case NR_bind:
        if (!from_linux((void *)a[1], a[2], x))
            ret = -E_AFNOSUPPORT;
        else if (bind(s, (sockaddr *)&x.a, x.n))
            ret = error();
        return true;
    case NR_listen:
        if (listen(s, (int)a[1]))
            ret = error();
        else
            f.listening = true;
        return true;
    case NR_getsockname:
    case NR_getpeername: {
        if (nr == NR_getsockname ? getsockname(s, (sockaddr *)&x.a, &x.n) : getpeername(s, (sockaddr *)&x.a, &x.n)) {
            if (nr == NR_getpeername || WSAGetLastError() != WSAEINVAL) {
                ret = error();
                return true;
            }
            int six = 0, k = 4;
            x = {};
            get_option(f, LX_SOCKET, LX_SO_DOMAIN, &six, &k);
            x.a.ss_family = six == 10 ? AF_INET6 : AF_INET;
            x.n = six == 10 ? 28 : 16;
        }
        to_linux(x, (void *)a[1], (u32 *)a[2]);
        return true;
    }
    case NR_setsockopt: ret = set_option(f, a[1], a[2], (int *)a[3], a[4]); return true;
    case NR_getsockopt: ret = get_option(f, a[1], a[2], (int *)a[3], (int *)a[4]); return true;
    case NR_ioctl:
        if (a[1] == IOCTL_BYTES_WAITING) {
            u_long n = 0;
            if (ioctlsocket(s, FIONREAD, &n))
                ret = error();
            else
                *(int *)a[2] = (int)n;
            return true;
        }
        if (a[1] >> 8 == 0x89) {
            ret = interface_ioctl(a[1], (u8 *)a[2]);
            return true;
        }
        return false;
    }
    return false;
}
