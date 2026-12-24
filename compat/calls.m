// Debug aid: SOW_CALLS=1 logs selected C calls that Safari makes, with their results. Some are corrected on the way.
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <notify.h>
#include <stdlib.h>

static int on(void) {
    static int v = -1;
    if (v < 0) v = getenv("SOW_CALLS") != NULL;
    return v;
}

static const char *who(void *a) {
    static __thread char b[300];
    Dl_info i;
    if (!dladdr(a, &i)) return "?";
    const char *f = strrchr(i.dli_fname, '/');
    snprintf(b, sizeof b, "%s %s", f ? f + 1 : "", i.dli_sname ?: "?");
    return b;
}

#define LOG(f, ...)                                                                                          \
    do {                                                                                                     \
        if (on()) fprintf(stderr, "[call] " f "  from %s\n", __VA_ARGS__, who(__builtin_return_address(0))); \
    } while (0)

static dispatch_queue_t my_create(const char *l, dispatch_queue_attr_t a) {
    dispatch_queue_t q = dispatch_queue_create(l, a);
    LOG("dispatch_queue_create(%s, %p) = %p", l, (void *)a, (void *)q);
    return q;
}

extern dispatch_queue_t create_wt(const char *, dispatch_queue_attr_t,
                                  dispatch_queue_t) __asm__("_dispatch_queue_create_with_target$V2");

static dispatch_queue_t my_create_wt(const char *l, dispatch_queue_attr_t a, dispatch_queue_t t) {
    dispatch_queue_t q = create_wt(l, a, t);
    LOG("dispatch_queue_create_with_target(%s, %p, %p) = %p", l, (void *)a, (void *)t, (void *)q);
    return q;
}

static void my_sync(dispatch_queue_t q, dispatch_block_t b) {
    if (!q) LOG("dispatch_sync(NULL)%s", "");
    dispatch_sync(q, b);
}

static uint32_t my_notify(const char *n, int *t, dispatch_queue_t q, notify_handler_t h) {
    uint32_t r = notify_register_dispatch(n, t, q, h);
    LOG("notify_register_dispatch(%s, queue %p) = %u", n, (void *)q, r);
    return r;
}

extern void SOWDisableUnsupported(void);
extern void SOWMediaOpened(const char *);

static void *my_dlopen(const char *p, int m) {
    void *r = dlopen(p, m);
    if (r) SOWMediaOpened(p);
    // WebKit stops without it; stubs/soft.m
    if (!r && p && (strstr(p, "/libFontRegistry.dylib") || strstr(p, "networkextension.dylib")))
        r = dlopen("/usr/local/lib/libsafari_soft.dylib", m);
    if (r) SOWDisableUnsupported();
    if (!r) LOG("dlopen(%s) failed", p);
    return r;
}

INTERPOSE(my_create, dispatch_queue_create);
INTERPOSE(my_create_wt, create_wt);
INTERPOSE(my_sync, dispatch_sync);
INTERPOSE(my_notify, notify_register_dispatch);
INTERPOSE(my_dlopen, dlopen);

static CFIndex my_getbytes(CFStringRef s, CFRange r, CFStringEncoding e, UInt8 lb, Boolean x, UInt8 *b, CFIndex m,
                           CFIndex *u) {
    LOG("CFStringGetBytes(length %ld, range %ld+%ld, encoding %#x, max %ld)", (long)CFStringGetLength(s),
        (long)r.location, (long)r.length, (unsigned)e, (long)m);
    return CFStringGetBytes(s, r, e, lb, x, b, m, u);
}

INTERPOSE(my_getbytes, CFStringGetBytes);
extern int sqlite3_open_v2(const char *, void **, int, const char *), sqlite3_system_errno(void *);

static int my_open_v2(const char *path, void **db, int flags, const char *vfs) {
    if (path && !strncmp(path, "file:", 5)) flags |= 0x40; // Apple's SQLite accepts a URL without SQLITE_OPEN_URI
    int r = sqlite3_open_v2(path, db, flags, vfs);
    LOG("sqlite3_open_v2(%s, flags %#x, vfs %s) = %d, errno %d", path, flags, vfs ?: "default", r,
        r && db && *db ? sqlite3_system_errno(*db) : 0);
    return r;
}

INTERPOSE(my_open_v2, sqlite3_open_v2);
