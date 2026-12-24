// What XNU's kernel code needs to run here: threads of its own, waiting, time, and the memory of its tasks.
#include "mach_state.h"

constinit thread_local KThread *cur = nullptr;

void free_thread(KThread *k) {
    CloseHandle(k->event);
    if (k->mac) CloseHandle(k->mac);
    if (k->ask) CloseHandle(k->ask);
    delete k;
}

ProcP kernel_proc = std::make_shared<Proc>();

std::mutex kernel_threads_lock;
std::map<u32, KThread *> kernel_threads; // by id

void mach_run(const std::function<void()> &fn) {
    KThread *k = cur;
    if (k->in_kernel) {
        fn();
        return;
    }
    if (k->slot) dtape_thread_entering(k->d); // the kernel's own threads always are
    run_kernel(k, [&] {
        fn();
        return 0;
    });
    if (k->slot) dtape_thread_exiting(k->d);
}

// may_end: a signal or the end of the process ends the wait, as thread_block's. A wait for a lock always lasts until
// its turn comes: ending a wait takes other locks, and a thread has one entry for the lists of all locks, so taking
// one while listed for another ruins both lists.
static void kernel_wait(KThread *k, bool may_end) {
    // Most waits are short
    bool told = false;
    for (u64 end = __rdtsc() + 30000; k->suspended && __rdtsc() < end;)
        _mm_pause();
    if (profile_waits && k->suspended) {
        profile_wait(0, 0x1000 | (k->slot ? k->slot->number ? 0x800 | k->slot->number : *(u32 *)k->slot->in : 0) |
                            (may_end ? 0 : 0x2000));
    }
    while (k->suspended) {
        if (!may_end) {
            WaitForSingleObject(k->event, INFINITE);
            continue;
        }
        HANDLE h[2] = {k->event, k->t->wake};
        // A signal ends the wait, if it may
        if (!told && interrupted(k->t)) {
            told = true;
            clear_wait(current_thread(), THREAD_INTERRUPTED);
            continue;
        }
        // Of a dead process: every wait
        WaitForMultipleObjects(told ? 1 : 2, h, FALSE, k->p->dead ? 20 : INFINITE);
        if (k->p->dead) told = false;
    }
}

static void hook_suspend(void *c, dtape_thread_continuation_callback_f cont, void *arg, libsimple_lock_t *unlock) {
    auto *k = (KThread *)c;
    k->suspended = true;
    if (unlock) libsimple_lock_unlock(unlock);
    kernel_wait(k, arg != nullptr); // only thread_block gives an argument
    if (cont) {
        k->cont = cont;
        k->cont_arg = arg;
        longjmp(k->top, 1);
    }
}

static void hook_resume(void *c) {
    auto *k = (KThread *)c;
    if (k->suspended.exchange(false)) SetEvent(k->event);
}

static KThread *kernel_thread() {
    // Ids above this mark kernel threads
    static std::atomic<u32> next{1 << 22};
    auto *k = new KThread;
    k->p = kernel_proc.get();
    k->id = next++;
    k->d = dtape_thread_create(kernel_proc->task, k->id, k);
    return k;
}

KThread *mach_adopt() {
    KThread *k = kernel_thread();
    k->t = thread_new();
    cur = k;
    dtape_thread_entering(k->d);
    return k;
}

static DWORD WINAPI kernel_thread_main(void *p) {
    auto *k = (KThread *)p;
    cur = k;
    k->t = thread_new();
    dtape_thread_entering(k->d);
    kernel_wait(k, false);
    auto start = std::exchange(k->cont, nullptr);
    run_kernel(k, [&] {
        start(k->cont_arg);
        return 0;
    });
    return 0;
}

static void hook_setup(void *c, dtape_thread_continuation_callback_f cont, void *arg) {
    auto *k = (KThread *)c;
    k->cont = cont;
    k->cont_arg = arg;
    k->suspended = true;
    CloseHandle(CreateThread(0, 1 << 18, kernel_thread_main, k, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
}

static void hook_terminate(void *c) {
    if (c == cur) ExitThread(0);
}

static void hook_syscall_return(int code) {
    cur->result = code;
    longjmp(cur->top, 2);
}

// ---- the timer ----
static HANDLE timer;
static std::mutex timer_lock;
static u64 timer_deadline;

static void hook_timer_arm(u64 ns, bool override_) {
    if (ns == ~0ull) ns = 0;
    std::lock_guard g(timer_lock);
    if (!override_ && timer_deadline && ns >= timer_deadline) return;
    timer_deadline = ns;
    if (!ns) {
        CancelWaitableTimer(timer);
        return;
    }
    LARGE_INTEGER due;
    due.QuadPart = -std::max<i64>(1, ((i64)(ns - clock_ns(1)) + 99) / 100);
    SetWaitableTimer(timer, &due, 0, 0, 0, FALSE);
}

static DWORD WINAPI timer_main(void *) {
    KThread *k = mach_adopt();
    for (;;) {
        WaitForSingleObject(timer, INFINITE);
        {
            std::lock_guard g(timer_lock);
            timer_deadline = 0;
        }
        run_kernel(k, [] {
            dtape_timer_fired();
            return 0;
        });
    }
}

// ---- what the kernel code asks of a task: reading and writing, and calls into its process ----
static Proc &P(void *c) { return *(Proc *)c; }

static bool hook_read(void *c, uintptr_t remote, void *local, size_t n) {
    return proc_copy(P(c), remote, local, n, false);
}

// Before it is sent
static bool hook_message(void *c, void *port, int id, void *body, size_t n) {
    Proc &p = P(c);
    return !p.sealed || box_message(p, port && port == p.launchd, (u8 *)body, n, id);
}

void mach_seal(Proc &p) {
    mach_run([&] { p.launchd = dtape_task_bootstrap(p.task); });
}

static bool hook_write(void *c, uintptr_t remote, const void *local, size_t n) {
    return proc_copy(P(c), remote, (void *)local, n, true);
}

// shared memory objects by identity
static std::mutex objects_lock;
static std::map<u64, std::weak_ptr<File>> objects;

static bool hook_fd_identity(int fd, u64 *dev, u64 *ino) {
    FileP f = fd_get(fd);
    if (!f || !f->id) return false;
    std::lock_guard g(objects_lock);
    objects[f->id] = f;
    *dev = 1;
    *ino = f->id;
    return true;
}

#pragma comment(lib, "onecore.lib")

bool memory_known(u64 id, HANDLE section) {
    FileP f;
    {
        std::lock_guard g(objects_lock);
        auto i = objects.find(id);
        if (i != objects.end()) f = i->second.lock();
    }
    if (!f) f = surface_memory(id);
    if (f) return f->section && section && CompareObjectHandles(f->section, section);
    // The one who made it, if it still has it in use
    ProcP maker = proc_find((int)(id >> 32));
    u64 o[8];
    if (!maker || !section || proc_call(*maker, Shared::Find, {(i64)id}, o) <= 0) return false;
    HANDLE h = take_handle(*maker, o[0]);
    bool same = h && CompareObjectHandles(h, section);
    if (h) CloseHandle(h);
    return same;
}

struct Region {
    u64 start, end, prot, shared, off, file_id;
};

// The region at or after `a`
static bool query(void *c, u64 a, Region &r) {
    u64 o[8];
    if (proc_call(P(c), Shared::Query, {(i64)a}, o) <= 0) return false;
    r = {o[0], o[1], o[2], o[3], o[4], o[5]};
    return true;
}

static bool hook_region(void *c, uintptr_t a, dtape_memory_region_info_t *o) {
    Region r;
    if (!query(c, a, r) || r.start > a) return false;
    *o = {r.start,   (r.end - r.start) / PAGE,          r.off,        r.file_id ? 1ull : 0,
          r.file_id, (dtape_memory_protection_t)r.prot, r.shared != 0};
    return true;
}

static uintptr_t hook_next_region(void *c, uintptr_t a) {
    Region r;
    for (;;) {
        if (!query(c, a, r)) return 0;
        if (r.start > a) return r.start;
        a = r.end;
    }
}

static int map_flags(dtape_memory_flags_t f) {
    return f & dtape_memory_flag_overwrite ? M_FIXED : f & dtape_memory_flag_fixed ? M_NOREPLACE : 0;
}

static uintptr_t hook_allocate(void *c, size_t pages, int prot, uintptr_t hint, dtape_memory_flags_t f) {
    i64 r = proc_call(P(c), Shared::Allocate, {(i64)hint, (i64)(pages * PAGE), prot, map_flags(f)});
    return r < 0 ? 0 : r;
}

static int hook_free(void *c, uintptr_t a, size_t pages) {
    return proc_call(P(c), Shared::Release, {(i64)a, (i64)(pages * PAGE)}) < 0 ? -1 : 0;
}

static uintptr_t hook_map_file(void *c, int fd, size_t pages, int prot, uintptr_t hint, size_t page_off,
                               dtape_memory_flags_t f) {
    FileP file = fd_get(fd);
    if (!file) return 0;
    Wire w = file_out(P(c), file);
    std::string path = w.path;
    i64 r = proc_call(P(c), Shared::Map,
                      {(i64)hint, (i64)(pages * PAGE), prot, M_SHARED | map_flags(f), (i64)(page_off * PAGE),
                       (i64)w.handle, (i64)w.size, (i64)(w.id ? w.id : 0)},
                      nullptr, &path);
    return r < 0 ? 0 : r;
}

static int hook_open_mapped(void *c, u64, u64 ino, bool, u64 *size) {
    // A mapped file has no number here: the entry gets a copy of its pages. Every other one that has none would be
    // found instead
    if (!ino) return -1;
    {
        std::lock_guard g(objects_lock);
        auto i = objects.find(ino);
        FileP f = i == objects.end() ? nullptr : i->second.lock();
        if (f) {
            *size = f->size;
            return fd_put(f, true, 4096);
        }
    }
    // Made by the process, and not seen here yet
    u64 o[8];
    if (proc_call(P(c), Shared::Find, {(i64)ino}, o) <= 0) return -1;
    Wire w = {};
    w.kind = File::Mem;
    w.flags = 2;
    w.handle = o[0];
    w.size = o[1];
    w.id = ino;
    strcpy(w.path, "/memfd:");
    FileP f = file_in(P(c), w);
    std::lock_guard g(objects_lock);
    objects[ino] = f;
    *size = f->size;
    return fd_put(f, true, 4096);
}

static bool hook_residency(void *c, uintptr_t a, u64 *priv, u64 *shared) {
    Region r;
    if (!query(c, a, r)) return false;
    u64 n = (r.end - r.start) / PAGE;
    *priv = r.shared ? 0 : n;
    *shared = r.shared ? n : 0;
    return true;
}

static int hook_protect(void *c, uintptr_t a, size_t pages, int prot, bool keep_exec) {
    return (int)-proc_call(P(c), Shared::Protect, {(i64)a, (i64)(pages * PAGE), prot, keep_exec});
}

#include <psapi.h>

static bool hook_memory_info(void *ctx, dtape_memory_info_t *m) {
    PROCESS_MEMORY_COUNTERS_EX c = {sizeof c};
    K32GetProcessMemoryInfo(P(ctx).process, (PROCESS_MEMORY_COUNTERS *)&c, sizeof c);
    *m = {};
    m->page_size = PAGE;
    m->virtual_size = m->internal_size = m->phys_footprint = c.PrivateUsage;
    m->resident_size = c.WorkingSetSize;
    m->resident_size_peak = c.PeakWorkingSetSize;
    m->phys_footprint_peak = c.PeakPagefileUsage;
    m->region_count = 1;
    return true;
}

static bool hook_cpu_times(void *ctx, dtape_task_cpu_times_t *c) {
    FILETIME a, b, k = {}, u = {};
    GetProcessTimes(P(ctx).process, &a, &b, &k, &u);
    *c = {0, 0, *(u64 *)&u * 100, *(u64 *)&k * 100};
    return true;
}

static bool hook_thread_stats(void *c, char *name, size_t n, u64 *user, u64 *sys) {
    auto *k = (KThread *)c;
    if (n) *name = 0;
    *user = *sys = 0;
    FILETIME a, b, kt, ut;
    if (k->mac && GetThreadTimes(k->mac, &a, &b, &kt, &ut)) {
        *user = *(u64 *)&ut * 100;
        *sys = *(u64 *)&kt * 100;
    }
    return true;
}

static dtape_thread_t *find_thread(u64 id, bool retain) {
    std::lock_guard g(kernel_threads_lock);
    auto i = kernel_threads.find((u32)id);
    if (i == kernel_threads.end()) return nullptr;
    if (retain) dtape_thread_retain(i->second->d);
    return i->second->d;
}

static dtape_task_t *take(ProcP p, bool retain) {
    dtape_task_t *t = p ? p->task : nullptr;
    if (t && retain) dtape_task_retain(t);
    return t;
}

static dtape_hooks_t hooks() {
    dtape_hooks_t h = {};
    h.current_task = [] { return cur ? cur->p->task : nullptr; };
    h.current_thread = [] { return cur ? cur->d : nullptr; };
    h.timer_arm = hook_timer_arm;
    h.log = [](dtape_log_level_t l, const char *m) {
        if (trace_level || l >= dtape_log_level_error) fprintf(stderr, "xnu: %s\n", m);
    };
    h.log_enabled = [](dtape_log_level_t l) {
        return l >= (trace_level > 1 ? dtape_log_level_debug
                     : trace_level   ? dtape_log_level_info
                                     : dtape_log_level_error);
    };
    h.get_load_info = [](dtape_load_info_t *l) {
        l->task_count = proc_list().size();
        std::lock_guard g(kernel_threads_lock);
        l->thread_count = kernel_threads.size();
    };
    h.thread_suspend = hook_suspend;
    h.thread_resume = hook_resume;
    h.thread_terminate = hook_terminate;
    h.thread_create_kernel = [] { return kernel_thread()->d; };
    h.thread_setup = hook_setup;
    h.thread_set_pending_signal = [](void *c, int s) { ((KThread *)c)->signal = s; };
    h.thread_set_pending_call_override = [](void *, bool) {};
    h.thread_lookup = [](int id, bool, bool retain) { return find_thread(id, retain); };
    h.thread_lookup_eternal = [](dtape_eternal_id_t id, bool retain) { return find_thread(id, retain); };
    h.thread_get_state = [](void *c) {
        return ((KThread *)c)->suspended ? dtape_thread_state_interruptible : dtape_thread_state_running;
    };
    h.thread_get_stats = hook_thread_stats;
    h.thread_send_signal = [](void *c, int s) {
        auto *k = (KThread *)c;
        return k->slot ? (int)proc_call(*k->p, Shared::Signal, {(i64)k->id, s}) : -E_SRCH;
    };
    h.thread_context_dispose = [](void *c) {
        auto *k = (KThread *)c;
        if (k == cur)
            k->d = nullptr;
        else
            free_thread(k);
    };
    h.thread_eternal_id = [](void *c) { return c ? (dtape_eternal_id_t)((KThread *)c)->id : 0; };
    h.thread_set_hw_breakpoints = [](void *, const dtape_hw_breakpoint_t *) { return -E_OPNOTSUPP; };
    h.current_thread_interrupt_disable = h.current_thread_interrupt_enable = [] {};
    h.current_thread_syscall_return = hook_syscall_return;
    h.current_thread_set_bsd_retval = [](u32 r) { cur->bsd_result = r; };
    h.current_thread_take_s2c_interrupted = [] { return false; };
    h.current_thread_take_stale_mapping = [](size_t) -> uintptr_t { return 0; };
    h.task_read_memory = hook_read;
    h.task_write_memory = hook_write;
    h.task_lookup = [](int id, bool, bool retain) { return take(id ? proc_find(id) : kernel_proc, retain); };
    h.task_lookup_eternal = [](dtape_eternal_id_t id, bool retain) -> dtape_task_t * {
        if (id == 1) return take(kernel_proc, retain);
        for (auto &p : proc_list())
            if (p->serial == id) return take(p, retain);
        return nullptr;
    };
    h.task_list = [](dtape_task_t **o, size_t n) -> size_t {
        size_t i = 0;
        for (auto &p : proc_list()) {
            if (p->task) {
                if (i < n) o[i] = take(p, true);
                i++;
            }
        }
        return i;
    };
    h.task_get_memory_info = hook_memory_info;
    h.task_get_cpu_times = hook_cpu_times;
    h.task_get_event_counts = [](void *, dtape_task_event_counts_t *e) {
        *e = {};
        return true;
    };
    h.task_get_memory_region_info = hook_region;
    h.task_allocate_pages = hook_allocate;
    h.task_free_pages = hook_free;
    h.task_map_file = hook_map_file;
    h.fd_identity = hook_fd_identity;
    h.task_open_mapped_file = hook_open_mapped;
    h.task_get_next_region = hook_next_region;
    h.task_get_region_residency = hook_residency;
    h.task_change_protection = hook_protect;
    h.task_sync_memory = [](void *, uintptr_t, size_t, int) { return true; };
    h.task_context_dispose = [](void *c, dtape_task_t *t) {
        ProcP last;
        if (P(c).task == t) {
            P(c).task = nullptr;
            last.swap(P(c).self);
        }
    };
    h.task_eternal_id = [](void *c) -> dtape_eternal_id_t { return c ? P(c).serial : 1; };
    // The port to a program is all power over it
    h.task_port_allowed = [](void *who, void *whose, dtape_task_port_flavor_t f) {
        bool ok = !P(who).box || who == whose || f == dtape_task_port_flavor_name;
        if (!ok) box_refused(P(who), "task port of", P(whose).path);
        return ok;
    };
    h.sq_futex_wake = [](void *, int) {};
    h.sq_region_release = [](void *, size_t, void *, size_t) {};
    return h;
}

void mach_init() {
    static dtape_hooks_t h = hooks();
    timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    dtape_message_filter = hook_message;
    dtape_init(&h);
    kernel_proc->serial = 1;
    kernel_proc->process = GetCurrentProcess();
    kernel_proc->task = dtape_task_create(nullptr, 0, kernel_proc.get(), ARCH);
    // The rest has to run on a kernel thread.
    HANDLE w = CreateThread(
        0, 0,
        [](void *) -> DWORD {
            run_kernel(mach_adopt(), [] {
                dtape_init_in_thread();
                return 0;
            });
            return 0;
        },
        0, 0, 0);
    WaitForSingleObject(w, INFINITE);
    CloseHandle(w);
    CloseHandle(CreateThread(0, 0, timer_main, 0, 0, 0));
}
