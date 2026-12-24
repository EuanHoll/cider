// What both programs start with: messages, time, thread objects, waiting.
#include "host.h"
#include <stdarg.h>
#include <dbghelp.h>
#pragma comment(lib, "dbghelp.lib")
#pragma comment(lib, "winmm.lib")

int trace_level, my_pid;

// main.cpp sets them in cider.exe
void (*where_from)();
void (*fault_report)(CONTEXT *, u64);

void trace(const char *fmt, ...) {
    if (!trace_level) return;
    char b[4096];
    va_list v;
    va_start(v, fmt);
    int n = vsnprintf(b, sizeof b, fmt, v);
    va_end(v);
    DWORD w;
    WriteFile(GetStdHandle(STD_ERROR_HANDLE), b, std::min(n, (int)sizeof b - 1), &w, 0);
}

void die(const char *fmt, ...) {
    va_list v;
    va_start(v, fmt);
    fprintf(stderr, "cider: ");
    vfprintf(stderr, fmt, v);
    fprintf(stderr, "\n");
    va_end(v);
    process_exit(127);
}

bool readable(u64 a) {
    MEMORY_BASIC_INFORMATION m;
    return VirtualQuery((void *)a, &m, sizeof m) && m.State == MEM_COMMIT &&
           !(m.Protect & (PAGE_NOACCESS | PAGE_GUARD));
}

// Where our own code was, with names from the .pdb.
void host_backtrace(CONTEXT c) {
    SymInitialize(GetCurrentProcess(), nullptr, TRUE);
    for (int i = 0; i < 40 && c.Rip; i++) {
        alignas(SYMBOL_INFO) char b[sizeof(SYMBOL_INFO) + 256];
        auto *s = (SYMBOL_INFO *)b;
        s->SizeOfStruct = sizeof *s;
        s->MaxNameLen = 255;
        DWORD64 d = 0;
        DWORD col = 0;
        IMAGEHLP_LINE64 l = {sizeof l};
        bool named = SymFromAddr(GetCurrentProcess(), c.Rip, &d, s),
             lined = SymGetLineFromAddr64(GetCurrentProcess(), c.Rip, &col, &l);
        fprintf(stderr, "  %llx %s+%llx %s:%lu\n", c.Rip, named ? s->Name : "?", d, lined ? l.FileName : "",
                lined ? l.LineNumber : 0);
        DWORD64 base;
        auto *f = RtlLookupFunctionEntry(c.Rip, &base, nullptr);
        if (!f) {
            if (i || !readable(c.Rsp)) break;
            c.Rip = *(u64 *)c.Rsp;
            c.Rsp += 8;
            continue;
        }
        void *h;
        DWORD64 frame;
        RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, c.Rip, f, &c, &h, &frame, nullptr);
    }
}

void host_backtrace() {
    CONTEXT c;
    RtlCaptureContext(&c);
    host_backtrace(c);
}

extern "C" {
DWORD tls_offset;
u64 ns_per_tick;
u64 realtime_offset;
}
static DWORD tls_slot;

static std::vector<Lock *> &locks() {
    static std::vector<Lock *> l;
    return l;
}

Lock::Lock() : SRWLOCK(SRWLOCK_INIT) { locks().push_back(this); }

// In no particular order, so never wait for one while holding others
void locks_take() {
    for (size_t i = 0; i < locks().size();) {
        if (TryAcquireSRWLockExclusive(locks()[i])) {
            i++;
        } else {
            while (i)
                locks()[--i]->unlock();
            Sleep(0);
        }
    }
}

void locks_release() {
    for (Lock *l : locks())
        l->unlock();
}

static Lock threads_lock;
static std::vector<Thread *> threads;

Thread *self() { return (Thread *)TlsGetValue(tls_slot); }

// ---- time ----
static void clock_init() {
    int r[4];
    __cpuid(r, 0);
    double hz = 0;
    if (r[0] >= 0x15) {
        __cpuid(r, 0x15);
        if (r[0] && r[1] && r[2]) hz = (double)(u32)r[2] * (u32)r[1] / (u32)r[0];
    }
    if (!hz) { // no exact value from the CPU: measure for 20 ms
        LARGE_INTEGER f, a, b;
        QueryPerformanceFrequency(&f);
        QueryPerformanceCounter(&a);
        u64 t = __rdtsc();
        Sleep(20);
        QueryPerformanceCounter(&b);
        hz = (double)(__rdtsc() - t) * f.QuadPart / (b.QuadPart - a.QuadPart);
    }
    ns_per_tick = (u64)(1e9 / hz * 4294967296.0);
    FILETIME ft;
    GetSystemTimePreciseAsFileTime(&ft);
    realtime_offset = (((u64)ft.dwHighDateTime << 32 | ft.dwLowDateTime) - UNIX_EPOCH) * 100 - clock_ns(1);
}

u64 clock_ns(int c) {
    if (c == 2 || c == 3) { // process and thread CPU time
        FILETIME a, b, k, u;
        if (c == 2)
            GetProcessTimes(GetCurrentProcess(), &a, &b, &k, &u);
        else
            GetThreadTimes(GetCurrentThread(), &a, &b, &k, &u);
        return ((u64)k.dwHighDateTime << 32 | k.dwLowDateTime) * 100 +
               ((u64)u.dwHighDateTime << 32 | u.dwLowDateTime) * 100;
    }
    u64 hi, lo = _umul128(__rdtsc(), ns_per_tick, &hi);
    u64 mono = __shiftright128(lo, hi, 32);
    return c == 0 || c == 5 ? mono + realtime_offset : mono;
}

// ---- thread objects ----
Thread *thread_new() {
    Thread *t = new Thread();
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &t->handle, 0, FALSE,
                    DUPLICATE_SAME_ACCESS);
    t->wake = CreateEventW(0, FALSE, FALSE, 0);
    TlsSetValue(tls_slot, t);
    std::lock_guard g(threads_lock);
    threads.push_back(t);
    return t;
}

void thread_free(Thread *t) {
    {
        std::lock_guard g(threads_lock);
        std::erase(threads, t);
    }
    TlsSetValue(tls_slot, nullptr);
    CloseHandle(t->wake);
    CloseHandle(t->handle);
    delete t;
}

Thread *thread_find(int tid) {
    std::lock_guard g(threads_lock);
    for (Thread *t : threads)
        if (t->tid == tid) return t;
    return nullptr;
}

void thread_each(const std::function<void(Thread *)> &fn) {
    std::lock_guard g(threads_lock);
    for (Thread *t : threads)
        fn(t);
}

static thread_local HANDLE wait_timer;

// Only this thread came along; handles to it and its events are the parent's
void threads_fork() {
    Thread *t = self();
    threads.assign(1, t);
    wait_timer = 0;
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &t->handle, 0, FALSE,
                    DUPLICATE_SAME_ACCESS);
    t->wake = CreateEventW(0, FALSE, FALSE, 0);
    t->pending = 0;
}

void base_init() {
    tls_slot = TlsAlloc();
    if (tls_slot >= 64) die("no TLS slot inside the TEB");
    tls_offset = 0x1480 + tls_slot * 8; // TEB.TlsSlots
    timeBeginPeriod(1);
    clock_init();
}

// ---- waiting ----
std::atomic<u64> process_pending; // signals for the process that every thread blocks

u64 signals_waiting(Thread *t) { return std::atomic_ref(t->pending).load() | process_pending.load(); }

bool interrupted(Thread *t) {
    return t->interrupt ? t->interrupt->load() != 0 : (signals_waiting(t) & ~t->sigmask) != 0;
}

int signal_take(Thread *t, u64 mask) {
    for (;;) {
        u64 p = signals_waiting(t) & mask;
        DWORD bit;
        if (!_BitScanForward64(&bit, p)) return 0;
        u64 b = 1ull << bit;
        if ((std::atomic_ref(t->pending).fetch_and(~b) | process_pending.fetch_and(~b)) & b) return bit + 1;
    }
}

bool wait_wake(Thread *t, i64 ns) {
    if (profile_waits && ns) profile_wait(t, t->futex_addr ? 1 : 2);
    if (ns < 0) {
        WaitForSingleObject(t->wake, INFINITE);
        return true;
    }
    if (ns == 0) return WaitForSingleObject(t->wake, 0) == WAIT_OBJECT_0;
    HANDLE &timer = wait_timer;
    if (!timer) timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    LARGE_INTEGER due;
    due.QuadPart = -std::max<i64>(1, (ns + 99) / 100);
    SetWaitableTimer(timer, &due, 0, 0, 0, FALSE);
    HANDLE h[2] = {t->wake, timer};
    return WaitForMultipleObjects(2, h, FALSE, INFINITE) == WAIT_OBJECT_0;
}
