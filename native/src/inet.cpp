// Internet sockets: Winsock ones, always non-blocking for Windows, with their state watched through WSAEventSelect() so
// that poll and epoll see them. Unlike pipes they belong to the process; a child gets a duplicate of the handle.
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mstcpip.h>
#include <iphlpapi.h>
#include "host.h"
#include "share.h"
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "iphlpapi.lib")
#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif

enum : u32 { IN_ = 1, OUT_ = 4, ERR_ = 8, HUP_ = 0x10, RDHUP_ = 0x2000 };
constexpr int NONBLOCK_ = 04000, CLOEXEC_ = 02000000, PEEK_ = 2, DONTWAIT_ = 0x40, WAITALL_ = 0x100, NOSIGNAL_ = 0x4000, TRUNC_ = 0x20;

static int linux_error(int e) {
    switch (e) {
    case 0: return 0; case WSAEWOULDBLOCK: return 11; case WSAEINPROGRESS: return 115; case WSAEALREADY: return 114; case WSAENOTSOCK: return 88; case WSAEDESTADDRREQ: return 89; case WSAEMSGSIZE: return 90; case WSAEPROTOTYPE: return 91;
    case WSAENOPROTOOPT: return 92; case WSAEPROTONOSUPPORT: return 93; case WSAESOCKTNOSUPPORT: return 94; case WSAEOPNOTSUPP: return 95; case WSAEAFNOSUPPORT: return 97; case WSAEADDRINUSE: return 98; case WSAEADDRNOTAVAIL: return 99;
    case WSAENETDOWN: return 100; case WSAENETUNREACH: return 101; case WSAENETRESET: return 102; case WSAECONNABORTED: return 103; case WSAECONNRESET: return 104; case WSAENOBUFS: return 105; case WSAEISCONN: return 106; case WSAENOTCONN: return 107;
    case WSAESHUTDOWN: return 32; case WSAETIMEDOUT: return 110; case WSAECONNREFUSED: return 111; case WSAEHOSTDOWN: return 112; case WSAEHOSTUNREACH: return 113; case WSAEACCES: return 13; case WSAEFAULT: return 14; case WSAEMFILE: return 24; case WSAEINTR: return 4; default: return 22;
    }
}
static i64 error() { return -linux_error(WSAGetLastError()); }

// Linux and Windows differ only in the number of the IPv6 family.
struct Address { sockaddr_storage a = {}; int n = sizeof(sockaddr_storage); };
static bool from_linux(const void *p, u64 n, Address &o) { if (n < 2 || n > sizeof o.a) return false; memcpy(&o.a, p, n); o.n = (int)n; if (o.a.ss_family == 10) o.a.ss_family = AF_INET6; return o.a.ss_family == AF_INET && n >= 16 || o.a.ss_family == AF_INET6 && n >= 28; }
static void to_linux(Address &o, void *p, u32 *n) { if (!p || !n) return; if (o.a.ss_family == AF_INET6) o.a.ss_family = 10; memcpy(p, &o.a, std::min<u32>(*n, o.n)); *n = o.n; }

// What Windows reported is kept in f.ready; `news` counts the reports, see forget().
static void CALLBACK on_news(void *p, BOOLEAN) {
    File &f = *(File *)p; WSANETWORKEVENTS e; if (WSAEnumNetworkEvents((SOCKET)f.h, f.event, &e)) return;
    IoLock g; f.news++; auto failed = [&](int bit) { return e.lNetworkEvents & 1 << bit && e.iErrorCode[bit]; };
    if (e.lNetworkEvents & (FD_READ | FD_ACCEPT)) f.ready |= IN_;
    if (e.lNetworkEvents & FD_WRITE) f.ready |= OUT_;
    if (e.lNetworkEvents & FD_CONNECT) { if (failed(FD_CONNECT_BIT)) f.error = linux_error(e.iErrorCode[FD_CONNECT_BIT]), f.ready |= IN_ | OUT_ | ERR_ | HUP_; else f.ready |= OUT_; f.connecting = false; }
    if (e.lNetworkEvents & FD_CLOSE) { f.ready |= IN_ | RDHUP_; f.ended = true; if (failed(FD_CLOSE_BIT)) f.error = linux_error(e.iErrorCode[FD_CLOSE_BIT]), f.ready |= OUT_ | ERR_ | HUP_; }
    io_ready(f);
}
void inet_attach(File &f) {
    static int started = [] { WSADATA d; return WSAStartup(0x202, &d); }();
    f.event = CreateEventW(0, FALSE, FALSE, 0); WSAEventSelect((SOCKET)f.h, f.event, FD_READ | FD_WRITE | FD_ACCEPT | FD_CONNECT | FD_CLOSE); RegisterWaitForSingleObject(&f.wait, f.event, on_news, &f, INFINITE, WT_EXECUTEDEFAULT);
    f.borrowed = true; f.on_close = [&f] { UnregisterWaitEx(f.wait, INVALID_HANDLE_VALUE); closesocket((SOCKET)f.h); CloseHandle(f.event); };
}
static FileP wrap(SOCKET s, int type, int flags, u32 ready) {
    auto f = std::make_shared<File>(); f->kind = File::Inet; f->path = "socket:[inet]"; f->h = (HANDLE)s; f->type = type; f->flags = flags & NONBLOCK_ | 2; f->ready = ready; inet_attach(*f); return f;
}

// Runs `op` until it has a result. When Windows has nothing now, the socket is not ready until the next news; news that
// came since `op` started counts.
static i64 until_ready(File &f, u32 bit, int flags, i64 timeout, const std::function<i64()> &op) {
    for (;;) {
        u32 seen; { IoLock g; seen = f.news; }
        i64 r = op(); if (r != -E_AGAIN) return r;
        { IoLock g; if (f.news == seen && !f.ended && !f.error) f.ready &= ~bit; }
        if (flags & DONTWAIT_ || f.flags & NONBLOCK_) return r;
        r = io_wait(self(), {&f}, timeout ? timeout : -1, [&](bool &) -> i64 { return f.ready & (bit | ERR_) ? 1 : 0; }, -E_AGAIN); if (r < 0) return r;
    }
}
static i64 receive(File &f, void *buf, u64 n, int flags, Address *from, bool *cut) {
    n = std::min<u64>(n, 1 << 30); u64 all = 0;
    for (;;) {
        i64 r = until_ready(f, IN_, flags, f.receive_timeout, [&]() -> i64 {
            Address a; vm_touch(buf, n); int k = recvfrom((SOCKET)f.h, (char *)buf + all, (int)(n - all), flags & PEEK_ ? MSG_PEEK : 0, (sockaddr *)&a.a, &a.n);
            if (k < 0 && WSAGetLastError() == WSAEMSGSIZE) { k = (int)n; if (cut) *cut = true; }
            if (k < 0) { i64 e = error(); if (e == -104) { IoLock g; f.error = 0; f.ended = true; } return e == -107 && f.type != 1 ? -E_AGAIN : e; }
            if (from) { if (f.type == 1) a.n = 0; *from = a; }
            if (!(flags & PEEK_)) { IoLock g; u_long left = 0; if (f.type == 1 && !f.ended && !ioctlsocket((SOCKET)f.h, FIONREAD, &left) && !left) f.ready &= ~IN_; }
            return k; });
        if (r <= 0) return all ? all : r;
        all += r; if (!(flags & WAITALL_) || flags & PEEK_ || f.type != 1 || all >= n) return all;
    }
}
static i64 transmit(File &f, const void *buf, u64 n, int flags, const Address *to) {
    u64 all = 0;
    do {
        i64 r = until_ready(f, OUT_, flags, f.send_timeout, [&]() -> i64 { vm_touch(buf, n); int k = sendto((SOCKET)f.h, (const char *)buf + all, (int)std::min<u64>(n - all, 1 << 30), 0, to ? (sockaddr *)&to->a : 0, to ? to->n : 0); return k < 0 ? error() : k; });
        if (r == -103 || r == -104 && f.ended) r = -E_PIPE;
        if (r < 0) { if (r == -E_PIPE && !(flags & NOSIGNAL_)) signal_send(self(), 13); return all ? all : r; }
        all += r;
    } while (f.type == 1 && all < n && !(f.flags & NONBLOCK_ || flags & DONTWAIT_));
    return all;
}
i64 inet_read(File &f, void *buf, u64 n) { return receive(f, buf, n, 0, nullptr, nullptr); }
i64 inet_write(File &f, const void *buf, u64 n) { return transmit(f, buf, n, 0, nullptr); }

// ---- options: (level, name) of Linux to Windows ----
static bool option(u64 level, u64 name, int &l, int &n) {
    static const int map[][4] = {{1, 6, SOL_SOCKET, SO_BROADCAST}, {1, 7, SOL_SOCKET, SO_SNDBUF}, {1, 8, SOL_SOCKET, SO_RCVBUF}, {1, 9, SOL_SOCKET, SO_KEEPALIVE}, {6, 1, IPPROTO_TCP, TCP_NODELAY}, {6, 4, IPPROTO_TCP, TCP_KEEPIDLE}, {6, 5, IPPROTO_TCP, TCP_KEEPINTVL}, {6, 6, IPPROTO_TCP, TCP_KEEPCNT},
        {0, 1, IPPROTO_IP, IP_TOS}, {0, 2, IPPROTO_IP, IP_TTL}, {0, 32, IPPROTO_IP, IP_MULTICAST_IF}, {0, 33, IPPROTO_IP, IP_MULTICAST_TTL}, {0, 34, IPPROTO_IP, IP_MULTICAST_LOOP}, {0, 35, IPPROTO_IP, IP_ADD_MEMBERSHIP}, {0, 36, IPPROTO_IP, IP_DROP_MEMBERSHIP},
        {41, 26, IPPROTO_IPV6, IPV6_V6ONLY}, {41, 16, IPPROTO_IPV6, IPV6_UNICAST_HOPS}, {41, 17, IPPROTO_IPV6, IPV6_MULTICAST_IF}, {41, 18, IPPROTO_IPV6, IPV6_MULTICAST_HOPS}, {41, 19, IPPROTO_IPV6, IPV6_MULTICAST_LOOP}, {41, 20, IPPROTO_IPV6, IPV6_ADD_MEMBERSHIP}, {41, 21, IPPROTO_IPV6, IPV6_DROP_MEMBERSHIP}};
    for (auto &m : map) if (m[0] == (int)level && m[1] == (int)name) { l = m[2]; n = m[3]; return true; }
    return false;
}
static i64 set_option(File &f, u64 level, u64 name, const int *v, u64 n) {
    int l, o; if (level == 1 && (name == 20 || name == 21) && n >= 16) { i64 t = ((i64 *)v)[0] * 1000000000 + ((i64 *)v)[1] * 1000; (name == 20 ? f.receive_timeout : f.send_timeout) = t; return 0; }
    if (level == 1 && name == 13 && n >= 8) { linger x = {(u_short)v[0], (u_short)v[1]}; return setsockopt((SOCKET)f.h, SOL_SOCKET, SO_LINGER, (char *)&x, sizeof x) ? error() : 0; }
    if (!option(level, name, l, o)) return 0;           // the rest are hints; SO_REUSEADDR would let others take the port on Windows, and is not needed after a close
    return setsockopt((SOCKET)f.h, l, o, (const char *)v, (int)n) ? error() : 0;
}
static i64 get_option(File &f, u64 level, u64 name, int *v, int *n) {
    int l, o; auto give = [&](int x) -> i64 { if (*n >= 4) *v = x, *n = 4; return 0; }; Address a;
    if (level == 1) switch (name) {
    case 3: return give(f.type); case 4: { IoLock g; int e = f.error; f.error = 0; if (e && !f.ended) f.ready &= ~ERR_; return give(e); } case 30: return give(f.listening); case 38: return give(f.type == 1 ? 6 : 17);
    case 39: { WSAPROTOCOL_INFOW i; int k = sizeof i; getsockopt((SOCKET)f.h, SOL_SOCKET, SO_PROTOCOL_INFOW, (char *)&i, &k); return give(i.iAddressFamily == AF_INET6 ? 10 : 2); }
    case 20: case 21: { i64 t = name == 20 ? f.receive_timeout : f.send_timeout; if (*n >= 16) ((i64 *)v)[0] = t / 1000000000, ((i64 *)v)[1] = t % 1000000000 / 1000, *n = 16; return 0; }
    case 13: { linger x; int k = sizeof x; getsockopt((SOCKET)f.h, SOL_SOCKET, SO_LINGER, (char *)&x, &k); if (*n >= 8) v[0] = x.l_onoff, v[1] = x.l_linger, *n = 8; return 0; }
    }
    if (level == 6 && name == 2) return give(1460);
    if (!option(level, name, l, o)) { if (level == 1) return give(0); return -92; }
    int x = 0, k = sizeof x; if (getsockopt((SOCKET)f.h, l, o, (char *)&x, &k)) return error(); return give(k == 1 ? *(u8 *)&x : x);
}

// ---- network interfaces, as Linux names and describes them ----
struct Interface { std::string name; int index; u32 flags; int mtu; in_addr ip, mask; bool has_ip; u8 mac[6]; u64 in, out; };
extern bool boxed; static std::string told(u32 what, u64 x = 0, u64 y = 0, u64 z = 0, i64 *error = nullptr) { std::string s(1 << 18, 0); i64 n = server(H_NET, {what, x, y, z, (u64)s.data(), s.size()}); if (error) *error = n; s.resize(n > 0 ? n : 0); return s; }     // what a process that is shut in has to ask
static std::vector<Interface> interfaces() {
    std::vector<Interface> l; if (boxed) { std::string s = told(N_INTERFACES); for (size_t i = 0; i + 80 <= s.size(); i += 80) { Interface x; const char *p = s.data() + i; x.name = std::string(p, strnlen(p, 16)); memcpy(&x.index, p + 16, 4); memcpy(&x.flags, p + 20, 4); memcpy(&x.mtu, p + 24, 4); memcpy(&x.ip, p + 28, 4); memcpy(&x.mask, p + 32, 4); x.has_ip = p[36]; memcpy(x.mac, p + 40, 6); memcpy(&x.in, p + 48, 8); memcpy(&x.out, p + 56, 8); l.push_back(x); } return l; }
    ULONG n = 65536; std::vector<u8> b(n); auto *a = (IP_ADAPTER_ADDRESSES *)b.data(); ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    if (ULONG e = GetAdaptersAddresses(AF_UNSPEC, flags, 0, a, &n)) { if (e != ERROR_BUFFER_OVERFLOW) return l; b.resize(n); a = (IP_ADAPTER_ADDRESSES *)b.data(); if (GetAdaptersAddresses(AF_UNSPEC, flags, 0, a, &n)) return l; }
    int k = 0;
    for (; a; a = a->Next) {
        bool loop = a->IfType == IF_TYPE_SOFTWARE_LOOPBACK; if (!loop && a->OperStatus != IfOperStatusUp) continue;
        Interface i = {loop ? "lo" : "en" + std::to_string(k++), (int)(a->IfIndex ? a->IfIndex : a->Ipv6IfIndex), 0x41u | (loop ? 8u : 0x1002u), (int)std::min<ULONG>(a->Mtu, 65536)};
        for (auto *u = a->FirstUnicastAddress; u; u = u->Next) if (u->Address.lpSockaddr->sa_family == AF_INET) { i.ip = ((sockaddr_in *)u->Address.lpSockaddr)->sin_addr; ULONG m = 0; ConvertLengthToIpv4Mask(u->OnLinkPrefixLength, &m); i.mask.s_addr = m; i.has_ip = true; break; }
        memcpy(i.mac, a->PhysicalAddress, std::min<ULONG>(6, a->PhysicalAddressLength)); MIB_IF_ROW2 r = {}; r.InterfaceIndex = i.index; if (!GetIfEntry2(&r)) i.in = r.InOctets, i.out = r.OutOctets; l.push_back(i);
    }
    return l;
}
std::string inet_proc(const std::string &what, bool &known) {      // /proc/net/...
    std::string s; char b[300]; known = true; if (boxed && what == "route") return told(N_ROUTES);
    if (what == "dev") { s = "Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n"; for (auto &i : interfaces()) sprintf_s(b, "%6s: %llu 0 0 0 0 0 0 0 %llu 0 0 0 0 0 0 0\n", i.name.c_str(), i.in, i.out), s += b; return s; }
    if (what == "route") {
        s = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n"; auto l = interfaces(); MIB_IPFORWARD_TABLE2 *t; if (GetIpForwardTable2(AF_INET, &t)) return s;
        for (ULONG k = 0; k < t->NumEntries; k++) { auto &r = t->Table[k]; ULONG m = 0; ConvertLengthToIpv4Mask(r.DestinationPrefix.PrefixLength, &m); u32 gw = r.NextHop.Ipv4.sin_addr.s_addr; for (auto &i : l) if (i.index == (int)r.InterfaceIndex) sprintf_s(b, "%s\t%08X\t%08X\t%04X\t0\t0\t%lu\t%08X\t0\t0\t0\n", i.name.c_str(), r.DestinationPrefix.Prefix.Ipv4.sin_addr.s_addr, gw, 1 | (gw ? 2 : 0), r.Metric, m), s += b; }
        FreeMibTable(t); return s;
    }
    if (what == "ipv6_route" || what == "if_inet6" || what == "tcp" || what == "udp" || what == "tcp6" || what == "udp6" || what == "unix") return s;
    known = false; return s;
}
std::string inet_resolv_conf() {                        // the DNS servers of the interfaces that are up
    if (boxed) return told(N_NAME_SERVERS); std::string s; ULONG n = 65536; std::vector<u8> b(n); auto *a = (IP_ADAPTER_ADDRESSES *)b.data(); if (GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST, 0, a, &n) == ERROR_BUFFER_OVERFLOW) { b.resize(n); a = (IP_ADAPTER_ADDRESSES *)b.data(); GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST, 0, a, &n); }
    for (int six = 0; six < 2; six++) for (auto *x = a; x; x = x->Next) if (x->OperStatus == IfOperStatusUp) for (auto *d = x->FirstDnsServerAddress; d; d = d->Next) {
        char t[64]; auto *p = d->Address.lpSockaddr; if ((p->sa_family == AF_INET6) != (bool)six) continue; if (six && ((sockaddr_in6 *)p)->sin6_addr.s6_addr[0] >= 0xfe) continue;      // Windows lists local ones nobody answers at
        if (inet_ntop(p->sa_family, six ? (void *)&((sockaddr_in6 *)p)->sin6_addr : (void *)&((sockaddr_in *)p)->sin_addr, t, sizeof t)) s += std::string("nameserver ") + t + "\n"; }
    return s;
}
std::string inet_report(u32 what) {                     // the server's side
    if (what == N_NAME_SERVERS) return inet_resolv_conf(); bool known; if (what == N_ROUTES) return inet_proc("route", known); std::string s; if (what != N_INTERFACES) return s;
    for (auto &x : interfaces()) { char p[80] = {}; strncpy_s(p, 16, x.name.c_str(), _TRUNCATE); memcpy(p + 16, &x.index, 4); memcpy(p + 20, &x.flags, 4); memcpy(p + 24, &x.mtu, 4); memcpy(p + 28, &x.ip, 4); memcpy(p + 32, &x.mask, 4); p[36] = x.has_ip; memcpy(p + 40, x.mac, 6); memcpy(p + 48, &x.in, 8); memcpy(p + 56, &x.out, 8); s.append(p, 80); }
    return s;
}
i64 inet_socket_for(HANDLE process, int family, int type, int protocol, std::string &info) {
    if (family != AF_INET && family != AF_INET6 || type != SOCK_STREAM && type != SOCK_DGRAM || protocol != 0 && protocol != IPPROTO_TCP && protocol != IPPROTO_UDP) return -E_PERM; WSADATA d; static int started = WSAStartup(0x202, &d);
    SOCKET s = WSASocketW(family, type, protocol, 0, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT); if (s == INVALID_SOCKET) return error();
    WSAPROTOCOL_INFOW i; i64 r = WSADuplicateSocketW(s, GetProcessId(process), &i) ? error() : 0; closesocket(s); info.assign((char *)&i, sizeof i); return r;
}
static SOCKET new_socket(int family, int type, int protocol) {
    if (!boxed) return WSASocketW(family, type, protocol, 0, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    i64 e; std::string s = told(N_SOCKET, family, type, protocol, &e); if (s.size() != sizeof(WSAPROTOCOL_INFOW)) { WSASetLastError(e == -97 ? WSAEAFNOSUPPORT : e == -24 ? WSAEMFILE : WSAEACCES); return INVALID_SOCKET; }
    return WSASocketW(FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, (WSAPROTOCOL_INFOW *)s.data(), 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
}
// What Windows' network library reads and opens once (its list of protocols, the driver's helper for connections that nobody waits for), as long as this process still may
void inet_before_box() {
    WSADATA d; WSAStartup(0x202, &d); HANDLE event = CreateEventW(0, FALSE, FALSE, 0);
    for (int family : {AF_INET, AF_INET6}) for (int type : {SOCK_STREAM, SOCK_DGRAM}) {
        SOCKET s = WSASocketW(family, type, 0, 0, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT); if (s == INVALID_SOCKET) continue; WSAEventSelect(s, event, FD_CONNECT | FD_READ); sockaddr_storage to = {}; to.ss_family = (short)family;
        if (family == AF_INET) ((sockaddr_in &)to).sin_addr.s_addr = htonl(INADDR_LOOPBACK), ((sockaddr_in &)to).sin_port = htons(9); else ((sockaddr_in6 &)to).sin6_addr = in6addr_loopback, ((sockaddr_in6 &)to).sin6_port = htons(9);
        connect(s, (sockaddr *)&to, family == AF_INET ? sizeof(sockaddr_in) : sizeof(sockaddr_in6)); closesocket(s);
    }
    CloseHandle(event);
}
static i64 interface_ioctl(u64 what, u8 *r) {           // struct ifreq: the name, then a union
    auto l = interfaces(); if (what == 0x8912) {        // SIOCGIFCONF
        int room = *(int *)r, n = 0; u8 *out = *(u8 **)(r + 8); for (auto &i : l) if (i.has_ip) { if (out) { if (n + 40 > room) break; memset(out + n, 0, 40); strcpy((char *)out + n, i.name.c_str()); out[n + 16] = 2; memcpy(out + n + 20, &i.ip, 4); } n += 40; } *(int *)r = n; return 0; }
    for (auto &i : l) if (what == 0x8910 ? i.index == *(int *)(r + 16) : !strncmp((char *)r, i.name.c_str(), 16)) {
        auto ip = [&](u32 x) -> i64 { if (!i.has_ip) return -99; memset(r + 16, 0, 16); r[16] = 2; memcpy(r + 20, &x, 4); return 0; };
        switch (what) { case 0x8910: strcpy((char *)r, i.name.c_str()); return 0; case 0x8913: *(short *)(r + 16) = (short)i.flags; return 0; case 0x8933: *(int *)(r + 16) = i.index; return 0; case 0x8921: *(int *)(r + 16) = i.mtu; return 0; case 0x891d: *(int *)(r + 16) = 0; return 0;
        case 0x8915: return ip(i.ip.s_addr); case 0x891b: return ip(i.mask.s_addr); case 0x8919: return ip(i.ip.s_addr | ~i.mask.s_addr); case 0x8927: memset(r + 16, 0, 16); *(u16 *)(r + 16) = i.flags & 8 ? 772 : 1; memcpy(r + 18, i.mac, 6); return 0; }
        return -E_INVAL;
    }
    return -19;                                         // ENODEV
}

// ---- system calls ----
struct MsgHdr { void *name; u32 namelen, pad; struct { u8 *p; u64 n; } *iov; u64 iovlen; u8 *control; u64 controllen; int flags; };
static i64 send_msg(File &f, MsgHdr *m, int flags) {
    Address to; if (m->name && m->namelen && !from_linux(m->name, m->namelen, to)) return -97; const Address *t = m->name && m->namelen ? &to : nullptr;
    if (m->iovlen == 1) return transmit(f, m->iov[0].p, m->iov[0].n, flags, t);
    std::string b; for (u64 i = 0; i < m->iovlen; i++) b.append((char *)m->iov[i].p, m->iov[i].n); return transmit(f, b.data(), b.size(), flags, t);
}
static i64 recv_msg(File &f, MsgHdr *m, int flags) {
    u64 room = 0; for (u64 i = 0; i < m->iovlen; i++) room += m->iov[i].n; Address from; bool cut = false; i64 n; from.n = 0;
    if (m->iovlen == 1) n = receive(f, m->iov[0].p, room, flags, &from, &cut);
    else { std::string b(std::min<u64>(room, 1 << 22), 0); n = receive(f, b.data(), b.size(), flags, &from, &cut); for (u64 i = 0, at = 0; i < m->iovlen && (i64)at < n; i++) { u64 k = std::min<u64>(m->iov[i].n, n - at); memcpy(m->iov[i].p, b.data() + at, k); at += k; } }
    if (n < 0) return n; if (m->name && from.n) to_linux(from, m->name, &m->namelen); else m->namelen = 0; m->controllen = 0; m->flags = cut ? TRUNC_ : 0; return n;
}
bool inet_syscall(Thread *, u32 nr, const u64 *a, i64 &ret) {
    if (nr == 41) {                                     // socket
        if (a[0] == 1) return false;
        if (a[0] != 2 && a[0] != 10) { ret = -97; return true; }     // netlink and others
        int type = (int)a[1] & 15, af = a[0] == 2 ? AF_INET : AF_INET6; WSADATA d; static int started = WSAStartup(0x202, &d); if (type != 1 && type != 2) { ret = -E_PERM; return true; }
        SOCKET s = new_socket(af, type == 1 ? SOCK_STREAM : SOCK_DGRAM, a[2] == 1 || a[2] == 58 ? 0 : (int)a[2]); if (s == INVALID_SOCKET) { ret = error(); return true; }
        DWORD off = 0, n; if (af == AF_INET6) setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *)&off, 4); if (type == 2) WSAIoctl(s, SIO_UDP_CONNRESET, &off, 4, 0, 0, &n, 0, 0);
        ret = fd_put(wrap(s, type, (int)a[1], type == 2 ? OUT_ : 0), a[1] & CLOEXEC_); return true;
    }
    if (nr != 16 && (nr < 42 || nr > 55 || nr == 53) && nr != 288 && nr != 299 && nr != 307) return false;
    FileP p = fd_get((int)a[0]); if (!p || p->kind != File::Inet) return false; File &f = *p; SOCKET s = (SOCKET)f.h; Address x; ret = 0;
    switch (nr) {
    case 42: {                                          // connect
        if (*(u16 *)a[1] == 0 && f.type == 2) { sockaddr z = {}; connect(s, &z, sizeof z); return true; }
        if (!from_linux((void *)a[1], a[2], x)) { ret = -97; return true; }
        { IoLock g; if (f.type == 1) { if (f.connecting) { ret = -114; return true; } if (f.error) { ret = -f.error; f.error = 0; return true; } } f.connecting = f.type == 1; }
        // On this computer an answer is immediate; without this Windows asks a closed port again for 2 seconds
        auto &v4 = (sockaddr_in &)x.a; auto &v6 = (sockaddr_in6 &)x.a;
        if (f.type == 1 && (v4.sin_family == AF_INET ? v4.sin_addr.S_un.S_un_b.s_b1 == 127 : IN6_IS_ADDR_LOOPBACK(&v6.sin6_addr) || (IN6_IS_ADDR_V4MAPPED(&v6.sin6_addr) && v6.sin6_addr.s6_addr[12] == 127))) {
            TCP_INITIAL_RTO_PARAMETERS once = {TCP_INITIAL_RTO_UNSPECIFIED_RTT, TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS}; DWORD n; WSAIoctl(s, SIO_TCP_INITIAL_RTO, &once, sizeof once, 0, 0, &n, 0, 0);
        }
        if (!connect(s, (sockaddr *)&x.a, x.n)) { IoLock g; f.connecting = false; f.ready |= OUT_; return true; }
        if (ret = error(); ret != -E_AGAIN) { IoLock g; f.connecting = false; return true; }
        if (f.flags & NONBLOCK_) { ret = -115; return true; }
        ret = io_wait(self(), {&f}, -1, [&](bool &) -> i64 { return f.connecting ? 0 : f.error ? -f.error : 1; }, 0); if (ret > 0) ret = 0; else if (ret != -E_INTR) { IoLock g; f.error = 0; } return true;
    }
    case 43: case 288: {                                // accept
        int flags = nr == 288 ? (int)a[3] : 0;
        ret = until_ready(f, IN_, 0, f.receive_timeout, [&]() -> i64 { x.n = sizeof x.a; SOCKET n = accept(s, (sockaddr *)&x.a, &x.n); if (n == INVALID_SOCKET) return error(); return fd_put(wrap(n, 1, flags, OUT_), flags & CLOEXEC_); });
        if (ret >= 0) { to_linux(x, (void *)a[1], (u32 *)a[2]); IoLock g; fd_set r = {1, {s}}; timeval now = {}; if (!select(0, &r, 0, 0, &now)) f.ready &= ~IN_; }
        return true;
    }
    case 44: if (a[4] && a[5] && !from_linux((void *)a[4], a[5], x)) ret = -97; else ret = transmit(f, (void *)a[1], a[2], (int)a[3], a[4] && a[5] ? &x : nullptr); return true;
    case 45: x.n = 0; ret = receive(f, (void *)a[1], a[2], (int)a[3], &x, nullptr); if (ret >= 0 && a[4] && a[5]) { if (x.n) to_linux(x, (void *)a[4], (u32 *)a[5]); else *(u32 *)a[5] = 0; } return true;
    case 46: ret = send_msg(f, (MsgHdr *)a[1], (int)a[2]); return true;
    case 47: ret = recv_msg(f, (MsgHdr *)a[1], (int)a[2]); return true;
    case 299: case 307: {                               // recvmmsg, sendmmsg
        struct Many { MsgHdr m; int pad; u32 n; } *v = (Many *)a[1]; static_assert(sizeof(Many) == 64); u64 k = 0;
        for (; k < a[2]; k++) { i64 r = nr == 299 ? recv_msg(f, &v[k].m, (int)a[3] | (k ? DONTWAIT_ : 0)) : send_msg(f, &v[k].m, (int)a[3]); if (r < 0) { if (!k) ret = r; break; } v[k].n = (u32)r; } if (k) ret = k; return true;
    }
    case 48: if (shutdown(s, (int)a[1])) ret = error(); else if (a[1] != 1) { IoLock g; f.ended = true; f.ready |= IN_ | RDHUP_; io_ready(f); } return true;
    case 49: if (!from_linux((void *)a[1], a[2], x)) ret = -97; else if (bind(s, (sockaddr *)&x.a, x.n)) ret = error(); return true;
    case 50: if (listen(s, (int)a[1])) ret = error(); else f.listening = true; return true;
    case 51: case 52: {
        if (nr == 51 ? getsockname(s, (sockaddr *)&x.a, &x.n) : getpeername(s, (sockaddr *)&x.a, &x.n)) { if (nr == 52 || WSAGetLastError() != WSAEINVAL) { ret = error(); return true; } int six = 0, k = 4; x = {}; get_option(f, 1, 39, &six, &k); x.a.ss_family = six == 10 ? AF_INET6 : AF_INET; x.n = six == 10 ? 28 : 16; }
        to_linux(x, (void *)a[1], (u32 *)a[2]); return true;
    }
    case 54: ret = set_option(f, a[1], a[2], (int *)a[3], a[4]); return true;
    case 55: ret = get_option(f, a[1], a[2], (int *)a[3], (int *)a[4]); return true;
    case 16: if (a[1] == 0x541b) { u_long n = 0; if (ioctlsocket(s, FIONREAD, &n)) ret = error(); else *(int *)a[2] = (int)n; return true; } if (a[1] >> 8 == 0x89) { ret = interface_ioctl(a[1], (u8 *)a[2]); return true; } return false;
    }
    return false;
}
