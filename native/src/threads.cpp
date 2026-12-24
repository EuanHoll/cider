// Threads, and the C++ side of the boundary between Mac code and us (the other side: entry.asm).
#include "threads_state.h"

// Code stubs below 4 GiB, where Mac programs never map anything
static u8 *stub_page;
static size_t stub_used;
static Lock stub_lock;
constexpr size_t STUB_AREA = 16 << 20;

void stubs_init() {
    for (u64 at = 0x10000000; at < 0xf0000000 && !stub_page; at += 0x1000000)
        stub_page = (u8 *)VirtualAlloc((void *)at, STUB_AREA, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    if (!stub_page) die("no free memory below 4 GiB for code stubs");
}

u8 *stub_alloc(const std::vector<u8> &code) {
    std::lock_guard g(stub_lock);
    if (stub_used + code.size() > STUB_AREA) die("out of stub memory");
    u8 *p = stub_page + stub_used;
    stub_used = (stub_used + code.size() + 15) & ~15ull;
    memcpy(p, code.data(), code.size());
    return p;
}

static u8 *callback_done;

void threads_init(u64 ignored) {
    signals_init(ignored);
    std::vector<u8> s = {0x48, 0x89, 0xc7, 0xb8, 0, 0, 0, 0x7f}; // mov rdi, rax; mov eax, NR_CALLBACK_DONE
    jump_to(s, (u64)host_entry);
    callback_done = stub_alloc(s);
}

// Calls a Mac function from inside a system call.
u64 call_mac(u64 fn, u64 a, u64 b, u64 c, u64 d) {
    Thread *t = self();

    // rax .. carry and xmm of the call we are in
    struct Saved {
        u64 r[17];
        __m128 x[6];
    } saved;

    memcpy(saved.r, &t->rax, sizeof saved.r);
    memcpy(saved.x, t->xmm, sizeof saved.x);
    t->rsp = ((t->rsp - 256) & ~15ull) - 8; // below the red zone; aligned as after a call
    *(u64 *)t->rsp = (u64)callback_done;
    t->rip = fn;
    t->rdi = a;
    t->rsi = b;
    t->rdx = c;
    t->rax = 0;
    // A 4th argument would need rcx, which carries rip; none is needed so far
    u64 rcx_arg = d;
    (void)rcx_arg;
    t->in_host = false;
    enter_mac(t);
    u64 result = t->rdi;
    memcpy(&t->rax, saved.r, sizeof saved.r);
    memcpy(t->xmm, saved.x, sizeof saved.x);
    return result;
}

// A thread that libpthread makes: what is told to it
struct Start {
    u64 stack_size, entry, real_entry, a1, a2, a3, callbacks, pth, stack_top;
    bool workq;
    u64 mask;
    HANDLE ready;
};

// struct _pthread up to the end of its thread data; the data starts at 0xe0
constexpr u64 DTHREAD_SIZE = 0xe0 + 768 * 8;

static DWORD WINAPI thread_main(void *p) {
    Start s = *(Start *)p;
    Thread *t = thread_new();
    t->sigmask = s.mask;
    client_thread_start(t);
    t->rsp = (s.stack_top & ~15ull) - 1024; // room for the callbacks below
    t->rpc_fd = rpc_socket_new();
    u64 *cb = (u64 *)s.callbacks, tsd = s.pth + 0xe0;
    t->fs = tsd;
    call_mac(cb[2], t->rpc_fd); // rpc_guard: libsystem_kernel hides this descriptor
    call_mac(cb[1], tsd, 0);    // thread_set_tsd_base
    // "the TSD base is set"
    if (s.workq)
        s.a2 |= 0x00200000;
    else
        s.a3 |= 0x10000000;
    u32 port = (u32)call_mac(cb[0]); // thread_self_trap
    ((u64 *)tsd)[3] = port;
    HANDLE ready = s.ready;
    t->rdi = s.pth;
    t->rsi = port;
    t->rdx = s.real_entry ? s.real_entry : s.stack_top - s.stack_size;
    // The entry point's 4th argument is in rcx, which our return path uses for rip: go through a tiny stub:
    // mov rcx, r10; jmp r12
    static u8 *go = stub_alloc({0x4c, 0x89, 0xd1, 0x41, 0xff, 0xe4});
    t->r10 = s.a1;
    t->r8 = s.a2;
    t->r9 = s.a3;
    t->r12 = s.entry;
    t->rip = (u64)go;
    t->rbp = 0;
    t->rsp = (s.stack_top & ~15ull) - 8;
    *(u64 *)t->rsp = 0;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
    SetEvent(ready);
    t->in_host = false;
    enter_mac(t); // until darling_thread_terminate()
    if (t->free_size) vm_munmap(t->free_addr, t->free_size);
    thread_free(t);
    return 0;
}

u64 thread_create(Thread *t, const u64 *a) {
    u64 *more = (u64 *)t->rsp; // arguments 7 to 9 are on the stack
    Start s = {a[0], a[2], a[3], a[4], a[5], more[0], more[1], more[2], 0, a[3] == 0, t->sigmask, 0};
    if (!s.pth || s.workq) {
        // [guard page | stack | thread object]
        u64 size = PAGE + s.stack_size + DTHREAD_SIZE;
        i64 base = vm_mmap(0, size, 3, M_PRIVATE | M_ANON, nullptr, 0);
        if (base < 0) return 0;
        vm_mprotect(base, PAGE, 0);
        s.stack_top = base + PAGE + s.stack_size;
        s.pth = s.stack_top;
        u8 *d = (u8 *)s.pth;
        u64 *tsd = (u64 *)(d + 0xe0);
        // self, errno, QoS: legacy
        *(u64 *)d = s.pth;
        tsd[0] = s.pth;
        tsd[1] = s.pth + 172 /* err_no */;
        tsd[4] = 0x100u << 3 | 0xff;
        // Timeshare, joinable; inherit; cancel enabled, deferred
        *(u32 *)(d + 48) = 1 | 1 << 8;
        *(u16 *)(d + 78) = 1;
        *(u16 *)(d + 166) = 3;
        *(u64 *)(d + 176) = s.stack_top;
        *(u64 *)(d + 184) = s.stack_top - s.stack_size;
        *(u64 *)(d + 192) = base;
        *(u64 *)(d + 200) = size;
        *(u64 *)(d + 208) = PAGE;
    } else {
        s.stack_top = s.a2;
    }
    s.ready = CreateEventW(0, FALSE, FALSE, 0);
    // This thread waits for it: on a busy PC up to 40 ms else
    HANDLE h = CreateThread(0, 1 << 20, thread_main, &s, STACK_SIZE_PARAM_IS_A_RESERVATION, 0);
    if (h) SetThreadPriority(h, THREAD_PRIORITY_HIGHEST);
    if (!h) {
        CloseHandle(s.ready);
        return 0;
    }
    HANDLE w[2] = {s.ready, h};
    WaitForMultipleObjects(2, w, FALSE, INFINITE);
    CloseHandle(h);
    CloseHandle(s.ready);
    return s.pth;
}

// macOS gives each thread a class of work: what the user waits for goes before what can wait. libpthread keeps it in
// the thread's data. Windows' priorities do the same, but only
// upwards: Windows gives a thread below the others nothing for seconds while all processors are busy, and if it holds
// a lock then, everything that needs the lock stands still too (the program for the network did: WebKit ended it
// after 10 seconds, the page came after 15). Only where it was seen to help: the threads of Safari's own window go
// first, and the network's main thread goes before its check of 20,000 stored files.
static void follow(Thread *t, u64 q) {
    static bool off = GetEnvironmentVariableA("CIDER_NO_CLASSES", 0, 0) != 0,
                window = exe_path.find(".app/Contents/MacOS/Safari") != std::string::npos,
                network = exe_path.find("WebKit.Networking") != std::string::npos;
    t->qos = q;
    if (off || !(window || network)) return;
    constexpr u64 INTERACTIVE = 0x2000; // the bit of QOS_CLASS_USER_INTERACTIVE
    SetThreadPriority(GetCurrentThread(), t->tid == my_pid || window && q & INTERACTIVE ? THREAD_PRIORITY_ABOVE_NORMAL
                                                                                        : THREAD_PRIORITY_NORMAL);
}

void host_dispatch(Thread *t) {
    // A thread that ends may have given its data back already
    t->in_host = true;
    if (t->fs)
        if (u64 q = peek((u64 *)t->fs + 4); q != t->qos && (q || t->tid == my_pid)) follow(t, q);
    u32 nr = (u32)t->rax;
    u64 a[6] = {t->rdi, t->rsi, t->rdx, t->r10, t->r8, t->r9};
    t->carry = 0;
    if (nr == NR_CALLBACK_DONE) leave_mac(t);
    if ((nr & 0xff000000) == NR_ELFCALL) {
        t->rax = elfcall(t, nr & 0xff, a);
    } else if (nr == NR_SPAWN) {
        bool replace;
        t->rax = spawn(t, a, replace);
        // As if we had never been called
        if (replace) {
            t->rsp -= 8;
            t->rip = spawn_original();
        }
    } else if ((nr & 0xff000000) == NR_BSD) {
        i64 r = bsd_syscall(t, nr & 0xffffff, a);
        t->carry = r < 0;
        t->rax = r < 0 ? -r : r;
    } else {
        if (nr == NR_rt_sigreturn) sigreturn(t);
        static DWORD slow = [] {
            char v[12];
            return GetEnvironmentVariableA("CIDER_SLOW", v, sizeof v) ? atoi(v) : 0;
        }();
        u64 began = slow ? GetTickCount64() : 0;
        t->rax = linux_syscall(t, nr, a);
        if (slow && GetTickCount64() - began > slow && !(nr == NR_sendmsg && a[0] >= 0x1000) && nr != NR_futex &&
            nr != NR_epoll_wait && nr != NR_epoll_pwait && nr != NR_epoll_pwait2 && nr != NR_poll &&
            nr != NR_pselect6 && nr != NR_ppoll && nr != NR_nanosleep && nr != NR_clock_nanosleep) {
            fprintf(stderr, "cider: %d.%d: system call %u(%llx, %llx, %llx, %llx, %llx) took %llu ms\n", my_pid, t->tid,
                    nr, a[0], a[1], a[2], a[3], a[4], GetTickCount64() - began);
        }
        if (trace_level) {
            trace("%5d sys %u(%llx, %llx, %llx, %llx, %llx) = %lld\n", t->tid, nr, a[0], a[1], a[2], a[3], a[4],
                  (i64)t->rax);
        }
    }
    t->in_host = false; // before the last look, so that signal_send() knows what we have seen
    // Not between a request and reading its answer
    if (interrupted(t) && t->rpc_reply.empty()) signal_deliver_pending(t);
}

bool thread_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    switch (nr) {
    case NR_futex: ret = futex(t, a); return true;
    case NR_sched_yield:
        SwitchToThread();
        ret = 0;
        return true;
    case NR_nanosleep:
    case NR_clock_nanosleep: {
        i64 *ts = (i64 *)a[nr == NR_nanosleep ? 0 : 2], ns = ts[0] * 1000000000 + ts[1], end;
        bool abs = nr == NR_clock_nanosleep && (a[1] & 1);
        int clock = nr == NR_nanosleep ? 1 : (int)a[0];
        end = abs ? ns - (clock == 0 ? (i64)realtime_offset : 0) : (i64)clock_ns(1) + ns;
        ret = 0;
        for (i64 left; (left = end - (i64)clock_ns(1)) > 0;) {
            wait_wake(t, left);
            if (interrupted(t)) {
                u64 rem = a[nr == NR_nanosleep ? 1 : 3];
                if (rem && !abs) {
                    ((i64 *)rem)[0] = left / 1000000000;
                    ((i64 *)rem)[1] = left % 1000000000;
                }
                ret = -E_INTR;
                break;
            }
        }
        return true;
    }
    case NR_exit: ret = 0; process_exit((int)a[0]);
    case NR_gettid: ret = t->tid; return true;
    // arch_prctl
    case NR_arch_prctl:
        if (a[0] == 0x1001 || a[0] == 0x1002) {
            t->fs = a[1];
            ret = 0;
        } else {
            *(u64 *)a[1] = t->fs;
            ret = 0;
        }
        return true;
    }
    return signals_syscall(t, nr, a, ret);
}
