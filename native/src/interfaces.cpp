// What a program can know of the network: its interfaces, routes and name servers, as Linux shows them in /proc/net,
// /etc/resolv.conf and through ioctl(). A process that is shut in gets them from the server.
#include "inet.h"
#pragma comment(lib, "iphlpapi.lib")

// ---- network interfaces, as Linux names and describes them ----
struct Interface {
    std::string name;
    int index;
    u32 flags;
    int mtu;
    in_addr ip, mask;
    bool has_ip;
    u8 mac[6];
    u64 in, out;
};

std::string told(u32 what, u64 x, u64 y, u64 z, i64 *error) {
    std::string s(1 << 18, 0);
    i64 n = server(H_NET, {what, x, y, z, (u64)s.data(), s.size()});
    if (error) *error = n;
    s.resize(n > 0 ? n : 0);
    return s;
}

static std::vector<Interface> interfaces() {
    std::vector<Interface> l;
    if (boxed) {
        std::string s = told(N_INTERFACES);
        for (size_t i = 0; i + 80 <= s.size(); i += 80) {
            Interface x;
            const char *p = s.data() + i;
            x.name = std::string(p, strnlen(p, 16));
            memcpy(&x.index, p + 16, 4);
            memcpy(&x.flags, p + 20, 4);
            memcpy(&x.mtu, p + 24, 4);
            memcpy(&x.ip, p + 28, 4);
            memcpy(&x.mask, p + 32, 4);
            x.has_ip = p[36];
            memcpy(x.mac, p + 40, 6);
            memcpy(&x.in, p + 48, 8);
            memcpy(&x.out, p + 56, 8);
            l.push_back(x);
        }
        return l;
    }
    ULONG n = 65536;
    std::vector<u8> b(n);
    auto *a = (IP_ADAPTER_ADDRESSES *)b.data();
    ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    if (ULONG e = GetAdaptersAddresses(AF_UNSPEC, flags, 0, a, &n)) {
        if (e != ERROR_BUFFER_OVERFLOW) return l;
        b.resize(n);
        a = (IP_ADAPTER_ADDRESSES *)b.data();
        if (GetAdaptersAddresses(AF_UNSPEC, flags, 0, a, &n)) return l;
    }
    int k = 0;
    for (; a; a = a->Next) {
        bool loop = a->IfType == IF_TYPE_SOFTWARE_LOOPBACK;
        if (!loop && a->OperStatus != IfOperStatusUp) continue;
        Interface i = {loop ? "lo" : "en" + std::to_string(k++), (int)(a->IfIndex ? a->IfIndex : a->Ipv6IfIndex),
                       0x41u | (loop ? 8u : 0x1002u), (int)std::min<ULONG>(a->Mtu, 65536)};
        for (auto *u = a->FirstUnicastAddress; u; u = u->Next) {
            if (u->Address.lpSockaddr->sa_family == AF_INET) {
                i.ip = ((sockaddr_in *)u->Address.lpSockaddr)->sin_addr;
                ULONG m = 0;
                ConvertLengthToIpv4Mask(u->OnLinkPrefixLength, &m);
                i.mask.s_addr = m;
                i.has_ip = true;
                break;
            }
        }
        memcpy(i.mac, a->PhysicalAddress, std::min<ULONG>(6, a->PhysicalAddressLength));
        MIB_IF_ROW2 r = {};
        r.InterfaceIndex = i.index;
        if (!GetIfEntry2(&r)) {
            i.in = r.InOctets;
            i.out = r.OutOctets;
        }
        l.push_back(i);
    }
    return l;
}

// /proc/net/...
std::string inet_proc(const std::string &what, bool &known) {
    std::string s;
    char b[300];
    known = true;
    if (boxed && what == "route") return told(N_ROUTES);
    if (what == "dev") {
        s = "Inter-|   Receive                                                |  Transmit\n face |bytes    packets "
            "errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n";
        for (auto &i : interfaces()) {
            sprintf_s(b, "%6s: %llu 0 0 0 0 0 0 0 %llu 0 0 0 0 0 0 0\n", i.name.c_str(), i.in, i.out);
            s += b;
        }
        return s;
    }
    if (what == "route") {
        s = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n";
        auto l = interfaces();
        MIB_IPFORWARD_TABLE2 *t;
        if (GetIpForwardTable2(AF_INET, &t)) return s;
        for (ULONG k = 0; k < t->NumEntries; k++) {
            auto &r = t->Table[k];
            ULONG m = 0;
            ConvertLengthToIpv4Mask(r.DestinationPrefix.PrefixLength, &m);
            u32 gw = r.NextHop.Ipv4.sin_addr.s_addr;
            for (auto &i : l) {
                if (i.index == (int)r.InterfaceIndex) {
                    sprintf_s(b, "%s\t%08X\t%08X\t%04X\t0\t0\t%lu\t%08X\t0\t0\t0\n", i.name.c_str(),
                              r.DestinationPrefix.Prefix.Ipv4.sin_addr.s_addr, gw, 1 | (gw ? 2 : 0), r.Metric, m);
                    s += b;
                }
            }
        }
        FreeMibTable(t);
        return s;
    }
    if (what == "ipv6_route" || what == "if_inet6" || what == "tcp" || what == "udp" || what == "tcp6" ||
        what == "udp6" || what == "unix")
        return s;
    known = false;
    return s;
}

// The DNS servers of the interfaces that are up
std::string inet_resolv_conf() {
    if (boxed) return told(N_NAME_SERVERS);
    std::string s;
    ULONG n = 65536;
    std::vector<u8> b(n);
    auto *a = (IP_ADAPTER_ADDRESSES *)b.data();
    if (GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST, 0, a, &n) ==
        ERROR_BUFFER_OVERFLOW) {
        b.resize(n);
        a = (IP_ADAPTER_ADDRESSES *)b.data();
        GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST, 0, a, &n);
    }
    for (int six = 0; six < 2; six++) {
        for (auto *x = a; x; x = x->Next) {
            if (x->OperStatus == IfOperStatusUp) {
                for (auto *d = x->FirstDnsServerAddress; d; d = d->Next) {
                    // Windows lists local ones nobody answers at
                    char t[64];
                    auto *p = d->Address.lpSockaddr;
                    if ((p->sa_family == AF_INET6) != (bool)six) continue;
                    if (six && ((sockaddr_in6 *)p)->sin6_addr.s6_addr[0] >= 0xfe) continue;
                    if (inet_ntop(p->sa_family,
                                  six ? (void *)&((sockaddr_in6 *)p)->sin6_addr : (void *)&((sockaddr_in *)p)->sin_addr,
                                  t, sizeof t))
                        s += std::string("nameserver ") + t + "\n";
                }
            }
        }
    }
    return s;
}

// The server's side
std::string inet_report(u32 what) {
    if (what == N_NAME_SERVERS) return inet_resolv_conf();
    bool known;
    if (what == N_ROUTES) return inet_proc("route", known);
    std::string s;
    if (what != N_INTERFACES) return s;
    for (auto &x : interfaces()) {
        char p[80] = {};
        strncpy_s(p, 16, x.name.c_str(), _TRUNCATE);
        memcpy(p + 16, &x.index, 4);
        memcpy(p + 20, &x.flags, 4);
        memcpy(p + 24, &x.mtu, 4);
        memcpy(p + 28, &x.ip, 4);
        memcpy(p + 32, &x.mask, 4);
        p[36] = x.has_ip;
        memcpy(p + 40, x.mac, 6);
        memcpy(p + 48, &x.in, 8);
        memcpy(p + 56, &x.out, 8);
        s.append(p, 80);
    }
    return s;
}

// Linux' ioctls about interfaces (SIOCGIF...)
enum {
    GET_IF_NAME = 0x8910,
    GET_IF_CONFIGURATION = 0x8912,
    GET_IF_FLAGS = 0x8913,
    GET_IF_ADDRESS = 0x8915,
    GET_IF_BROADCAST = 0x8919,
    GET_IF_MASK = 0x891b,
    GET_IF_METRIC = 0x891d,
    GET_IF_MTU = 0x8921,
    GET_IF_HARDWARE = 0x8927,
    GET_IF_INDEX = 0x8933
};

// r: struct ifreq, the name, then a union; or for GET_IF_CONFIGURATION struct ifconf
i64 interface_ioctl(u64 what, u8 *r) {
    auto l = interfaces();
    if (what == GET_IF_CONFIGURATION) {
        int room = *(int *)r, n = 0;
        u8 *out = *(u8 **)(r + 8);
        for (auto &i : l) {
            if (i.has_ip) {
                if (out) {
                    if (n + 40 > room) break;
                    memset(out + n, 0, 40);
                    strcpy((char *)out + n, i.name.c_str());
                    out[n + 16] = 2;
                    memcpy(out + n + 20, &i.ip, 4);
                }
                n += 40;
            }
        }
        *(int *)r = n;
        return 0;
    }
    for (auto &i : l) {
        if (what == GET_IF_NAME ? i.index == *(int *)(r + 16) : !strncmp((char *)r, i.name.c_str(), 16)) {
            auto ip = [&](u32 x) -> i64 {
                if (!i.has_ip) return -E_ADDRNOTAVAIL;
                memset(r + 16, 0, 16);
                r[16] = 2;
                memcpy(r + 20, &x, 4);
                return 0;
            };
            switch (what) {
            case GET_IF_NAME: strcpy((char *)r, i.name.c_str()); return 0;
            case GET_IF_FLAGS: *(short *)(r + 16) = (short)i.flags; return 0;
            case GET_IF_INDEX: *(int *)(r + 16) = i.index; return 0;
            case GET_IF_MTU: *(int *)(r + 16) = i.mtu; return 0;
            case GET_IF_METRIC: *(int *)(r + 16) = 0; return 0;
            case GET_IF_ADDRESS: return ip(i.ip.s_addr);
            case GET_IF_MASK: return ip(i.mask.s_addr);
            case GET_IF_BROADCAST: return ip(i.ip.s_addr | ~i.mask.s_addr);
            case GET_IF_HARDWARE:
                memset(r + 16, 0, 16);
                *(u16 *)(r + 16) = i.flags & 8 ? 772 : 1; // loopback, Ethernet
                memcpy(r + 18, i.mac, 6);
                return 0;
            }
            return -E_INVAL;
        }
    }
    return -E_NODEV;
}
