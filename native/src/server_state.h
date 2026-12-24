// What the parts of ciderserver.exe that serve requests share: server.cpp (processes, from their start to their end),
// server_calls.cpp (what cider.exe asks for, one request after the other), server_sockets.cpp and server_memory.cpp.
#pragma once
#include "server.h"
#include <list>

struct Zombie {
    int pid, parent, group, status;
    u64 user, sys;
    bool ready;
};

// server_sockets.cpp
u32 ready_now(File &f);
void publish(File &f, bool changed);
int remote_add(Proc &p, FileP f);
FileP remote(Proc &p, u64 id);
std::vector<FileP> files_in(Proc &p, Slot &s, std::vector<Wire> *wires = nullptr);
int files_out(Proc &p, Slot &s, const std::vector<FileP> &f);
extern std::map<u64, std::weak_ptr<File>> names;
FileP named(u64 ino);
i64 connect_to(FileP f, u64 ino);

// server_calls.cpp
i64 host_call(Proc &p, Slot &s, u32 number, const u64 *a, u64 *out);

// server.cpp
extern const wchar_t *system_root;
extern HANDLE system_up;
extern ProcP shellspawn;
extern HANDLE job;
extern std::map<int, ProcP> procs;
extern std::list<Zombie> zombies;
void tell(const char *what, int pid, const std::string &path);
i64 start(Proc &from, Slot &s, const u64 *a, bool exec);
i64 fork_(Proc &from, u32 win_pid);
i64 wait_child(Proc &p, i64 pid, i64 options, u64 *out);
i64 kill_(Proc &p, i64 pid, int sig);
