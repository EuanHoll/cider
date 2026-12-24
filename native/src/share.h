// What cider.exe (one per Mac process) and ciderserver.exe say to each other. Both map one `Shared` per process; a
// request goes into the calling thread's Slot and is answered by the server thread that belongs to it.
#pragma once
#include "host.h"

constexpr int MAX_THREADS = 1024, MAX_REMOTE = 4096;

// An open file on its way to another process. `handle` is valid in the process that reads the Wire.
struct Wire {
    int fd;
    u32 kind;
    int flags;
    u32 cloexec;
    u64 handle, size, id, count;
    char path[1024];
};

struct alignas(4096) Slot {
    enum : u32 { Free, New, Used };

    std::atomic<u32> state;
    std::atomic<u32> asked, answered;              // counters; different: it is the server's turn
    std::atomic<u32> server_sleeps, client_sleeps; // the event has to be set, looking is not enough
    std::atomic<u32> interrupt;                    // a signal waits for the thread: stop blocking
    u64 ask, answer, wake, thread;                 // handles in the client: events, and the thread

    // number: a Host call, or 0 for a request of libsystem_kernel in `in`
    int tid;
    u32 number;

    // Wires in the client's memory: sent, space for the answer's, and how many those are
    u64 fds;
    u32 fd_count, fd_room, fd_back;

    u32 out_size;
    alignas(16) u8 in[512];
    alignas(16) u8 out[512];
};

struct Shared {
    u64 ns_per_tick, realtime_offset; // one clock for all
    std::atomic<int> exit_status;     // -1, or as wait4() reports it; written just before the end

    // A call from the server into the process, run by its helper thread. The server makes one at a time.
    enum : u32 { Touch, Query, Allocate, Release, Map, Protect, Find, Signal, SignalAll };

    std::atomic<u32> call_state; // 1: waits, 2: done
    u32 call;
    i64 a[8];
    i64 ret;
    u64 out[8];
    char text[1024];
    // Sockets live in the server; the process holds numbers. What they are ready for, and which ones changed:
    std::atomic<u64> changed[MAX_REMOTE / 64];
    std::atomic<u32> ready[MAX_REMOTE];
    Slot slots[MAX_THREADS];
};

// Looks for an answer for a moment before the thread goes to sleep for it, which costs more than most answers take.
constexpr u64 SPIN = 15000; // of the processor's ticks: about 5 microseconds

template <class F> bool spin(F done, u64 ticks = SPIN) {
    for (u64 end = __rdtsc() + ticks; __rdtsc() < end; _mm_pause())
        if (done()) return true;
    return done();
}

// The first message of a process, over the pipe. The answer is a Welcome.
// Handles in the client
struct Hello {
    u32 version;
    int want_pid;
    u64 section, call_event, done_event, new_event;
};

// With a blob: it was started by another one, H_START tells how
struct Welcome {
    int error, pid, parent;
    u32 blob_size, blob_fds, box;
};

constexpr u32 PROTOCOL = 2;

// Requests of our own: arguments are u64[8] in `in`; the answer is an i64 result and u64[4] in `out`.
// Times in ns; then come the arguments
struct ProcInfo {
    int pid, parent, group, session, threads, ended;
    u64 user, sys, start, size, resident;
    char path[1024];
};

enum Host : u32 {
    H_START = 1, // (buffer, size): how a started process shall begin; its files as Wires
    H_LOADED,    // (uuid, dyld info, size, path)
    H_THREAD_EXIT,
    H_THREAD_PORT,
    H_PIPE,
    H_SOCKETPAIR,
    H_SOCKET, // (type)
    H_READ,   // (id, buffer, size, flags) = n; {files, cut, address size}
    H_WRITE,  // (id, buffer, size, flags, to)
    H_CLOSE,
    H_SHUTDOWN,
    H_PENDING,
    H_BIND,
    H_LISTEN,
    H_CONNECT,
    H_ACCEPT,
    H_NAME, // by the number of the socket's file; the address is only kept
    H_SPAWN,
    H_EXEC,
    H_FORK,
    H_PROC,
    H_WAIT,
    H_KILL,
    H_GETPID, // (what, pid): parent, group, session
    H_SETPGID,
    H_SETSID,
    // (FileAsk, Windows path, its bytes, x, y, z, buffer) = Windows error; {result}: a process that is shut in has
    // its files opened at the server
    H_FILE,
    H_COPY, // (file, offset, length, protection) = the section: shared_copy() for such a process
    // (NetAsk, x, y, z, buffer, size): sockets and what Windows knows of the network, for the network's process when
    // it is shut in
    H_NET,
    // (name of a pipe, 158 bytes) = its process: starts ciderfilm.exe for the graphics process when it is shut in
    H_FILM,
    H_TOKEN, // (TokenAsk, path or token, bytes, x, y): sandbox extensions
};

enum FileAsk : u32 {
    F_OPEN = 1,
    F_ATTRIBUTES,
    F_INFO,
    F_SET_ATTRIBUTES,
    F_REMOVE,
    F_MOVE,
    F_FOLDER,
    F_HARD_LINK,
    F_LINK,
    F_TIMES,
    F_SPACE,
    F_AGAIN
};

// What the server answered about files of the system's own folders, which nobody changes while Safari runs: a page
// asks for thousands at its start. One table for each root, that shut-in processes can read and only the server
// writes: places in units of 8 bytes by the name's hash, then the files. Windows' FILE_STAT_BASIC_INFORMATION
struct FileInfo {
    u64 id, created;
    FILETIME read, written;
    u64 changed, allocated, size;
    u32 attributes, tag, links, device, traits, none;
    u64 volume;
    u8 id128[16];
};

// whole: else only its attributes stay as they are; bare: it has no extended attributes
struct KnownFile {
    u32 hash, error;
    u16 chars, target;
    bool whole, bare;
    FileInfo i;

    wchar_t *name() { return (wchar_t *)(this + 1); }

    char *link() { return (char *)(name() + chars); }
};

struct Known {
    static constexpr u32 SLOTS = 1 << 16, BYTES = 8 << 20;
    std::atomic<u32> used, slot[SLOTS];

    static u32 hash(const std::wstring &w) {
        u32 h = 2166136261;
        for (wchar_t c : w)
            h = (h ^ c) * 16777619;
        return h;
    }

    KnownFile *find(const std::wstring &w, u32 h) {
        for (u32 i = 0; i < 32; i++) {
            u32 at = slot[(h + i) % SLOTS].load(std::memory_order_acquire);
            if (!at) return nullptr;
            auto *f = (KnownFile *)((u64 *)this + at);
            if (f->hash == h && f->chars == w.size() && !memcmp(f->name(), w.data(), w.size() * 2)) return f;
        }
        return nullptr;
    }
};

enum NetAsk : u32 { N_SOCKET = 1, N_INTERFACES, N_ROUTES, N_NAME_SERVERS };

enum TokenAsk : u32 { T_SEAL = 1, T_ISSUE, T_CONSUME, T_RELEASE };

// The programs that handle what comes from the web, and are shut in: sandbox.cpp
enum Box : u32 { BOX_NONE, BOX_PAGE, BOX_NETWORK, BOX_GPU };

// How a program is to be started; travels as text (see Packer) from the process that asks to the new one.
struct Packer {
    std::string b;

    void num(u64 v) { b.append((char *)&v, 8); }

    void str(const std::string &s) {
        num(s.size());
        b += s;
    }

    void list(const std::vector<std::string> &l) {
        num(l.size());
        for (auto &s : l)
            str(s);
    }
};

struct Unpacker {
    const char *p, *end;

    u64 num() {
        u64 v = 0;
        if (end - p >= 8) {
            memcpy(&v, p, 8);
            p += 8;
        }
        return v;
    }

    std::string str() {
        u64 n = num();
        if (n > (u64)(end - p)) n = 0;
        std::string s(p, n);
        p += n;
        return s;
    }

    std::vector<std::string> list() {
        std::vector<std::string> l(std::min<u64>(num(), 1 << 20));
        for (auto &s : l)
            s = str();
        return l;
    }
};
