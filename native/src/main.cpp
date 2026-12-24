// cider <options> <program> [arguments]: loads a Mach-O program (and dyld) and runs it.
#include "host.h"
#include <shellapi.h>

std::string exe_path;
extern u64 main_stack_top;

// ---- Mach-O loader ----
struct MachHeader {
    u32 magic, cputype, subtype, filetype, ncmds, sizeofcmds, flags, reserved;
};

struct Segment {
    u32 cmd, size;
    char name[16];
    u64 vmaddr, vmsize, fileoff, filesize;
    int maxprot, initprot;
    u32 nsects, flags;
};

struct Section {
    char sect[16], seg[16];
    u64 addr, size;
    u32 rest[8];
};

enum {
    LC_UNIXTHREAD_ = 5,
    LC_LOAD_DYLINKER_ = 0xe,
    LC_SEGMENT_64_ = 0x19,
    LC_UUID_ = 0x1b,
    LC_MAIN_ = 0x80000028,
    MH_EXECUTE_ = 2,
    MH_DYLINKER_ = 7,
    MH_PIE_ = 0x200000,
    CPU_X86_64_ = 0x01000007
};

// Where the x86-64 code starts in a file, which may hold programs for several processors
static u64 find_slice(File &f, const std::string &path) {
    u32 head[2] = {};
    file_read(f, head, 8, 0);
    if (head[0] != MACHO_FAT) return 0;
    u32 n = _byteswap_ulong(head[1]);
    std::vector<u32> arch(std::min(n, 64u) * 5);
    file_read(f, arch.data(), arch.size() * 4, 8);
    u64 slice = 0;
    for (size_t i = 0; i < arch.size(); i += 5)
        if (_byteswap_ulong(arch[i]) == CPU_X86_64_) slice = _byteswap_ulong(arch[i + 2]);
    if (!slice) die("%s has no x86-64 code", path.c_str());
    return slice;
}

static LoadedProgram load_image(const std::string &path, bool dylinker, std::string *interpreter) {
    int err;
    FileP f = open_mac(path, 0, 0, err);
    if (!f || f->kind != File::Disk) die("cannot open %s (Linux error %d)", path.c_str(), err);
    u64 slice = find_slice(*f, path);
    MachHeader h;
    file_read(*f, &h, sizeof h, slice);
    if (h.magic != MACHO_64 || h.cputype != CPU_X86_64_) die("%s is not an x86-64 Mach-O file", path.c_str());
    if (h.filetype != u32(dylinker ? MH_DYLINKER_ : MH_EXECUTE_))
        die("%s has the wrong Mach-O file type %u", path.c_str(), h.filetype);
    std::vector<u8> cmds(h.sizeofcmds);
    file_read(*f, cmds.data(), cmds.size(), slice + sizeof h);
    auto each = [&](auto fn) {
        for (u32 i = 0, p = 0; i < h.ncmds && p + 8 <= cmds.size(); i++) {
            u32 *c = (u32 *)&cmds[p];
            if (c[1] < 8 || p + c[1] > cmds.size()) die("damaged load commands in %s", path.c_str());
            fn(c);
            p += c[1];
        }
    };

    u64 lo = ~0ull, hi = 0;
    bool any = false;
    each([&](u32 *c) {
        if (c[0] == LC_SEGMENT_64_) {
            auto *s = (Segment *)c;
            if (s->vmsize && strcmp(s->name, "__PAGEZERO")) {
                if (!any || s->vmaddr < lo) lo = s->vmaddr;
                hi = std::max(hi, s->vmaddr + s->vmsize);
                any = true;
            }
        }
    });
    if (!any) die("%s has no segments", path.c_str());
    u64 slide = 0;
    if (dylinker || (h.flags & MH_PIE_)) {
        // find room for all segments
        i64 at = vm_mmap(dylinker ? 0x7'0000'0000 : lo, hi - lo, 0, M_PRIVATE | M_ANON, nullptr, 0);
        if (at < 0) die("no room for %s", path.c_str());
        vm_munmap(at, hi - lo);
        slide = at - lo;
    }
    LoadedProgram r = {};
    bool has_dylinker = false;
    each([&](u32 *c) {
        if (c[0] == LC_LOAD_DYLINKER_) {
            has_dylinker = true;
            if (interpreter) *interpreter = (char *)c + c[2];
        }
    });
    each([&](u32 *c) {
        if (c[0] == LC_SEGMENT_64_) {
            auto *s = (Segment *)c;
            if (!s->vmsize || !strcmp(s->name, "__PAGEZERO")) return;
            u64 at = s->vmaddr + slide, file_part = page_up(s->filesize);
            bool code = s->initprot & P_EXEC;
            if (s->filesize &&
                vm_mmap(at, s->filesize, P_READ | P_WRITE, M_PRIVATE | M_FIXED, f, slice + s->fileoff) != (i64)at)
                die("cannot map %s of %s", s->name, path.c_str());
            // The rest of the last page must read as zero
            memset((void *)(at + s->filesize), 0, file_part - s->filesize);
            if (page_up(s->vmsize) > file_part) {
                vm_mmap(at + file_part, s->vmsize - file_part, P_READ | P_WRITE, M_PRIVATE | M_FIXED | M_ANON, nullptr,
                        0);
            }
            if (code) {
                PatchCount n = patch_code((u8 *)at, s->filesize, !dylinker && !has_dylinker);
                trace("load: %s %s at %llx: %zu gs, %zu syscall sites\n", path.c_str(), s->name, at, n.gs, n.calls);
                if (dylinker && !s->fileoff) hook_paths(*f, at, slice);
            }
            vm_mprotect(at, page_up(s->vmsize), s->initprot);
            if (!s->fileoff && s->filesize) r.header = at;
            for (u32 i = 0; i < s->nsects; i++) {
                auto *x = (Section *)(s + 1) + i;
                if (!strncmp(x->sect, "__all_image_info", 16)) {
                    r.dyld_info = x->addr + slide;
                    r.dyld_info_size = x->size;
                }
            }
        } else if (c[0] == LC_UUID_) {
            memcpy(r.uuid, c + 2, 16);
        } else if (c[0] == LC_UNIXTHREAD_) {
            r.entry = *(u64 *)(c + 4 + 16 * 2) + slide; // x86_thread_state64.rip
        } else if (c[0] == LC_MAIN_ && !r.entry) {
            r.entry = r.header + *(u64 *)(c + 2);
        }
    });
    r.dynamic = has_dylinker;
    return r;
}

// ---- the page of system facts that macOS maps at a fixed address ----
static void commpage_setup() {
    constexpr u64 at = 0x7fffffe00000;
    u8 *p = (u8 *)VirtualAlloc((void *)at, PAGE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    // A system DLL landed there by chance
    if (!p) die("the commpage address is taken in this process; run the program again");
    int r1[4], r7[4];
    __cpuid(r1, 1);
    __cpuidex(r7, 7, 0);
    auto bit = [](int reg, int b) { return (u64)(reg >> b & 1); };
    u64 caps = bit(r1[3], 23) | bit(r1[3], 25) << 1 | bit(r1[3], 26) << 2 | bit(r1[2], 0) << 3 | 0x20 | 0x80 |
               bit(r1[2], 9) << 8 | 0x200 | bit(r1[2], 19) << 10 | bit(r1[2], 20) << 11 | bit(r1[2], 25) << 12 |
               bit(r1[2], 28) << 24 | bit(r1[2], 30) << 25 | bit(r1[2], 29) << 26 | bit(r7[1], 9) << 27 |
               bit(r1[2], 12) << 28 | bit(r7[1], 5) << 29 | bit(r7[1], 3) << 30 | bit(r7[1], 8) << 31 |
               bit(r7[1], 19) << 34 | bit(r7[1], 18) << 35;
    u8 n = (u8)std::min<DWORD>(255, GetActiveProcessorCount(ALL_PROCESSOR_GROUPS));
    caps |= (u64)n << 16;
    MEMORYSTATUSEX m = {sizeof m};
    GlobalMemoryStatusEx(&m);
    strcpy((char *)p, "commpage 64-bit");
    *(u64 *)(p + 0x10) = caps;
    *(u16 *)(p + 0x1e) = 14;
    *(u32 *)(p + 0x20) = (u32)caps;
    *(u16 *)(p + 0x26) = 64;
    p[0x34] = p[0x35] = p[0x36] = n;
    *(u64 *)(p + 0x38) = m.ullTotalPhys;
    p[0x4d] = p[0x4e] = 12;
    DWORD old;
    VirtualProtect(p, PAGE, PAGE_READONLY, &old);
}

// ---- start ----
static void usage() {
    fprintf(stderr, "usage: cider [--root <folder that is / for the program>] [--folder <Windows folder shown as "
                    "/Volumes/win>] [--env NAME=VALUE]... <program> [arguments]\n"
                    "The program is a path inside the root, or a Windows path. CIDER_TRACE=1 shows every call.\n");
    ExitProcess(2);
}

bool top_level = true;

static std::wstring full_path(const wchar_t *p) {
    wchar_t full[MAX_PATH];
    GetFullPathNameW(p, MAX_PATH, full, 0);
    return full;
}

// A folder "root" next to cider or above it
static std::wstring default_root() {
    wchar_t self_path[MAX_PATH];
    GetModuleFileNameW(0, self_path, MAX_PATH);
    for (std::wstring d = self_path; d.find(L'\\') != d.npos;) {
        d.resize(d.rfind(L'\\'));
        if (GetFileAttributesW((d + L"\\root\\usr\\lib").c_str()) != INVALID_FILE_ATTRIBUTES) return d + L"\\root";
    }
    return L"";
}

// The options before the program; = its index in `argv`
static int read_options(int argc, wchar_t **argv, StartInfo &start, int &want_pid) {
    int i = 1;
    for (; i < argc && argv[i][0] == L'-'; i++) {
        std::wstring o = argv[i];
        if (i + 1 >= argc) usage();
        const wchar_t *value = argv[++i];
        if (o == L"--root") {
            root = full_path(value);
        } else if (o == L"--folder") {
            outside_root = full_path(value);
        } else if (o == L"--env") {
            start.env.push_back(wide_to_utf8(value));
        } else if (o == L"--pid") {
            want_pid = _wtoi(value); // 1 for launchd
        } else if (o == L"--instance") {
            SetEnvironmentVariableW(L"CIDER_SERVER", value);
            instance = true;
            auto e = instance_env();
            start.env.insert(start.env.begin(), e.begin(), e.end());
        } else {
            usage();
        }
    }
    return i;
}

// Names belong to a root: two copies of Cider with an instance each of the same name would share one server
static void name_instance() {
    wchar_t name[64];
    GetEnvironmentVariableW(L"CIDER_SERVER", name, 50);
    u32 hash = 2166136261; // FNV-1a
    for (wchar_t w : root)
        hash = (hash ^ towlower(w)) * 16777619;
    swprintf(name + wcslen(name), 10, L"-%08x", hash);
    SetEnvironmentVariableW(L"CIDER_SERVER", name);
}

// A Windows path (Mac paths start with /): shows its folder to the program as /Volumes/win
static std::string program_path(const wchar_t *given) {
    std::string mac = wide_to_utf8(given);
    if (mac[0] == '/') return mac;
    std::wstring w = full_path(given);
    outside_root = w.substr(0, w.rfind(L'\\'));
    return "/Volumes/win/" + wide_to_utf8(w.substr(w.rfind(L'\\') + 1));
}

// The stack as a program finds it: strings, then [header,] argc, argv, 0, envp, 0, apple strings, 0. = where it ends
static u64 first_stack(const LoadedProgram &p, const StartInfo &start) {
    constexpr u64 STACK = 8 << 20;
    i64 base = vm_mmap(0, STACK + PAGE, P_READ | P_WRITE, M_PRIVATE | M_ANON, nullptr, 0);
    vm_mprotect(base, PAGE, 0);
    u64 sp = main_stack_top = base + PAGE + STACK;
    auto str = [&](const std::string &s) {
        sp -= s.size() + 1;
        memcpy((void *)sp, s.c_str(), s.size() + 1);
        return sp;
    };
    std::vector<u64> words;
    if (p.dynamic) words.push_back(p.header);
    words.push_back(start.args.size());
    for (auto &a : start.args)
        words.push_back(str(a));
    words.push_back(0);
    for (auto &e : start.env)
        words.push_back(str(e));
    char elf[40];
    snprintf(elf, sizeof elf, "elf_calls=%llx", elf_calls_table());
    words.push_back(0);
    for (auto &s : {"executable_path=" + start.program, "kernfd=" + std::to_string(self()->rpc_fd), std::string(elf)})
        words.push_back(str(s));
    words.push_back(0);
    sp = (sp - words.size() * 8) & ~15ull;
    memcpy((void *)sp, words.data(), words.size() * 8);
    return sp;
}

int wmain(int argc, wchar_t **argv) {
    char v[8];
    if (GetEnvironmentVariableA("CIDER_TRACE", v, sizeof v)) trace_level = atoi(v);
    setvbuf(stderr, 0, _IONBF, 0);
    StartInfo start;
    int want_pid = 0, program = 1;
    root = default_root();
    bool started = argc == 2 && !wcscmp(argv[1], L"--started"); // by the server, for another program
    if (!started) {
        start.env = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/private/var/root", "TMPDIR=/private/tmp", "USER=root",
                     "LANG=en_US.UTF-8"};
        program = read_options(argc, argv, start, want_pid);
    }
    // For paths of more than 260 letters, which Safari's package has
    if (!root.empty() && root[0] != L'\\') root = L"\\\\?\\" + root;
    if (instance) name_instance();
    if (instance && program + 1 == argc && !wcscmp(argv[program], L"stop")) return instance_stop();
    if (program >= argc) usage();
    if (!IsProcessorFeaturePresent(PF_RDWRFSGSBASE_AVAILABLE))
        die("this Windows or processor does not allow setting the FS base (needs Windows 10 2004 or later, FSGSBASE)");
    faults_init();
    top_level = !started;
    base_init();
    vm_init();
    stubs_init();
    io_init();
    files_init(!started);
    if (!started) {
        for (int i = program; i < argc; i++)
            start.args.push_back(wide_to_utf8(argv[i]));
        start.program = start.args[0] = program_path(argv[program]);
    }
    reports_init();
    if (instance) ahead(start.program);
    client_connect(start, started, want_pid);
    threads_init(start.ignored);
    box_enter();
    const std::string &prog = exe_path = start.program;
    SetThreadDescription(GetCurrentThread(), utf8_to_wide(prog.substr(prog.rfind('/') + 1)).c_str());
    cwd_set(start.cwd);
    umask_set((int)start.umask);
    Thread *t = self();
    t->sigmask = start.sigmask;
    t->rpc_fd = rpc_socket_new();
    commpage_setup();
    program_name = prog;
    profile_init();
    std::string interpreter;
    LoadedProgram p = load_image(prog, false, &interpreter), dyld = {};
    if (p.dynamic) dyld = load_image(interpreter, true, nullptr);
    u64 entry = p.dynamic ? dyld.entry : p.entry;
    if (!entry) die("%s has no entry point", prog.c_str());
    client_loaded(p, dyld, start.args);
    if (prog.find("WebKit.GPU") != prog.npos) media_ahead();

    t->rsp = first_stack(p, start);
    t->rip = entry;
    trace("start: %s at %llx, stack %llx\n", prog.c_str(), t->rip, t->rsp);
    t->in_host = false;
    enter_mac(t);
    process_exit(0);
}
