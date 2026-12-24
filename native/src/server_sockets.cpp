// Pipes and Unix sockets, which live here, and files that travel over them from process to process.
#include "server_state.h"

u32 ready_now(File &f) {
    bool again;
    return io_mask(f, again);
}

// Tells the processes that hold this socket
void publish(File &f, bool changed) {
    u32 m = 0;
    if (!f.holders.empty()) m = ready_now(f);
    for (auto &h : f.holders) {
        Shared &s = *h.first->s;
        s.ready[h.second] = m;
        if (changed) {
            s.changed[h.second / 64].fetch_or(1ull << h.second % 64);
            SetEvent(h.first->call_event);
        }
    }
}

int remote_add(Proc &p, FileP f) {
    IoLock g;
    int i = 0;
    while (i < (int)p.table.size() && p.table[i])
        i++;
    if (i >= MAX_REMOTE) return -1;
    if (i == (int)p.table.size())
        p.table.push_back(f);
    else
        p.table[i] = f;
    f->holders.push_back({&p, i});
    p.s->ready[i] = ready_now(*f);
    return i;
}

FileP remote(Proc &p, u64 id) {
    IoLock g;
    return id < p.table.size() ? p.table[id] : nullptr;
}

FileP file_in(Proc &p, const Wire &w) {
    if (w.kind == File::Socket) return remote(p, w.id);
    if (p.box && w.kind != File::Disk && w.kind != File::Dir && w.kind != File::Null && w.kind != File::Zero &&
        w.kind != File::Random && w.kind != File::Mem && !(p.box != BOX_PAGE && w.kind == File::Inet)) {
        if (w.kind != File::Stream) box_refused(p, "send", "a file of kind " + std::to_string(w.kind));
        return nullptr;
    }
    auto f = std::make_shared<File>();
    f->kind = (File::Kind)w.kind;
    f->flags = w.flags;
    f->path = std::string(w.path, strnlen(w.path, sizeof w.path));
    f->id = w.id;
    f->size = w.size;
    f->count = w.count;
    if (w.handle) (f->kind == File::Mem ? f->section : f->h) = take_handle(p, w.handle);
    // Where it says it is counts for nothing
    if (p.box && (w.kind == File::Disk || w.kind == File::Dir)) {
        if (!f->h || f->h == INVALID_HANDLE_VALUE || GetFileType(f->h) != FILE_TYPE_DISK) return nullptr;
        f->path = box_path(p, f->h);
    }
    // It may well pass on what it got (a picture from the network's process, which has let go of it since); then this
    // gets a number of its own
    if (p.box && w.kind == File::Mem && f->id && (f->id >> 32) != (u64)p.pid && !memory_known(f->id, f->section)) {
        static std::atomic<u32> fresh{0};
        f->id = 0x7ffffffeull << 32 | ++fresh;
    }
    return f;
}

Wire file_out(Proc &p, FileP f, int fd) {
    Wire w = {fd, (u32)f->kind, f->flags, 0, 0, f->size, f->id, f->count};
    strncpy_s(w.path, f->path.c_str(), _TRUNCATE);
    if (f->kind == File::Socket) {
        w.id = remote_add(p, f);
        return w;
    }
    HANDLE h = f->kind == File::Mem ? f->section : f->h, o = 0;
    if (h && h != INVALID_HANDLE_VALUE)
        DuplicateHandle(GetCurrentProcess(), h, p.process, &o, 0, FALSE, DUPLICATE_SAME_ACCESS);
    w.handle = (u64)o;
    return w;
}

std::vector<FileP> files_in(Proc &p, Slot &s, std::vector<Wire> *wires) {
    std::vector<Wire> w(std::min(s.fd_count, 65536u));
    std::vector<FileP> r;
    if (w.empty()) return r;
    if (proc_copy(p, s.fds, w.data(), w.size() * sizeof(Wire), false, false)) {
        for (auto &x : w) {
            if (FileP f = file_in(p, x)) {
                r.push_back(f);
                if (wires) wires->push_back(x);
            }
        }
    }
    return r;
}

int files_out(Proc &p, Slot &s, const std::vector<FileP> &f) {
    std::vector<Wire> w;
    u32 room = std::atomic_ref(s.fd_room).load();
    for (auto &x : f)
        if (w.size() < room) w.push_back(file_out(p, x));
    if (!w.empty()) proc_copy(p, s.fds, w.data(), w.size() * sizeof(Wire), true, false);
    return s.fd_back = (u32)w.size();
}

// Unix sockets with a name: the file system part is the client's; here the number of the file is the name
std::map<u64, std::weak_ptr<File>> names;

FileP named(u64 ino) {
    auto i = names.find(ino);
    return i == names.end() ? nullptr : i->second.lock();
}

i64 connect_to(FileP f, u64 ino) {
    FileP to;
    {
        IoLock g;
        to = named(ino);
        if (!to || to->type != f->type) return -E_CONNREFUSED;
        if (f->type == 2) {
            f->peer = to;
            return 0;
        }
        if (!to->listening) return -E_CONNREFUSED;
        if (f->in) return -E_ISCONN;
    }
    FileP other = io_socket(f->type);
    io_connect(f, other, f->type == 1);
    io_connect(other, f, f->type == 1);
    IoLock g;
    if (!to->listening) return -E_CONNREFUSED;
    other->owner = to->owner;
    other->address = to->address;
    to->backlog.push_back(other);
    io_ready(*to);
    io_ready(*f);
    return 0;
}
