// Debug aid: SOW_PROFILE=20,10 looks at the main thread every 2 ms from second 20 on, for 10 seconds, and prints
// where it was: (a helper process: a file /usr/local/lib/profile with "com.apple.WebKit.WebContent 20,10"; see
// /private/tmp/service-*.log) a tree of calls with the share of the time that each took (from 2 % on). Only names
// from the Objective-C runtime and from exports.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <signal.h>

#define DEEP 200

enum { MOST = 20000 };

static struct {
    int n;
    void *at[DEEP];
} *looks;

static volatile int count, on;

static void look(int s, siginfo_t *i, void *c) {
    int e = errno;
    if (on && count < MOST) {
        looks[count].n = backtrace(looks[count].at, DEEP);
        count++;
    }
    errno = e;
}

static struct Method_ {
    uintptr_t at;
    Class c;
    SEL s;
    BOOL meta;
} *methods;

static size_t have;

static int byAddress(const void *a, const void *b) {
    uintptr_t x = *(uintptr_t *)a, y = *(uintptr_t *)b;
    return x < y ? -1 : x > y;
}

static void collect(void) {
    unsigned n = 0;
    Class *all = objc_copyClassList(&n);
    size_t room = 0;
    for (unsigned i = 0; i < n * 2; i++) {
        Class c = i & 1 ? object_getClass((id)all[i / 2]) : all[i / 2];
        unsigned m = 0;
        Method *l = class_copyMethodList(c, &m);
        if (have + m > room) methods = realloc(methods, (room = (have + m) * 2) * sizeof *methods);
        for (unsigned k = 0; k < m; k++) {
            methods[have++] =
                (struct Method_){(uintptr_t)method_getImplementation(l[k]), all[i / 2], method_getName(l[k]), i & 1};
        }
        free(l);
    }
    qsort(methods, have, sizeof *methods, byAddress);
}

static NSString *name(uintptr_t a) {
    size_t lo = 0, hi = have;
    while (lo < hi) {
        size_t m = (lo + hi) / 2;
        if (methods[m].at <= a)
            lo = m + 1;
        else
            hi = m;
    }
    struct Method_ *m = lo ? methods + lo - 1 : NULL;
    Dl_info d = {0};
    BOOL known = dladdr((void *)a, &d) != 0;
    const char *image = d.dli_fname ? strrchr(d.dli_fname, '/') : NULL;
    image = image ? image + 1 : "?";
    if (m && known && m->at >= (uintptr_t)d.dli_fbase && (!d.dli_saddr || m->at >= (uintptr_t)d.dli_saddr)) {
        return [NSString
            stringWithFormat:@"%c[%s %s] %s", m->meta ? '+' : '-', class_getName(m->c), sel_getName(m->s), image];
    }
    return d.dli_sname ? [NSString stringWithFormat:@"%s %s", d.dli_sname, image]
                       : [NSString stringWithFormat:@"+0x%lx %s", (long)(a - (uintptr_t)d.dli_fbase), image];
}

@interface SOWNode : NSObject {
@public
    int n, own;
    NSMutableDictionary *under;
}
@end

@implementation SOWNode
@end

static void show(SOWNode *n, int depth, int all) {
    for (NSString *k in [n->under keysSortedByValueUsingComparator:^(SOWNode *a, SOWNode *b) {
             return a->n > b->n ? NSOrderedAscending : a->n < b->n ? NSOrderedDescending : NSOrderedSame;
         }]) {
        SOWNode *u = n->under[k];
        if (u->n * 50 < all) break;
        // A chain of calls without a branch is one line
        SOWNode *only = u;
        int skipped = 0;
        NSString *last = k;
        while (only->under.count == 1 && [only->under.allValues[0] n] == only->n) {
            last = only->under.allKeys[0];
            only = only->under[last];
            skipped++;
        }
        fprintf(stderr, "[profile] %3d%% %*s%s\n", u->n * 100 / all, depth, "", k.UTF8String);
        if (skipped) fprintf(stderr, "[profile]      %*s... %d ... %s\n", depth, "", skipped, last.UTF8String);
        show(only, depth + 1, all);
    }
}

@interface SOWNode (Count)
- (int)n;
@end

@implementation SOWNode (Count)

- (int)n {
    return n;
}

@end

static char when[32];

static void *run(void *main_) {
    @autoreleasepool {
        int from = 20, length = 10;
        sscanf(when, "%d,%d", &from, &length);
        sleep(from);
        fprintf(stderr, "[profile] begins\n");
        on = 1;
        for (int i = 0; i < length * 500 && count < MOST; i++) {
            pthread_kill((pthread_t)main_, SIGPROF);
            usleep(2000);
        }
        on = 0;
        usleep(20000);
        collect();
        SOWNode *top = [[SOWNode alloc] init];
        NSMutableDictionary *self_ = [NSMutableDictionary dictionary], *names = [NSMutableDictionary dictionary];
        int busy = 0;
        for (int i = 0; i < count; i++) {
            @autoreleasepool {
                NSMutableArray *f = [NSMutableArray array];
                for (int k = 2; k < looks[i].n; k++) {
                    NSNumber *a = @((uintptr_t)looks[i].at[k]);
                    NSString *s = names[a];
                    if (!s) names[a] = s = name(a.unsignedLongValue);
                    if ([s hasPrefix:@"sigexc"] || [s hasPrefix:@"_sigtramp"] || [s hasPrefix:@"__sigtramp"])
                        [f removeAllObjects];
                    else
                        [f addObject:s];
                }
                // Leave out threads that only wait
                if (!f.count || [f[0] rangeOfString:@"mach_msg"].length || [f[0] rangeOfString:@"kevent"].length ||
                    [f[0] rangeOfString:@"poll"].length || [f[0] hasPrefix:@"_mach_msg"] ||
                    [f[0] hasPrefix:@"___kevent"] || [f[0] hasPrefix:@"___select"] ||
                    (f.count > 1 && [f[1] hasPrefix:@"mach_msg"]))
                    continue;
                busy++;
                self_[f[0]] = @([self_[f[0]] intValue] + 1);
                SOWNode *n = top;
                for (NSString *s in f.reverseObjectEnumerator) {
                    if (!n->under) n->under = [[NSMutableDictionary alloc] init];
                    SOWNode *u = n->under[s];
                    if (!u) {
                        n->under[s] = u = [[[SOWNode alloc] init] autorelease];
                    }
                    u->n++;
                    n = u;
                }
            }
        }
        fprintf(stderr, "[profile] %d looks, busy in %d\n", count, busy);
        if (busy) show(top, 0, busy);
        NSArray *most = [self_ keysSortedByValueUsingSelector:@selector(compare:)];
        for (NSUInteger i = 0; i < 40 && i < most.count; i++) {
            NSString *k = most[most.count - 1 - i];
            fprintf(stderr, "[profile] self %5.1f%% %s\n", [self_[k] intValue] * 100.0 / busy, k.UTF8String);
        }
        fprintf(stderr, "[profile] ends\n");
    }
    return NULL;
}

__attribute__((constructor)) static void SOWInstallProfile(void) {
    char who[128] = "";
    const char *e = getenv("SOW_PROFILE");
    FILE *f = e ? NULL : fopen("/usr/local/lib/profile", "r");
    if (!pthread_main_np()) return;
    if (e) {
        if (getenv("SOW_SERVICE")) return;
        strlcpy(when, e, sizeof when);
    } else {
        if (!f) return;
        int n = fscanf(f, "%127s %31s", who, when);
        fclose(f);
        if (n != 2 || strcmp(who, getprogname())) return;
    }
    // Loads what backtrace needs outside the handler
    looks = calloc(MOST, sizeof *looks);
    void *warm[4];
    backtrace(warm, 4);
    struct sigaction a = {.sa_sigaction = look, .sa_flags = SA_SIGINFO | SA_RESTART};
    sigaction(SIGPROF, &a, NULL);
    pthread_t t;
    pthread_create(&t, NULL, run, pthread_self());
}
