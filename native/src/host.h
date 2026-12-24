// cider: runs x86-64 Mach-O programs on Windows with Darling's macOS libraries.
// Shared declarations. "Mac" = the loaded program's side, "host" = our Windows side.
#pragma once
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#ifndef IO_REPARSE_TAG_LX_SYMLINK
#define IO_REPARSE_TAG_LX_SYMLINK 0xA000001DL
#endif
#include <winsock2.h>
#include <windows.h>
#include <intrin.h>
#include <mmsystem.h>
#include <stdint.h>
#include <algorithm>
#include <atomic>
#include <deque>
#include <functional>
#include <map>
#include <unordered_map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "linux_calls.h"

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int64_t i64;
constexpr u64 PAGE = 4096;
constexpr i64 UNIX_EPOCH = 116444736000000000; // 1970 in Windows' time: 100 ns since 1601

inline u64 page_down(u64 a) { return a & ~(PAGE - 1); }

inline u64 page_up(u64 a) { return (a + PAGE - 1) & ~(PAGE - 1); }

// ---- threads and the Mac/host boundary (entry.asm, threads.cpp) ----
// The first part's layout is known to entry.asm.
struct alignas(16) Thread {
    u64 host_rsp;                               // 00: host stack to use when Mac code calls us
    u64 rax, rip, rbx, rdx, rsi, rdi, rbp, rsp; // 08: Mac registers while we are in the host
    u64 r8, r9, r10, r12, r13, r14, r15;        // 48
    u64 fs;                                     // 80: the Mac thread data base (macOS keeps it in GS, we in FS)
    u64 carry;                                  // 88: carry flag on return (BSD system calls report errors with it)
    __m128 xmm[6];                              // 90: the vector registers Windows code may change
    // -- not used by entry.asm --
    // false: running Mac code, or on the way there after the last look at `pending`
    std::atomic<bool> in_host = true;
    int tid = 0;
    HANDLE handle = 0, wake = 0; // `wake` interrupts and ends blocking waits
    u64 sigmask = 0, pending = 0, altstack = 0, altsize = 0;

    // A fault on its way to a signal handler; where it was, for a report
    CONTEXT fault, fault_was;
    int fault_sig = 0, fault_code = 0;
    u64 fault_addr = 0;
    u8 fault_upper[256];

    u64 free_addr = 0, free_size = 0; // Mac stack to release when the thread ends
    int rpc_fd = -1;

    // How it talks to the server (client.cpp)
    struct Slot *slot = nullptr;
    HANDLE ask = 0, answer = 0;

    std::atomic<u32> *interrupt = nullptr; // in the server: set when a signal waits for the thread served
    u64 qos = ~0ull;                       // its class of work, as last seen: see follow() in threads.cpp
    std::vector<u8> rpc_reply;
    std::vector<int> rpc_reply_fds;
    u64 futex_addr = 0;
    Thread *futex_next = nullptr;
    u32 futex_bits = 0;
};

Thread *self();

// A global lock; fork() takes them all
struct Lock : SRWLOCK {
    Lock();

    void lock() { AcquireSRWLockExclusive(this); }

    void unlock() { ReleaseSRWLockExclusive(this); }
};

// faults.cpp
void faults_init();
void reports_init();
extern void (*fault_report)(CONTEXT *, u64 address);
extern void (*where_from)(); // prints the call stack of the Mac code that is asking

void locks_take();
void locks_release();

// In the copy that fork() made
void threads_fork();
void io_fork();

Thread *thread_new();
void thread_free(Thread *t);
extern "C" void enter_mac(Thread *); // run Mac code at t->rip until leave_mac
extern "C" [[noreturn]] void leave_mac(Thread *);
extern "C" void host_entry(); // where all Mac -> host calls arrive
extern "C" void host_dispatch(Thread *);
extern "C" u64 peek(const u64 *); // 0 where there is no memory (entry.asm, on_exception)
extern "C" const u64 peek_at;
u64 call_mac(u64 fn, u64 a = 0, u64 b = 0, u64 c = 0, u64 d = 0);
u64 elf_calls_table();

// gl.cpp: OpenGL, see gl/gl.h
void gl_ahead();
void media_ahead();
u64 gl_call(u64 what, const u64 *arguments, u64 n);

u64 picture_due(double seconds);        // gl.cpp: for the next picture of this thread, see WIN_DUE
i64 box_call(u32 what, const u64 *a);   // files_names.cpp: sandbox extensions, see compat/sandbox.m
u64 window_call(u32 op, u64 arguments); // window.cpp: Mac windows, see window.h

// encode.cpp: Windows' encoders, for calls and recordings
bool media_ready();
u64 encode_call(u32 what, u64 argument);

u64 capture_call(u32 what, u64 argument); // capture.cpp: cameras and microphones
u64 media_call(u32 what, u64 argument);   // media.cpp: Windows' decoders, see media/media.h
u64 film_call(u32 what, u64 argument);    // film.cpp: protected films, see media/film.h

// libraries.cpp: Vulkan and LLVM for Darling's Metal
u64 library_open(const char *name), library_find(u64 library, const char *name),
    library_call(Thread *t, u32 n, const u64 *a);
void library_interrupt(Thread *t);

u64 sound_call(u32 what, u64 argument); // sound.cpp: WASAPI, see media/media.h
void threads_init(u64 ignored);
u64 signals_ignored();
int signal_process(int sig);
u64 signals_waiting(Thread *t);
int signal_take(Thread *t, u64 mask);      // takes one waiting signal out of `mask`; 0: none
bool interrupted(Thread *t);               // a signal waits for this thread
bool wait_wake(Thread *t, i64 timeout_ns); // sleep until woken; false: timed out. timeout < 0: forever
void signal_send(Thread *target, int sig, int code = 0, u64 addr = 0);
bool signal_from_fault(Thread *t, CONTEXT *c, int sig, int code, u64 addr);
void signal_deliver_pending(Thread *t);
bool thread_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);
Thread *thread_find(int tid);
void thread_each(const std::function<void(Thread *)> &fn);
void base_init();
extern std::atomic<u64> process_pending;
extern "C" u64 ns_per_tick, realtime_offset;
u64 clock_ns(int clock);                       // Linux clock ids
extern "C" int fast_clock_gettime(int, i64 *); // entry.asm, called directly by Mac code
void stubs_init();
u8 *stub_alloc(const std::vector<u8> &code); // code below 4 GiB, reachable with a 32-bit address

enum : u32 { NR_SPAWN = 0x7d000000, NR_ELFCALL = 0x7e000000, NR_CALLBACK_DONE = 0x7f000000, NR_BSD = 0x2000000 };

// ---- code patching (patch.cpp) ----
struct PatchCount {
    size_t gs = 0, calls = 0;
};

PatchCount patch_code(u8 *p, size_t n, bool any_syscall, bool short_gs = false);
bool patch_calls(const u8 *p, size_t n);
void jump_to(std::vector<u8> &code, u64 to); // appends a jump to any address; changes r11
extern PatchCount patched;

// ---- files (files.cpp and files_*.cpp) ----
struct File {
    enum Kind {
        Disk,
        Dir,
        Stream,
        Null,
        Zero,
        Random,
        Event,
        Mem,
        Rpc,
        Epoll,
        Timer,
        Signal,
        Socket,
        Watch,
        Inet
    } kind;

    HANDLE h = INVALID_HANDLE_VALUE;
    bool borrowed = false;
    int flags = 0;    // Linux O_* flags
    std::string path; // Mac path it was opened by
    std::mutex lock;

    // Directory listing
    std::vector<std::pair<std::string, std::pair<u64, u8>>> entries;
    size_t entry = 0;

    // Eventfd; timerfd: how often it went off
    u64 count = 0;
    bool semaphore = false;

    // for events.cpp, guarded by IoLock:
    // Who watches this file; `edge` counts its changes
    std::vector<HANDLE> sleepers;
    std::vector<File *> epolls;
    u32 edge = 0;

    // Of an epoll
    struct Watching {
        u32 events;
        u64 data;
        u32 seen;
        bool on;
    };

    std::map<std::pair<int, File *>, Watching> watched;
    std::pair<int, File *> last{-1, nullptr};

    // Of a timerfd
    u64 deadline = 0, interval = 0;
    int clock = 1;

    u64 mask = 0; // signalfd

    struct Packet {
        std::string data;
        std::vector<std::shared_ptr<File>> fds;
        std::string from;
    };

    struct Queue {
        std::deque<Packet> packets;
        size_t bytes = 0;
        bool stream = false;
        File *reader = nullptr, *writer = nullptr;
    };

    std::shared_ptr<Queue> in, out; // pipes and sockets; all of them live in the server
    int type = 0, owner = 0;
    std::string address;
    bool listening = false;
    std::deque<std::shared_ptr<File>> backlog;
    std::weak_ptr<File> peer;
    std::vector<std::pair<struct Proc *, int>> holders; // the processes that have it, and its number there

    // In a process: the socket is number `id` at the server, and this is what it is ready for
    std::atomic<u32> *remote = nullptr;

    // A socket whose other end is our own code
    std::function<void(Thread *, const u8 *, size_t)> on_message;
    std::function<void()> on_close;

    // Asked before a read that does not wait: the message, an errno, or 0 for an ordinary read
    std::function<i64(void *, u64)> look;

    // inet.cpp
    u32 ready = 0, news = 0;
    int error = 0;
    bool connecting = false, ended = false;
    i64 receive_timeout = 0, send_timeout = 0;
    HANDLE event = 0, wait = 0;

    // Memfd; `id` tells shared memory objects apart
    u64 size = 0;
    HANDLE section = 0;
    u64 id = 0;

    ~File();
};

typedef std::shared_ptr<File> FileP;
extern std::wstring root;         // Windows folder that is "/" for the Mac side
extern std::wstring outside_root; // Windows folder of a program outside the root, seen as /Volumes/win
void files_init(bool top);        // top: Windows started us, its handles are 0, 1 and 2
FileP fd_get(int fd);
int fd_put(FileP f, bool cloexec, int at_least = 0);
int fd_close(int fd);
i64 file_read(File &f, void *buf, u64 n, i64 off); // off < 0: at the file position
void fd_place(int fd, FileP f, bool cloexec);      // at this number, instead of what is there
void fd_each(const std::function<void(int fd, FileP f, bool cloexec)> &fn);

// The number of the file that stands for a Unix socket
u64 socket_file(const std::string &path, bool create, int &err);
std::wstring to_windows(const std::string &mac); // where a (link-free) Mac path is
std::string from_windows(std::wstring w);        // the Mac path of a file on a drive with a letter; else empty

// notes.cpp, window.cpp
void note(i64 id, HICON icon, const char *title, const char *text, bool background);
void note_clicked(i64 id);

i64 place(double *to, bool again, bool background); // place.cpp
i64 read_text(const struct win_read &);             // reading.cpp

// passkeys.cpp
i64 passkeys_able();
i64 passkey(HWND owner, i64 number, struct win_passkey &q, bool background);
void passkey_cancel(i64 number);

// dialogs.cpp
struct win_files;
i64 files_dialog(HWND owner, const win_files &f, bool background);
i64 files_answer(i64 id, char *to, i64 room);

// proc.cpp
FileP text_file(const std::string &path, const std::string &text);
FileP proc_open(const std::string &path);
std::string proc_exe(int pid);

FileP std_file(DWORD which);
FileP memory_object(u64 size);
FileP memory_file(const char *name);
std::string cwd_get();
int cwd_set(const std::string &path);
int umask_set(int mask);
std::string user_name();
std::string wide_to_utf8(const std::wstring &w);
std::wstring utf8_to_wide(const std::string &s);
bool win_folder(const std::wstring &w); // makes it (files_windows.cpp)
bool win_remove(const std::wstring &w, bool folder);
bool read_link(HANDLE h, std::string &target);
void links_changed(); // what this process knows of them holds no more
void files_ready();   // before it is shut in
void open_ahead(HANDLE h);
int errno_of(DWORD win_error); // as a Linux errno
FileP open_mac(const std::string &path, int flags, int mode, int &err);
bool files_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);

// ---- things to wait for (events.cpp) ----
struct IoLock {
    IoLock();
    ~IoLock();
};

void io_init();
void io_ready(File &f); // its state changed; locked
void io_signal(int sig);
void io_forget(File &f);
FileP io_event();                                 // an eventfd
u32 io_mask(File &f, bool &ask_again);            // what it is ready for (EPOLLIN...); locked
extern void (*io_publish)(File &f, bool changed); // the server's: tell the holders
i64 io_wait(Thread *t, const std::vector<File *> &files, i64 timeout_ns,
            const std::function<i64(bool &ask_again)> &check, i64 at_timeout);
i64 io_read(File &f, void *buf, u64 n, int flags = 0, std::vector<FileP> *fds = nullptr, bool *cut = nullptr,
            std::string *from = nullptr);

// sockets.cpp: at the server
i64 remote_read(File &f, void *buf, u64 n, int flags, std::vector<FileP> *fds, bool *cut, std::string *from);
i64 remote_write(File &f, const void *buf, u64 n, int flags, std::vector<FileP> *fds, u64 to = 0);
i64 io_write(File &f, const void *buf, u64 n, int flags = 0, std::vector<FileP> *fds = nullptr);
FileP io_channel(); // a socket for on_message; answers go in with io_push (locked)
void io_push(File &f, const void *p, size_t n);
FileP io_socket(int type);
void io_connect(FileP &reader, FileP &writer, bool stream);
void io_shutdown(File &f, int how);
bool sockets_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);
bool inet_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);
i64 inet_read(File &f, void *buf, u64 n);
i64 inet_write(File &f, const void *buf, u64 n);
void inet_attach(File &f);
std::string inet_resolv_conf();
std::string inet_proc(const std::string &what, bool &known);
bool events_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);

// ---- memory (vm.cpp) ----
enum { P_READ = 1, P_WRITE = 2, P_EXEC = 4 };

enum { M_SHARED = 1, M_PRIVATE = 2, M_FIXED = 0x10, M_ANON = 0x20, M_NOREPLACE = 0x100000 };

struct RegionInfo {
    u64 start, end;
    int prot;
    bool shared;
    std::string name;
    u64 off, file_id;
};

void vm_init();

// ahead.cpp
HANDLE vm_copy_ahead(File &f, u64 off, u64 len, int prot);
extern void (*vm_copy_seen)(const File &f, u64 off, u64 len, int prot);
void ahead(const std::string &program);

i64 vm_mmap(u64 addr, u64 len, int prot, int flags, FileP file, u64 off);
i64 vm_munmap(u64 addr, u64 len);
i64 vm_mprotect(u64 addr, u64 len, int prot);
bool vm_fault(u64 addr, int access);      // commit lazily reserved memory; false: a real fault
HANDLE vm_find_object(u64 id, u64 &size); // of a mapped memfd, by its id
bool vm_query(u64 addr, RegionInfo &out); // the region at or after addr

struct VmGone {
    u64 lo, hi, when;
    u32 thread;
    u64 from[10];
};

bool vm_gone(u64 addr, VmGone &out); // the last unmapping that took addr, if it was not long ago
bool vm_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);
void vm_touch(const void *p, u64 n); // make sure Windows can access lazily reserved memory

// ---- the rest ----
i64 linux_syscall(Thread *t, u32 nr, const u64 *a); // linux.cpp
i64 bsd_syscall(Thread *t, u32 nr, const u64 *a);   // only for programs without libSystem

struct LoadedProgram {
    u64 entry, header, dyld_info, dyld_info_size;
    bool dynamic;
    u8 uuid[16];
};

// What sendmsg() and recvmsg() take, and the head of each part of its `control`
struct MsgHdr {
    void *name;
    u32 namelen, pad;

    struct {
        u8 *p;
        u64 n;
    } *iov;

    u64 iovlen;
    u8 *control;
    u64 controllen;
    int flags;
};

struct CmsgHdr {
    u64 len;
    int level, type;
};

// How a Mach-O file starts: a 64-bit one, and one for several processors (whose numbers have the other byte order)
// Where the memory of Mac programs lies; Windows' libraries are above it
constexpr u64 MAC_LOW = 0x1'0000'0000, MAC_END = 0x7000'0000'0000;

enum : u32 { MACHO_64 = 0xfeedfacf, MACHO_FAT = 0xbebafeca };

// ---- this process and the server (client.cpp) ----
struct StartInfo {
    std::string program, cwd = "/";
    std::vector<std::string> args, env;
    u64 sigmask = 0, ignored = 0, umask = 022, flags = 0;
};

// top_level: a person started us
extern int my_pid;
extern bool top_level;

// `started`: by another Mac program, which says how
bool client_connect(StartInfo &start, bool started, int want_pid);
void client_thread_start(Thread *t);
void client_thread_exit(Thread *t);

// On the main thread
void client_loaded(const LoadedProgram &program, const LoadedProgram &dyld, const std::vector<std::string> &args);
bool client_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);

// share.h: Host
i64 server(u32 what, std::initializer_list<u64> a, u64 *out = nullptr, const std::vector<FileP> *send = nullptr,
           std::vector<FileP> *receive = nullptr);
FileP remote_file(int id, int flags, const char *name);
int rpc_socket_new();

// What a process that is shut in (sandbox.cpp) may not do itself, the server does (share.h: FileAsk); = Windows error
extern bool boxed;
void box_enter();
extern u32 box_kind; // share.h: Box
i64 broker(u32 what, const std::wstring &w, u64 x, u64 y, u64 z, u64 buffer, u64 *out);
HANDLE file_open(const std::wstring &w, DWORD access, DWORD how); // files_windows.cpp: by either of the two

int fork_process(Thread *t);
i64 spawn(Thread *t, const u64 *a, bool &replace); // Darling's sys_posix_spawn(); replace: it is to run itself
void hook_libsystem_kernel(File &f, u64 at, u64 slice);
void hook_paths(File &f, u64 at, u64 slice);
int path_expand(void *args);
u64 spawn_original();
extern std::string exe_path;
void host_backtrace();
void host_backtrace(CONTEXT c);
bool readable(u64 a);

// instance.cpp
std::vector<std::string> instance_env();
void instance_prepare();

// --instance: join a system that is up, or start it
extern bool instance;
int instance_stop();

// profile.cpp
void profile_init();
extern bool profile_waits;
void profile_wait(Thread *t, u64 why);
void profile_frame(int top, int bottom);
void profile_film(u64 window, const u32 *bits, int width, int height, const int (&sizes)[6]);
extern std::string program_name;

extern int trace_level; // CIDER_TRACE=1: calls, 2: more
void trace(const char *fmt, ...);
[[noreturn]] void die(const char *fmt, ...);
[[noreturn]] void process_exit(int code, int sig = 0); // ended by a signal?
