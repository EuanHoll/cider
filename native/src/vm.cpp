// Memory: Linux mmap/munmap/mprotect semantics at 4 KiB granularity on Windows.
// All Mac memory comes from address ranges reserved at start as "placeholders". A page is then either a gap,
// part of a private allocation (committed page by page) or part of a view of a shared section. Any 4 KiB
// range can change between the three, so MAP_FIXED works everywhere.
#include "share.h"
#pragma comment(lib, "onecore.lib")

// copies: a private view, whose pages are copied when written; uses: see park()
struct Region {
    u64 end;
    int prot;
    int flags;
    std::shared_ptr<void> section;
    u64 off;
    bool lazy;
    std::string name;
    u64 file_id;
    bool copies = false;
    u32 uses = 1;
};

enum { PRIVATE, VIEW, COPIES };

// A Windows allocation; what is between them is a gap
struct Block {
    u64 end;
    int view;
};

static std::map<u64, Region> regions; // what the Mac side has mapped
static std::map<u64, Block> blocks;   // how it is backed
static Lock lock_;

struct Guard {
    Guard() { AcquireSRWLockExclusive(&lock_); }

    ~Guard() { ReleaseSRWLockExclusive(&lock_); }
};

static struct Arena {
    u64 lo, hi;
} arenas[] = {
    {0x1000'0000'0000, MAC_END}, // general; includes malloc's fixed 0x6000'0000'0000
    {MAC_LOW, 0x2'0000'0000},    // where programs ask to be; empty if Windows put a stack there
};

static u64 next_addr = arenas[0].lo;

// Larger mappings are committed when touched. Not smaller ones: a stack must be there before its first use, or
// Windows cannot even report the fault
constexpr u64 LAZY = 64u << 20;

static bool in_arena(u64 lo, u64 hi) {
    for (auto &a : arenas)
        if (a.lo < a.hi && lo >= a.lo && hi <= a.hi && lo <= hi) return true;
    return false;
}

void vm_init() {
    for (auto &a : arenas) {
        if (!VirtualAlloc2(GetCurrentProcess(), (void *)a.lo, a.hi - a.lo, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER,
                           PAGE_NOACCESS, 0, 0)) {
            if (&a == arenas) die("cannot reserve %llx-%llx for Mac memory (error %lu)", a.lo, a.hi, GetLastError());
            a.hi = a.lo; // relocatable programs, which is nearly all, go elsewhere
        }
    }
}

static DWORD win_prot(int p, bool copies = false) {
    if (p & P_EXEC) return p & P_WRITE ? copies ? PAGE_EXECUTE_WRITECOPY : PAGE_EXECUTE_READWRITE : PAGE_EXECUTE_READ;
    if (p & P_WRITE) return copies ? PAGE_WRITECOPY : PAGE_READWRITE;
    return p & P_READ ? PAGE_READONLY : PAGE_NOACCESS;
}

// Cuts the entry containing `at` in two, so that `at` is a boundary.
template <class T> static void split(std::map<u64, T> &m, u64 at) {
    auto it = m.upper_bound(at);
    if (it == m.begin()) return;
    --it;
    if (it->first == at || it->second.end <= at) return;
    T tail = it->second;
    if constexpr (std::is_same_v<T, Region>) tail.off += at - it->first;
    it->second.end = at;
    m[at] = tail;
}

extern "C" __declspec(dllimport) LONG __stdcall NtQuerySection(HANDLE, int, void *, SIZE_T, SIZE_T *);
#pragma comment(lib, "ntdll.lib")
static void put_view(u64 lo, u64 hi, HANDLE section, u64 off, int prot, bool copies = false);
static bool make_private(u64 lo, u64 hi);
static bool commit(u64 lo, u64 hi, int prot);

// Shared memory that was just unmapped keeps its view for a second. WebKit's processes hand each other pictures in
// such memory and map it anew for each one, and the first touch of a page in a new view costs a fault: copying a full
// window's picture took 4.8 ms, 0.8 of them for copying. Such a view has a block but no region, so it is not there
// for the Mac side, and whatever takes its place removes it. Safari holds a surface it has shown for a while and
// looks it up again meanwhile. As on a Mac a process then has it at one place (surface_views), which counts its
// users.
struct Parked {
    u64 lo, hi, id, off, since;
    int prot;
    std::shared_ptr<void> section;
};

static std::unordered_map<u64, u64> surface_views; // the memory's number -> where it is
static std::vector<Parked> parked;
static u64 parked_size;
static int parked_by;
static HANDLE parked_event;

static void unpark(size_t i) {
    parked_size -= parked[i].hi - parked[i].lo;
    parked.erase(parked.begin() + i);
}

static void unpark_view(size_t i) {
    UnmapViewOfFile2(GetCurrentProcess(), (void *)parked[i].lo, MEM_PRESERVE_PLACEHOLDER);
    blocks.erase(parked[i].lo);
    unpark(i);
}

static DWORD WINAPI parked_main(void *) {
    for (;;) {
        Sleep(300);
        bool none;
        {
            Guard g;
            while (!parked.empty() && GetTickCount64() - parked[0].since > 1000)
                unpark_view(0);
            none = parked.empty();
            if (none) ResetEvent(parked_event);
        }
        if (none) WaitForSingleObject(parked_event, INFINITE);
    }
}

static const bool new_views = GetEnvironmentVariableA("CIDER_NEW_VIEWS", 0, 0) != 0; // for comparison

// Instead of unmap()
static bool park(u64 lo, u64 hi) {
    if (new_views || hi - lo < 64 << 10 || hi - lo > 64 << 20) return false;
    // Only plain memory, not a file
    auto r = regions.find(lo);
    auto b = blocks.find(lo);
    if (r == regions.end() || b == blocks.end() || r->second.end != hi || b->second.end != hi ||
        b->second.view != VIEW || !r->second.section || !r->second.file_id || r->second.file_id & 0x40000000)
        return false;
    if (r->second.uses > 1) {
        r->second.uses--;
        return true;
    }
    // fork() leaves the thread behind
    if (parked_by != my_pid) {
        parked_event = CreateEventW(0, TRUE, FALSE, 0);
        HANDLE t = CreateThread(0, 1 << 18, parked_main, 0, STACK_SIZE_PARAM_IS_A_RESERVATION, 0);
        if (!t) return false;
        CloseHandle(t);
        parked_by = my_pid;
    }
    while (!parked.empty() && (parked_size + hi - lo > 128 << 20 || parked.size() >= 200))
        unpark_view(0);
    if (parked.empty()) SetEvent(parked_event);
    parked.push_back({lo, hi, r->second.file_id, r->second.off, GetTickCount64(), r->second.prot, r->second.section});
    parked_size += hi - lo;
    regions.erase(r);
    return true;
}

// 0: none
static u64 take_parked(u64 len, u64 id, u64 off, HANDLE section, int prot) {
    for (size_t i = parked.size(); i--;) {
        if (auto &p = parked[i];
            p.id == id && p.off == off && p.hi - p.lo == len && CompareObjectHandles(p.section.get(), section)) {
            u64 at = p.lo;
            if (p.prot != prot) commit(at, at + len, prot);
            unpark(i);
            return at;
        }
    }
    return 0;
}

// Removes the shared views that touch [lo, hi); the parts outside are mapped again.
static void drop_views(u64 lo, u64 hi) {
    for (auto it = blocks.lower_bound(lo) == blocks.begin() ? blocks.begin() : std::prev(blocks.lower_bound(lo));
         it != blocks.end() && it->first < hi;) {
        u64 a = it->first, b = it->second.end;
        if (!it->second.view || b <= lo) {
            ++it;
            continue;
        }
        bool copies = it->second.view == COPIES;
        std::pair<u64, u64> parts[] = {{a, std::min(b, lo)}, {std::max(a, hi), b}};
        std::vector<u8> kept[2];
        DWORD old;
        if (copies) {
            for (int i = 0; i < 2; i++) {
                if (auto [x, y] = parts[i]; x < y) {
                    VirtualProtect((void *)x, y - x, PAGE_EXECUTE_READ, &old);
                    kept[i].assign((u8 *)x, (u8 *)y);
                }
            }
        }
        UnmapViewOfFile2(GetCurrentProcess(), (void *)a, MEM_PRESERVE_PLACEHOLDER);
        it = blocks.erase(it);
        for (size_t i = 0; i < parked.size(); i++) {
            if (parked[i].lo == a) {
                unpark(i);
                break;
            }
        }
        for (auto &part : parts) {
            if (part.first >= part.second) continue;
            split(regions, part.first);
            split(regions, part.second);
            if (copies) { // pages may have been written: what stays becomes private memory
                make_private(part.first, part.second);
                commit(part.first, part.second, P_READ | P_WRITE);
                auto &k = kept[&part - parts];
                memcpy((void *)part.first, k.data(), k.size());
                for (auto r = regions.lower_bound(part.first); r != regions.end() && r->first < part.second; ++r) {
                    r->second.section = nullptr;
                    r->second.copies = false;
                    commit(r->first, r->second.end, r->second.prot);
                }
                continue;
            }
            auto r = regions.find(part.first);
            if (r != regions.end() && r->second.section)
                put_view(part.first, part.second, r->second.section.get(), r->second.off, r->second.prot);
        }
        it = blocks.lower_bound(b);
    }
}

// Makes [lo, hi) private memory, as far as it is not yet.
static bool make_private(u64 lo, u64 hi) {
    drop_views(lo, hi);
    for (u64 at = lo; at < hi;) {
        auto it = blocks.upper_bound(at);
        if (it != blocks.begin() && std::prev(it)->second.end > at) {
            at = std::prev(it)->second.end;
            continue;
        }
        u64 end = it == blocks.end() ? hi : std::min(hi, it->first);
        // Cut the placeholder; fails if it already fits
        VirtualFree((void *)at, end - at, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
        if (!VirtualAlloc2(GetCurrentProcess(), (void *)at, end - at, MEM_RESERVE | MEM_REPLACE_PLACEHOLDER,
                           PAGE_NOACCESS, 0, 0)) {
            trace("vm: reserve %llx-%llx failed: %lu\n", at, end, GetLastError());
            return false;
        }
        blocks[at] = {end, PRIVATE};
        at = end;
    }
    return true;
}

// Makes [lo, hi) one single gap.
static void make_gap(u64 lo, u64 hi) {
    drop_views(lo, hi);
    int pieces = 0;
    split(blocks, lo);
    split(blocks, hi);
    for (auto it = blocks.lower_bound(lo); it != blocks.end() && it->first < hi; it = blocks.erase(it)) {
        VirtualFree((void *)it->first, it->second.end - it->first, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
        pieces++;
    }
    // The range may now span several placeholders, whose edges are not ours: cut both ends, then join.
    MEMORY_BASIC_INFORMATION m;
    for (u64 edge : {lo, hi}) {
        VirtualQuery((void *)edge, &m, sizeof m);
        if (m.State == MEM_RESERVE && (u64)m.AllocationBase < edge)
            VirtualFree(m.AllocationBase, edge - (u64)m.AllocationBase, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
    }
    VirtualFree((void *)lo, hi - lo, MEM_RELEASE | MEM_COALESCE_PLACEHOLDERS);
}

static void put_view(u64 lo, u64 hi, HANDLE section, u64 off, int prot, bool copies) {
    make_gap(lo, hi);
    void *v = nullptr;

    // The size must end where the file does, not at the end of its last page (Windows fills that page with zeros).
    struct {
        void *base;
        ULONG attributes;
        LARGE_INTEGER size;
    } info = {};

    NtQuerySection(section, 0, &info, sizeof info, nullptr);
    u64 size = std::min<u64>(hi - lo, info.size.QuadPart - off);
    if (copies) {
        v = MapViewOfFile3(section, GetCurrentProcess(), (void *)lo, off, size, MEM_REPLACE_PLACEHOLDER,
                           PAGE_EXECUTE_WRITECOPY, 0, 0);
    } else {
        for (DWORD p : {PAGE_EXECUTE_READWRITE, PAGE_READWRITE, PAGE_READONLY}) // the most the section allows
        {
            if ((v = MapViewOfFile3(section, GetCurrentProcess(), (void *)lo, off, size, MEM_REPLACE_PLACEHOLDER, p, 0,
                                    0)))
                break;
        }
    }
    if (!v) {
        trace("vm: view %llx-%llx failed: %lu\n", lo, hi, GetLastError());
        return;
    }
    DWORD old;
    VirtualProtect(v, hi - lo, win_prot(prot, copies), &old);
    blocks[lo] = {hi, copies ? COPIES : VIEW};
}

// Calls fn(lo, hi, is_view) for each Windows allocation in the range (Windows cannot cross them in one call).
template <class F> static void each_block(u64 lo, u64 hi, F fn) {
    auto it = blocks.upper_bound(lo);
    if (it != blocks.begin()) --it;
    for (; it != blocks.end() && it->first < hi; ++it)
        if (it->second.end > lo) fn(std::max(lo, it->first), std::min(hi, it->second.end), it->second.view);
}

static bool commit(u64 lo, u64 hi, int prot) {
    bool ok = true;
    each_block(lo, hi, [&](u64 a, u64 b, int view) {
        DWORD old;
        if (view) {
            ok &= !!VirtualProtect((void *)a, b - a, win_prot(prot, view == COPIES), &old);
        } else {
            ok &= !!VirtualAlloc((void *)a, b - a, MEM_COMMIT,
                                 win_prot(prot)); // also changes committed pages' protection
        }
    });
    if (!ok) trace("vm: commit %llx-%llx failed: %lu\n", lo, hi, GetLastError());
    return ok;
}

static bool is_free(u64 lo, u64 hi) {
    auto it = regions.lower_bound(hi);
    return it == regions.begin() || std::prev(it)->second.end <= lo;
}

static u64 find_free(u64 len) {
    for (int pass = 0; pass < 2; pass++) {
        u64 at = pass ? arenas[0].lo : next_addr;
        while (at + len <= arenas[0].hi) {
            auto it = regions.lower_bound(at + len);
            if (it == regions.begin() || std::prev(it)->second.end <= at) {
                next_addr = at + len;
                return at;
            }
            at = std::prev(it)->second.end;
        }
    }
    return 0;
}

// Who took memory away last, for the report when something still reads it.
static VmGone gone[512];
static u32 gone_next;

static void remember(u64 lo, u64 hi) {
    VmGone &g = gone[gone_next++ % 512];
    g = {lo, hi, GetTickCount64(), GetCurrentThreadId()};
    Thread *t = self();
    if (!t) return;
    // Not read directly: a fault would wait for the lock held here
    u64 at[2], fp = t->rbp;
    SIZE_T n;
    for (int i = 0; i < 10 && fp && ReadProcessMemory(GetCurrentProcess(), (void *)fp, at, 16, &n) && at[0] > fp; i++) {
        g.from[i] = at[1];
        fp = at[0];
    }
}

bool vm_gone(u64 addr, VmGone &out) {
    for (u32 i = 1; i <= 512 && i <= gone_next; i++) {
        if (auto &g = gone[(gone_next - i) % 512]; addr >= g.lo && addr < g.hi) {
            out = g;
            return true;
        }
    }
    return false;
}

static void unmap(u64 lo, u64 hi) {
    if (!is_free(lo, hi)) remember(lo, hi);
    drop_views(lo, hi);
    split(regions, lo);
    split(regions, hi);
    each_block(lo, hi, [](u64 a, u64 b, bool) { VirtualFree((void *)a, b - a, MEM_DECOMMIT); });
    regions.erase(regions.lower_bound(lo), regions.lower_bound(hi));
}

// What programs map of a file without writing to it - the code of libraries, their tables - is the same in every
// process, also after patch_code(). The first process makes the copy, in memory with a name; the others map that, and
// pages they write become their own. A copy ends when no process has it any more. Its last page says whether it is
// ready.
constexpr u64 SHARE = 64 << 10;

static HANDLE shared_copy(File &file, u64 off, u64 len, int prot) {
    if (file.kind != File::Disk || file.path.ends_with("/libsystem_kernel.dylib")) return nullptr;
    static bool never = GetEnvironmentVariableA("CIDER_OWN_COPIES", 0, 0) > 0;
    if (never) return nullptr;
    // Of a name we may not open
    if (boxed) return (HANDLE)server(H_COPY, {(u64)file.h, off, len, (u64)prot});
    // Which cider.exe: another one may patch otherwise. The server asks for pages that are shut in, and must find the
    // same copies
    static u32 build = [] {
        std::vector<u8> own(4096);
        wchar_t w[MAX_PATH] = {};
        GetModuleFileNameW(0, w, MAX_PATH);
        std::wstring name = w;
        name = name.substr(0, name.rfind(L'\\') + 1) + L"cider.exe";
        DWORD n = 0;
        HANDLE h = CreateFileW(name.c_str(), GENERIC_READ, 7, 0, OPEN_EXISTING, 0, 0);
        if (h != INVALID_HANDLE_VALUE) {
            ReadFile(h, own.data(), 4096, &n, 0);
            CloseHandle(h);
        }
        u8 *b = n == 4096 && ((IMAGE_DOS_HEADER *)own.data())->e_lfanew < 3000 ? own.data() : (u8 *)GetModuleHandleW(0);
        return ((IMAGE_NT_HEADERS *)(b + ((IMAGE_DOS_HEADER *)b)->e_lfanew))->FileHeader.TimeDateStamp;
    }();
    BY_HANDLE_FILE_INFORMATION i;
    if (!GetFileInformationByHandle(file.h, &i)) return nullptr;
    u64 size = (u64)i.nFileSizeHigh << 32 | i.nFileSizeLow;
    if (off >= size) return nullptr;
    wchar_t name[200];
    swprintf(name, 200, L"Local\\cider-copy-%x-%x-%x%08x-%x%08x-%llx-%llx-%llx-%d", build, i.dwVolumeSerialNumber,
             i.nFileIndexHigh, i.nFileIndexLow, i.ftLastWriteTime.dwHighDateTime, i.ftLastWriteTime.dwLowDateTime, size,
             off, len, prot & P_EXEC ? 1 : 0);

    enum : u32 { EMPTY, READY, NOT_THE_SAME };

    HANDLE s = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, (DWORD)((len + PAGE) >> 32),
                                  (DWORD)(len + PAGE), name);
    if (!s) return nullptr;
    volatile u32 *state = (volatile u32 *)MapViewOfFile(s, FILE_MAP_WRITE, 0, 0, 0);
    if (!state) {
        CloseHandle(s);
        return nullptr;
    }
    u8 *p = (u8 *)state;
    state = (volatile u32 *)(p + len);
    if (*state == EMPTY) {
        // Also goes on when its maker has died
        wcscat_s(name, L"-making");
        HANDLE making = CreateMutexW(0, FALSE, name);
        if (making) WaitForSingleObject(making, INFINITE);
        if (*state == EMPTY) {
            u64 done = 0, want = std::min(len, size - off);
            bool same = making != nullptr;
            while (same && done < want) {
                i64 n = file_read(file, p + done, std::min<u64>(want - done, 64u << 20), off + done);
                if (n <= 0)
                    same = false;
                else
                    done += n;
            }
            // A jump to host_entry goes to this process's own place
            if (same && prot & P_EXEC) {
                same = !patch_calls(p, len) &&
                       (patch_code(p, len, false, file.path.ends_with("/libsystem_c.dylib")), true);
            }
            MemoryBarrier();
            *state = same ? READY : NOT_THE_SAME;
        }
        if (making) {
            ReleaseMutex(making);
            CloseHandle(making);
        }
    }
    bool ready = *state == READY;
    UnmapViewOfFile(p);
    if (!ready) {
        CloseHandle(s);
        return nullptr;
    }
    return s;
}

void (*vm_copy_seen)(const File &, u64, u64, int);

HANDLE vm_copy_ahead(File &f, u64 off, u64 len, int prot) { return shared_copy(f, off, len, prot); }

i64 vm_mmap(u64 addr, u64 len, int prot, int flags, FileP file, u64 off) {
    if (!len || (off & (PAGE - 1))) return -E_INVAL;
    u64 map_len = page_up(len);
    HANDLE section = nullptr;
    if (!file && flags & M_SHARED && !(file = memory_object(map_len))) return -E_NOMEM; // for a fork()
    if (file && (flags & M_SHARED)) {
        // The region gets a handle of its own
        if (file->kind == File::Mem) {
            DuplicateHandle(GetCurrentProcess(), file->section, GetCurrentProcess(), &section, 0, FALSE,
                            DUPLICATE_SAME_ACCESS);
        } else if (file->kind == File::Disk) {
            for (DWORD p : {PAGE_EXECUTE_READWRITE, PAGE_READWRITE, PAGE_EXECUTE_READ, PAGE_READONLY})
                if ((section = CreateFileMappingW(file->h, nullptr, p, 0, 0, nullptr))) break;
        }
        if (!section) return -E_ACCES;
        if (file->kind == File::Disk) {
            LARGE_INTEGER s;
            GetFileSizeEx(file->h, &s);
            if (off + map_len > page_up(s.QuadPart))
                map_len = page_up(s.QuadPart) > off ? page_up(s.QuadPart) - off : 0;
        }
        if (!map_len) {
            CloseHandle(section);
            return -E_INVAL;
        }
    } else if (file && file->kind != File::Disk && file->kind != File::Mem) {
        return -E_ACCES;
    }

    // Open as long as a part of the region is
    std::shared_ptr<void> own(section, [](HANDLE h) {
        if (h) CloseHandle(h);
    });
    std::unique_ptr<Guard> g(new Guard);
    bool surface_new = false;
    if (flags & (M_FIXED | M_NOREPLACE)) {
        if ((addr & (PAGE - 1)) || !in_arena(addr, addr + map_len)) return addr & (PAGE - 1) ? -E_INVAL : -E_NOMEM;
        if ((flags & M_NOREPLACE) && !is_free(addr, addr + map_len)) return -E_EXIST;
        unmap(addr, addr + map_len);
    } else {
        addr = page_down(addr);
        if (bool surface = file && !off && file->path.starts_with("/memfd:/IOSurface.");
            !addr && section && file->kind == File::Mem && !new_views) {
            if (auto v = surface_views.find(file->id); surface && v != surface_views.end()) {
                auto o = regions.find(v->second);
                if (o != regions.end() && o->second.end == o->first + map_len && o->second.file_id == file->id &&
                    o->second.prot == prot && !o->second.off &&
                    CompareObjectHandles(o->second.section.get(), section)) {
                    o->second.uses++;
                    return o->first;
                }
                surface_views.erase(v);
            }
            if (u64 at = take_parked(map_len, file->id, off, section, prot)) {
                regions[at] = {at + map_len, prot, flags, own, off, false, file->path, file->id};
                if (surface) surface_views[file->id] = at;
                return at;
            }
            if (surface && map_len >= 64 << 10) {
                if (surface_views.size() > 4096) {
                    std::erase_if(surface_views, [](auto &v) {
                        auto o = regions.find(v.second);
                        return o == regions.end() || o->second.file_id != v.first;
                    });
                }
                surface_new = true;
            }
        }
        if (!addr || !in_arena(addr, addr + map_len) || !is_free(addr, addr + map_len)) addr = find_free(map_len);
        if (!addr) return -E_NOMEM;
    }
    u64 end = addr + map_len;
    // The number under which other processes get it
    static std::atomic<u32> files_mapped;
    Region r = {end,
                prot,
                flags,
                own,
                off,
                false,
                file ? file->path : "",
                !section                  ? 0
                : file->kind == File::Mem ? file->id
                                          : (u64)my_pid << 32 | 0x40000000 | ++files_mapped};
    if (section) {
        regions[addr] = r;
        if (surface_new) surface_views[file->id] = addr;
        put_view(addr, end, section, off, prot);
        return blocks.count(addr) ? (i64)addr : -E_NOMEM;
    }
    if (HANDLE same =
            file && !(prot & P_WRITE) && map_len >= SHARE ? shared_copy(*file, off, map_len, prot) : nullptr) {
        if (vm_copy_seen) vm_copy_seen(*file, off, map_len, prot);
        r.section.reset(same, CloseHandle);
        r.off = 0;
        r.copies = true;
        regions[addr] = r;
        put_view(addr, end, same, 0, prot, true);
        if (blocks.count(addr)) return addr;
        r.section = nullptr;
        r.off = off;
        r.copies = false;
    }
    if (!make_private(addr, end)) return -E_NOMEM;
    r.lazy = !file && map_len >= LAZY;
    regions[addr] = r;
    if (!file) return r.lazy || prot == 0 || commit(addr, end, prot) ? (i64)addr : -E_NOMEM;

    // A private file mapping is a copy: Windows only maps files at the start of a section's view
    // granularity with copy-on-write, and code has to be patched anyway.
    if (!commit(addr, end, P_READ | P_WRITE)) return -E_NOMEM;
    g.reset();
    if (file->kind == File::Mem) {
        if (off < file->size) {
            if (void *v = MapViewOfFile(file->section, FILE_MAP_READ, 0, 0, 0)) {
                memcpy((void *)addr, (char *)v + off, std::min(map_len, file->size - off));
                UnmapViewOfFile(v);
            }
        }
    } else {
        for (u64 done = 0; done < map_len;) {
            i64 n = file_read(*file, (void *)(addr + done), std::min<u64>(map_len - done, 64u << 20), off + done);
            if (n <= 0) break;
            done += n;
        }
    }
    if (prot & P_EXEC) {
        if (file->path.ends_with("/libsystem_kernel.dylib")) hook_libsystem_kernel(*file, addr, off);
        PatchCount c = patch_code((u8 *)addr, map_len, false, file->path.ends_with("/libsystem_c.dylib"));
        if (trace_level) {
            trace("vm: %s text at %llx-%llx: %zu gs, %zu syscall sites\n", file->path.c_str(), addr, end, c.gs,
                  c.calls);
        }
    }
    Guard g2;
    if (prot != (P_READ | P_WRITE)) commit(addr, end, prot);
    return addr;
}

i64 vm_munmap(u64 addr, u64 len) {
    if (addr & (PAGE - 1)) return -E_INVAL;
    if (!in_arena(addr, addr + page_up(len))) return 0;
    Guard g;
    if (!park(addr, addr + page_up(len))) unmap(addr, addr + page_up(len));
    return 0;
}

i64 vm_mprotect(u64 addr, u64 len, int prot) {
    if (addr & (PAGE - 1)) return -E_INVAL;
    prot &= 7;
    u64 end = addr + page_up(len);
    if (!in_arena(addr, end)) return -E_NOMEM;
    Guard g;
    split(regions, addr);
    split(regions, end);
    u64 at = addr;
    for (auto it = regions.lower_bound(addr); it != regions.end() && it->first < end; ++it) {
        if (it->first != at) return -E_NOMEM;
        Region &r = it->second;
        // Code that was written and now becomes executable needs the same rewriting as loaded code.
        if ((prot & P_EXEC) && !(r.prot & P_EXEC) && !(prot & P_WRITE) && (!r.section || r.copies) && !r.lazy &&
            r.prot) {
            commit(it->first, r.end, P_READ | P_WRITE);
            patch_code((u8 *)it->first, r.end - it->first, false);
        }
        r.prot = prot;
        if (r.lazy) { // only the pages in use; the rest get it when touched
            for (u64 a = it->first; a < r.end;) {
                MEMORY_BASIC_INFORMATION m;
                VirtualQuery((void *)a, &m, sizeof m);
                u64 b = std::min(r.end, (u64)m.BaseAddress + m.RegionSize);
                if (m.State == MEM_COMMIT) commit(a, b, prot);
                a = b;
            }
        } else if (prot || r.section) {
            commit(it->first, r.end, prot);
        } else {
            each_block(it->first, r.end,
                       [](u64 a, u64 b, bool) { // PROT_NONE keeps the contents, but commits nothing new
                           for (u64 p = a; p < b;) {
                               MEMORY_BASIC_INFORMATION m;
                               VirtualQuery((void *)p, &m, sizeof m);
                               u64 q = std::min(b, (u64)m.BaseAddress + m.RegionSize);
                               DWORD old;
                               if (m.State == MEM_COMMIT) VirtualProtect((void *)p, q - p, PAGE_NOACCESS, &old);
                               p = q;
                           }
                       });
        }
        at = r.end;
    }
    return at == end ? 0 : -E_NOMEM;
}

bool vm_fault(u64 addr, int access) {
    Guard g;
    auto it = regions.upper_bound(addr);
    if (it == regions.begin() || (--it)->second.end <= addr || !(it->second.prot & access)) return false;
    MEMORY_BASIC_INFORMATION m;
    VirtualQuery((void *)addr, &m, sizeof m);
    // Already as it should be: another thread was changing or committing this memory at the same moment. Try again.
    if (m.State == MEM_COMMIT) {
        return m.Protect == win_prot(it->second.prot, it->second.copies) ||
               commit(page_down(addr), page_down(addr) + PAGE, it->second.prot);
    }
    if (!it->second.lazy) return false;
    // Commit the uncommitted part of the surrounding 256 KiB.
    u64 lo = std::max(it->first, addr & ~0x3ffffull), hi = std::min(it->second.end, (addr & ~0x3ffffull) + 0x40000);
    lo = std::max(lo, (u64)m.BaseAddress);
    hi = std::min(hi, (u64)m.BaseAddress + m.RegionSize);
    return commit(lo, hi, it->second.prot);
}

void vm_touch(const void *p, u64 n) {
    for (u64 a = page_down((u64)p); a < (u64)p + n;) {
        MEMORY_BASIC_INFORMATION m;
        if (!VirtualQuery((void *)a, &m, sizeof m)) return;
        if (m.State != MEM_COMMIT && !vm_fault(a, P_READ | P_WRITE)) return;
        if (m.State == MEM_COMMIT) a = (u64)m.BaseAddress + m.RegionSize;
    }
}

bool vm_query(u64 addr, RegionInfo &out) {
    Guard g;
    auto it = regions.upper_bound(addr);
    if (it != regions.begin() && std::prev(it)->second.end > addr) --it;
    if (it == regions.end()) return false;
    out = {it->first,       it->second.end, it->second.prot,   it->second.section && !it->second.copies,
           it->second.name, it->second.off, it->second.file_id};
    return true;
}

HANDLE vm_find_object(u64 id, u64 &size) {
    // Until the next question, so that the server can copy the handle even if the memory is unmapped now
    static std::shared_ptr<void> kept;
    Guard g;
    if (id) {
        for (auto &r : regions) {
            if (r.second.section && r.second.file_id == id) {
                struct {
                    void *base;
                    ULONG attributes;
                    LARGE_INTEGER size;
                } i = {};

                NtQuerySection(r.second.section.get(), 0, &i, sizeof i, nullptr);
                size = i.size.QuadPart;
                kept = r.second.section;
                return kept.get();
            }
        }
    }
    return nullptr;
}

bool vm_syscall(Thread *, u32 nr, const u64 *a, i64 &ret) {
    switch (nr) {
    case NR_mmap: {
        FileP f;
        if (!(a[3] & M_ANON) && !(f = fd_get((int)a[4]))) {
            ret = -E_BADF;
            return true;
        }
        ret = vm_mmap(a[0], a[1], (int)a[2] & 7, (int)a[3], f, f ? a[5] : 0);
        return true;
    }
    case NR_mprotect: ret = vm_mprotect(a[0], a[1], (int)a[2]); return true;
    case NR_munmap: ret = vm_munmap(a[0], a[1]); return true;
    case NR_mremap: { // move by copying
        RegionInfo r;
        if (!vm_query(a[0], r)) {
            ret = -E_FAULT;
            return true;
        }
        if (a[2] <= a[1]) {
            if (page_up(a[2]) < page_up(a[1])) vm_munmap(a[0] + page_up(a[2]), page_up(a[1]) - page_up(a[2]));
            ret = a[0];
            return true;
        }
        if (!(a[3] & 1)) {
            ret = -E_NOMEM;
            return true;
        }
        ret = vm_mmap(a[4], a[2], r.prot, M_PRIVATE | M_ANON | (a[3] & 2 ? M_FIXED : 0), nullptr, 0);
        if (ret > 0) {
            memcpy((void *)ret, (void *)a[0], a[1]);
            vm_munmap(a[0], a[1]);
        }
        return true;
    }
    // msync: views are coherent
    case NR_msync: ret = 0; return true;
    case NR_mincore: {
        for (u64 i = 0; i < page_up(a[1]) / PAGE; i++) {
            MEMORY_BASIC_INFORMATION m;
            VirtualQuery((void *)(a[0] + i * PAGE), &m, sizeof m);
            ((u8 *)a[2])[i] = m.State == MEM_COMMIT;
        }
        ret = 0;
        return true;
    }
    case NR_madvise: {
        ret = 0;
        if (a[2] == 4) { // MADV_DONTNEED: private pages read as zero afterwards
            Guard g;
            split(regions, a[0]);
            split(regions, a[0] + page_up(a[1]));
            for (auto it = regions.lower_bound(a[0]); it != regions.end() && it->first < a[0] + page_up(a[1]); ++it) {
                if (it->second.section) continue;
                each_block(it->first, it->second.end,
                           [](u64 x, u64 y, bool) { VirtualFree((void *)x, y - x, MEM_DECOMMIT); });
                if (!it->second.lazy && it->second.prot) commit(it->first, it->second.end, it->second.prot);
            }
        }
        return true;
    }
    // Mlock..., mseal: nothing to do
    case NR_mlock:
    case NR_munlock:
    case NR_mlockall:
    case NR_munlockall:
    case NR_mlock2:
    case NR_mseal: ret = 0; return true;
    }
    return false;
}
