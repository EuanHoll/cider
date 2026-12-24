// Things a program can wait for: eventfd, timerfd, signalfd, pipes, sockets, epoll and poll. One lock guards their
// state, which is only held for short moments. Whoever changes a file's state calls io_ready(), which wakes the
// threads and epolls that watch it. This file is in both programs: the pipes and Unix sockets themselves live in the
// server, so that processes can share them (File::in, out); a process has a number for each, and sees what it is
// ready for.
#include "host.h"
#include <set>

constexpr size_t PIPE_SIZE = 65536, SOCKET_SIZE = 262144;

static Lock io;

IoLock::IoLock() { AcquireSRWLockExclusive(&io); }

IoLock::~IoLock() { ReleaseSRWLockExclusive(&io); }

void (*io_publish)(File &f, bool changed) = [](File &, bool) {};

void io_ready(File &f) {
    f.edge++;
    io_publish(f, true);
    for (HANDLE h : f.sleepers)
        SetEvent(h);
    for (File *e : f.epolls)
        io_ready(*e);
}

// ---- timers: one thread sleeps until the earliest one ----
static HANDLE timer;
static std::set<std::pair<u64, File *>> timers;

static void timer_arm() {
    if (timers.empty()) {
        CancelWaitableTimer(timer);
        return;
    }
    LARGE_INTEGER due;
    due.QuadPart = -std::max<i64>(1, ((i64)(timers.begin()->first - clock_ns(1)) + 99) / 100);
    SetWaitableTimer(timer, &due, 0, 0, 0, FALSE);
}

static void timer_set(File &f, u64 deadline) {
    if (f.deadline) timers.erase({f.deadline, &f});
    f.deadline = deadline;
    if (deadline) timers.insert({deadline, &f});
}

static DWORD WINAPI timer_main(void *) {
    for (;;) {
        WaitForSingleObject(timer, INFINITE);
        IoLock g;
        while (!timers.empty() && timers.begin()->first <= clock_ns(1)) {
            File &f = *timers.begin()->second;
            u64 times = f.interval ? (clock_ns(1) - f.deadline) / f.interval + 1 : 1;
            f.count += times;
            timer_set(f, f.interval ? f.deadline + times * f.interval : 0);
            io_ready(f);
        }
        timer_arm();
    }
}

// ---- signals arriving for a signalfd ----
static std::set<File *> signal_files;

void io_signal(int sig) {
    IoLock g;
    for (File *f : signal_files)
        if (f->mask >> (sig - 1) & 1) io_ready(*f);
}

void io_init() {
    timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    CloseHandle(CreateThread(0, 1 << 18, timer_main, 0, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
}

void io_fork() {
    io_init();
    timer_arm();
}

// The last descriptor of a file is gone.
void io_forget(File &f) {
    if (f.kind != File::Event && f.kind != File::Timer && f.kind != File::Signal && f.kind != File::Socket &&
        f.kind != File::Inet && f.kind != File::Epoll && f.epolls.empty())
        return;
    IoLock g;
    if (f.deadline) timer_set(f, 0);
    signal_files.erase(&f);
    for (File *e : f.epolls)
        std::erase_if(e->watched, [&](auto &w) { return w.first.second == &f; });
    for (auto &w : f.watched)
        std::erase(w.first.second->epolls, &f);
    if (f.in) {
        f.in->reader = nullptr;
        if (f.in->writer) io_ready(*f.in->writer);
    }
    if (f.out) {
        f.out->writer = nullptr;
        if (f.out->reader) io_ready(*f.out->reader);
    }
}

// ---- what a file is ready for (locked) ----
static u32 watch_mask(File *f, File::Watching &w, bool &ask_again);

u32 io_mask(File &f, bool &ask_again) {
    u32 m = 0;
    switch (f.kind) {
    case File::Event: return (f.count ? IN_ : 0) | OUT_;
    case File::Timer: return f.count ? IN_ : 0;
    case File::Signal: return signals_waiting(self()) & f.mask ? IN_ : 0;
    case File::Socket: // also pipes, which have only one of the two queues
        if (f.remote) return f.remote->load();
        if (f.listening) return f.backlog.empty() ? 0 : IN_;
        if (f.type == 2 && !f.out) m |= OUT_; // sends to a name
        if (f.in) {
            if (!f.in->packets.empty()) m |= IN_;
            if (!f.in->writer) m |= HUP_ | (f.out ? IN_ | RDHUP_ : 0);
        }
        if (f.out) {
            if (!f.out->reader)
                m |= ERR_ | OUT_;
            else if (f.out->bytes < (f.in ? SOCKET_SIZE : PIPE_SIZE))
                m |= OUT_;
        }
        return m;
    case File::Epoll:
        for (auto &w : f.watched)
            if (watch_mask(w.first.second, w.second, ask_again)) return IN_;
        return 0;
    case File::Stream: { // a Windows pipe or console given to us: nothing tells us when input comes
        if (f.flags & 3) return OUT_;
        DWORD n = 0;
        ask_again = true;
        if (GetFileType(f.h) == FILE_TYPE_PIPE) return !PeekNamedPipe(f.h, 0, 0, 0, &n, 0) ? HUP_ : n ? IN_ : 0;
        if (GetFileType(f.h) == FILE_TYPE_CHAR) return WaitForSingleObject(f.h, 0) == WAIT_OBJECT_0 ? IN_ : 0;
        return IN_;
    }
    case File::Watch: return 0;
    case File::Inet: return f.ready;
    default: return IN_ | OUT_;
    }
}

static u32 watch_mask(File *f, File::Watching &w, bool &ask_again) {
    if (!w.on) return 0;
    bool asked = false;
    u32 m = io_mask(*f, asked) & (w.events | ERR_ | HUP_);
    ask_again |= asked;
    return (w.events & ET_) && !asked && w.seen == f->edge ? 0 : m;
}

// Runs `check` (locked) until it returns something, waking up when one of `files` changes.
i64 io_wait(Thread *t, const std::vector<File *> &files, i64 timeout_ns,
            const std::function<i64(bool &ask_again)> &check, i64 at_timeout) {
    i64 end = timeout_ns < 0 ? -1 : (i64)clock_ns(1) + timeout_ns;
    bool waiting = false;
    i64 r;
    auto leave = [&](i64 v) {
        if (waiting) {
            for (File *f : files)
                f->sleepers.erase(std::find(f->sleepers.begin(), f->sleepers.end(), t->wake));
        }
        return v;
    };
    for (;;) {
        bool ask_again = false;
        {
            IoLock g;
            if ((r = check(ask_again))) return leave(r);
            i64 left = end < 0 ? -1 : end - (i64)clock_ns(1);
            if (end >= 0 && left <= 0) return leave(at_timeout);
            if (interrupted(t)) return leave(-E_INTR);
            if (!waiting) {
                for (File *f : files)
                    f->sleepers.push_back(t->wake);
                waiting = true;
            }
        }
        i64 left = end < 0 ? -1 : std::max<i64>(0, end - (i64)clock_ns(1));
        wait_wake(t, ask_again ? left < 0 ? 5000000 : std::min<i64>(left, 5000000) : left);
    }
}

// fn: 0 = not yet
static i64 wait_ready(File &f, u32 want, bool dont_wait, const std::function<i64()> &fn) {
    return io_wait(self(), {&f}, dont_wait || (f.flags & O_NONBLOCK_) ? 0 : -1, [&](bool &) { return fn(); }, -E_AGAIN);
}

// ---- poll ----
struct PollFd {
    int fd;
    short events, revents;
};

static i64 poll_(Thread *t, PollFd *p, u64 n, i64 timeout_ns) {
    std::vector<FileP> keep;
    std::vector<File *> files;
    int bad = 0;
    for (u64 i = 0; i < n; i++) {
        keep.push_back(p[i].fd < 0 ? nullptr : fd_get(p[i].fd));
        if (keep[i])
            files.push_back(keep[i].get());
        else if (p[i].fd >= 0)
            bad++;
    }
    return io_wait(
        t, files, timeout_ns,
        [&](bool &again) -> i64 {
            int ready = bad;
            for (u64 i = 0; i < n; i++) {
                if (!keep[i]) {
                    p[i].revents = p[i].fd < 0 ? 0 : 0x20;
                    continue;
                }
                p[i].revents = (short)(io_mask(*keep[i], again) & ((u16)p[i].events | ERR_ | HUP_));
                if (p[i].revents) ready++;
            }
            return ready;
        },
        0);
}

static i64 select_(Thread *t, int n, u64 *sets[3], i64 timeout_ns) {
    std::vector<PollFd> p;
    constexpr short want[3] = {IN_, OUT_, 2};
    for (int fd = 0; fd < n; fd++) {
        short e = 0;
        for (int s = 0; s < 3; s++)
            if (sets[s] && sets[s][fd / 64] >> fd % 64 & 1) e |= want[s];
        if (e) p.push_back({fd, e, 0});
    }
    i64 r = poll_(t, p.data(), p.size(), timeout_ns);
    if (r < 0) return r;
    for (auto &x : p)
        if (x.revents & 0x20) return -E_BADF;
    for (int s = 0; s < 3; s++)
        if (sets[s]) memset(sets[s], 0, (n + 63) / 64 * 8);
    r = 0;
    for (auto &x : p) {
        for (int s = 0; s < 3; s++) {
            if ((x.events & want[s]) && (x.revents & (want[s] | (s == 0 ? HUP_ | ERR_ : s == 1 ? ERR_ : 0))))
                sets[s][x.fd / 64] |= 1ull << x.fd % 64, r++;
        }
    }
    return r;
}

// ---- epoll ----
#pragma pack(push, 1)

struct EpollEvent {
    u32 events;
    u64 data;
};

#pragma pack(pop)

static i64 epoll_ctl_(File &e, int op, int fd, EpollEvent *ev) {
    FileP f = fd_get(fd);
    if (!f || e.kind != File::Epoll) return f ? -E_INVAL : -E_BADF;
    if (f->kind == File::Disk || f->kind == File::Dir) return -E_PERM; // as on Linux; libkqueue counts on it
    IoLock g;
    auto key = std::make_pair(fd, f.get());
    auto i = e.watched.find(key);
    bool have = i != e.watched.end();
    if (op == 2) {
        if (!have) return -E_NOENT;
        e.watched.erase(i);
        std::erase(f->epolls, &e);
        for (auto &w : e.watched) {
            if (w.first.second == f.get()) {
                f->epolls.push_back(&e);
                break;
            }
        }
        return 0;
    }
    if (op == 1 && have) return -E_EXIST;
    if (op == 3 && !have) return -E_NOENT;
    e.watched[key] = {ev->events, ev->data, f->edge - 1, true};
    if (!have && std::find(f->epolls.begin(), f->epolls.end(), &e) == f->epolls.end()) f->epolls.push_back(&e);
    io_ready(e);
    return 0;
}

static i64 epoll_wait_(Thread *t, File &e, EpollEvent *out, int max, i64 timeout_ns) {
    if (e.kind != File::Epoll || max <= 0) return -E_INVAL;
    return io_wait(
        t, {&e}, timeout_ns,
        [&](bool &again) -> i64 {
            // Start after the last one reported, so that every file gets its turn
            int n = 0;
            size_t left = e.watched.size();
            for (auto i = e.watched.upper_bound(e.last); left-- && n < max; ++i) {
                if (i == e.watched.end()) i = e.watched.begin();
                u32 m = watch_mask(i->first.second, i->second, again);
                if (!m) continue;
                out[n++] = {m, i->second.data};
                i->second.seen = i->first.second->edge;
                e.last = i->first;
                if (i->second.events & ONESHOT_) i->second.on = false;
            }
            return n;
        },
        0);
}

// ---- pipes and sockets ----
static FileP make(File::Kind k, const char *name, int flags) {
    auto f = std::make_shared<File>();
    f->kind = k;
    f->path = name;
    f->flags = flags & O_NONBLOCK_ | 2;
    return f;
}

void io_connect(FileP &reader, FileP &writer, bool stream) {
    IoLock g;
    auto q = std::make_shared<File::Queue>();
    q->stream = stream;
    q->reader = reader.get();
    q->writer = writer.get();
    reader->in = q;
    writer->out = q;
}

FileP io_socket(int type) {
    auto f = make(File::Socket, "socket:", 0);
    f->type = type & 15;
    return f;
}

FileP io_channel() {
    auto a = make(File::Socket, "socket:[channel]", 0);
    a->in = std::make_shared<File::Queue>();
    a->in->reader = a->in->writer = a.get();
    return a;
}

void io_push(File &f, const void *p, size_t n) {
    f.in->packets.push_back({std::string((const char *)p, n), {}});
    f.in->bytes += n;
    io_ready(f);
}

void io_shutdown(File &f, int how) {
    IoLock g;
    if (how != 0 && f.out) {
        f.out->writer = nullptr;
        if (f.out->reader) io_ready(*f.out->reader);
    }
    if (how != 1 && f.in) {
        f.in->reader = nullptr;
        f.in->writer = nullptr;
    }
    io_ready(f);
}

i64 io_read(File &f, void *buf, u64 n, int flags, std::vector<FileP> *fds, bool *cut, std::string *from) {
    if (f.remote) return remote_read(f, buf, n, flags, fds, cut, from);
    if (f.kind == File::Event || f.kind == File::Timer) {
        if (n < 8) return -E_INVAL;
        return wait_ready(f, IN_, false, [&]() -> i64 {
            if (!f.count) return 0;
            u64 v = f.semaphore ? 1 : f.count;
            f.count -= v;
            *(u64 *)buf = v;
            return 8;
        });
    }
    if (f.kind == File::Signal) {
        if (n < 128) return -E_INVAL;
        return wait_ready(f, IN_, false, [&]() -> i64 {
            int s = signal_take(self(), f.mask);
            if (!s) return 0;
            memset(buf, 0, 128);
            *(u32 *)buf = s;
            return 128;
        });
    }
    if (!f.in) return -E_NOTCONN;
    if (!n && f.in->stream) return 0;
    bool eof = false;
    i64 r = wait_ready(f, IN_, flags & DONTWAIT_, [&]() -> i64 {
        auto &q = *f.in;
        if (q.packets.empty()) {
            eof = !q.writer;
            return eof;
        }
        u64 got = 0;
        while (!q.packets.empty() && got < n) {
            auto &p = q.packets.front();
            if (from) *from = p.from;
            u64 k = std::min<u64>(n - got, p.data.size());
            memcpy((u8 *)buf + got, p.data.data(), k);
            if (fds && !p.fds.empty()) {
                if (got) break;
                *fds = flags & PEEK_ ? p.fds : std::move(p.fds);
                if (!(flags & PEEK_)) p.fds.clear();
            }
            got += k;
            if (flags & PEEK_) break;
            if (q.stream && k < p.data.size()) {
                p.data.erase(0, k);
                q.bytes -= k;
                break;
            }
            if (cut && k < p.data.size()) *cut = true;
            q.bytes -= p.data.size();
            q.packets.pop_front();
            if (!q.stream) break;
        }
        if (q.writer && !(flags & 2)) io_ready(*q.writer);
        io_publish(f, false);
        eof = !got;
        return eof ? 1 : got;
    });
    return eof ? 0 : r;
}

i64 io_write(File &f, const void *buf, u64 n, int flags, std::vector<FileP> *fds) {
    if (f.kind == File::Event) {
        if (n < 8) return -E_INVAL;
        IoLock g;
        f.count += *(const u64 *)buf;
        if (f.count) io_ready(f);
        return 8;
    }
    if (f.remote) return remote_write(f, buf, n, flags, fds);
    if (f.on_message) {
        f.on_message(self(), (const u8 *)buf, n);
        return n;
    }
    if (!f.out) return f.kind == File::Socket ? -E_NOTCONN : -E_BADF;
    i64 r;
    u64 done = 0;
    do {
        r = wait_ready(f, OUT_, flags & DONTWAIT_, [&]() -> i64 {
            auto &q = *f.out;
            if (!q.reader) return -E_PIPE;
            size_t room = f.in ? SOCKET_SIZE : PIPE_SIZE;
            if (q.bytes >= room) return 0;
            u64 k = q.stream ? std::min<u64>(n - done, room - q.bytes) : n;
            if (q.stream && k < n - done && n - done <= 4096) return 0; // small writes are not split
            q.packets.push_back(
                {std::string((const char *)buf + done, k), fds ? std::move(*fds) : std::vector<FileP>()});
            if (fds) fds->clear();
            q.bytes += k;
            done += k;
            io_ready(*q.reader);
            io_publish(f, false);
            return 1;
        });
        if (r < 0) break;
    } while (done < n && !(flags & DONTWAIT_) && !(f.flags & O_NONBLOCK_));
    return done || r > 0 ? done : r;
}

FileP io_event() { return make(File::Event, "anon_inode:[eventfd]", 0); }

bool events_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    auto on_fd = [&](auto fn) {
        FileP f = fd_get((int)a[0]);
        ret = f ? fn(*f) : -E_BADF;
        return true;
    };
    auto time = [&](u64 p) -> i64 {
        i64 *ts = (i64 *)p;
        return p ? ts[0] * 1000000000 + ts[1] : -1;
    };
    auto ms = [](u64 v) -> i64 { return (int)v < 0 ? -1 : (i64)(int)v * 1000000; };
    switch (nr) {
    case NR_poll: ret = poll_(t, (PollFd *)a[0], a[1], ms(a[2])); return true;
    case NR_ppoll:
    case NR_pselect6: { // with a signal mask for the time of the wait
        u64 old = t->sigmask, mask = nr == NR_ppoll ? a[3] : a[5] ? *(u64 *)a[5] : 0;
        u64 *sets[3] = {(u64 *)a[1], (u64 *)a[2], (u64 *)a[3]};
        if (mask) t->sigmask = *(u64 *)mask;
        ret = nr == NR_ppoll ? poll_(t, (PollFd *)a[0], a[1], time(a[2])) : select_(t, (int)a[0], sets, time(a[4]));
        if (mask) {
            if (ret == -E_INTR) signal_deliver_pending(t);
            t->sigmask = old;
        }
        return true;
    }
    case NR_select: {
        u64 *sets[3] = {(u64 *)a[1], (u64 *)a[2], (u64 *)a[3]};
        i64 *tv = (i64 *)a[4];
        ret = select_(t, (int)a[0], sets, tv ? tv[0] * 1000000000 + tv[1] * 1000 : -1);
        return true;
    }
    case NR_epoll_create:
    case NR_epoll_create1:
        ret = fd_put(make(File::Epoll, "anon_inode:[eventpoll]", 0), nr == NR_epoll_create1 && (a[0] & O_CLOEXEC_));
        return true;
    case NR_epoll_ctl: return on_fd([&](File &f) { return epoll_ctl_(f, (int)a[1], (int)a[2], (EpollEvent *)a[3]); });
    case NR_epoll_wait:
    case NR_epoll_pwait:
        return on_fd([&](File &f) { return epoll_wait_(t, f, (EpollEvent *)a[1], (int)a[2], ms(a[3])); });
    case NR_epoll_pwait2:
        return on_fd([&](File &f) { return epoll_wait_(t, f, (EpollEvent *)a[1], (int)a[2], time(a[3])); });
    case NR_eventfd:
    case NR_eventfd2: {
        auto f = make(File::Event, "anon_inode:[eventfd]", (int)a[1]);
        f->count = (u32)a[0];
        f->semaphore = nr == NR_eventfd2 && (a[1] & 1);
        ret = fd_put(f, nr == NR_eventfd2 && (a[1] & O_CLOEXEC_));
        return true;
    }
    case NR_timerfd_create: {
        auto f = make(File::Timer, "anon_inode:[timerfd]", (int)a[1]);
        f->clock = (int)a[0];
        ret = fd_put(f, a[1] & O_CLOEXEC_);
        return true;
    }
    case NR_timerfd_settime:
        return on_fd([&](File &f) -> i64 { // timerfd_settime: {interval, value}
            if (f.kind != File::Timer) return -E_INVAL;
            i64 every = time(a[2]), at = time(a[2] + 16), now = clock_ns(1);
            IoLock g;
            if (a[3]) {
                u64 left = f.deadline ? std::max<i64>(1, f.deadline - now) : 0;
                u64 *o = (u64 *)a[3];
                o[0] = f.interval / 1000000000;
                o[1] = f.interval % 1000000000;
                o[2] = left / 1000000000;
                o[3] = left % 1000000000;
            }
            f.count = 0;
            f.interval = every;
            timer_set(f, !at ? 0 : a[1] & 1 ? std::max<i64>(1, at - (i64)(clock_ns(f.clock) - now)) : now + at);
            timer_arm();
            return 0;
        });
    case NR_timerfd_gettime:
        return on_fd([&](File &f) -> i64 {
            IoLock g;
            u64 left = f.deadline ? std::max<i64>(1, f.deadline - clock_ns(1)) : 0;
            u64 *o = (u64 *)a[1];
            o[0] = f.interval / 1000000000;
            o[1] = f.interval % 1000000000;
            o[2] = left / 1000000000;
            o[3] = left % 1000000000;
            return 0;
        });
    case NR_signalfd:
    case NR_signalfd4: {
        int flags = nr == NR_signalfd4 ? (int)a[3] : 0;
        u64 mask = *(u64 *)a[1];
        if ((int)a[0] >= 0) {
            return on_fd([&](File &f) -> i64 {
                IoLock g;
                f.mask = mask;
                io_ready(f);
                return a[0];
            });
        }
        auto f = make(File::Signal, "anon_inode:[signalfd]", flags);
        f->mask = mask;
        {
            IoLock g;
            signal_files.insert(f.get());
        }
        ret = fd_put(f, flags & O_CLOEXEC_);
        return true;
    }
    // File watching: accepted, but never reports (yet)
    case NR_inotify_init:
    case NR_inotify_init1:
        ret = fd_put(make(File::Watch, "anon_inode:inotify", (int)a[0]), nr == NR_inotify_init1 && (a[0] & O_CLOEXEC_));
        return true;
    case NR_inotify_add_watch: {
        static std::atomic<int> n;
        ret = ++n;
        return true;
    }
    case NR_inotify_rm_watch: ret = 0; return true;
    }
    return false;
}
