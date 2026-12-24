// cider <options> <program> [arguments]: loads a Mach-O program (and dyld) and runs it.
#include "host.h"
#include <tlhelp32.h>
#include <dbghelp.h>
#include <shellapi.h>

std::string exe_path;
extern u64 main_stack_top;

// ---- Mach-O loader ----
struct MachHeader { u32 magic, cputype, subtype, filetype, ncmds, sizeofcmds, flags, reserved; };
struct Segment { u32 cmd, size; char name[16]; u64 vmaddr, vmsize, fileoff, filesize; int maxprot, initprot; u32 nsects, flags; };
struct Section { char sect[16], seg[16]; u64 addr, size; u32 rest[8]; };
enum { LC_SEGMENT_64_ = 0x19, LC_UNIXTHREAD_ = 5, LC_LOAD_DYLINKER_ = 0xe, LC_MAIN_ = 0x80000028, MH_PIE_ = 0x200000 };

static LoadedProgram load_image(const std::string &path, bool dylinker, std::string *interpreter) {
    int err; FileP f = open_mac(path, 0, 0, err);
    if (!f || f->kind != File::Disk) die("cannot open %s (Linux error %d)", path.c_str(), err);
    u64 slice = 0; u32 head[2] = {};
    file_read(*f, head, 8, 0);
    if (head[0] == 0xbebafeca) {                        // universal file: find x86-64
        u32 n = _byteswap_ulong(head[1]); std::vector<u32> arch(std::min(n, 64u) * 5); file_read(*f, arch.data(), arch.size() * 4, 8);
        for (size_t i = 0; i < arch.size(); i += 5) if (_byteswap_ulong(arch[i]) == 0x01000007) slice = _byteswap_ulong(arch[i + 2]);
        if (!slice) die("%s has no x86-64 code", path.c_str());
    }
    MachHeader h; file_read(*f, &h, sizeof h, slice);
    if (h.magic != 0xfeedfacf || h.cputype != 0x01000007) die("%s is not an x86-64 Mach-O file", path.c_str());
    if (h.filetype != (dylinker ? 7u : 2u)) die("%s has the wrong Mach-O file type %u", path.c_str(), h.filetype);
    std::vector<u8> cmds(h.sizeofcmds); file_read(*f, cmds.data(), cmds.size(), slice + sizeof h);
    auto each = [&](auto fn) { for (u32 i = 0, p = 0; i < h.ncmds && p + 8 <= cmds.size(); i++) { u32 *c = (u32 *)&cmds[p]; if (c[1] < 8 || p + c[1] > cmds.size()) die("damaged load commands in %s", path.c_str()); fn(c); p += c[1]; } };

    u64 lo = ~0ull, hi = 0; bool any = false;
    each([&](u32 *c) { if (c[0] == LC_SEGMENT_64_) { auto *s = (Segment *)c; if (s->vmsize && strcmp(s->name, "__PAGEZERO")) { if (!any || s->vmaddr < lo) lo = s->vmaddr; hi = std::max(hi, s->vmaddr + s->vmsize); any = true; } } });
    if (!any) die("%s has no segments", path.c_str());
    u64 slide = 0;
    if (dylinker || (h.flags & MH_PIE_)) {
        i64 at = vm_mmap(dylinker ? 0x7'0000'0000 : lo, hi - lo, 0, M_PRIVATE | M_ANON, nullptr, 0);     // find room for all segments
        if (at < 0) die("no room for %s", path.c_str());
        vm_munmap(at, hi - lo); slide = at - lo;
    }
    LoadedProgram r = {}; bool has_dylinker = false;
    each([&](u32 *c) { if (c[0] == LC_LOAD_DYLINKER_) { has_dylinker = true; if (interpreter) *interpreter = (char *)c + c[2]; } });
    each([&](u32 *c) {
        if (c[0] == LC_SEGMENT_64_) {
            auto *s = (Segment *)c;
            if (!s->vmsize || !strcmp(s->name, "__PAGEZERO")) return;
            u64 at = s->vmaddr + slide, file_part = page_up(s->filesize);
            bool code = s->initprot & P_EXEC;
            if (s->filesize && vm_mmap(at, s->filesize, P_READ | P_WRITE, M_PRIVATE | M_FIXED, f, slice + s->fileoff) != (i64)at) die("cannot map %s of %s", s->name, path.c_str());
            memset((void *)(at + s->filesize), 0, file_part - s->filesize);      // the rest of the last page must read as zero
            if (page_up(s->vmsize) > file_part) vm_mmap(at + file_part, s->vmsize - file_part, P_READ | P_WRITE, M_PRIVATE | M_FIXED | M_ANON, nullptr, 0);
            if (code) {
                PatchCount n = patch_code((u8 *)at, s->filesize, !dylinker && !has_dylinker);
                trace("load: %s %s at %llx: %zu gs, %zu syscall sites\n", path.c_str(), s->name, at, n.gs, n.calls);
                if (dylinker && !s->fileoff) hook_paths(*f, at, slice);
            }
            vm_mprotect(at, page_up(s->vmsize), s->initprot);
            if (!s->fileoff && s->filesize) r.header = at;
            for (u32 i = 0; i < s->nsects; i++) { auto *x = (Section *)(s + 1) + i; if (!strncmp(x->sect, "__all_image_info", 16)) r.dyld_info = x->addr + slide, r.dyld_info_size = x->size; }
        } else if (c[0] == 0x1b) memcpy(r.uuid, c + 2, 16);           // LC_UUID
        else if (c[0] == LC_UNIXTHREAD_) r.entry = *(u64 *)(c + 4 + 16 * 2) + slide;       // x86_thread_state64.rip
        else if (c[0] == LC_MAIN_ && !r.entry) r.entry = r.header + *(u64 *)(c + 2);
    });
    r.dynamic = has_dylinker;
    return r;
}

// ---- the page of system facts that macOS maps at a fixed address ----
static void commpage_setup() {
    constexpr u64 at = 0x7fffffe00000;
    u8 *p = (u8 *)VirtualAlloc((void *)at, PAGE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!p) die("the commpage address is taken in this process; run the program again");    // a system DLL landed there by chance
    int r1[4], r7[4]; __cpuid(r1, 1); __cpuidex(r7, 7, 0);
    auto bit = [](int reg, int b) { return (u64)(reg >> b & 1); };
    u64 caps = bit(r1[3], 23) | bit(r1[3], 25) << 1 | bit(r1[3], 26) << 2 | bit(r1[2], 0) << 3 | 0x20 | 0x80 | bit(r1[2], 9) << 8 | 0x200 |
               bit(r1[2], 19) << 10 | bit(r1[2], 20) << 11 | bit(r1[2], 25) << 12 | bit(r1[2], 28) << 24 | bit(r1[2], 30) << 25 | bit(r1[2], 29) << 26 |
               bit(r7[1], 9) << 27 | bit(r1[2], 12) << 28 | bit(r7[1], 5) << 29 | bit(r7[1], 3) << 30 | bit(r7[1], 8) << 31 | bit(r7[1], 19) << 34 | bit(r7[1], 18) << 35;
    u8 n = (u8)std::min<DWORD>(255, GetActiveProcessorCount(ALL_PROCESSOR_GROUPS));
    caps |= (u64)n << 16;
    MEMORYSTATUSEX m = {sizeof m}; GlobalMemoryStatusEx(&m);
    strcpy((char *)p, "commpage 64-bit");
    *(u64 *)(p + 0x10) = caps; *(u16 *)(p + 0x1e) = 14; *(u32 *)(p + 0x20) = (u32)caps; *(u16 *)(p + 0x26) = 64;
    p[0x34] = p[0x35] = p[0x36] = n; *(u64 *)(p + 0x38) = m.ullTotalPhys; p[0x4d] = p[0x4e] = 12;
    DWORD old; VirtualProtect(p, PAGE, PAGE_READONLY, &old);
}

// ---- exceptions ----
static const char *image_of(u64 a, u64 &off) {
    static thread_local char name[512]; RegionInfo r;
    if (a >= 0x100000000 && vm_query(a, r) && a >= r.start) { off = a - r.start; snprintf(name, sizeof name, "%s", r.name.empty() ? "(memory)" : r.name.c_str()); return name; }
    HMODULE m; off = a;
    if (GetModuleHandleExA(6, (char *)a, &m)) { off = a - (u64)m; GetModuleFileNameA(m, name, sizeof name); return name; }
    return "?";
}
static void mac_backtrace(CONTEXT *c) {
    u64 off; const char *im;
    if (readable(c->Rsp)) { u64 a = *(u64 *)c->Rsp; im = image_of(a, off); fprintf(stderr, "  [rsp] %llx %s + %llx\n", a, im, off); }
    for (u64 fp = c->Rbp, i = 0; i < 90 && fp && !(fp & 7) && readable(fp) && readable(fp + 8); i++) {
        u64 a = ((u64 *)fp)[1], next = *(u64 *)fp; if (!a) break;
        im = image_of(a, off); fprintf(stderr, "  %llx %s + %llx\n", a, im, off);
        if (next <= fp) break; fp = next;
    }
}
static void print_where() { if (!self()) return; CONTEXT m = {}; m.Rsp = self()->rsp; m.Rbp = self()->rbp; mac_backtrace(&m); }        // the call stack of the Mac code that is asking
static void print_fault(CONTEXT *c, u64 address) {
    u64 off; const char *im = image_of(c->Rip, off); fprintf(stderr, "  at %s + %llx, address %llx, rdi %llx rsi %llx rax %llx\n", im, off, address, c->Rdi, c->Rsi, c->Rax); mac_backtrace(c);
    MEMORY_BASIC_INFORMATION m = {}; VirtualQuery((void *)address, &m, sizeof m); RegionInfo r; bool there = vm_query(address, r) && address >= r.start; VmGone g;
    fprintf(stderr, "  %llx: state %lx protection %lx, %s %llx-%llx prot %d\n", address, m.State, m.Protect, there ? "in" : "free, before", there ? r.start : 0, there ? r.end : 0, there ? r.prot : 0);
    if (vm_gone(address, g)) { fprintf(stderr, "  %llx-%llx was unmapped %llu ms ago by thread %lu (this is %lu):\n", g.lo, g.hi, GetTickCount64() - g.when, g.thread, GetCurrentThreadId()); for (u64 a : g.from) if (a) { im = image_of(a, off); fprintf(stderr, "    %llx %s + %llx\n", a, im, off); } }
}
static void crash_report(EXCEPTION_POINTERS *e) {
    CONTEXT *c = e->ContextRecord; auto *r = e->ExceptionRecord; u64 off; const char *im = image_of(c->Rip, off);
    fprintf(stderr, "cider: crash %08lx at %llx (%s + %llx), address %llx\n", r->ExceptionCode, c->Rip, im, off, r->NumberParameters > 1 ? (u64)r->ExceptionInformation[1] : 0);
    fprintf(stderr, "  rax %llx rbx %llx rcx %llx rdx %llx rsi %llx rdi %llx\n  rbp %llx rsp %llx r8 %llx r9 %llx r10 %llx r11 %llx\n  r12 %llx r13 %llx r14 %llx r15 %llx fs %llx\n",
            c->Rax, c->Rbx, c->Rcx, c->Rdx, c->Rsi, c->Rdi, c->Rbp, c->Rsp, c->R8, c->R9, c->R10, c->R11, c->R12, c->R13, c->R14, c->R15, self() ? self()->fs : 0);
    // Texts in the argument registers: an assertion passes its file and function there
    for (u64 a : {c->Rdi, c->Rsi, c->Rdx, c->Rcx, c->R8}) {
        std::string s; while (s.size() < 300 && a > 0x10000 && readable(a + s.size()) && ((char *)a)[s.size()] >= ' ' && ((char *)a)[s.size()] < 127) s += ((char *)a)[s.size()];
        if (s.size() > 3) fprintf(stderr, "  \"%s\"\n", s.c_str());
    }
    if (readable(c->Rip)) { fprintf(stderr, "  code:"); for (int i = c->Rip & 0xff0 ? -16 : 0; i < 16; i++) fprintf(stderr, i ? " %02x" : " | %02x", ((u8 *)c->Rip)[i]); fprintf(stderr, "\n"); }
    if (c->Rip > 0x7000'0000'0000 || c->Rip < 0x1000) return host_backtrace(*c);
    mac_backtrace(c);
}
// For finding out why a program hangs: CIDER_DUMP=5 shows after 5 seconds what every thread is doing, CIDER_DUMP=0 whenever tests/stacks.py asks.
extern bool boxed;
static DWORD WINAPI dump_main(void *seconds) {
    HANDLE ask = seconds ? nullptr : CreateEventW(0, 0, 0, (L"Local\\cider-dump-" + std::to_wstring(GetCurrentProcessId())).c_str());
    Sleep((DWORD)(u64)seconds * 1000);
again:
    if (ask) WaitForSingleObject(ask, INFINITE); static bool symbols = SymInitialize(GetCurrentProcess(), nullptr, TRUE);
    static HANDLE turn = CreateMutexW(0, 0, L"Local\\cider-dump"); WaitForSingleObject(turn, 60000);        // one program after the other: they write to the same file
    fprintf(stderr, "---- stacks of %lu\n", GetCurrentProcessId());
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0); THREADENTRY32 e = {sizeof e}; std::vector<THREADENTRY32> all;
    for (BOOL ok = Thread32First(snap, &e); ok; ok = Thread32Next(snap, &e)) all.push_back(e);
    if (boxed) all.clear(), thread_each([&](Thread *x) { e.th32OwnerProcessID = GetCurrentProcessId(); e.th32ThreadID = GetThreadId(x->handle); all.push_back(e); });      // shut in: only the threads of the Mac program, whose handles are there
    for (auto &e : all) {
        if (e.th32OwnerProcessID != GetCurrentProcessId() || e.th32ThreadID == GetCurrentThreadId()) continue;
        HANDLE h = OpenThread(THREAD_ALL_ACCESS, FALSE, e.th32ThreadID); CONTEXT c;
        if (!h) thread_each([&](Thread *x) { if (GetThreadId(x->handle) == e.th32ThreadID) DuplicateHandle(GetCurrentProcess(), x->handle, GetCurrentProcess(), &h, 0, FALSE, DUPLICATE_SAME_ACCESS); }); if (!h) continue;
        c.ContextFlags = CONTEXT_FULL;
        SuspendThread(h); GetThreadContext(h, &c); ResumeThread(h);      // resumed first: it may hold a lock that printing needs
        Thread *t = nullptr; thread_each([&](Thread *x) { if (GetThreadId(x->handle) == e.th32ThreadID) t = x; });
        bool host = c.Rip > 0x7000'0000'0000; u64 off; const char *im = image_of(c.Rip, off);
        fprintf(stderr, "---- thread %lu at %llx %s + %llx\n", e.th32ThreadID, c.Rip, im, off); if (t) fprintf(stderr, "  number %d, signals waiting %llx, blocked %llx%s\n", t->tid, t->pending, t->sigmask, t->in_host ? "" : ", in Mac code");
        if (host) host_backtrace(c); else mac_backtrace(&c);
        if (host && t) { CONTEXT m = {}; m.Rsp = t->rsp; m.Rbp = t->rbp; fprintf(stderr, "  called from Mac code:\n"); mac_backtrace(&m); }
        CloseHandle(h);
    }
    CloseHandle(snap); fprintf(stderr, "---- end of %lu\n", GetCurrentProcessId()); ReleaseMutex(turn); (void)symbols; if (ask) goto again; return 0;
}

static LONG CALLBACK on_exception(EXCEPTION_POINTERS *e) {
    DWORD code = e->ExceptionRecord->ExceptionCode; CONTEXT *c = e->ContextRecord;
    if (code < 0x80000000 || code == 0xe06d7363) return EXCEPTION_CONTINUE_SEARCH;       // information or a C++ exception of ours
    if (c->Rip == peek_at) { c->Rax = 0; c->Rip += 3; return EXCEPTION_CONTINUE_EXECUTION; }
    Thread *t = self();
    bool access = code == EXCEPTION_ACCESS_VIOLATION; u64 how = access ? e->ExceptionRecord->ExceptionInformation[0] : 0, addr = access ? e->ExceptionRecord->ExceptionInformation[1] : c->Rip;
    if (access) {
        // Windows zeroes the FS base when it switches threads. If this instruction uses fs:, set it and retry.
        const u8 *p = (u8 *)c->Rip;
        if (c->Rip != addr) for (int i = 0; i < 4; i++) {
            if (p[i] == 0x64) { if (t && t->fs && _readfsbase_u64() != t->fs) { _writefsbase_u64(t->fs); return EXCEPTION_CONTINUE_EXECUTION; } break; }
            if (p[i] != 0x66 && p[i] != 0xf0 && p[i] != 0xf2 && p[i] != 0xf3) break;
        }
        if (vm_fault(addr, how == 1 ? P_WRITE : how == 8 ? P_EXEC : P_READ | P_EXEC)) return EXCEPTION_CONTINUE_EXECUTION;
    }
    if (code == EXCEPTION_ILLEGAL_INSTRUCTION && *(u16 *)c->Rip == 0x0b0f && c->Rip >= 0x100000000 && c->Rip < 0x7000'0000'0000 && (u32)c->Rax != 0 && (c->Rax >> 24 == 2)) {
        c->Rcx = c->Rip + 2; c->Rip = (u64)host_entry;  // a patched `syscall`: do what the processor would, but come to us
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    bool mac = t && c->Rip < 0x7000'0000'0000;
    int sig = access ? 11 : code == EXCEPTION_ILLEGAL_INSTRUCTION || code == EXCEPTION_PRIV_INSTRUCTION ? 4 : code == EXCEPTION_BREAKPOINT || code == EXCEPTION_SINGLE_STEP ? 5 :
              code == EXCEPTION_INT_DIVIDE_BY_ZERO || code == EXCEPTION_INT_OVERFLOW ? 8 : 11;
    if (code == EXCEPTION_BREAKPOINT) c->Rip++;         // Windows reports the int3 itself, Linux the address after it
    static bool show = trace_level || GetEnvironmentVariableA("CIDER_FAULTS", 0, 0);     // also faults that the program handles
    if (show && mac) crash_report(e);
    if (mac && signal_from_fault(t, c, sig, access ? (readable(page_down(addr)) ? 2 : 1) : 1, addr)) return EXCEPTION_CONTINUE_EXECUTION;
    crash_report(e);
    process_exit(128 + sig, sig);
}

// ---- start ----
static void usage() {
    fprintf(stderr, "usage: cider [--root <folder that is / for the program>] [--folder <Windows folder shown as /Volumes/win>] [--env NAME=VALUE]... <program> [arguments]\n"
                    "The program is a path inside the root, or a Windows path. CIDER_TRACE=1 shows every call.\n");
    ExitProcess(2);
}

void box_enter();
bool top_level = true;
int wmain(int argc, wchar_t **argv) {
    char v[8]; if (GetEnvironmentVariableA("CIDER_TRACE", v, sizeof v)) trace_level = atoi(v);
    setvbuf(stderr, 0, _IONBF, 0);
    StartInfo start; int want_pid = 0; bool started = argc == 2 && !wcscmp(argv[1], L"--started");      // by the server, for another program
    if (!started) start.env = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/private/var/root", "TMPDIR=/private/tmp", "USER=root", "LANG=en_US.UTF-8"};
    wchar_t self_path[MAX_PATH], full[MAX_PATH]; GetModuleFileNameW(0, self_path, MAX_PATH);
    for (std::wstring d = self_path; root.empty() && d.find(L'\\') != d.npos;) {      // default: a folder "root" next to cider or above it
        d.resize(d.rfind(L'\\')); if (GetFileAttributesW((d + L"\\root\\usr\\lib").c_str()) != INVALID_FILE_ATTRIBUTES) root = d + L"\\root";
    }
    int i = 1;
    for (; !started && i < argc && argv[i][0] == L'-'; i++) {
        std::wstring o = argv[i]; if (i + 1 >= argc) usage();
        if (o == L"--root") { GetFullPathNameW(argv[++i], MAX_PATH, full, 0); root = full; }
        else if (o == L"--folder") { GetFullPathNameW(argv[++i], MAX_PATH, full, 0); outside_root = full; }
        else if (o == L"--env") start.env.push_back(wide_to_utf8(argv[++i]));
        else if (o == L"--pid") want_pid = _wtoi(argv[++i]);        // 1 for launchd
        else if (o == L"--instance") { SetEnvironmentVariableW(L"CIDER_SERVER", argv[++i]); instance = true; auto e = instance_env(); start.env.insert(start.env.begin(), e.begin(), e.end()); }
        else usage();
    }
    if (!root.empty() && root[0] != L'\\') root = L"\\\\?\\" + root;       // for paths of more than 260 letters, which Safari's package has
    if (instance) {                                     // names belong to a root: two copies of Cider with an instance each of the same name would share one server
        wchar_t name[64]; GetEnvironmentVariableW(L"CIDER_SERVER", name, 50); u32 h = 2166136261; for (wchar_t w : root) h = (h ^ towlower(w)) * 16777619;
        swprintf(name + wcslen(name), 10, L"-%08x", h); SetEnvironmentVariableW(L"CIDER_SERVER", name);
    }
    if (instance && i + 1 == argc && !wcscmp(argv[i], L"stop")) return instance_stop();
    if (i >= argc) usage();
    if (!IsProcessorFeaturePresent(PF_RDWRFSGSBASE_AVAILABLE)) die("this Windows or processor does not allow setting the FS base (needs Windows 10 2004 or later, FSGSBASE)");
    AddVectoredExceptionHandler(1, on_exception);
    top_level = !started; base_init(); vm_init(); stubs_init(); io_init(); files_init(!started);
    if (!started) {
        for (int k = i; k < argc; k++) start.args.push_back(wide_to_utf8(argv[k]));
        std::string &prog = start.program = start.args[0];
        if (prog[0] != '/') {        // a Windows path (Mac paths start with /): show its folder to the program as /Volumes/win
            GetFullPathNameW(argv[i], MAX_PATH, full, 0); std::wstring w = full;
            outside_root = w.substr(0, w.rfind(L'\\')); prog = "/Volumes/win/" + wide_to_utf8(w.substr(w.rfind(L'\\') + 1));
        }
        start.args[0] = prog;
    }
    if (GetEnvironmentVariableA("CIDER_DUMP", v, sizeof v)) CloseHandle(CreateThread(0, 0, dump_main, (void *)(u64)atoi(v), 0, 0));
    where_from = print_where; fault_report = print_fault; if (instance) ahead(start.program); client_connect(start, started, want_pid); threads_init(start.ignored); box_enter();
    const std::string &prog = exe_path = start.program; SetThreadDescription(GetCurrentThread(), utf8_to_wide(prog.substr(prog.rfind('/') + 1)).c_str()); cwd_set(start.cwd); umask_set((int)start.umask);
    Thread *t = self(); t->sigmask = start.sigmask; t->rpc_fd = rpc_socket_new();
    commpage_setup(); program_name = prog; profile_init();
    std::string interpreter; LoadedProgram p = load_image(prog, false, &interpreter), d = {};
    u64 header = p.header, entry = p.entry;
    if (p.dynamic) { d = load_image(interpreter, true, nullptr); entry = d.entry; }
    if (!entry) die("%s has no entry point", prog.c_str());
    client_loaded(p, d, start.args); if (prog.find("WebKit.GPU") != prog.npos) media_ahead();

    // The stack: strings, then [header,] argc, argv, 0, envp, 0, apple strings, 0.
    constexpr u64 STACK = 8 << 20;
    i64 base = vm_mmap(0, STACK + PAGE, P_READ | P_WRITE, M_PRIVATE | M_ANON, nullptr, 0); vm_mprotect(base, PAGE, 0);
    u64 sp = main_stack_top = base + PAGE + STACK;
    auto str = [&](const std::string &s) { sp -= s.size() + 1; memcpy((void *)sp, s.c_str(), s.size() + 1); return sp; };
    std::vector<u64> words;
    if (p.dynamic) words.push_back(header);
    words.push_back(start.args.size());
    for (auto &a : start.args) words.push_back(str(a));
    words.push_back(0); for (auto &e : start.env) words.push_back(str(e));
    char elf[40]; snprintf(elf, sizeof elf, "elf_calls=%llx", elf_calls_table());
    words.push_back(0); for (auto &s : {"executable_path=" + prog, "kernfd=" + std::to_string(t->rpc_fd), std::string(elf)}) words.push_back(str(s));
    words.push_back(0);
    sp = (sp - words.size() * 8) & ~15ull; memcpy((void *)sp, words.data(), words.size() * 8);
    trace("start: %s at %llx, stack %llx\n", prog.c_str(), entry, sp);
    t->rsp = sp; t->rip = entry;
    t->in_host = false; enter_mac(t);
    process_exit(0);
}
