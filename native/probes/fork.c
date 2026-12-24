// Probe: can Windows copy a running process, as fork() does? Tries ntdll's RtlCloneUserProcess and checks what the
// copy can still do: its own memory, memory shared with the parent, handles, new threads, faults, memory at fixed
// places.
#include <windows.h>
#include <intrin.h>
#include <stdio.h>
#pragma comment(lib, "onecore.lib")
#pragma comment(lib, "ntdll.lib")

typedef struct {
    ULONG length;
    HANDLE process, thread, pid, tid;
    char image[64];
} Info;

// 0x129: in the copy
extern LONG __stdcall RtlCloneUserProcess(ULONG flags, void *process_sd, void *thread_sd, HANDLE debug, Info *);

static double now(void) {
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return 1e6 * t.QuadPart / f.QuadPart;
}

static volatile LONG *shared;
static int private_ = 1;
static char *arena;

static void say(int ok, const char *what) {
    char b[200];
    int n = sprintf(b, "  copy: %-60s %s\n", what, ok ? "yes" : "NO");
    DWORD w;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), b, n, &w, 0);
}

static DWORD WINAPI thread(void *p) {
    *(volatile int *)p = 5;
    return 0;
}

static LONG CALLBACK on_fault(EXCEPTION_POINTERS *e) {
    void *a = (void *)e->ExceptionRecord->ExceptionInformation[1];
    if (e->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) return 0;
    return VirtualAlloc(a, 4096, MEM_COMMIT, PAGE_READWRITE) ? EXCEPTION_CONTINUE_EXECUTION : 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, 0, _IONBF, 0);
    int mib = argc > 1 ? atoi(argv[1]) : 64;
    AddVectoredExceptionHandler(1, on_fault);
    HANDLE s = CreateFileMappingA(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, 65536, 0);
    shared = MapViewOfFile(s, FILE_MAP_ALL_ACCESS, 0, 0, 0);
    arena = VirtualAlloc2(0, (void *)0x100000000000, 1ull << 40, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER, PAGE_NOACCESS,
                          0, 0);
    VirtualFree(arena, (SIZE_T)mib << 20, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
    VirtualAlloc2(0, arena, (SIZE_T)mib << 20, MEM_RESERVE | MEM_COMMIT | MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0,
                  0);
    memset(arena, 3, (SIZE_T)mib << 20);
    char *view = arena + ((SIZE_T)mib << 20);
    VirtualFree(view, 65536, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
    int placed = MapViewOfFile3(s, 0, view, 0, 65536, MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0, 0) != 0;
    SECURITY_ATTRIBUTES in = {sizeof in, 0, TRUE};
    HANDLE ev = CreateEventA(&in, 0, 0, 0), parent;
    DuplicateHandle(GetCurrentProcess(), GetCurrentProcess(), GetCurrentProcess(), &parent, 0, TRUE,
                    DUPLICATE_SAME_ACCESS);
    HANDLE plain = CreateEventA(0, 0, 0, 0);
    for (int round = 0; round < 5; round++) {
        Info i = {sizeof i};
        double t = now();
        LONG r = RtlCloneUserProcess(2 /* inherit handles */, 0, 0, 0, &i);
        if (r == 0x129) { // the copy
            shared[1] = GetCurrentProcessId();
            SetEvent(ev);
            if (round < 4) TerminateProcess(GetCurrentProcess(), 7);
            say(arena[1234567] == 3, "sees the parent's memory");
            arena[1234567] = 9;
            private_ = 2;
            say(1, "writes to it");
            say(shared[0] == 42 && placed && *(LONG *)view == 42, "still has the shared views, also at a fixed place");
            void *m = VirtualAlloc(0, 1 << 20, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
            say(m != 0, "allocates memory");
            char *next = view + 65536;
            VirtualFree(next, 8192, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
            say(VirtualAlloc2(0, next, 8192, MEM_RESERVE | MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0, 0) != 0,
                "allocates in the reserved area");
            next[5] = 1;
            say(next[5] == 1, "handles a fault");
            say(malloc(100000) != 0, "malloc");
            HANDLE mine = 0;
            say(DuplicateHandle(parent, plain, GetCurrentProcess(), &mine, 0, 0, DUPLICATE_SAME_ACCESS),
                "fetches a handle that was not inheritable");
            SetEvent(mine);
            volatile int x = 0;
            HANDLE th = CreateThread(0, 0, thread, (void *)&x, 0, 0);
            say(th && WaitForSingleObject(th, 2000) == 0 && x == 5, "starts a thread");
            HANDLE f =
                CreateFileA("build/probes/fork.tmp", GENERIC_WRITE, 0, 0, CREATE_ALWAYS, FILE_FLAG_DELETE_ON_CLOSE, 0);
            say(f != INVALID_HANDLE_VALUE, "opens a file");
            shared[2] = 1;
            TerminateProcess(GetCurrentProcess(), 7);
        }
        if (r) {
            printf("RtlCloneUserProcess: %lx\n", r);
            return 1;
        }
        *(LONG *)view = 42;
        WaitForSingleObject(ev, 5000);
        double ready = now() - t;
        ResumeThread(i.thread);
        WaitForSingleObject(i.process, 10000);
        DWORD code;
        GetExitCodeProcess(i.process, &code);
        printf("round %d: the copy answered after %.0f us (%d MiB), pid %ld, exit %lu\n", round, ready, mib, shared[1],
               code);
        if (round == 4) {
            printf("parent unchanged: %s; the copy's event arrived: %s\n",
                   arena[1234567] == 3 && private_ == 1 ? "yes" : "NO",
                   WaitForSingleObject(plain, 0) == 0 ? "yes" : "NO");
        }
    }
    return 0;
}
