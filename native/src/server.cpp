// ciderserver.exe <name> [--keep]: what the Mac processes of one "instance" share. Every cider.exe connects here once;
// then each of its threads has a thread here, which answers its requests one after the other. Ends with its last process.
#include "server.h"
#include <set>
#include <list>
#include <psapi.h>

extern "C" LONG __stdcall NtReadVirtualMemory(HANDLE, const void *, void *, SIZE_T, SIZE_T *);
extern "C" LONG __stdcall NtWriteVirtualMemory(HANDLE, void *, const void *, SIZE_T, SIZE_T *);
extern "C" u64 ns_per_tick, realtime_offset;
extern "C" LONG __stdcall NtResumeProcess(HANDLE);
#pragma comment(lib, "ntdll.lib")

static std::wstring server_name; static bool keep;
static const wchar_t *system_root; static HANDLE system_up = CreateEventW(0, TRUE, FALSE, 0);     // --system: launchd runs here
static ProcP shellspawn;                                // the last service that starts; programs get its ports (launchd's own has none)
static HANDLE job;                                      // ends the processes with the server
// Everything here is guarded by IoLock.
static std::map<int, ProcP> procs; static std::map<DWORD, ProcP> starting;      // `starting` by Windows' number
struct Zombie { int pid, parent, group, status; u64 user, sys; bool ready; };
static std::list<Zombie> zombies;
// The first number differs from start to start. Safari's lock on the bookmarks file names its owner by number: with the same one each time, the lock
// that a killed Safari left behind looked like its successor's own, and no bookmark was ever saved again.
static int first_pid() { FILETIME t; GetSystemTimeAsFileTime(&t); return 1000 + (int)((((u64)t.dwHighDateTime << 32 | t.dwLowDateTime) / 10000000) % 60000); }
static int next_pid = first_pid(), init_pid; static u32 next_serial = 2; static int next_tid = 100000;

Proc::~Proc() { for (HANDLE h : {process, call_event, done_event, new_event, loaded, arrived, retire, gone}) if (h) CloseHandle(h); if (s) UnmapViewOfFile(s); }
ProcP proc_find(int pid) { IoLock g; auto i = procs.find(pid); return i == procs.end() ? nullptr : i->second; }
std::vector<ProcP> proc_list() { std::vector<ProcP> l; { IoLock g; for (auto &p : procs) l.push_back(p.second); } std::sort(l.begin(), l.end(), [](auto &a, auto &b) { return a->serial < b->serial; }); return l; }

void process_exit(int code, int) { fflush(stderr); TerminateProcess(GetCurrentProcess(), code); for (;;) Sleep(INFINITE); }
i64 remote_read(File &, void *, u64, int, std::vector<FileP> *, bool *, std::string *) { return -E_BADF; }       // only processes have such sockets
i64 remote_write(File &, const void *, u64, int, std::vector<FileP> *, u64) { return -E_BADF; }
extern "C" void host_entry() {} u8 *stub_alloc(const std::vector<u8> &) { return nullptr; }     // no Mac code runs here; patch.cpp makes copies for others, without system calls in them
void signal_deliver_pending(Thread *) {} void signal_send(Thread *, int, int, u64) {} void library_interrupt(Thread *) {}
FileP proc_open(const std::string &) { return nullptr; } std::string proc_exe(int) { return ""; } FileP text_file(const std::string &, const std::string &) { return nullptr; }
void hook_libsystem_kernel(File &, u64, u64) {}
std::string exe_path;

template <class F> static bool spin(F done, u64 ticks = 15000) { for (u64 end = __rdtsc() + ticks; __rdtsc() < end; _mm_pause()) if (done()) return true; return done(); }     // about 5 microseconds

// ---- reaching into a process ----
i64 proc_call(Proc &p, u32 what, std::initializer_list<i64> a, u64 *out, std::string *text) {
    std::lock_guard g(p.call_lock); Shared &s = *p.s; if (p.dead) return -3;
    s.call = what; std::copy(a.begin(), a.end(), s.a); if (text) strcpy_s(s.text, text->c_str());
    s.call_state = 1; SetEvent(p.call_event);
    HANDLE h[2] = {p.done_event, p.process};
    if (!spin([&] { return s.call_state == 2; })) while (s.call_state != 2) if (WaitForMultipleObjects(2, h, FALSE, INFINITE) == 1) return -3;
    s.call_state = 0; if (out) memcpy(out, s.out, sizeof s.out);
    return s.ret;
}
bool proc_copy(Proc &p, u64 remote, void *local, size_t n, bool write, bool mac) {
    if (mac && (remote < 0x100000000 || remote + n > 0x7000'0000'0000 || remote + n < remote)) return !n;
    for (int tries = 0;; tries++) {
        SIZE_T did = 0; LONG e = write ? NtWriteVirtualMemory(p.process, (void *)remote, local, n, &did) : NtReadVirtualMemory(p.process, (void *)remote, local, n, &did);
        if (e >= 0) return true;
        if (tries || !mac || proc_call(p, Shared::Touch, {(i64)remote, (i64)n, write}) <= 0) return false;      // memory that is not in use yet
    }
}
std::string get_text(Proc &p, u64 at, u64 n) { std::string s(std::min<u64>(n, 1 << 20), 0); if (!proc_copy(p, at, s.data(), s.size(), false)) s.clear(); return s; }
HANDLE take_handle(Proc &p, u64 h) { HANDLE o = 0; if (p.box && (!h || h > 0x7fffffff)) return 0; DuplicateHandle(p.process, (HANDLE)h, GetCurrentProcess(), &o, 0, FALSE, DUPLICATE_SAME_ACCESS); return o; }     // no pseudo handles of a process that is shut in: -2 is a thread of ours
static HANDLE take(Proc &p, u64 h) { return take_handle(p, h); }
i64 server(u32, std::initializer_list<u64>, u64 *, const std::vector<FileP> *, std::vector<FileP> *) { return -E_NOSYS; }
u32 box_kind = 0; bool boxed = false; i64 broker(u32, const std::wstring &, u64, u64, u64, u64, u64 *) { return ERROR_INVALID_FUNCTION; }      // only its clients are shut in

// ---- files that change hands ----
static u32 ready_now(File &f) { bool again; return io_mask(f, again); }
static void publish(File &f, bool changed) {            // tells the processes that hold this socket
    u32 m = 0; if (!f.holders.empty()) m = ready_now(f);
    for (auto &h : f.holders) {
        Shared &s = *h.first->s; s.ready[h.second] = m;
        if (changed) { s.changed[h.second / 64].fetch_or(1ull << h.second % 64); SetEvent(h.first->call_event); }
    }
}
static int remote_add(Proc &p, FileP f) {
    IoLock g; int i = 0; while (i < (int)p.table.size() && p.table[i]) i++;
    if (i >= MAX_REMOTE) return -1;
    if (i == (int)p.table.size()) p.table.push_back(f); else p.table[i] = f;
    f->holders.push_back({&p, i}); p.s->ready[i] = ready_now(*f); return i;
}
static FileP remote(Proc &p, u64 id) { IoLock g; return id < p.table.size() ? p.table[id] : nullptr; }
FileP file_in(Proc &p, const Wire &w) {
    if (w.kind == File::Socket) return remote(p, w.id);
    if (p.box && w.kind != File::Disk && w.kind != File::Dir && w.kind != File::Null && w.kind != File::Zero && w.kind != File::Random && w.kind != File::Mem && !(p.box != BOX_PAGE && w.kind == File::Inet)) { if (w.kind != File::Stream) box_refused(p, "send", "a file of kind " + std::to_string(w.kind)); return nullptr; }
    auto f = std::make_shared<File>(); f->kind = (File::Kind)w.kind; f->flags = w.flags; f->path = std::string(w.path, strnlen(w.path, sizeof w.path)); f->id = w.id; f->size = w.size; f->count = w.count;
    if (w.handle) (f->kind == File::Mem ? f->section : f->h) = take(p, w.handle);
    if (p.box && (w.kind == File::Disk || w.kind == File::Dir)) { if (!f->h || f->h == INVALID_HANDLE_VALUE || GetFileType(f->h) != FILE_TYPE_DISK) return nullptr; f->path = box_path(p, f->h); }     // where it says it is counts for nothing
    if (p.box && w.kind == File::Mem && f->id && (f->id >> 32) != (u64)p.pid && !memory_known(f->id, f->section)) { static std::atomic<u32> fresh{0}; f->id = 0x7ffffffeull << 32 | ++fresh; }      // it may well pass on what it got (a picture from the network's process, which has let go of it since); then this gets a number of its own
    return f;
}
Wire file_out(Proc &p, FileP f, int fd) {
    Wire w = {fd, (u32)f->kind, f->flags, 0, 0, f->size, f->id, f->count}; strncpy_s(w.path, f->path.c_str(), _TRUNCATE);
    if (f->kind == File::Socket) { w.id = remote_add(p, f); return w; }
    HANDLE h = f->kind == File::Mem ? f->section : f->h, o = 0;
    if (h && h != INVALID_HANDLE_VALUE) DuplicateHandle(GetCurrentProcess(), h, p.process, &o, 0, FALSE, DUPLICATE_SAME_ACCESS);
    w.handle = (u64)o; return w;
}
static std::vector<FileP> files_in(Proc &p, Slot &s, std::vector<Wire> *wires = nullptr) {
    std::vector<Wire> w(std::min(s.fd_count, 65536u)); std::vector<FileP> r; if (w.empty()) return r;
    if (proc_copy(p, s.fds, w.data(), w.size() * sizeof(Wire), false, false)) for (auto &x : w) if (FileP f = file_in(p, x)) { r.push_back(f); if (wires) wires->push_back(x); }
    return r;
}
static int files_out(Proc &p, Slot &s, const std::vector<FileP> &f) {
    std::vector<Wire> w; u32 room = std::atomic_ref(s.fd_room).load(); for (auto &x : f) if (w.size() < room) w.push_back(file_out(p, x));
    if (!w.empty()) proc_copy(p, s.fds, w.data(), w.size() * sizeof(Wire), true, false);
    return s.fd_back = (u32)w.size();
}

// ---- Unix sockets with a name: the file system part is the client's; here the number of the file is the name ----
static std::map<u64, std::weak_ptr<File>> names;
static FileP named(u64 ino) { auto i = names.find(ino); return i == names.end() ? nullptr : i->second.lock(); }
static i64 connect_to(FileP f, u64 ino) {
    FileP to; { IoLock g; to = named(ino); if (!to || to->type != f->type) return -111; if (f->type == 2) { f->peer = to; return 0; } if (!to->listening) return -111; if (f->in) return -106; }
    FileP other = io_socket(f->type); io_connect(f, other, f->type == 1); io_connect(other, f, f->type == 1);
    IoLock g; if (!to->listening) return -111;
    other->owner = to->owner; other->address = to->address; to->backlog.push_back(other); io_ready(*to); io_ready(*f); return 0;
}

// ---- starting programs ----
static bool new_console() { return !GetConsoleCP(); }
// CIDER_STARTS=<file>: when each program was asked for, had its libraries and ended. tests/start.py --starts reads it
static void tell(const char *what, int pid, const std::string &path) {
    static FILE *f = [] { wchar_t w[MAX_PATH]; return GetEnvironmentVariableW(L"CIDER_STARTS", w, MAX_PATH) ? _wfsopen(w, L"w", _SH_DENYNO) : nullptr; }(); if (!f) return;
    LARGE_INTEGER t; QueryPerformanceCounter(&t); fprintf(f, "%lld\t%s\t%d\t%s\n", t.QuadPart, what, pid, path.c_str()); fflush(f);
}
// The program that a person started has no need of launchd and its services while it loads its libraries, which takes about as long as theirs do. It waits
// here at its first message or connection, and then gets the ports that it would have inherited.
void wait_for_system(Proc &p) {
    static std::mutex one; std::lock_guard g(one); if (!p.late) return; tell("waits", p.pid, p.path); HANDLE h[] = {system_up, p.process};
    if (WaitForMultipleObjects(2, h, FALSE, 60000) != WAIT_OBJECT_0) { fprintf(stderr, "ciderserver: launchd does not get ready\n"); TerminateProcess(p.process, 1); return; }
    mach_task_late(p, *shellspawn); p.late = false; tell("goes on", p.pid, p.path);
}
// Programs of Darling's start-up that have nothing to do here, while launchctl waits for one after the other. Two shell scripts link sockets of a Linux system. darling-prefsd
// writes what two settings files say into the system's version files; without them those already have the values it would write (it runs when one is made later).
static bool pointless(const std::string &text) {         // text: the program and its arguments, packed
    if (!system_root || WaitForSingleObject(system_up, 0) == WAIT_OBJECT_0) return false; if (text.find("/Volumes/SystemRoot/run/cups") != text.npos || text.find("/Volumes/SystemRoot/var/run/.heim") != text.npos) return true;
    if (text.find("/usr/libexec/darling-prefsd") == text.npos) return false;
    for (const wchar_t *n : {L"platform", L"security"}) if (GetFileAttributesW((std::wstring(system_root) + L"\\Library\\Preferences\\org.darlinghq." + n + L".plist").c_str()) != INVALID_FILE_ATTRIBUTES) return false; return true;
}
static i64 start(Proc &from, Slot &s, const u64 *a, bool exec) {      // (text, size, flags, group, port names, bootstrap ones, registered ones)
    ProcP c = std::make_shared<Proc>(); std::vector<Wire> wires;
    c->blob = std::string(std::min<u64>(a[1], 16 << 20), 0); if (!proc_copy(from, a[0], c->blob.data(), c->blob.size(), false, false)) return -E_FAULT;
    if (pointless(c->blob)) { tell("refused", 0, "nothing to do"); return -E_NOENT; }
    auto files = files_in(from, s, &wires); for (size_t i = 0; i < files.size(); i++) c->files.push_back({wires[i], files[i]});
    if (a[5] + a[6]) if (int e = mach_ports_prepare(*c, a[4], (u32)a[5], (u32)a[6])) return e;
    { IoLock g; if (exec) { c->pid = from.pid; c->parent = from.parent; c->group = from.group; c->session = from.session; c->replaces = procs[from.pid]; c->top = from.top; }
      else { c->pid = next_pid++; c->parent = from.pid; c->group = a[2] & 1 ? a[3] ? (int)a[3] : c->pid : from.group; c->session = from.session; if (a[2] & 2) c->session = c->group = c->pid; } }
    tell("asked", c->pid, c->blob.substr(0, c->blob.find('\0')));
    { Unpacker u{c->blob.data(), c->blob.data() + c->blob.size()}; c->root = utf8_to_wide(u.str()); if (from.root.empty()) from.root = c->root; u.str(); std::string program = u.str(); c->box = box_of(program); if (c->box) c->path = program; }
    wchar_t exe[MAX_PATH]; GetModuleFileNameW(0, exe, MAX_PATH); wcscpy(wcsrchr(exe, L'\\') + 1, L"cider.exe");
    wchar_t line[] = L"cider --started"; STARTUPINFOEXW si = {sizeof si}; PROCESS_INFORMATION pi;
    u8 list[256]; SIZE_T size = sizeof list; si.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)list;       // ends with us from the first moment, also before it runs
    if (!InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size) || !UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &job, sizeof job, 0, 0)) return -errno_of(GetLastError());
    if (c->box) { if (!box_start(*c, exe, job, pi)) return -E_ACCES; }        // rather no page than one that is not shut in
    else if (!CreateProcessW(exe, line, 0, 0, TRUE, EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | (new_console() ? CREATE_NO_WINDOW : 0), 0, 0, &si.StartupInfo, &pi)) return -errno_of(GetLastError());
    c->process = pi.hProcess; { IoLock g; starting[pi.dwProcessId] = c; }
    ResumeThread(pi.hThread); CloseHandle(pi.hThread);
    HANDLE h[2] = {exec ? c->arrived : c->loaded, c->process};
    if (WaitForMultipleObjects(2, h, FALSE, INFINITE) == 1) { IoLock g; starting.erase(pi.dwProcessId); return -8; }     // ENOEXEC
    if (exec) {                                         // whoever started the first program waits for a Windows process that must not end yet: see exec() in client.cpp
        HANDLE o = 0; if (from.top) DuplicateHandle(GetCurrentProcess(), c->process, from.process, &o, SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, 0);
        return (i64)o;
    }
    mach_proc_event(from.pid, NOTE_FORK_, c->pid);
    return c->pid;
}
static i64 fork_(Proc &from, u32 win_pid) {              // Windows process `win_pid`, which does not run yet, is a copy of `from`
    ProcP c = std::make_shared<Proc>(); c->process = OpenProcess(PROCESS_ALL_ACCESS, FALSE, win_pid); if (!c->process) return -E_AGAIN;
    { IoLock g; c->pid = next_pid++; c->parent = from.pid; c->group = from.group; c->session = from.session; c->table = from.table; starting[win_pid] = c; }
    c->forked = true; c->root = from.root; c->path = from.path; c->args = from.args; memcpy(c->uuid, from.uuid, 16); memcpy(c->dyld_info, from.dyld_info, 16);
    NtResumeProcess(c->process);
    HANDLE h[2] = {c->arrived, c->process};
    if (WaitForMultipleObjects(2, h, FALSE, INFINITE) == 1) { IoLock g; starting.erase(win_pid); return -E_AGAIN; }
    mach_proc_event(from.pid, NOTE_FORK_, c->pid); return c->pid;
}
// A child can be collected (ready) once its SIGCHLD is out, as on macOS. In the moment before that a caller waits, also with
// WNOHANG or when that signal interrupts it: the signal's handler asks for the child and must find it.
static i64 wait_child(Proc &p, i64 pid, i64 options, u64 *out) {
    constexpr i64 RUNNING = -4096; bool ending = false;
    auto look = [&](bool &) -> i64 {
        auto wanted = [&](int id, int parent, int group) { return parent == p.pid && (pid > 0 ? id == pid : pid == 0 ? group == p.group : pid == -1 || group == -pid); };
        bool any = ending = false;
        for (auto z = zombies.begin(); z != zombies.end(); ++z) if (wanted(z->pid, z->parent, z->group)) {
            if (!z->ready) { ending = true; continue; }
            int id = z->pid; out[0] = z->status; out[1] = z->user; out[2] = z->sys; if (!(options & 0x1000000)) zombies.erase(z); return id;      // WNOWAIT leaves it
        }
        if (ending) return 0;
        for (auto &c : procs) any |= wanted(c.second->pid, c.second->parent, c.second->group);
        for (auto &c : starting) any |= wanted(c.second->pid, c.second->parent, c.second->group);
        return !any ? -10 : options & 1 ? RUNNING : 0; };           // ECHILD
    for (;; SwitchToThread()) { i64 r = io_wait(self(), {&p.children}, -1, look, 0); if (r != -E_INTR || !ending) return r == RUNNING ? 0 : r; }
}
static i64 kill_(Proc &p, i64 pid, int sig) {
    std::vector<ProcP> to; static bool show = GetEnvironmentVariableA("CIDER_FAULTS", 0, 0); if (show && sig) fprintf(stderr, "ciderserver: process %d sends signal %d to %lld\n", p.pid, sig, pid);
    { IoLock g; for (auto &x : procs) { auto &q = *x.second; if (pid > 0 ? q.pid == pid : pid == 0 ? q.group == p.group : pid == -1 ? q.pid != init_pid && q.pid != p.pid : q.group == -pid) to.push_back(x.second); }
      if (to.empty()) { for (auto &z : zombies) if (z.pid == pid) return 0; return -3; } }
    for (auto &q : to) {
        if (sig == 9) { int none = -1; q->s->exit_status.compare_exchange_strong(none, 9); TerminateProcess(q->process, 137); }
        else if (sig) proc_call(*q, Shared::SignalAll, {sig});
    }
    return 0;
}

// ---- requests ----
// What a process that is shut in has no business to ask.
static bool forbidden(Proc &p, u32 number, const u64 *a) {
    auto itself = [&](u64 pid) { return !pid || (int)pid == p.pid; };
    switch (number) {
    case H_SPAWN: case H_EXEC: case H_FORK: return true;
    case H_KILL: return (int)a[0] != p.pid && a[1];     // 0: only asks whether it is there
    case H_SETPGID: return !itself(a[0]);
    case H_PROC: return !a[0];                          // the list of all; of a single one it gets the program's name (below)
    case H_BIND: case H_LISTEN: return true;
    case H_CONNECT: case H_WRITE: { u64 ino = number == H_CONNECT ? a[1] : a[4]; if (!ino) return false; IoLock g; FileP to = named(ino); if (!to || p.box != BOX_PAGE && to->address.find("/var/run/mDNSResponder") != to->address.npos) return false; box_refused(p, "connect", to->address.size() > 2 ? to->address.substr(2) : "?"); return true; }
    }
    return false;
}
static i64 host_call(Proc &p, Slot &s, u32 number, const u64 *a, u64 *out) {      // number and a: copies, the slot may change under us
    if (p.sealed && forbidden(p, number, a)) { box_refused(p, "call", std::to_string(number)); return -E_PERM; }
    auto on = [&](auto fn) -> i64 { FileP f = remote(p, a[0]); return f ? fn(f) : -E_BADF; };
    auto text = [&](u64 at, u64 n) { std::string t(std::min<u64>(n, 1 << 20), 0); if (!proc_copy(p, at, t.data(), t.size(), false, false)) t.clear(); return t; };
    switch (number) {
    case H_START: {
        proc_copy(p, a[0], p.blob.data(), std::min<u64>(a[1], p.blob.size()), true, false);
        std::vector<Wire> w; for (auto &f : p.files) { w.push_back(file_out(p, f.second, f.first.fd)); w.back().flags = f.first.flags; }
        if (!w.empty()) proc_copy(p, s.fds, w.data(), std::min<u64>(s.fd_room, w.size()) * sizeof(Wire), true, false);
        p.files.clear(); return w.size();
    }
    case H_LOADED: if (p.box && p.is_loaded) return -E_PERM; { std::string was = p.path; p.args = text(a[3], a[4]); p.path = p.args.c_str(); p.args.erase(0, p.path.size() + 1); if (p.box) p.path = was; } proc_copy(p, a[0], p.uuid, 16, false, false); memcpy(p.dyld_info, a + 1, 16); if (a[1]) mach_loaded(p, a[1], a[2]); p.is_loaded = true; SetEvent(p.loaded); tell("loaded", p.pid, p.path);
        if (system_root && p.path == "/usr/libexec/shellspawn") { shellspawn = p.self; SetEvent(system_up); } return 0;
    case H_THREAD_PORT: return mach_thread_port();
    case H_PIPE: case H_SOCKETPAIR: {
        bool pipe = number == H_PIPE; int type = pipe ? 1 : (int)a[0]; FileP x = io_socket(type), y = io_socket(type); x->owner = y->owner = p.pid;
        io_connect(x, y, type == 1); if (!pipe) io_connect(y, x, type == 1);
        out[0] = remote_add(p, x); out[1] = remote_add(p, y); return (i64)out[1] < 0 ? -24 : 0;
    }
    case H_SOCKET: { FileP f = io_socket((int)a[0]); f->owner = p.pid; int i = remote_add(p, f); return i < 0 ? -24 : i; }
    case H_READ: return on([&](FileP f) -> i64 {
        std::string b(std::min<u64>(a[2], 1 << 20), 0); std::vector<FileP> fds; bool cut = false; std::string from;
        i64 n = a[3] & 0x40 && f->look ? f->look(b.data(), b.size()) : 0; if (!n) n = io_read(*f, b.data(), b.size(), (int)a[3], &fds, &cut, &from); if (n < 0) return n;
        if (n && !proc_copy(p, a[1], b.data(), n, true, false)) return -E_FAULT;
        out[0] = files_out(p, s, fds); out[1] = cut || out[0] < fds.size(); out[2] = 0;
        if (a[4] && !from.empty()) { out[2] = std::min<u64>(from.size(), 110); proc_copy(p, a[4], from.data(), out[2], true, false); }
        return n; });
    case H_WRITE: {
        std::string b(std::min<u64>(a[2], 16 << 20), 0); if (b.size() && !proc_copy(p, a[1], b.data(), b.size(), false, false)) return -E_FAULT;
        auto fds = files_in(p, s);
        return on([&](FileP f) -> i64 {
            FileP to = a[4] ? nullptr : f->peer.lock(); if (a[4]) { IoLock g; to = named(a[4]); if (!to) return -111; }
            if (to) { IoLock g; if (!to->in) return -111; to->in->packets.push_back({b, fds, f->address}); to->in->bytes += b.size(); io_ready(*to); return b.size(); }
            return io_write(*f, b.data(), b.size(), (int)a[3] | 0x4000, &fds); });
    }
    case H_CLOSE: { FileP f; IoLock g; if (a[0] >= p.table.size() || !p.table[a[0]]) return -E_BADF; std::erase(p.table[a[0]]->holders, std::make_pair(&p, (int)a[0])); f.swap(p.table[a[0]]); p.s->ready[a[0]] = 0; return 0; }      // `f` goes after the lock
    case H_SHUTDOWN: return on([&](FileP f) { io_shutdown(*f, (int)a[1]); return 0; });
    case H_PENDING: return on([&](FileP f) -> i64 { IoLock g; return !f->in || f->in->packets.empty() ? 0 : f->in->stream ? f->in->bytes : f->in->packets.front().data.size(); });
    case H_BIND: return on([&](FileP f) -> i64 { std::string t = text(a[2], a[3]); IoLock g; names[a[1]] = f; f->address = t; if (f->type == 2 && !f->in) { f->in = std::make_shared<File::Queue>(); f->in->reader = f->in->writer = f.get(); } return 0; });
    case H_LISTEN: return on([&](FileP f) -> i64 { IoLock g; if (f->type == 2) return -E_OPNOTSUPP; f->listening = true; f->owner = p.pid; return 0; });
    case H_FILE: return p.box ? box_file(p, a, out) : ERROR_INVALID_FUNCTION;
    case H_COPY: return p.box ? box_copy(p, a) : 0;
    case H_NET: return p.box != BOX_PAGE ? box_net(p, a) : -E_PERM;      // the graphics process fetches films itself
    case H_FILM: return p.box == BOX_GPU ? box_film(p, a, job) : -E_PERM;
    case H_TOKEN: return box_token(p, a, out);
    case H_CONNECT: if (p.late) wait_for_system(p); return on([&](FileP f) { return connect_to(f, a[1]); });
    case H_ACCEPT: return on([&](FileP f) -> i64 {
        FileP got; i64 r = io_wait(self(), {f.get()}, a[1] ? 0 : -1, [&](bool &) -> i64 { if (!f->listening) return -E_INVAL; if (f->backlog.empty()) return 0; got = f->backlog.front(); f->backlog.pop_front(); io_publish(*f, false); return 1; }, -E_AGAIN);
        if (r < 0) return r; int i = remote_add(p, got); return i < 0 ? -24 : i; });
    case H_NAME: return on([&](FileP f) -> i64 {        // (which: 0 own, 1 the other end's, 2 the other end's process, 3 type, buffer) = size
        IoLock g; File *o = f->in && f->in->writer ? f->in->writer : f->out ? f->out->reader : nullptr; if (a[1] == 3) return f->type | (f->listening ? 256 : 0); if (a[1] && !o) return -107;
        if (a[1] == 2) return o->owner;
        std::string &n = a[1] ? o->address : f->address; if (!n.empty()) proc_copy(p, a[2], n.data(), std::min<u64>(n.size(), 110), true, false); return std::min<u64>(n.size(), 110); });
    case H_SPAWN: if (p.late) wait_for_system(p); return start(p, s, a, false);
    case H_EXEC: if (p.late) wait_for_system(p); return start(p, s, a, true);
    case H_FORK: if (p.late) wait_for_system(p); return fork_(p, (u32)a[0]);
    case H_WAIT: return wait_child(p, (i64)a[0], a[1], out);
    case H_KILL: return kill_(p, (i64)a[0], (int)a[1]);
    case H_PROC: {                                      // (process or 0, buffer, size): what is known of it, or the list of all
        std::vector<int> all; ProcInfo i = {}; ProcP q; IoLock g;
        if (!a[0]) { for (auto &x : procs) all.push_back(x.first); for (auto &z : zombies) all.push_back(z.pid); size_t n = std::min<size_t>(all.size(), a[2] / 4); proc_copy(p, a[1], all.data(), n * 4, true, false); return n; }
        if (auto x = procs.find((int)a[0]); x != procs.end()) q = x->second;
        if (!q) { for (auto &z : zombies) if (z.pid == (int)a[0]) { i.pid = z.pid; i.parent = z.parent; i.group = z.group; i.ended = 1; proc_copy(p, a[1], &i, sizeof i, true, false); return sizeof i; } return -3; }
        i.pid = q->pid; i.parent = q->parent; i.group = q->group; i.session = q->session; i.threads = (int)q->threads.size(); strcpy_s(i.path, q->path.substr(0, 1023).c_str());
        FILETIME c, e, k = {}, u = {}; GetProcessTimes(q->process, &c, &e, &k, &u); i.user = *(u64 *)&u * 100; i.sys = *(u64 *)&k * 100; i.start = (*(u64 *)&c - 116444736000000000) * 100;
        PROCESS_MEMORY_COUNTERS m = {sizeof m}; if (K32GetProcessMemoryInfo(q->process, &m, sizeof m)) { i.size = m.PagefileUsage + (4ull << 30); i.resident = m.WorkingSetSize; }
        std::string b((char *)&i, sizeof i); if (!p.box || q.get() == &p) b += q->args; b.resize(std::min<size_t>(b.size(), a[2])); proc_copy(p, a[1], b.data(), b.size(), true, false); return b.size();
    }
    case H_GETPID: { IoLock g; auto i = procs.find(a[1] ? (int)a[1] : p.pid); if (i == procs.end()) return -3; Proc &q = *i->second; return a[0] == 0 ? q.parent : a[0] == 1 ? q.group : q.session; }
    case H_SETPGID: { IoLock g; auto i = procs.find(a[0] ? (int)a[0] : p.pid); if (i == procs.end()) return -3; i->second->group = a[1] ? (int)a[1] : i->second->pid; return 0; }
    case H_SETSID: { IoLock g; if (p.group == p.pid) return -E_PERM; return p.session = p.group = p.pid; }
    }
    return -E_NOSYS;
}

struct Start { ProcP p; Slot *s; };
static DWORD WINAPI thread_main(void *arg) {            // serves one thread of a process
    ProcP p; Slot *s; { std::unique_ptr<Start> a((Start *)arg); p = a->p; s = a->s; }
    { IoLock g; if (!p->threads_started++) s->tid = p->pid; else s->tid = next_tid++; }     // Linux: the main thread's id is the process id
    HANDLE ask = mach_thread_new(*p, s), done = take(*p, s->answer); u32 n = 0; u64 wait = 15000;
    auto reply = [&] { s->answered = ++n; if (s->client_sleeps.exchange(0)) SetEvent(done); };
    reply();                                            // the first request was to be served at all
    auto asked = [&] { return (int)(s->asked - n) > 0; };       // not just "different": the client counts that first request only after it has asked for us
    for (bool last = false; !last;) {
        if (!spin(asked, wait)) while (!asked() && !p->dead) { s->server_sleeps = 1; if (!asked() && !p->dead) WaitForSingleObject(ask, INFINITE); s->server_sleeps = 0; }
        if (p->dead) break;
        s->fd_back = 0; u32 number = std::atomic_ref(s->number).load();
        wait = number == H_FILE ? 120000 : 15000;               // who asks for one file mostly asks for the next at once
        if (number == H_THREAD_EXIT) last = true;
        else if (number) {
            alignas(16) u64 a[8], out[4] = {}; memcpy(a, s->in, sizeof a);
            i64 r = host_call(*p, *s, number, a, out);
            if (trace_level) trace("%5d host %u(%llx, %llx, %llx, %llx) = %lld\n", s->tid, number, a[0], a[1], a[2], a[3], r);
            memcpy(s->out, &r, 8); memcpy(s->out + 8, out, sizeof out);
        } else {
            std::vector<FileP> fds, back; if (s->fd_count) fds = files_in(*p, *s);
            mach_serve(*s, fds, back); fds.clear(); if (!back.empty()) files_out(*p, *s, back);
        }
        if (!last) reply();
    }
    mach_thread_end();
    if (!p->dead) { reply(); s->state = Slot::Free; }     // from now on the slot belongs to another thread
    CloseHandle(done); return 0;
}

// ---- processes ----
static void proc_end(Proc &p) {
    tell("ended", p.pid, p.path);
    surfaces_forget(p.pid);
    HANDLE none = CreateEventW(0, FALSE, FALSE, 0); p.dead = true;
    for (;;) { mach_wake_all(p); { std::lock_guard g(p.lock); if (p.threads.empty()) break; } WaitForSingleObject(none, 1); }
    CloseHandle(none);
    std::vector<FileP> table; { IoLock g; table.swap(p.table); for (auto &f : table) if (f) std::erase_if(f->holders, [&](auto &h) { return h.first == &p; }); }
    table.clear();
    if (p.replaced) { mach_task_end(p); SetEvent(p.gone); return; }
    Zombie z = {p.pid, p.parent, p.group, p.s->exit_status}; DWORD code = 0; FILETIME a, b, k = {}, u = {};
    if (z.status < 0) { GetExitCodeProcess(p.process, &code); z.status = code ? 9 : 0; if (code) fprintf(stderr, "ciderserver: Windows ended process %d, code %08lx\n", p.pid, code); }
    GetProcessTimes(p.process, &a, &b, &k, &u); z.user = *(u64 *)&u * 100; z.sys = *(u64 *)&k * 100;
    ProcP parent;
    { IoLock g; procs.erase(p.pid); parent = p.is_loaded && procs.count(p.parent) ? procs[p.parent] : nullptr; if (parent) zombies.push_back(z);
      for (auto &c : procs) if (c.second->parent == p.pid) c.second->parent = init_pid;
      zombies.remove_if([&](auto &c) { return c.parent == p.pid; }); }
    mach_task_end(p); SetEvent(p.gone);
    mach_proc_event(p.pid, NOTE_EXIT_, z.status);
    auto mine = [&](auto &c) { return c.pid == p.pid; };
    if (parent) {
        bool ignored = proc_call(*parent, Shared::SignalAll, {17}) == 1; IoLock g;       // SIGCHLD is ignored: nobody will ask
        if (ignored) zombies.remove_if(mine); else for (auto &c : zombies) if (mine(c)) c.ready = true;
        io_ready(parent->children);
    }
    // The first process stands for the whole instance, as launchd does.
    if (!keep && p.pid == init_pid) TerminateProcess(GetCurrentProcess(), 0);
}
static DWORD WINAPI proc_main(void *arg) {
    HANDLE pipe = arg; Hello h = {}; DWORD n; ULONG win_pid = 0; ProcP p; Welcome w = {};
    mach_adopt();
    if (!ReadFile(pipe, &h, sizeof h, &n, 0) || n != sizeof h || h.version != PROTOCOL || !GetNamedPipeClientProcessId(pipe, &win_pid)) { CloseHandle(pipe); mach_thread_end(); return 0; }
    if (h.want_pid == -1) process_exit(0, 0);
    HANDLE process = OpenProcess(PROCESS_ALL_ACCESS, FALSE, win_pid);
    { IoLock g; auto i = starting.find(win_pid); if (i != starting.end()) { p = i->second; CloseHandle(p->process); }
      else { p = std::make_shared<Proc>(); p->pid = h.want_pid ? h.want_pid : next_pid++; p->group = p->session = p->pid; p->parent = init_pid; p->top = true; if (system_root) p->root = system_root; if (!init_pid && !keep) init_pid = p->pid; }
      p->process = process; p->serial = next_serial++; }
    if (!p->top || p->pid == init_pid) AssignProcessToJobObject(job, process);      // also what it forks, from the first moment
    HANDLE section = take(*p, h.section); p->s = (Shared *)MapViewOfFile(section, FILE_MAP_ALL_ACCESS, 0, 0, 0); CloseHandle(section);
    p->call_event = take(*p, h.call_event); p->done_event = take(*p, h.done_event); p->new_event = take(*p, h.new_event);
    if (!process || !p->s) { fprintf(stderr, "ciderserver: cannot reach process %lu (error %lu)\n", win_pid, GetLastError()); CloseHandle(pipe); mach_thread_end(); return 0; }
    p->s->ns_per_tick = ns_per_tick; p->s->realtime_offset = realtime_offset; p->self = p; p->children.kind = File::Watch;
    ProcP from = p->replaces ? p->replaces : proc_find(p->parent); if (system_root && p->top && p->pid != 1) { from = nullptr; p->late = true; } mach_task_new(*p, from.get());
    if (p->late && GetEnvironmentVariableA("CIDER_NOT_AHEAD", 0, 0)) wait_for_system(*p);
    if (p->forked) { mach_loaded(*p, p->dyld_info[0], p->dyld_info[1]); p->is_loaded = true; }
    { IoLock g; procs[p->pid] = p; starting.erase(win_pid); for (int i = 0; i < (int)p->table.size(); i++) if (FileP &f = p->table[i]) { f->holders.push_back({p.get(), i}); p->s->ready[i] = ready_now(*f); } }
    SetEvent(p->arrived);
    if (p->replaces) { from->replaced = true; SetEvent(from->retire); WaitForSingleObject(from->gone, INFINITE); mach_proc_event(p->pid, NOTE_EXEC_, 0); }
    from = nullptr; p->replaces = nullptr;
    w = {0, p->pid, p->parent, (u32)p->blob.size(), (u32)p->files.size(), p->box}; WriteFile(pipe, &w, sizeof w, &n, 0); CloseHandle(pipe);
    HANDLE events[3] = {p->new_event, process, p->retire};
    while (WaitForMultipleObjects(3, events, FALSE, INFINITE) == WAIT_OBJECT_0)
        for (Slot &s : p->s->slots) if (u32 fresh = Slot::New; s.state.compare_exchange_strong(fresh, Slot::Used)) CloseHandle(CreateThread(0, 1 << 20, thread_main, new Start{p, &s}, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
    proc_end(*p); p = nullptr; mach_thread_end();
    return 0;
}

int wmain(int argc, wchar_t **argv) {
    if (argc < 2) { fprintf(stderr, "usage: ciderserver <name> [--keep]: serves the Mac processes whose CIDER_SERVER is <name>\n"); return 2; }
    char v[8]; if (GetEnvironmentVariableA("CIDER_TRACE", v, sizeof v)) trace_level = atoi(v);
    setvbuf(stderr, 0, _IONBF, 0); SetConsoleCtrlHandler([](DWORD) -> BOOL { return TRUE; }, TRUE);     // Ctrl+C is for the programs
    server_name = argv[1]; keep = argc > 2 && !wcscmp(argv[2], L"--keep"); if (argc > 3 && !wcscmp(argv[2], L"--system")) system_root = argv[3], init_pid = 1; SetEnvironmentVariableW(L"CIDER_SERVER", server_name.c_str());
    io_publish = publish;
    SetUnhandledExceptionFilter([](EXCEPTION_POINTERS *e) -> LONG { fprintf(stderr, "ciderserver: crash %08lx at %p, address %llx\n", e->ExceptionRecord->ExceptionCode, e->ExceptionRecord->ExceptionAddress, e->ExceptionRecord->NumberParameters > 1 ? (u64)e->ExceptionRecord->ExceptionInformation[1] : 0); host_backtrace(*e->ContextRecord); process_exit(1); });
    job = CreateJobObjectW(0, 0); JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit = {}; limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE; SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, sizeof limit);
    base_init(); vm_init(); io_init(); mach_init(); program_name = "ciderserver"; profile_init();
    if (!GetEnvironmentVariableA("CIDER_NO_CLASSES", 0, 0)) SetPriorityClass(GetCurrentProcess(), ABOVE_NORMAL_PRIORITY_CLASS);    // the threads that wait for an answer are the important ones: follow() in threads.cpp
    for (DWORD first = FILE_FLAG_FIRST_PIPE_INSTANCE;; first = 0) {
        HANDLE pipe = CreateNamedPipeW((L"\\\\.\\pipe\\cider-" + server_name).c_str(), PIPE_ACCESS_DUPLEX | first, PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_REJECT_REMOTE_CLIENTS, PIPE_UNLIMITED_INSTANCES, 256, 256, 0, 0);
        if (pipe == INVALID_HANDLE_VALUE) { fprintf(stderr, "ciderserver: a server with this name runs already (error %lu)\n", GetLastError()); return 1; }
        if (first && system_root) {
            wchar_t exe[MAX_PATH]; GetModuleFileNameW(0, exe, MAX_PATH); wcscpy(wcsrchr(exe, L'\\') + 1, L"cider.exe"); std::wstring line = L"cider --root \"" + std::wstring(system_root) + L"\" --pid 1 /sbin/launchd";
            STARTUPINFOW si = {sizeof si}; PROCESS_INFORMATION pi; if (!CreateProcessW(exe, line.data(), 0, 0, FALSE, CREATE_NO_WINDOW, 0, 0, &si, &pi)) { fprintf(stderr, "ciderserver: cannot start launchd (error %lu)\n", GetLastError()); return 1; }
            CloseHandle(pi.hThread); CloseHandle(pi.hProcess); std::thread([] { close_folders(system_root); }).detach();
        }
        if (ConnectNamedPipe(pipe, 0) || GetLastError() == ERROR_PIPE_CONNECTED) CloseHandle(CreateThread(0, 1 << 20, proc_main, pipe, STACK_SIZE_PARAM_IS_A_RESERVATION, 0));
        else CloseHandle(pipe);
    }
}
