// Finds views and layers that outlive their use: scripts/build-tests.sh ../tools/live.m makes liblive.dylib (see
// big.c). LIVE=1 prints every 15 s, by class, how many exist that are in no window; LIVE_OF=Class also shows who
// retained the oldest of that class, LIVE_PATH=Class which objects point to it, and to those, and so on ([live] in
// the log).
#import <Foundation/Foundation.h>
#include <execinfo.h>
#include <objc/runtime.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static CFMutableDictionaryRef born;
static Class of;
static id (*old_view)(id, SEL, CGRect), (*old_layer)(id, SEL), (*old_retain)(id, SEL);
static void (*old_gone)(id, SEL), (*old_layer_gone)(id, SEL), (*old_release)(id, SEL);
#define MANY 3000

static struct {
    id who;
    int up;
    void *at[14];
    int depth;
} moves[MANY];

static int moved;

static void live(id o) {
    if (!o) return;
    pthread_mutex_lock(&lock);
    CFDictionarySetValue(born, o, (void *)time(0));
    pthread_mutex_unlock(&lock);
}

static void gone(id o) {
    pthread_mutex_lock(&lock);
    CFDictionaryRemoveValue(born, o);
    if (moved) {
        for (int i = 0; i < MANY; i++)
            if (moves[i].who == o) moves[i].who = 0;
    }
    pthread_mutex_unlock(&lock);
}

static id view(id o, SEL s, CGRect r) {
    o = old_view(o, s, r);
    live(o);
    return o;
}

static id layer(id o, SEL s) {
    o = old_layer(o, s);
    live(o);
    return o;
}

static void view_gone(id o, SEL s) {
    gone(o);
    old_gone(o, s);
}

static void layer_gone(id o, SEL s) {
    gone(o);
    old_layer_gone(o, s);
}

static BOOL is(id o) {
    Class c = object_getClass(o);
    return c == of || (class_getSuperclass(c) == of && !strncmp(class_getName(c), "NSKVONotifying_", 15));
}

static void move(id o, int up) {
    if (!is(o)) return;
    void *at[14];
    int d = backtrace(at, 14);
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MANY; i++) {
        if (!moves[i].who) {
            moved = 1;
            moves[i].who = o;
            moves[i].up = up;
            moves[i].depth = d;
            memcpy(moves[i].at, at, sizeof at);
            break;
        }
    }
    pthread_mutex_unlock(&lock);
}

static id retain(id o, SEL s) {
    move(o, 1);
    return old_retain(o, s);
}

static void release(id o, SEL s) {
    move(o, -1);
    old_release(o, s);
}

@interface NSObject (Live)
- (id)window;
- (id)superview;
- (id)superlayer;
- (id)delegate;
@end

// ---- who points to an object ----
static struct {
    uintptr_t at;
    size_t size;
} *blocks;

static long n_blocks;

enum { MOST = 6000000 };

static kern_return_t peek(task_t t, vm_address_t a, vm_size_t n, void **p) {
    *p = (void *)a;
    return 0;
}

static void found(task_t t, void *c, unsigned type, vm_range_t *r, unsigned n) {
    for (unsigned i = 0; i < n && n_blocks < MOST; i++)
        if (r[i].size >= 16) blocks[n_blocks].at = r[i].address, blocks[n_blocks++].size = r[i].size;
}

static int by_place(const void *a, const void *b) {
    uintptr_t x = *(uintptr_t *)a, y = *(uintptr_t *)b;
    return x < y ? -1 : x > y;
}

static CFSetRef classes(void) {
    int n = objc_getClassList(0, 0);
    Class *c = malloc(n * 8);
    n = objc_getClassList(c, n);
    CFSetRef s = CFSetCreate(0, (const void **)c, n, 0);
    free(c);
    return s;
}

static Class class_at(uintptr_t a, CFSetRef all) {
    uintptr_t isa = *(uintptr_t *)a & 0x7ffffffffff8ull;
    if (isa < 0x100000000) return 0;
    if (CFSetContainsValue(all, (void *)isa)) return (Class)isa;
    return 0;
}

static const char *slot(Class c, size_t off) {
    for (; c; c = class_getSuperclass(c)) {
        unsigned n;
        Ivar *v = class_copyIvarList(c, &n);
        const char *best = 0;
        ptrdiff_t at = -1;
        for (unsigned i = 0; i < n; i++) {
            if (ivar_getOffset(v[i]) <= (ptrdiff_t)off && ivar_getOffset(v[i]) > at) {
                at = ivar_getOffset(v[i]);
                best = ivar_getName(v[i]);
            }
        }
        free(v);
        if (best) return best;
    }
    return "?";
}

// By the class's own account; "" where it has none (not ARC)
static const char *held(Class c, size_t off) {
    for (; c; c = class_getSuperclass(c)) {
        long from = class_getInstanceSize(class_getSuperclass(c)) / 8;
        if ((long)off / 8 < from) continue;
        if (!class_getIvarLayout(c) && !class_getWeakIvarLayout(c)) return "";
        for (int weak = 0; weak < 2; weak++) {
            const uint8_t *l = weak ? class_getWeakIvarLayout(c) : class_getIvarLayout(c);
            long at = from;
            for (; l && *l; l++) {
                at += *l >> 4;
                if ((long)off / 8 >= at && (long)off / 8 < at + (*l & 15)) return weak ? "~weak" : "!strong";
                at += *l & 15;
            }
        }
        return "~unsafe";
    }
    return "";
}

static void path(id goal) {
    if (!blocks) blocks = mmap(0, MOST * 16ul, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    n_blocks = 0;
    vm_address_t *z;
    unsigned nz;
    malloc_get_all_zones(0, peek, &z, &nz);
    for (unsigned i = 0; i < nz; i++) {
        malloc_zone_t *q = (malloc_zone_t *)z[i];
        fprintf(stderr, "[live] zone %s at %ld\n", q->zone_name ?: "?", n_blocks);
        if (q->introspect && q->introspect->enumerator)
            q->introspect->enumerator(mach_task_self(), 0, 1, z[i], peek, found);
    }
    fprintf(stderr, "[live] sorting %ld\n", n_blocks);
    qsort(blocks, n_blocks, 16, by_place);
    CFSetRef all = classes();
    fprintf(stderr, "[live] %u zones, %ld blocks of memory; who points to %s %p:\n", nz, n_blocks,
            class_getName(object_getClass(goal)), goal);
    fprintf(stderr, "[live] classes %ld\n", (long)CFSetGetCount(all));
    CFMutableDictionaryRef seen = CFDictionaryCreateMutable(0, 0, 0, 0);
    static uintptr_t now[3000];
    int k = 1;
    now[0] = (uintptr_t)goal;
    CFDictionarySetValue(seen, goal, goal);
    for (int depth = 1; depth < 9 && k; depth++) {
        CFMutableDictionaryRef want = CFDictionaryCreateMutable(0, 0, 0, 0);
        for (int i = 0; i < k; i++)
            CFDictionarySetValue(want, (void *)now[i], (void *)now[i]);
        int next = 0;
        static uintptr_t to[3000];
        for (long b = 0; b < n_blocks; b++) {
            if (blocks[b].size > 1 << 20) continue;
            uintptr_t *q = (uintptr_t *)blocks[b].at;
            for (size_t i = 0; i < blocks[b].size / 8; i++) {
                uintptr_t v = q[i];
                if (v < 0x100000000 || v & 15 || !CFDictionaryContainsKey(want, (void *)v) || v == (uintptr_t)q)
                    continue;
                BOOL old = CFDictionaryContainsKey(seen, q);
                Class c = class_at((uintptr_t)q, all), t = class_at(v, all);
                fprintf(stderr, "[live] %d %p %s.%s%s +%zu (%zu) -> %p %s #%lu\n", depth, (void *)q,
                        c ? class_getName(c) : "memory", c ? slot(c, i * 8) : "", c ? held(c, i * 8) : "", i * 8,
                        blocks[b].size, (void *)v, t ? class_getName(t) : "memory",
                        t && class_respondsToSelector(t, @selector(retainCount)) ? (unsigned long)[(id)v retainCount]
                                                                                 : 0);
                if (!old) CFDictionarySetValue(seen, q, q);
                if (!old && next < 3000) to[next++] = (uintptr_t)q;
            }
        }
        fprintf(stderr, "[live] depth %d: %d\n", depth, next);
        k = next;
        memcpy(now, to, sizeof to);
        CFRelease(want);
    }
    CFRelease(seen);
    CFRelease(all);
}

static void tell(void) {
    pthread_mutex_lock(&lock);
    CFIndex n = CFDictionaryGetCount(born);
    id *o = malloc(n * 8);
    long *t = malloc(n * 8);
    CFDictionaryGetKeysAndValues(born, (const void **)o, (const void **)t);
    pthread_mutex_unlock(&lock);
    NSCountedSet *c = [NSCountedSet set];
    Class V = objc_getClass("NSView");
    id oldest = nil;
    long when = 0;
    int loose = 0;
    for (CFIndex i = 0; i < n; i++) { // on the main thread, where these are made and freed
        BOOL v = [o[i] isKindOfClass:V];
        if (v ? [o[i] window] != nil : ({
                id l = o[i];
                while ([l superlayer])
                    l = [l superlayer];
                id d = [l delegate];
                [d isKindOfClass:V] && [d window];
            }))
            continue;
        id top = o[i];
        if (v) {
            while ([top superview])
                top = [top superview];
        }
        loose++;
        if (top == o[i] && v)
            [c addObject:[@"top " stringByAppendingString:NSStringFromClass(object_getClass(o[i]))]];
        else if (v)
            [c addObject:NSStringFromClass(object_getClass(o[i]))];
        if (of && is(o[i]) && (!oldest || t[i] < when)) {
            oldest = o[i];
            when = t[i];
        }
    }
    fprintf(stderr, "[live] %ld views and layers, %d in no window\n", (long)n, loose);
    for (NSString *s in [c.allObjects sortedArrayUsingComparator:^(id a, id b) {
             return [@([c countForObject:b]) compare:@([c countForObject:a])];
         }]) {
        if ([c countForObject:s] > 1)
            fprintf(stderr, "[live]   %4lu %s\n", (unsigned long)[c countForObject:s], s.UTF8String);
    }
    if (oldest) {
        fprintf(stderr, "[live] the oldest %s is %ld s old, retain count %lu\n", class_getName(of), time(0) - when,
                (unsigned long)[oldest retainCount]);
        // A function that retains and releases it as often is of no interest
        NSMutableDictionary *sum = [NSMutableDictionary dictionary];
        for (int i = 0; i < MANY; i++) {
            if (moves[i].who == oldest) {
                char **s = backtrace_symbols(moves[i].at, moves[i].depth);
                NSMutableString *k = [NSMutableString string];
                for (int f = 2, n = 0; f < moves[i].depth && n < 5; f++) {
                    char *q = strlen(s[f]) > 59 ? s[f] + 59 : s[f], *e = strstr(q, " + ");
                    if (e) *e = 0;
                    if (strstr(q, "CFRelease") || strstr(q, "CFRetain") || strstr(q, "objc_")) continue;
                    [k appendFormat:@" < %s", q];
                    n++;
                }
                sum[k] = @([sum[k] intValue] + moves[i].up);
                free(s);
            }
        }
        for (NSString *k in sum)
            if ([sum[k] intValue]) fprintf(stderr, "[live]  %+d%s\n", [sum[k] intValue], k.UTF8String);
    }
    static int rounds;
    if (oldest && getenv("LIVE_PATH") && ++rounds == 2) path(oldest);
    free(o);
    free(t);
}

static void put(Class c, SEL s, IMP mine, void *old) {
    Method m = class_getInstanceMethod(c, s);
    *(IMP *)old = method_getImplementation(m);
    if (!class_addMethod(c, s, mine, method_getTypeEncoding(m))) method_setImplementation(m, mine);
}

static void *begin(void *_) {
    Class V, L;
    while (!(V = objc_getClass("NSView")) || !(L = objc_getClass("CALayer")))
        usleep(1000);
    born = CFDictionaryCreateMutable(0, 0, 0, 0);
    put(V, @selector(initWithFrame:), (IMP)view, &old_view);
    put(V, @selector(dealloc), (IMP)view_gone, &old_gone);
    put(L, @selector(init), (IMP)layer, &old_layer);
    put(L, @selector(dealloc), (IMP)layer_gone, &old_layer_gone);
    const char *e = getenv("LIVE_OF") ?: getenv("LIVE_PATH");
    while (e && !(of = objc_getClass(e)))
        usleep(1000);
    if (getenv("LIVE_OF")) {
        put(of, @selector(retain), (IMP)retain, &old_retain);
        put(of, @selector(release), (IMP)release, &old_release);
    }
    for (;;) {
        sleep(15);
        dispatch_async(dispatch_get_main_queue(), ^{ tell(); });
    }
}

// LIVE_ASK=text,method,method...: what a text answers
static void *ask(void *_) {
    sleep(8);
    char *n = strtok(getenv("LIVE_ASK"), ",");
    NSString *t = @(n);
    while ((n = strtok(0, ","))) {
        SEL s = sel_registerName(n);
        fprintf(stderr, "[live] %s %s = %s\n", t.UTF8String, n,
                [t respondsToSelector:s] ? [[[t performSelector:s] description] UTF8String] : "no such method");
    }
    return 0;
}

// LIVE_METHODS=Class,Class: what they can do
static void *methods(void *names) {
    sleep(8);
    for (char *n = strtok(names, ","); n; n = strtok(0, ",")) {
        for (int meta = 0; meta < 2; meta++) {
            Class c = objc_getClass(n);
            if (!c) continue;
            unsigned k;
            Method *m = class_copyMethodList(meta ? object_getClass(c) : c, &k);
            for (unsigned i = 0; i < k; i++) {
                fprintf(stderr, "[live] %c[%s %s] %s\n", "-+"[meta], n, sel_getName(method_getName(m[i])),
                        method_getTypeEncoding(m[i]));
            }
            if (meta) continue;
            Ivar *v = class_copyIvarList(c, &k);
            for (unsigned i = 0; i < k; i++) {
                fprintf(stderr, "[live] ivar %s +%ld %s\n", ivar_getName(v[i]), (long)ivar_getOffset(v[i]),
                        ivar_getTypeEncoding(v[i]));
            }
            for (int weak = 0; weak < 2; weak++) {
                const uint8_t *l = weak ? class_getWeakIvarLayout(c) : class_getIvarLayout(c);
                fprintf(stderr, "[live] %s:", weak ? "weak" : "strong");
                for (long at = class_getInstanceSize(class_getSuperclass(c)) / 8; l && *l; l++) {
                    at += *l >> 4;
                    for (int j = 0; j < (*l & 15); j++)
                        fprintf(stderr, " +%ld", 8 * at++);
                }
                fprintf(stderr, "\n");
            }
        }
    }
    return 0;
}

__attribute__((constructor)) static void start(void) {
    if (getenv("LIVE_ASK")) {
        pthread_t t;
        pthread_create(&t, 0, ask, 0);
    }
    if (getenv("LIVE_METHODS")) {
        pthread_t t;
        pthread_create(&t, 0, methods, strdup(getenv("LIVE_METHODS")));
    }
    if (getenv("LIVE")) {
        pthread_t t;
        pthread_create(&t, 0, begin, 0);
    }
}
