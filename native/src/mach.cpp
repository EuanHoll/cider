// The Mac's tasks (processes) and their threads as the kernel code knows them, and serving a thread's requests.
#include "mach_state.h"

// A task inherits its parent's special ports, or those of the program it replaces
void mach_task_new(Proc &p, Proc *from) {
    int uid, gid;
    mach_run([&] {
        p.task = dtape_task_create(from ? from->task : nullptr, p.pid, &p, ARCH);
        // A program of the user's, not a service
        if (p.top && p.pid != 1 && (from || p.late)) dtape_task_uidgid(p.task, 501, 20, &uid, &gid);
        if (p.ports) {
            dtape_spawn_port_actions_apply(p.task, p.ports);
            dtape_spawn_port_actions_destroy(p.ports);
            p.ports = nullptr;
        }
    });
}

void mach_task_late(Proc &p, Proc &from) {
    int uid, gid;
    mach_run([&] {
        dtape_task_inherit_late(p.task, from.task);
        dtape_task_uidgid(p.task, 501, 20, &uid, &gid);
    });
}

void mach_task_end(Proc &p) {
    mach_run([&] {
        dtape_task_t *t = p.task;
        dtape_task_dying(t);
        dtape_task_release(t);
    });
}

int mach_ports_prepare(Proc &p, u64 names, u32 bootstrap, u32 registered) {
    std::vector<u32> n(bootstrap + registered);
    if (!proc_copy(*cur->p, names, n.data(), n.size() * 4, false)) return -E_FAULT;
    int r = 0;
    mach_run([&] { r = dtape_spawn_port_actions_prepare(n.data(), bootstrap, registered, &p.ports); });
    return r;
}

void mach_loaded(Proc &p, u64 dyld_info, u64 size) {
    mach_run([&] {
        dtape_task_set_dyld_info(p.task, dyld_info, size);
        dtape_task_set_executable_path(p.task, p.path.c_str());
        dtape_task_set_executable_uuid(p.task, p.uuid);

        // An app's helper is the user's too, though launchd starts it
        int uid, gid;
        if (!p.path.compare(0, 14, "/Applications/")) dtape_task_uidgid(p.task, 501, 20, &uid, &gid);
    });
}

HANDLE mach_thread_new(Proc &p, Slot *s) {
    auto *k = new KThread;
    k->p = &p;
    k->slot = s;
    k->t = thread_new();
    k->id = k->t->tid = s->tid;
    cur = k;
    auto take = [&](u64 h) {
        HANDLE o = 0;
        DuplicateHandle(p.process, (HANDLE)h, GetCurrentProcess(), &o, 0, FALSE, DUPLICATE_SAME_ACCESS);
        return o;
    };
    k->ask = take(s->ask);
    k->mac = take(s->thread);
    CloseHandle(k->t->wake);
    k->t->wake = take(s->wake);
    k->t->interrupt = &s->interrupt;
    k->d = dtape_thread_create(p.task, k->id, k);
    {
        std::lock_guard g(kernel_threads_lock);
        kernel_threads[k->id] = k;
    }
    std::lock_guard g(p.lock);
    p.threads.push_back(k);
    return k->ask;
}

void mach_thread_end() {
    KThread *k = cur;
    Thread *t = k->t;
    Proc *p = k->p;
    if (k->slot) {
        std::lock_guard g(kernel_threads_lock);
        if (auto i = kernel_threads.find(k->id); i != kernel_threads.end() && i->second == k) kernel_threads.erase(i);
    }
    if (k->slot) dtape_thread_entering(k->d);
    run_kernel(k, [&] {
        dtape_thread_dying(k->d);
        return 0;
    });
    dtape_thread_exiting(k->d);
    dtape_thread_t *d = k->d;
    // Usually the last reference: clears k->d
    run_kernel(k, [&] {
        dtape_thread_release(d);
        return 0;
    });
    if (k->slot) {
        std::lock_guard g(p->lock);
        std::erase(p->threads, k);
    }
    k->slot = nullptr;
    k->p = kernel_proc.get();
    k->t = nullptr;
    cur = nullptr;
    if (!k->d) free_thread(k);
    thread_free(t);
}

void mach_wake_all(Proc &p) {
    std::lock_guard g(p.lock);
    for (KThread *k : p.threads) {
        k->slot->interrupt = 1;
        SetEvent(k->t->wake);
        SetEvent(k->ask);
    }
}

u32 mach_thread_port() {
    u32 r = 0;
    mach_run([&] { r = dtape_thread_self_trap(); });
    return r;
}

void mach_serve(Slot &s, const std::vector<FileP> &files, std::vector<FileP> &reply_fds) {
    // copied: the process could change it meanwhile
    alignas(16) u8 msg[512];
    memcpy(msg, s.in, sizeof msg);
    auto *h = (const RpcCallHeader *)msg;
    KThread *k = cur;
    std::vector<int> fds;
    for (auto &f : files)
        fds.push_back(fd_put(f, true, 4096));
    if (trace_level) {
        // A Mach message header: bits, size, to, reply to, voucher, id
        auto *m = (const rpc_mach_msg_overwrite::Call *)msg;
        u32 w[6] = {};
        if (h->number == rpc_mach_msg_overwrite::N) {
            if (m->send_size) get(*k->p, m->msg, w);
            trace("%5d mach_msg option %x send %u receive %u from %x timeout %u: bits %x to %x reply %x id %d\n", k->id,
                  m->option, m->send_size, m->rcv_size, m->rcv_name, m->timeout, w[0], w[2], w[3], w[5]);
        } else {
            trace("%5d rpc %s ...\n", k->id, rpc_name(h->number));
        }
    }
    // What dyld asks about itself needs no service; the way to them all is one of the task's or the machine's ports
    if (k->p->late && h->number == rpc_mach_msg_overwrite::N) {
        auto *m = (const rpc_mach_msg_overwrite::Call *)msg;
        u32 w[6] = {};
        if (m->send_size) get(*k->p, m->msg, w);
        // host_info, host_get_clock_service, semaphore_create
        bool about_itself = m->option == 3 && (w[5] == 200 || w[5] == 206 || w[5] == 3418);
        if (!about_itself) wait_for_system(*k->p);
    }
    alignas(16) u8 reply[256] = {};
    size_t size = 0;
    bool trap = false;
    auto *rh = (RpcReplyHeader *)reply;
    dtape_thread_entering(k->d);
    k->bsd_result = 0;
    k->result = 0;
    int code = run_kernel(k, [&] {
        int c = 0;
        trap = true;
        if (rpc_trap(msg, c, &k->bsd_result)) return c;
        trap = false;
        return answer(k, msg, reply, size, fds, reply_fds);
    });
    if (trap) {
        *(u32 *)(rh + 1) = k->bsd_result;
        size = rpc_reply_size(h->number);
    } else if (!size) {
        size = rpc_reply_size(h->number);
    }
    dtape_thread_returning_to_user(k->d);
    dtape_thread_exiting(k->d);
    if (!code && (h->number == rpc_mach_msg_overwrite::N || h->number == rpc_mach_msg_overwrite_aux::N)) {
        // The same fields come first in both
        auto *m = (const rpc_mach_msg_overwrite::Call *)msg;
        if (m->option & 2) port_received(k->p, m->rcv_name);
    }
    rh->number = h->number;
    rh->code = code;
    memcpy(s.out, reply, sizeof reply);
    s.out_size = (u32)size;
    // A fileport and registered memory keep their descriptor, every other request is done with it.
    if (h->number != rpc_fileport_makeport::N && h->number != rpc_register_shared_memory::N &&
        h->number != rpc_iosurface_create_port::N) {
        for (int f : fds)
            fd_close(f);
    }
    if (trace_level) trace("%5d rpc %s = %x, %x\n", k->id, rpc_name(h->number), code, *(u32 *)(rh + 1));
}
