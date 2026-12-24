// This process and the server: the connection, the requests of its threads, and what the server asks of the process.
// Everything shared is in share.h.
#include "client_state.h"
#include "rpc_gen.h"
#include <bcrypt.h>

extern "C" u64 ns_per_tick, realtime_offset;
Shared *shared;
bool relaying;
static HANDLE server_process, call_event, done_event, new_event;

// Shut in: from now on; and what for, or 0 (sandbox.cpp)
bool boxed;
u32 box_kind;

static File *remote_files[MAX_REMOTE]; // guarded by IoLock

// Not exit(): Mac threads may hold any lock, and Windows' clean-up would wait for it.
void process_exit(int code, int sig) {
    if (GetEnvironmentVariableA("CIDER_FAULTS", 0, 0)) {
        fprintf(stderr, "cider: process %d ends, code %d, signal %d\n", my_pid, code, sig);
        if (where_from) where_from();
    }
    fflush(stdout);
    fflush(stderr);
    int none = -1;
    if (shared) shared->exit_status.compare_exchange_strong(none, sig ? sig : (code & 255) << 8);
    TerminateProcess(GetCurrentProcess(), code);
    for (;;)
        Sleep(INFINITE);
}

// ---- requests ----
// Hands over what is in the slot and waits for the answer. A signal that comes meanwhile makes the server stop
// waiting.
void exchange(Thread *t) {
    Slot &s = *t->slot;
    bool told = false;
    s.interrupt = 0;
    u32 n = ++s.asked;
    if (s.server_sleeps.exchange(0)) SetEvent(t->ask);
    // The server opens a file in 40 to 100 microseconds, and to sleep and be woken takes as long again
    if (spin([&] { return s.answered == n; }, s.number == H_FILE ? 20 * SPIN : SPIN)) return;
    if (profile_waits) profile_wait(t, 0x1000 | (s.number ? 0x800 | s.number : *(u32 *)s.in));
    while (s.answered != n) {
        s.client_sleeps = 1;
        if (s.answered == n) break;
        if (!told && interrupted(t)) {
            told = true;
            s.interrupt = 1;
            SetEvent((HANDLE)s.wake);
        }
        HANDLE h[2] = {t->answer, t->wake};
        WaitForMultipleObjects(told ? 1 : 2, h, FALSE, INFINITE);
    }
    s.client_sleeps = 0;
}

void client_thread_start(Thread *t) {
    for (Slot &s : shared->slots) {
        if (u32 free = Slot::Free; s.state.compare_exchange_strong(free, Slot::Used)) {
            t->slot = &s;
            break;
        }
    }
    if (!t->slot) die("too many threads");
    Slot &s = *t->slot;
    t->ask = CreateEventW(0, FALSE, FALSE, 0);
    t->answer = CreateEventW(0, FALSE, FALSE, 0);
    s.asked = 0;
    s.answered = 0;
    s.server_sleeps = s.client_sleeps = 0;
    s.number = 0;
    s.fd_count = s.fd_room = 0;
    s.ask = (u64)t->ask;
    s.answer = (u64)t->answer;
    s.wake = (u64)CreateEventW(0, FALSE, FALSE, 0);
    s.thread = (u64)t->handle;
    s.state = Slot::New;
    SetEvent(new_event);
    exchange(t);
    t->tid = s.tid;
}

void client_thread_exit(Thread *t) {
    // The server frees the slot, when it does not look at it any more
    server(H_THREAD_EXIT, {});
    CloseHandle(t->ask);
    CloseHandle(t->answer);
    CloseHandle((HANDLE)t->slot->wake);
    t->slot = nullptr;
}

Wire to_wire(int fd, FileP f, bool cloexec) {
    Wire w = {fd,
              (u32)f->kind,
              f->flags,
              cloexec,
              (u64)(f->kind == File::Mem ? f->section : f->h),
              f->size,
              f->kind == File::Inet ? f->type : f->id,
              f->count};
    if (f->h == INVALID_HANDLE_VALUE && f->kind != File::Mem) w.handle = 0;
    strncpy_s(w.path, f->path.c_str(), _TRUNCATE);
    return w;
}

bool can_travel(File &f) {
    return f.kind != File::Rpc && f.kind != File::Epoll && f.kind != File::Event && f.kind != File::Timer &&
           f.kind != File::Signal && f.kind != File::Watch;
}

static FileP from_wire(const Wire &w) {
    if (w.kind == File::Socket) return remote_file((int)w.id, w.flags, w.path);
    auto f = std::make_shared<File>();
    f->kind = (File::Kind)w.kind;
    f->flags = w.flags;
    f->path = w.path;
    f->id = w.id;
    f->size = w.size;
    f->count = w.count;
    if (w.handle) (f->kind == File::Mem ? f->section : f->h) = (HANDLE)w.handle;
    if (f->kind == File::Inet) {
        f->type = (int)w.id;
        f->ready = 4;
        inet_attach(*f);
    }
    return f;
}

FileP remote_file(int id, int flags, const char *name) {
    auto f = std::make_shared<File>();
    f->kind = File::Socket;
    f->path = name;
    f->flags = flags;
    f->id = id;
    f->remote = &shared->ready[id];
    f->on_close = [id] {
        {
            IoLock g;
            remote_files[id] = nullptr;
        }
        server(H_CLOSE, {(u64)id});
    };
    IoLock g;
    remote_files[id] = f.get();
    return f;
}

constexpr u32 ROOM = 256; // files in one answer

static void ask(Thread *t, u32 number, const std::vector<FileP> *send, std::vector<FileP> *receive) {
    Slot &s = *t->slot;
    std::vector<Wire> w;
    if (send) {
        for (auto &f : *send)
            if (can_travel(*f)) w.push_back(to_wire(-1, f));
    }
    s.fd_count = (u32)w.size();
    s.fd_room = receive ? ROOM : 0;
    if (receive) w.resize(std::max<size_t>(w.size(), ROOM));
    s.fds = (u64)w.data();
    s.number = number;
    exchange(t);
    if (receive) {
        for (u32 i = 0; i < s.fd_back; i++)
            receive->push_back(from_wire(w[i]));
    }
}

i64 server(u32 what, std::initializer_list<u64> a, u64 *out, const std::vector<FileP> *send,
           std::vector<FileP> *receive) {
    Thread *t = self();
    Slot &s = *t->slot;
    memset(s.in, 0, 64);
    memcpy(s.in, a.begin(), a.size() * 8);
    ask(t, what, send, receive);
    if (out) memcpy(out, s.out + 8, 32);
    return *(i64 *)s.out;
}

i64 broker(u32 what, const std::wstring &w, u64 x, u64 y, u64 z, u64 buffer, u64 *out) {
    if (!self() || !self()->slot) return ERROR_ACCESS_DENIED;
    return server(H_FILE, {what, (u64)w.data(), w.size() * 2, x, y, z, buffer}, out);
}

// Gives up what a process has that is not shut in. Afterwards Windows opens nothing more for us by its name; so what
// Windows' own libraries open once, they open now.
void inet_before_box();
extern Known *known_files;

void box_enter() {
    if (!box_kind) return;
    u8 b[16];
    BCryptGenRandom(0, b, sizeof b, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    files_ready();
    if (box_kind != BOX_PAGE) inet_before_box();
    if (box_kind == BOX_GPU) {
        for (const char *l : {"libvulkan.so.1", "libLLVM-21.so"})
            library_open(l);
    }
    fflush(stderr);
    u64 out[4] = {};
    if (server(H_TOKEN, {T_SEAL}, out) || !RevertToSelf()) die("cannot be shut in (error %lu)", GetLastError());
    boxed = true;
    if (out[0]) {
        known_files = (Known *)MapViewOfFile((HANDLE)out[0], FILE_MAP_READ, 0, 0, 0);
        CloseHandle((HANDLE)out[0]);
    }
    if (HANDLE h = box_kind == BOX_GPU ? INVALID_HANDLE_VALUE
                                       : CreateFileW(L"\\\\?\\C:\\", FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING,
                                                     FILE_FLAG_BACKUP_SEMANTICS, 0);
        h != INVALID_HANDLE_VALUE)
        die("is not shut in");
}

// ---- libsystem_kernel's requests: messages over a "socket to darlingserver" that each thread has ----
int rpc_socket_new() {
    auto f = std::make_shared<File>();
    f->kind = File::Rpc;
    f->path = "socket:[darlingserver]";
    f->flags = 2;
    return fd_put(f, true, 4096); // out of the way of the program's own descriptors
}

static bool rpc_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    FileP f = fd_get((int)a[0]);
    if (!f || f->kind != File::Rpc) return false;
    auto *m = (MsgHdr *)a[1];
    Slot &s = *t->slot;
    if (nr == NR_sendmsg) { // sendmsg
        size_t len = 0;
        std::vector<FileP> fds, back;
        for (u64 i = 0; i < m->iovlen; i++) {
            size_t n = std::min<size_t>(m->iov[i].n, sizeof s.in - len);
            memcpy(s.in + len, m->iov[i].p, n);
            len += n;
        }
        memset(s.in + len, 0, sizeof s.in - len);
        if (m->control && m->controllen >= sizeof(CmsgHdr)) { // descriptors in the message
            auto *c = (CmsgHdr *)m->control;
            if (c->type == 1) {
                for (u64 i = 0; i < (c->len - 16) / 4; i++)
                    if (FileP x = fd_get(((int *)(c + 1))[i])) fds.push_back(x);
            }
        }
        u32 n = *(u32 *)s.in;
        ask(t, 0, &fds,
            n == rpc_fileport_makefd::N || n == rpc_kqchan_mach_port_open::N || n == rpc_kqchan_proc_open::N ||
                    n == rpc_console_open::N
                ? &back
                : nullptr);
        t->rpc_reply.assign(s.out, s.out + s.out_size);
        t->rpc_reply_fds.clear();
        for (auto &x : back)
            t->rpc_reply_fds.push_back(fd_put(x, true));
        ret = len;
        return true;
    }
    // recvmsg(): takes the server's answer
    if (t->rpc_reply.empty()) {
        ret = -E_AGAIN;
        return true;
    }
    size_t n = std::min<size_t>(t->rpc_reply.size(), m->iov[0].n);
    memcpy(m->iov[0].p, t->rpc_reply.data(), n);
    extern u8 socket_address[110]; // the program checks who answers
    if (m->name) {
        m->namelen = std::min(m->namelen, 110u);
        memcpy(m->name, socket_address, m->namelen);
    }
    size_t fds = t->rpc_reply_fds.size();
    if (fds && m->control) {
        auto *c = (CmsgHdr *)m->control;
        c->len = 16 + 4 * fds;
        c->level = 1;
        c->type = 1;
        memcpy(c + 1, t->rpc_reply_fds.data(), 4 * fds);
        m->controllen = c->len;
    } else {
        m->controllen = 0;
    }
    m->flags = 0;
    t->rpc_reply.clear();
    ret = n;
    return true;
}

// The file behind a fileport, for posix_spawn().
i64 fileport_file(u32 port, std::vector<FileP> &out) {
    Thread *t = self();
    auto &c = *(rpc_fileport_makefd::Call *)t->slot->in;
    c = {{rpc_fileport_makefd::N, my_pid, t->tid, 2}};
    c.port_name = port;
    ask(t, 0, nullptr, &out);
    int e = ((RpcReplyHeader *)t->slot->out)->code;
    return e ? e : out.empty() ? -E_BADF : 0;
}

// ---- what the server asks of us; and news about sockets ----
static i64 serve_call(u32 what, const i64 *a, u64 *out, const char *text) {
    RegionInfo r;
    switch (what) {
    case Shared::Touch: // is this the program's memory, and may it be used so?
        for (u64 at = a[0]; at < (u64)(a[0] + a[1]);) {
            if (!vm_query(at, r) || r.start > at || !(r.prot & (a[2] ? P_WRITE : P_READ))) return 0;
            at = r.end;
        }
        vm_touch((void *)a[0], a[1]);
        return 1;
    case Shared::Query:
        if (!vm_query(a[0], r)) return 0;
        out[0] = r.start;
        out[1] = r.end;
        out[2] = r.prot;
        out[3] = r.shared;
        out[4] = r.off;
        out[5] = r.file_id;
        return 1;
    case Shared::Allocate: return vm_mmap(a[0], a[1], (int)a[2], M_PRIVATE | M_ANON | (int)a[3], nullptr, 0);
    case Shared::Release: return vm_munmap(a[0], a[1]);
    case Shared::Map: {
        Wire w = {};
        w.kind = a[7] ? File::Mem : File::Disk;
        w.flags = 2;
        w.handle = a[5];
        w.size = a[6];
        w.id = a[7];
        strncpy_s(w.path, text, _TRUNCATE);
        return vm_mmap(a[0], a[1], (int)a[2], (int)a[3], from_wire(w), a[4]);
    }
    case Shared::Protect: {
        int prot = (int)a[2];
        if (a[3] && vm_query(a[0], r) && r.prot & P_EXEC) prot |= P_EXEC;
        return vm_mprotect(a[0], a[1], prot);
    }
    case Shared::Find: {
        u64 size;
        HANDLE h = vm_find_object(a[0], size);
        if (!h) return 0;
        out[0] = (u64)h;
        out[1] = size;
        return 1;
    }
    case Shared::Signal:
        if (Thread *t = thread_find((int)a[0])) {
            signal_send(t, (int)a[1]);
            return 0;
        }
        return -E_SRCH;
    case Shared::SignalAll: return signal_process((int)a[0]);
    }
    return -E_NOSYS;
}

static DWORD WINAPI helper_main(void *) {
    for (;;) {
        HANDLE h[2] = {call_event, server_process};
        if (WaitForMultipleObjects(2, h, FALSE, INFINITE) != WAIT_OBJECT_0) {
            if (relaying) return 0;
            fprintf(stderr, "cider: the server is gone\n");
            process_exit(1);
        }
        for (int i = 0; i < MAX_REMOTE / 64; i++) {
            if (shared->changed[i]) {
                u64 bits = shared->changed[i].exchange(0);
                IoLock g;
                for (DWORD b; _BitScanForward64(&b, bits); bits &= bits - 1)
                    if (File *f = remote_files[i * 64 + b]) io_ready(*f);
            }
        }
        if (shared->call_state == 1) {
            shared->ret = serve_call(shared->call, shared->a, shared->out, shared->text);
            shared->call_state = 2;
            SetEvent(done_event);
        }
    }
}

// ---- the connection ----
HANDLE open_pipe(const std::wstring &name) {
    return CreateFileW((L"\\\\.\\pipe\\cider-" + name).c_str(), GENERIC_READ | GENERIC_WRITE, 0, 0, OPEN_EXISTING, 0,
                       0);
}

Welcome connect_to(HANDLE pipe, int want_pid) {
    ULONG pid = 0;
    GetNamedPipeServerProcessId(pipe, &pid);
    server_process = OpenProcess(SYNCHRONIZE, FALSE, pid);
    // For a copy: where the parent has its own
    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, sizeof(Shared), 0);
    shared = (Shared *)MapViewOfFileEx(section, FILE_MAP_ALL_ACCESS, 0, 0, 0, shared);
    if (!shared) die("no memory to share with the server");
    shared->exit_status = -1;
    call_event = CreateEventW(0, FALSE, FALSE, 0);
    done_event = CreateEventW(0, FALSE, FALSE, 0);
    new_event = CreateEventW(0, FALSE, FALSE, 0);
    Hello h = {PROTOCOL, want_pid, (u64)section, (u64)call_event, (u64)done_event, (u64)new_event};
    Welcome w;
    DWORD n;
    if (!WriteFile(pipe, &h, sizeof h, &n, 0) || !ReadFile(pipe, &w, sizeof w, &n, 0) || n != sizeof w || w.error)
        die("the server refuses us (error %lu)", GetLastError());
    CloseHandle(pipe);
    CloseHandle(section);
    box_kind = w.box;
    // One clock for all
    my_pid = w.pid;
    ns_per_tick = shared->ns_per_tick;
    realtime_offset = shared->realtime_offset;
    CloseHandle(CreateThread(0, 1 << 18, helper_main, 0, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
    return w;
}

// Starts ciderserver.exe, which gets `err` for its messages and nothing else of ours.
static HANDLE start_server(const wchar_t *name, const std::wstring &options, HANDLE err) {
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(0, exe, MAX_PATH);
    wcscpy(wcsrchr(exe, L'\\') + 1, L"ciderserver.exe");
    std::wstring line = std::wstring(L"ciderserver ") + name + options;
    STARTUPINFOEXW si = {sizeof si};
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(0, 1, 0, &size);
    std::vector<u8> list(size);
    si.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)list.data();
    HANDLE copy = 0;
    if (DuplicateHandle(GetCurrentProcess(), err, GetCurrentProcess(), &copy, 0, TRUE, DUPLICATE_SAME_ACCESS)) {
        InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size);
        UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &copy, sizeof copy, 0, 0);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdError = copy;
    } else {
        si.lpAttributeList = nullptr;
    }
    // An instance goes on when our console closes
    PROCESS_INFORMATION pi;
    bool own_console = instance || !GetConsoleCP();
    if (!CreateProcessW(exe, line.data(), 0, 0, copy != 0,
                        EXTENDED_STARTUPINFO_PRESENT | (own_console ? CREATE_NO_WINDOW : 0), 0, 0, &si.StartupInfo,
                        &pi))
        die("cannot start %s (error %lu)", wide_to_utf8(exe).c_str(), GetLastError());
    if (copy) CloseHandle(copy);
    CloseHandle(pi.hThread);
    HANDLE pipe;
    // Ours ends at once when another program has just started the same instance; that one's pipe can be busy for a
    // moment
    for (int ended = 0; (pipe = open_pipe(name)) == INVALID_HANDLE_VALUE;) {
        if (WaitForSingleObject(pi.hProcess, 1) == WAIT_OBJECT_0) {
            if (++ended > 2000) die("the server did not start");
            Sleep(1);
        }
    }
    CloseHandle(pi.hProcess);
    return pipe;
}

bool instance;

int instance_stop() {
    wchar_t name[64];
    GetEnvironmentVariableW(L"CIDER_SERVER", name, 64);
    HANDLE pipe = open_pipe(name);
    if (pipe == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "cider: the instance is not running\n");
        return 1;
    }
    // The answer is the end of the pipe
    Hello h = {PROTOCOL, -1};
    DWORD n;
    WriteFile(pipe, &h, sizeof h, &n, 0);
    ReadFile(pipe, &h, sizeof h, &n, 0);
    return 0;
}

bool client_connect(StartInfo &start, bool started, int want_pid) {
    wchar_t name[64];
    HANDLE pipe = INVALID_HANDLE_VALUE;
    if (!GetEnvironmentVariableW(L"CIDER_SERVER", name, 64)) { // a server of our own, which ends with us
        u64 r;
        BCryptGenRandom(0, (PUCHAR)&r, 8, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
        swprintf(name, 64, L"%lu-%llx", GetCurrentProcessId(), r);
        pipe = start_server(name, L"", GetStdHandle(STD_ERROR_HANDLE));
    } else if (instance && (pipe = open_pipe(name)) == INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_NOT_FOUND) {
        instance_prepare();
        HANDLE log = CreateFileW(to_windows("/private/var/log/cider.log").c_str(), FILE_APPEND_DATA,
                                 FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0, OPEN_ALWAYS, 0, 0);
        pipe = start_server(name, L" --system \"" + root + L"\"", log);
        CloseHandle(log);
    } else if (pipe == INVALID_HANDLE_VALUE) {
        for (int tries = 0; (pipe = open_pipe(name)) == INVALID_HANDLE_VALUE; tries++) {
            if (GetLastError() != ERROR_PIPE_BUSY && tries > 200)
                die("no server named %s (error %lu)", wide_to_utf8(name).c_str(), GetLastError());
            Sleep(1);
        }
    }
    SetEnvironmentVariableW(L"CIDER_SERVER", name);
    Welcome w = connect_to(pipe, want_pid);
    client_thread_start(thread_new());
    if (!started) return true;
    std::string b(w.blob_size, 0);
    std::vector<Wire> wires(w.blob_fds);
    Slot &s = *self()->slot;
    s.number = H_START;
    s.fd_count = 0;
    s.fd_room = w.blob_fds;
    s.fds = (u64)wires.data();
    memset(s.in, 0, 64);
    ((u64 *)s.in)[0] = (u64)b.data();
    ((u64 *)s.in)[1] = b.size();
    exchange(self());
    Unpacker u{b.data(), b.data() + b.size()};
    root = utf8_to_wide(u.str());
    outside_root = utf8_to_wide(u.str());
    start.program = u.str();
    start.args = u.list();
    start.env = u.list();
    start.cwd = u.str();
    start.sigmask = u.num();
    start.ignored = u.num();
    start.umask = u.num();
    start.flags = u.num();
    std::map<u64, FileP> once; // a file with several descriptors stays one file
    for (auto &x : wires) {
        u64 same = u.num();
        FileP &f = once[same];
        if (!f) f = from_wire(x);
        fd_place(x.fd, f, false);
    }
    return true;
}

void client_loaded(const LoadedProgram &p, const LoadedProgram &dyld, const std::vector<std::string> &args) {
    std::string t = exe_path + '\0';
    for (auto &a : args)
        t += a + '\0';
    server(H_LOADED, {(u64)p.uuid, dyld.dyld_info, dyld.dyld_info_size, (u64)t.data(), t.size()});
}

bool client_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    auto usage = [](u64 at, const u64 *out) {
        if (!at) return;
        i64 *u = (i64 *)at;
        memset(u, 0, 144);
        for (int i = 0; i < 2; i++) {
            u[i * 2] = out[i + 1] / 1000000000;
            u[i * 2 + 1] = out[i + 1] % 1000000000 / 1000;
        }
    };
    switch (nr) {
    case NR_sendmsg:
    case NR_recvmsg: return rpc_syscall(t, nr, a, ret);
    case NR_getpid: ret = my_pid; return true;
    case NR_getppid: ret = server(H_GETPID, {0, 0}); return true;
    case NR_getpgrp: ret = server(H_GETPID, {1, 0}); return true;
    case NR_getpgid: ret = server(H_GETPID, {1, a[0]}); return true;
    case NR_getsid: ret = server(H_GETPID, {2, a[0]}); return true;
    case NR_setpgid: ret = server(H_SETPGID, {a[0], a[1]}); return true;
    case NR_setsid: ret = server(H_SETSID, {}); return true;
    case NR_execve: ret = exec(t, a); return true;
    case NR_wait4: {
        u64 out[4];
        ret = server(H_WAIT, {(u64)(i64)(int)a[0], a[2] & 0xffffffff}, out);
        if (ret > 0) {
            if (a[1]) *(int *)a[1] = (int)out[0];
            usage(a[3], out);
        }
        return true;
    }
    case NR_waitid: { // (which: all, pid, group; number, siginfo, options)
        u64 out[4];
        i64 r = server(H_WAIT, {a[0] == 0 ? (u64)-1 : a[0] == 1 ? a[1] : (u64) - (i64)a[1], a[3] & 0xffffffff}, out);
        ret = r < 0 ? r : 0;
        int *i = (int *)a[2];
        if (r >= 0 && i) {
            memset(i, 0, 128);
            if (r) {
                int s = (int)out[0];
                i[0] = 17;
                i[2] = s & 127 ? 2 : 1;
                i[4] = (int)r;
                i[5] = 501;
                i[6] = s & 127 ? s & 127 : s >> 8;
            }
        }
        return true;
    }
    }
    return false;
}
