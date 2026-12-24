// Video is drawn by WebKit's GPU process and shown by Safari's window: a CAContext there, a CALayerHost here.
// Darling's host finds the context's port by name, but launchd keeps the names an XPC service registers to itself.
// The other way round works, so Safari registers one port, and each service sends its context ports there.
#include "interpose.h"
#include <IOSurface/IOSurface.h>
#include <mach/mach.h>
#include <mach/notify.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <servers/bootstrap.h>
#include <stdlib.h>
#include <string.h>

#define PREFIX "org.darlinghq.QuartzCore.context."
static char mailbox[] = "safari-on-windows.layers";

struct letter {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port;
    char name[128];
};

static mach_port_t inbox;

static struct known {
    char name[128];
    mach_port_t port;
    struct known *next;
} *all;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static kern_return_t enter(mach_port_t space, name_t name, mach_port_t port) {
    kern_return_t r = bootstrap_register(space, name, port);
    mach_port_t to;
    if (r || !port || strncmp(name, PREFIX, sizeof PREFIX - 1) || !getenv("SOW_SERVICE") ||
        bootstrap_look_up(space, mailbox, &to))
        return r;
    struct letter l = {{MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND, 0) | MACH_MSGH_BITS_COMPLEX, sizeof l, to},
                       {1},
                       {port, 0, 0, MACH_MSG_TYPE_COPY_SEND, MACH_MSG_PORT_DESCRIPTOR}};
    strlcpy(l.name, name, sizeof l.name);
    if (mach_msg(&l.head, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof l, 0, 0, 1000, 0))
        mach_port_deallocate(mach_task_self(), to);
    return r;
}

static void openLetters(void) {
    struct {
        struct letter l;
        mach_msg_max_trailer_t t;
    } in;

    while (inbox && !mach_msg(&in.l.head, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof in, inbox, 0, 0)) {
        if (in.l.head.msgh_size != sizeof in.l || !(in.l.head.msgh_bits & MACH_MSGH_BITS_COMPLEX) ||
            in.l.body.msgh_descriptor_count != 1 || !MACH_PORT_VALID(in.l.port.name)) {
            mach_msg_destroy(&in.l.head);
            continue;
        }
        for (struct known **k = &all; *k;) { // forget contexts that are gone: their ports are dead names now
            mach_port_type_t t = 0;
            struct known *old = *k;
            if (!mach_port_type(mach_task_self(), old->port, &t) && t & MACH_PORT_TYPE_SEND) {
                k = &old->next;
                continue;
            }
            *k = old->next;
            mach_port_deallocate(mach_task_self(), old->port);
            free(old);
        }
        in.l.name[sizeof in.l.name - 1] = 0;
        struct known *n = calloc(1, sizeof *n);
        strlcpy(n->name, in.l.name, sizeof n->name);
        n->port = in.l.port.name;
        n->next = all;
        all = n;
    }
}

static kern_return_t find(mach_port_t space, const name_t name, mach_port_t *out) {
    kern_return_t r = bootstrap_look_up(space, name, out);
    if (!r || !inbox || strncmp(name, PREFIX, sizeof PREFIX - 1)) return r;
    pthread_mutex_lock(&lock);
    openLetters();
    for (struct known *k = all; k; k = k->next) {
        if (!strcmp(k->name, name) && !mach_port_mod_refs(mach_task_self(), k->port, MACH_PORT_RIGHT_SEND, 1)) {
            *out = k->port;
            r = 0;
            break;
        }
    }
    pthread_mutex_unlock(&lock);
    return r;
}

// A host wants to hear when its context ends. When a page hides its film and shows it again, a second host asks for
// the same context: the kernel puts its request in the place of the first one's, but if that host is gone already it
// still says "invalid capability", and the film stayed away. Asked again it hands back the request it just took, and
// all is well.
static kern_return_t hear(ipc_space_t space, mach_port_name_t name, mach_msg_id_t id, mach_port_mscount_t sync,
                          mach_port_t to, mach_msg_type_name_t as, mach_port_t *before) {
    kern_return_t r = mach_port_request_notification(space, name, id, sync, to, as, before);
    return r == KERN_INVALID_CAPABILITY && id == MACH_NOTIFY_DEAD_NAME && as == MACH_MSG_TYPE_MAKE_SEND_ONCE
               ? mach_port_request_notification(space, name, id, sync, to, as, before)
               : r;
}

INTERPOSE(hear, mach_port_request_notification);

// The context ends each frame with a write lock of its surface, to get the picture into memory. Where the driver
// cannot share that memory (WSL), OpenGL copies the picture at the lock, but only if nobody wrote the surface since
// its last copy, and the write lock itself counts as writing: the second frame never arrives. A lock for reading
// copies too, and the copy already moves the surface's seed on.
static __thread int rendering;
static void (*render)(id, SEL);

static void renderFrame(id self, SEL _cmd) {
    rendering++;
    render(self, _cmd);
    rendering--;
}

static kern_return_t lockSurface(IOSurfaceRef s, IOSurfaceLockOptions o, uint32_t *seed) {
    if (!rendering || o) return IOSurfaceLock(s, o, seed);
    uint32_t before = IOSurfaceGetSeed(s);
    kern_return_t r = IOSurfaceLock(s, kIOSurfaceLockReadOnly, seed);
    if (r) return r;
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
    // Nothing was copied, but the host must look again
    if (IOSurfaceGetSeed(s) == before) {
        r = IOSurfaceLock(s, 0, seed);
        if (r) return r;
        IOSurfaceUnlock(s, 0, NULL);
    }
    return IOSurfaceLock(s, kIOSurfaceLockReadOnly, seed);
}

static kern_return_t unlockSurface(IOSurfaceRef s, IOSurfaceLockOptions o, uint32_t *seed) {
    return IOSurfaceUnlock(s, rendering && !o ? kIOSurfaceLockReadOnly : o, seed);
}

INTERPOSE(lockSurface, IOSurfaceLock);

INTERPOSE(unlockSurface, IOSurfaceUnlock);

INTERPOSE(enter, bootstrap_register);
INTERPOSE(find, bootstrap_look_up);

__attribute__((constructor)) static void start(void) {
    Method m = class_getInstanceMethod(objc_getClass("CARemoteLayerContext"), sel_getUid("render"));
    if (m) render = (void *)method_setImplementation(m, (IMP)renderFrame);
    if (getenv("SOW_SERVICE") || !strstr(getprogname(), "Safari") ||
        mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &inbox))
        return;
    mach_port_insert_right(mach_task_self(), inbox, inbox, MACH_MSG_TYPE_MAKE_SEND);
    mach_port_limits_t many = {MACH_PORT_QLIMIT_MAX};
    mach_port_set_attributes(mach_task_self(), inbox, MACH_PORT_LIMITS_INFO, (mach_port_info_t)&many,
                             MACH_PORT_LIMITS_INFO_COUNT);
    bootstrap_register(bootstrap_port, mailbox, inbox);
}
