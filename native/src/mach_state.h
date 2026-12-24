// The Mach side of ciderserver: ports, messages, semaphores, pthread waits. The work is done by Apple's own XNU
// kernel code, compiled for Windows by scripts/build-xnu.sh from darlingserver's "duct tape" (GPLv3/APSL). These files
// give that code what it needs from the system and hand it the requests that Darling's libsystem_kernel sends over the
// socket to "darlingserver": mach_kernel.cpp (kernel threads, waiting, and the "hooks", which are what the kernel code
// calls), mach.cpp (the Mac's tasks and threads, serving), mach_answers.cpp (the requests) and mach_channels.cpp
// (kevent). Every thread of a Mac process has a thread here that runs the kernel code for it.
#pragma once
#include "server.h"
#include "duct_tape.h"
#include "rpc_gen.h"
#include <setjmp.h>

constexpr int ARCH = 2, THREAD_INTERRUPTED = 2;

// Every thread that runs XNU code has one of these. XNU blocks a thread with thread_suspend(); a "continuation" means
// that the stack is thrown away and the wait ends in a function call, so we jump back to run_kernel() for that.
struct KThread {
    // Whom it works for; no slot: the kernel itself
    Proc *p = nullptr;
    Slot *slot = nullptr;

    // The Mac thread, and the event that brings its requests
    Thread *t = nullptr;
    dtape_thread_t *d = nullptr;
    HANDLE mac = 0, ask = 0;

    HANDLE event = CreateEventW(0, FALSE, FALSE, 0);
    jmp_buf top;
    bool in_kernel = false;
    std::atomic<bool> suspended{false};
    dtape_thread_continuation_callback_f cont = nullptr;
    void *cont_arg = nullptr;

    // Of the system call under way
    int result = 0;
    u32 bsd_result = 0;

    int signal = 0; // what sigprocess answers
    u64 cancel_flag = 0;
    u32 id = 0;
};

template <class F> static int run_kernel(KThread *k, F fn) {
    // Zero in the first field ("Frame") makes longjmp a plain register restore; Windows' unwinder is not wanted here.
    k->cont = nullptr;
    k->in_kernel = true;
    k->result = 0;
    int how = _setjmp(k->top); // comes back here each time a continuation is to be run
    ((_JUMP_BUFFER *)&k->top)->Frame = 0;
    if (how == 0) {
        k->result = fn();
    } else if (how == 1) {
        auto c = std::exchange(k->cont, nullptr);
        c(k->cont_arg);
    }
    k->in_kernel = false;
    return k->result;
}

// mach_kernel.cpp
extern constinit thread_local KThread *cur; // of this thread
void free_thread(KThread *k);
extern std::mutex kernel_threads_lock;
extern std::map<u32, KThread *> kernel_threads;

// mach_channels.cpp
FileP port_channel_open(const rpc_kqchan_mach_port_open::Call &c);
void port_received(Proc *p, u32 port);
FileP proc_channel_open(int pid, u32 flags);

// mach_answers.cpp
const char *rpc_name(u32 n);
int answer(KThread *k, const u8 *msg, u8 *reply, size_t &size, const std::vector<int> &fds,
           std::vector<FileP> &reply_fds);
