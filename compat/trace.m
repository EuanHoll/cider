// SOW_TRACE=selector,selector: prints each call of these methods, with its objects and numbers, and where it is when
// it isn't back after a second. SOW_TRACE_STACK=selector,selector: from where these are called.
// For methods that return no struct or fraction and take no structs. SOW_TRACE_WITHIN=selector: only calls made while
// this one, also in the list, runs.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <QuartzCore/CABase.h>
#include <pthread.h>
#define MORE                                                                                                  \
    void *a, void *b, void *c, void *d, double p, double q, double r, double t, double u, double v, double w, \
        double x, void *e, void *f, void *g, void *h, void *i, void *j
#define PASS a, b, c, d, p, q, r, t, u, v, w, x, e, f, g, h, i, j
typedef void *(*Fn)(id, SEL, MORE);

static struct {
    Class c;
    SEL s;
    Fn old;
    int objects, fractions;
} traced[600];

static int count;
static SEL within;
static int inside;

static __thread struct {
    id self;
    SEL s;
    Class c;
} calls[200];

static __thread int deep;

static void *trace(id self, SEL s, MORE) {
    // A method that calls its parent's: go on from there
    int found = -1;
    Class from = object_getClass(self);
    for (int go = deep && deep <= 200 && calls[deep - 1].self == self && calls[deep - 1].s == s ? 0 : 1;
         go < 2 && found < 0; go++) {
        for (Class k = go ? from : class_getSuperclass(calls[deep - 1].c); k && found < 0; k = class_getSuperclass(k)) {
            for (int n = 0; n < count; n++) {
                if (traced[n].c == k && traced[n].s == s) {
                    found = n;
                    break;
                }
            }
        }
    }
    BOOL say = !within || inside || s == within;
    if (s == within) inside++;
    if (deep < 200) {
        calls[deep].self = self;
        calls[deep].s = s;
        calls[deep].c = traced[found].c;
    }
    deep++;
    if (say) {
        void *all[] = {a, b, c, d, e, f, g, h};
        NSMutableString *text = [NSMutableString string];
        double some[] = {p, q, r};
        for (int n = 0; n < 8; n++) {
            if (traced[found].objects >> n & 1) {
                NSString *o = all[n] ? [(id)all[n] description] : @"nil";
                [text appendFormat:@" | %@", o.length > 90 ? [o substringToIndex:90] : o];
            }
        }
        for (int n = 0; n < 3 && n < traced[found].fractions; n++)
            [text appendFormat:@" | %g", some[n]];
        fprintf(stderr, "[trace] %.3f %s %s %s%s\n", CACurrentMediaTime(), pthread_main_np() ? "main" : "thread",
                class_getName(traced[found].c), sel_getName(s), text.UTF8String);
        static NSArray *from;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            const char *e = getenv("SOW_TRACE_STACK");
            from = e ? [[[NSString stringWithUTF8String:e] componentsSeparatedByString:@","] retain] : nil;
        });
        if ([from containsObject:NSStringFromSelector(s)]) {
            for (NSString *l in [NSThread callStackSymbols])
                fprintf(stderr, "[trace]     from %s\n", l.UTF8String);
        }
    }
    CFRunLoopTimerRef late = NULL;
    if (say && pthread_main_np()) {
        late = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + 1, 0, 0, 0, ^(CFRunLoopTimerRef y) {
            for (NSString *l in [NSThread callStackSymbols])
                fprintf(stderr, "[trace]     in %s\n", l.UTF8String);
        });
        CFRunLoopAddTimer(CFRunLoopGetMain(), late, kCFRunLoopCommonModes);
        CFRunLoopAddTimer(CFRunLoopGetMain(), late, CFSTR("NSModalPanelRunLoopMode"));
    }
    void *back = traced[found].old(self, s, PASS);
    deep--;
    if (s == within) inside--;
    if (late) {
        CFRunLoopTimerInvalidate(late);
        CFRelease(late);
    }
    if (say) fprintf(stderr, "[trace] %.3f   done %s = %p\n", CACurrentMediaTime(), sel_getName(s), back);
    return back;
}

static void add(void) {
    NSArray *names = [[NSString stringWithUTF8String:getenv("SOW_TRACE")] componentsSeparatedByString:@","];
    int all = objc_getClassList(NULL, 0);
    Class *l = malloc(all * sizeof *l);
    all = objc_getClassList(l, all);
    for (int k = 0; k < all; k++) {
        for (int meta = 0; meta < 2; meta++) {
            Class c = meta ? object_getClass(l[k]) : l[k];
            unsigned n = 0;
            Method *m = class_copyMethodList(c, &n);
            for (unsigned y = 0; y < n && count < 600; y++) {
                SEL s = method_getName(m[y]);
                if (![names containsObject:NSStringFromSelector(s)] || method_getImplementation(m[y]) == (IMP)trace)
                    continue;
                char *back = method_copyReturnType(m[y]);
                BOOL can = back[0] != '{' && back[0] != 'd' && back[0] != 'f';
                free(back);
                if (!can) {
                    fprintf(stderr, "[trace] can't: %s\n", sel_getName(s));
                    continue;
                }
                int objects = 0, fractions = 0, whole = 0;
                for (unsigned z = 2; z < method_getNumberOfArguments(m[y]); z++) {
                    char *type = method_copyArgumentType(m[y], z);
                    if (type[0] == 'd') {
                        fractions++;
                    } else {
                        if (type[0] == '@' && type[1] != '?' && whole < 8) objects |= 1 << whole;
                        whole++;
                    }
                    free(type);
                }
                traced[count].c = c;
                traced[count].s = s;
                traced[count].objects = objects;
                traced[count].fractions = fractions;
                traced[count].old = (Fn)method_getImplementation(m[y]);
                count++;
                method_setImplementation(m[y], (IMP)trace);
            }
            free(m);
        }
    }
    free(l);
    fprintf(stderr, "[trace] %d methods in %s\n", count, getprogname());
}

__attribute__((constructor)) static void install(void) {
    if (!getenv("SOW_TRACE")) return;
    if (getenv("SOW_TRACE_WITHIN")) within = sel_registerName(getenv("SOW_TRACE_WITHIN"));
    dispatch_after(dispatch_time(0, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ add(); });
}
