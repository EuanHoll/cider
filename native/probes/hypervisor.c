// Probe: what would a system call cost if Mac code ran inside a Windows Hypervisor Platform VM?
// Runs a tiny real-mode loop that leaves the VM with `out` and times the round trip.
#include <windows.h>
#include <WinHvPlatform.h>
#include <stdio.h>
#pragma comment(lib, "WinHvPlatform.lib")

int main(void) {
    BOOL present = 0;
    UINT32 n;
    HRESULT hr = WHvGetCapability(WHvCapabilityCodeHypervisorPresent, &present, sizeof present, &n);
    printf("hypervisor platform: hr=%lx present=%d\n", hr, present);
    if (hr || !present) return 0;
    WHV_PARTITION_HANDLE p;
    UINT32 cpus = 1;
    if (WHvCreatePartition(&p) ||
        WHvSetPartitionProperty(p, WHvPartitionPropertyCodeProcessorCount, &cpus, sizeof cpus) ||
        (hr = WHvSetupPartition(p))) {
        printf("setup failed %lx\n", hr);
        return 1;
    }
    unsigned char *mem = VirtualAlloc(0, 0x10000, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    // Out 10h, al; jmp $-2
    mem[0] = 0xE6;
    mem[1] = 0x10;
    mem[2] = 0xEB;
    mem[3] = 0xFC;
    WHvMapGpaRange(p, mem, 0, 0x10000, WHvMapGpaRangeFlagRead | WHvMapGpaRangeFlagWrite | WHvMapGpaRangeFlagExecute);
    WHvCreateVirtualProcessor(p, 0, 0);
    WHV_REGISTER_NAME names[2] = {WHvX64RegisterCs, WHvX64RegisterRip};
    WHV_REGISTER_VALUE v[2] = {0};
    v[0].Segment.Limit = 0xffff;
    v[0].Segment.Attributes = 0x9b;
    v[1].Reg64 = 0;
    WHvSetVirtualProcessorRegisters(p, 0, names, 2, v);
    LARGE_INTEGER f, a, b;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&a);

    enum { N = 200000 };

    int bad = 0;
    for (int i = 0; i < N; i++) {
        WHV_RUN_VP_EXIT_CONTEXT x;
        WHvRunVirtualProcessor(p, 0, &x, sizeof x);
        if (x.ExitReason != WHvRunVpExitReasonX64IoPortAccess) {
            bad++;
            break;
        }
        v[1].Reg64 = x.VpContext.Rip + 2;
        WHvSetVirtualProcessorRegisters(p, 0, names + 1, 1, v + 1);
    }
    QueryPerformanceCounter(&b);
    printf("VM exit + resume: %.2f us (%d bad)\n", (b.QuadPart - a.QuadPart) * 1e6 / f.QuadPart / N, bad);
    return 0;
}
