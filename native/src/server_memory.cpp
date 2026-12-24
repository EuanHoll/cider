// A process's memory and handles, and calls into it. At the end: what the files that both programs share call, and only
// cider.exe does.
#include "server_state.h"

extern "C" LONG __stdcall NtReadVirtualMemory(HANDLE, const void *, void *, SIZE_T, SIZE_T *);
extern "C" LONG __stdcall NtWriteVirtualMemory(HANDLE, void *, const void *, SIZE_T, SIZE_T *);
#pragma comment(lib, "ntdll.lib")

// Only processes have such sockets
i64 remote_read(File &, void *, u64, int, std::vector<FileP> *, bool *, std::string *) { return -E_BADF; }

i64 remote_write(File &, const void *, u64, int, std::vector<FileP> *, u64) { return -E_BADF; }

// No Mac code runs here; patch.cpp makes copies for others, without system calls in them
extern "C" void host_entry() {}

u8 *stub_alloc(const std::vector<u8> &) { return nullptr; }

void signal_deliver_pending(Thread *) {}

void signal_send(Thread *, int, int, u64) {}

void library_interrupt(Thread *) {}

FileP proc_open(const std::string &) { return nullptr; }

std::string proc_exe(int) { return ""; }

FileP text_file(const std::string &, const std::string &) { return nullptr; }

void hook_libsystem_kernel(File &, u64, u64) {}

std::string exe_path;

// ---- reaching into a process ----
i64 proc_call(Proc &p, u32 what, std::initializer_list<i64> a, u64 *out, std::string *text) {
    std::lock_guard g(p.call_lock);
    Shared &s = *p.s;
    if (p.dead) return -E_SRCH;
    s.call = what;
    std::copy(a.begin(), a.end(), s.a);
    if (text) strcpy_s(s.text, text->c_str());
    s.call_state = 1;
    SetEvent(p.call_event);
    HANDLE h[2] = {p.done_event, p.process};
    if (!spin([&] { return s.call_state == 2; })) {
        while (s.call_state != 2)
            if (WaitForMultipleObjects(2, h, FALSE, INFINITE) == 1) return -E_SRCH;
    }
    s.call_state = 0;
    if (out) memcpy(out, s.out, sizeof s.out);
    return s.ret;
}

bool proc_copy(Proc &p, u64 remote, void *local, size_t n, bool write, bool mac) {
    if (mac && (remote < MAC_LOW || remote + n > MAC_END || remote + n < remote)) return !n;
    for (int tries = 0;; tries++) {
        SIZE_T did = 0;
        LONG e = write ? NtWriteVirtualMemory(p.process, (void *)remote, local, n, &did)
                       : NtReadVirtualMemory(p.process, (void *)remote, local, n, &did);
        if (e >= 0) return true;
        // Memory that is not in use yet
        if (tries || !mac || proc_call(p, Shared::Touch, {(i64)remote, (i64)n, write}) <= 0) return false;
    }
}

std::string get_text(Proc &p, u64 at, u64 n) {
    std::string s(std::min<u64>(n, 1 << 20), 0);
    if (!proc_copy(p, at, s.data(), s.size(), false)) s.clear();
    return s;
}

// No pseudo handles of a process that is shut in: -2 is a thread of ours
HANDLE take_handle(Proc &p, u64 h) {
    HANDLE o = 0;
    if (p.box && (!h || h > 0x7fffffff)) return 0;
    DuplicateHandle(p.process, (HANDLE)h, GetCurrentProcess(), &o, 0, FALSE, DUPLICATE_SAME_ACCESS);
    return o;
}

i64 server(u32, std::initializer_list<u64>, u64 *, const std::vector<FileP> *, std::vector<FileP> *) {
    return -E_NOSYS;
}

// Only its clients are shut in
u32 box_kind = 0;
bool boxed = false;

i64 broker(u32, const std::wstring &, u64, u64, u64, u64, u64 *) { return ERROR_INVALID_FUNCTION; }
