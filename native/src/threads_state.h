// What the files about threads share: threads.cpp (making them, and every call from Mac code), futex.cpp, signals.cpp
// and elfcalls.cpp (what Mac libraries ask of their loader).
#pragma once
#include "share.h"

// futex.cpp
i64 futex(Thread *t, const u64 *a);

// signals.cpp
void signals_init(u64 ignored);
void sigreturn(Thread *t);
bool signals_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret);

// elfcalls.cpp
u64 elfcall(Thread *t, u32 n, const u64 *a);

// threads.cpp
u64 thread_create(Thread *t, const u64 *a);
