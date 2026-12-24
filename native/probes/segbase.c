// Probe: is wrfsbase/wrgsbase usable on this Windows, and which events lose the value?
// Prints one line per event with how often FS and GS kept what we wrote.
#include <windows.h>
#include <intrin.h>
#include <immintrin.h>
#include <stdio.h>

static __declspec(align(64)) unsigned char fsblk[8192], gsblk[8192];
static unsigned __int64 teb;
typedef LONG(NTAPI *NtYield)(void);
static NtYield yield_;
static volatile LONG apcs, ex_fs, ex_gs;

static void busy(double ms) {
    LARGE_INTEGER f, a, b;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&a);
    do
        QueryPerformanceCounter(&b);
    while ((b.QuadPart - a.QuadPart) * 1000.0 / f.QuadPart < ms);
}

static unsigned __int64 spin(unsigned __int64 n) {
    volatile unsigned __int64 i;
    for (i = 0; i < n; i++)
        ;
    return i;
}

typedef void (*Ev)(void);

static void e_none(void) {}

static void e_yield(void) { yield_(); }

static void e_sleep(void) { Sleep(1); }

// ~pre-emption only, no system call
static void e_spin(void) { spin(20000000); }

static void CALLBACK apc(ULONG_PTR p) { apcs++; }

static void e_apc(void) {
    QueueUserAPC(apc, GetCurrentThread(), 0);
    SleepEx(0, TRUE);
}

static LONG CALLBACK veh(EXCEPTION_POINTERS *e) {
    if (e->ExceptionRecord->ExceptionCode != STATUS_BREAKPOINT) return EXCEPTION_CONTINUE_SEARCH;
    ex_fs += _readfsbase_u64() == (unsigned __int64)fsblk;
    e->ContextRecord->Rip++;
    return EXCEPTION_CONTINUE_EXECUTION;
}

static void e_exc(void) { __debugbreak(); }

// GS must be the TEB while Windows user-mode code runs, so "GS changed" is only tested
// around events that do not run any: a pure spin and the bare yield system call.
static int gs_try(Ev ev) {
    _writegsbase_u64((unsigned __int64)gsblk);
    ev();
    unsigned __int64 g = _readgsbase_u64();
    _writegsbase_u64(teb);
    return g == (unsigned __int64)gsblk;
}

static void gs_spin(void) { spin(20000000); }

static void line(const char *name, Ev ev, int n) {
    int keep = 0;
    for (int i = 0; i < n; i++) {
        _writefsbase_u64((unsigned __int64)fsblk);
        ev();
        keep += _readfsbase_u64() == (unsigned __int64)fsblk;
    }
    printf("FS across %-28s kept %d/%d\n", name, keep, n);
}

static DWORD WINAPI hog(void *p) {
    while (!*(volatile LONG *)p)
        spin(1000);
    return 0;
}

static DWORD WINAPI ctxthread(void *p) {
    _writefsbase_u64((unsigned __int64)fsblk);
    while (!*(volatile LONG *)p)
        ;
    return _readfsbase_u64() == (unsigned __int64)fsblk;
}

int main(void) {
    int r[4];
    __cpuidex(r, 7, 0);
    printf("cpu fsgsbase=%d, windows says enabled=%d\n", r[1] & 1, IsProcessorFeaturePresent(22));
    yield_ = (NtYield)GetProcAddress(GetModuleHandleA("ntdll"), "NtYieldExecution");
    teb = (unsigned __int64)NtCurrentTeb();
    printf("at start: fs=%llx gs=%llx teb=%llx\n", _readfsbase_u64(), _readgsbase_u64(), teb);
    AddVectoredExceptionHandler(1, veh);
    line("nothing", e_none, 1000);
    line("NtYieldExecution", e_yield, 1000);
    line("Sleep(1)", e_sleep, 100);
    line("user APC", e_apc, 1000);
    line("exception + VEH resume", e_exc, 1000);
    printf("   inside the handler FS was ours %ld/1000\n", ex_fs);
    line("20M spins, idle machine", e_spin, 20);
    volatile LONG stop = 0;
    HANDLE t = CreateThread(0, 0, ctxthread, (void *)&stop, 0, 0);
    int bad = 0;
    for (int i = 0; i < 1000; i++) {
        CONTEXT c;
        c.ContextFlags = CONTEXT_FULL | CONTEXT_SEGMENTS;
        SuspendThread(t);
        if (!GetThreadContext(t, &c) || !SetThreadContext(t, &c)) bad++;
        ResumeThread(t);
    }
    stop = 1;
    WaitForSingleObject(t, INFINITE);
    DWORD ok;
    GetExitCodeThread(t, &ok);
    printf("FS across 1000 Suspend/Get/SetThreadContext (%d failed): kept=%lu\n", bad, ok);

    // Force real context switches: pin many hogs to our CPU.
    SetThreadAffinityMask(GetCurrentThread(), 1);
    stop = 0;
    HANDLE h[4];
    for (int i = 0; i < 4; i++) {
        h[i] = CreateThread(0, 0, hog, (void *)&stop, 0, 0);
        SetThreadAffinityMask(h[i], 1);
    }
    line("20M spins, CPU shared by 5", e_spin, 20);
    line("Sleep(1), CPU shared by 5", e_sleep, 50);
    int k = 0, y = 0;
    for (int i = 0; i < 20; i++)
        k += gs_try(gs_spin);
    for (int i = 0; i < 1000; i++)
        y += gs_try(e_yield);
    printf("GS across 20M spins, CPU shared by 5   kept %d/20\n", k);
    printf("GS across NtYieldExecution             kept %d/1000\n", y);
    stop = 1;
    WaitForMultipleObjects(4, h, TRUE, INFINITE);
    unsigned __int64 a = __rdtsc();
    for (int i = 0; i < 1000000; i++)
        _writefsbase_u64((unsigned __int64)fsblk);
    printf("wrfsbase: %.1f cycles\n", (__rdtsc() - a) / 1e6);
    return 0;
}
