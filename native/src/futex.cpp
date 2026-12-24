// futex(): the waiting that pthread's locks are made of.
#include "threads_state.h"

static struct Bucket {
    Lock lock;
    Thread *first = nullptr;
} futexes[256];

static Bucket &bucket(u64 addr) { return futexes[(addr >> 2) * 0x9E3779B97F4A7C15ull >> 56]; }

// Called with the bucket locked
static bool futex_remove(Bucket &b, Thread *t) {
    for (Thread **p = &b.first; *p; p = &(*p)->futex_next) {
        if (*p == t) {
            *p = t->futex_next;
            t->futex_addr = 0;
            return true;
        }
    }
    return false;
}

static i64 futex_wait(Thread *t, u64 addr, u32 val, i64 deadline, u32 bits) {
    Bucket &b = bucket(addr);
    AcquireSRWLockExclusive(&b.lock);
    if (*(volatile u32 *)addr != val) {
        ReleaseSRWLockExclusive(&b.lock);
        return -E_AGAIN;
    }
    t->futex_addr = addr;
    t->futex_bits = bits;
    t->futex_next = nullptr;
    // first come, first woken
    Thread **p = &b.first;
    while (*p)
        p = &(*p)->futex_next;
    *p = t;
    ReleaseSRWLockExclusive(&b.lock);
    for (;;) {
        i64 left = deadline < 0 ? -1 : std::max<i64>(0, deadline - (i64)clock_ns(1));
        bool woken = wait_wake(t, left);
        Bucket &now = bucket(std::atomic_ref(t->futex_addr).load() ? t->futex_addr : addr); // may have been requeued
        AcquireSRWLockExclusive(&now.lock);
        i64 r = 1;
        if (!t->futex_addr) {
            r = 0;
        } else if (interrupted(t)) {
            futex_remove(now, t);
            r = -E_INTR;
        } else if (!woken && deadline >= 0) {
            futex_remove(now, t);
            r = -E_TIMEDOUT;
        }
        ReleaseSRWLockExclusive(&now.lock);
        if (r <= 0) return r;
    }
}

static int futex_wake(u64 addr, int n, u32 bits) {
    Bucket &b = bucket(addr);
    int woken = 0;
    AcquireSRWLockExclusive(&b.lock);
    for (Thread **p = &b.first; *p && woken < n;) {
        Thread *t = *p;
        if (t->futex_addr != addr || !(t->futex_bits & bits)) {
            p = &t->futex_next;
            continue;
        }
        *p = t->futex_next;
        HANDLE w = t->wake;
        t->futex_addr = 0;
        SetEvent(w);
        woken++;
    }
    ReleaseSRWLockExclusive(&b.lock);
    return woken;
}

enum {
    FUTEX_WAIT = 0,
    FUTEX_WAKE = 1,
    FUTEX_REQUEUE = 3,
    FUTEX_CMP_REQUEUE = 4,
    FUTEX_WAKE_OP = 5,
    FUTEX_WAIT_BITS = 9,
    FUTEX_WAKE_BITS = 10,
    FUTEX_REALTIME = 0x100
};

i64 futex(Thread *t, const u64 *a) {
    int op = (int)a[1] & 0x7f;
    bool realtime = a[1] & FUTEX_REALTIME;
    auto deadline = [&](bool absolute) -> i64 {
        if (!a[3]) return -1;
        i64 *ts = (i64 *)a[3], ns = ts[0] * 1000000000 + ts[1];
        return absolute ? ns - (realtime ? (i64)realtime_offset : 0) : (i64)clock_ns(1) + ns;
    };
    switch (op) {
    case FUTEX_WAIT: return futex_wait(t, a[0], (u32)a[2], deadline(false), ~0u);
    case FUTEX_WAIT_BITS: return futex_wait(t, a[0], (u32)a[2], deadline(true), (u32)a[5]);
    case FUTEX_WAKE: return futex_wake(a[0], (int)a[2], ~0u);
    case FUTEX_WAKE_BITS: return futex_wake(a[0], (int)a[2], (u32)a[5]);
    case FUTEX_REQUEUE:
    case FUTEX_CMP_REQUEUE: { // waking all is allowed, they check again
        if (op == FUTEX_CMP_REQUEUE && *(volatile u32 *)a[0] != (u32)a[5]) return -E_AGAIN;
        return futex_wake(a[0], INT_MAX, ~0u);
    }
    case FUTEX_WAKE_OP: { // change a word, wake at one address, and if the old word compares so, at the other
        u32 o = (u32)a[5];
        std::atomic_ref<u32> v(*(u32 *)a[4]);
        u32 arg = o >> 12 & 0xfff, cmp = o & 0xfff, old = v.load(), n;
        if (o >> 31) arg = 1u << arg;
        do {
            switch (o >> 28 & 7) {
            case 0: n = arg; break;
            case 1: n = old + arg; break;
            case 2: n = old | arg; break;
            case 3: n = old & ~arg; break;
            default: n = old ^ arg;
            }
        } while (!v.compare_exchange_weak(old, n));
        int r = futex_wake(a[0], (int)a[2], ~0u);
        bool c = false;
        switch (o >> 24 & 15) {
        case 0: c = old == cmp; break;
        case 1: c = old != cmp; break;
        case 2: c = (int)old < (int)cmp; break;
        case 3: c = (int)old <= (int)cmp; break;
        case 4: c = (int)old > (int)cmp; break;
        case 5: c = (int)old >= (int)cmp;
        }
        return c ? r + futex_wake(a[4], (int)a[3], ~0u) : r;
    }
    }
    return -E_NOSYS;
}
