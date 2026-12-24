// Starting other programs: exec(), fork() and posix_spawn(). The server starts them; here is worked out how.
#include "client_state.h"

// ---- starting programs ----
struct Fd {
    FileP f;
    bool cloexec;
};

// flags: 1 group, 2 new session
struct Launch {
    StartInfo s;
    std::map<int, Fd> fds;
    u64 flags = 0, group = 0;
    std::vector<u32> names;
    u32 bootstrap = 0;
};

// What a "#!" line or a Mach-O header says about how to run the program; an errno if it cannot be.
static int find_interpreter(StartInfo &s) {
    for (int depth = 0; depth < 4; depth++) {
        int err;
        FileP f = open_mac(s.program, 0, 0, err);
        if (!f) return err;
        if (f->kind != File::Disk) return E_ACCES;
        char b[513] = {};
        i64 n = file_read(*f, b, 512, 0);
        if (n < 4) return E_NOEXEC;
        u32 magic = *(u32 *)b;
        if (magic == MACHO_64 || magic == MACHO_FAT) return 0;
        if (b[0] != '#' || b[1] != '!') {
            for (int i = 0; i < 4; i++)
                if (b[i] < 32 && b[i] != '\n' && b[i] != '\t' || b[i] == 127) return E_NOEXEC;
            strcpy(b, "#!/bin/sh\n");
        }
        std::string line(b + 2, strcspn(b + 2, "\n"));
        size_t i = line.find_first_not_of(" \t");
        if (i == line.npos) return E_NOEXEC;
        size_t j = line.find_first_of(" \t", i), k = j == line.npos ? j : line.find_first_not_of(" \t", j);
        std::vector<std::string> args = {line.substr(i, j - i)};
        if (k != line.npos) args.push_back(line.substr(k, line.find_last_not_of(" \t\r") + 1 - k));
        args.push_back(s.program);
        if (s.args.size() > 1) args.insert(args.end(), s.args.begin() + 1, s.args.end());
        s.program = args[0];
        s.args = args;
    }
    return E_LOOP;
}

static i64 launch(Launch &l, bool exec) {
    if (int e = find_interpreter(l.s)) return -e;
    Packer p;
    p.str(wide_to_utf8(root));
    p.str(wide_to_utf8(outside_root));
    p.str(l.s.program);
    p.list(l.s.args);
    p.list(l.s.env);
    p.str(l.s.cwd);
    p.num(l.s.sigmask);
    p.num(l.s.ignored);
    p.num(l.s.umask);
    p.num(l.s.flags);
    std::vector<Wire> w;
    std::vector<FileP> keep;
    for (auto &x : l.fds) {
        if (!x.second.cloexec && can_travel(*x.second.f)) {
            w.push_back(to_wire(x.first, x.second.f));
            keep.push_back(x.second.f);
            p.num((u64)x.second.f.get());
        }
    }
    Thread *t = self();
    Slot &s = *t->slot;
    u64 a[8] = {
        (u64)p.b.data(), p.b.size(), l.flags, l.group, (u64)l.names.data(), l.bootstrap, l.names.size() - l.bootstrap};
    memcpy(s.in, a, sizeof a);
    s.number = exec ? H_EXEC : H_SPAWN;
    s.fds = (u64)w.data();
    s.fd_count = (u32)w.size();
    s.fd_room = 0;
    exchange(t);
    return *(i64 *)s.out;
}

static Launch as_we_are(Thread *t) {
    Launch l;
    l.s.cwd = cwd_get();
    l.s.sigmask = t->sigmask;
    l.s.ignored = signals_ignored();
    l.s.umask = umask_set(-1);
    fd_each([&](int fd, FileP f, bool cloexec) { l.fds[fd] = {f, cloexec}; });
    return l;
}

static std::vector<std::string> strings(const char **p) {
    std::vector<std::string> v;
    if (p) {
        while (*p)
            v.push_back(*p++);
    }
    return v;
}

// Darling's sys_execve() starts its loader: "/mldr", with argv[0] = "/mldr!<program>" and the program's own
// arguments, or for a script its interpreter and arguments. Settings for that loader come first in the environment.
i64 exec(Thread *t, const u64 *a) {
    Launch l = as_we_are(t);
    l.s.args = strings((const char **)a[1]);
    l.s.program = (const char *)a[0];
    auto &v = l.s.args;
    if (l.s.program == "/mldr" && !v.empty()) {
        size_t bang = v[0].find('!');
        l.s.program = bang == std::string::npos ? v.size() > 1 ? v[1] : "" : v[0].substr(bang + 1);
        v.erase(v.begin());
        if (bang == std::string::npos && !v.empty()) v[0] = l.s.program;
    }
    for (auto &e : strings((const char **)a[2]))
        if (e.compare(0, 7, "__mldr_")) l.s.env.push_back(e);
    i64 r = launch(l, true);
    if (r < 0) return r;
    // The new program has our number now. If a Windows program waits for us, it wants to know how that one ends.
    if (HANDLE next = (HANDLE)r) {
        relaying = true;
        thread_each([&](Thread *o) {
            if (o != t) SuspendThread(o->handle);
        });
        WaitForSingleObject(next, INFINITE);
        DWORD code = 0;
        GetExitCodeProcess(next, &code);
        TerminateProcess(GetCurrentProcess(), code);
    }
    TerminateProcess(GetCurrentProcess(), 0);
    return 0;
}

// fork(): Windows can copy a process, with this one thread in it, but the copy is a stranger to the server. It gets
// copies of the inheritable handles under the same numbers, so all are made so first.
struct CloneInfo {
    ULONG length;
    HANDLE process, thread, pid, tid;
    char image[64];
};

enum : ULONG { CLONE_SUSPENDED = 1, CLONE_INHERIT_HANDLES = 2 };

constexpr LONG STATUS_PROCESS_CLONED = 0x129; // what the copy gets as its answer

extern "C" LONG __stdcall RtlCloneUserProcess(ULONG flags, void *, void *, HANDLE debug, CloneInfo *);
#pragma comment(lib, "ntdll.lib")

int fork_process(Thread *t) {
    fflush(stdout);
    fflush(stderr);
    locks_take();
    DWORD left = 0;
    GetProcessHandleCount(GetCurrentProcess(), &left);
    DWORD flags;
    for (u64 h = 4; left && h < 1 << 24; h += 4) {
        if (GetHandleInformation((HANDLE)h, &flags)) {
            SetHandleInformation((HANDLE)h, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
            left--;
        }
    }
    CloneInfo c = {sizeof c};
    LONG r = RtlCloneUserProcess(CLONE_SUSPENDED | CLONE_INHERIT_HANDLES, 0, 0, 0, &c);
    locks_release();
    if (r != STATUS_PROCESS_CLONED) { // the parent
        if (r) {
            fprintf(stderr, "cider: fork: Windows error %lx\n", r);
            return -E_AGAIN;
        }
        int pid = (int)server(H_FORK, {(u64)c.pid});
        if (pid < 0) TerminateProcess(c.process, 1);
        CloseHandle(c.thread);
        CloseHandle(c.process);
        return pid;
    }
    top_level = false;
    threads_fork();
    io_fork();
    fd_each([](int, FileP f, bool) {
        if (f->kind == File::Inet) inet_attach(*f);
    });
    UnmapViewOfFile(shared);
    t->slot = nullptr;
    wchar_t name[64];
    GetEnvironmentVariableW(L"CIDER_SERVER", name, 64);
    HANDLE pipe;
    while ((pipe = open_pipe(name)) == INVALID_HANDLE_VALUE) {
        if (GetLastError() == ERROR_PIPE_BUSY)
            Sleep(1);
        else
            die("fork: no server (error %lu)", GetLastError());
    }
    connect_to(pipe, 0);
    client_thread_start(t);
    return 0;
}

// Darling's sys_posix_spawn(pid *, path, description, argv, envp), which would fork, prepare the copy and exec. Here
// the preparation is done on a list of what the new process shall have. The numbers are those of xnu's
// sys/spawn_internal.h.
static int signal_to_linux(int s) {
    static const u8 map[32] = {0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  7,  11, 31, 13, 14, 15,
                               23, 16, 20, 18, 17, 21, 22, 29, 24, 25, 26, 27, 28, 30, 10, 12};
    return map[s];
}

// POSIX_SPAWN_*, without the prefix
enum {
    SPAWN_SETPGROUP = 2,
    SPAWN_SETSIGDEF = 4,
    SPAWN_SETSIGMASK = 8,
    SPAWN_SETEXEC = 0x40,
    SPAWN_START_SUSPENDED = 0x80,
    SPAWN_SETSID = 0x400,
    SPAWN_CLOEXEC_DEFAULT = 0x4000
};

struct SpawnAttr {
    short flags, pad;
    u32 sigdefault, sigmask;
    int group;
    int prefs[4];
};

// What a started program's files shall be
enum { PSFA_OPEN, PSFA_CLOSE, PSFA_DUP2, PSFA_INHERIT, PSFA_FILEPORT_DUP2, PSFA_CHDIR, PSFA_FCHDIR };

struct FileAction {
    int type, fd;

    union {
        struct {
            int oflag;
            u16 mode;
            char path[1024];
        } open;

        struct {
            int fd;
        } dup2;

        char dir[1024];
    };
};

struct FileActions {
    int room, count;
    FileAction list[1];
};

// What its ports shall be: a special one (of these, only the bootstrap port matters), or one of the registered
enum { PSPA_SPECIAL = 0, PSPA_REGISTERED = 4, TASK_BOOTSTRAP = 4 };

struct PortAction {
    int type;
    u32 mask, port;
    int behavior, flavor, which;
};

struct PortActions {
    int room, count;
    PortAction list[1];
};

struct SpawnDesc {
    u64 attr_size;
    SpawnAttr *attr;
    u64 files_size;
    FileActions *files;
    u64 ports_size;
    PortActions *ports;
};

// macOS' O_ numbers as Linux'
constexpr int BSD_O_CLOEXEC = 0x1000000;

static int open_flags(int bsd) {
    static const int map[][2] = {
        {4, O_NONBLOCK_}, {8, O_APPEND_},       {0x200, O_CREAT_},        {0x400, O_TRUNC_},
        {0x800, O_EXCL_}, {0x100, O_NOFOLLOW_}, {0x100000, O_DIRECTORY_}, {BSD_O_CLOEXEC, O_CLOEXEC_}};
    int r = bsd & 3;
    for (auto &m : map)
        if (bsd & m[0]) r |= m[1];
    return r;
}

static std::string absolute(const Launch &l, const std::string &p) { return p[0] == '/' ? p : l.s.cwd + "/" + p; }

static void apply_attributes(Launch &l, const SpawnAttr &attr) {
    int flags = attr.flags;
    if (flags & SPAWN_SETPGROUP) {
        l.flags |= 1;
        l.group = attr.group;
    }
    if (flags & SPAWN_SETSID) l.flags |= 2;
    if (flags & SPAWN_SETSIGDEF) {
        for (int s = 1; s < 32; s++)
            if (attr.sigdefault >> (s - 1) & 1) l.s.ignored &= ~(1ull << (signal_to_linux(s) - 1));
    }
    if (flags & SPAWN_SETSIGMASK) {
        l.s.sigmask = 0;
        for (int s = 1; s < 32; s++)
            if (attr.sigmask >> (s - 1) & 1) l.s.sigmask |= 1ull << (signal_to_linux(s) - 1);
    }
    if (flags & SPAWN_START_SUSPENDED) l.s.flags |= 1;
    if (flags & SPAWN_CLOEXEC_DEFAULT) {
        for (auto &f : l.fds)
            f.second.cloexec = true;
    }
}

static i64 apply_files(Launch &l, FileActions &files) {
    int err = 0;
    for (int i = 0; i < files.count; i++) {
        FileAction &f = files.list[i];
        switch (f.type) {
        case PSFA_OPEN: {
            FileP n = open_mac(absolute(l, f.open.path), open_flags(f.open.oflag), f.open.mode, err);
            if (!n) return -err;
            l.fds[f.fd] = {n, (f.open.oflag & BSD_O_CLOEXEC) != 0};
            break;
        }
        case PSFA_CLOSE:
            if (!l.fds.erase(f.fd)) return -E_BADF;
            break;
        case PSFA_DUP2: {
            if (!l.fds.count(f.fd)) return -E_BADF;
            Fd x = l.fds[f.fd];
            x.cloexec = false;
            l.fds[f.dup2.fd] = x;
            break;
        }
        case PSFA_INHERIT:
            if (!l.fds.count(f.fd)) return -E_BADF;
            l.fds[f.fd].cloexec = false;
            break;
        case PSFA_FILEPORT_DUP2: {
            std::vector<FileP> got;
            if (i64 e = fileport_file((u32)f.fd, got)) return e;
            l.fds[f.dup2.fd] = {got[0], false};
            break;
        }
        case PSFA_CHDIR: {
            FileP n = open_mac(absolute(l, f.dir), O_DIRECTORY_, 0, err);
            if (!n) return -err;
            l.s.cwd = n->path;
            break;
        }
        case PSFA_FCHDIR:
            if (!l.fds.count(f.fd)) return -E_BADF;
            l.s.cwd = l.fds[f.fd].f->path;
            break;
        default: return -E_INVAL;
        }
    }
    return 0;
}

static void apply_ports(Launch &l, PortActions &ports) {
    std::vector<u32> registered;
    for (int i = 0; i < ports.count; i++) {
        PortAction &p = ports.list[i];
        if (p.type == PSPA_SPECIAL && p.which == TASK_BOOTSTRAP)
            l.names.push_back(p.port);
        else if (p.type == PSPA_REGISTERED)
            registered.push_back(p.port);
    }
    l.bootstrap = (u32)l.names.size();
    l.names.insert(l.names.end(), registered.begin(), registered.end());
}

i64 spawn(Thread *t, const u64 *a, bool &replace) {
    auto *d = (SpawnDesc *)a[2];
    // SETEXEC: Darling's own code does it in this process, and then execs
    if ((replace = d && d->attr && d->attr->flags & SPAWN_SETEXEC)) return 0;
    Launch l = as_we_are(t);
    if (d && d->attr) apply_attributes(l, *d->attr);
    if (d && d->files) {
        if (i64 e = apply_files(l, *d->files)) return e;
    }
    if (d && d->ports_size) apply_ports(l, *d->ports);
    l.s.program = absolute(l, (char *)a[1]);
    l.s.args = strings((const char **)a[3]);
    if (l.s.args.empty()) l.s.args.push_back(l.s.program);
    l.s.env = strings((const char **)a[4]);
    i64 r = launch(l, false);
    if (r < 0) return r;
    if (a[0]) *(int *)a[0] = (int)r;
    return 0;
}
