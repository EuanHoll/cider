// Threads, the boundary's C++ side, futexes, signals, and the table of functions ("elf_calls") that
// Darling's libsystem_kernel calls in its loader.
#include "share.h"
#include "window.h"
extern u32 box_kind; bool win_folder(const std::wstring &w); bool win_remove(const std::wstring &w, bool folder);     // files.cpp

extern "C" u64 realtime_offset;
// ---- code stubs below 4 GiB (Mac programs never map anything there) ----
static u8 *stub_page; static size_t stub_used; static Lock stub_lock;
constexpr size_t STUB_AREA = 16 << 20;
void stubs_init() {
    for (u64 at = 0x10000000; at < 0xf0000000 && !stub_page; at += 0x1000000)
        stub_page = (u8 *)VirtualAlloc((void *)at, STUB_AREA, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    if (!stub_page) die("no free memory below 4 GiB for code stubs");
}
u8 *stub_alloc(const std::vector<u8> &code) {
    std::lock_guard g(stub_lock);
    if (stub_used + code.size() > STUB_AREA) die("out of stub memory");
    u8 *p = stub_page + stub_used; stub_used = (stub_used + code.size() + 15) & ~15ull;
    memcpy(p, code.data(), code.size());
    return p;
}

struct Action { u64 handler, flags, restorer, mask; };
static Action actions[65];

static u8 *callback_done;
void threads_init(u64 ignored) {
    for (int s = 1; s < 65; s++) if (ignored >> (s - 1) & 1) actions[s].handler = 1;
    std::vector<u8> s = {0x48, 0x89, 0xc7, 0xb8, 0, 0, 0, 0x7f, 0x49, 0xbb};     // mov rdi, rax; mov eax, NR_CALLBACK_DONE; mov r11, ...
    for (int i = 0; i < 8; i++) s.push_back((u8)((u64)host_entry >> i * 8));
    s.insert(s.end(), {0x41, 0xff, 0xe3});
    callback_done = stub_alloc(s);
}

// Calls a Mac function from inside a system call.
u64 call_mac(u64 fn, u64 a, u64 b, u64 c, u64 d) {
    Thread *t = self();
    struct Saved { u64 r[17]; __m128 x[6]; } saved;      // rax .. carry and xmm of the call we are in
    memcpy(saved.r, &t->rax, sizeof saved.r); memcpy(saved.x, t->xmm, sizeof saved.x);
    t->rsp = ((t->rsp - 256) & ~15ull) - 8;             // below the red zone; aligned as after a call
    *(u64 *)t->rsp = (u64)callback_done;
    t->rip = fn; t->rdi = a; t->rsi = b; t->rdx = c; t->rax = 0;
    u64 rcx_arg = d; (void)rcx_arg;                     // a 4th argument would need rcx, which carries rip; none is needed so far
    t->in_host = false; enter_mac(t);
    u64 result = t->rdi;
    memcpy(&t->rax, saved.r, sizeof saved.r); memcpy(t->xmm, saved.x, sizeof saved.x);
    return result;
}

static struct Bucket { Lock lock; Thread *first = nullptr; } futexes[256];
static Bucket &bucket(u64 addr) { return futexes[(addr >> 2) * 0x9E3779B97F4A7C15ull >> 56]; }

static bool futex_remove(Bucket &b, Thread *t) {        // the bucket is locked
    for (Thread **p = &b.first; *p; p = &(*p)->futex_next) if (*p == t) { *p = t->futex_next; t->futex_addr = 0; return true; }
    return false;
}
static i64 futex_wait(Thread *t, u64 addr, u32 val, i64 deadline, u32 bits) {
    Bucket &b = bucket(addr);
    AcquireSRWLockExclusive(&b.lock);
    if (*(volatile u32 *)addr != val) { ReleaseSRWLockExclusive(&b.lock); return -E_AGAIN; }
    t->futex_addr = addr; t->futex_bits = bits; t->futex_next = nullptr;
    Thread **p = &b.first; while (*p) p = &(*p)->futex_next;      // first come, first woken
    *p = t;
    ReleaseSRWLockExclusive(&b.lock);
    for (;;) {
        i64 left = deadline < 0 ? -1 : std::max<i64>(0, deadline - (i64)clock_ns(1));
        bool woken = wait_wake(t, left);
        Bucket &now = bucket(std::atomic_ref(t->futex_addr).load() ? t->futex_addr : addr);   // may have been requeued
        AcquireSRWLockExclusive(&now.lock);
        i64 r = 1;
        if (!t->futex_addr) r = 0;
        else if (interrupted(t)) { futex_remove(now, t); r = -E_INTR; }
        else if (!woken && deadline >= 0) { futex_remove(now, t); r = -E_TIMEDOUT; }
        ReleaseSRWLockExclusive(&now.lock);
        if (r <= 0) return r;
    }
}
static int futex_wake(u64 addr, int n, u32 bits) {
    Bucket &b = bucket(addr); int woken = 0;
    AcquireSRWLockExclusive(&b.lock);
    for (Thread **p = &b.first; *p && woken < n;) {
        Thread *t = *p;
        if (t->futex_addr != addr || !(t->futex_bits & bits)) { p = &t->futex_next; continue; }
        *p = t->futex_next; HANDLE w = t->wake; t->futex_addr = 0; SetEvent(w); woken++;
    }
    ReleaseSRWLockExclusive(&b.lock);
    return woken;
}
static i64 futex(Thread *t, const u64 *a) {
    int op = (int)a[1] & 0x7f; bool realtime = a[1] & 0x100;
    auto deadline = [&](bool absolute) -> i64 {
        if (!a[3]) return -1;
        i64 *ts = (i64 *)a[3], ns = ts[0] * 1000000000 + ts[1];
        return absolute ? ns - (realtime ? (i64)realtime_offset : 0) : (i64)clock_ns(1) + ns;
    };
    switch (op) {
    case 0: return futex_wait(t, a[0], (u32)a[2], deadline(false), ~0u);
    case 9: return futex_wait(t, a[0], (u32)a[2], deadline(true), (u32)a[5]);
    case 1: return futex_wake(a[0], (int)a[2], ~0u);
    case 10: return futex_wake(a[0], (int)a[2], (u32)a[5]);
    case 3: case 4: {                                   // requeue: waking all is allowed, they check again
        if (op == 4 && *(volatile u32 *)a[0] != (u32)a[5]) return -E_AGAIN;
        return futex_wake(a[0], INT_MAX, ~0u);
    }
    case 5: {                                           // FUTEX_WAKE_OP
        u32 o = (u32)a[5]; std::atomic_ref<u32> v(*(u32 *)a[4]); u32 arg = o >> 12 & 0xfff, cmp = o & 0xfff, old = v.load(), n;
        if (o >> 31) arg = 1u << arg;
        do { switch (o >> 28 & 7) { case 0: n = arg; break; case 1: n = old + arg; break; case 2: n = old | arg; break; case 3: n = old & ~arg; break; default: n = old ^ arg; } } while (!v.compare_exchange_weak(old, n));
        int r = futex_wake(a[0], (int)a[2], ~0u); bool c = false;
        switch (o >> 24 & 15) { case 0: c = old == cmp; break; case 1: c = old != cmp; break; case 2: c = (int)old < (int)cmp; break; case 3: c = (int)old <= (int)cmp; break; case 4: c = (int)old > (int)cmp; break; case 5: c = (int)old >= (int)cmp; }
        return c ? r + futex_wake(a[4], (int)a[3], ~0u) : r;
    }
    }
    return -E_NOSYS;
}

// ---- signals: handlers get a Linux x86-64 signal frame ----
struct LinuxContext { u64 flags, link, ss_sp; u32 ss_flags, pad; u64 ss_size; u64 r8, r9, r10, r11, r12, r13, r14, r15, rdi, rsi, rbp, rbx, rdx, rax, rcx, rsp, rip, eflags; u16 cs, gs, fs, ss; u64 err, trapno, oldmask, cr2, fpstate, reserved[8]; u64 sigmask; };
struct Frame { u64 ret; LinuxContext uc; u8 info[128]; u8 pad[8]; };
static_assert(offsetof(LinuxContext, sigmask) == 296);

// A CONTEXT only holds the lower halves of the AVX registers; this one has room for the upper ones as well.
struct FullContext {
    alignas(64) u8 room[4096]; CONTEXT *c = nullptr;
    FullContext() { DWORD n = sizeof room; if (!InitializeContext(room, CONTEXT_FULL | CONTEXT_XSTATE, &c, &n)) die("no room for the registers"); SetXStateFeaturesMask(c, XSTATE_MASK_AVX); }
};
static const void *upper_halves(CONTEXT *c) {           // null: all zero
    DWORD64 mask = 0; DWORD n = 0;
    return (c->ContextFlags & CONTEXT_XSTATE) == CONTEXT_XSTATE && GetXStateFeaturesMask(c, &mask) && mask & XSTATE_MASK_AVX ? LocateXStateFeature(c, XSTATE_AVX, &n) : nullptr;
}

// Points `c` at the handler. false: no handler is installed.
static bool build_frame(Thread *t, CONTEXT *c, int sig, int code, u64 addr, const void *upper) {
    Action &act = actions[sig];
    if (act.handler <= 1) return false;
    u64 sp = c->Rsp - 128;                              // keep the red zone
    if ((act.flags & 0x08000000) && t->altsize && !(sp >= t->altstack && sp < t->altstack + t->altsize)) sp = t->altstack + t->altsize;
    sp = (sp - 832) & ~63ull; u8 *fp = (u8 *)sp;         // the processor's own XSAVE layout
    memcpy(fp, &c->FltSave, 512); memset(fp + 464, 0, 48 + 64); if (upper) memcpy(fp + 576, upper, 256); else memset(fp + 576, 0, 256);
    sp = ((sp - sizeof(Frame)) & ~15ull) - 8;
    Frame *f = (Frame *)sp; memset(f, 0, sizeof *f);
    f->ret = act.restorer;
    LinuxContext &u = f->uc;
    u.ss_sp = t->altstack; u.ss_size = t->altsize; u.ss_flags = t->altsize ? 0 : 2;
    u.r8 = c->R8; u.r9 = c->R9; u.r10 = c->R10; u.r11 = c->R11; u.r12 = c->R12; u.r13 = c->R13; u.r14 = c->R14; u.r15 = c->R15;
    u.rdi = c->Rdi; u.rsi = c->Rsi; u.rbp = c->Rbp; u.rbx = c->Rbx; u.rdx = c->Rdx; u.rax = c->Rax; u.rcx = c->Rcx; u.rsp = c->Rsp; u.rip = c->Rip;
    u.eflags = c->EFlags; u.cs = 0x33; u.ss = 0x2b; u.cr2 = addr; u.fpstate = (u64)fp; u.sigmask = t->sigmask;
    u.trapno = sig == 11 ? 14 : sig == 4 ? 6 : sig == 8 ? 0 : sig == 5 ? 3 : 0; u.err = sig == 11 ? 4 : 0;
    int *i = (int *)f->info; i[0] = sig; i[2] = code; *(u64 *)(f->info + 16) = addr;
    if (code <= 0) { i[4] = my_pid; i[5] = 501; }
    t->sigmask |= act.mask; if (!(act.flags & 0x40000000)) t->sigmask |= 1ull << (sig - 1);
    c->Rip = act.handler; c->Rsp = sp; c->Rdi = sig; c->Rsi = (u64)f->info; c->Rdx = (u64)&f->uc; c->Rax = 0; c->EFlags &= ~0x400;
    if (act.flags & 0x80000000) act.handler = 0;        // SA_RESETHAND
    return true;
}
static bool ignored_by_default(int s) { return s == 17 || s == 18 || s == 23 || s == 28 || (s >= 19 && s <= 22); }

static void to_context(Thread *t, CONTEXT *c) {
    c->ContextFlags = CONTEXT_FULL; RtlCaptureContext(c); c->ContextFlags = CONTEXT_FULL;
    c->Rax = t->rax; c->Rip = c->Rcx = t->rip; c->Rbx = t->rbx; c->Rdx = t->rdx; c->Rsi = t->rsi; c->Rdi = t->rdi; c->Rbp = t->rbp; c->Rsp = t->rsp;
    c->R8 = t->r8; c->R9 = t->r9; c->R10 = t->r10; c->R11 = 0x246; c->R12 = t->r12; c->R13 = t->r13; c->R14 = t->r14; c->R15 = t->r15;
    c->EFlags = 0x246 | (u32)(t->carry & 1); memcpy(&c->Xmm0, t->xmm, sizeof t->xmm);
}
[[noreturn]] static void end_by_signal(int sig) { if (top_level || trace_level || (sig >= 4 && sig <= 11 && sig != 9 && sig != 10)) {
        fprintf(stderr, "cider: process %d ended by signal %d: %s\n", my_pid, sig, exe_path.c_str()); Thread *t = self(); if (t && t->fault_sig == sig && fault_report) fault_report(&t->fault_was, t->fault_addr); else if (sig == 6 && where_from) where_from();     // the fault that its own handler gave up on, or where it gave up itself
    }
    process_exit(128 + sig, sig);
}

// At the end of a system call: run the handlers of waiting signals before going back.
void signal_deliver_pending(Thread *t) {
    while (int sig = signal_take(t, ~t->sigmask)) {
        if (actions[sig].handler == 1 || (!actions[sig].handler && ignored_by_default(sig))) continue;
        CONTEXT c; to_context(t, &c);
        if (!build_frame(t, &c, sig, 0, 0, nullptr)) { end_by_signal(sig); }
        t->rip = c.Rip; t->rsp = c.Rsp; t->rdi = c.Rdi; t->rsi = c.Rsi; t->rdx = c.Rdx; t->rax = 0;
    }
}
// A fault in Mac code. Windows put its record of the fault below the red zone on the Mac stack, where the signal frame
// has to go, so the frame is built after leaving the exception handler, on the host stack.
static void deliver_fault(Thread *t) { build_frame(t, &t->fault, t->fault_sig, t->fault_code, t->fault_addr, t->fault_upper); RtlRestoreContext(&t->fault, nullptr); }
bool signal_from_fault(Thread *t, CONTEXT *c, int sig, int code, u64 addr) {
    if (t->sigmask >> (sig - 1) & 1 || actions[sig].handler <= 1) return false;
    t->fault = t->fault_was = *c; t->fault.ContextFlags = CONTEXT_FULL; if (auto *u = upper_halves(c)) memcpy(t->fault_upper, u, 256); else memset(t->fault_upper, 0, 256); t->fault_sig = sig; t->fault_code = code; t->fault_addr = addr;
    c->Rip = (u64)deliver_fault; c->Rcx = (u64)t; c->Rsp = (t->host_rsp & ~15ull) - 0x28; return true;
}
void signal_send(Thread *t, int sig, int, u64) {
    std::atomic_ref(t->pending).fetch_or(1ull << (sig - 1)); io_signal(sig);
    if (t == self()) return;                            // delivered when this system call ends
    if (t->sigmask >> (sig - 1) & 1) return;
    SetEvent(t->wake); library_interrupt(t);
    u64 bit = 1ull << (sig - 1); constexpr DWORD REQUEST = 0x40000000, BUSY = 0x18000000;       // CONTEXT_EXCEPTION_REQUEST and its answer
    for (;; SwitchToThread()) {
        FullContext full; CONTEXT &c = *full.c; c.ContextFlags |= REQUEST; bool done = false;
        SuspendThread(t->handle); GetThreadContext(t->handle, &c);
        // Everything is looked at again now that the thread stands still: it may just have blocked the signal, or asked the server something.
        if (t->in_host || !(std::atomic_ref(t->pending).load() & bit) || t->sigmask & bit || !t->rpc_reply.empty()) done = true;       // it will look itself
        else if (!(c.ContextFlags & BUSY) && c.Rip >= 0x100000000 && c.Rip < 0x7000'0000'0000) {      // in Mac code, and Windows is not handling a fault of it
            c.ContextFlags &= ~(REQUEST | 0x80000000); std::atomic_ref(t->pending).fetch_and(~bit); done = true;
            if (build_frame(t, &c, sig, 0, 0, upper_halves(&c))) SetThreadContext(t->handle, &c);
            else if (!actions[sig].handler && !ignored_by_default(sig)) { end_by_signal(sig); }
        }
        ResumeThread(t->handle);
        if (done) return;                               // else it is between the two, for a moment
    }
}
u64 signals_ignored() { u64 m = 0; for (int s = 1; s < 65; s++) if (actions[s].handler == 1) m |= 1ull << (s - 1); return m; }
// Sends to any thread that accepts it. 1: SIGCHLD, and the program ignores it, so it will not ask for its children either.
int signal_process(int sig) {
    if (sig == 9) process_exit(137, 9);
    if (sig == 17 && actions[17].handler == 1) return 1;
    u64 bit = 1ull << (sig - 1); Thread *to = nullptr; thread_each([&](Thread *t) { if (!to && !(t->sigmask & bit)) to = t; });
    if (to) signal_send(to, sig); else { process_pending |= bit; io_signal(sig); }
    return 0;
}
static void sigreturn(Thread *t) {
    LinuxContext u = *(LinuxContext *)t->rsp;           // the handler returned, so rsp is just past Frame.ret
    FullContext full; CONTEXT &c = *full.c; to_context(t, &c); c.ContextFlags |= CONTEXT_XSTATE; DWORD n;
    if (u.fpstate) { memcpy(&c.FltSave, (void *)u.fpstate, 464); memcpy(LocateXStateFeature(&c, XSTATE_AVX, &n), (u8 *)u.fpstate + 576, 256); }
    // Upper halves that are all zero go back as "not in use". While they count as in use, Windows puts them right below rsp at every exception, over the 128 bytes in which
    // Mac functions keep data (without them it leaves these alone): a page touched for the first time then cost a function its variables, and Safari ended at its first start.
    static const u8 zero[256] = {}; if (!u.fpstate || !memcmp((u8 *)u.fpstate + 576, zero, 256)) SetXStateFeaturesMask(&c, 0);
    c.R8 = u.r8; c.R9 = u.r9; c.R10 = u.r10; c.R11 = u.r11; c.R12 = u.r12; c.R13 = u.r13; c.R14 = u.r14; c.R15 = u.r15;
    c.Rdi = u.rdi; c.Rsi = u.rsi; c.Rbp = u.rbp; c.Rbx = u.rbx; c.Rdx = u.rdx; c.Rax = u.rax; c.Rcx = u.rcx; c.Rsp = u.rsp; c.Rip = u.rip;
    c.EFlags = (u32)u.eflags & 0xcd5 | 0x202;
    t->sigmask = u.sigmask; t->in_host = false;
    while (int sig = signal_take(t, ~t->sigmask))       // one that came during the handler
        if (!build_frame(t, &c, sig, 0, 0, upper_halves(&c)) && !actions[sig].handler && !ignored_by_default(sig)) { end_by_signal(sig); }
    RtlRestoreContext(&c, nullptr);                     // restores every register; FS comes back through the fault handler
}

// ---- threads made by libpthread ----
struct Start { u64 stack_size, entry, real_entry, a1, a2, a3, callbacks, pth, stack_top; bool workq; u64 mask; HANDLE ready; };
constexpr u64 DTHREAD_SIZE = 0xe0 + 768 * 8;            // struct _pthread up to the end of its thread data; the data starts at 0xe0

static DWORD WINAPI thread_main(void *p) {
    Start s = *(Start *)p;
    Thread *t = thread_new();
    t->sigmask = s.mask; client_thread_start(t);
    t->rsp = (s.stack_top & ~15ull) - 1024;             // room for the callbacks below
    t->rpc_fd = rpc_socket_new();
    u64 *cb = (u64 *)s.callbacks, tsd = s.pth + 0xe0;
    t->fs = tsd;
    call_mac(cb[2], t->rpc_fd);                         // rpc_guard: libsystem_kernel hides this descriptor
    call_mac(cb[1], tsd, 0);                            // thread_set_tsd_base
    if (s.workq) s.a2 |= 0x00200000; else s.a3 |= 0x10000000;    // "the TSD base is set"
    u32 port = (u32)call_mac(cb[0]);                    // thread_self_trap
    ((u64 *)tsd)[3] = port;
    HANDLE ready = s.ready;
    t->rdi = s.pth; t->rsi = port; t->rdx = s.real_entry ? s.real_entry : s.stack_top - s.stack_size;
    // The entry point's 4th argument is in rcx, which our return path uses for rip: go through a tiny stub.
    static u8 *go = stub_alloc({0x4c, 0x89, 0xd1, 0x41, 0xff, 0xe4});    // mov rcx, r10; jmp r12
    t->r10 = s.a1; t->r8 = s.a2; t->r9 = s.a3; t->r12 = s.entry; t->rip = (u64)go; t->rbp = 0;
    t->rsp = (s.stack_top & ~15ull) - 8; *(u64 *)t->rsp = 0;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL); SetEvent(ready);
    t->in_host = false; enter_mac(t);                                       // until darling_thread_terminate
    if (t->free_size) vm_munmap(t->free_addr, t->free_size);
    thread_free(t);
    return 0;
}

static u64 thread_create(Thread *t, const u64 *a) {
    u64 *more = (u64 *)t->rsp;                          // arguments 7 to 9 are on the stack
    Start s = {a[0], a[2], a[3], a[4], a[5], more[0], more[1], more[2], 0, a[3] == 0, t->sigmask, 0};
    if (!s.pth || s.workq) {
        // [guard page | stack | thread object]
        u64 size = PAGE + s.stack_size + DTHREAD_SIZE;
        i64 base = vm_mmap(0, size, 3, M_PRIVATE | M_ANON, nullptr, 0);
        if (base < 0) return 0;
        vm_mprotect(base, PAGE, 0);
        s.stack_top = base + PAGE + s.stack_size; s.pth = s.stack_top;
        u8 *d = (u8 *)s.pth; u64 *tsd = (u64 *)(d + 0xe0);
        *(u64 *)d = s.pth; tsd[0] = s.pth; tsd[1] = s.pth + 172 /* err_no */; tsd[4] = 0x100u << 3 | 0xff; // self, errno, QoS: legacy
        *(u32 *)(d + 48) = 1 | 1 << 8; *(u16 *)(d + 78) = 1; *(u16 *)(d + 166) = 3;                        // timeshare, joinable; inherit; cancel enabled, deferred
        *(u64 *)(d + 176) = s.stack_top; *(u64 *)(d + 184) = s.stack_top - s.stack_size;
        *(u64 *)(d + 192) = base; *(u64 *)(d + 200) = size; *(u64 *)(d + 208) = PAGE;
    } else s.stack_top = s.a2;
    s.ready = CreateEventW(0, FALSE, FALSE, 0);
    HANDLE h = CreateThread(0, 1 << 20, thread_main, &s, STACK_SIZE_PARAM_IS_A_RESERVATION, 0); if (h) SetThreadPriority(h, THREAD_PRIORITY_HIGHEST);     // this thread waits for it: on a busy PC up to 40 ms else
    if (!h) { CloseHandle(s.ready); return 0; }
    HANDLE w[2] = {s.ready, h}; WaitForMultipleObjects(2, w, FALSE, INFINITE);
    CloseHandle(h); CloseHandle(s.ready);
    return s.pth;
}

// ---- elf_calls (order: struct elf_calls in Darling's src/startup/mldr/elfcalls/elfcalls.h) ----
u64 main_stack_top;
u8 socket_address[110] = {1, 0};                 // AF_UNIX; any address is our server

// POSIX shared memory is a file in a folder of the instance. A named semaphore is a Windows one; a file there gives its
// real name and first value, so that sem_unlink() can take the name away while others still use the semaphore.
static const std::string ipc_folder = "/private/var/tmp/.posix-ipc";
static thread_local int elf_errno;
static FileP ipc_file(const char *kind, const char *name, int flags, int mode) {
    int err = 0; FileP f = open_mac(ipc_folder + "/" + kind + (name + 1), flags, mode, err);
    if (!f && err == E_NOENT && flags & 0100) { win_folder(to_windows(ipc_folder)); f = open_mac(ipc_folder + "/" + kind + (name + 1), flags, mode, err); }
    elf_errno = err; return f;
}
static u64 ipc_unlink(const char *kind, const char *name) {
    if (win_remove(to_windows(ipc_folder + "/" + kind + (name + 1)), false)) return 0;
    elf_errno = errno_of(GetLastError()); return (u64)-1;
}
// Darling's IOSurface takes a pictures' memory from shm_open() and removes the name at once. As a file it was on the disk: Windows
// wrote WebGL's and the tiles' pixels there, and made a file for each.
static bool nameless(const char *name) { static const bool never = GetEnvironmentVariableA("CIDER_SURFACE_FILES", 0, 0) != 0; return !never && !strncmp(name, "/IOSurface.", 11); }
struct Semaphore { int unused; HANDLE h; };
static u64 sem_open_(const char *name, int flags, int mode, u32 value) {
    struct { u32 value; wchar_t name[60]; } what = {value};
    bool made = false; FileP f = ipc_file("sem", name, 2, 0);
    if (f && (flags & 0300) == 0300) { elf_errno = E_EXIST; return 0; }
    if (!f && elf_errno == E_NOENT && flags & 0100) { f = ipc_file("sem", name, 0302, mode); made = f != nullptr; if (!f && elf_errno == E_EXIST) f = ipc_file("sem", name, 2, 0); }
    if (!f) return 0;
    if (made) { LARGE_INTEGER c; QueryPerformanceCounter(&c); swprintf(what.name, 60, L"Local\\cider-sem-%d-%llx-%llx", my_pid, GetTickCount64(), c.QuadPart); DWORD n; OVERLAPPED at = {}; WriteFile(f->h, &what, sizeof what, &n, &at); }
    else for (int i = 0; file_read(*f, &what, sizeof what, 0) != sizeof what; i++) { if (i > 1000) { elf_errno = E_INVAL; return 0; } Sleep(1); }      // its maker is about to write it
    HANDLE h = CreateSemaphoreW(0, what.value, 0x7fffffff, what.name);
    if (!h) { elf_errno = errno_of(GetLastError()); return 0; }
    return (u64)new Semaphore{0, h};
}
static u64 sem_wait_(Thread *t, HANDLE h, bool block) {
    for (;;) {
        HANDLE w[2] = {h, t->wake}; DWORD r = WaitForMultipleObjects(block ? 2 : 1, w, FALSE, block ? INFINITE : 0);
        if (r == WAIT_OBJECT_0) return 0;
        if (!block || r == WAIT_FAILED) { elf_errno = block ? E_INVAL : E_AGAIN; return (u64)-1; }
        if (interrupted(t)) { elf_errno = E_INTR; return (u64)-1; }
    }
}

static u64 elf_calls;
static u64 elfcall(Thread *t, u32 n, const u64 *a) {
    switch (n) {
    case 10: return elf_errno;
    case 11: return sem_open_((char *)a[0], (int)a[1], (int)a[2] & 0777, (u32)a[3]);
    case 12: case 13: return sem_wait_(t, ((Semaphore *)a[0])->h, n == 12);
    case 14: ReleaseSemaphore(((Semaphore *)a[0])->h, 1, 0); return 0;
    case 15: CloseHandle(((Semaphore *)a[0])->h); delete (Semaphore *)a[0]; return 0;
    case 16: return ipc_unlink("sem", (char *)a[0]);
    case 17: { if (nameless((char *)a[0])) return (u64)fd_put(memory_file((char *)a[0]), true); FileP f = ipc_file("shm", (char *)a[0], (int)a[1], (int)a[2] & 0777); return f ? (u64)fd_put(f, true) : (u64)-1; }
    case 18: return nameless((char *)a[0]) ? 0 : ipc_unlink("shm", (char *)a[0]);
    case 0: return !strcmp((char *)a[0], "linux-vdso.so.1") ? 1 : !strcmp((char *)a[0], "cider-window") ? 2 : !strcmp((char *)a[0], "cider-gl") ? 3 : !strcmp((char *)a[0], "cider-media") ? 4 : !strcmp((char *)a[0], "cider-sound") ? 5 : !strcmp((char *)a[0], "cider-box") ? 6 : box_kind == BOX_PAGE ? 0 : library_open((char *)a[0]);                                       // dlopen
    case 2: if (a[0] == 3) return strcmp((char *)a[1], "gl_call") ? 0 : ((u64 *)elf_calls)[35];
        if (a[0] == 2) return strcmp((char *)a[1], "window_call") ? 0 : ((u64 *)elf_calls)[34];
        if (a[0] == 4) return strcmp((char *)a[1], "media_call") ? 0 : ((u64 *)elf_calls)[36];
        if (a[0] == 5) return strcmp((char *)a[1], "sound_call") ? 0 : ((u64 *)elf_calls)[37];
        if (a[0] == 6) return strcmp((char *)a[1], "box_call") ? 0 : ((u64 *)elf_calls)[40];
        if (a[0] > 6) return library_find(a[0], (char *)a[1]);
        return a[0] == 1 && !strcmp((char *)a[1], "__vdso_clock_gettime") ? (u64)fast_clock_gettime : 0;   // dlsym
    // A page that is shut in could not do these things (Windows refuses it); this only spares it from half trying. The clock of the screen is all it wants
    case 34: return box_kind == BOX_PAGE && a[0] != WIN_CLOCK && a[0] != WIN_DUE ? a[0] == WIN_LOCK ? -1 : 0 : window_call((u32)a[0], a[1]);
    case 35: return box_kind == BOX_PAGE ? 0 : gl_call(a[0], (u64 *)a[1], a[2]);
    case 36: return box_kind == BOX_PAGE ? 0 : media_call((u32)a[0], a[1]);
    case 37: return box_kind == BOX_PAGE ? 0 : sound_call((u32)a[0], a[1]);
    case 38: return library_call(t, (u32)t->rax >> 8 & 0xffff, a);
    case 39: return path_expand((void *)a[0]);
    case 40: return box_call((u32)a[0], a + 1);
    case 3: { static u64 msg = (u64)stub_alloc({'n', 'o', ' ', 'L', 'i', 'n', 'u', 'x', ' ', 'l', 'i', 'b', 'r', 'a', 'r', 'i', 'e', 's', 0}); return msg; }
    // Some of Darling's libraries insist on a Linux one (libX11, libEGL, ...). They get one whose functions all return 0:
    // no display, no context. Their users know that case, from a Linux without a screen.
    case 7: trace("      no Linux library %s\n", (char *)a[0]); return 2;
    case 8: return 0;
    case 9: { static u64 zero = (u64)stub_alloc({0x31, 0xc0, 0x0f, 0x57, 0xc0, 0xc3}); trace("      no Linux function %s\n", (char *)a[1]); return zero; }      // xor eax, eax; xorps xmm0, xmm0; ret
    case 4: return thread_create(t, a);
    case 5: {                                           // darling_thread_terminate
        client_thread_exit(t);
        if (t->tid == my_pid) for (;;) { t->sigmask = ~0ull; Sleep(INFINITE); }                              // the other threads go on
        fd_close(t->rpc_fd);
        t->free_addr = a[0]; t->free_size = a[1];
        leave_mac(t);
    }
    case 6: return main_stack_top;
    case 19: process_exit((int)a[0]);
    case 20: return (u64)malloc(a[0]);
    case 21: free((void *)a[0]); return 0;
    case 22: return (u64)realloc((void *)a[0], a[1]);
    case 23: switch (a[0]) { case 30: return PAGE; case 83: case 84: return GetActiveProcessorCount(ALL_PROCESSOR_GROUPS); case 4: return 10240;
             case 85: case 86: { MEMORYSTATUSEX m = {sizeof m}; GlobalMemoryStatusEx(&m); return (a[0] == 85 ? m.ullTotalPhys : m.ullAvailPhys) / PAGE; } case 2: return 100; } return (u64)-1;
    case 24: return (u64)socket_address;
    case 25: return (u32)t->rpc_fd;
    case 26: t->rpc_fd = rpc_socket_new(); return 0;
    case 27: fd_close((int)a[0]); return 0;
    case 28: case 29: return (u32)-1;
    case 30: case 33: return 0;
    case 31: return (u32)fork_process(t);
    case 32: return (u32)-1;
    }
    die("loader function %u (elf_calls) is not implemented", n);
}
u64 elf_calls_table() {
    if (elf_calls) return elf_calls;
    u64 *table = (u64 *)stub_alloc(std::vector<u8>(41 * 8)); elf_calls = (u64)table;
    for (u32 i = 0; i < 41; i++) {                      // from 34 on: ours, for appkit/, gl/ and media/
        std::vector<u8> s = {0x49, 0x89, 0xca, 0x59, 0xb8, (u8)i, 0, 0, 0x7e, 0x49, 0xbb};     // mov r10, rcx; pop rcx; mov eax, NR_ELFCALL|i; mov r11, host_entry; jmp r11
        for (int k = 0; k < 8; k++) s.push_back((u8)((u64)host_entry >> k * 8));
        s.insert(s.end(), {0x41, 0xff, 0xe3});
        table[i] = (u64)stub_alloc(s);
    }
    return (u64)table;
}

// ---- where every call from Mac code arrives ----
// macOS gives each thread a class of work: what the user waits for goes before what can wait. libpthread keeps it in the thread's data. Windows' priorities do the same, but only
// upwards: Windows gives a thread below the others nothing for seconds while all processors are busy, and if it holds a lock then, everything that needs the lock stands still too (the
// program for the network did: WebKit ended it after 10 seconds, the page came after 15). Only where it was seen to help: the threads of Safari's own window go first, and the network's main
// thread goes before its check of 20,000 stored files.
static void follow(Thread *t, u64 q) {
    static bool off = GetEnvironmentVariableA("CIDER_NO_CLASSES", 0, 0) != 0, window = exe_path.find(".app/Contents/MacOS/Safari") != std::string::npos, network = exe_path.find("WebKit.Networking") != std::string::npos;
    t->qos = q; if (off || !(window || network)) return;
    SetThreadPriority(GetCurrentThread(), t->tid == my_pid || window && q & 0x2000 ? THREAD_PRIORITY_ABOVE_NORMAL : THREAD_PRIORITY_NORMAL);     // interactive
}
void host_dispatch(Thread *t) {
    t->in_host = true; if (t->fs) if (u64 q = peek((u64 *)t->fs + 4); q != t->qos && (q || t->tid == my_pid)) follow(t, q);     // a thread that ends may have given its data back already
    u32 nr = (u32)t->rax;
    u64 a[6] = {t->rdi, t->rsi, t->rdx, t->r10, t->r8, t->r9};
    t->carry = 0;
    if (nr == NR_CALLBACK_DONE) leave_mac(t);
    if ((nr & 0xff000000) == NR_ELFCALL) t->rax = elfcall(t, nr & 0xff, a);
    else if (nr == NR_SPAWN) {
        bool replace; t->rax = spawn(t, a, replace);
        if (replace) { t->rsp -= 8; t->rip = spawn_original(); }     // as if we had never been called
    } else if ((nr & 0xff000000) == NR_BSD) {
        i64 r = bsd_syscall(t, nr & 0xffffff, a);
        t->carry = r < 0; t->rax = r < 0 ? -r : r;
    } else {
        if (nr == 15) sigreturn(t);
        static DWORD slow = [] { char v[12]; return GetEnvironmentVariableA("CIDER_SLOW", v, sizeof v) ? atoi(v) : 0; }(); u64 began = slow ? GetTickCount64() : 0;
        t->rax = linux_syscall(t, nr, a);
        if (slow && GetTickCount64() - began > slow && !(nr == 46 && a[0] >= 0x1000) && nr != 202 && nr != 232 && nr != 281 && nr != 441 && nr != 7 && nr != 270 && nr != 271 && nr != 35 && nr != 230) fprintf(stderr, "cider: %d.%d: system call %u(%llx, %llx, %llx, %llx, %llx) took %llu ms\n", my_pid, t->tid, nr, a[0], a[1], a[2], a[3], a[4], GetTickCount64() - began);
        if (trace_level) trace("%5d sys %u(%llx, %llx, %llx, %llx, %llx) = %lld\n", t->tid, nr, a[0], a[1], a[2], a[3], a[4], (i64)t->rax);
    }
    t->in_host = false;                                 // before the last look, so that signal_send() knows what we have seen
    if (interrupted(t) && t->rpc_reply.empty()) signal_deliver_pending(t);   // not between a request and reading its answer
}

bool thread_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    switch (nr) {
    case 202: ret = futex(t, a); return true;
    case 13: {                                          // rt_sigaction
        if (a[0] < 1 || a[0] > 64) { ret = -E_INVAL; return true; }
        if (a[2]) *(Action *)a[2] = actions[a[0]];
        if (a[1]) actions[a[0]] = *(Action *)a[1];
        ret = 0; return true;
    }
    case 14: {                                          // rt_sigprocmask
        u64 old = t->sigmask;
        if (a[1]) { u64 s = *(u64 *)a[1]; t->sigmask = a[0] == 0 ? old | s : a[0] == 1 ? old & ~s : s; t->sigmask &= ~(1ull << 8 | 1ull << 18); }
        if (a[2]) *(u64 *)a[2] = old;
        ret = 0; return true;
    }
    case 127: *(u64 *)a[0] = signals_waiting(t); ret = 0; return true;
    case 128: {                                         // rt_sigtimedwait (set, siginfo, timeout)
        i64 *ts = (i64 *)a[2]; u64 set = *(u64 *)a[0], old = t->sigmask, end = ts ? clock_ns(1) + ts[0] * 1000000000 + ts[1] : 0; int sig;
        t->sigmask &= ~set;                             // so that they wake this thread
        while (!(sig = signal_take(t, set))) { if (interrupted(t)) { ret = -E_INTR; break; } i64 left = ts ? (i64)(end - clock_ns(1)) : -1; if (ts && left <= 0) { ret = -E_AGAIN; break; } wait_wake(t, left); }
        t->sigmask = old; if (sig) { ret = sig; if (a[1]) { memset((void *)a[1], 0, 128); *(int *)a[1] = sig; } } return true;
    }
    case 130: { u64 old = t->sigmask; t->sigmask = *(u64 *)a[0]; while (!interrupted(t)) wait_wake(t, -1); signal_deliver_pending(t); t->sigmask = old; ret = -E_INTR; return true; }
    case 131: {                                         // sigaltstack: {sp, flags, size}
        u64 *n = (u64 *)a[0], *o = (u64 *)a[1], sp = t->altstack, size = t->altsize;
        if (n) { t->altstack = n[0]; t->altsize = (u32)n[1] & 2 ? 0 : n[2]; }
        if (o) { o[0] = sp; o[1] = size ? 0 : 2; o[2] = size; }
        ret = 0; return true;
    }
    case 62: case 200: case 234: case 129: case 297: {  // kill, tkill, tgkill, rt_sigqueueinfo, rt_tgsigqueueinfo
        bool group = nr == 62 || nr == 129; int sig = (int)a[nr == 234 || nr == 297 ? 2 : 1], id = (int)a[nr == 234 || nr == 297 ? 1 : 0]; ret = 0;
        if (sig && where_from && GetEnvironmentVariableA("CIDER_FAULTS", 0, 0)) { fprintf(stderr, "cider: process %d %s sends signal %d to %d\n", my_pid, exe_path.c_str(), sig, id); where_from(); }
        if (group && id != my_pid) { ret = server(H_KILL, {(u64)(i64)id, (u64)sig}); return true; }
        if (group) { if (sig) signal_process(sig); return true; }
        Thread *to = thread_find(id); if (!to) ret = -3; else if (sig) signal_send(to, sig);
        return true;
    }
    case 24: SwitchToThread(); ret = 0; return true;
    case 35: case 230: {                                // nanosleep, clock_nanosleep
        i64 *ts = (i64 *)a[nr == 35 ? 0 : 2], ns = ts[0] * 1000000000 + ts[1], end;
        bool abs = nr == 230 && (a[1] & 1); int clock = nr == 35 ? 1 : (int)a[0];
        end = abs ? ns - (clock == 0 ? (i64)realtime_offset : 0) : (i64)clock_ns(1) + ns;
        ret = 0;
        for (i64 left; (left = end - (i64)clock_ns(1)) > 0;) {
            wait_wake(t, left);
            if (interrupted(t)) { u64 rem = a[nr == 35 ? 1 : 3]; if (rem && !abs) { ((i64 *)rem)[0] = left / 1000000000; ((i64 *)rem)[1] = left % 1000000000; } ret = -E_INTR; break; }
        }
        return true;
    }
    case 60: ret = 0; process_exit((int)a[0]);
    case 186: ret = t->tid; return true;
    case 158: if (a[0] == 0x1001 || a[0] == 0x1002) { t->fs = a[1]; ret = 0; } else { *(u64 *)a[1] = t->fs; ret = 0; } return true;   // arch_prctl
    }
    return false;
}
