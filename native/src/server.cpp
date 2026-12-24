// ciderserver.exe <name> [--keep]: what the Mac processes of one "instance" share. Every cider.exe connects here
// once; then each of its threads has a thread here, which answers its requests one after the other. Ends with its
// last process.
#include "server_state.h"
#include <set>

extern "C" u64 ns_per_tick, realtime_offset;
extern "C" LONG __stdcall NtResumeProcess(HANDLE);
#pragma comment(lib, "ntdll.lib")

static std::wstring server_name;
static bool keep;

// --system: launchd runs here
const wchar_t *system_root;
HANDLE system_up = CreateEventW(0, TRUE, FALSE, 0);

ProcP shellspawn; // the last service that starts; programs get its ports (launchd's own has none)
HANDLE job;       // ends the processes with the server

// Everything here is guarded by IoLock.
std::map<int, ProcP> procs;

static std::map<DWORD, ProcP> starting; // by Windows' number

std::list<Zombie> zombies;

// The first number differs from start to start. Safari's lock on the bookmarks file names its owner by number: with
// the same one each time, the lock that a killed Safari left behind looked like its successor's own, and no bookmark
// was ever saved again.
static int first_pid() {
    FILETIME t;
    GetSystemTimeAsFileTime(&t);
    return 1000 + (int)((((u64)t.dwHighDateTime << 32 | t.dwLowDateTime) / 10000000) % 60000);
}

static int next_pid = first_pid(), init_pid;
static u32 next_serial = 2;
static int next_tid = 100000;

Proc::~Proc() {
    for (HANDLE h : {process, call_event, done_event, new_event, loaded, arrived, retire, gone})
        if (h) CloseHandle(h);
    if (s) UnmapViewOfFile(s);
}

ProcP proc_find(int pid) {
    IoLock g;
    auto i = procs.find(pid);
    return i == procs.end() ? nullptr : i->second;
}

std::vector<ProcP> proc_list() {
    std::vector<ProcP> l;
    {
        IoLock g;
        for (auto &p : procs)
            l.push_back(p.second);
    }
    std::sort(l.begin(), l.end(), [](auto &a, auto &b) { return a->serial < b->serial; });
    return l;
}

void process_exit(int code, int) {
    fflush(stderr);
    TerminateProcess(GetCurrentProcess(), code);
    for (;;)
        Sleep(INFINITE);
}

static bool new_console() { return !GetConsoleCP(); }

// CIDER_STARTS=<file>: when each program was asked for, had its libraries and ended. tests/start.py --starts reads it
void tell(const char *what, int pid, const std::string &path) {
    static FILE *f = [] {
        wchar_t w[MAX_PATH];
        return GetEnvironmentVariableW(L"CIDER_STARTS", w, MAX_PATH) ? _wfsopen(w, L"w", _SH_DENYNO) : nullptr;
    }();
    if (!f) return;
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    fprintf(f, "%lld\t%s\t%d\t%s\n", t.QuadPart, what, pid, path.c_str());
    fflush(f);
}

// The program that a person started has no need of launchd and its services while it loads its libraries, which takes
// about as long as theirs do. It waits here at its first message or connection, and then gets the ports that it would
// have inherited.
void wait_for_system(Proc &p) {
    static std::mutex one;
    std::lock_guard g(one);
    if (!p.late) return;
    tell("waits", p.pid, p.path);
    HANDLE h[] = {system_up, p.process};
    if (WaitForMultipleObjects(2, h, FALSE, 60000) != WAIT_OBJECT_0) {
        fprintf(stderr, "ciderserver: launchd does not get ready\n");
        TerminateProcess(p.process, 1);
        return;
    }
    mach_task_late(p, *shellspawn);
    p.late = false;
    tell("goes on", p.pid, p.path);
}

// Programs of Darling's start-up that have nothing to do here, while launchctl waits for one after the other. Two
// shell scripts link sockets of a Linux system. darling-prefsd writes what two settings files say into the system's
// version files; without them those already have the values it would write (it runs when one is made later).
// text: the program and its arguments, packed
static bool pointless(const std::string &text) {
    if (!system_root || WaitForSingleObject(system_up, 0) == WAIT_OBJECT_0) return false;
    if (text.find("/Volumes/SystemRoot/run/cups") != text.npos ||
        text.find("/Volumes/SystemRoot/var/run/.heim") != text.npos)
        return true;
    if (text.find("/usr/libexec/darling-prefsd") == text.npos) return false;
    for (const wchar_t *n : {L"platform", L"security"}) {
        if (GetFileAttributesW(
                (std::wstring(system_root) + L"\\Library\\Preferences\\org.darlinghq." + n + L".plist").c_str()) !=
            INVALID_FILE_ATTRIBUTES)
            return false;
    }
    return true;
}

// (text, size, flags, group, port names, bootstrap ones, registered ones)
i64 start(Proc &from, Slot &s, const u64 *a, bool exec) {
    ProcP c = std::make_shared<Proc>();
    std::vector<Wire> wires;
    c->blob = std::string(std::min<u64>(a[1], 16 << 20), 0);
    if (!proc_copy(from, a[0], c->blob.data(), c->blob.size(), false, false)) return -E_FAULT;
    if (pointless(c->blob)) {
        tell("refused", 0, "nothing to do");
        return -E_NOENT;
    }
    auto files = files_in(from, s, &wires);
    for (size_t i = 0; i < files.size(); i++)
        c->files.push_back({wires[i], files[i]});
    if (a[5] + a[6])
        if (int e = mach_ports_prepare(*c, a[4], (u32)a[5], (u32)a[6])) return e;
    {
        IoLock g;
        if (exec) {
            c->pid = from.pid;
            c->parent = from.parent;
            c->group = from.group;
            c->session = from.session;
            c->replaces = procs[from.pid];
            c->top = from.top;
        } else {
            c->pid = next_pid++;
            c->parent = from.pid;
            c->group = a[2] & 1 ? a[3] ? (int)a[3] : c->pid : from.group;
            c->session = from.session;
            if (a[2] & 2) c->session = c->group = c->pid;
        }
    }
    tell("asked", c->pid, c->blob.substr(0, c->blob.find('\0')));
    {
        Unpacker u{c->blob.data(), c->blob.data() + c->blob.size()};
        c->root = utf8_to_wide(u.str());
        if (from.root.empty()) from.root = c->root;
        u.str();
        std::string program = u.str();
        c->box = box_of(program);
        if (c->box) c->path = program;
    }
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(0, exe, MAX_PATH);
    wcscpy(wcsrchr(exe, L'\\') + 1, L"cider.exe");
    wchar_t line[] = L"cider --started";
    STARTUPINFOEXW si = {sizeof si};
    PROCESS_INFORMATION pi;
    // Ends with us from the first moment, also before it runs
    u8 list[256];
    SIZE_T size = sizeof list;
    si.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)list;
    if (!InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size) ||
        !UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &job, sizeof job, 0, 0))
        return -errno_of(GetLastError());
    // Rather no page than one that is not shut in
    if (c->box) {
        if (!box_start(*c, exe, job, pi)) return -E_ACCES;
    } else if (!CreateProcessW(exe, line, 0, 0, TRUE,
                               EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | (new_console() ? CREATE_NO_WINDOW : 0),
                               0, 0, &si.StartupInfo, &pi)) {
        return -errno_of(GetLastError());
    }
    c->process = pi.hProcess;
    {
        IoLock g;
        starting[pi.dwProcessId] = c;
    }
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
    HANDLE h[2] = {exec ? c->arrived : c->loaded, c->process};
    if (WaitForMultipleObjects(2, h, FALSE, INFINITE) == 1) {
        IoLock g;
        starting.erase(pi.dwProcessId);
        return -E_NOEXEC;
    }
    // Whoever started the first program waits for a Windows process that must not end yet: see exec() in spawn.cpp
    if (exec) {
        HANDLE o = 0;
        if (from.top) {
            DuplicateHandle(GetCurrentProcess(), c->process, from.process, &o,
                            SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, 0);
        }
        return (i64)o;
    }
    mach_proc_event(from.pid, NOTE_FORK_, c->pid);
    return c->pid;
}

// Windows process `win_pid`, which does not run yet, is a copy of `from`
i64 fork_(Proc &from, u32 win_pid) {
    ProcP c = std::make_shared<Proc>();
    c->process = OpenProcess(PROCESS_ALL_ACCESS, FALSE, win_pid);
    if (!c->process) return -E_AGAIN;
    {
        IoLock g;
        c->pid = next_pid++;
        c->parent = from.pid;
        c->group = from.group;
        c->session = from.session;
        c->table = from.table;
        starting[win_pid] = c;
    }
    c->forked = true;
    c->root = from.root;
    c->path = from.path;
    c->args = from.args;
    memcpy(c->uuid, from.uuid, 16);
    memcpy(c->dyld_info, from.dyld_info, 16);
    NtResumeProcess(c->process);
    HANDLE h[2] = {c->arrived, c->process};
    if (WaitForMultipleObjects(2, h, FALSE, INFINITE) == 1) {
        IoLock g;
        starting.erase(win_pid);
        return -E_AGAIN;
    }
    mach_proc_event(from.pid, NOTE_FORK_, c->pid);
    return c->pid;
}

// A child can be collected (ready) once its SIGCHLD is out, as on macOS. In the moment before that a caller waits,
// also with WNOHANG or when that signal interrupts it: the signal's handler asks for the child and must find it.
i64 wait_child(Proc &p, i64 pid, i64 options, u64 *out) {
    constexpr i64 RUNNING = -4096;
    bool ending = false;
    auto look = [&](bool &) -> i64 {
        auto wanted = [&](int id, int parent, int group) {
            return parent == p.pid && (pid > 0 ? id == pid : pid == 0 ? group == p.group : pid == -1 || group == -pid);
        };
        bool any = ending = false;
        for (auto z = zombies.begin(); z != zombies.end(); ++z) {
            if (wanted(z->pid, z->parent, z->group)) {
                if (!z->ready) {
                    ending = true;
                    continue;
                }
                int id = z->pid;
                out[0] = z->status;
                out[1] = z->user;
                out[2] = z->sys;
                if (!(options & WNOWAIT_)) zombies.erase(z);
                return id;
            }
        }
        if (ending) return 0;
        for (auto &c : procs)
            any |= wanted(c.second->pid, c.second->parent, c.second->group);
        for (auto &c : starting)
            any |= wanted(c.second->pid, c.second->parent, c.second->group);
        return !any ? -E_CHILD : options & WNOHANG_ ? RUNNING : 0;
    };
    for (;; SwitchToThread()) {
        i64 r = io_wait(self(), {&p.children}, -1, look, 0);
        if (r != -E_INTR || !ending) return r == RUNNING ? 0 : r;
    }
}

i64 kill_(Proc &p, i64 pid, int sig) {
    std::vector<ProcP> to;
    static bool show = GetEnvironmentVariableA("CIDER_FAULTS", 0, 0);
    if (show && sig) fprintf(stderr, "ciderserver: process %d sends signal %d to %lld\n", p.pid, sig, pid);
    {
        IoLock g;
        for (auto &x : procs) {
            auto &q = *x.second;
            if (pid > 0     ? q.pid == pid
                : pid == 0  ? q.group == p.group
                : pid == -1 ? q.pid != init_pid && q.pid != p.pid
                            : q.group == -pid)
                to.push_back(x.second);
        }
        if (to.empty()) {
            for (auto &z : zombies)
                if (z.pid == pid) return 0;
            return -E_SRCH;
        }
    }
    for (auto &q : to) {
        if (sig == LX_SIGKILL) {
            int none = -1;
            q->s->exit_status.compare_exchange_strong(none, 9);
            TerminateProcess(q->process, 137);
        } else if (sig) {
            proc_call(*q, Shared::SignalAll, {sig});
        }
    }
    return 0;
}

struct Start {
    ProcP p;
    Slot *s;
};

// Serves one thread of a process
static DWORD WINAPI thread_main(void *arg) {
    ProcP p;
    Slot *s;
    {
        std::unique_ptr<Start> a((Start *)arg);
        p = a->p;
        s = a->s;
    }
    // Linux: the main thread's id is the process id
    {
        IoLock g;
        if (!p->threads_started++)
            s->tid = p->pid;
        else
            s->tid = next_tid++;
    }
    HANDLE ask = mach_thread_new(*p, s), done = take_handle(*p, s->answer);
    u32 n = 0;
    u64 wait = SPIN;
    auto reply = [&] {
        s->answered = ++n;
        if (s->client_sleeps.exchange(0)) SetEvent(done);
    };
    reply(); // the first request was to be served at all
    // Not just "different": the client counts that first request only after it has asked for us
    auto asked = [&] { return (int)(s->asked - n) > 0; };
    for (bool last = false; !last;) {
        if (!spin(asked, wait)) {
            while (!asked() && !p->dead) {
                s->server_sleeps = 1;
                if (!asked() && !p->dead) WaitForSingleObject(ask, INFINITE);
                s->server_sleeps = 0;
            }
        }
        if (p->dead) break;
        s->fd_back = 0;
        u32 number = std::atomic_ref(s->number).load();
        wait = number == H_FILE ? 8 * SPIN : SPIN; // who asks for one file mostly asks for the next at once
        if (number == H_THREAD_EXIT) {
            last = true;
        } else if (number) {
            alignas(16) u64 a[8], out[4] = {};
            memcpy(a, s->in, sizeof a);
            i64 r = host_call(*p, *s, number, a, out);
            if (trace_level)
                trace("%5d host %u(%llx, %llx, %llx, %llx) = %lld\n", s->tid, number, a[0], a[1], a[2], a[3], r);
            memcpy(s->out, &r, 8);
            memcpy(s->out + 8, out, sizeof out);
        } else {
            std::vector<FileP> fds, back;
            if (s->fd_count) fds = files_in(*p, *s);
            mach_serve(*s, fds, back);
            fds.clear();
            if (!back.empty()) files_out(*p, *s, back);
        }
        if (!last) reply();
    }
    mach_thread_end();
    // From now on the slot belongs to another thread
    if (!p->dead) {
        reply();
        s->state = Slot::Free;
    }
    CloseHandle(done);
    return 0;
}

// ---- processes ----
static void proc_end(Proc &p) {
    tell("ended", p.pid, p.path);
    surfaces_forget(p.pid);
    HANDLE none = CreateEventW(0, FALSE, FALSE, 0);
    p.dead = true;
    for (;;) {
        mach_wake_all(p);
        {
            std::lock_guard g(p.lock);
            if (p.threads.empty()) break;
        }
        WaitForSingleObject(none, 1);
    }
    CloseHandle(none);
    std::vector<FileP> table;
    {
        IoLock g;
        table.swap(p.table);
        for (auto &f : table)
            if (f) std::erase_if(f->holders, [&](auto &h) { return h.first == &p; });
    }
    table.clear();
    if (p.replaced) {
        mach_task_end(p);
        SetEvent(p.gone);
        return;
    }
    Zombie z = {p.pid, p.parent, p.group, p.s->exit_status};
    DWORD code = 0;
    FILETIME a, b, k = {}, u = {};
    if (z.status < 0) {
        GetExitCodeProcess(p.process, &code);
        z.status = code ? 9 : 0;
        if (code) fprintf(stderr, "ciderserver: Windows ended process %d, code %08lx\n", p.pid, code);
    }
    GetProcessTimes(p.process, &a, &b, &k, &u);
    z.user = *(u64 *)&u * 100;
    z.sys = *(u64 *)&k * 100;
    ProcP parent;
    {
        IoLock g;
        procs.erase(p.pid);
        parent = p.is_loaded && procs.count(p.parent) ? procs[p.parent] : nullptr;
        if (parent) zombies.push_back(z);
        for (auto &c : procs)
            if (c.second->parent == p.pid) c.second->parent = init_pid;
        zombies.remove_if([&](auto &c) { return c.parent == p.pid; });
    }
    mach_task_end(p);
    SetEvent(p.gone);
    mach_proc_event(p.pid, NOTE_EXIT_, z.status);
    auto mine = [&](auto &c) { return c.pid == p.pid; };
    if (parent) {
        // SIGCHLD is ignored: nobody will ask
        bool ignored = proc_call(*parent, Shared::SignalAll, {17}) == 1;
        IoLock g;
        if (ignored) {
            zombies.remove_if(mine);
        } else {
            for (auto &c : zombies)
                if (mine(c)) c.ready = true;
        }
        io_ready(parent->children);
    }
    // The first process stands for the whole instance, as launchd does.
    if (!keep && p.pid == init_pid) TerminateProcess(GetCurrentProcess(), 0);
}

static DWORD WINAPI proc_main(void *arg) {
    HANDLE pipe = arg;
    Hello h = {};
    DWORD n;
    ULONG win_pid = 0;
    ProcP p;
    Welcome w = {};
    mach_adopt();
    if (!ReadFile(pipe, &h, sizeof h, &n, 0) || n != sizeof h || h.version != PROTOCOL ||
        !GetNamedPipeClientProcessId(pipe, &win_pid)) {
        CloseHandle(pipe);
        mach_thread_end();
        return 0;
    }
    if (h.want_pid == -1) process_exit(0, 0);
    HANDLE process = OpenProcess(PROCESS_ALL_ACCESS, FALSE, win_pid);
    {
        IoLock g;
        auto i = starting.find(win_pid);
        if (i != starting.end()) {
            p = i->second;
            CloseHandle(p->process);
        } else {
            p = std::make_shared<Proc>();
            p->pid = h.want_pid ? h.want_pid : next_pid++;
            p->group = p->session = p->pid;
            p->parent = init_pid;
            p->top = true;
            if (system_root) p->root = system_root;
            if (!init_pid && !keep) init_pid = p->pid;
        }
        p->process = process;
        p->serial = next_serial++;
    }
    // Also what it forks, from the first moment
    if (!p->top || p->pid == init_pid) AssignProcessToJobObject(job, process);
    HANDLE section = take_handle(*p, h.section);
    p->s = (Shared *)MapViewOfFile(section, FILE_MAP_ALL_ACCESS, 0, 0, 0);
    CloseHandle(section);
    p->call_event = take_handle(*p, h.call_event);
    p->done_event = take_handle(*p, h.done_event);
    p->new_event = take_handle(*p, h.new_event);
    if (!process || !p->s) {
        fprintf(stderr, "ciderserver: cannot reach process %lu (error %lu)\n", win_pid, GetLastError());
        CloseHandle(pipe);
        mach_thread_end();
        return 0;
    }
    p->s->ns_per_tick = ns_per_tick;
    p->s->realtime_offset = realtime_offset;
    p->self = p;
    p->children.kind = File::Watch;
    ProcP from = p->replaces ? p->replaces : proc_find(p->parent);
    if (system_root && p->top && p->pid != 1) {
        from = nullptr;
        p->late = true;
    }
    mach_task_new(*p, from.get());
    if (p->late && GetEnvironmentVariableA("CIDER_NOT_AHEAD", 0, 0)) wait_for_system(*p);
    if (p->forked) {
        mach_loaded(*p, p->dyld_info[0], p->dyld_info[1]);
        p->is_loaded = true;
    }
    {
        IoLock g;
        procs[p->pid] = p;
        starting.erase(win_pid);
        for (int i = 0; i < (int)p->table.size(); i++) {
            if (FileP &f = p->table[i]) {
                f->holders.push_back({p.get(), i});
                p->s->ready[i] = ready_now(*f);
            }
        }
    }
    SetEvent(p->arrived);
    if (p->replaces) {
        from->replaced = true;
        SetEvent(from->retire);
        WaitForSingleObject(from->gone, INFINITE);
        mach_proc_event(p->pid, NOTE_EXEC_, 0);
    }
    from = nullptr;
    p->replaces = nullptr;
    w = {0, p->pid, p->parent, (u32)p->blob.size(), (u32)p->files.size(), p->box};
    WriteFile(pipe, &w, sizeof w, &n, 0);
    CloseHandle(pipe);
    HANDLE events[3] = {p->new_event, process, p->retire};
    while (WaitForMultipleObjects(3, events, FALSE, INFINITE) == WAIT_OBJECT_0) {
        for (Slot &s : p->s->slots) {
            if (u32 fresh = Slot::New; s.state.compare_exchange_strong(fresh, Slot::Used)) {
                CloseHandle(
                    CreateThread(0, 1 << 20, thread_main, new Start{p, &s}, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
            }
        }
    }
    proc_end(*p);
    p = nullptr;
    mach_thread_end();
    return 0;
}

int wmain(int argc, wchar_t **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: ciderserver <name> [--keep]: serves the Mac processes whose CIDER_SERVER is <name>\n");
        return 2;
    }
    char v[8];
    if (GetEnvironmentVariableA("CIDER_TRACE", v, sizeof v)) trace_level = atoi(v);
    // Ctrl+C is for the programs
    setvbuf(stderr, 0, _IONBF, 0);
    SetConsoleCtrlHandler([](DWORD) -> BOOL { return TRUE; }, TRUE);
    server_name = argv[1];
    keep = argc > 2 && !wcscmp(argv[2], L"--keep");
    if (argc > 3 && !wcscmp(argv[2], L"--system")) {
        system_root = argv[3];
        init_pid = 1;
    }
    SetEnvironmentVariableW(L"CIDER_SERVER", server_name.c_str());
    io_publish = publish;
    SetUnhandledExceptionFilter([](EXCEPTION_POINTERS *e) -> LONG {
        fprintf(stderr, "ciderserver: crash %08lx at %p, address %llx\n", e->ExceptionRecord->ExceptionCode,
                e->ExceptionRecord->ExceptionAddress,
                e->ExceptionRecord->NumberParameters > 1 ? (u64)e->ExceptionRecord->ExceptionInformation[1] : 0);
        host_backtrace(*e->ContextRecord);
        process_exit(1);
    });
    job = CreateJobObjectW(0, 0);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit = {};
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, sizeof limit);
    base_init();
    vm_init();
    io_init();
    mach_init();
    program_name = "ciderserver";
    profile_init();
    // The threads that wait for an answer are the important ones: follow() in threads.cpp
    if (!GetEnvironmentVariableA("CIDER_NO_CLASSES", 0, 0))
        SetPriorityClass(GetCurrentProcess(), ABOVE_NORMAL_PRIORITY_CLASS);
    for (DWORD first = FILE_FLAG_FIRST_PIPE_INSTANCE;; first = 0) {
        HANDLE pipe = CreateNamedPipeW((L"\\\\.\\pipe\\cider-" + server_name).c_str(), PIPE_ACCESS_DUPLEX | first,
                                       PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_REJECT_REMOTE_CLIENTS,
                                       PIPE_UNLIMITED_INSTANCES, 256, 256, 0, 0);
        if (pipe == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "ciderserver: a server with this name runs already (error %lu)\n", GetLastError());
            return 1;
        }
        if (first && system_root) {
            wchar_t exe[MAX_PATH];
            GetModuleFileNameW(0, exe, MAX_PATH);
            wcscpy(wcsrchr(exe, L'\\') + 1, L"cider.exe");
            std::wstring line = L"cider --root \"" + std::wstring(system_root) + L"\" --pid 1 /sbin/launchd";
            STARTUPINFOW si = {sizeof si};
            PROCESS_INFORMATION pi;
            if (!CreateProcessW(exe, line.data(), 0, 0, FALSE, CREATE_NO_WINDOW, 0, 0, &si, &pi)) {
                fprintf(stderr, "ciderserver: cannot start launchd (error %lu)\n", GetLastError());
                return 1;
            }
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            std::thread([] { close_folders(system_root); }).detach();
        }
        if (ConnectNamedPipe(pipe, 0) || GetLastError() == ERROR_PIPE_CONNECTED)
            CloseHandle(CreateThread(0, 1 << 20, proc_main, pipe, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
        else
            CloseHandle(pipe);
    }
}
