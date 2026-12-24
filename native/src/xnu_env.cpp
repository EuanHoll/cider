// What the XNU kernel code (build/xnu/xnu.lib) expects from a C library and from Linux. The library was compiled with
// a 64-bit `long`, so these declarations use fixed-size types; scripts/build-xnu.sh prefixed the names with xnu_.
#include "host.h"
#include <malloc.h>
#include <bcrypt.h>
#include <stdarg.h>
#define __attribute__(x)
#include <libsimple/lock.h>
#pragma comment(lib, "synchronization.lib")

static i64 linux_call(u32 nr, u64 a = 0, u64 b = 0, u64 c = 0, u64 d = 0, u64 e = 0, u64 f = 0) {
    u64 args[6] = {a, b, c, d, e, f};
    i64 r = -1;
    if (!vm_syscall(nullptr, nr, args, r) && !files_syscall(nullptr, nr, args, r)) return -1;
    return r < 0 ? -1 : r;
}

extern "C" {
void *xnu_malloc(size_t n) { return _aligned_malloc(n, 16); }

void *xnu_calloc(size_t n, size_t m) {
    void *p = _aligned_malloc(n * m, 16);
    if (p) memset(p, 0, n * m);
    return p;
}

void *xnu_realloc(void *p, size_t n) { return _aligned_realloc(p, n, 16); }

void *xnu_aligned_alloc(size_t a, size_t n) { return _aligned_malloc(n, std::max<size_t>(a, 16)); }

void xnu_free(void *p) { _aligned_free(p); }

void xnu_abort() {
    fprintf(stderr, "cider: the kernel code gave up (panic)\n");
    host_backtrace();
    process_exit(134);
}

// Kernel memory and memory objects are the same kind as the task's, so they can be shared with it.
i64 xnu_mmap(u64 a, u64 n, int prot, int flags, int fd, i64 off) {
    return linux_call(NR_mmap, a, n, prot, flags, fd, off);
}

int xnu_munmap(u64 a, u64 n) { return (int)linux_call(NR_munmap, a, n); }

int xnu_memfd_create(const char *name, u32 flags) { return (int)linux_call(NR_memfd_create, (u64)name, flags); }

int xnu_ftruncate(int fd, i64 n) { return (int)linux_call(NR_ftruncate, fd, n); }

int xnu_close(int fd) { return fd_close(fd); }

int xnu_dup(int fd) {
    FileP f = fd_get(fd);
    return f ? fd_put(f, true, 4096) : -1;
}

// Only Linux's /sys and /proc
int xnu_open(const char *path, int, ...) {
    if (strncmp(path, "/proc/self/fd/", 14)) return -1;
    // Shared memory once more, for a task that may only read it: a handle without the right to write
    FileP f = fd_get(atoi(path + 14));
    if (!f || f->kind != File::Mem) return -1;
    auto r = std::make_shared<File>();
    r->kind = File::Mem;
    r->path = f->path;
    r->size = f->size;
    r->id = f->id;
    r->flags = 0;
    if (!DuplicateHandle(GetCurrentProcess(), f->section, GetCurrentProcess(), &r->section,
                         SECTION_QUERY | SECTION_MAP_READ, FALSE, 0))
        return -1;
    return fd_put(r, true, 4096);
}

i64 xnu_read(int, void *, u64) { return -1; }

i64 xnu_syscall(i64 nr, u64 a, u64 b, u64 c) { return linux_call((u32)nr, a, b, c); }

i64 xnu_getrandom(void *p, u64 n, u32) {
    return BCryptGenRandom(0, (PUCHAR)p, (ULONG)n, BCRYPT_USE_SYSTEM_PREFERRED_RNG) ? -1 : n;
}

int xnu_clock_gettime(int clock, i64 *ts) {
    u64 ns = clock_ns(clock);
    ts[0] = ns / 1000000000;
    ts[1] = ns % 1000000000;
    return 0;
}

int xnu_sysinfo(void *p) {
    u64 *s = (u64 *)p;
    memset(s, 0, 112);
    MEMORYSTATUSEX m = {sizeof m};
    GlobalMemoryStatusEx(&m);
    s[0] = clock_ns(1) / 1000000000;
    s[4] = m.ullTotalPhys;
    s[5] = m.ullAvailPhys;
    *(u32 *)((u8 *)s + 104) = 1;
    return 0;
}

i64 xnu_sysconf(int n) {
    return n == 30 ? PAGE : n == 83 || n == 84 ? GetActiveProcessorCount(ALL_PROCESSOR_GROUPS) : -1;
}

int xnu_get_nprocs() { return GetActiveProcessorCount(ALL_PROCESSOR_GROUPS); }

int xnu_get_nprocs_conf() { return xnu_get_nprocs(); }

char *xnu_getenv(const char *) { return nullptr; }

int xnu_vprintf(const char *f, va_list v) { return vfprintf(stderr, f, v); }

int xnu_printf(const char *f, ...) {
    va_list v;
    va_start(v, f);
    int r = vfprintf(stderr, f, v);
    va_end(v);
    return r;
}

int xnu_vsnprintf(char *b, size_t n, const char *f, va_list v) { return vsnprintf(b, n, f, v); }

int xnu_snprintf(char *b, size_t n, const char *f, ...) {
    va_list v;
    va_start(v, f);
    int r = vsnprintf(b, n, f, v);
    va_end(v);
    return r;
}

int xnu_puts(const char *s) { return fprintf(stderr, "%s\n", s); }

int xnu_putchar(int c) { return fputc(c, stderr); }

int xnu_fflush(void *) { return 0; }

void *xnu_stdout;

void *__memcpy_chk(void *d, const void *s, size_t n, size_t) { return memcpy(d, s, n); }

void *__memmove_chk(void *d, const void *s, size_t n, size_t) { return memmove(d, s, n); }

void _os_log_internal(void *, void *, int, const char *, ...) {}

// 0 free, 1 taken, 2 taken and others wait
void libsimple_lock_lock(libsimple_lock_t *l) {
    std::atomic_ref<u32> s(l->state);
    u32 was = 0;
    if (s.compare_exchange_strong(was, 1)) return;
    for (int i = 0; i < 200; i++) {
        was = 0;
        if (s.load() == 0 && s.compare_exchange_strong(was, 1)) return;
        _mm_pause();
    }
    while (s.exchange(2)) {
        u32 two = 2;
        WaitOnAddress(&l->state, &two, 4, INFINITE);
    }
}

void libsimple_lock_unlock(libsimple_lock_t *l) {
    if (std::atomic_ref(l->state).exchange(0) == 2) WakeByAddressSingle(&l->state);
}

bool libsimple_lock_try_lock(libsimple_lock_t *l) {
    u32 zero = 0;
    return std::atomic_ref(l->state).compare_exchange_strong(zero, 1);
}

void libsimple_once(libsimple_once_t *o, libsimple_once_callback f, void *c) {
    static SRWLOCK lock = SRWLOCK_INIT;
    if (std::atomic_ref(o->state).load() == 2) return;
    AcquireSRWLockExclusive(&lock);
    if (o->state != 2) {
        f(c);
        std::atomic_ref(o->state).store(2);
    }
    ReleaseSRWLockExclusive(&lock);
}

// Referenced by code that darlingserver never runs (its linker drops it; ours wants a definition).
void xnu_missing() {
    fprintf(stderr, "cider: kernel code called a function that does not exist here\n");
    xnu_abort();
}

u8 xnu_missing_data[4096];
}
#define NONE(name) __pragma(comment(linker, "/alternatename:" #name "=xnu_missing"))
#define NONE_DATA(name) __pragma(comment(linker, "/alternatename:" #name "=xnu_missing_data"))
NONE(PEGetUTCTimeOfDay)
NONE(PESetUTCTimeOfDay)
NONE(_pal_rtc_nanotime_store)
NONE(_rtc_nanotime_adjust)
NONE(_rtc_tsc_to_nanoseconds)
NONE(coalition_ledger_get_from_task)
NONE(commpage_set_nanotime)
NONE(commpage_set_timestamp)
NONE(commpage_update_boottime)
NONE(commpage_update_mach_continuous_time)
NONE(copyoutmap_atomic32)
NONE(kdp_lck_spin_is_acquired)
NONE(kernel_sysctlbyname)
NONE(ml_timer_evaluate)
NONE(not_in_kdp)
NONE(ntp_init)
NONE(ntp_update_second)
NONE(pmap_ledger_alloc_init)
NONE(sched_dualq_dispatch)
NONE(sched_timebase_init)
NONE(task_bsdtask_kill)
NONE(task_dyld_process_info_update_helper)
NONE(task_importance_reset)
NONE(task_violated_guard)
NONE(thread_block_reason)
NONE(thread_get_cpulimit)
NONE(thread_interrupt_level)
NONE(thread_set_cpulimit)
NONE(timer_call_cpu)
NONE(timer_resync_deadlines)
NONE_DATA(__dso_handle)
NONE_DATA(_os_log_default)
NONE_DATA(g_dyldinfo_mtx)
NONE_DATA(percpu_base)
NONE_DATA(percpu_slot_processor)
NONE_DATA(percpu_slot_sched_stats)
NONE_DATA(rtc_timer)
NONE_DATA(sched_stats_active)
NONE_DATA(section$end$__DATA$__percpu)
NONE_DATA(section$start$__DATA$__percpu)
NONE_DATA(tscFreq)
NONE_DATA(tsc_at_boot)
