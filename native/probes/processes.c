// Probe: what would it cost to keep the Mach side in a server process of its own, and can that server do what it must
// to the programs (read, map and change their memory, give them file handles, stop their threads)? Starts itself as
// the client.
#include <windows.h>
#include <stdio.h>
#pragma comment(lib, "onecore.lib")
#pragma comment(lib, "advapi32.lib")

typedef struct {
    volatile LONG64 turn;
    volatile LONG stop;
    char *mem;
    HANDLE got;
} Shared;

static double now(void) {
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return 1e6 * t.QuadPart / f.QuadPart;
}

static void check(const char *name, int ok) {
    DWORD e = GetLastError();
    if (ok)
        printf("%-66s yes\n", name);
    else
        printf("%-66s NO (error %lu)\n", name, e);
}

enum { ROUNDS = 100000, PLACE = 0x40000000 };

int main(int argc, char **argv) {
    char name[64];
    sprintf(name, "Local\\machprobe-%lu", argc > 1 ? strtoul(argv[1], 0, 10) : GetCurrentProcessId());
    HANDLE map = CreateFileMappingA(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, 65536, name);
    Shared *s = MapViewOfFile(map, FILE_MAP_ALL_ACCESS, 0, 0, 0);
    char n[80];
    sprintf(n, "%s-a", name);
    HANDLE ask = CreateEventA(0, 0, 0, n);
    sprintf(n, "%s-b", name);
    HANDLE answer = CreateEventA(0, 0, 0, n);
    if (argc > 1) { // the client
        s->mem = VirtualAlloc(0, 1 << 20, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
        memset(s->mem, 5, 1 << 20);
        SetEvent(answer);
        for (int i = 0; i < ROUNDS; i++) {
            WaitForSingleObject(ask, INFINITE);
            SetEvent(answer);
        }
        for (int i = 1; i <= ROUNDS; i++) {
            while (s->turn != 2 * i - 1)
                YieldProcessor();
            s->turn = 2 * i;
        }
        WaitForSingleObject(ask, INFINITE);
        DWORD w;
        int ok = WriteFile(s->got, "x", 1, &w, 0) && *(int *)(ULONG_PTR)PLACE
        == 1234;
        s->stop = ok ? 1 : 2;
        SetEvent(answer);
        for (;;)
            s->turn++;
    }
    char cmd[MAX_PATH + 32], exe[MAX_PATH];
    GetModuleFileNameA(0, exe, MAX_PATH);
    sprintf(cmd, "\"%s\" %lu", exe, GetCurrentProcessId());
    STARTUPINFOA si = {sizeof si};
    PROCESS_INFORMATION p;
    double t = now();
    if (!CreateProcessA(exe, cmd, 0, 0, FALSE, 0, 0, 0, &si, &p)) return 1;
    HANDLE job = CreateJobObjectA(0, 0);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION j = {0};
    j.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    SetInformationJobObject(job, JobObjectExtendedLimitInformation, &j, sizeof j);
    AssignProcessToJobObject(job, p.hProcess);
    WaitForSingleObject(answer, INFINITE);
    printf("a new process runs after %.1f ms\n", (now() - t) / 1000);
    t = now();
    for (int i = 0; i < ROUNDS; i++)
        SignalObjectAndWait(ask, answer, INFINITE, FALSE);
    printf("round trip with events:            %.2f us\n", (now() - t) / ROUNDS);
    t = now();
    for (int i = 1; i <= ROUNDS; i++) {
        s->turn = 2 * i - 1;
        while (s->turn != 2 * i)
            YieldProcessor();
    }
    printf("round trip, both sides spinning:   %.2f us\n", (now() - t) / ROUNDS);
    static char buf[1 << 20];
    SIZE_T got;
    t = now();
    for (int i = 0; i < ROUNDS; i++)
        ReadProcessMemory(p.hProcess, s->mem, buf, 256, &got);
    printf("reading 256 bytes of the client:   %.2f us\n", (now() - t) / ROUNDS);
    t = now();
    for (int i = 0; i < 1000; i++)
        ReadProcessMemory(p.hProcess, s->mem, buf, 1 << 20, &got);
    printf("reading 1 MiB of the client:       %.0f us\n", (now() - t) / 1000);
    check("server reserves and commits memory at a fixed address in the client",
          VirtualAlloc2(p.hProcess, (void *)(ULONG_PTR)(PLACE + 0x100000), 65536, MEM_RESERVE | MEM_COMMIT,
                        PAGE_READWRITE, 0, 0) != 0);
    HANDLE sec = CreateFileMappingA(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, 0, 65536, 0);
    int *mine = MapViewOfFile(sec, FILE_MAP_ALL_ACCESS, 0, 0, 0);
    *mine = 1234;
    check("server maps shared memory at a fixed address in the client",
          MapViewOfFile3(sec, p.hProcess, (void *)(ULONG_PTR)PLACE, 0, 0, 0, PAGE_READWRITE, 0, 0) != 0);
    HANDLE r, w;
    CreatePipe(&r, &w, 0, 0);
    check("server hands a file handle to the client",
          DuplicateHandle(GetCurrentProcess(), w, p.hProcess, &s->got, 0, FALSE, DUPLICATE_SAME_ACCESS));
    SignalObjectAndWait(ask, answer, INFINITE, FALSE);
    check("client sees the shared memory and can use the handle", s->stop == 1);
    CONTEXT c;
    c.ContextFlags = CONTEXT_FULL;
    check("server stops a client thread and reads its registers",
          SuspendThread(p.hThread) != (DWORD)-1 && GetThreadContext(p.hThread, &c));
    LONG64 a = s->turn;
    Sleep(50);
    check("  and it stays stopped", a == s->turn);
    TerminateProcess(p.hProcess, 0);
    return 0;
}
