// The Linux system calls that are not about files, memory or threads, and the dispatcher.
#include "host.h"
#include <bcrypt.h>

static bool misc_syscall(Thread *t, u32 nr, const u64 *a, i64 &ret) {
    ret = 0;
    switch (nr) {
    case NR_getuid:
    case NR_geteuid: ret = 501; return true;
    case NR_getgid:
    case NR_getegid: ret = 20; return true;
    case NR_setuid:
    case NR_setgid:
    case NR_setreuid:
    case NR_setregid:
    case NR_setresuid:
    case NR_setresgid:
    case NR_setgroups: return true; // set*id
    case NR_getgroups: ret = 0; return true;
    case NR_sethostname:
    case NR_setdomainname: return true; // Windows' stays
    case NR_getitimer:
    case NR_alarm:
    case NR_setitimer: { // SIGALRM at a real time; CPU time is not supported

        struct Real {
            u64 deadline = 0, every = 0;
        };

        static Lock lock;
        static Real real;
        static PTP_TIMER timer =
            CreateThreadpoolTimer([](PTP_CALLBACK_INSTANCE, void *, PTP_TIMER) { signal_process(LX_SIGALRM); }, 0, 0);
        std::lock_guard g(lock);
        u64 now = clock_ns(1);
        if (real.deadline && real.deadline <= now)
            real.deadline = real.every ? now + real.every - (now - real.deadline) % real.every : 0;
        u64 left = real.deadline ? real.deadline - now : 0;
        i64 *old = (i64 *)(nr == NR_getitimer ? a[1] : nr == NR_setitimer ? a[2] : 0);
        if (nr == NR_alarm) ret = (left + 999999999) / 1000000000;
        if (nr != NR_alarm && a[0]) {
            ret = nr == NR_getitimer ? 0 : -E_INVAL;
            return true;
        }
        if (nr != NR_getitimer) {
            i64 *n = (i64 *)a[1];
            u64 first = nr == NR_alarm ? a[0] * 1000000000 : n ? n[2] * 1000000000 + n[3] * 1000 : 0;
            u64 every = nr == NR_setitimer && n ? n[0] * 1000000000 + n[1] * 1000 : 0;
            if (old) {
                old[0] = real.every / 1000000000;
                old[1] = real.every % 1000000000 / 1000;
                old[2] = left / 1000000000;
                old[3] = left % 1000000000 / 1000;
            }
            real = {first ? now + first : 0, every};
            LARGE_INTEGER due;
            due.QuadPart = -(i64)(first / 100);
            FILETIME f = {due.LowPart, (DWORD)due.HighPart};
            SetThreadpoolTimer(timer, first ? &f : 0, (DWORD)(every / 1000000), 0);
        } else if (old) {
            old[0] = real.every / 1000000000;
            old[1] = real.every % 1000000000 / 1000;
            old[2] = left / 1000000000;
            old[3] = left % 1000000000 / 1000;
        }
        return true;
    }
    case NR_uname: {
        char (*u)[65] = (char (*)[65])a[0];
        memset(u, 0, 6 * 65);
        strcpy(u[0], "Linux");
        DWORD n = 65;
        GetComputerNameA(u[1], &n);
        strcpy(u[2], "6.12.0");
        strcpy(u[3], "cider");
        strcpy(u[4], "x86_64");
        return true;
    }
    case NR_clock_gettime: {
        u64 ns = clock_ns((int)a[0]);
        i64 *ts = (i64 *)a[1];
        ts[0] = ns / 1000000000;
        ts[1] = ns % 1000000000;
        return true;
    }
    case NR_clock_getres:
        if (a[1]) {
            ((i64 *)a[1])[0] = 0;
            ((i64 *)a[1])[1] = 1;
        }
        return true;
    case NR_gettimeofday:
        if (a[0]) {
            u64 ns = clock_ns(0);
            ((i64 *)a[0])[0] = ns / 1000000000;
            ((i64 *)a[0])[1] = ns % 1000000000 / 1000;
        }
        return true;
    case NR_getrlimit:
    case NR_prlimit64: {
        u64 *out = (u64 *)a[nr == NR_getrlimit ? 1 : 3], res = a[nr == NR_getrlimit ? 0 : 1];
        if (out) {
            out[0] = out[1] = ~0ull;
            if (res == 7) {
                out[0] = 10240;
                out[1] = 1 << 20;
            }
            if (res == 3) {
                out[0] = 8 << 20;
                out[1] = 64 << 20;
            }
            if (res == 4) out[0] = 0;
        }
        return true;
    }
    case NR_setrlimit: return true;
    case NR_getrusage: {
        i64 *r = (i64 *)a[1];
        memset(r, 0, 144);
        u64 ns = clock_ns(a[0] == 1 ? 3 : 2);
        r[0] = ns / 1000000000;
        r[1] = ns % 1000000000 / 1000;
        return true;
    }
    case NR_sysinfo: {
        u64 *s = (u64 *)a[0];
        memset(s, 0, 112);
        MEMORYSTATUSEX m = {sizeof m};
        GlobalMemoryStatusEx(&m);
        s[0] = clock_ns(1) / 1000000000;
        s[4] = m.ullTotalPhys;
        s[5] = m.ullAvailPhys;
        *(u32 *)((u8 *)s + 104) = 1;
        return true;
    }
    case NR_personality: ret = 0; return true;
    case NR_prctl: ret = a[0] == 3 ? 1 : 0; return true;
    case NR_getpriority: ret = 20; return true;
    case NR_setpriority: return true;
    case NR_sched_getaffinity: {
        DWORD n = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
        u64 size = std::min<u64>(a[1], 128);
        memset((void *)a[2], 0, size);
        for (DWORD i = 0; i < n && i / 8 < size; i++)
            ((u8 *)a[2])[i / 8] |= 1 << i % 8;
        ret = size;
        return true;
    }
    case NR_getcpu:
        if (a[0]) *(u32 *)a[0] = GetCurrentProcessorNumber();
        if (a[1]) *(u32 *)a[1] = 0;
        return true;
    case NR_getrandom:
        BCryptGenRandom(0, (PUCHAR)a[0], (ULONG)a[1], BCRYPT_USE_SYSTEM_PREFERRED_RNG);
        ret = a[1];
        return true;
    case NR_exit_group: process_exit((int)a[0]);
    case NR_ptrace: ret = -E_PERM; return true;
    case NR_io_uring_setup:
    case NR_io_uring_enter:
    case NR_io_uring_register: ret = -E_NOSYS; return true;
    }
    return false;
}

i64 linux_syscall(Thread *t, u32 nr, const u64 *a) {
    i64 ret = -E_NOSYS;
    if (client_syscall(t, nr, a, ret) || thread_syscall(t, nr, a, ret) || vm_syscall(t, nr, a, ret) ||
        events_syscall(t, nr, a, ret) || inet_syscall(t, nr, a, ret) || sockets_syscall(t, nr, a, ret) ||
        files_syscall(t, nr, a, ret) || misc_syscall(t, nr, a, ret))
        return ret;
    static std::atomic<u8> said[512];
    if (nr >= 512 || !said[nr].exchange(1))
        fprintf(stderr, "cider: [gap] Linux system call %u is not implemented\n", nr);
    return -E_NOSYS;
}

// BSD system calls made directly, by programs that do not use libSystem.
i64 bsd_syscall(Thread *t, u32 nr, const u64 *a) {
    switch (nr) {
    case 1: process_exit((int)a[0]);
    case 3: return linux_syscall(t, NR_read, a);
    case 4: return linux_syscall(t, NR_write, a);
    case 20: return my_pid;
    case 197: {
        u64 b[6] = {a[0], a[1], a[2], (a[3] & 0x13) | (a[3] & 0x1000 ? M_ANON : 0), a[4], a[5]};
        return linux_syscall(t, NR_mmap, b);
    }
    case 73: return linux_syscall(t, NR_munmap, a);
    }
    fprintf(stderr, "cider: [gap] BSD system call %u made directly\n", nr);
    return -78; // ENOSYS on macOS
}
