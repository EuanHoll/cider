// What cider.exe (one per Mac process) and ciderserver.exe say to each other. Both map one `Shared` per process; a
// request goes into the calling thread's Slot and is answered by the server thread that belongs to it.
#pragma once
#include "host.h"

constexpr int MAX_THREADS = 1024, MAX_REMOTE = 4096;

// An open file on its way to another process. `handle` is valid in the process that reads the Wire.
struct Wire { int fd; u32 kind; int flags; u32 cloexec; u64 handle, size, id, count; char path[1024]; };

struct alignas(4096) Slot {
    enum : u32 { Free, New, Used };
    std::atomic<u32> state;
    std::atomic<u32> asked, answered;                   // counters; different: it is the server's turn
    std::atomic<u32> server_sleeps, client_sleeps;      // the event has to be set, looking is not enough
    std::atomic<u32> interrupt;                         // a signal waits for the thread: stop blocking
    u64 ask, answer, wake, thread;                      // handles in the client: events, and the thread
    int tid; u32 number;                                // number: a Host call, or 0 for a request of libsystem_kernel in `in`
    u64 fds; u32 fd_count, fd_room, fd_back;            // Wires in the client's memory: sent, space for the answer's, and how many those are
    u32 out_size;
    alignas(16) u8 in[512];
    alignas(16) u8 out[512];
};

struct Shared {
    u64 ns_per_tick, realtime_offset;                   // one clock for all
    std::atomic<int> exit_status;              // -1, or as wait4() reports it; written just before the end
    // A call from the server into the process, run by its helper thread. The server makes one at a time.
    enum : u32 { Touch, Query, Allocate, Release, Map, Protect, Find, Signal, SignalAll };
    std::atomic<u32> call_state;                        // 1: waits, 2: done
    u32 call; i64 a[8]; i64 ret; u64 out[8]; char text[1024];
    // Sockets live in the server; the process holds numbers. What they are ready for, and which ones changed:
    std::atomic<u64> changed[MAX_REMOTE / 64];
    std::atomic<u32> ready[MAX_REMOTE];
    Slot slots[MAX_THREADS];
};

// The first message of a process, over the pipe. The answer is a Welcome.
struct Hello { u32 version; int want_pid; u64 section, call_event, done_event, new_event; };       // handles in the client
struct Welcome { int error, pid, parent; u32 blob_size, blob_fds; };      // with a blob: it was started by another one, H_START tells how
constexpr u32 PROTOCOL = 1;

// Requests of our own: arguments are u64[8] in `in`; the answer is an i64 result and u64[4] in `out`.
struct ProcInfo { int pid, parent, group, session, threads, ended; u64 user, sys, start, size, resident; char path[1024]; };       // times in ns; then come the arguments

enum Host : u32 {
    H_START = 1,                                        // (buffer, size): how a started process shall begin; its files as Wires
    H_LOADED,                                           // (uuid, dyld info, size, path)
    H_THREAD_EXIT, H_THREAD_PORT,
    H_PIPE, H_SOCKETPAIR, H_SOCKET,                     // (type)
    H_READ,                                             // (id, buffer, size, flags) = n; {files, cut, address size}
    H_WRITE,                                            // (id, buffer, size, flags, to)
    H_CLOSE, H_SHUTDOWN, H_PENDING,
    H_BIND, H_LISTEN, H_CONNECT, H_ACCEPT, H_NAME,      // by the number of the socket's file; the address is only kept
    H_SPAWN, H_EXEC, H_FORK, H_PROC, H_WAIT, H_KILL,
    H_GETPID,                                           // (what, pid): parent, group, session
    H_SETPGID, H_SETSID,
};

// How a program is to be started; travels as text (see Packer) from the process that asks to the new one.
struct Packer {
    std::string b;
    void num(u64 v) { b.append((char *)&v, 8); }
    void str(const std::string &s) { num(s.size()); b += s; }
    void list(const std::vector<std::string> &l) { num(l.size()); for (auto &s : l) str(s); }
};
struct Unpacker {
    const char *p, *end;
    u64 num() { u64 v = 0; if (end - p >= 8) { memcpy(&v, p, 8); p += 8; } return v; }
    std::string str() { u64 n = num(); if (n > (u64)(end - p)) n = 0; std::string s(p, n); p += n; return s; }
    std::vector<std::string> list() { std::vector<std::string> l(std::min<u64>(num(), 1 << 20)); for (auto &s : l) s = str(); return l; }
};
