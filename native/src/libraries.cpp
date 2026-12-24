// Windows libraries in place of Linux ones that Darling's Metal, and with it WebGL, loads: "libvulkan.so.1" is
// Windows' own vulkan-1.dll, which every graphics driver installs; "libLLVM-21.so", which reads compiled shaders, is
// our cider-llvm.dll (scripts/build-llvm.cmd). Each function gets a few bytes of Mac code that enter the host with
// its number; the arguments are all 8 bytes wide on both sides, so they only change places.
#include "host.h"
#include <map>

extern "C" u64 call_slots(u64, const u64 *, u64);

namespace {
// floats: how many follow the first argument; real: it returns one
struct Function {
    u64 address;
    u8 floats;
    bool lookup, real;
};

Lock lock;
std::vector<Function> functions;
std::map<u64, u64> stubs;
HMODULE vulkan, llvm;

// Metal has a thread that waits in here for the graphics card, forever when nothing is drawn. WebKit's allocator
// stops all threads now and then, by a signal, with its lock taken: each wait for the memory of the page stood still
// until the next picture, which needed memory. So one more semaphore is waited for, and library_interrupt() ends the
// wait with it.
struct WaitInfo {
    u32 type;
    const void *next;
    u32 any, count;
    const u64 *semaphores, *values;
};

struct Breaker {
    void *device;
    u64 semaphore;
    u64 value;
    bool rung;
};

Lock breakers;
std::map<Thread *, Breaker> waiting;
std::map<void *, std::vector<u64>> spare;

template <class T> T vk(const char *name) { return (T)GetProcAddress(vulkan, name); }

int wait_semaphores(void *device, const WaitInfo *i, u64 timeout) {
    static auto wait = vk<int (*)(void *, const WaitInfo *, u64)>("vkWaitSemaphores");
    static auto create = vk<int (*)(void *, const void *, const void *, u64 *)>("vkCreateSemaphore");
    static auto look = vk<int (*)(void *, u64, u64 *)>("vkGetSemaphoreCounterValue");
    // Only Indium's loop asks again after a time-out. The others wait for work that is under way.
    Thread *t = self();
    RegionInfo caller;
    if (i->count > 1 && !(i->any & 1) || !timeout || !vm_query(t->rip, caller) ||
        caller.name.find("libindium") == std::string::npos)
        return wait(device, i, timeout);
    Breaker b = {device};
    {
        std::lock_guard g(breakers);
        auto &s = spare[device];
        if (!s.empty()) {
            b.semaphore = s.back();
            s.pop_back();
        }

        struct {
            u32 type;
            const void *next;
            u32 kind;
            u64 value;
        } timeline = {1000207002, 0, 1, 0};

        struct {
            u32 type;
            const void *next;
            u32 flags;
        } info = {9, &timeline, 0};

        if (!b.semaphore && create(device, &info, nullptr, &b.semaphore) || look(device, b.semaphore, &b.value))
            return wait(device, i, timeout);
        b.value++;
        waiting[t] = b;
    }
    std::vector<u64> s(i->semaphores, i->semaphores + i->count), v(i->values, i->values + i->count);
    s.push_back(b.semaphore);
    v.push_back(b.value);
    WaitInfo more = *i;
    more.any = 1;
    more.count++;
    more.semaphores = s.data();
    more.values = v.data();
    int r = interrupted(t) ? 2 : wait(device, &more, timeout);
    std::lock_guard g(breakers);
    if (waiting[t].rung) r = 2;
    waiting.erase(t);
    spare[device].push_back(b.semaphore);
    return r;
}

void destroy_device(void *device, const void *allocator) {
    {
        std::lock_guard g(breakers);
        for (u64 s : spare[device])
            vk<void (*)(void *, u64, const void *)>("vkDestroySemaphore")(device, s, nullptr);
        spare.erase(device);
    }
    vk<void (*)(void *, const void *)>("vkDestroyDevice")(device, allocator);
}

// Finished pictures come back from the graphics card through memory that the processor may see. The first kind on the
// card's list is meant for writing only: reading from it is many times slower (moving around in one of Figma's files,
// 1920x940: 16 pictures a second instead of 39). The same memory with the processor's cache is taken instead, where
// there is one.
struct MemoryKinds {
    u32 count;

    struct {
        u32 flags, heap;
    } kind[32];
};

MemoryKinds kinds; // of the card asked last; written before the first memory is taken

void memory_kinds(void *card, void *to) {
    vk<void (*)(void *, void *)>("vkGetPhysicalDeviceMemoryProperties")(card, to);
    memcpy(&kinds, to, sizeof kinds);
}

void memory_kinds2(void *card, void *to) {
    vk<void (*)(void *, void *)>("vkGetPhysicalDeviceMemoryProperties2")(card, to);
    memcpy(&kinds, (u8 *)to + 16, sizeof kinds);
}

int allocate_memory(void *device, const void *info, const void *allocator, u64 *memory) {
    struct {
        u32 type;
        const void *next;
        u64 size;
        u32 kind;
    } i;

    memcpy(&i, info, sizeof i);
    static auto allocate = vk<int (*)(void *, const void *, const void *, u64 *)>("vkAllocateMemory");
    static bool plain = GetEnvironmentVariableA("CIDER_PLAIN_VULKAN", nullptr, 0);
    // 2 seen by the processor, 4 at once, 8 through its cache
    if (!plain && i.kind < kinds.count && kinds.kind[i.kind].flags == 6) {
        for (u32 k = 0; k < kinds.count && k < 32; k++) {
            if (kinds.kind[k].flags == 14 && kinds.kind[k].heap == kinds.kind[i.kind].heap) {
                i.kind = k;
                if (!allocate(device, &i, allocator, memory)) return 0;
                break;
            }
        }
    }
    return allocate(device, info, allocator, memory);
}

u64 stub(u64 address, const char *name) {
    if (!address) return 0;
    if (!strcmp(name, "vkDestroyDevice")) address = (u64)destroy_device;
    if (!strcmp(name, "vkAllocateMemory")) address = (u64)allocate_memory;
    if (!strcmp(name, "vkGetPhysicalDeviceMemoryProperties")) address = (u64)memory_kinds;
    if (!strncmp(name, "vkGetPhysicalDeviceMemoryProperties2", 36)) address = (u64)memory_kinds2;
    if (!strcmp(name, "vkWaitSemaphores") || !strcmp(name, "vkWaitSemaphoresKHR")) address = (u64)wait_semaphores;
    std::lock_guard g(lock);
    u64 &s = stubs[address];
    if (s) return s;
    u32 n = (u32)functions.size(), nr = NR_ELFCALL | n << 8 | 38;
    if (n > 0xffff) return 0;
    functions.push_back({address,
                         (u8)(!strcmp(name, "vkCmdSetDepthBias")     ? 3
                              : !strcmp(name, "vkCmdSetDepthBounds") ? 2
                              : !strcmp(name, "vkCmdSetLineWidth")   ? 1
                                                                     : 0),
                         !strcmp(name, "vkGetInstanceProcAddr") || !strcmp(name, "vkGetDeviceProcAddr"),
                         !strcmp(name, "LLVMConstRealGetDouble")});
    // The same code as in elf_calls_table()
    std::vector<u8> c = {0x49, 0x89, 0xca, 0x59, 0xb8, (u8)nr, (u8)(nr >> 8), (u8)(nr >> 16), (u8)(nr >> 24)};
    jump_to(c, (u64)host_entry);
    return s = (u64)stub_alloc(c);
}
} // namespace

void library_interrupt(Thread *t) {
    std::lock_guard g(breakers);
    auto i = waiting.find(t);
    if (i == waiting.end() || i->second.rung) return;
    static auto ring = vk<int (*)(void *, const void *)>("vkSignalSemaphore");

    struct {
        u32 type;
        const void *next;
        u64 semaphore, value;
    } info = {1000207005, 0, i->second.semaphore, i->second.value};

    i->second.rung = !ring(i->second.device, &info);
}

u64 library_open(const char *name) {
    std::lock_guard g(lock);
    // Other programs' overlays (games, recording) have no business in a web page's pictures
    if (!strcmp(name, "libvulkan.so.1")) {
        if (!vulkan) {
            SetEnvironmentVariableA("VK_LOADER_LAYERS_DISABLE", "~implicit~");
            vulkan = LoadLibraryExW(L"vulkan-1.dll", 0, LOAD_LIBRARY_SEARCH_SYSTEM32);
        }
        return (u64)vulkan;
    }
    if (!strcmp(name, "libLLVM-21.so")) {
        if (!llvm) {
            llvm = LoadLibraryExW(L"cider-llvm.dll", 0,
                                  LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
        }
        return (u64)llvm;
    }
    return 0;
}

u64 library_find(u64 library, const char *name) {
    return library && (library == (u64)vulkan || library == (u64)llvm)
               ? stub((u64)GetProcAddress((HMODULE)library, name), name)
               : 0;
}

u64 library_call(Thread *t, u32 n, const u64 *a) {
    Function f;
    {
        std::lock_guard g(lock);
        f = functions[n];
    }
    // That one would call back into Mac code
    if (f.lookup)
        return strstr((char *)a[1], "DebugUtilsMessenger") ? 0 : stub(call_slots(f.address, a, 2), (char *)a[1]);
    // The longest has 11 arguments
    u64 s[12];
    memcpy(s, a, 6 * 8);
    memcpy(s + 6, (void *)t->rsp, 6 * 8);
    for (int i = 0; i < f.floats; i++)
        s[1 + i] = *(u64 *)&t->xmm[i];
    if (f.real) {
        double d = ((double (*)(u64, const u64 *, u64))call_slots)(f.address, s, 12);
        t->xmm[0] = _mm_castpd_ps(_mm_set_sd(d));
        return 0;
    }
    return call_slots(f.address, s, 12);
}
