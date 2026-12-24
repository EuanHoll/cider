// Faults and crashes: memory that Mac code asks for by touching it, instructions that Windows does not allow, signals,
// and the reports of what went wrong. Also what every thread is doing, for finding out why a program hangs.
#include "host.h"
#include "linux_calls.h"
#include <tlhelp32.h>
#include <dbghelp.h>

static const char *image_of(u64 a, u64 &off) {
    static thread_local char name[512];
    RegionInfo r;
    if (a >= MAC_LOW && vm_query(a, r) && a >= r.start) {
        off = a - r.start;
        snprintf(name, sizeof name, "%s", r.name.empty() ? "(memory)" : r.name.c_str());
        return name;
    }
    HMODULE m;
    off = a;
    if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           (char *)a, &m)) {
        off = a - (u64)m;
        GetModuleFileNameA(m, name, sizeof name);
        return name;
    }
    return "?";
}

static void mac_backtrace(CONTEXT *c) {
    u64 off;
    const char *im;
    if (readable(c->Rsp)) {
        u64 a = *(u64 *)c->Rsp;
        im = image_of(a, off);
        fprintf(stderr, "  [rsp] %llx %s + %llx\n", a, im, off);
    }
    for (u64 fp = c->Rbp, i = 0; i < 90 && fp && !(fp & 7) && readable(fp) && readable(fp + 8); i++) {
        u64 a = ((u64 *)fp)[1], next = *(u64 *)fp;
        if (!a) break;
        im = image_of(a, off);
        fprintf(stderr, "  %llx %s + %llx\n", a, im, off);
        if (next <= fp) break;
        fp = next;
    }
}

// The call stack of the Mac code that is asking
static void print_where() {
    if (!self()) return;
    CONTEXT m = {};
    m.Rsp = self()->rsp;
    m.Rbp = self()->rbp;
    mac_backtrace(&m);
}

static void print_fault(CONTEXT *c, u64 address) {
    u64 off;
    const char *im = image_of(c->Rip, off);
    fprintf(stderr, "  at %s + %llx, address %llx, rdi %llx rsi %llx rax %llx\n", im, off, address, c->Rdi, c->Rsi,
            c->Rax);
    mac_backtrace(c);
    MEMORY_BASIC_INFORMATION m = {};
    VirtualQuery((void *)address, &m, sizeof m);
    RegionInfo r;
    bool there = vm_query(address, r) && address >= r.start;
    VmGone g;
    fprintf(stderr, "  %llx: state %lx protection %lx, %s %llx-%llx prot %d\n", address, m.State, m.Protect,
            there ? "in" : "free, before", there ? r.start : 0, there ? r.end : 0, there ? r.prot : 0);
    if (vm_gone(address, g)) {
        fprintf(stderr, "  %llx-%llx was unmapped %llu ms ago by thread %lu (this is %lu):\n", g.lo, g.hi,
                GetTickCount64() - g.when, g.thread, GetCurrentThreadId());
        for (u64 a : g.from) {
            if (a) {
                im = image_of(a, off);
                fprintf(stderr, "    %llx %s + %llx\n", a, im, off);
            }
        }
    }
}

static void crash_report(EXCEPTION_POINTERS *e) {
    CONTEXT *c = e->ContextRecord;
    auto *r = e->ExceptionRecord;
    u64 off;
    const char *im = image_of(c->Rip, off);
    fprintf(stderr, "cider: crash %08lx at %llx (%s + %llx), address %llx\n", r->ExceptionCode, c->Rip, im, off,
            r->NumberParameters > 1 ? (u64)r->ExceptionInformation[1] : 0);
    fprintf(stderr,
            "  rax %llx rbx %llx rcx %llx rdx %llx rsi %llx rdi %llx\n  rbp %llx rsp %llx r8 %llx r9 %llx r10 %llx r11 "
            "%llx\n  r12 %llx r13 %llx r14 %llx r15 %llx fs %llx\n",
            c->Rax, c->Rbx, c->Rcx, c->Rdx, c->Rsi, c->Rdi, c->Rbp, c->Rsp, c->R8, c->R9, c->R10, c->R11, c->R12,
            c->R13, c->R14, c->R15, self() ? self()->fs : 0);
    // Texts in the argument registers: an assertion passes its file and function there
    for (u64 a : {c->Rdi, c->Rsi, c->Rdx, c->Rcx, c->R8}) {
        std::string s;
        while (s.size() < 300 && a > 0x10000 && readable(a + s.size()) && ((char *)a)[s.size()] >= ' ' &&
               ((char *)a)[s.size()] < 127)
            s += ((char *)a)[s.size()];
        if (s.size() > 3) fprintf(stderr, "  \"%s\"\n", s.c_str());
    }
    if (readable(c->Rip)) {
        fprintf(stderr, "  code:");
        for (int i = c->Rip & 0xff0 ? -16 : 0; i < 16; i++)
            fprintf(stderr, i ? " %02x" : " | %02x", ((u8 *)c->Rip)[i]);
        fprintf(stderr, "\n");
    }
    if (c->Rip > MAC_END || c->Rip < 0x1000) return host_backtrace(*c);
    mac_backtrace(c);
}

static void dump_thread(DWORD id) {
    HANDLE h = OpenThread(THREAD_ALL_ACCESS, FALSE, id);
    CONTEXT c;
    if (!h) {
        thread_each([&](Thread *x) {
            if (GetThreadId(x->handle) == id) {
                DuplicateHandle(GetCurrentProcess(), x->handle, GetCurrentProcess(), &h, 0, FALSE,
                                DUPLICATE_SAME_ACCESS);
            }
        });
    }
    if (!h) return;
    c.ContextFlags = CONTEXT_FULL;
    // Resumed first: it may hold a lock that printing needs
    SuspendThread(h);
    GetThreadContext(h, &c);
    ResumeThread(h);
    Thread *t = nullptr;
    thread_each([&](Thread *x) {
        if (GetThreadId(x->handle) == id) t = x;
    });
    bool host = c.Rip > MAC_END;
    u64 off;
    const char *im = image_of(c.Rip, off);
    fprintf(stderr, "---- thread %lu at %llx %s + %llx\n", id, c.Rip, im, off);
    if (t) {
        fprintf(stderr, "  number %d, signals waiting %llx, blocked %llx%s\n", t->tid, t->pending, t->sigmask,
                t->in_host ? "" : ", in Mac code");
    }
    if (host)
        host_backtrace(c);
    else
        mac_backtrace(&c);
    if (host && t) {
        CONTEXT m = {};
        m.Rsp = t->rsp;
        m.Rbp = t->rbp;
        fprintf(stderr, "  called from Mac code:\n");
        mac_backtrace(&m);
    }
    CloseHandle(h);
}

// For finding out why a program hangs: CIDER_DUMP=5 shows after 5 seconds what every thread is doing, CIDER_DUMP=0
// whenever tests/stacks.py asks.
static DWORD WINAPI dump_main(void *seconds) {
    HANDLE ask = seconds
                     ? nullptr
                     : CreateEventW(0, 0, 0, (L"Local\\cider-dump-" + std::to_wstring(GetCurrentProcessId())).c_str());
    Sleep((DWORD)(u64)seconds * 1000);
    do {
        if (ask) WaitForSingleObject(ask, INFINITE);
        [[maybe_unused]] static bool symbols = SymInitialize(GetCurrentProcess(), nullptr, TRUE);
        // One program after the other: they write to the same file
        static HANDLE turn = CreateMutexW(0, 0, L"Local\\cider-dump");
        WaitForSingleObject(turn, 60000);
        fprintf(stderr, "---- stacks of %lu\n", GetCurrentProcessId());
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        THREADENTRY32 e = {sizeof e};
        std::vector<THREADENTRY32> all;
        for (BOOL ok = Thread32First(snap, &e); ok; ok = Thread32Next(snap, &e))
            all.push_back(e);
        // Shut in: only the threads of the Mac program, whose handles are there
        if (boxed) {
            all.clear();
            thread_each([&](Thread *x) {
                e.th32OwnerProcessID = GetCurrentProcessId();
                e.th32ThreadID = GetThreadId(x->handle);
                all.push_back(e);
            });
        }
        for (auto &e : all) {
            if (e.th32OwnerProcessID != GetCurrentProcessId() || e.th32ThreadID == GetCurrentThreadId()) continue;
            dump_thread(e.th32ThreadID);
        }
        CloseHandle(snap);
        fprintf(stderr, "---- end of %lu\n", GetCurrentProcessId());
        ReleaseMutex(turn);
    } while (ask);
    return 0;
}

enum : DWORD { CPP_EXCEPTION = 0xe06d7363 };

static int signal_of(DWORD exception) {
    switch (exception) {
    case EXCEPTION_ILLEGAL_INSTRUCTION:
    case EXCEPTION_PRIV_INSTRUCTION: return LX_SIGILL;
    case EXCEPTION_BREAKPOINT:
    case EXCEPTION_SINGLE_STEP: return LX_SIGTRAP;
    case EXCEPTION_INT_DIVIDE_BY_ZERO:
    case EXCEPTION_INT_OVERFLOW: return LX_SIGFPE;
    default: return LX_SIGSEGV;
    }
}

// Windows zeroes the FS base when it switches threads. If this instruction uses fs:, sets it; true: to be tried again.
static bool restore_fs(const u8 *code) {
    enum { FS = 0x64, OPERAND_SIZE = 0x66, LOCK = 0xf0, REPNE = 0xf2, REP = 0xf3 }; // prefixes

    Thread *t = self();
    for (int i = 0; i < 4; i++) {
        if (code[i] == FS) {
            if (!t || !t->fs || _readfsbase_u64() == t->fs) return false;
            _writefsbase_u64(t->fs);
            return true;
        }
        if (code[i] != OPERAND_SIZE && code[i] != LOCK && code[i] != REPNE && code[i] != REP) return false;
    }
    return false;
}

static LONG CALLBACK on_exception(EXCEPTION_POINTERS *e) {
    DWORD code = e->ExceptionRecord->ExceptionCode;
    CONTEXT *c = e->ContextRecord;
    // Information or a C++ exception of ours
    if (code < 0x80000000 || code == CPP_EXCEPTION) return EXCEPTION_CONTINUE_SEARCH;
    if (c->Rip == peek_at) {
        c->Rax = 0;
        c->Rip += 3;
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    Thread *t = self();
    bool access = code == EXCEPTION_ACCESS_VIOLATION;
    u64 how = access ? e->ExceptionRecord->ExceptionInformation[0] : 0,
        addr = access ? e->ExceptionRecord->ExceptionInformation[1] : c->Rip;
    if (access) {
        if (c->Rip != addr && restore_fs((u8 *)c->Rip)) return EXCEPTION_CONTINUE_EXECUTION;
        if (vm_fault(addr, how == 1 ? P_WRITE : how == 8 ? P_EXEC : P_READ | P_EXEC))
            return EXCEPTION_CONTINUE_EXECUTION;
    }
    if (code == EXCEPTION_ILLEGAL_INSTRUCTION && *(u16 *)c->Rip == 0x0b0f && c->Rip >= MAC_LOW && c->Rip < MAC_END &&
        (u32)c->Rax != 0 && (c->Rax >> 24 == 2)) {
        // A patched `syscall`: do what the processor would, but come to us
        c->Rcx = c->Rip + 2;
        c->Rip = (u64)host_entry;
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    bool mac = t && c->Rip < MAC_END;
    int sig = signal_of(code);
    if (code == EXCEPTION_BREAKPOINT) c->Rip++; // Windows reports the int3 itself, Linux the address after it
    // Also faults that the program handles
    static bool show = trace_level || GetEnvironmentVariableA("CIDER_FAULTS", 0, 0);
    if (show && mac) crash_report(e);
    if (mac && signal_from_fault(t, c, sig, access ? (readable(page_down(addr)) ? 2 : 1) : 1, addr))
        return EXCEPTION_CONTINUE_EXECUTION;
    crash_report(e);
    process_exit(128 + sig, sig);
}

void faults_init() { AddVectoredExceptionHandler(1, on_exception); }

void reports_init() {
    char seconds[8];
    if (GetEnvironmentVariableA("CIDER_DUMP", seconds, sizeof seconds))
        CloseHandle(CreateThread(0, 0, dump_main, (void *)(u64)atoi(seconds), 0, 0));
    where_from = print_where;
    fault_report = print_fault;
}
