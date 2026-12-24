// Pipes and Unix sockets as a program sees them. They live in the server (events.cpp, server.cpp) and are asked for
// everything there; files that travel over them go there and come back as Wires (share.h).
#include "share.h"

constexpr int SOCKET_SIZE = 262144;

i64 remote_read(File &f, void *buf, u64 n, int flags, std::vector<FileP> *fds, bool *cut, std::string *from) {
    u64 out[4] = {};
    char address[110];
    if (f.flags & O_NONBLOCK_) flags |= DONTWAIT_;
    i64 r = server(H_READ, {f.id, (u64)buf, n, (u64)flags, from ? (u64)address : 0}, out, nullptr, fds);
    if (cut) *cut = out[1];
    if (from) from->assign(address, out[2]);
    return r;
}

i64 remote_write(File &f, const void *buf, u64 n, int flags, std::vector<FileP> *fds, u64 to) {
    i64 r =
        server(H_WRITE, {f.id, (u64)buf, n, (u64)flags | (f.flags & O_NONBLOCK_ ? DONTWAIT_ : 0), to}, nullptr, fds);
    if (r == -E_PIPE && !(flags & NOSIGNAL_)) signal_send(self(), LX_SIGPIPE);
    return r;
}

// The file number that a socket address names, 0 with `err`: none.
static u64 address_file(const void *p, u64 n, int &err, bool create = false) {
    std::string path((const char *)p + 2, n > 2 ? n - 2 : 0);
    err = 0;
    if (n < 3 || *(u16 *)p != 1) {
        err = E_INVAL;
        return 0;
    }
    if (!path[0]) return std::hash<std::string>()(path) | 1ull << 63; // a name outside the file system
    return socket_file(path.c_str(), create, err);
}

static i64 send_msg(File &f, MsgHdr *m, int flags) {
    std::string data;
    std::vector<FileP> fds;
    int err = 0;
    u64 to = m->name && m->namelen ? address_file(m->name, m->namelen, err) : 0;
    if (err) return -err;
    for (u64 i = 0; i < m->iovlen; i++)
        data.append((char *)m->iov[i].p, m->iov[i].n);
    for (u64 at = 0; m->control && at + sizeof(CmsgHdr) <= m->controllen;) {
        auto *c = (CmsgHdr *)(m->control + at);
        if (c->len < 16) break;
        if (c->level == 1 && c->type == 1) {
            for (u64 i = 0; i < (c->len - 16) / 4; i++) {
                FileP x = fd_get(((int *)(c + 1))[i]);
                if (!x) return -E_BADF;
                fds.push_back(x);
            }
        }
        at += (c->len + 7) & ~7ull;
    }
    return remote_write(f, data.data(), data.size(), flags, &fds, to);
}

static i64 recv_msg(File &f, MsgHdr *m, int flags) {
    u64 room = 0;
    for (u64 i = 0; i < m->iovlen; i++)
        room += m->iov[i].n;
    std::string data(std::min<u64>(room, 1 << 20), 0), from;
    std::vector<FileP> fds;
    bool cut = false;
    i64 n = io_read(f, data.data(), data.size(), flags, &fds, &cut, &from);
    if (n < 0) return n;
    for (u64 i = 0, at = 0; i < m->iovlen && at < (u64)n; i++) {
        u64 k = std::min<u64>(m->iov[i].n, n - at);
        memcpy(m->iov[i].p, data.data() + at, k);
        at += k;
    }
    if (m->name) memcpy(m->name, from.data(), std::min<u64>(m->namelen, from.size()));
    m->namelen = (u32)from.size();
    m->flags = cut ? 0x20 : 0;
    u64 fit = m->control && m->controllen >= 20 ? std::min<u64>(fds.size(), (m->controllen - 16) / 4) : 0;
    if (fit < fds.size()) m->flags |= 8;
    if (fit) {
        auto *c = (CmsgHdr *)m->control;
        c->len = 16 + 4 * fit;
        c->level = 1;
        c->type = 1;
        for (u64 i = 0; i < fit; i++)
            ((int *)(c + 1))[i] = fd_put(fds[i], flags & CMSG_CLOEXEC_);
        m->controllen = (c->len + 7) & ~7ull;
        if (m->controllen > 16 + 4 * fit) m->controllen = c->len;
    } else {
        m->controllen = 0;
    }
    return n;
}

static i64 socket_name(File &f, int which, void *p, u32 *n) {
    char b[110] = {1, 0};
    i64 r = server(H_NAME, {f.id, (u64)which, (u64)b});
    if (r < 0) return r;
    if (!r) r = 2;
    memcpy(p, b, std::min<i64>(*n, r));
    *n = (u32)r;
    return 0;
}

bool sockets_syscall(Thread *, u32 nr, const u64 *a, i64 &ret) {
    auto on_socket = [&](auto fn) {
        FileP f = fd_get((int)a[0]);
        ret = !f ? -E_BADF : f->kind == File::Socket ? fn(*f) : -E_NOTSOCK;
        return true;
    };
    switch (nr) {
    case NR_pipe:
    case NR_pipe2: {
        int flags = nr == NR_pipe2 ? (int)a[1] : 0;
        u64 id[4];
        if ((ret = server(H_PIPE, {}, id)) < 0) return true;
        ((int *)a[0])[0] = fd_put(remote_file((int)id[0], flags & O_NONBLOCK_, "pipe:"), flags & O_CLOEXEC_);
        ((int *)a[0])[1] = fd_put(remote_file((int)id[1], flags & O_NONBLOCK_ | 1, "pipe:"), flags & O_CLOEXEC_);
        return true;
    }
    case NR_socketpair: {
        int type = (int)a[1];
        u64 id[4];
        if ((ret = server(H_SOCKETPAIR, {a[1] & 15}, id)) < 0) return true;
        for (int i = 0; i < 2; i++)
            ((int *)a[3])[i] = fd_put(remote_file((int)id[i], type & O_NONBLOCK_ | 2, "socket:"), type & O_CLOEXEC_);
        return true;
    }
    case NR_socket:
        if (a[0] != 1) return false;
        ret = server(H_SOCKET, {a[1] & 15});
        if (ret >= 0) ret = fd_put(remote_file((int)ret, (int)a[1] & O_NONBLOCK_ | 2, "socket:"), a[1] & O_CLOEXEC_);
        return true;
    case NR_bind:
        return on_socket([&](File &f) -> i64 {
            int err;
            u64 ino = address_file((void *)a[1], a[2], err, true);
            return err ? err == E_EXIST ? -E_ADDRINUSE : -err : server(H_BIND, {f.id, ino, a[1], a[2]});
        });
    case NR_listen: return on_socket([&](File &f) { return server(H_LISTEN, {f.id}); });
    case NR_connect:
        return on_socket([&](File &f) -> i64 {
            int err;
            u64 ino = address_file((void *)a[1], a[2], err);
            return err ? -err : server(H_CONNECT, {f.id, ino});
        });
    case NR_accept:
    case NR_accept4:
        return on_socket([&](File &f) -> i64 {
            i64 id = server(H_ACCEPT, {f.id, (u64)f.flags & O_NONBLOCK_});
            if (id < 0) return id;
            int flags = nr == NR_accept4 ? (int)a[3] : 0;
            FileP n = remote_file((int)id, flags & O_NONBLOCK_ | 2, "socket:");
            if (a[1] && a[2]) socket_name(*n, 1, (void *)a[1], (u32 *)a[2]);
            return fd_put(n, flags & O_CLOEXEC_);
        });
    case NR_sendto:
        return on_socket([&](File &f) -> i64 {
            int err = 0;
            u64 to = a[4] && a[5] ? address_file((void *)a[4], a[5], err) : 0;
            return err ? -err : remote_write(f, (void *)a[1], a[2], (int)a[3], nullptr, to);
        });
    case NR_recvfrom:
        return on_socket([&](File &f) {
            std::string from;
            i64 n = io_read(f, (void *)a[1], a[2], (int)a[3], nullptr, nullptr, &from);
            if (n >= 0 && a[4] && a[5]) {
                u32 *room = (u32 *)a[5];
                memcpy((void *)a[4], from.data(), std::min<u64>(*room, from.size()));
                *room = (u32)from.size();
            }
            return n;
        });
    case NR_sendmsg: return on_socket([&](File &f) { return send_msg(f, (MsgHdr *)a[1], (int)a[2]); });
    case NR_recvmsg: return on_socket([&](File &f) { return recv_msg(f, (MsgHdr *)a[1], (int)a[2]); });
    case NR_shutdown: return on_socket([&](File &f) -> i64 { return server(H_SHUTDOWN, {f.id, a[1]}); });
    case NR_ioctl: {
        FileP f = fd_get((int)a[0]);
        if (!f || f->kind != File::Socket || a[1] != IOCTL_BYTES_WAITING) return false;
        ret = server(H_PENDING, {f->id});
        if (ret >= 0) *(int *)a[2] = (int)ret, ret = 0;
        return true;
    }
    case NR_setsockopt: return on_socket([](File &) -> i64 { return 0; });
    // getsockopt: type, listening?, the other end's process, buffer sizes
    case NR_getsockopt:
        return on_socket([&](File &f) -> i64 {
            int *v = (int *)a[3];
            if (a[1] == LX_SOCKET && a[2] == LX_SO_PEERCRED) {
                i64 pid = server(H_NAME, {f.id, 2});
                if (pid < 0) return pid;
                v[0] = (int)pid;
                v[1] = 501;
                v[2] = 20;
                return 0;
            }
            i64 t = a[2] == LX_SO_TYPE || a[2] == LX_SO_ACCEPTCONN ? server(H_NAME, {f.id, 3}) : 0;
            *v = a[2] == LX_SO_TYPE                             ? (int)t & 255
                 : a[2] == LX_SO_ACCEPTCONN                     ? t >> 8
                 : a[2] == LX_SO_SNDBUF || a[2] == LX_SO_RCVBUF ? (int)SOCKET_SIZE
                                                                : 0;
            return 0;
        });
    case NR_getsockname:
    case NR_getpeername:
        return on_socket([&](File &f) { return socket_name(f, nr == NR_getpeername, (void *)a[1], (u32 *)a[2]); });
    }
    return false;
}
