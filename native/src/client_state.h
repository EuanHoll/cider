// What client.cpp (cider.exe's connection to the server), spawn.cpp and hooks.cpp share.
#pragma once
#include "share.h"

// spawn.cpp
i64 exec(Thread *t, const u64 *a);

// client.cpp
void exchange(Thread *t);
Wire to_wire(int fd, FileP f, bool cloexec = false);
bool can_travel(File &f);
i64 fileport_file(u32 port, std::vector<FileP> &out);
HANDLE open_pipe(const std::wstring &name);
Welcome connect_to(HANDLE pipe, int want_pid);
extern Shared *shared;
extern bool relaying; // the program that took this one's place runs on, and this process only waits for it
