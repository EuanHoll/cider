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
    u32 box = BOX_NONE; std::atomic<bool> sealed{false}, film{false}; void *launchd = nullptr; std::wstring root; struct Grant { std::wstring path; bool write; }; std::mutex grants_lock; std::map<i64, Grant> grants;     // sandbox.cpp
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

HANDLE take_handle(Proc &p, u64 h);                      // a copy of a handle of that process

// sandbox.cpp
u32 box_of(const std::string &program); bool box_start(Proc &c, const wchar_t *exe, HANDLE job, PROCESS_INFORMATION &pi); void box_refused(Proc &p, const char *what, const std::string &which);
i64 box_file(Proc &p, const u64 *a, u64 *out); i64 box_net(Proc &p, const u64 *a); i64 box_film(Proc &p, const u64 *a, HANDLE job); void close_folders(const std::wstring &root); i64 box_copy(Proc &p, const u64 *a); i64 box_token(Proc &p, const u64 *a, u64 *out); std::string box_path(Proc &p, HANDLE h);
void open_ahead(HANDLE h); void links_changed();          // files.cpp
bool memory_known(u64 id, HANDLE section);               // mach.cpp: whether that is the object of that number
bool read_link(HANDLE h, std::string &target); bool box_message(Proc &p, bool to_launchd, u8 *body, size_t n, int id); void mach_seal(Proc &p);      // may it send this?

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
bool surface_held(int pid, u32 id); FileP surface_memory(u64 number); FileP surface_find(int pid, u32 id, FileP memory = nullptr); u32 surface_holders(int pid, u32 id, bool &global); void surfaces_forget(int pid);
