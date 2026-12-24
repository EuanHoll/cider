// The Mach side of ciderserver: ports, messages, semaphores, pthread waits. The work is done by Apple's own XNU kernel
// code, compiled for Windows by scripts/build-xnu.sh from darlingserver's "duct tape" (GPLv3/APSL). This file gives
// that code what it needs from the system ("hooks") and hands it the requests that Darling's libsystem_kernel sends
// over the socket to "darlingserver". Every thread of a Mac process has a thread here that runs the kernel code for it.
#include "server.h"
#define __attribute__(x)
typedef int pid_t;
#include <darlingserver/duct-tape/hooks.h>
#include "rpc_gen.h"
#include <setjmp.h>
#include <bcrypt.h>

// from darlingserver/duct-tape.h
extern "C" {
void dtape_init(const dtape_hooks_t *); void dtape_init_in_thread(); void dtape_timer_fired();
dtape_task_t *dtape_task_create(dtape_task_t *parent, u32 nsid, void *context, int arch); void dtape_task_inherit_late(dtape_task_t *, dtape_task_t *parent);
extern bool (*dtape_message_filter)(void *context, void *port, int id, void *body, size_t size); void *dtape_task_bootstrap(dtape_task_t *);
dtape_thread_t *dtape_thread_create(dtape_task_t *, u64 nsid, void *context);
u32 dtape_task_self_trap(); u32 dtape_host_self_trap(); u32 dtape_thread_self_trap(); u32 dtape_mach_reply_port();
u32 dtape_thread_get_special_reply_port(); u32 dtape_mk_timer_create();
void dtape_thread_entering(dtape_thread_t *); void dtape_thread_exiting(dtape_thread_t *); void dtape_thread_dying(dtape_thread_t *);
void dtape_thread_retain(dtape_thread_t *); void dtape_thread_release(dtape_thread_t *); void dtape_task_retain(dtape_task_t *); void dtape_task_release(dtape_task_t *); void dtape_task_dying(dtape_task_t *);
int dtape_spawn_port_actions_prepare(const u32 *names, u32 bootstrap, u32 registered, dtape_spawn_port_actions **); int dtape_spawn_port_actions_apply(dtape_task_t *, dtape_spawn_port_actions *); void dtape_spawn_port_actions_destroy(dtape_spawn_port_actions *);
void dtape_thread_set_handles(dtape_thread_t *, uintptr_t pthread, uintptr_t dispatch_qaddr);
dtape_thread_t *dtape_thread_for_port(u32); void *dtape_thread_context(dtape_thread_t *);
int dtape_thread_load_state_from_user(dtape_thread_t *, int arch, uintptr_t, uintptr_t); int dtape_thread_save_state_to_user(dtape_thread_t *, int arch, uintptr_t, uintptr_t);
void dtape_thread_set_exception_state(dtape_thread_t *, const dtape_exception_state_t *);
void dtape_thread_process_signal(dtape_thread_t *, int bsd, int lin, int code, uintptr_t addr); void dtape_thread_wait_while_user_suspended(dtape_thread_t *);
void dtape_thread_sigexc_enter(dtape_thread_t *, bool transparent); void dtape_thread_sigexc_enter2(dtape_thread_t *); void dtape_thread_sigexc_exit(dtape_thread_t *);
int dtape_thread_pthread_canceled(dtape_thread_t *, int); bool dtape_thread_pthread_testcancel(dtape_thread_t *); bool dtape_thread_pthread_markcancel(dtape_thread_t *, bool *);
void dtape_thread_returning_to_user(dtape_thread_t *);
void dtape_task_uidgid(dtape_task_t *, int, int, int *, int *); void dtape_task_set_dyld_info(dtape_task_t *, u64, u64);
void dtape_task_set_executable_path(dtape_task_t *, const char *); void dtape_task_set_executable_uuid(dtape_task_t *, const u8 *);
void dtape_task_get_proc_identifiers(dtape_task_t *, u64 *, u64 *, int32_t *);
int dtape_task_register_shared_memory(dtape_task_t *, int fd, u64, u64); int dtape_task_unregister_shared_memory(dtape_task_t *, u64, u64);
dtape_fileport_result_t dtape_fileport_makeport(dtape_task_t *, int, u32 *); dtape_fileport_result_t dtape_fileport_makefd(dtape_task_t *, u32, int *);
u32 dtape_csr_default_config();
struct dtape_kqchan_mach_port *dtape_kqchan_mach_port_create(dtape_task_t *, u32 port, u64 buffer, u64 size, u64 flags, void (*notify)(void *), void *);
void dtape_kqchan_mach_port_destroy(dtape_kqchan_mach_port *); void dtape_kqchan_mach_port_modify(dtape_kqchan_mach_port *, u64 buffer, u64 size, u64 flags);
void dtape_kqchan_mach_port_disable_notifications(dtape_kqchan_mach_port *); bool dtape_kqchan_mach_port_has_events(dtape_kqchan_mach_port *); void dtape_kqchan_mach_port_told(dtape_kqchan_mach_port *);
bool dtape_kqchan_mach_port_fill(dtape_kqchan_mach_port *, dtape_thread_t *, void *reply, u64 buffer, u64 size, bool stack);
void *current_thread(); int clear_wait(void *thread, int result);
}
constexpr int ARCH = 2, THREAD_INTERRUPTED = 2;

// ---- kernel threads and waiting ----
// Every thread that runs XNU code has one of these. XNU blocks a thread with thread_suspend(); a "continuation" means
// that the stack is thrown away and the wait ends in a function call, so we jump back to run_kernel() for that.
struct KThread {
    Proc *p = nullptr; Slot *slot = nullptr;            // whom it works for; no slot: the kernel itself
    Thread *t = nullptr; dtape_thread_t *d = nullptr; HANDLE mac = 0, ask = 0;      // the Mac thread, and the event that brings its requests
    HANDLE event = CreateEventW(0, FALSE, FALSE, 0);
    jmp_buf top; bool in_kernel = false;
    std::atomic<bool> suspended{false};
    dtape_thread_continuation_callback_f cont = nullptr; void *cont_arg = nullptr;
    int result = 0; u32 bsd_result = 0;                 // of the system call under way
    int signal = 0;                                     // what sigprocess answers
    u64 cancel_flag = 0; u32 id = 0;
};
static thread_local KThread *cur;
static void free_thread(KThread *k) { CloseHandle(k->event); if (k->mac) CloseHandle(k->mac); if (k->ask) CloseHandle(k->ask); delete k; }
ProcP kernel_proc = std::make_shared<Proc>();
static std::mutex list_lock; static std::map<u32, KThread *> list;
static std::map<std::pair<u64, u64>, std::string> file_refs; static std::mutex file_refs_lock;

template <class F> static int run_kernel(KThread *k, F fn) {
    // Zero in the first field ("Frame") makes longjmp a plain register restore; Windows' unwinder is not wanted here.
    k->cont = nullptr; k->in_kernel = true; k->result = 0;
    int how = _setjmp(k->top);                          // comes back here each time a continuation is to be run
    ((_JUMP_BUFFER *)&k->top)->Frame = 0;
    if (how == 0) k->result = fn();
    else if (how == 1) { auto c = std::exchange(k->cont, nullptr); c(k->cont_arg); }
    k->in_kernel = false;
    return k->result;
}
void mach_run(const std::function<void()> &fn) {
    KThread *k = cur; if (k->in_kernel) { fn(); return; }
    if (k->slot) dtape_thread_entering(k->d);           // the kernel's own threads always are
    run_kernel(k, [&] { fn(); return 0; });
    if (k->slot) dtape_thread_exiting(k->d);
}
// may_end: a signal or the end of the process ends the wait, as thread_block's. A wait for a lock always lasts until its turn comes:
// ending a wait takes other locks, and a thread has one entry for the lists of all locks, so taking one while listed for another ruins both lists.
static void kernel_wait(KThread *k, bool may_end) {
    bool told = false; for (u64 end = __rdtsc() + 30000; k->suspended && __rdtsc() < end;) _mm_pause();       // most waits are short
    if (profile_waits && k->suspended) profile_wait(0, 0x1000 | (k->slot ? k->slot->number ? 0x800 | k->slot->number : *(u32 *)k->slot->in : 0) | (may_end ? 0 : 0x2000));
    while (k->suspended) {
        if (!may_end) { WaitForSingleObject(k->event, INFINITE); continue; }
        HANDLE h[2] = {k->event, k->t->wake};
        if (!told && interrupted(k->t)) { told = true; clear_wait(current_thread(), THREAD_INTERRUPTED); continue; }   // a signal ends the wait, if it may
        WaitForMultipleObjects(told ? 1 : 2, h, FALSE, k->p->dead ? 20 : INFINITE); if (k->p->dead) told = false;       // of a dead process: every wait
    }
}
static void hook_suspend(void *c, dtape_thread_continuation_callback_f cont, void *arg, libsimple_lock_t *unlock) {
    auto *k = (KThread *)c;
    k->suspended = true;
    if (unlock) libsimple_lock_unlock(unlock);
    kernel_wait(k, arg != nullptr);                     // only thread_block gives an argument
    if (cont) { k->cont = cont; k->cont_arg = arg; longjmp(k->top, 1); }
}
static void hook_resume(void *c) { auto *k = (KThread *)c; if (k->suspended.exchange(false)) SetEvent(k->event); }

static KThread *kernel_thread() {
    static std::atomic<u32> next{1 << 22};              // ids above this mark kernel threads
    auto *k = new KThread; k->p = kernel_proc.get(); k->id = next++; k->d = dtape_thread_create(kernel_proc->task, k->id, k); return k;
}
KThread *mach_adopt() { KThread *k = kernel_thread(); k->t = thread_new(); cur = k; dtape_thread_entering(k->d); return k; }
static DWORD WINAPI kernel_thread_main(void *p) {
    auto *k = (KThread *)p; cur = k; k->t = thread_new();
    dtape_thread_entering(k->d);
    kernel_wait(k, false);
    auto start = std::exchange(k->cont, nullptr);
    run_kernel(k, [&] { start(k->cont_arg); return 0; });
    return 0;
}
static void hook_setup(void *c, dtape_thread_continuation_callback_f cont, void *arg) {
    auto *k = (KThread *)c; k->cont = cont; k->cont_arg = arg; k->suspended = true;
    CloseHandle(CreateThread(0, 1 << 18, kernel_thread_main, k, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
}
static void hook_terminate(void *c) { if (c == cur) ExitThread(0); }
static void hook_syscall_return(int code) { cur->result = code; longjmp(cur->top, 2); }

// ---- the timer ----
static HANDLE timer; static std::mutex timer_lock; static u64 timer_deadline;
static void hook_timer_arm(u64 ns, bool override_) {
    if (ns == ~0ull) ns = 0;
    std::lock_guard g(timer_lock);
    if (!override_ && timer_deadline && ns >= timer_deadline) return;
    timer_deadline = ns;
    if (!ns) { CancelWaitableTimer(timer); return; }
    LARGE_INTEGER due; due.QuadPart = -std::max<i64>(1, ((i64)(ns - clock_ns(1)) + 99) / 100);
    SetWaitableTimer(timer, &due, 0, 0, 0, FALSE);
}
static DWORD WINAPI timer_main(void *) {
    KThread *k = mach_adopt();
    for (;;) {
        WaitForSingleObject(timer, INFINITE);
        { std::lock_guard g(timer_lock); timer_deadline = 0; }
        run_kernel(k, [] { dtape_timer_fired(); return 0; });
    }
}

// ---- what the kernel code asks of a task: reading and writing, and calls into its process ----
static Proc &P(void *c) { return *(Proc *)c; }
static bool hook_read(void *c, uintptr_t remote, void *local, size_t n) {
    return proc_copy(P(c), remote, local, n, false);
}
static bool hook_message(void *c, void *port, int id, void *body, size_t n) { Proc &p = P(c); return !p.sealed || box_message(p, port && port == p.launchd, (u8 *)body, n, id); }     // before it is sent
void mach_seal(Proc &p) { mach_run([&] { p.launchd = dtape_task_bootstrap(p.task); }); }
static bool hook_write(void *c, uintptr_t remote, const void *local, size_t n) { return proc_copy(P(c), remote, (void *)local, n, true); }

static std::mutex objects_lock; static std::map<u64, std::weak_ptr<File>> objects;  // shared memory objects by identity
static bool hook_fd_identity(int fd, u64 *dev, u64 *ino) {
    FileP f = fd_get(fd); if (!f || !f->id) return false;
    std::lock_guard g(objects_lock); objects[f->id] = f; *dev = 1; *ino = f->id; return true;
}
#pragma comment(lib, "onecore.lib")
bool memory_known(u64 id, HANDLE section) { FileP f; { std::lock_guard g(objects_lock); auto i = objects.find(id); if (i != objects.end()) f = i->second.lock(); } if (!f) f = surface_memory(id); if (f) return f->section && section && CompareObjectHandles(f->section, section);
    ProcP maker = proc_find((int)(id >> 32)); u64 o[8]; if (!maker || !section || proc_call(*maker, Shared::Find, {(i64)id}, o) <= 0) return false;      // the one who made it, if it still has it in use
    HANDLE h = take_handle(*maker, o[0]); bool same = h && CompareObjectHandles(h, section); if (h) CloseHandle(h); return same;
}
struct Region { u64 start, end, prot, shared, off, file_id; };
static bool query(void *c, u64 a, Region &r) { u64 o[8]; if (proc_call(P(c), Shared::Query, {(i64)a}, o) <= 0) return false; r = {o[0], o[1], o[2], o[3], o[4], o[5]}; return true; }     // the region at or after `a`
static bool hook_region(void *c, uintptr_t a, dtape_memory_region_info_t *o) {
    Region r; if (!query(c, a, r) || r.start > a) return false;
    *o = {r.start, (r.end - r.start) / PAGE, r.off, r.file_id ? 1ull : 0, r.file_id, (dtape_memory_protection_t)r.prot, r.shared != 0};
    return true;
}
static uintptr_t hook_next_region(void *c, uintptr_t a) { Region r; for (;;) { if (!query(c, a, r)) return 0; if (r.start > a) return r.start; a = r.end; } }
static int map_flags(dtape_memory_flags_t f) { return f & dtape_memory_flag_overwrite ? M_FIXED : f & dtape_memory_flag_fixed ? M_NOREPLACE : 0; }
static uintptr_t hook_allocate(void *c, size_t pages, int prot, uintptr_t hint, dtape_memory_flags_t f) { i64 r = proc_call(P(c), Shared::Allocate, {(i64)hint, (i64)(pages * PAGE), prot, map_flags(f)}); return r < 0 ? 0 : r; }
static int hook_free(void *c, uintptr_t a, size_t pages) { return proc_call(P(c), Shared::Release, {(i64)a, (i64)(pages * PAGE)}) < 0 ? -1 : 0; }
static uintptr_t hook_map_file(void *c, int fd, size_t pages, int prot, uintptr_t hint, size_t page_off, dtape_memory_flags_t f) {
    FileP file = fd_get(fd); if (!file) return 0;
    Wire w = file_out(P(c), file); std::string path = w.path;
    i64 r = proc_call(P(c), Shared::Map, {(i64)hint, (i64)(pages * PAGE), prot, M_SHARED | map_flags(f), (i64)(page_off * PAGE), (i64)w.handle, (i64)w.size, (i64)(w.id ? w.id : 0)}, nullptr, &path);
    return r < 0 ? 0 : r;
}
static int hook_open_mapped(void *c, u64, u64 ino, bool, u64 *size) {
    if (!ino) return -1;        // a mapped file has no number here: the entry gets a copy of its pages. Every other one that has none would be found instead
    { std::lock_guard g(objects_lock); auto i = objects.find(ino); FileP f = i == objects.end() ? nullptr : i->second.lock(); if (f) { *size = f->size; return fd_put(f, true, 4096); } }
    u64 o[8]; if (proc_call(P(c), Shared::Find, {(i64)ino}, o) <= 0) return -1;     // made by the process, and not seen here yet
    Wire w = {}; w.kind = File::Mem; w.flags = 2; w.handle = o[0]; w.size = o[1]; w.id = ino; strcpy(w.path, "/memfd:");
    FileP f = file_in(P(c), w); std::lock_guard g(objects_lock); objects[ino] = f; *size = f->size; return fd_put(f, true, 4096);
}
static bool hook_residency(void *c, uintptr_t a, u64 *priv, u64 *shared) { Region r; if (!query(c, a, r)) return false; u64 n = (r.end - r.start) / PAGE; *priv = r.shared ? 0 : n; *shared = r.shared ? n : 0; return true; }
static int hook_protect(void *c, uintptr_t a, size_t pages, int prot, bool keep_exec) { return (int)-proc_call(P(c), Shared::Protect, {(i64)a, (i64)(pages * PAGE), prot, keep_exec}); }
#include <psapi.h>
static bool hook_memory_info(void *ctx, dtape_memory_info_t *m) {
    PROCESS_MEMORY_COUNTERS_EX c = {sizeof c}; K32GetProcessMemoryInfo(P(ctx).process, (PROCESS_MEMORY_COUNTERS *)&c, sizeof c);
    *m = {}; m->page_size = PAGE; m->virtual_size = m->internal_size = m->phys_footprint = c.PrivateUsage; m->resident_size = c.WorkingSetSize;
    m->resident_size_peak = c.PeakWorkingSetSize; m->phys_footprint_peak = c.PeakPagefileUsage; m->region_count = 1; return true;
}
static bool hook_cpu_times(void *ctx, dtape_task_cpu_times_t *c) {
    FILETIME a, b, k = {}, u = {}; GetProcessTimes(P(ctx).process, &a, &b, &k, &u);
    *c = {0, 0, *(u64 *)&u * 100, *(u64 *)&k * 100}; return true;
}
static bool hook_thread_stats(void *c, char *name, size_t n, u64 *user, u64 *sys) {
    auto *k = (KThread *)c; if (n) *name = 0; *user = *sys = 0;
    FILETIME a, b, kt, ut; if (k->mac && GetThreadTimes(k->mac, &a, &b, &kt, &ut)) *user = *(u64 *)&ut * 100, *sys = *(u64 *)&kt * 100;
    return true;
}
static dtape_thread_t *find_thread(u64 id, bool retain) { std::lock_guard g(list_lock); auto i = list.find((u32)id); if (i == list.end()) return nullptr; if (retain) dtape_thread_retain(i->second->d); return i->second->d; }
static dtape_task_t *take(ProcP p, bool retain) { dtape_task_t *t = p ? p->task : nullptr; if (t && retain) dtape_task_retain(t); return t; }

static dtape_hooks_t hooks() {
    dtape_hooks_t h = {};
    h.current_task = [] { return cur ? cur->p->task : nullptr; };
    h.current_thread = [] { return cur ? cur->d : nullptr; };
    h.timer_arm = hook_timer_arm;
    h.log = [](dtape_log_level_t l, const char *m) { if (trace_level || l >= dtape_log_level_error) fprintf(stderr, "xnu: %s\n", m); };
    h.log_enabled = [](dtape_log_level_t l) { return l >= (trace_level > 1 ? dtape_log_level_debug : trace_level ? dtape_log_level_info : dtape_log_level_error); };
    h.get_load_info = [](dtape_load_info_t *l) { l->task_count = proc_list().size(); std::lock_guard g(list_lock); l->thread_count = list.size(); };
    h.thread_suspend = hook_suspend; h.thread_resume = hook_resume; h.thread_terminate = hook_terminate;
    h.thread_create_kernel = [] { return kernel_thread()->d; }; h.thread_setup = hook_setup;
    h.thread_set_pending_signal = [](void *c, int s) { ((KThread *)c)->signal = s; };
    h.thread_set_pending_call_override = [](void *, bool) {};
    h.thread_lookup = [](int id, bool, bool retain) { return find_thread(id, retain); };
    h.thread_lookup_eternal = [](dtape_eternal_id_t id, bool retain) { return find_thread(id, retain); };
    h.thread_get_state = [](void *c) { return ((KThread *)c)->suspended ? dtape_thread_state_interruptible : dtape_thread_state_running; };
    h.thread_get_stats = hook_thread_stats;
    h.thread_send_signal = [](void *c, int s) { auto *k = (KThread *)c; return k->slot ? (int)proc_call(*k->p, Shared::Signal, {(i64)k->id, s}) : -3; };
    h.thread_context_dispose = [](void *c) { auto *k = (KThread *)c; if (k == cur) k->d = nullptr; else free_thread(k); };
    h.thread_eternal_id = [](void *c) { return c ? (dtape_eternal_id_t)((KThread *)c)->id : 0; };
    h.thread_set_hw_breakpoints = [](void *, const dtape_hw_breakpoint_t *) { return -95; };
    h.current_thread_interrupt_disable = h.current_thread_interrupt_enable = [] {};
    h.current_thread_syscall_return = hook_syscall_return;
    h.current_thread_set_bsd_retval = [](u32 r) { cur->bsd_result = r; };
    h.current_thread_take_s2c_interrupted = [] { return false; };
    h.current_thread_take_stale_mapping = [](size_t) -> uintptr_t { return 0; };
    h.task_read_memory = hook_read; h.task_write_memory = hook_write;
    h.task_lookup = [](int id, bool, bool retain) { return take(id ? proc_find(id) : kernel_proc, retain); };
    h.task_lookup_eternal = [](dtape_eternal_id_t id, bool retain) -> dtape_task_t * { if (id == 1) return take(kernel_proc, retain); for (auto &p : proc_list()) if (p->serial == id) return take(p, retain); return nullptr; };
    h.task_list = [](dtape_task_t **o, size_t n) -> size_t { size_t i = 0; for (auto &p : proc_list()) if (p->task) { if (i < n) o[i] = take(p, true); i++; } return i; };
    h.task_get_memory_info = hook_memory_info; h.task_get_cpu_times = hook_cpu_times;
    h.task_get_event_counts = [](void *, dtape_task_event_counts_t *e) { *e = {}; return true; };
    h.task_get_memory_region_info = hook_region; h.task_allocate_pages = hook_allocate; h.task_free_pages = hook_free; h.task_map_file = hook_map_file;
    h.fd_identity = hook_fd_identity; h.task_open_mapped_file = hook_open_mapped; h.task_get_next_region = hook_next_region;
    h.task_get_region_residency = hook_residency; h.task_change_protection = hook_protect;
    h.task_sync_memory = [](void *, uintptr_t, size_t, int) { return true; };
    h.task_context_dispose = [](void *c, dtape_task_t *t) { ProcP last; if (P(c).task == t) { P(c).task = nullptr; last.swap(P(c).self); } };
    h.task_eternal_id = [](void *c) -> dtape_eternal_id_t { return c ? P(c).serial : 1; };
    h.task_port_allowed = [](void *who, void *whose, dtape_task_port_flavor_t f) { bool ok = !P(who).box || who == whose || f == dtape_task_port_flavor_name; if (!ok) box_refused(P(who), "task port of", P(whose).path); return ok; };      // the port to a program is all power over it
    h.sq_futex_wake = [](void *, int) {}; h.sq_region_release = [](void *, size_t, void *, size_t) {};
    return h;
}

void mach_init() {
    static dtape_hooks_t h = hooks();
    timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    dtape_message_filter = hook_message; dtape_init(&h);
    kernel_proc->serial = 1; kernel_proc->process = GetCurrentProcess(); kernel_proc->task = dtape_task_create(nullptr, 0, kernel_proc.get(), ARCH);
    // The rest has to run on a kernel thread.
    HANDLE w = CreateThread(0, 0, [](void *) -> DWORD { run_kernel(mach_adopt(), [] { dtape_init_in_thread(); return 0; }); return 0; }, 0, 0, 0);
    WaitForSingleObject(w, INFINITE); CloseHandle(w);
    CloseHandle(CreateThread(0, 0, timer_main, 0, 0, 0));
}

// ---- tasks and their threads ----
void mach_task_new(Proc &p, Proc *from) {               // a task inherits its parent's special ports, or those of the program it replaces
    int uid, gid; mach_run([&] {
        p.task = dtape_task_create(from ? from->task : nullptr, p.pid, &p, ARCH);
        if (p.top && p.pid != 1 && (from || p.late)) dtape_task_uidgid(p.task, 501, 20, &uid, &gid);       // a program of the user's, not a service
        if (p.ports) { dtape_spawn_port_actions_apply(p.task, p.ports); dtape_spawn_port_actions_destroy(p.ports); p.ports = nullptr; }
    });
}
void mach_task_late(Proc &p, Proc &from) { int uid, gid; mach_run([&] { dtape_task_inherit_late(p.task, from.task); dtape_task_uidgid(p.task, 501, 20, &uid, &gid); }); }
void mach_task_end(Proc &p) { mach_run([&] { dtape_task_t *t = p.task; dtape_task_dying(t); dtape_task_release(t); }); }
int mach_ports_prepare(Proc &p, u64 names, u32 bootstrap, u32 registered) {
    std::vector<u32> n(bootstrap + registered); if (!proc_copy(*cur->p, names, n.data(), n.size() * 4, false)) return -E_FAULT;
    int r = 0; mach_run([&] { r = dtape_spawn_port_actions_prepare(n.data(), bootstrap, registered, &p.ports); }); return r;
}
void mach_loaded(Proc &p, u64 dyld_info, u64 size) { mach_run([&] { dtape_task_set_dyld_info(p.task, dyld_info, size); dtape_task_set_executable_path(p.task, p.path.c_str()); dtape_task_set_executable_uuid(p.task, p.uuid);
    int uid, gid; if (!p.path.compare(0, 14, "/Applications/")) dtape_task_uidgid(p.task, 501, 20, &uid, &gid); }); }      // an app's helper is the user's too, though launchd starts it

HANDLE mach_thread_new(Proc &p, Slot *s) {
    auto *k = new KThread; k->p = &p; k->slot = s; k->t = thread_new(); k->id = k->t->tid = s->tid; cur = k;
    auto take = [&](u64 h) { HANDLE o = 0; DuplicateHandle(p.process, (HANDLE)h, GetCurrentProcess(), &o, 0, FALSE, DUPLICATE_SAME_ACCESS); return o; };
    k->ask = take(s->ask); k->mac = take(s->thread); CloseHandle(k->t->wake); k->t->wake = take(s->wake); k->t->interrupt = &s->interrupt;
    k->d = dtape_thread_create(p.task, k->id, k);
    { std::lock_guard g(list_lock); list[k->id] = k; }
    std::lock_guard g(p.lock); p.threads.push_back(k); return k->ask;
}
void mach_thread_end() {
    KThread *k = cur; Thread *t = k->t; Proc *p = k->p;
    if (k->slot) { std::lock_guard g(list_lock); if (auto i = list.find(k->id); i != list.end() && i->second == k) list.erase(i); }
    if (k->slot) dtape_thread_entering(k->d);
    run_kernel(k, [&] { dtape_thread_dying(k->d); return 0; });
    dtape_thread_exiting(k->d);
    dtape_thread_t *d = k->d;
    run_kernel(k, [&] { dtape_thread_release(d); return 0; });      // usually the last reference: clears k->d
    if (k->slot) { std::lock_guard g(p->lock); std::erase(p->threads, k); }
    k->slot = nullptr; k->p = kernel_proc.get(); k->t = nullptr; cur = nullptr;
    if (!k->d) free_thread(k);
    thread_free(t);
}
void mach_wake_all(Proc &p) { std::lock_guard g(p.lock); for (KThread *k : p.threads) { k->slot->interrupt = 1; SetEvent(k->t->wake); SetEvent(k->ask); } }
u32 mach_thread_port() { u32 r = 0; mach_run([&] { r = dtape_thread_self_trap(); }); return r; }

// ---- kqueue channels: how kevent() watches a port or a process ----
// libkqueue holds a socket. We say "something happened" on it; it asks for the event, and we answer with the message.
// (It also offers to have events sent without asking, "arm"; we do not use that, which the protocol allows.)
enum { Notification = 1, Modify, Read, ProcModify, ProcRead, Arm, Event, Detach, ReadStack };
struct PortChannel {
    struct Request { u32 number; int pid, tid, pad; u64 buffer, size, flags; };
    struct What { u64 ident; int16_t filter; u16 flags; int qos; u64 udata; u32 fflags, xflags; i64 data; u64 ext[4]; };
    struct Reply { u32 number; int code; What w; };
    struct Sent { u32 number; int code; u32 kind, sequence, more, pad; What w; };
    File *file = nullptr; dtape_kqchan_mach_port *d = nullptr; bool may_notify = true; std::atomic<bool> own_buffer{true};
    static void notify(void *p) {                       // called by XNU code, from any thread
        auto *c = (PortChannel *)p; IoLock g; if (!c->file || !c->may_notify) return;
        c->may_notify = false; u32 msg[3] = {Notification, 0, 0}; io_push(*c->file, msg, sizeof msg);
    }
    ~PortChannel() { if (d) mach_run([&] { dtape_kqchan_mach_port_destroy(d); }); }
    // From now on it may notify again. A port set has a thread that says "something happened" once and waits until that is read: if there is nothing to tell any more it must go on, or no later message is told.
    void settle() { { IoLock g; may_notify = true; } if (dtape_kqchan_mach_port_has_events(d)) notify(this); else dtape_kqchan_mach_port_told(d); }
    void send(const void *p, size_t n) { IoLock g; if (file) io_push(*file, p, n); }
    // A message that is to be received into the area the caller of kevent() brings along (0x2: MACH_RCV_MSG) needs a question that names it.
    void options(u64 size, u64 flags) { own_buffer = !(flags & 2) || size; }
    void handle(const u8 *msg) {
        auto &q = *(const Request *)msg; Reply r = {q.number, 0}; bool again = false;
        if (q.number == Modify) { options(q.size, q.flags); dtape_kqchan_mach_port_modify(d, q.buffer, q.size, q.flags); send(&r, 8); if (dtape_kqchan_mach_port_has_events(d)) notify(this); }
        else if (q.number == Read || q.number == ReadStack) {
            bool got = dtape_kqchan_mach_port_fill(d, cur->d, &r, q.buffer, q.size, q.number == ReadStack);
            r.number = q.number; r.code = got ? 0 : 0xdead; again = !got || !(r.w.flags & 0x200);     // 0x200: EV_VANISHED, the last event
            send(&r, sizeof r); if (again) settle();
        } else if (q.number == Detach) { { IoLock g; may_notify = false; } send(&r, 8); }
    }
    // Takes back "something happened", if that is all there is to read.
    bool take_back() {
        IoLock g; if (!file || file->in->packets.size() != 1 || *(const u32 *)file->in->packets.front().data.data() != Notification) return false;
        file->in->bytes = 0; file->in->packets.pop_front(); io_publish(*file, false); return true;
    }
    // libkqueue looks what we said. "Something happened" would make it ask what (three more trips), so it is told at once.
    i64 look(void *to, u64 room) {
        if (room < sizeof(Sent) || !own_buffer || !take_back()) return 0;
        Reply r = {}; bool got = dtape_kqchan_mach_port_fill(d, cur->d, &r, 0, 0, false), again = !got || !(r.w.flags & 0x200);
        if (again) settle();
        if (!got) return -E_AGAIN; *(Sent *)to = {Event, 0, 1, 0, 0, 0, r.w}; return sizeof(Sent);
    }
    // The port's messages were received without us: nobody has to be woken for them any more.
    void received() {
        if (dtape_kqchan_mach_port_has_events(d) || !take_back()) return;
        settle();
    }
};
static_assert(sizeof(PortChannel::Reply) == 80 && sizeof(PortChannel::Sent) == 96);
static std::multimap<std::pair<Proc *, u32>, std::weak_ptr<PortChannel>> port_channels; static Lock port_channels_lock;      // by the port's name in the process
static const bool long_way = GetEnvironmentVariableA("CIDER_PORT_NOTICES", 0, 0) != 0;       // for comparison: every event is asked for
static FileP port_channel_open(const rpc_kqchan_mach_port_open::Call &c) {
    auto p = std::make_shared<PortChannel>(); FileP f = io_channel(); p->file = f.get(); p->options(c.receive_buffer_size, c.saved_filter_flags);
    p->d = dtape_kqchan_mach_port_create(cur->p->task, c.port_name, c.receive_buffer, c.receive_buffer_size, c.saved_filter_flags, PortChannel::notify, p.get());
    if (!p->d) return nullptr;
    auto key = std::make_pair(cur->p, c.port_name);
    if (!long_way) {
        f->look = [p](void *to, u64 room) { i64 n = 0; mach_run([&] { n = p->look(to, room); }); return n; };
        AcquireSRWLockExclusive(&port_channels_lock); port_channels.insert({key, p}); ReleaseSRWLockExclusive(&port_channels_lock);
    }
    f->on_message = [p](Thread *, const u8 *m, size_t n) { alignas(8) u8 b[64] = {}; memcpy(b, m, std::min(n, sizeof b)); mach_run([&] { p->handle(b); }); };
    f->on_close = [p, key] {
        AcquireSRWLockExclusive(&port_channels_lock); auto r = port_channels.equal_range(key); for (auto i = r.first; i != r.second;) i = i->second.lock().get() == p.get() ? port_channels.erase(i) : std::next(i); ReleaseSRWLockExclusive(&port_channels_lock);
        { IoLock g; p->file = nullptr; } mach_run([&] { dtape_kqchan_mach_port_disable_notifications(p->d); });
    };
    if (dtape_kqchan_mach_port_has_events(p->d)) PortChannel::notify(p.get());
    return f;
}
static void port_received(Proc *p, u32 port) {
    std::shared_ptr<PortChannel> c[4]; int n = 0;
    AcquireSRWLockShared(&port_channels_lock); auto r = port_channels.equal_range({p, port}); for (auto i = r.first; i != r.second && n < 4; ++i) if ((c[n] = i->second.lock())) n++; ReleaseSRWLockShared(&port_channels_lock);
    if (n) mach_run([&] { for (int i = 0; i < n; i++) c[i]->received(); });
}
// A process is watched by number, so that the watch survives when it runs another program. IoLock.
struct ProcChannel { File *file; u32 flags; std::deque<std::pair<u32, i64>> events; bool may_notify = true; };
static std::multimap<int, ProcChannel *> watchers;
static void proc_notify(ProcChannel &c) { if (c.events.empty() || !c.may_notify) return; c.may_notify = false; u32 msg[3] = {Notification, 0, 0}; io_push(*c.file, msg, sizeof msg); }
void mach_proc_event(int pid, u32 what, i64 data) {
    IoLock g; auto r = watchers.equal_range(pid);
    for (auto i = r.first; i != r.second; ++i) if (what == NOTE_EXIT_ || i->second->flags & what) { i->second->events.push_back({what, data}); proc_notify(*i->second); }
}
static FileP proc_channel_open(int pid, u32 flags) {
    if (!proc_find(pid)) return nullptr;
    FileP f = io_channel(); auto *c = new ProcChannel{f.get(), flags};
    { IoLock g; watchers.insert({pid, c}); }
    f->on_message = [c](Thread *, const u8 *m, size_t) {
        IoLock g; struct { u32 number; int code; u32 fflags; i64 data; } r = {*(u32 *)m, 0};
        if (r.number == ProcModify) { c->flags = ((u32 *)m)[4]; io_push(*c->file, &r, 8); }
        else if (r.number == ProcRead) {
            for (;;) {
                if (c->events.empty()) { r.code = 0xdead; break; }
                auto e = c->events.front(); c->events.pop_front(); r.fflags = e.first & c->flags; r.data = e.second; if (r.fflags) break;
            }
            io_push(*c->file, &r, sizeof r); c->may_notify = true;
        }
        proc_notify(*c);
    };
    f->on_close = [c] { IoLock g; std::erase_if(watchers, [&](auto &w) { return w.second == c; }); delete c; };
    return f;
}

// ---- answering libsystem_kernel ----
static const char *rpc_name(u32 n) {
    switch (n) {
#define X(name) case rpc_##name::N: return #name;
    RPC_ALL(X)
#undef X
    }
    return "?";
}
// An id for this computer that does not give away Windows' own one.
static void computer_uuid(u8 *out) {
    char id[64] = {}; DWORD n = sizeof id; RegGetValueA(HKEY_LOCAL_MACHINE, "SOFTWARE\\Microsoft\\Cryptography", "MachineGuid", RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY, 0, id, &n);
    std::string s = std::string("cider ") + id; u8 hash[32]; BCryptHash(BCRYPT_SHA256_ALG_HANDLE, 0, 0, (u8 *)s.data(), (ULONG)s.size(), hash, 32);
    memcpy(out, hash, 16); out[6] = out[6] & 15 | 0x80; out[8] = out[8] & 63 | 0x80;
}
static KThread *thread_of_port(u32 port) { dtape_thread_t *d = dtape_thread_for_port(port); return d ? (KThread *)dtape_thread_context(d) : nullptr; }

// Fills in the reply after its header and returns its code. In kernel context.
static int answer(KThread *k, const u8 *msg, u8 *reply, size_t &size, const std::vector<int> &fds, std::vector<FileP> &reply_fds) {
    auto *h = (const RpcCallHeader *)msg; int code = 0; Proc &me = *k->p; dtape_task_t *task = me.task;
    auto fd = [&] { return fds.empty() ? -1 : fds[0]; };        // whoever gets it closes it
    auto other = [&](int pid) -> ProcP { ProcP p = proc_find(pid); if (!p || !p->task) { code = 3; return nullptr; } return p; };       // not negated: the caller expects that
    if (me.sealed) switch (h->number) {                 // settings of the whole system, and what others go by when they ask who this is
    case rpc_set_system_config::N: case rpc_set_platform_identity::N: case rpc_set_executable_path::N: case rpc_set_process_responsibility::N: case rpc_file_ref_register::N: case rpc_kernel_control_open::N: box_refused(me, "call", rpc_name(h->number)); size = 8; return -E_PERM;
    }
    auto put_n = [&](u64 at, const void *p, size_t n) { if (!proc_copy(me, at, (void *)p, n, true)) code = -E_FAULT; };
#define ON(name) case rpc_##name::N: { auto &c = *(const rpc_##name::Call *)msg; auto &r = *(rpc_##name::Reply *)reply; size = sizeof r; (void)c; (void)r;
#define END } break;
static std::string settings[2];                         // from Darling's prefsd: its system configuration and platform identity
#define OK(name) case rpc_##name::N: size = sizeof(rpc_##name::Reply); break;
    switch (h->number) {
    ON(vchroot_path) if (c.buffer_size) put_n(c.buffer, "", 1); r.length = 0; END      // our "/" already is the Mac root
    ON(mldr_path) if (c.buffer_size > 5) put_n(c.buffer, "/mldr", 6); r.length = 5; END    // sys_execve() starts this "loader"; see client.cpp
    ON(kprintf) if (trace_level) trace("[program] %s", get_text(me, c.string, c.string_length).c_str()); END
    ON(uidgid) bool keep = me.sealed; dtape_task_uidgid(task, keep ? -1 : c.new_uid, keep ? -1 : c.new_gid, &r.old_uid, &r.old_gid); END
    ON(process_uidgid) if (ProcP p = other(c.pid)) dtape_task_uidgid(p->task, -1, -1, &r.uid, &r.gid); END
    ON(groups) r.old_group_count = 0; END
    ON(task_self_trap) r.port_name = dtape_task_self_trap(); END
    ON(host_self_trap) r.port_name = dtape_host_self_trap(); END
    ON(thread_self_trap) r.port_name = dtape_thread_self_trap(); END
    ON(mach_reply_port) r.port_name = dtape_mach_reply_port(); END
    ON(thread_get_special_reply_port) r.port_name = dtape_thread_get_special_reply_port(); END
    ON(mk_timer_create) r.port_name = dtape_mk_timer_create(); END
    ON(set_thread_handles) dtape_thread_set_handles(k->d, c.pthread_handle, c.dispatch_qaddr); k->cancel_flag = c.cancel_marked_addr; END
    ON(set_dyld_info) dtape_task_set_dyld_info(task, c.address, c.length); END
    ON(set_executable_path) me.path = get_text(me, c.buffer, c.buffer_size); dtape_task_set_executable_path(task, me.path.c_str()); END
    ON(set_executable_uuid) proc_copy(me, c.uuid, me.uuid, 16, false); dtape_task_set_executable_uuid(task, me.uuid); END
    ON(get_executable_uuid) if (ProcP p = other(c.pid)) put_n(c.uuid, p->uuid, 16); END
    ON(get_executable_path) if (ProcP p = other(c.pid)) { put_n(c.buffer, p->path.c_str(), std::min<u64>(p->path.size() + 1, c.buffer_size)); r.length = p->path.size(); } END
    ON(get_executable_platform) u32 one = 1; if (other(c.pid)) put_n(c.platform, &one, 4); END
    ON(get_process_unique_identifiers) if (ProcP p = other(c.pid)) { put_n(c.uuid, p->uuid, 16); dtape_task_get_proc_identifiers(p->task, &r.unique_id, &r.parent_unique_id, &r.pid_version); } else code = -3; END
    ON(get_process_responsibility) r.responsible_pid = c.pid; END
    ON(host_pid) r.host_pid = h->pid; END
    ON(tid_for_thread) KThread *o = thread_of_port(c.thread); if (o) r.tid = o->id; else code = 3; END
    ON(pthread_kill) KThread *o = thread_of_port(c.thread_port); if (o && o->slot) proc_call(*o->p, Shared::Signal, {(i64)o->id, c.signal}); else code = -3; END
    ON(pthread_canceled) code = -dtape_thread_pthread_canceled(k->d, c.action); END
    ON(pthread_testcancel) if (!dtape_thread_pthread_testcancel(k->d)) code = -E_INVAL; END
    ON(pthread_markcancel)
        KThread *o = thread_of_port(c.thread_port); bool interrupt = false;
        if (!o) code = -3;
        else if (dtape_thread_pthread_markcancel(o->d, &interrupt)) { if (o->cancel_flag) put(*o->p, o->cancel_flag, (u8)1); if (interrupt && o != k && o->slot) proc_call(*o->p, Shared::Signal, {(i64)o->id, 34}); }
    END
    ON(sigprocess)
        dtape_thread_load_state_from_user(k->d, h->arch, c.thread_state, c.float_state);
        dtape_exception_state_t e = {c.exception_fault_address, c.exception_trapno, c.exception_err};
        dtape_thread_set_exception_state(k->d, c.has_exception_state ? &e : nullptr);
        k->signal = 0; dtape_thread_process_signal(k->d, c.bsd_signal_number, c.linux_signal_number, c.code, c.signal_address);
        dtape_thread_wait_while_user_suspended(k->d);
        dtape_thread_save_state_to_user(k->d, h->arch, c.thread_state, c.float_state);
        r.new_bsd_signal_number = k->signal;
    END
    ON(thread_suspended)
        dtape_thread_load_state_from_user(k->d, h->arch, c.thread_state, c.float_state); dtape_thread_wait_while_user_suspended(k->d);
        dtape_thread_save_state_to_user(k->d, h->arch, c.thread_state, c.float_state);
    END
    ON(interrupt_enter) dtape_thread_sigexc_enter(k->d, c.transparent); dtape_thread_sigexc_enter2(k->d); END
    ON(interrupt_exit) dtape_thread_sigexc_exit(k->d); END
    ON(task_is_64_bit) r.is_64_bit = true; END
    ON(set_system_config) settings[0] = get_text(me, c.config, c.config_size); END
    ON(set_platform_identity) auto &id = settings[1] = get_text(me, c.identity, c.identity_size);
        if (id.size() >= 48 && std::all_of(&id[32], &id[32] + 16, [](char x) { return !x; })) computer_uuid((u8 *)&id[32]); END      // sent without the computer's UUID
    ON(get_system_config) if (settings[0].size() == c.config_size) put_n(c.config, settings[0].data(), c.config_size); else { std::vector<u32> o(std::min<u64>(c.config_size, 65536) / 4 + 5); o[0] = 1; o[1] = (u32)c.config_size; o[4] = dtape_csr_default_config(); put_n(c.config, o.data(), std::min<u64>(c.config_size, 65536)); } END
    ON(get_platform_identity)
        if (settings[1].size() == c.identity_size) { put_n(c.identity, settings[1].data(), c.identity_size); return code; }
        std::vector<u8> b(std::max<u64>(1024, std::min<u64>(c.identity_size, 65536))); u8 *o = b.data(); ((u32 *)o)[0] = 2; ((u32 *)o)[1] = (u32)c.identity_size;
        MEMORYSTATUSEX m = {sizeof m}; GlobalMemoryStatusEx(&m); ((u64 *)o)[3] = m.ullTotalPhys; computer_uuid(o + 32);
        strcpy((char *)o + 88, "MacBookPro16,1"); strcpy((char *)o + 152, "MacBookPro16,1");   // model, product_name
        put_n(c.identity, o, std::min<u64>(c.identity_size, b.size()));
    END
    ON(cs_get_state) std::vector<u32> o(std::min<u64>(c.state_size, 4096) / 4 + 3); o[0] = 1; o[1] = (u32)c.state_size; o[2] = 1; put_n(c.state, o.data(), std::min<u64>(c.state_size, 4096)); END      // "unsigned"
    ON(fileport_makeport) int e = fd() < 0 ? 1 : dtape_fileport_makeport(task, fd(), &r.port_name); code = e == 0 ? 0 : e == 1 ? -E_INVAL : -E_AGAIN; END
    ON(fileport_makefd) int n = -1, e = dtape_fileport_makefd(task, c.port_name, &n); code = e == 0 ? 0 : e == 1 ? -E_INVAL : -E_AGAIN; if (!e) { reply_fds.push_back(fd_get(n)); fd_close(n); } r.fd = 0; END    // the reply holds an index into the descriptors sent along
    ON(register_shared_memory) code = fd() < 0 ? -E_BADF : -dtape_task_register_shared_memory(task, fd(), c.address, c.size); END
    ON(unregister_shared_memory) code = -dtape_task_unregister_shared_memory(task, c.address, c.size); END
    ON(iosurface_retain) code = surface_retain(me.pid, fd() < 0 ? nullptr : fd_get(fd()), c.id_hint, c.flags & 1, r.surface_id); END
    ON(iosurface_release) code = surface_release(me.pid, c.surface_id); END
    ON(iosurface_lookup) if (FileP f = surface_find(me.pid, c.surface_id); f && !(me.sealed && !surface_held(me.pid, c.surface_id))) reply_fds.push_back(f); else code = -E_NOENT; r.memory_fd = 0; END
    ON(iosurface_create_port) FileP f = fd() < 0 ? nullptr : surface_find(me.pid, c.surface_id, fd_get(fd())); int e = f ? dtape_fileport_makeport(task, fd(), &r.port_name) : 1; if (!f) for (int n : fds) fd_close(n); code = !e ? 0 : f ? -E_AGAIN : -E_NOENT; END
    ON(iosurface_get_state) bool global = false; r.memory_users = r.holders = surface_holders(me.pid, c.surface_id, global); r.flags = global; if (!r.holders) code = -E_NOENT; END
    OK(iosurface_set_usage) OK(iosurface_port_use_count)
    case rpc_iosurface_copy_gpu_buffer::N: code = -E_NOENT; size = sizeof(rpc_iosurface_copy_gpu_buffer::Reply); break;
    ON(file_ref_register) std::string p = get_text(me, c.path, c.path_length); std::lock_guard g(file_refs_lock); file_refs[{c.device, c.inode}] = p; END
    ON(file_ref_path)
        std::string p; { std::lock_guard g(file_refs_lock); auto i = file_refs.find({c.device, c.inode}); if (i == file_refs.end()) code = -E_NOENT; else p = i->second; }
        if (!code) { r.length = p.size(); if (r.length >= c.buffer_size) code = -E_NAMETOOLONG; else put_n(c.buffer, p.c_str(), p.size() + 1); }
    END
    ON(console_open) reply_fds.push_back(std_file(STD_ERROR_HANDLE)); r.console_fd = 0; END      // our messages go there too
    ON(kqchan_mach_port_open) if (FileP f = port_channel_open(c)) reply_fds.push_back(f); else code = -3; r.socket_fd = 0; END
    ON(kqchan_proc_open) if (FileP f = proc_channel_open(c.pid, c.flags)) reply_fds.push_back(f); else code = -3; r.socket_fd = 0; END
    ON(cs_verify_image) r.status = 1; r.library_validation_ok = true; END      // "unsigned", and that is fine
    OK(cs_mark_sandboxed) OK(checkin) OK(fork_wait_for_child) OK(checkout) OK(wait_system_config) OK(started_suspended) OK(stopped_at_start) OK(get_tracer) OK(stop_after_exec) OK(set_executable_platform) OK(spawn_exec_checkout) OK(spawn_exec_cancel) OK(spawn_ports_cancel) OK(cs_has_launch_requirement)
    case rpc_mach_sq_attach::N: code = -E_NOSYS; size = sizeof(rpc_mach_sq_attach::Reply); break;    // a speed-up the client can do without
    default:
        code = -E_NOSYS; size = 0;
        static std::atomic<u8> said[256];
        if (!said[h->number & 255].exchange(1)) fprintf(stderr, "ciderserver: [gap] server call %s is not implemented (%s)\n", rpc_name(h->number), me.path.c_str());
    }
    return code;
}

void mach_serve(Slot &s, const std::vector<FileP> &files, std::vector<FileP> &reply_fds) {
    alignas(16) u8 msg[512]; memcpy(msg, s.in, sizeof msg); auto *h = (const RpcCallHeader *)msg; KThread *k = cur;     // copied: the process could change it meanwhile
    std::vector<int> fds; for (auto &f : files) fds.push_back(fd_put(f, true, 4096));
    if (trace_level) {
        auto *m = (const rpc_mach_msg_overwrite::Call *)msg; u32 w[6] = {};      // a Mach message header: bits, size, to, reply to, voucher, id
        if (h->number == rpc_mach_msg_overwrite::N) { if (m->send_size) get(*k->p, m->msg, w); trace("%5d mach_msg option %x send %u receive %u from %x timeout %u: bits %x to %x reply %x id %d\n", k->id, m->option, m->send_size, m->rcv_size, m->rcv_name, m->timeout, w[0], w[2], w[3], w[5]); }
        else trace("%5d rpc %s ...\n", k->id, rpc_name(h->number));
    }
    if (k->p->late && h->number == rpc_mach_msg_overwrite::N) {              // what dyld asks about itself needs no service; the way to them all is one of the task's or the machine's ports
        auto *m = (const rpc_mach_msg_overwrite::Call *)msg; u32 w[6] = {}; if (m->send_size) get(*k->p, m->msg, w);
        bool about_itself = m->option == 3 && (w[5] == 200 || w[5] == 206 || w[5] == 3418); if (!about_itself) wait_for_system(*k->p);       // host_info, host_get_clock_service, semaphore_create
    }
    alignas(16) u8 reply[256] = {}; size_t size = 0; bool trap = false;
    auto *rh = (RpcReplyHeader *)reply;
    dtape_thread_entering(k->d);
    k->bsd_result = 0; k->result = 0;
    int code = run_kernel(k, [&] { int c = 0; trap = true; if (rpc_trap(msg, c, &k->bsd_result)) return c; trap = false; return answer(k, msg, reply, size, fds, reply_fds); });
    if (trap) { *(u32 *)(rh + 1) = k->bsd_result; size = rpc_reply_size(h->number); }
    else if (!size) size = rpc_reply_size(h->number);
    dtape_thread_returning_to_user(k->d);
    dtape_thread_exiting(k->d);
    if (!code && (h->number == rpc_mach_msg_overwrite::N || h->number == rpc_mach_msg_overwrite_aux::N)) {
        auto *m = (const rpc_mach_msg_overwrite::Call *)msg; if (m->option & 2) port_received(k->p, m->rcv_name);       // the same fields come first in both
    }
    rh->number = h->number; rh->code = code;
    memcpy(s.out, reply, sizeof reply); s.out_size = (u32)size;
    // A fileport and registered memory keep their descriptor, every other request is done with it.
    if (h->number != rpc_fileport_makeport::N && h->number != rpc_register_shared_memory::N && h->number != rpc_iosurface_create_port::N) for (int f : fds) fd_close(f);
    if (trace_level) trace("%5d rpc %s = %x, %x\n", k->id, rpc_name(h->number), code, *(u32 *)(rh + 1));
}
