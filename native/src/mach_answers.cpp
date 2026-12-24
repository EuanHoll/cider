// The requests that are not Mach traps, one after the other: about the caller, other processes, the system, files.
#include "mach_state.h"
#include <bcrypt.h>

const char *rpc_name(u32 n) {
    switch (n) {
#define X(name) \
    case rpc_##name::N: return #name;
        RPC_ALL(X)
#undef X
    }
    return "?";
}

// An id for this computer that does not give away Windows' own one.
static void computer_uuid(u8 *out) {
    char id[64] = {};
    DWORD n = sizeof id;
    RegGetValueA(HKEY_LOCAL_MACHINE, "SOFTWARE\\Microsoft\\Cryptography", "MachineGuid",
                 RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY, 0, id, &n);
    std::string s = std::string("cider ") + id;
    u8 hash[32];
    BCryptHash(BCRYPT_SHA256_ALG_HANDLE, 0, 0, (u8 *)s.data(), (ULONG)s.size(), hash, 32);
    memcpy(out, hash, 16);
    out[6] = out[6] & 15 | 0x80;
    out[8] = out[8] & 63 | 0x80;
}

static KThread *thread_of_port(u32 port) {
    dtape_thread_t *d = dtape_thread_for_port(port);
    return d ? (KThread *)dtape_thread_context(d) : nullptr;
}

// What fileport_makeport and fileport_makefd of the kernel code say, as an error for the caller
static int fileport_error(int result) { return !result ? 0 : result == 1 ? -E_INVAL : -E_AGAIN; }

// Darling's prefsd tells the system's configuration and the platform's identity; until then the answers are made up.
static std::string system_config, platform_identity;

static std::vector<u32> default_config(u64 size) {
    std::vector<u32> o(std::min<u64>(size, 65536) / 4 + 5);
    o[0] = 1;
    o[1] = (u32)size;
    o[4] = dtape_csr_default_config();
    return o;
}

static std::vector<u8> default_identity(u64 size) {
    std::vector<u8> b(std::max<u64>(1024, std::min<u64>(size, 65536)));
    u8 *o = b.data();
    ((u32 *)o)[0] = 2;
    ((u32 *)o)[1] = (u32)size;
    MEMORYSTATUSEX m = {sizeof m};
    GlobalMemoryStatusEx(&m);
    ((u64 *)o)[3] = m.ullTotalPhys;
    computer_uuid(o + 32);
    strcpy((char *)o + 88, "MacBookPro16,1");  // model
    strcpy((char *)o + 152, "MacBookPro16,1"); // product name
    return b;
}

static void process_signal(KThread *k, const rpc_sigprocess::Call &c, rpc_sigprocess::Reply &r) {
    dtape_thread_load_state_from_user(k->d, c.h.arch, c.thread_state, c.float_state);
    dtape_exception_state_t e = {c.exception_fault_address, c.exception_trapno, c.exception_err};
    dtape_thread_set_exception_state(k->d, c.has_exception_state ? &e : nullptr);
    k->signal = 0;
    dtape_thread_process_signal(k->d, c.bsd_signal_number, c.linux_signal_number, c.code, c.signal_address);
    dtape_thread_wait_while_user_suspended(k->d);
    dtape_thread_save_state_to_user(k->d, c.h.arch, c.thread_state, c.float_state);
    r.new_bsd_signal_number = k->signal;
}

static int mark_cancelled(KThread *k, u32 port) {
    KThread *o = thread_of_port(port);
    bool interrupt = false;
    if (!o) return -E_SRCH;
    if (dtape_thread_pthread_markcancel(o->d, &interrupt)) {
        if (o->cancel_flag) put(*o->p, o->cancel_flag, (u8)1);
        if (interrupt && o != k && o->slot) proc_call(*o->p, Shared::Signal, {(i64)o->id, 34});
    }
    return 0;
}

// Paths of files by their numbers, as fcntl(F_GETPATH) and others want them
static std::map<std::pair<u64, u64>, std::string> file_refs;
static std::mutex file_refs_lock;

// A request, its data at `c`, and its answer `r`: the block that follows is run for it.
#define ON(name)        \
    break;              \
    case rpc_##name::N: \
        if (auto [c, r] = open_request<rpc_##name>(msg, reply, size); true)
// Nothing has to be done for it here.
#define OK(name) \
    break;       \
    case rpc_##name::N: size = sizeof(rpc_##name::Reply);

template <class R> struct Request {
    const typename R::Call &c;
    typename R::Reply &r;
};

template <class R> static Request<R> open_request(const u8 *msg, u8 *reply, size_t &size) {
    size = sizeof(typename R::Reply);
    return {*(const typename R::Call *)msg, *(typename R::Reply *)reply};
}

// Fills in the reply after its header and returns its code. In kernel context.
int answer(KThread *k, const u8 *msg, u8 *reply, size_t &size, const std::vector<int> &fds,
           std::vector<FileP> &reply_fds) {
    auto *h = (const RpcCallHeader *)msg;
    int code = 0;
    Proc &me = *k->p;
    dtape_task_t *task = me.task;
    int fd = fds.empty() ? -1 : fds[0]; // whoever gets it closes it
    auto other = [&](int pid) -> ProcP {
        ProcP p = proc_find(pid);
        if (p && p->task) return p;
        code = E_SRCH; // not negated: the caller expects that
        return nullptr;
    };
    auto put_n = [&](u64 at, const void *p, size_t n) {
        if (!proc_copy(me, at, (void *)p, n, true)) code = -E_FAULT;
    };
    // settings of the whole system, and what others go by when they ask who this is
    if (me.sealed) {
        switch (h->number) {
        case rpc_set_system_config::N:
        case rpc_set_platform_identity::N:
        case rpc_set_executable_path::N:
        case rpc_set_process_responsibility::N:
        case rpc_file_ref_register::N:
        case rpc_kernel_control_open::N:
            box_refused(me, "call", rpc_name(h->number));
            size = sizeof(RpcReplyHeader);
            return -E_PERM;
        }
    }
    // clang-format off
    switch (h->number) {
    // ---- the caller itself ----
    ON(vchroot_path) { // our "/" already is the Mac root
        if (c.buffer_size) put_n(c.buffer, "", 1);
        r.length = 0;
    }
    ON(mldr_path) { // sys_execve() starts this "loader"; see spawn.cpp
        if (c.buffer_size > 5) put_n(c.buffer, "/mldr", 6);
        r.length = 5;
    }
    ON(kprintf) {
        if (trace_level) trace("[program] %s", get_text(me, c.string, c.string_length).c_str());
    }
    ON(console_open) { // our messages go there too
        reply_fds.push_back(std_file(STD_ERROR_HANDLE));
        r.console_fd = 0;
    }
    ON(uidgid) {
        bool keep = me.sealed;
        dtape_task_uidgid(task, keep ? -1 : c.new_uid, keep ? -1 : c.new_gid, &r.old_uid, &r.old_gid);
    }
    ON(groups) { r.old_group_count = 0; }
    ON(task_self_trap) { r.port_name = dtape_task_self_trap(); }
    ON(host_self_trap) { r.port_name = dtape_host_self_trap(); }
    ON(thread_self_trap) { r.port_name = dtape_thread_self_trap(); }
    ON(mach_reply_port) { r.port_name = dtape_mach_reply_port(); }
    ON(thread_get_special_reply_port) { r.port_name = dtape_thread_get_special_reply_port(); }
    ON(mk_timer_create) { r.port_name = dtape_mk_timer_create(); }
    ON(set_dyld_info) { dtape_task_set_dyld_info(task, c.address, c.length); }
    ON(set_executable_path) {
        me.path = get_text(me, c.buffer, c.buffer_size);
        dtape_task_set_executable_path(task, me.path.c_str());
    }
    ON(set_executable_uuid) {
        proc_copy(me, c.uuid, me.uuid, 16, false);
        dtape_task_set_executable_uuid(task, me.uuid);
    }
    ON(task_is_64_bit) { r.is_64_bit = true; }
    ON(host_pid) { r.host_pid = h->pid; }

    // ---- other processes ----
    ON(process_uidgid) {
        if (ProcP p = other(c.pid)) dtape_task_uidgid(p->task, -1, -1, &r.uid, &r.gid);
    }
    ON(get_executable_uuid) {
        if (ProcP p = other(c.pid)) put_n(c.uuid, p->uuid, 16);
    }
    ON(get_executable_path) {
        if (ProcP p = other(c.pid)) {
            put_n(c.buffer, p->path.c_str(), std::min<u64>(p->path.size() + 1, c.buffer_size));
            r.length = p->path.size();
        }
    }
    ON(get_executable_platform) {
        u32 mac = 1;
        if (other(c.pid)) put_n(c.platform, &mac, 4);
    }
    ON(get_process_unique_identifiers) {
        if (ProcP p = other(c.pid)) {
            put_n(c.uuid, p->uuid, 16);
            dtape_task_get_proc_identifiers(p->task, &r.unique_id, &r.parent_unique_id, &r.pid_version);
        } else {
            code = -E_SRCH;
        }
    }
    ON(get_process_responsibility) { r.responsible_pid = c.pid; }

    // ---- threads ----
    ON(set_thread_handles) {
        dtape_thread_set_handles(k->d, c.pthread_handle, c.dispatch_qaddr);
        k->cancel_flag = c.cancel_marked_addr;
    }
    ON(tid_for_thread) {
        KThread *o = thread_of_port(c.thread);
        if (o)
            r.tid = o->id;
        else
            code = E_SRCH;
    }
    ON(pthread_kill) {
        KThread *o = thread_of_port(c.thread_port);
        if (o && o->slot)
            proc_call(*o->p, Shared::Signal, {(i64)o->id, c.signal});
        else
            code = -E_SRCH;
    }
    ON(pthread_canceled) { code = -dtape_thread_pthread_canceled(k->d, c.action); }
    ON(pthread_testcancel) {
        if (!dtape_thread_pthread_testcancel(k->d)) code = -E_INVAL;
    }
    ON(pthread_markcancel) { code = mark_cancelled(k, c.thread_port); }
    ON(sigprocess) { process_signal(k, c, r); }
    ON(thread_suspended) {
        dtape_thread_load_state_from_user(k->d, h->arch, c.thread_state, c.float_state);
        dtape_thread_wait_while_user_suspended(k->d);
        dtape_thread_save_state_to_user(k->d, h->arch, c.thread_state, c.float_state);
    }
    ON(interrupt_enter) {
        dtape_thread_sigexc_enter(k->d, c.transparent);
        dtape_thread_sigexc_enter2(k->d);
    }
    ON(interrupt_exit) { dtape_thread_sigexc_exit(k->d); }

    // ---- the system ----
    ON(set_system_config) { system_config = get_text(me, c.config, c.config_size); }
    ON(get_system_config) {
        if (system_config.size() == c.config_size)
            put_n(c.config, system_config.data(), c.config_size);
        else
            put_n(c.config, default_config(c.config_size).data(), std::min<u64>(c.config_size, 65536));
    }
    ON(set_platform_identity) {
        auto &id = platform_identity = get_text(me, c.identity, c.identity_size);
        // Sent without the computer's UUID
        if (id.size() >= 48 && std::all_of(&id[32], &id[32] + 16, [](char x) { return !x; }))
            computer_uuid((u8 *)&id[32]);
    }
    ON(get_platform_identity) {
        if (platform_identity.size() == c.identity_size) {
            put_n(c.identity, platform_identity.data(), c.identity_size);
        } else {
            std::vector<u8> b = default_identity(c.identity_size);
            put_n(c.identity, b.data(), std::min<u64>(c.identity_size, b.size()));
        }
    }
    ON(cs_get_state) { // "unsigned"
        std::vector<u32> o(std::min<u64>(c.state_size, 4096) / 4 + 3);
        o[0] = 1;
        o[1] = (u32)c.state_size;
        o[2] = 1;
        put_n(c.state, o.data(), std::min<u64>(c.state_size, 4096));
    }
    ON(cs_verify_image) { // "unsigned", and that is fine
        r.status = 1;
        r.library_validation_ok = true;
    }

    // ---- files ----
    ON(fileport_makeport) { code = fileport_error(fd < 0 ? 1 : dtape_fileport_makeport(task, fd, &r.port_name)); }
    ON(fileport_makefd) { // the reply holds an index into the descriptors sent along
        int n = -1;
        code = fileport_error(dtape_fileport_makefd(task, c.port_name, &n));
        if (!code) {
            reply_fds.push_back(fd_get(n));
            fd_close(n);
        }
        r.fd = 0;
    }
    ON(register_shared_memory) {
        code = fd < 0 ? -E_BADF : -dtape_task_register_shared_memory(task, fd, c.address, c.size);
    }
    ON(unregister_shared_memory) { code = -dtape_task_unregister_shared_memory(task, c.address, c.size); }
    ON(file_ref_register) {
        std::string p = get_text(me, c.path, c.path_length);
        std::lock_guard g(file_refs_lock);
        file_refs[{c.device, c.inode}] = p;
    }
    ON(file_ref_path) {
        std::string p;
        {
            std::lock_guard g(file_refs_lock);
            auto i = file_refs.find({c.device, c.inode});
            if (i == file_refs.end())
                code = -E_NOENT;
            else
                p = i->second;
        }
        if (!code) {
            r.length = p.size();
            if (r.length >= c.buffer_size)
                code = -E_NAMETOOLONG;
            else
                put_n(c.buffer, p.c_str(), p.size() + 1);
        }
    }

    // ---- pictures that processes share (surfaces.cpp) ----
    ON(iosurface_retain) {
        code = surface_retain(me.pid, fd < 0 ? nullptr : fd_get(fd), c.id_hint, c.flags & 1, r.surface_id);
    }
    ON(iosurface_release) { code = surface_release(me.pid, c.surface_id); }
    ON(iosurface_lookup) {
        FileP f = surface_find(me.pid, c.surface_id);
        if (f && !(me.sealed && !surface_held(me.pid, c.surface_id)))
            reply_fds.push_back(f);
        else
            code = -E_NOENT;
        r.memory_fd = 0;
    }
    ON(iosurface_create_port) {
        FileP f = fd < 0 ? nullptr : surface_find(me.pid, c.surface_id, fd_get(fd));
        if (f) {
            code = dtape_fileport_makeport(task, fd, &r.port_name) ? -E_AGAIN : 0;
        } else {
            for (int n : fds)
                fd_close(n);
            code = -E_NOENT;
        }
    }
    ON(iosurface_get_state) {
        bool global = false;
        r.memory_users = r.holders = surface_holders(me.pid, c.surface_id, global);
        r.flags = global;
        if (!r.holders) code = -E_NOENT;
    }
    ON(iosurface_copy_gpu_buffer) { code = -E_NOENT; }

    // ---- kevent() ----
    ON(kqchan_mach_port_open) {
        if (FileP f = port_channel_open(c))
            reply_fds.push_back(f);
        else
            code = -E_SRCH;
        r.socket_fd = 0;
    }
    ON(kqchan_proc_open) {
        if (FileP f = proc_channel_open(c.pid, c.flags))
            reply_fds.push_back(f);
        else
            code = -E_SRCH;
        r.socket_fd = 0;
    }
    ON(mach_sq_attach) { code = -E_NOSYS; } // a speed-up that the client can do without

    OK(iosurface_set_usage)
    OK(iosurface_port_use_count)
    OK(cs_mark_sandboxed)
    OK(checkin)
    OK(fork_wait_for_child)
    OK(checkout)
    OK(wait_system_config)
    OK(started_suspended)
    OK(stopped_at_start)
    OK(get_tracer)
    OK(stop_after_exec)
    OK(set_executable_platform)
    OK(spawn_exec_checkout)
    OK(spawn_exec_cancel)
    OK(spawn_ports_cancel)
    OK(cs_has_launch_requirement)
    break;
        // clang-format on

    default:
        code = -E_NOSYS;
        size = 0;
        static std::atomic<u8> said[256];
        if (!said[h->number & 255].exchange(1)) {
            fprintf(stderr, "ciderserver: [gap] server call %s is not implemented (%s)\n", rpc_name(h->number),
                    me.path.c_str());
        }
    }
    return code;
}
