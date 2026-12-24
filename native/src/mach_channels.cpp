// kqueue channels: how kevent() watches a port or a process. libkqueue holds a socket. We say "something happened" on
// it; it asks for the event, and we answer with the message. (It also offers to have events sent without asking, "arm";
// we do not use that, which the protocol allows.)
#include "mach_state.h"

// ---- kqueue channels: how kevent() watches a port or a process ----
// libkqueue holds a socket. We say "something happened" on it; it asks for the event, and we answer with the message.
// (It also offers to have events sent without asking, "arm"; we do not use that, which the protocol allows.)
enum { Notification = 1, Modify, Read, ProcModify, ProcRead, Arm, Event, Detach, ReadStack };

struct PortChannel {
    struct Request {
        u32 number;
        int pid, tid, pad;
        u64 buffer, size, flags;
    };

    struct What {
        u64 ident;
        int16_t filter;
        u16 flags;
        int qos;
        u64 udata;
        u32 fflags, xflags;
        i64 data;
        u64 ext[4];
    };

    struct Reply {
        u32 number;
        int code;
        What w;
    };

    struct Sent {
        u32 number;
        int code;
        u32 kind, sequence, more, pad;
        What w;
    };

    File *file = nullptr;
    dtape_kqchan_mach_port *d = nullptr;
    bool may_notify = true;
    std::atomic<bool> own_buffer{true};

    static void notify(void *p) { // called by XNU code, from any thread
        auto *c = (PortChannel *)p;
        IoLock g;
        if (!c->file || !c->may_notify) return;
        c->may_notify = false;
        u32 msg[3] = {Notification, 0, 0};
        io_push(*c->file, msg, sizeof msg);
    }

    ~PortChannel() {
        if (d) mach_run([&] { dtape_kqchan_mach_port_destroy(d); });
    }

    // From now on it may notify again. A port set has a thread that says "something happened" once and waits until
    // that is read: if there is nothing to tell any more it must go on, or no later message is told.
    void settle() {
        {
            IoLock g;
            may_notify = true;
        }
        if (dtape_kqchan_mach_port_has_events(d))
            notify(this);
        else
            dtape_kqchan_mach_port_told(d);
    }

    void send(const void *p, size_t n) {
        IoLock g;
        if (file) io_push(*file, p, n);
    }

    // A message that is to be received into the area the caller of kevent() brings along (0x2: MACH_RCV_MSG) needs a
    // question that names it.
    void options(u64 size, u64 flags) { own_buffer = !(flags & 2) || size; }

    void handle(const u8 *msg) {
        auto &q = *(const Request *)msg;
        Reply r = {q.number, 0};
        bool again = false;
        if (q.number == Modify) {
            options(q.size, q.flags);
            dtape_kqchan_mach_port_modify(d, q.buffer, q.size, q.flags);
            send(&r, 8);
            if (dtape_kqchan_mach_port_has_events(d)) notify(this);
        } else if (q.number == Read || q.number == ReadStack) {
            bool got = dtape_kqchan_mach_port_fill(d, cur->d, &r, q.buffer, q.size, q.number == ReadStack);
            // 0x200: EV_VANISHED, the last event
            r.number = q.number;
            r.code = got ? 0 : 0xdead;
            again = !got || !(r.w.flags & 0x200);
            send(&r, sizeof r);
            if (again) settle();
        } else if (q.number == Detach) {
            {
                IoLock g;
                may_notify = false;
            }
            send(&r, 8);
        }
    }

    // Takes back "something happened", if that is all there is to read.
    bool take_back() {
        IoLock g;
        if (!file || file->in->packets.size() != 1 ||
            *(const u32 *)file->in->packets.front().data.data() != Notification)
            return false;
        file->in->bytes = 0;
        file->in->packets.pop_front();
        io_publish(*file, false);
        return true;
    }

    // libkqueue looks what we said. "Something happened" would make it ask what (three more trips), so it is told at
    // once.
    i64 look(void *to, u64 room) {
        if (room < sizeof(Sent) || !own_buffer || !take_back()) return 0;
        Reply r = {};
        bool got = dtape_kqchan_mach_port_fill(d, cur->d, &r, 0, 0, false), again = !got || !(r.w.flags & 0x200);
        if (again) settle();
        if (!got) return -E_AGAIN;
        *(Sent *)to = {Event, 0, 1, 0, 0, 0, r.w};
        return sizeof(Sent);
    }

    // The port's messages were received without us: nobody has to be woken for them any more.
    void received() {
        if (dtape_kqchan_mach_port_has_events(d) || !take_back()) return;
        settle();
    }
};

static_assert(sizeof(PortChannel::Reply) == 80 && sizeof(PortChannel::Sent) == 96);

// By the port's name in the process
static std::multimap<std::pair<Proc *, u32>, std::weak_ptr<PortChannel>> port_channels;
static Lock port_channels_lock;

// For comparison: every event is asked for
static const bool long_way = GetEnvironmentVariableA("CIDER_PORT_NOTICES", 0, 0) != 0;

FileP port_channel_open(const rpc_kqchan_mach_port_open::Call &c) {
    auto p = std::make_shared<PortChannel>();
    FileP f = io_channel();
    p->file = f.get();
    p->options(c.receive_buffer_size, c.saved_filter_flags);
    p->d = dtape_kqchan_mach_port_create(cur->p->task, c.port_name, c.receive_buffer, c.receive_buffer_size,
                                         c.saved_filter_flags, PortChannel::notify, p.get());
    if (!p->d) return nullptr;
    auto key = std::make_pair(cur->p, c.port_name);
    if (!long_way) {
        f->look = [p](void *to, u64 room) {
            i64 n = 0;
            mach_run([&] { n = p->look(to, room); });
            return n;
        };
        AcquireSRWLockExclusive(&port_channels_lock);
        port_channels.insert({key, p});
        ReleaseSRWLockExclusive(&port_channels_lock);
    }
    f->on_message = [p](Thread *, const u8 *m, size_t n) {
        alignas(8) u8 b[64] = {};
        memcpy(b, m, std::min(n, sizeof b));
        mach_run([&] { p->handle(b); });
    };
    f->on_close = [p, key] {
        AcquireSRWLockExclusive(&port_channels_lock);
        auto r = port_channels.equal_range(key);
        for (auto i = r.first; i != r.second;)
            i = i->second.lock().get() == p.get() ? port_channels.erase(i) : std::next(i);
        ReleaseSRWLockExclusive(&port_channels_lock);
        {
            IoLock g;
            p->file = nullptr;
        }
        mach_run([&] { dtape_kqchan_mach_port_disable_notifications(p->d); });
    };
    if (dtape_kqchan_mach_port_has_events(p->d)) PortChannel::notify(p.get());
    return f;
}

void port_received(Proc *p, u32 port) {
    std::shared_ptr<PortChannel> c[4];
    int n = 0;
    AcquireSRWLockShared(&port_channels_lock);
    auto r = port_channels.equal_range({p, port});
    for (auto i = r.first; i != r.second && n < 4; ++i)
        if ((c[n] = i->second.lock())) n++;
    ReleaseSRWLockShared(&port_channels_lock);
    if (n) {
        mach_run([&] {
            for (int i = 0; i < n; i++)
                c[i]->received();
        });
    }
}

// A process is watched by number, so that the watch survives when it runs another program. IoLock.
struct ProcChannel {
    File *file;
    u32 flags;
    std::deque<std::pair<u32, i64>> events;
    bool may_notify = true;
};

static std::multimap<int, ProcChannel *> watchers;

static void proc_notify(ProcChannel &c) {
    if (c.events.empty() || !c.may_notify) return;
    c.may_notify = false;
    u32 msg[3] = {Notification, 0, 0};
    io_push(*c.file, msg, sizeof msg);
}

void mach_proc_event(int pid, u32 what, i64 data) {
    IoLock g;
    auto r = watchers.equal_range(pid);
    for (auto i = r.first; i != r.second; ++i) {
        if (what == NOTE_EXIT_ || i->second->flags & what) {
            i->second->events.push_back({what, data});
            proc_notify(*i->second);
        }
    }
}

FileP proc_channel_open(int pid, u32 flags) {
    if (!proc_find(pid)) return nullptr;
    FileP f = io_channel();
    auto *c = new ProcChannel{f.get(), flags};
    {
        IoLock g;
        watchers.insert({pid, c});
    }
    f->on_message = [c](Thread *, const u8 *m, size_t) {
        IoLock g;
        struct {
            u32 number;
            int code;
            u32 fflags;
            i64 data;
        } r = {*(u32 *)m, 0};
        if (r.number == ProcModify) {
            c->flags = ((u32 *)m)[4];
            io_push(*c->file, &r, 8);
        } else if (r.number == ProcRead) {
            for (;;) {
                if (c->events.empty()) {
                    r.code = 0xdead;
                    break;
                }
                auto e = c->events.front();
                c->events.pop_front();
                r.fflags = e.first & c->flags;
                r.data = e.second;
                if (r.fflags) break;
            }
            io_push(*c->file, &r, sizeof r);
            c->may_notify = true;
        }
        proc_notify(*c);
    };
    f->on_close = [c] {
        IoLock g;
        std::erase_if(watchers, [&](auto &w) { return w.second == c; });
        delete c;
    };
    return f;
}
