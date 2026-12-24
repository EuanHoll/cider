// Each new part of a page reaches Safari as shared memory, of which WebKit makes a copy before it is shown
// (CGDataProviderCreateWithCopyOfData). On a Mac that only shares the pages. Darling copies into memory that is new
// each time, several MB on the main thread, and most of the time goes to the system for that memory: scrolling stood
// still for 50 ms and more. So the memory is used again, and several processors copy.
#include "interpose.h"
#import <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
extern CGDataProviderRef CGDataProviderCreateWithCopyOfData(const void *data, size_t size);

enum { SMALL = 128 << 10, PART = 512 << 10, KEEP = 96 << 20, COUNT = 64 };

static struct {
    void *at;
    size_t size;
    uint64_t since;
} spare[COUNT];

static size_t kept;
static BOOL sweeping;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static uint64_t second(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / NSEC_PER_SEC; }

static void drop(void *at, size_t size) { vm_deallocate(mach_task_self(), (vm_address_t)at, size); }

// What nobody wanted for 5 seconds goes back
static void sweep(void *none) {
    void *old[COUNT];
    size_t size[COUNT];
    int n = 0, left = 0;
    uint64_t now = second();
    pthread_mutex_lock(&lock);
    for (int i = 0; i < COUNT; i++) {
        if (spare[i].at) {
            if (now - spare[i].since < 5) {
                left++;
            } else {
                old[n] = spare[i].at;
                size[n++] = spare[i].size;
                kept -= spare[i].size;
                spare[i].at = NULL;
            }
        }
    }
    sweeping = left > 0;
    pthread_mutex_unlock(&lock);
    for (int i = 0; i < n; i++)
        drop(old[i], size[i]);
    if (left) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                         dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), NULL, sweep);
    }
}

static size_t whole(size_t size) {
    size_t unit = size > 4 << 20 ? 1 << 20 : 128 << 10;
    return (size + unit - 1) & ~(unit - 1);
}

static void *take(size_t size) {
    void *r = NULL;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < COUNT && !r; i++) {
        if (spare[i].at && spare[i].size == size) {
            r = spare[i].at;
            spare[i].at = NULL;
            kept -= size;
        }
    }
    pthread_mutex_unlock(&lock);
    vm_address_t a = 0;
    return r ?: vm_allocate(mach_task_self(), &a, size, VM_FLAGS_ANYWHERE) ? NULL : (void *)a;
}

static void give(void *info, const void *at, size_t used) {
    size_t size = whole(used);
    BOOL start = NO;
    pthread_mutex_lock(&lock);
    if (kept + size <= KEEP) {
        for (int i = 0; i < COUNT; i++) {
            if (!spare[i].at) {
                spare[i].at = (void *)at;
                spare[i].size = size;
                spare[i].since = second();
                kept += size;
                at = NULL;
                if (!sweeping) start = sweeping = YES;
                break;
            }
        }
    }
    pthread_mutex_unlock(&lock);
    if (at) drop((void *)at, size);
    if (start) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                         dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), NULL, sweep);
    }
}

static CGDataProviderRef copyOf(const void *data, size_t size) {
    void *to;
    if (!data || size < SMALL || !(to = take(whole(size)))) return CGDataProviderCreateWithCopyOfData(data, size);
    size_t parts = MIN(4, size / PART);
    if (parts < 2) {
        memcpy(to, data, size);
    } else {
        dispatch_apply(parts, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
            size_t a = size * i / parts & ~(size_t)63, b = i + 1 == parts ? size : size * (i + 1) / parts & ~(size_t)63;
            memcpy((char *)to + a, (const char *)data + a, b - a);
        });
    }
    CGDataProviderRef r = CGDataProviderCreateWithData(NULL, to, size, give);
    if (!r) give(NULL, to, size);
    return r;
}

INTERPOSE(copyOf, CGDataProviderCreateWithCopyOfData);
