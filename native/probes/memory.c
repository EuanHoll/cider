// Probe: how fine can Windows place memory? Uses placeholders (Windows 10 1803+).
#include <windows.h>
#include <stdio.h>
#pragma comment(lib, "onecore.lib")

static void check(const char *name, int ok) {
    DWORD e = GetLastError();
    if (ok)
        printf("%-66s yes\n", name);
    else
        printf("%-66s NO (error %lu)\n", name, e);
}

int main(void) {
    HANDLE me = GetCurrentProcess();
    DWORD old;
    char *r = VirtualAlloc2(me, 0, 1 << 20, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER, PAGE_NOACCESS, 0, 0);
    check("split a placeholder at 4 KiB (not 64 KiB) boundary",
          VirtualFree(r + 0x1000, 0x1000, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER));
    char *p =
        VirtualAlloc2(me, r + 0x1000, 0x1000, MEM_RESERVE | MEM_COMMIT | MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0, 0);
    check("private memory at a 4 KiB aligned fixed address", p == r + 0x1000);
    HANDLE s = CreateFileMappingA(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, 0, 1 << 20, 0);
    check("split again", VirtualFree(r + 0x3000, 0x1000, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER));
    char *v = MapViewOfFile3(s, me, r + 0x3000, 0x5000, 0x1000, MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0, 0);
    check("shared section view: 4 KiB address, 4 KiB offset, 4 KiB size", v == r + 0x3000);
    char *w = MapViewOfFile(s, FILE_MAP_ALL_ACCESS | FILE_MAP_EXECUTE, 0, 0, 0);
    if (v) {
        v[5] = 42;
        check("both views share bytes", w[0x5005] == 42);
    }
    check("RWX private memory (JIT)", VirtualAlloc(0, 1 << 16, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE) != 0);
    check("RW view + RX view of one section (dual-mapped JIT)",
          MapViewOfFile(s, FILE_MAP_READ | FILE_MAP_EXECUTE, 0, 0, 0) != 0);
    check("change protection of one 4 KiB page", VirtualProtect(w + 0x2000, 0x1000, PAGE_READONLY, &old));
    check("reserve at 0x100000000 (default Mach-O base)",
          VirtualAlloc((void *)0x100000000, 1 << 16, MEM_RESERVE, PAGE_NOACCESS) != 0);
    check("reserve at 0x7fffffe00000 (macOS commpage)",
          VirtualAlloc((void *)0x7fffffe00000, 0x10000, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE) != 0);
    check("reserve 1 TiB without commit", VirtualAlloc(0, 1ull << 40, MEM_RESERVE, PAGE_NOACCESS) != 0);
    // Can a hole be punched into private memory that is in use, and a shared view put there?
    char *q = VirtualAlloc2(me, 0, 1 << 20, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER, PAGE_NOACCESS, 0, 0);
    VirtualAlloc2(me, q, 1 << 20, MEM_RESERVE | MEM_REPLACE_PLACEHOLDER, PAGE_NOACCESS, 0, 0);
    VirtualAlloc(q, 1 << 20, MEM_COMMIT, PAGE_READWRITE);
    q[0x4000] = 1;
    q[0x6000] = 2;
    check("punch a 4 KiB hole into private memory in use",
          VirtualFree(q + 0x5000, 0x1000, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER));
    char *h = MapViewOfFile3(s, me, q + 0x5000, 0x5000, 0x1000, MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0, 0);
    check("shared view in that hole, neighbours intact",
          h == q + 0x5000 && h[5] == 42 && q[0x4000] == 1 && q[0x6000] == 2);
    check("decommit and recommit one page next to it",
          VirtualFree(q + 0x6000, 0x1000, MEM_DECOMMIT) &&
              VirtualAlloc(q + 0x6000, 0x1000, MEM_COMMIT, PAGE_READWRITE) && q[0x6000] == 0);
    check("unmap the view back to a placeholder", UnmapViewOfFile2(me, h, MEM_PRESERVE_PLACEHOLDER));
    check("private page there again",
          VirtualAlloc2(me, q + 0x5000, 0x1000, MEM_RESERVE | MEM_COMMIT | MEM_REPLACE_PLACEHOLDER, PAGE_READWRITE, 0,
                        0) != 0);
    check("one commit call across separate allocations",
          VirtualAlloc(q + 0x4000, 0x3000, MEM_COMMIT, PAGE_READWRITE) != 0);
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    printf("user address range %p..%p\n", si.lpMinimumApplicationAddress, si.lpMaximumApplicationAddress);
    return 0;
}
