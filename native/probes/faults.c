// Probe: (1) does Windows' exception dispatch overwrite the 128-byte SysV red zone, and does it
// work on a stack Windows does not know? (2) what does an FS-reset fault cost to repair?
#include <windows.h>
#include <intrin.h>
#include <immintrin.h>
#include <stdio.h>
int redzone(void *stack_top);
static __declspec(align(64)) unsigned __int64 tsd[1024];

static LONG CALLBACK veh(EXCEPTION_POINTERS *e) {
    if (e->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) return EXCEPTION_CONTINUE_SEARCH;
    if (*(unsigned char *)e->ContextRecord->Rip != 0x64) return EXCEPTION_CONTINUE_SEARCH;
    _writefsbase_u64((unsigned __int64)tsd); // the base survives NtContinue unless we are switched out
    return EXCEPTION_CONTINUE_EXECUTION;
}

int main(void) {
    AddVectoredExceptionHandler(1, veh);
    char *st = VirtualAlloc(0, 1 << 20, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    int worst = 0;
    LARGE_INTEGER f, a, b;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&a);

    enum { N = 100000 };

    for (int i = 0; i < N; i++) {
        int c = redzone(st + (1 << 20) - 4096 - 8 * (i & 7));
        if (c > worst) worst = c;
    }
    QueryPerformanceCounter(&b);
    printf("red-zone words damaged by a fault: worst %d of 16 (over %d faults, own stack)\n", worst, N);
    printf("fault + repair + resume: %.2f us\n", (b.QuadPart - a.QuadPart) * 1e6 / f.QuadPart / N);
    return 0;
}
