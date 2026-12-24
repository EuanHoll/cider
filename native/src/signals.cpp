// Signals: sending them, and running a Mac program's handlers for them and for its faults.
#include "threads_state.h"

struct Action {
    u64 handler, flags, restorer, mask;
};

static Action actions[SIGNALS]; // by the signal's number
constexpr u64 IGNORE_IT = 1;    // as the handler; 0: what the system does with it

void signals_init(u64 ignored) {
    for (int s = 1; s < SIGNALS; s++)
        if (ignored >> (s - 1) & 1) actions[s].handler = IGNORE_IT;
}

// Handlers get a Linux x86-64 signal frame
struct LinuxContext {
    u64 flags, link, ss_sp;
    u32 ss_flags, pad;
    u64 ss_size;
    u64 r8, r9, r10, r11, r12, r13, r14, r15, rdi, rsi, rbp, rbx, rdx, rax, rcx, rsp, rip, eflags;
    u16 cs, gs, fs, ss;
    u64 err, trapno, oldmask, cr2, fpstate, reserved[8];
    u64 sigmask;
};

struct Frame {
    u64 ret;
    LinuxContext uc;
    u8 info[128];
    u8 pad[8];
};

static_assert(offsetof(LinuxContext, sigmask) == 296);

// A CONTEXT only holds the lower halves of the AVX registers; this one has room for the upper ones as well.
struct FullContext {
    alignas(64) u8 room[4096];
    CONTEXT *c = nullptr;

    FullContext() {
        DWORD n = sizeof room;
        if (!InitializeContext(room, CONTEXT_FULL | CONTEXT_XSTATE, &c, &n)) die("no room for the registers");
        SetXStateFeaturesMask(c, XSTATE_MASK_AVX);
    }
};

// null: all zero
static const void *upper_halves(CONTEXT *c) {
    DWORD64 mask = 0;
    DWORD n = 0;
    return (c->ContextFlags & CONTEXT_XSTATE) == CONTEXT_XSTATE && GetXStateFeaturesMask(c, &mask) &&
                   mask & XSTATE_MASK_AVX
               ? LocateXStateFeature(c, XSTATE_AVX, &n)
               : nullptr;
}

// Points `c` at the handler. false: no handler is installed.
static bool build_frame(Thread *t, CONTEXT *c, int sig, int code, u64 addr, const void *upper) {
    Action &act = actions[sig];
    if (act.handler <= 1) return false;
    u64 sp = c->Rsp - 128; // keep the red zone
    if ((act.flags & SA_ONSTACK_) && t->altsize && !(sp >= t->altstack && sp < t->altstack + t->altsize))
        sp = t->altstack + t->altsize;
    // The processor's own XSAVE layout
    sp = (sp - 832) & ~63ull;
    u8 *fp = (u8 *)sp;
    memcpy(fp, &c->FltSave, 512);
    memset(fp + 464, 0, 48 + 64);
    if (upper)
        memcpy(fp + 576, upper, 256);
    else
        memset(fp + 576, 0, 256);
    sp = ((sp - sizeof(Frame)) & ~15ull) - 8;
    Frame *f = (Frame *)sp;
    memset(f, 0, sizeof *f);
    f->ret = act.restorer;
    LinuxContext &u = f->uc;
    u.ss_sp = t->altstack;
    u.ss_size = t->altsize;
    u.ss_flags = t->altsize ? 0 : 2;
    u.r8 = c->R8;
    u.r9 = c->R9;
    u.r10 = c->R10;
    u.r11 = c->R11;
    u.r12 = c->R12;
    u.r13 = c->R13;
    u.r14 = c->R14;
    u.r15 = c->R15;
    u.rdi = c->Rdi;
    u.rsi = c->Rsi;
    u.rbp = c->Rbp;
    u.rbx = c->Rbx;
    u.rdx = c->Rdx;
    u.rax = c->Rax;
    u.rcx = c->Rcx;
    u.rsp = c->Rsp;
    u.rip = c->Rip;
    u.eflags = c->EFlags;
    u.cs = 0x33;
    u.ss = 0x2b;
    u.cr2 = addr;
    u.fpstate = (u64)fp;
    u.sigmask = t->sigmask;
    u.trapno = sig == LX_SIGSEGV ? 14 : sig == LX_SIGILL ? 6 : sig == LX_SIGTRAP ? 3 : 0;
    u.err = sig == LX_SIGSEGV ? 4 : 0;
    int *i = (int *)f->info;
    i[0] = sig;
    i[2] = code;
    *(u64 *)(f->info + 16) = addr;
    if (code <= 0) {
        i[4] = my_pid;
        i[5] = 501;
    }
    t->sigmask |= act.mask;
    if (!(act.flags & SA_NODEFER_)) t->sigmask |= 1ull << (sig - 1);
    c->Rip = act.handler;
    c->Rsp = sp;
    c->Rdi = sig;
    c->Rsi = (u64)f->info;
    c->Rdx = (u64)&f->uc;
    c->Rax = 0;
    c->EFlags &= ~0x400; // the direction flag
    if (act.flags & SA_RESETHAND_) act.handler = 0;
    return true;
}

static bool ignored_by_default(int s) {
    return s == LX_SIGCHLD || s == LX_SIGCONT || s == LX_SIGURG || s == LX_SIGWINCH ||
           (s >= LX_SIGSTOP && s <= LX_SIGTTOU); // nobody stops a program here
}

static void to_context(Thread *t, CONTEXT *c) {
    c->ContextFlags = CONTEXT_FULL;
    RtlCaptureContext(c);
    c->ContextFlags = CONTEXT_FULL;
    c->Rax = t->rax;
    c->Rip = c->Rcx = t->rip;
    c->Rbx = t->rbx;
    c->Rdx = t->rdx;
    c->Rsi = t->rsi;
    c->Rdi = t->rdi;
    c->Rbp = t->rbp;
    c->Rsp = t->rsp;
    c->R8 = t->r8;
    c->R9 = t->r9;
    c->R10 = t->r10;
    c->R11 = 0x246;
    c->R12 = t->r12;
    c->R13 = t->r13;
    c->R14 = t->r14;
    c->R15 = t->r15;
    c->EFlags = 0x246 | (u32)(t->carry & 1);
    memcpy(&c->Xmm0, t->xmm, sizeof t->xmm);
}

[[noreturn]] static void end_by_signal(int sig) {
    if (top_level || trace_level || (sig >= LX_SIGILL && sig <= LX_SIGSEGV && sig != LX_SIGKILL && sig != LX_SIGUSR1)) {
        // The fault that its own handler gave up on, or where it gave up itself
        fprintf(stderr, "cider: process %d ended by signal %d: %s\n", my_pid, sig, exe_path.c_str());
        Thread *t = self();
        if (t && t->fault_sig == sig && fault_report)
            fault_report(&t->fault_was, t->fault_addr);
        else if (sig == LX_SIGABRT && where_from)
            where_from();
    }
    process_exit(128 + sig, sig);
}

// At the end of a system call: run the handlers of waiting signals before going back.
void signal_deliver_pending(Thread *t) {
    while (int sig = signal_take(t, ~t->sigmask)) {
        if (actions[sig].handler == IGNORE_IT || (!actions[sig].handler && ignored_by_default(sig))) continue;
        CONTEXT c;
        to_context(t, &c);
        if (!build_frame(t, &c, sig, 0, 0, nullptr)) {
            end_by_signal(sig);
        }
        t->rip = c.Rip;
        t->rsp = c.Rsp;
        t->rdi = c.Rdi;
        t->rsi = c.Rsi;
        t->rdx = c.Rdx;
        t->rax = 0;
    }
}

// A fault in Mac code. Windows put its record of the fault below the red zone on the Mac stack, where the signal
// frame has to go, so the frame is built after leaving the exception handler, on the host stack.
static void deliver_fault(Thread *t) {
    build_frame(t, &t->fault, t->fault_sig, t->fault_code, t->fault_addr, t->fault_upper);
    RtlRestoreContext(&t->fault, nullptr);
}

bool signal_from_fault(Thread *t, CONTEXT *c, int sig, int code, u64 addr) {
    if (t->sigmask >> (sig - 1) & 1 || actions[sig].handler <= IGNORE_IT) return false;
    t->fault = t->fault_was = *c;
    t->fault.ContextFlags = CONTEXT_FULL;
    if (auto *u = upper_halves(c))
        memcpy(t->fault_upper, u, 256);
    else
        memset(t->fault_upper, 0, 256);
    t->fault_sig = sig;
    t->fault_code = code;
    t->fault_addr = addr;
    c->Rip = (u64)deliver_fault;
    c->Rcx = (u64)t;
    c->Rsp = (t->host_rsp & ~15ull) - 0x28;
    return true;
}

void signal_send(Thread *t, int sig, int, u64) {
    std::atomic_ref(t->pending).fetch_or(1ull << (sig - 1));
    io_signal(sig);
    if (t == self()) return; // delivered when this system call ends
    if (t->sigmask >> (sig - 1) & 1) return;
    SetEvent(t->wake);
    library_interrupt(t);
    u64 bit = 1ull << (sig - 1);
    // CONTEXT_EXCEPTION_REQUEST, and CONTEXT_EXCEPTION_ACTIVE | CONTEXT_SERVICE_ACTIVE
    constexpr DWORD REQUEST = 0x40000000, BUSY = 0x18000000;
    for (;; SwitchToThread()) {
        FullContext full;
        CONTEXT &c = *full.c;
        c.ContextFlags |= REQUEST;
        bool done = false;
        SuspendThread(t->handle);
        GetThreadContext(t->handle, &c);
        // Everything is looked at again now that the thread stands still: it may just have blocked the signal, or
        // asked the server something. It will look itself
        if (t->in_host || !(std::atomic_ref(t->pending).load() & bit) || t->sigmask & bit || !t->rpc_reply.empty()) {
            done = true;
        } else if (!(c.ContextFlags & BUSY) && c.Rip >= MAC_LOW &&
                   c.Rip < MAC_END) { // in Mac code, and Windows is not handling a fault of it
            c.ContextFlags &= ~(REQUEST | 0x80000000);
            std::atomic_ref(t->pending).fetch_and(~bit);
            done = true;
            if (build_frame(t, &c, sig, 0, 0, upper_halves(&c))) {
                SetThreadContext(t->handle, &c);
            } else if (!actions[sig].handler && !ignored_by_default(sig)) {
                end_by_signal(sig);
            }
        }
        ResumeThread(t->handle);
        if (done) return; // else it is between the two, for a moment
    }
}

u64 signals_ignored() {
    u64 m = 0;
    for (int s = 1; s < SIGNALS; s++)
        if (actions[s].handler == IGNORE_IT) m |= 1ull << (s - 1);
    return m;
}

// Sends to any thread that accepts it. 1: SIGCHLD, and the program ignores it, so it will not ask for its children
// either.
int signal_process(int sig) {
    if (sig == LX_SIGKILL) process_exit(128 + sig, sig);
    if (sig == LX_SIGCHLD && actions[sig].handler == IGNORE_IT) return 1;
    u64 bit = 1ull << (sig - 1);
    Thread *to = nullptr;
    thread_each([&](Thread *t) {
        if (!to && !(t->sigmask & bit)) to = t;
    });
    if (to) {
        signal_send(to, sig);
    } else {
        process_pending |= bit;
        io_signal(sig);
    }
    return 0;
}

void sigreturn(Thread *t) {
    LinuxContext u = *(LinuxContext *)t->rsp; // the handler returned, so rsp is just past Frame.ret
    FullContext full;
    CONTEXT &c = *full.c;
    to_context(t, &c);
    c.ContextFlags |= CONTEXT_XSTATE;
    DWORD n;
    if (u.fpstate) {
        memcpy(&c.FltSave, (void *)u.fpstate, 464);
        memcpy(LocateXStateFeature(&c, XSTATE_AVX, &n), (u8 *)u.fpstate + 576, 256);
    }
    // Upper halves that are all zero go back as "not in use". While they count as in use, Windows puts them right
    // below rsp at every exception, over the 128 bytes in which Mac functions keep data (without them it leaves these
    // alone): a page touched for the first time then cost a function its variables, and Safari ended at its first
    // start.
    static const u8 zero[256] = {};
    if (!u.fpstate || !memcmp((u8 *)u.fpstate + 576, zero, 256)) SetXStateFeaturesMask(&c, 0);
    c.R8 = u.r8;
    c.R9 = u.r9;
    c.R10 = u.r10;
    c.R11 = u.r11;
    c.R12 = u.r12;
    c.R13 = u.r13;
    c.R14 = u.r14;
    c.R15 = u.r15;
    c.Rdi = u.rdi;
    c.Rsi = u.rsi;
    c.Rbp = u.rbp;
    c.Rbx = u.rbx;
    c.Rdx = u.rdx;
    c.Rax = u.rax;
    c.Rcx = u.rcx;
    c.Rsp = u.rsp;
    c.Rip = u.rip;
    c.EFlags = (u32)u.eflags & 0xcd5 | 0x202;
    t->sigmask = u.sigmask;
    t->in_host = false;
    while (int sig = signal_take(t, ~t->sigmask)) // one that came during the handler
    {
        if (!build_frame(t, &c, sig, 0, 0, upper_halves(&c)) && !actions[sig].handler && !ignored_by_default(sig)) {
            end_by_signal(sig);
        }
    }
    RtlRestoreContext(&c, nullptr); // restores every register; FS comes back through the fault handler
}

bool signals_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    switch (nr) {
    case NR_rt_sigaction: {
        if (a[0] < 1 || a[0] >= SIGNALS) {
            ret = -E_INVAL;
            return true;
        }
        if (a[2]) *(Action *)a[2] = actions[a[0]];
        if (a[1]) actions[a[0]] = *(Action *)a[1];
        ret = 0;
        return true;
    }
    case NR_rt_sigprocmask: {
        u64 old = t->sigmask;
        if (a[1]) {
            u64 s = *(u64 *)a[1];
            t->sigmask = a[0] == 0 ? old | s : a[0] == 1 ? old & ~s : s;
            t->sigmask &= ~(1ull << (LX_SIGKILL - 1) | 1ull << (LX_SIGSTOP - 1));
        }
        if (a[2]) *(u64 *)a[2] = old;
        ret = 0;
        return true;
    }
    case NR_rt_sigpending:
        *(u64 *)a[0] = signals_waiting(t);
        ret = 0;
        return true;
    case NR_rt_sigtimedwait: { // (set, siginfo, timeout)
        i64 *ts = (i64 *)a[2];
        u64 set = *(u64 *)a[0], old = t->sigmask, end = ts ? clock_ns(1) + ts[0] * 1000000000 + ts[1] : 0;
        int sig;
        t->sigmask &= ~set; // so that they wake this thread
        while (!(sig = signal_take(t, set))) {
            if (interrupted(t)) {
                ret = -E_INTR;
                break;
            }
            i64 left = ts ? (i64)(end - clock_ns(1)) : -1;
            if (ts && left <= 0) {
                ret = -E_AGAIN;
                break;
            }
            wait_wake(t, left);
        }
        t->sigmask = old;
        if (sig) {
            ret = sig;
            if (a[1]) {
                memset((void *)a[1], 0, 128);
                *(int *)a[1] = sig;
            }
        }
        return true;
    }
    case NR_rt_sigsuspend: {
        u64 old = t->sigmask;
        t->sigmask = *(u64 *)a[0];
        while (!interrupted(t))
            wait_wake(t, -1);
        signal_deliver_pending(t);
        t->sigmask = old;
        ret = -E_INTR;
        return true;
    }
    case NR_sigaltstack: { // {sp, flags, size}
        u64 *n = (u64 *)a[0], *o = (u64 *)a[1], sp = t->altstack, size = t->altsize;
        if (n) {
            t->altstack = n[0];
            t->altsize = (u32)n[1] & 2 ? 0 : n[2];
        }
        if (o) {
            o[0] = sp;
            o[1] = size ? 0 : 2;
            o[2] = size;
        }
        ret = 0;
        return true;
    }
    case NR_kill:
    case NR_tkill:
    case NR_tgkill:
    case NR_rt_sigqueueinfo:
    case NR_rt_tgsigqueueinfo: {
        bool group = nr == NR_kill || nr == NR_rt_sigqueueinfo;
        int sig = (int)a[nr == NR_tgkill || nr == NR_rt_tgsigqueueinfo ? 2 : 1],
            id = (int)a[nr == NR_tgkill || nr == NR_rt_tgsigqueueinfo ? 1 : 0];
        ret = 0;
        if (sig && where_from && GetEnvironmentVariableA("CIDER_FAULTS", 0, 0)) {
            fprintf(stderr, "cider: process %d %s sends signal %d to %d\n", my_pid, exe_path.c_str(), sig, id);
            where_from();
        }
        if (group && id != my_pid) {
            ret = server(H_KILL, {(u64)(i64)id, (u64)sig});
            return true;
        }
        if (group) {
            if (sig) signal_process(sig);
            return true;
        }
        Thread *to = thread_find(id);
        if (!to)
            ret = -E_SRCH;
        else if (sig)
            signal_send(to, sig);
        return true;
    }
    }
    return false;
}
