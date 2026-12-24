// This process and the server: the connection, the requests of its threads, what the server asks of the process, and
// starting other programs. Everything shared is in share.h.
#include "share.h"
#include "rpc_gen.h"
#include <bcrypt.h>

extern "C" u64 ns_per_tick, realtime_offset;
static Shared *shared; static bool relaying; static HANDLE server_process, call_event, done_event, new_event;
bool boxed; u32 box_kind;                               // shut in: from now on; and what for, or 0 (sandbox.cpp)
static File *remote_files[MAX_REMOTE];                  // IoLock

// Not exit(): Mac threads may hold any lock, and Windows' clean-up would wait for it.
void process_exit(int code, int sig) {
    if (GetEnvironmentVariableA("CIDER_FAULTS", 0, 0)) { fprintf(stderr, "cider: process %d ends, code %d, signal %d\n", my_pid, code, sig); if (where_from) where_from(); }
    fflush(stdout); fflush(stderr); int none = -1; if (shared) shared->exit_status.compare_exchange_strong(none, sig ? sig : (code & 255) << 8);
    TerminateProcess(GetCurrentProcess(), code); for (;;) Sleep(INFINITE);
}

template <class F> static bool spin(F done, u64 ticks = 15000) { for (u64 end = __rdtsc() + ticks; __rdtsc() < end; _mm_pause()) if (done()) return true; return done(); }     // about 5 microseconds

// ---- requests ----
// Hands over what is in the slot and waits for the answer. A signal that comes meanwhile makes the server stop waiting.
static void exchange(Thread *t) {
    Slot &s = *t->slot; bool told = false; s.interrupt = 0; u32 n = ++s.asked;
    if (s.server_sleeps.exchange(0)) SetEvent(t->ask);
    if (spin([&] { return s.answered == n; }, s.number == H_FILE ? 300000 : 15000)) return;      // the server opens a file in 40 to 100 microseconds, and to sleep and be woken takes as long again
    if (profile_waits) profile_wait(t, 0x1000 | (s.number ? 0x800 | s.number : *(u32 *)s.in));
    while (s.answered != n) {
        s.client_sleeps = 1; if (s.answered == n) break;
        if (!told && interrupted(t)) { told = true; s.interrupt = 1; SetEvent((HANDLE)s.wake); }
        HANDLE h[2] = {t->answer, t->wake}; WaitForMultipleObjects(told ? 1 : 2, h, FALSE, INFINITE);
    }
    s.client_sleeps = 0;
}
void client_thread_start(Thread *t) {
    for (Slot &s : shared->slots) if (u32 free = Slot::Free; s.state.compare_exchange_strong(free, Slot::Used)) { t->slot = &s; break; }
    if (!t->slot) die("too many threads");
    Slot &s = *t->slot; t->ask = CreateEventW(0, FALSE, FALSE, 0); t->answer = CreateEventW(0, FALSE, FALSE, 0);
    s.asked = 0; s.answered = 0; s.server_sleeps = s.client_sleeps = 0; s.number = 0; s.fd_count = s.fd_room = 0;
    s.ask = (u64)t->ask; s.answer = (u64)t->answer; s.wake = (u64)CreateEventW(0, FALSE, FALSE, 0); s.thread = (u64)t->handle;
    s.state = Slot::New; SetEvent(new_event); exchange(t); t->tid = s.tid;
}
void client_thread_exit(Thread *t) {
    server(H_THREAD_EXIT, {}); CloseHandle(t->ask); CloseHandle(t->answer); CloseHandle((HANDLE)t->slot->wake); t->slot = nullptr;      // the server frees the slot, when it does not look at it any more
}

static Wire to_wire(int fd, FileP f, bool cloexec = false) {
    Wire w = {fd, (u32)f->kind, f->flags, cloexec, (u64)(f->kind == File::Mem ? f->section : f->h), f->size, f->kind == File::Inet ? f->type : f->id, f->count}; if (f->h == INVALID_HANDLE_VALUE && f->kind != File::Mem) w.handle = 0;
    strncpy_s(w.path, f->path.c_str(), _TRUNCATE); return w;
}
static bool can_travel(File &f) { return f.kind != File::Rpc && f.kind != File::Epoll && f.kind != File::Event && f.kind != File::Timer && f.kind != File::Signal && f.kind != File::Watch; }
static FileP from_wire(const Wire &w) {
    if (w.kind == File::Socket) return remote_file((int)w.id, w.flags, w.path);
    auto f = std::make_shared<File>(); f->kind = (File::Kind)w.kind; f->flags = w.flags; f->path = w.path; f->id = w.id; f->size = w.size; f->count = w.count;
    if (w.handle) (f->kind == File::Mem ? f->section : f->h) = (HANDLE)w.handle;
    if (f->kind == File::Inet) { f->type = (int)w.id; f->ready = 4; inet_attach(*f); }
    return f;
}
FileP remote_file(int id, int flags, const char *name) {
    auto f = std::make_shared<File>(); f->kind = File::Socket; f->path = name; f->flags = flags; f->id = id; f->remote = &shared->ready[id];
    f->on_close = [id] { { IoLock g; remote_files[id] = nullptr; } server(H_CLOSE, {(u64)id}); };
    IoLock g; remote_files[id] = f.get(); return f;
}

constexpr u32 ROOM = 256;                               // files in one answer
static void ask(Thread *t, u32 number, const std::vector<FileP> *send, std::vector<FileP> *receive) {
    Slot &s = *t->slot; std::vector<Wire> w; if (send) for (auto &f : *send) if (can_travel(*f)) w.push_back(to_wire(-1, f));
    s.fd_count = (u32)w.size(); s.fd_room = receive ? ROOM : 0; if (receive) w.resize(std::max<size_t>(w.size(), ROOM)); s.fds = (u64)w.data(); s.number = number;
    exchange(t);
    if (receive) for (u32 i = 0; i < s.fd_back; i++) receive->push_back(from_wire(w[i]));
}
i64 server(u32 what, std::initializer_list<u64> a, u64 *out, const std::vector<FileP> *send, std::vector<FileP> *receive) {
    Thread *t = self(); Slot &s = *t->slot; memset(s.in, 0, 64); memcpy(s.in, a.begin(), a.size() * 8);
    ask(t, what, send, receive);
    if (out) memcpy(out, s.out + 8, 32);
    return *(i64 *)s.out;
}

i64 broker(u32 what, const std::wstring &w, u64 x, u64 y, u64 z, u64 buffer, u64 *out) {
    if (!self() || !self()->slot) return ERROR_ACCESS_DENIED; return server(H_FILE, {what, (u64)w.data(), w.size() * 2, x, y, z, buffer}, out);
}
// Gives up what a process has that is not shut in. Afterwards Windows opens nothing more for us by its name; so what Windows' own libraries open once, they open now.
void files_ready(); void inet_before_box(); extern Known *known_files;
void box_enter() {
    if (!box_kind) return; u8 b[16]; BCryptGenRandom(0, b, sizeof b, BCRYPT_USE_SYSTEM_PREFERRED_RNG); files_ready(); if (box_kind != BOX_PAGE) inet_before_box(); if (box_kind == BOX_GPU) for (const char *l : {"libvulkan.so.1", "libLLVM-21.so"}) library_open(l); fflush(stderr);
    u64 out[4] = {}; if (server(H_TOKEN, {T_SEAL}, out) || !RevertToSelf()) die("cannot be shut in (error %lu)", GetLastError()); boxed = true;
    if (out[0]) known_files = (Known *)MapViewOfFile((HANDLE)out[0], FILE_MAP_READ, 0, 0, 0), CloseHandle((HANDLE)out[0]);
    if (HANDLE h = box_kind == BOX_GPU ? INVALID_HANDLE_VALUE : CreateFileW(L"\\\\?\\C:\\", FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0); h != INVALID_HANDLE_VALUE) die("is not shut in");
}

// ---- libsystem_kernel's requests: messages over a "socket to darlingserver" that each thread has ----
struct MsgHdr { void *name; u32 namelen, pad; struct { u8 *p; u64 n; } *iov; u64 iovlen; u8 *control; u64 controllen; int flags; };
struct CmsgHdr { u64 len; int level, type; };
int rpc_socket_new() {
    auto f = std::make_shared<File>(); f->kind = File::Rpc; f->path = "socket:[darlingserver]"; f->flags = 2;
    return fd_put(f, true, 4096);                       // out of the way of the program's own descriptors
}
static bool rpc_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    FileP f = fd_get((int)a[0]); if (!f || f->kind != File::Rpc) return false;
    auto *m = (MsgHdr *)a[1]; Slot &s = *t->slot;
    if (nr == 46) {                                     // sendmsg
        size_t len = 0; std::vector<FileP> fds, back;
        for (u64 i = 0; i < m->iovlen; i++) { size_t n = std::min<size_t>(m->iov[i].n, sizeof s.in - len); memcpy(s.in + len, m->iov[i].p, n); len += n; }
        memset(s.in + len, 0, sizeof s.in - len);
        if (m->control && m->controllen >= sizeof(CmsgHdr)) {   // descriptors in the message
            auto *c = (CmsgHdr *)m->control;
            if (c->type == 1) for (u64 i = 0; i < (c->len - 16) / 4; i++) if (FileP x = fd_get(((int *)(c + 1))[i])) fds.push_back(x);
        }
        u32 n = *(u32 *)s.in;
        ask(t, 0, &fds, n == rpc_fileport_makefd::N || n == rpc_kqchan_mach_port_open::N || n == rpc_kqchan_proc_open::N || n == rpc_console_open::N ? &back : nullptr);
        t->rpc_reply.assign(s.out, s.out + s.out_size); t->rpc_reply_fds.clear(); for (auto &x : back) t->rpc_reply_fds.push_back(fd_put(x, true));
        ret = len; return true;
    }
    if (t->rpc_reply.empty()) { ret = -E_AGAIN; return true; }       // recvmsg
    size_t n = std::min<size_t>(t->rpc_reply.size(), m->iov[0].n); memcpy(m->iov[0].p, t->rpc_reply.data(), n);
    extern u8 socket_address[110];                      // the program checks who answers
    if (m->name) { m->namelen = std::min(m->namelen, 110u); memcpy(m->name, socket_address, m->namelen); }
    size_t fds = t->rpc_reply_fds.size();
    if (fds && m->control) { auto *c = (CmsgHdr *)m->control; c->len = 16 + 4 * fds; c->level = 1; c->type = 1; memcpy(c + 1, t->rpc_reply_fds.data(), 4 * fds); m->controllen = c->len; }
    else m->controllen = 0;
    m->flags = 0; t->rpc_reply.clear(); ret = n; return true;
}

// The file behind a fileport, for posix_spawn().
static i64 fileport_file(u32 port, std::vector<FileP> &out) {
    Thread *t = self(); auto &c = *(rpc_fileport_makefd::Call *)t->slot->in; c = {{rpc_fileport_makefd::N, my_pid, t->tid, 2}}; c.port_name = port;
    ask(t, 0, nullptr, &out); int e = ((RpcReplyHeader *)t->slot->out)->code; return e ? e : out.empty() ? -E_BADF : 0;
}

// ---- what the server asks of us; and news about sockets ----
static i64 serve_call(u32 what, const i64 *a, u64 *out, const char *text) {
    RegionInfo r;
    switch (what) {
    case Shared::Touch:                                 // is this the program's memory, and may it be used so?
        for (u64 at = a[0]; at < (u64)(a[0] + a[1]);) { if (!vm_query(at, r) || r.start > at || !(r.prot & (a[2] ? P_WRITE : P_READ))) return 0; at = r.end; }
        vm_touch((void *)a[0], a[1]); return 1;
    case Shared::Query: if (!vm_query(a[0], r)) return 0; out[0] = r.start; out[1] = r.end; out[2] = r.prot; out[3] = r.shared; out[4] = r.off; out[5] = r.file_id; return 1;
    case Shared::Allocate: return vm_mmap(a[0], a[1], (int)a[2], M_PRIVATE | M_ANON | (int)a[3], nullptr, 0);
    case Shared::Release: return vm_munmap(a[0], a[1]);
    case Shared::Map: { Wire w = {}; w.kind = a[7] ? File::Mem : File::Disk; w.flags = 2; w.handle = a[5]; w.size = a[6]; w.id = a[7]; strncpy_s(w.path, text, _TRUNCATE); return vm_mmap(a[0], a[1], (int)a[2], (int)a[3], from_wire(w), a[4]); }
    case Shared::Protect: { int prot = (int)a[2]; if (a[3] && vm_query(a[0], r) && r.prot & P_EXEC) prot |= P_EXEC; return vm_mprotect(a[0], a[1], prot); }
    case Shared::Find: { u64 size; HANDLE h = vm_find_object(a[0], size); if (!h) return 0; out[0] = (u64)h; out[1] = size; return 1; }
    case Shared::Signal: if (Thread *t = thread_find((int)a[0])) { signal_send(t, (int)a[1]); return 0; } return -3;
    case Shared::SignalAll: return signal_process((int)a[0]);
    }
    return -E_NOSYS;
}
static DWORD WINAPI helper_main(void *) {
    for (;;) {
        HANDLE h[2] = {call_event, server_process};
        if (WaitForMultipleObjects(2, h, FALSE, INFINITE) != WAIT_OBJECT_0) { if (relaying) return 0; fprintf(stderr, "cider: the server is gone\n"); process_exit(1); }
        for (int i = 0; i < MAX_REMOTE / 64; i++) if (shared->changed[i]) {
            u64 bits = shared->changed[i].exchange(0); IoLock g;
            for (DWORD b; _BitScanForward64(&b, bits); bits &= bits - 1) if (File *f = remote_files[i * 64 + b]) io_ready(*f);
        }
        if (shared->call_state == 1) { shared->ret = serve_call(shared->call, shared->a, shared->out, shared->text); shared->call_state = 2; SetEvent(done_event); }
    }
}

// ---- the connection ----
static HANDLE open_pipe(const std::wstring &name) { return CreateFileW((L"\\\\.\\pipe\\cider-" + name).c_str(), GENERIC_READ | GENERIC_WRITE, 0, 0, OPEN_EXISTING, 0, 0); }
static Welcome connect_to(HANDLE pipe, int want_pid) {
    ULONG pid = 0; GetNamedPipeServerProcessId(pipe, &pid); server_process = OpenProcess(SYNCHRONIZE, FALSE, pid);
    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, sizeof(Shared), 0); shared = (Shared *)MapViewOfFileEx(section, FILE_MAP_ALL_ACCESS, 0, 0, 0, shared);       // for a copy: where the parent has its own
    if (!shared) die("no memory to share with the server"); shared->exit_status = -1;
    call_event = CreateEventW(0, FALSE, FALSE, 0); done_event = CreateEventW(0, FALSE, FALSE, 0); new_event = CreateEventW(0, FALSE, FALSE, 0);
    Hello h = {PROTOCOL, want_pid, (u64)section, (u64)call_event, (u64)done_event, (u64)new_event}; Welcome w; DWORD n;
    if (!WriteFile(pipe, &h, sizeof h, &n, 0) || !ReadFile(pipe, &w, sizeof w, &n, 0) || n != sizeof w || w.error) die("the server refuses us (error %lu)", GetLastError());
    CloseHandle(pipe); CloseHandle(section); box_kind = w.box;
    my_pid = w.pid; ns_per_tick = shared->ns_per_tick; realtime_offset = shared->realtime_offset;       // one clock for all
    CloseHandle(CreateThread(0, 1 << 18, helper_main, 0, STACK_SIZE_PARAM_IS_A_RESERVATION, 0)); return w;
}
// Starts ciderserver.exe, which gets `err` for its messages and nothing else of ours.
static HANDLE start_server(const wchar_t *name, const std::wstring &options, HANDLE err) {
    wchar_t exe[MAX_PATH]; GetModuleFileNameW(0, exe, MAX_PATH); wcscpy(wcsrchr(exe, L'\\') + 1, L"ciderserver.exe"); std::wstring line = std::wstring(L"ciderserver ") + name + options;
    STARTUPINFOEXW si = {sizeof si}; SIZE_T size = 0; InitializeProcThreadAttributeList(0, 1, 0, &size); std::vector<u8> list(size); si.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)list.data();
    HANDLE copy = 0; if (DuplicateHandle(GetCurrentProcess(), err, GetCurrentProcess(), &copy, 0, TRUE, DUPLICATE_SAME_ACCESS)) {
        InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size); UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &copy, sizeof copy, 0, 0);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES; si.StartupInfo.hStdError = copy;
    } else si.lpAttributeList = nullptr;
    PROCESS_INFORMATION pi; bool own_console = instance || !GetConsoleCP();       // an instance goes on when our console closes
    if (!CreateProcessW(exe, line.data(), 0, 0, copy != 0, EXTENDED_STARTUPINFO_PRESENT | (own_console ? CREATE_NO_WINDOW : 0), 0, 0, &si.StartupInfo, &pi)) die("cannot start %s (error %lu)", wide_to_utf8(exe).c_str(), GetLastError());
    if (copy) CloseHandle(copy); CloseHandle(pi.hThread); HANDLE pipe;
    // Ours ends at once when another program has just started the same instance; that one's pipe can be busy for a moment
    for (int ended = 0; (pipe = open_pipe(name)) == INVALID_HANDLE_VALUE;) if (WaitForSingleObject(pi.hProcess, 1) == WAIT_OBJECT_0) { if (++ended > 2000) die("the server did not start"); Sleep(1); }
    CloseHandle(pi.hProcess); return pipe;
}
bool instance;
int instance_stop() {
    wchar_t name[64]; GetEnvironmentVariableW(L"CIDER_SERVER", name, 64); HANDLE pipe = open_pipe(name); if (pipe == INVALID_HANDLE_VALUE) { fprintf(stderr, "cider: the instance is not running\n"); return 1; }
    Hello h = {PROTOCOL, -1}; DWORD n; WriteFile(pipe, &h, sizeof h, &n, 0); ReadFile(pipe, &h, sizeof h, &n, 0); return 0;      // the answer is the end of the pipe
}
bool client_connect(StartInfo &start, bool started, int want_pid) {
    wchar_t name[64]; HANDLE pipe = INVALID_HANDLE_VALUE;
    if (!GetEnvironmentVariableW(L"CIDER_SERVER", name, 64)) {        // a server of our own, which ends with us
        u64 r; BCryptGenRandom(0, (PUCHAR)&r, 8, BCRYPT_USE_SYSTEM_PREFERRED_RNG); swprintf(name, 64, L"%lu-%llx", GetCurrentProcessId(), r);
        pipe = start_server(name, L"", GetStdHandle(STD_ERROR_HANDLE));
    } else if (instance && (pipe = open_pipe(name)) == INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_NOT_FOUND) {
        instance_prepare(); HANDLE log = CreateFileW(to_windows("/private/var/log/cider.log").c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0, OPEN_ALWAYS, 0, 0);
        pipe = start_server(name, L" --system \"" + root + L"\"", log); CloseHandle(log);
    } else if (pipe == INVALID_HANDLE_VALUE) for (int tries = 0; (pipe = open_pipe(name)) == INVALID_HANDLE_VALUE; tries++) {
        if (GetLastError() != ERROR_PIPE_BUSY && tries > 200) die("no server named %s (error %lu)", wide_to_utf8(name).c_str(), GetLastError());
        Sleep(1);
    }
    SetEnvironmentVariableW(L"CIDER_SERVER", name); Welcome w = connect_to(pipe, want_pid);
    client_thread_start(thread_new());
    if (!started) return true;
    std::string b(w.blob_size, 0); std::vector<Wire> wires(w.blob_fds); Slot &s = *self()->slot;
    s.number = H_START; s.fd_count = 0; s.fd_room = w.blob_fds; s.fds = (u64)wires.data(); memset(s.in, 0, 64); ((u64 *)s.in)[0] = (u64)b.data(); ((u64 *)s.in)[1] = b.size(); exchange(self());
    Unpacker u{b.data(), b.data() + b.size()};
    root = utf8_to_wide(u.str()); outside_root = utf8_to_wide(u.str()); start.program = u.str(); start.args = u.list(); start.env = u.list(); start.cwd = u.str();
    start.sigmask = u.num(); start.ignored = u.num(); start.umask = u.num(); start.flags = u.num();
    std::map<u64, FileP> once;                          // a file with several descriptors stays one file
    for (auto &x : wires) { u64 same = u.num(); FileP &f = once[same]; if (!f) f = from_wire(x); fd_place(x.fd, f, false); }
    return true;
}
void client_loaded(const LoadedProgram &p, const LoadedProgram &dyld, const std::vector<std::string> &args) {
    std::string t = exe_path + '\0'; for (auto &a : args) t += a + '\0';
    server(H_LOADED, {(u64)p.uuid, dyld.dyld_info, dyld.dyld_info_size, (u64)t.data(), t.size()});
}

// ---- starting programs ----
struct Fd { FileP f; bool cloexec; };
struct Launch { StartInfo s; std::map<int, Fd> fds; u64 flags = 0, group = 0; std::vector<u32> names; u32 bootstrap = 0; };      // flags: 1 group, 2 new session

// What a "#!" line or a Mach-O header says about how to run the program; an errno if it cannot be.
static int find_interpreter(StartInfo &s) {
    for (int depth = 0; depth < 4; depth++) {
        int err; FileP f = open_mac(s.program, 0, 0, err); if (!f) return err; if (f->kind != File::Disk) return E_ACCES;
        char b[513] = {}; i64 n = file_read(*f, b, 512, 0); if (n < 4) return 8; u32 magic = *(u32 *)b;     // ENOEXEC
        if (magic == 0xfeedfacf || magic == 0xbebafeca) return 0;
        if (b[0] != '#' || b[1] != '!') { for (int i = 0; i < 4; i++) if (b[i] < 32 && b[i] != '\n' && b[i] != '\t' || b[i] == 127) return 8; strcpy(b, "#!/bin/sh\n"); }
        std::string line(b + 2, strcspn(b + 2, "\n")); size_t i = line.find_first_not_of(" \t"); if (i == line.npos) return 8;
        size_t j = line.find_first_of(" \t", i), k = j == line.npos ? j : line.find_first_not_of(" \t", j); std::vector<std::string> args = {line.substr(i, j - i)};
        if (k != line.npos) args.push_back(line.substr(k, line.find_last_not_of(" \t\r") + 1 - k));
        args.push_back(s.program); if (s.args.size() > 1) args.insert(args.end(), s.args.begin() + 1, s.args.end());
        s.program = args[0]; s.args = args;
    }
    return E_LOOP;
}
static i64 launch(Launch &l, bool exec) {
    if (int e = find_interpreter(l.s)) return -e;
    Packer p; p.str(wide_to_utf8(root)); p.str(wide_to_utf8(outside_root)); p.str(l.s.program); p.list(l.s.args); p.list(l.s.env); p.str(l.s.cwd); p.num(l.s.sigmask); p.num(l.s.ignored); p.num(l.s.umask); p.num(l.s.flags);
    std::vector<Wire> w; std::vector<FileP> keep;
    for (auto &x : l.fds) if (!x.second.cloexec && can_travel(*x.second.f)) { w.push_back(to_wire(x.first, x.second.f)); keep.push_back(x.second.f); p.num((u64)x.second.f.get()); }
    Thread *t = self(); Slot &s = *t->slot; u64 a[8] = {(u64)p.b.data(), p.b.size(), l.flags, l.group, (u64)l.names.data(), l.bootstrap, l.names.size() - l.bootstrap}; memcpy(s.in, a, sizeof a);
    s.number = exec ? H_EXEC : H_SPAWN; s.fds = (u64)w.data(); s.fd_count = (u32)w.size(); s.fd_room = 0; exchange(t); return *(i64 *)s.out;
}
static Launch as_we_are(Thread *t) {
    Launch l; l.s.cwd = cwd_get(); l.s.sigmask = t->sigmask; l.s.ignored = signals_ignored(); l.s.umask = umask_set(-1);
    fd_each([&](int fd, FileP f, bool cloexec) { l.fds[fd] = {f, cloexec}; }); return l;
}
static std::vector<std::string> strings(const char **p) { std::vector<std::string> v; if (p) while (*p) v.push_back(*p++); return v; }

// Darling's sys_execve() starts its loader: "/mldr", with argv[0] = "/mldr!<program>" and the program's own arguments,
// or for a script its interpreter and arguments. Settings for that loader come first in the environment.
static i64 exec(Thread *t, const u64 *a) {
    Launch l = as_we_are(t); l.s.args = strings((const char **)a[1]); l.s.program = (const char *)a[0]; auto &v = l.s.args;
    if (l.s.program == "/mldr" && !v.empty()) {
        size_t bang = v[0].find('!'); l.s.program = bang == std::string::npos ? v.size() > 1 ? v[1] : "" : v[0].substr(bang + 1); v.erase(v.begin());
        if (bang == std::string::npos && !v.empty()) v[0] = l.s.program;
    }
    for (auto &e : strings((const char **)a[2])) if (e.compare(0, 7, "__mldr_")) l.s.env.push_back(e);
    i64 r = launch(l, true); if (r < 0) return r;
    // The new program has our number now. If a Windows program waits for us, it wants to know how that one ends.
    if (HANDLE next = (HANDLE)r) {
        relaying = true;
        thread_each([&](Thread *o) { if (o != t) SuspendThread(o->handle); });
        WaitForSingleObject(next, INFINITE); DWORD code = 0; GetExitCodeProcess(next, &code); TerminateProcess(GetCurrentProcess(), code);
    }
    TerminateProcess(GetCurrentProcess(), 0); return 0;
}

// fork(): Windows can copy a process, with this one thread in it, but the copy is a stranger to the server. It gets
// copies of the inheritable handles under the same numbers, so all are made so first.
struct CloneInfo { ULONG length; HANDLE process, thread, pid, tid; char image[64]; };
extern "C" LONG __stdcall RtlCloneUserProcess(ULONG flags, void *, void *, HANDLE debug, CloneInfo *);
#pragma comment(lib, "ntdll.lib")
int fork_process(Thread *t) {
    fflush(stdout); fflush(stderr); locks_take();
    DWORD left = 0; GetProcessHandleCount(GetCurrentProcess(), &left); DWORD flags;
    for (u64 h = 4; left && h < 1 << 24; h += 4) if (GetHandleInformation((HANDLE)h, &flags)) { SetHandleInformation((HANDLE)h, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT); left--; }
    CloneInfo c = {sizeof c}; LONG r = RtlCloneUserProcess(3, 0, 0, 0, &c); locks_release();       // 3: suspended, with handles
    if (r != 0x129) {                                   // the parent
        if (r) { fprintf(stderr, "cider: fork: Windows error %lx\n", r); return -E_AGAIN; }
        int pid = (int)server(H_FORK, {(u64)c.pid}); if (pid < 0) TerminateProcess(c.process, 1);
        CloseHandle(c.thread); CloseHandle(c.process); return pid;
    }
    top_level = false; threads_fork(); io_fork(); fd_each([](int, FileP f, bool) { if (f->kind == File::Inet) inet_attach(*f); }); UnmapViewOfFile(shared); t->slot = nullptr;
    wchar_t name[64]; GetEnvironmentVariableW(L"CIDER_SERVER", name, 64); HANDLE pipe;
    while ((pipe = open_pipe(name)) == INVALID_HANDLE_VALUE) if (GetLastError() == ERROR_PIPE_BUSY) Sleep(1); else die("fork: no server (error %lu)", GetLastError());
    connect_to(pipe, 0); client_thread_start(t); return 0;
}

// Darling's sys_posix_spawn(pid *, path, description, argv, envp), which would fork, prepare the copy and exec. Here
// the preparation is done on a list of what the new process shall have. The numbers are those of xnu's sys/spawn_internal.h.
static int signal_to_linux(int s) { static const u8 map[32] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 7, 11, 31, 13, 14, 15, 23, 16, 20, 18, 17, 21, 22, 29, 24, 25, 26, 27, 28, 30, 10, 12}; return map[s]; }
struct SpawnAttr { short flags, pad; u32 sigdefault, sigmask; int group; int prefs[4]; };
struct FileAction { int type, fd; union { struct { int oflag; u16 mode; char path[1024]; } open; struct { int fd; } dup2; char dir[1024]; }; };
struct FileActions { int room, count; FileAction list[1]; };
struct PortAction { int type; u32 mask, port; int behavior, flavor, which; };
struct PortActions { int room, count; PortAction list[1]; };
struct SpawnDesc { u64 attr_size; SpawnAttr *attr; u64 files_size; FileActions *files; u64 ports_size; PortActions *ports; };
static int open_flags(int bsd) {                        // macOS' O_ numbers as Linux'
    static const int map[][2] = {{4, 04000}, {8, 02000}, {0x200, 0100}, {0x400, 01000}, {0x800, 0200}, {0x100, 0400000}, {0x100000, 0200000}, {0x1000000, 02000000}};
    int r = bsd & 3; for (auto &m : map) if (bsd & m[0]) r |= m[1]; return r;
}
i64 spawn(Thread *t, const u64 *a, bool &replace) {
    auto *d = (SpawnDesc *)a[2]; auto *attr = d ? d->attr : nullptr; auto *files = d ? d->files : nullptr; int flags = attr ? attr->flags & 0xffff : 0;
    if ((replace = flags & 0x40)) return 0;             // SETEXEC: Darling's own code does it in this process, and then execs
    Launch l = as_we_are(t); int err = 0;
    auto at = [&](const std::string &p) { return p[0] == '/' ? p : l.s.cwd + "/" + p; };
    if (flags & 2) { l.flags |= 1; l.group = attr->group; }
    if (flags & 4) for (int s = 1; s < 32; s++) if (attr->sigdefault >> (s - 1) & 1) l.s.ignored &= ~(1ull << (signal_to_linux(s) - 1));
    if (flags & 8) { l.s.sigmask = 0; for (int s = 1; s < 32; s++) if (attr->sigmask >> (s - 1) & 1) l.s.sigmask |= 1ull << (signal_to_linux(s) - 1); }
    if (flags & 0x400) l.flags |= 2;                    // SETSID
    if (flags & 0x80) l.s.flags |= 1;                   // START_SUSPENDED
    if (flags & 0x4000) for (auto &f : l.fds) f.second.cloexec = true;       // CLOEXEC_DEFAULT
    for (int i = 0; files && i < files->count; i++) {
        FileAction &f = files->list[i];
        switch (f.type) {
        case 0: { FileP n = open_mac(at(f.open.path), open_flags(f.open.oflag), f.open.mode, err); if (!n) return -err; l.fds[f.fd] = {n, (f.open.oflag & 0x1000000) != 0}; break; }
        case 1: if (!l.fds.erase(f.fd)) return -E_BADF; break;
        case 2: if (!l.fds.count(f.fd)) return -E_BADF; { Fd x = l.fds[f.fd]; x.cloexec = false; l.fds[f.dup2.fd] = x; } break;
        case 3: if (!l.fds.count(f.fd)) return -E_BADF; l.fds[f.fd].cloexec = false; break;
        case 4: { std::vector<FileP> got; if (i64 e = fileport_file((u32)f.fd, got)) return e; l.fds[f.dup2.fd] = {got[0], false}; break; }
        case 5: { FileP n = open_mac(at(f.dir), 0200000, 0, err); if (!n) return -err; l.s.cwd = n->path; break; }
        case 6: if (!l.fds.count(f.fd)) return -E_BADF; l.s.cwd = l.fds[f.fd].f->path; break;
        default: return -E_INVAL;
        }
    }
    std::vector<u32> registered;
    for (int i = 0; d && d->ports_size && i < d->ports->count; i++) { PortAction &p = d->ports->list[i]; if (p.type == 0 && p.which == 4) l.names.push_back(p.port); else if (p.type == 4) registered.push_back(p.port); }
    l.bootstrap = (u32)l.names.size(); l.names.insert(l.names.end(), registered.begin(), registered.end());
    l.s.program = at((char *)a[1]); l.s.args = strings((const char **)a[3]); if (l.s.args.empty()) l.s.args.push_back(l.s.program); l.s.env = strings((const char **)a[4]);
    i64 r = launch(l, false); if (r < 0) return r;
    if (a[0]) *(int *)a[0] = (int)r; return 0;
}

// Makes sys_posix_spawn() in Darling's libsystem_kernel, just mapped at `at`, come to spawn() above. With SETEXEC spawn()
// sends it back: `original_spawn` holds the first instructions that the jump to us replaces.
static u64 original_spawn;
u64 spawn_original() { return original_spawn; }
static const u8 start[6] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57};    // push rbp; mov rbp, rsp; push r15
static u64 symbol_in(File &f, u64 at, u64 slice, const char *name) {
    struct Symbol { u32 name; u8 type, sect; u16 desc; u64 value; }; u32 *h = (u32 *)at, *c = (u32 *)(at + 32); if (h[0] != 0xfeedfacf) return 0;
    for (u32 i = 0; i < h[4]; i++, c = (u32 *)((u8 *)c + c[1])) if (c[0] == 2) {          // LC_SYMTAB
        std::vector<Symbol> syms(c[3]); std::string names(c[5], 0); file_read(f, syms.data(), syms.size() * 16, slice + c[2]); file_read(f, names.data(), names.size(), slice + c[4]);
        for (auto &s : syms) if (s.name < names.size() && !strcmp(&names[s.name], name)) return at + s.value;
    }
    return 0;
}
// vchroot_expand() in libsystem_kernel or dyld asks path_expand() first, and goes on by itself if that says so.
void hook_paths(File &f, u64 at, u64 slice) {
    u64 found = symbol_in(f, at, slice, "_vchroot_expand"); if (!found || memcmp((void *)found, start, 6)) { fprintf(stderr, "cider: vchroot_expand() was not found in %s: files are found slowly\n", f.path.c_str()); return; }
    std::vector<u8> s = {0x57, 0x49, 0xbb}; auto add = [&](u64 v, int n) { for (int i = 0; i < n; i++) s.push_back((u8)(v >> i * 8)); };       // push rdi; mov r11, path_expand
    add(((u64 *)elf_calls_table())[39], 8); for (u8 b : {0x41, 0xff, 0xd3, 0x5f, 0x3d, 0xff, 0xff, 0xff, 0x7f, 0x74, 0x01, 0xc3}) s.push_back(b);          // call r11; pop rdi; cmp eax, "yourself"; je +1; ret
    s.insert(s.end(), start, start + 6); s.insert(s.end(), {0x49, 0xbb}); add(found + 6, 8); s.insert(s.end(), {0x41, 0xff, 0xe3});                    // its first instructions; mov r11, the rest; jmp r11
    u32 to = (u32)(u64)stub_alloc(s); DWORD old; if (!VirtualProtect((void *)found, 6, PAGE_EXECUTE_WRITECOPY, &old) && !VirtualProtect((void *)found, 6, PAGE_EXECUTE_READWRITE, &old)) return;
    u8 *p = (u8 *)found; p[0] = 0x68; memcpy(p + 1, &to, 4); p[5] = 0xc3; VirtualProtect((void *)found, 6, old, &old);       // push <stub>; ret
}
void hook_libsystem_kernel(File &f, u64 at, u64 slice) {
    u64 found = symbol_in(f, at, slice, "_sys_posix_spawn"); if (*(u32 *)at != 0xfeedfacf) return; hook_paths(f, at, slice);
    if (!found || memcmp((void *)found, start, 6)) { fprintf(stderr, "cider: sys_posix_spawn() was not found: programs cannot be started\n"); return; }
    std::vector<u8> go = {0x4c, 0x89, 0xd1}, stub = {0x49, 0x89, 0xca, 0x59, 0xb8, 0, 0, 0, 0x7d, 0x49, 0xbb};     // mov rcx, r10; ... | mov r10, rcx; pop rcx; mov eax, NR_SPAWN; mov r11, host_entry; jmp r11
    go.insert(go.end(), start, start + 6); go.insert(go.end(), {0x49, 0xbb}); for (int i = 0; i < 8; i++) go.push_back((u8)((found + 6) >> i * 8)), stub.push_back((u8)((u64)host_entry >> i * 8));
    for (auto *v : {&go, &stub}) v->insert(v->end(), {0x41, 0xff, 0xe3});
    original_spawn = (u64)stub_alloc(go); u32 to = (u32)(u64)stub_alloc(stub); u8 *p = (u8 *)found; p[0] = 0x68; memcpy(p + 1, &to, 4); p[5] = 0xc3;      // push <stub>; ret
}

bool client_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    auto usage = [](u64 at, const u64 *out) { if (!at) return; i64 *u = (i64 *)at; memset(u, 0, 144); for (int i = 0; i < 2; i++) { u[i * 2] = out[i + 1] / 1000000000; u[i * 2 + 1] = out[i + 1] % 1000000000 / 1000; } };
    switch (nr) {
    case 46: case 47: return rpc_syscall(t, nr, a, ret);
    case 39: ret = my_pid; return true;
    case 110: ret = server(H_GETPID, {0, 0}); return true;
    case 111: ret = server(H_GETPID, {1, 0}); return true;
    case 121: ret = server(H_GETPID, {1, a[0]}); return true;
    case 124: ret = server(H_GETPID, {2, a[0]}); return true;
    case 109: ret = server(H_SETPGID, {a[0], a[1]}); return true;
    case 112: ret = server(H_SETSID, {}); return true;
    case 59: ret = exec(t, a); return true;
    case 61: { u64 out[4]; ret = server(H_WAIT, {(u64)(i64)(int)a[0], a[2] & 0xffffffff}, out); if (ret > 0) { if (a[1]) *(int *)a[1] = (int)out[0]; usage(a[3], out); } return true; }
    case 247: {                                         // waitid (which: all, pid, group; number, siginfo, options)
        u64 out[4]; i64 r = server(H_WAIT, {a[0] == 0 ? (u64)-1 : a[0] == 1 ? a[1] : (u64)-(i64)a[1], a[3] & 0xffffffff}, out); ret = r < 0 ? r : 0; int *i = (int *)a[2];
        if (r >= 0 && i) { memset(i, 0, 128); if (r) { int s = (int)out[0]; i[0] = 17; i[2] = s & 127 ? 2 : 1; i[4] = (int)r; i[5] = 501; i[6] = s & 127 ? s & 127 : s >> 8; } }
        return true;
    }
    }
    return false;
}
