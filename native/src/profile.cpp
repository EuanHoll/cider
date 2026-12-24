// Where the processor's time goes. With CIDER_PROFILE=folder each process waits for tests/profile.py; between its two signals the threads that
// used the processor are looked at every ms, and the call stacks, Mac and Windows, end up in folder\PID.txt. The main thread is looked at also when it
// waits, with the time ("W" lines; CIDER_PROFILE_START=1: from the process's start, without the first signal): bench.py --gaps shows from that what a picture that came late had waited for.
// Every time a thread goes to sleep is counted too, with the calls that led there ("C" lines, tests/profile.py --waits yes): thousands of short sleeps a second cost more than the work between them.
// CIDER_PROFILE_ALL=1: the same for every thread that did something so far ("V" lines, with the thread's number): what one process waits for is often another one's painting thread.
#include "host.h"
#include <dbghelp.h>
extern "C" __declspec(dllimport) LONG NTAPI NtGetNextThread(HANDLE process, HANDLE thread, ACCESS_MASK access, ULONG attributes, ULONG flags, HANDLE *next);
#pragma comment(lib, "ntdll.lib")
std::string program_name;
namespace {
struct Seen { HANDLE h; DWORD id; u64 cycles = 0, total = 0; u64 rsp = 0, rbp = 0, rip = 0; Thread *t = nullptr; bool alive = true; };
struct Count { u64 cycles = 0, times = 0; };
bool mac(u64 a) { return a >= 0x100000000 && a < 0x7000'0000'0000; }
bool unwind(DWORD64 base, RUNTIME_FUNCTION *fn, CONTEXT &c) { void *data; DWORD64 frame; __try { RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, c.Rip, fn, &c, &data, &frame, nullptr); return true; } __except (EXCEPTION_EXECUTE_HANDLER) { return false; } }
size_t copy_at(u64 at, void *to, size_t n) { SIZE_T got = 0; ReadProcessMemory(GetCurrentProcess(), (void *)at, to, n, &got); return got; }

std::mutex waits_lock; std::map<std::vector<u64>, u64> waits;
DWORD WINAPI main_(void *folder_) {
    std::wstring folder = *(std::wstring *)folder_; HANDLE go = CreateEventW(0, 0, 0, (L"Local\\cider-profile-" + std::to_wstring(GetCurrentProcessId())).c_str()); if (!go) return 0;       // a process that is shut in may not make it: its waits would end at once, for ever
    HANDLE soon = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS), both[] = {go, soon};     // a plain wait would take a tick of 15 ms, as long as a picture
    bool every = GetEnvironmentVariableW(L"CIDER_PROFILE_ALL", 0, 0) != 0;
    for (;;) {
        static bool now_ = GetEnvironmentVariableW(L"CIDER_PROFILE_START", 0, 0) != 0; if (!now_) WaitForSingleObject(go, INFINITE); now_ = false; SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
        std::map<DWORD, Seen> threads; std::map<std::pair<DWORD, std::vector<u64>>, Count> stacks; std::vector<std::pair<u64, std::vector<u64>>> main; std::vector<std::tuple<DWORD, u64, std::vector<u64>>> others; DWORD first = 0; LARGE_INTEGER f, begin, now; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&begin); u64 tsc = __rdtsc(); int round = 0;
        LARGE_INTEGER ms; ms.QuadPart = -10000; { std::lock_guard g(waits_lock); waits.clear(); } profile_waits = true;
        while (SetWaitableTimer(soon, &ms, 0, 0, 0, 0) && WaitForMultipleObjects(2, both, FALSE, INFINITE) != WAIT_OBJECT_0) {
            if (round++ % 50 == 0) {                    // new threads
                for (HANDLE h = 0, next; NtGetNextThread(GetCurrentProcess(), h, THREAD_ALL_ACCESS, 0, 0, &next) >= 0; h = next) {
                    if (h && !threads.count(GetThreadId(h))) CloseHandle(h);
                    DWORD id = GetThreadId(next); if (id == GetCurrentThreadId() || threads.count(id)) { HANDLE copy; DuplicateHandle(GetCurrentProcess(), next, GetCurrentProcess(), &copy, 0, 0, DUPLICATE_SAME_ACCESS); CloseHandle(next); next = copy; if (threads.count(id)) { CloseHandle(threads[id].h); threads[id].h = next; } continue; }
                    if (!first) first = id; Seen s{next, id}; QueryThreadCycleTime(next, &s.cycles); if (round > 1) s.cycles = 0; threads[id] = s;
                }
                for (auto &[id, s] : threads) s.t = nullptr;
                thread_each([&](Thread *t) { auto i = threads.find(GetThreadId(t->handle)); if (i != threads.end()) i->second.t = t; });
            }
            for (auto &[id, s] : threads) {
                u64 c = 0; if (!QueryThreadCycleTime(s.h, &c)) continue; u64 used = c - s.cycles; bool idle = every && id != first && s.total > 3000000; if (used < 20000 && id != first && !idle) continue; s.cycles = c; s.total += used;
                static u64 frames[80], stack[4096]; int n = 0; CONTEXT x; x.ContextFlags = CONTEXT_FULL;
                if (SuspendThread(s.h) == (DWORD)-1) continue;          // no allocation until ResumeThread(): the thread may have the heap's lock
                if (!GetThreadContext(s.h, &x)) { ResumeThread(s.h); continue; }
                u64 rsp = x.Rsp, rbp = x.Rbp;
                if (!mac(x.Rip)) {
                    CONTEXT y = x; for (int i = 0; i < 24 && y.Rip && !mac(y.Rip); i++) {
                        frames[n++] = y.Rip; DWORD64 base; auto *fn = RtlLookupFunctionEntry(y.Rip, &base, nullptr); u64 up;
                        if (!fn) { if (copy_at(y.Rsp, &up, 8) != 8) break; y.Rip = up; y.Rsp += 8; continue; }
                        if (!unwind(base, fn, y)) break;
                    }
                    Thread t; if (s.t && offsetof(Thread, xmm) == copy_at((u64)s.t, &t, offsetof(Thread, xmm))) { frames[n++] = t.rip; rsp = t.rsp; rbp = t.rbp; } else rsp = 0;
                } else frames[n++] = x.Rip;
                size_t got = 0; if (rsp) for (u64 at = rsp; got < sizeof stack;) { size_t part = std::min<size_t>(PAGE - (at & (PAGE - 1)), sizeof stack - got); if (copy_at(at, (char *)stack + got, part) != part) break; got += part; at += part; }
                ResumeThread(s.h);
                for (u64 fp = rbp; n < 80 && fp >= rsp && fp + 16 <= rsp + got && !(fp & 7);) { u64 *at = (u64 *)((char *)stack + (fp - rsp)); if (!at[1]) break; frames[n++] = at[1] - 1; if (at[0] <= fp) break; fp = at[0]; }
                if (id == first) { LARGE_INTEGER q; QueryPerformanceCounter(&q); main.push_back({(u64)q.QuadPart, std::vector<u64>(frames, frames + n)}); if (used < 20000) continue; }
                if (idle) { LARGE_INTEGER q; QueryPerformanceCounter(&q); others.push_back({id, (u64)q.QuadPart, std::vector<u64>(frames, frames + n)}); if (used < 20000) continue; }
                auto &k = stacks[{id, std::vector<u64>(frames, frames + n)}]; k.cycles += used; k.times++;
            }
        }
        profile_waits = false; QueryPerformanceCounter(&now); double seconds = double(now.QuadPart - begin.QuadPart) / f.QuadPart, hz = (__rdtsc() - tsc) / seconds; SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
        static bool symbols = SymInitialize(GetCurrentProcess(), nullptr, TRUE); SymRefreshModuleList(GetCurrentProcess()); std::map<u64, std::string> names;
        auto name = [&](u64 a) -> std::string & {
            auto &s = names[a]; if (!s.empty()) return s; char b[700]; RegionInfo r;
            if (mac(a)) { if (vm_query(a, r) && a >= r.start && !r.name.empty()) snprintf(b, sizeof b, "%s+%llx", r.name.c_str(), r.off + a - r.start); else snprintf(b, sizeof b, "(jit)"); return s = b; }
            alignas(SYMBOL_INFO) char i[sizeof(SYMBOL_INFO) + 256]; auto *y = (SYMBOL_INFO *)i; y->SizeOfStruct = sizeof *y; y->MaxNameLen = 255; DWORD64 d = 0;
            HMODULE m = 0; char file[MAX_PATH] = "?"; if (GetModuleHandleExA(6, (char *)a, &m)) GetModuleFileNameA(m, file, sizeof file); char *base = strrchr(file, '\\');
            snprintf(b, sizeof b, "win:%s!%s", base ? base + 1 : file, SymFromAddr(GetCurrentProcess(), a, &d, y) ? y->Name : "?"); return s = b;
        };
        std::wstring path = folder + L"\\" + std::to_wstring(GetCurrentProcessId()) + L".txt"; FILE *o = _wfopen((path + L".new").c_str(), L"wb"); if (!o) continue;
        fprintf(o, "%.3f\t%.0f\t%s\n", seconds, hz, program_name.c_str());
        for (auto &[id, s] : threads) { wchar_t *d = nullptr; GetThreadDescription(s.h, &d); if (s.total) fprintf(o, "T\t%lu\t%llu\t%s\n", id, s.total, d ? wide_to_utf8(d).c_str() : ""); CloseHandle(s.h); }
        for (auto &[k, c] : stacks) { fprintf(o, "S\t%lu\t%llu\t%llu", k.first, c.cycles, c.times); for (u64 a : k.second) fprintf(o, "\t%s", name(a).c_str()); fprintf(o, "\n"); }
        for (auto &[t, k] : main) { fprintf(o, "W\t%llu", t); for (u64 a : k) fprintf(o, "\t%s", name(a).c_str()); fprintf(o, "\n"); }
        for (auto &[id, t, k] : others) { fprintf(o, "V\t%lu\t%llu", id, t); for (u64 a : k) fprintf(o, "\t%s", name(a).c_str()); fprintf(o, "\n"); }
        { std::lock_guard g(waits_lock); for (auto &[k, n] : waits) { fprintf(o, "C\t%llu\t%llu", n, k[0]); for (size_t i = 1; i < k.size(); i++) fprintf(o, "\t%s", name(k[i]).c_str()); fprintf(o, "\n"); } }
        fclose(o); MoveFileExW((path + L".new").c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING);
    }
}
}
bool profile_waits;
void profile_wait(Thread *t, u64 why) {                 // why: a futex 1, files 2, the server 0x1000 and the request's number
    std::vector<u64> k{why}; if (t) k.push_back(t->rip); u64 fp = t ? t->rbp : 0, at[2];
    while (k.size() < 24 && fp > 0x1000 && !(fp & 7) && copy_at(fp, at, 16) == 16 && at[1]) { k.push_back(at[1] - 1); if (at[0] <= fp) break; fp = at[0]; }
    std::lock_guard g(waits_lock); waits[k]++;
}
// The pictures shown in windows, for tests/bench.py: a list in shared memory that starts again when it is full.
static struct Frames { u64 count; struct { u64 time; int top, bottom; } at[4096]; } *frames;
void profile_frame(int top, int bottom) { if (!frames) return; u64 n = frames->count; frames->at[n % 4096] = {(u64)[] { LARGE_INTEGER q; QueryPerformanceCounter(&q); return q.QuadPart; }(), top, bottom}; frames->count = n + 1; }
// What reached the window, for tests/smooth.py: it says which part (every step-th pixel) and gets each picture that was painted, with its time and the sizes of the window, its picture and the largest surface in it.
static struct Film { u64 window; int x, y, w, h, step, on; u64 count, room; alignas(64) u8 data[1]; } *film; enum { FILM = 384 << 20 };
void profile_film(u64 window, const u32 *bits, int width, int height, const int (&sizes)[6]) {
    if (!film || !film->on || film->window != window) return; int w = film->w, h = film->h, k = film->step; size_t size = 32 + (size_t)w * h * 4; u64 n = film->count;
    if (w < 1 || h < 1 || k < 1 || film->x < 0 || film->y < 0 || film->x + (w - 1) * k >= width || film->y + (h - 1) * k >= height || (n + 1) * size > FILM - sizeof(Film)) return;
    u8 *to = film->data + n * size; LARGE_INTEGER q; QueryPerformanceCounter(&q); memcpy(to, &q.QuadPart, 8); memcpy(to + 8, sizes, 24); u32 *p = (u32 *)(to + 32);
    for (int y = 0; y < h; y++) { const u32 *l = bits + (size_t)(film->y + y * k) * width + film->x; if (k == 1) memcpy(p, l, w * 4), p += w; else for (int x = 0; x < w; x++) *p++ = l[x * k]; }
    film->count = n + 1;
}
void profile_init() {
    static wchar_t folder[MAX_PATH]; static std::wstring f; if (!GetEnvironmentVariableW(L"CIDER_PROFILE", folder, MAX_PATH)) return;
    HANDLE m = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, sizeof(Frames), (L"Local\\cider-frames-" + std::to_wstring(GetCurrentProcessId())).c_str()); frames = (Frames *)MapViewOfFile(m, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(Frames));
    HANDLE v = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, FILM, (L"Local\\cider-film-" + std::to_wstring(GetCurrentProcessId())).c_str()); film = 0;
    if (program_name.find("/MacOS/Safari") != std::string::npos) film = (Film *)MapViewOfFile(v, FILE_MAP_ALL_ACCESS, 0, 0, FILM); if (!film) CloseHandle(v);
    f = folder; CloseHandle(CreateThread(0, 0, main_, &f, 0, 0));
}
