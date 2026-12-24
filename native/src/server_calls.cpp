// What cider.exe asks of the server (share.h: Host).
#include "server_state.h"
#include <psapi.h>

// ---- requests ----
// What a process that is shut in has no business to ask.
static bool forbidden(Proc &p, u32 number, const u64 *a) {
    auto itself = [&](u64 pid) { return !pid || (int)pid == p.pid; };
    switch (number) {
    case H_SPAWN:
    case H_EXEC:
    case H_FORK: return true;
    case H_KILL: return (int)a[0] != p.pid && a[1]; // 0: only asks whether it is there
    case H_SETPGID: return !itself(a[0]);
    case H_PROC: return !a[0]; // the list of all; of a single one it gets the program's name (below)
    case H_BIND:
    case H_LISTEN: return true;
    case H_CONNECT:
    case H_WRITE: {
        u64 ino = number == H_CONNECT ? a[1] : a[4];
        if (!ino) return false;
        IoLock g;
        FileP to = named(ino);
        if (!to || p.box != BOX_PAGE && to->address.find("/var/run/mDNSResponder") != to->address.npos) return false;
        box_refused(p, "connect", to->address.size() > 2 ? to->address.substr(2) : "?");
        return true;
    }
    }
    return false;
}

// Text that cider.exe itself has, not the Mac program
static std::string client_text(Proc &p, u64 at, u64 n) {
    std::string t(std::min<u64>(n, 1 << 20), 0);
    if (!proc_copy(p, at, t.data(), t.size(), false, false)) t.clear();
    return t;
}

// How a program that another one started shall begin: the answer is the number of its files
static i64 give_start(Proc &p, Slot &s, u64 to, u64 room) {
    proc_copy(p, to, p.blob.data(), std::min<u64>(room, p.blob.size()), true, false);
    std::vector<Wire> w;
    for (auto &f : p.files) {
        w.push_back(file_out(p, f.second, f.first.fd));
        w.back().flags = f.first.flags;
    }
    if (!w.empty()) proc_copy(p, s.fds, w.data(), std::min<u64>(s.fd_room, w.size()) * sizeof(Wire), true, false);
    p.files.clear();
    return w.size();
}

static i64 loaded(Proc &p, const u64 *a) {
    if (p.box && p.is_loaded) return -E_PERM;
    std::string was = p.path;
    p.args = client_text(p, a[3], a[4]); // the program's path, then its arguments
    p.path = p.args.c_str();
    p.args.erase(0, p.path.size() + 1);
    if (p.box) p.path = was;
    proc_copy(p, a[0], p.uuid, 16, false, false);
    memcpy(p.dyld_info, a + 1, 16);
    if (a[1]) mach_loaded(p, a[1], a[2]);
    p.is_loaded = true;
    SetEvent(p.loaded);
    tell("loaded", p.pid, p.path);
    if (system_root && p.path == "/usr/libexec/shellspawn") {
        shellspawn = p.self;
        SetEvent(system_up);
    }
    return 0;
}

static i64 socket_pair(Proc &p, int type, bool one_way, u64 *out) {
    FileP x = io_socket(type), y = io_socket(type);
    x->owner = y->owner = p.pid;
    io_connect(x, y, type == 1);
    if (!one_way) io_connect(y, x, type == 1);
    out[0] = remote_add(p, x);
    out[1] = remote_add(p, y);
    return (i64)out[1] < 0 ? -E_MFILE : 0;
}

// (buffer, size, flags, where the sender's address goes)
static i64 read_socket(Proc &p, Slot &s, FileP f, const u64 *a, u64 *out) {
    std::string b(std::min<u64>(a[1], 1 << 20), 0);
    std::vector<FileP> fds;
    bool cut = false;
    std::string from;
    i64 n = a[2] & DONTWAIT_ && f->look ? f->look(b.data(), b.size()) : 0;
    if (!n) n = io_read(*f, b.data(), b.size(), (int)a[2], &fds, &cut, &from);
    if (n < 0) return n;
    if (n && !proc_copy(p, a[0], b.data(), n, true, false)) return -E_FAULT;
    out[0] = files_out(p, s, fds);
    out[1] = cut || out[0] < fds.size();
    out[2] = 0;
    if (a[3] && !from.empty()) {
        out[2] = std::min<u64>(from.size(), 110);
        proc_copy(p, a[3], from.data(), out[2], true, false);
    }
    return n;
}

// (id, buffer, size, flags, to)
static i64 write_socket(Proc &p, Slot &s, const u64 *a) {
    std::string b(std::min<u64>(a[2], 16 << 20), 0);
    if (b.size() && !proc_copy(p, a[1], b.data(), b.size(), false, false)) return -E_FAULT;
    auto fds = files_in(p, s);
    FileP f = remote(p, a[0]);
    if (!f) return -E_BADF;
    FileP to = a[4] ? nullptr : f->peer.lock();
    if (a[4]) {
        IoLock g;
        to = named(a[4]);
        if (!to) return -E_CONNREFUSED;
    }
    if (!to) return io_write(*f, b.data(), b.size(), (int)a[3] | NOSIGNAL_, &fds);
    IoLock g;
    if (!to->in) return -E_CONNREFUSED;
    to->in->packets.push_back({b, fds, f->address});
    to->in->bytes += b.size();
    io_ready(*to);
    return b.size();
}

static i64 accept_socket(Proc &p, FileP f, bool wait) {
    FileP got;
    i64 r = io_wait(
        self(), {f.get()}, wait ? -1 : 0,
        [&](bool &) -> i64 {
            if (!f->listening) return -E_INVAL;
            if (f->backlog.empty()) return 0;
            got = f->backlog.front();
            f->backlog.pop_front();
            io_publish(*f, false);
            return 1;
        },
        -E_AGAIN);
    if (r < 0) return r;
    int i = remote_add(p, got);
    return i < 0 ? -E_MFILE : i;
}

// (which: 0 own, 1 the other end's, 2 the other end's process, 3 type, buffer) = size
static i64 socket_about(Proc &p, FileP f, u64 what, u64 to) {
    IoLock g;
    File *o = f->in && f->in->writer ? f->in->writer : f->out ? f->out->reader : nullptr;
    if (what == 3) return f->type | (f->listening ? 256 : 0);
    if (what && !o) return -E_NOTCONN;
    if (what == 2) return o->owner;
    std::string &n = what ? o->address : f->address;
    if (!n.empty()) proc_copy(p, to, n.data(), std::min<u64>(n.size(), 110), true, false);
    return std::min<u64>(n.size(), 110);
}

// The numbers of all processes, as many as fit
static i64 process_list(Proc &p, u64 to, u64 room) {
    std::vector<int> all;
    IoLock g;
    for (auto &x : procs)
        all.push_back(x.first);
    for (auto &z : zombies)
        all.push_back(z.pid);
    size_t n = std::min<size_t>(all.size(), room / 4);
    proc_copy(p, to, all.data(), n * 4, true, false);
    return n;
}

// What is known of a process: a ProcInfo, then its arguments
static i64 process_info(Proc &p, int pid, u64 to, u64 room) {
    ProcInfo i = {};
    ProcP q;
    IoLock g;
    if (auto x = procs.find(pid); x != procs.end()) q = x->second;
    if (!q) {
        for (auto &z : zombies) {
            if (z.pid == pid) {
                i.pid = z.pid;
                i.parent = z.parent;
                i.group = z.group;
                i.ended = 1;
                proc_copy(p, to, &i, sizeof i, true, false);
                return sizeof i;
            }
        }
        return -E_SRCH;
    }
    i.pid = q->pid;
    i.parent = q->parent;
    i.group = q->group;
    i.session = q->session;
    i.threads = (int)q->threads.size();
    strcpy_s(i.path, q->path.substr(0, 1023).c_str());
    FILETIME c, e, k = {}, u = {};
    GetProcessTimes(q->process, &c, &e, &k, &u);
    i.user = *(u64 *)&u * 100;
    i.sys = *(u64 *)&k * 100;
    i.start = (*(u64 *)&c - UNIX_EPOCH) * 100;
    PROCESS_MEMORY_COUNTERS m = {sizeof m};
    if (K32GetProcessMemoryInfo(q->process, &m, sizeof m)) {
        i.size = m.PagefileUsage + (4ull << 30);
        i.resident = m.WorkingSetSize;
    }
    std::string b((char *)&i, sizeof i);
    if (!p.box || q.get() == &p) b += q->args;
    b.resize(std::min<size_t>(b.size(), room));
    proc_copy(p, to, b.data(), b.size(), true, false);
    return b.size();
}

// number and a: copies, the slot may change under us
i64 host_call(Proc &p, Slot &s, u32 number, const u64 *a, u64 *out) {
    if (p.sealed && forbidden(p, number, a)) {
        box_refused(p, "call", std::to_string(number));
        return -E_PERM;
    }
    auto on = [&](auto fn) -> i64 {
        FileP f = remote(p, a[0]);
        return f ? fn(f) : -E_BADF;
    };
    switch (number) {
    case H_START: return give_start(p, s, a[0], a[1]);
    case H_LOADED: return loaded(p, a);
    case H_THREAD_PORT: return mach_thread_port();
    case H_PIPE: return socket_pair(p, 1, true, out);
    case H_SOCKETPAIR: return socket_pair(p, (int)a[0], false, out);
    case H_SOCKET: {
        FileP f = io_socket((int)a[0]);
        f->owner = p.pid;
        int i = remote_add(p, f);
        return i < 0 ? -E_MFILE : i;
    }
    case H_READ: return on([&](FileP f) { return read_socket(p, s, f, a + 1, out); });
    case H_WRITE: return write_socket(p, s, a);
    case H_CLOSE: {
        FileP f; // goes after the lock
        IoLock g;
        if (a[0] >= p.table.size() || !p.table[a[0]]) return -E_BADF;
        std::erase(p.table[a[0]]->holders, std::make_pair(&p, (int)a[0]));
        f.swap(p.table[a[0]]);
        p.s->ready[a[0]] = 0;
        return 0;
    }
    case H_SHUTDOWN:
        return on([&](FileP f) {
            io_shutdown(*f, (int)a[1]);
            return 0;
        });
    case H_PENDING:
        return on([&](FileP f) -> i64 {
            IoLock g;
            return !f->in || f->in->packets.empty() ? 0
                   : f->in->stream                  ? f->in->bytes
                                                    : f->in->packets.front().data.size();
        });
    case H_BIND:
        return on([&](FileP f) -> i64 {
            std::string t = client_text(p, a[2], a[3]);
            IoLock g;
            names[a[1]] = f;
            f->address = t;
            if (f->type == 2 && !f->in) {
                f->in = std::make_shared<File::Queue>();
                f->in->reader = f->in->writer = f.get();
            }
            return 0;
        });
    case H_LISTEN:
        return on([&](FileP f) -> i64 {
            IoLock g;
            if (f->type == 2) return -E_OPNOTSUPP;
            f->listening = true;
            f->owner = p.pid;
            return 0;
        });
    case H_FILE: return p.box ? box_file(p, a, out) : ERROR_INVALID_FUNCTION;
    case H_COPY: return p.box ? box_copy(p, a) : 0;
    case H_NET: return p.box != BOX_PAGE ? box_net(p, a) : -E_PERM; // the graphics process fetches films itself
    case H_FILM: return p.box == BOX_GPU ? box_film(p, a, job) : -E_PERM;
    case H_TOKEN: return box_token(p, a, out);
    case H_CONNECT:
        if (p.late) wait_for_system(p);
        return on([&](FileP f) { return connect_to(f, a[1]); });
    case H_ACCEPT: return on([&](FileP f) { return accept_socket(p, f, !a[1]); });
    case H_NAME: return on([&](FileP f) { return socket_about(p, f, a[1], a[2]); });
    case H_SPAWN:
        if (p.late) wait_for_system(p);
        return start(p, s, a, false);
    case H_EXEC:
        if (p.late) wait_for_system(p);
        return start(p, s, a, true);
    case H_FORK:
        if (p.late) wait_for_system(p);
        return fork_(p, (u32)a[0]);
    case H_WAIT: return wait_child(p, (i64)a[0], a[1], out);
    case H_KILL: return kill_(p, (i64)a[0], (int)a[1]);
    case H_PROC: return a[0] ? process_info(p, (int)a[0], a[1], a[2]) : process_list(p, a[1], a[2]);
    case H_GETPID: {
        IoLock g;
        auto i = procs.find(a[1] ? (int)a[1] : p.pid);
        if (i == procs.end()) return -E_SRCH;
        Proc &q = *i->second;
        return a[0] == 0 ? q.parent : a[0] == 1 ? q.group : q.session;
    }
    case H_SETPGID: {
        IoLock g;
        auto i = procs.find(a[0] ? (int)a[0] : p.pid);
        if (i == procs.end()) return -E_SRCH;
        i->second->group = a[1] ? (int)a[1] : i->second->pid;
        return 0;
    }
    case H_SETSID: {
        IoLock g;
        if (p.group == p.pid) return -E_PERM;
        return p.session = p.group = p.pid;
    }
    }
    return -E_NOSYS;
}
