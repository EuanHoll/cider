// Where the processor's time goes. With CIDER_PROFILE=folder each process waits for tests/profile.py; between its two
// signals the threads that used the processor are looked at every ms, and the call stacks, Mac and Windows, end up in
// folder\PID.txt. The main thread is looked at also when it waits, with the time ("W" lines; CIDER_PROFILE_START=1:
// from the process's start, without the first signal): bench.py --gaps shows from that what a picture that came late
// had waited for. Every time a thread goes to sleep is counted too, with the calls that led there ("C" lines,
// tests/profile.py --waits yes): thousands of short sleeps a second cost more than the work between them.
// CIDER_PROFILE_ALL=1: the same for every thread that did something so far ("V" lines, with the thread's number):
// what one process waits for is often another one's painting thread.
#include "host.h"
#include <dbghelp.h>
extern "C" __declspec(dllimport) LONG NTAPI NtGetNextThread(HANDLE process, HANDLE thread, ACCESS_MASK access,
                                                            ULONG attributes, ULONG flags, HANDLE *next);
#pragma comment(lib, "ntdll.lib")
std::string program_name;

namespace {
using Calls = std::vector<u64>; // return addresses, the innermost first

struct Seen {
    HANDLE h;
    DWORD id;
    u64 cycles = 0, total = 0;
    Thread *t = nullptr;
};

struct Count {
    u64 cycles = 0, times = 0;
};

struct Recording {
    std::map<DWORD, Seen> threads;
    std::map<std::pair<DWORD, Calls>, Count> stacks;
    std::vector<std::pair<u64, Calls>> main;           // with the time, also when it waits
    std::vector<std::tuple<DWORD, u64, Calls>> others; // the same of other threads, CIDER_PROFILE_ALL
    DWORD first = 0;                                   // the main thread
    double seconds = 0, hz = 0;
};

enum { USED_LITTLE = 20000, HAS_WORKED = 3000000 }; // cycles

enum { MOST_CALLS = 80, MOST_WINDOWS_CALLS = 24 };

u64 ticks() {
    LARGE_INTEGER q;
    QueryPerformanceCounter(&q);
    return q.QuadPart;
}

bool mac(u64 a) { return a >= MAC_LOW && a < MAC_END; }

bool unwind(DWORD64 base, RUNTIME_FUNCTION *fn, CONTEXT &c) {
    void *data;
    DWORD64 frame;
    __try {
        RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, c.Rip, fn, &c, &data, &frame, nullptr);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

size_t copy_at(u64 at, void *to, size_t n) {
    SIZE_T got = 0;
    ReadProcessMemory(GetCurrentProcess(), (void *)at, to, n, &got);
    return got;
}

std::mutex waits_lock;
std::map<Calls, u64> waits;

// Adds the threads that are new; `later`: not at the start, so all that they have used counts.
void find_threads(Recording &r, bool later) {
    auto &threads = r.threads;
    for (HANDLE h = 0, next; NtGetNextThread(GetCurrentProcess(), h, THREAD_ALL_ACCESS, 0, 0, &next) >= 0; h = next) {
        if (h && !threads.count(GetThreadId(h))) CloseHandle(h);
        DWORD id = GetThreadId(next);
        if (id == GetCurrentThreadId() || threads.count(id)) {
            HANDLE copy;
            DuplicateHandle(GetCurrentProcess(), next, GetCurrentProcess(), &copy, 0, 0, DUPLICATE_SAME_ACCESS);
            CloseHandle(next);
            next = copy;
            if (threads.count(id)) {
                CloseHandle(threads[id].h);
                threads[id].h = next;
            }
            continue;
        }
        if (!r.first) r.first = id;
        Seen s{next, id};
        QueryThreadCycleTime(next, &s.cycles);
        if (later) s.cycles = 0;
        threads[id] = s;
    }
    for (auto &[id, s] : threads)
        s.t = nullptr;
    thread_each([&](Thread *t) {
        auto i = threads.find(GetThreadId(t->handle));
        if (i != threads.end()) i->second.t = t;
    });
}

// The calls a thread is in, 0: it cannot be stopped. Nothing here allocates memory: the thread may have the heap's
// lock.
int calls_of(const Seen &s, u64 *frames) {
    static u64 stack[4096];
    int n = 0;
    CONTEXT x;
    x.ContextFlags = CONTEXT_FULL;
    if (SuspendThread(s.h) == (DWORD)-1) return 0;
    if (!GetThreadContext(s.h, &x)) {
        ResumeThread(s.h);
        return 0;
    }
    u64 rsp = x.Rsp, rbp = x.Rbp;
    if (mac(x.Rip)) {
        frames[n++] = x.Rip;
    } else { // in Windows' code: that, and then the Mac's code that called it
        for (int i = 0; i < MOST_WINDOWS_CALLS && x.Rip && !mac(x.Rip); i++) {
            frames[n++] = x.Rip;
            DWORD64 base;
            u64 up;
            if (auto *fn = RtlLookupFunctionEntry(x.Rip, &base, nullptr)) {
                if (!unwind(base, fn, x)) break;
            } else {
                if (copy_at(x.Rsp, &up, 8) != 8) break;
                x.Rip = up;
                x.Rsp += 8;
            }
        }
        Thread t;
        if (s.t && offsetof(Thread, xmm) == copy_at((u64)s.t, &t, offsetof(Thread, xmm))) {
            frames[n++] = t.rip;
            rsp = t.rsp;
            rbp = t.rbp;
        } else {
            rsp = 0;
        }
    }
    size_t got = 0;
    if (rsp) {
        for (u64 at = rsp; got < sizeof stack;) {
            size_t part = std::min<size_t>(PAGE - (at & (PAGE - 1)), sizeof stack - got);
            if (copy_at(at, (char *)stack + got, part) != part) break;
            got += part;
            at += part;
        }
    }
    ResumeThread(s.h);
    for (u64 fp = rbp; n < MOST_CALLS && fp >= rsp && fp + 16 <= rsp + got && !(fp & 7);) {
        u64 *at = (u64 *)((char *)stack + (fp - rsp));
        if (!at[1]) break;
        frames[n++] = at[1] - 1;
        if (at[0] <= fp) break;
        fp = at[0];
    }
    return n;
}

// Looks at each thread once; `every`: also at those that wait.
void look(Recording &r, bool every) {
    for (auto &[id, s] : r.threads) {
        u64 c = 0;
        if (!QueryThreadCycleTime(s.h, &c)) continue;
        u64 used = c - s.cycles;
        bool idle = every && id != r.first && s.total > HAS_WORKED;
        if (used < USED_LITTLE && id != r.first && !idle) continue;
        s.cycles = c;
        s.total += used;
        static u64 frames[MOST_CALLS];
        int n = calls_of(s, frames);
        if (!n) continue;
        Calls calls(frames, frames + n);
        if (id == r.first) r.main.push_back({ticks(), calls});
        if (idle) r.others.push_back({id, ticks(), calls});
        if (used < USED_LITTLE) continue;
        auto &k = r.stacks[{id, calls}];
        k.cycles += used;
        k.times++;
    }
}

// Until `stop`
void record(Recording &r, HANDLE stop, bool every) {
    // A plain wait would take a tick of 15 ms, as long as a picture
    static HANDLE soon = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    HANDLE both[] = {stop, soon};
    LARGE_INTEGER f, ms;
    QueryPerformanceFrequency(&f);
    ms.QuadPart = -10000;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    u64 begin = ticks(), tsc = __rdtsc();
    {
        std::lock_guard g(waits_lock);
        waits.clear();
    }
    profile_waits = true;
    for (int round = 0;
         SetWaitableTimer(soon, &ms, 0, 0, 0, 0) && WaitForMultipleObjects(2, both, FALSE, INFINITE) != WAIT_OBJECT_0;
         round++) {
        if (round % 50 == 0) find_threads(r, round > 0);
        look(r, every);
    }
    profile_waits = false;
    r.seconds = double(ticks() - begin) / f.QuadPart;
    r.hz = (__rdtsc() - tsc) / r.seconds;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
}

// "library+offset" for the Mac's code, "win:module!function" for Windows'
std::string name_of(u64 a) {
    char b[700];
    if (mac(a)) {
        RegionInfo r;
        if (!vm_query(a, r) || a < r.start || r.name.empty()) return "(jit)";
        snprintf(b, sizeof b, "%s+%llx", r.name.c_str(), r.off + a - r.start);
        return b;
    }
    alignas(SYMBOL_INFO) char i[sizeof(SYMBOL_INFO) + 256];
    auto *y = (SYMBOL_INFO *)i;
    y->SizeOfStruct = sizeof *y;
    y->MaxNameLen = 255;
    DWORD64 d = 0;
    HMODULE m = 0;
    char file[MAX_PATH] = "?";
    if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           (char *)a, &m))
        GetModuleFileNameA(m, file, sizeof file);
    char *base = strrchr(file, '\\');
    snprintf(b, sizeof b, "win:%s!%s", base ? base + 1 : file,
             SymFromAddr(GetCurrentProcess(), a, &d, y) ? y->Name : "?");
    return b;
}

void write(const Recording &r, FILE *o) {
    static bool symbols = SymInitialize(GetCurrentProcess(), nullptr, TRUE);
    SymRefreshModuleList(GetCurrentProcess());
    std::map<u64, std::string> names;
    auto write_calls = [&](const u64 *a, size_t n) {
        for (; n--; a++) {
            auto &s = names[*a];
            if (s.empty()) s = name_of(*a);
            fprintf(o, "\t%s", s.c_str());
        }
        fprintf(o, "\n");
    };
    fprintf(o, "%.3f\t%.0f\t%s\n", r.seconds, r.hz, program_name.c_str());
    for (auto &[id, s] : r.threads) {
        wchar_t *d = nullptr;
        GetThreadDescription(s.h, &d);
        if (s.total) fprintf(o, "T\t%lu\t%llu\t%s\n", id, s.total, d ? wide_to_utf8(d).c_str() : "");
        CloseHandle(s.h);
    }
    for (auto &[k, c] : r.stacks) {
        fprintf(o, "S\t%lu\t%llu\t%llu", k.first, c.cycles, c.times);
        write_calls(k.second.data(), k.second.size());
    }
    for (auto &[t, k] : r.main) {
        fprintf(o, "W\t%llu", t);
        write_calls(k.data(), k.size());
    }
    for (auto &[id, t, k] : r.others) {
        fprintf(o, "V\t%lu\t%llu", id, t);
        write_calls(k.data(), k.size());
    }
    std::lock_guard g(waits_lock);
    for (auto &[k, n] : waits) {
        fprintf(o, "C\t%llu\t%llu", n, k[0]);
        write_calls(k.data() + 1, k.size() - 1);
    }
}

DWORD WINAPI profiler(void *folder_) {
    std::wstring folder = *(std::wstring *)folder_, number = std::to_wstring(GetCurrentProcessId());
    // A process that is shut in may not make it: its waits would end at once, for ever
    HANDLE go = CreateEventW(0, 0, 0, (L"Local\\cider-profile-" + number).c_str());
    if (!go) return 0;
    bool every = GetEnvironmentVariableW(L"CIDER_PROFILE_ALL", 0, 0) != 0;
    bool at_once = GetEnvironmentVariableW(L"CIDER_PROFILE_START", 0, 0) != 0;
    for (;;) {
        if (!at_once) WaitForSingleObject(go, INFINITE);
        at_once = false;
        Recording r;
        record(r, go, every);
        std::wstring path = folder + L"\\" + number + L".txt", unfinished = path + L".new";
        FILE *o = _wfopen(unfinished.c_str(), L"wb");
        if (!o) continue;
        write(r, o);
        fclose(o);
        MoveFileExW(unfinished.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING);
    }
}
} // namespace

bool profile_waits;

// why: a futex 1, files 2, the server 0x1000 and the request's number
void profile_wait(Thread *t, u64 why) {
    std::vector<u64> k{why};
    if (t) k.push_back(t->rip);
    u64 fp = t ? t->rbp : 0, at[2];
    while (k.size() < 24 && fp > 0x1000 && !(fp & 7) && copy_at(fp, at, 16) == 16 && at[1]) {
        k.push_back(at[1] - 1);
        if (at[0] <= fp) break;
        fp = at[0];
    }
    std::lock_guard g(waits_lock);
    waits[k]++;
}

// The pictures shown in windows, for tests/bench.py: a list in shared memory that starts again when it is full.
static struct Frames {
    u64 count;

    struct {
        u64 time;
        int top, bottom;
    } at[4096];
} *frames;

void profile_frame(int top, int bottom) {
    if (!frames) return;
    u64 n = frames->count;
    frames->at[n % 4096] = {ticks(), top, bottom};
    frames->count = n + 1;
}

// What reached the window, for tests/smooth.py: it says which part (every step-th pixel) and gets each picture that
// was painted, with its time and the sizes of the window, its picture and the largest surface in it.
static struct Film {
    u64 window;
    int x, y, w, h, step, on;
    u64 count, room;
    alignas(64) u8 data[1];
} *film;

enum { FILM = 384 << 20 };

void profile_film(u64 window, const u32 *bits, int width, int height, const int (&sizes)[6]) {
    if (!film || !film->on || film->window != window) return;
    int w = film->w, h = film->h, k = film->step;
    size_t size = 32 + (size_t)w * h * 4;
    u64 n = film->count;
    if (w < 1 || h < 1 || k < 1 || film->x < 0 || film->y < 0 || film->x + (w - 1) * k >= width ||
        film->y + (h - 1) * k >= height || (n + 1) * size > FILM - sizeof(Film))
        return;
    u8 *to = film->data + n * size;
    u64 now = ticks();
    memcpy(to, &now, 8);
    memcpy(to + 8, sizes, 24);
    u32 *p = (u32 *)(to + 32);
    for (int y = 0; y < h; y++) {
        const u32 *l = bits + (size_t)(film->y + y * k) * width + film->x;
        if (k == 1) {
            memcpy(p, l, w * 4);
            p += w;
        } else {
            for (int x = 0; x < w; x++)
                *p++ = l[x * k];
        }
    }
    film->count = n + 1;
}

void profile_init() {
    static wchar_t folder[MAX_PATH];
    static std::wstring f;
    if (!GetEnvironmentVariableW(L"CIDER_PROFILE", folder, MAX_PATH)) return;
    HANDLE m = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, sizeof(Frames),
                                  (L"Local\\cider-frames-" + std::to_wstring(GetCurrentProcessId())).c_str());
    frames = (Frames *)MapViewOfFile(m, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(Frames));
    HANDLE v = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, FILM,
                                  (L"Local\\cider-film-" + std::to_wstring(GetCurrentProcessId())).c_str());
    film = 0;
    if (program_name.find("/MacOS/Safari") != std::string::npos)
        film = (Film *)MapViewOfFile(v, FILE_MAP_ALL_ACCESS, 0, 0, FILM);
    if (!film) CloseHandle(v);
    f = folder;
    CloseHandle(CreateThread(0, 0, profiler, &f, 0, 0));
}
