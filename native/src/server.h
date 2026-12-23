// Inside ciderserver.exe: server.cpp keeps the processes, their requests and their sockets; mach.cpp is the Mach side.
#pragma once
#include "share.h"

struct Proc;
typedef std::shared_ptr<Proc> ProcP;
struct KThread;

struct Proc {
    int pid = 0, parent = 0, group = 0, session = 0; u32 serial = 0;
    HANDLE process = 0, call_event = 0, done_event = 0, new_event = 0;     // of the Windows process
    HANDLE loaded = CreateEventW(0, TRUE, FALSE, 0), arrived = CreateEventW(0, TRUE, FALSE, 0), retire = CreateEventW(0, TRUE, FALSE, 0), gone = CreateEventW(0, TRUE, FALSE, 0);
    Shared *s = nullptr;
    struct dtape_task *task = nullptr;
    std::atomic<bool> dead{false}, replaced{false}, late{false}; bool is_loaded = false, top = false, forked = false; u64 dyld_info[2] = {};      // replaced: by another program, under the same number
    std::mutex call_lock;                               // one call into the process at a time
    std::mutex lock; std::vector<KThread *> threads; int threads_started = 0;
    std::vector<FileP> table;                           // its sockets; IoLock
    File children;                                      // reports when a child ends
    std::string path, args; u8 uuid[16] = {};
    // how to start it
    std::string blob; std::vector<std::pair<Wire, FileP>> files; ProcP replaces; struct dtape_spawn_port_actions *ports = nullptr;
    ProcP self;                                         // while the kernel code may still name it
    ~Proc();
};
extern ProcP kernel_proc;
ProcP proc_find(int pid);
std::vector<ProcP> proc_list();                         // oldest first

// Memory of a process. `mac`: only what belongs to the program, not to cider
bool proc_copy(Proc &p, u64 remote, void *local, size_t n, bool write, bool mac = true);
template <class T> bool put(Proc &p, u64 at, const T &v) { return proc_copy(p, at, (void *)&v, sizeof v, true); }
template <class T> bool get(Proc &p, u64 at, T &v) { return proc_copy(p, at, &v, sizeof v, false); }
std::string get_text(Proc &p, u64 at, u64 n);
i64 proc_call(Proc &p, u32 what, std::initializer_list<i64> a, u64 *out = nullptr, std::string *text = nullptr);    // Shared::Touch...
FileP file_in(Proc &p, const Wire &w);
Wire file_out(Proc &p, FileP f, int fd = -1);

// mach.cpp
void mach_init();
HANDLE mach_thread_new(Proc &p, Slot *slot);             // for the calling thread, which will serve a thread of `p`; returns the event that brings its requests
KThread *mach_adopt();                                  // for the calling thread, which works for the kernel
void mach_thread_end();
void mach_wake_all(Proc &p);                            // ends every wait of its threads
void mach_task_new(Proc &p, Proc *from); void mach_task_late(Proc &p, Proc &from); void wait_for_system(Proc &p);      // late: it has no parent yet; server.cpp
void mach_task_end(Proc &p);
u32 mach_thread_port();
void mach_loaded(Proc &p, u64 dyld_info, u64 size);
int mach_ports_prepare(Proc &p, u64 names, u32 bootstrap, u32 registered);
void mach_run(const std::function<void()> &fn);         // in kernel context
void mach_serve(Slot &s, const std::vector<FileP> &fds, std::vector<FileP> &reply_fds);    // a request of libsystem_kernel
enum : u32 { NOTE_EXIT_ = 0x80000000, NOTE_FORK_ = 0x40000000, NOTE_EXEC_ = 0x20000000 };
void mach_proc_event(int pid, u32 what, i64 data);

// surfaces.cpp: IOSurfaces
int surface_retain(int pid, FileP memory, u32 hint, bool global, u32 &id); int surface_release(int pid, u32 id);
FileP surface_find(int pid, u32 id, FileP memory = nullptr); u32 surface_holders(int pid, u32 id, bool &global); void surfaces_forget(int pid);
