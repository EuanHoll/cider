// A method that is missing but takes a completion handler must still call it, or its caller waits for ever.
// The handler gets "nothing found" or "not supported".
#import "sow.h"
#include <strings.h>
#include <pthread.h>
#include <Block.h>

struct block {
    void *isa;
    int flags, reserved;
    void (*invoke)(void *, long, long, long, long, long);
};

extern const char *_Block_signature(void *);

static void answer(void *b) {
    // Swift callers crash on nil for a value they expect, so the block's own signature decides: an empty collection,
    // or an error if the handler takes both a result and an error.
    long args[5] = {0};
    int count = 0, error = -1, objects = 0;
    const char *t = _Block_signature(b) ?: "", *end;
    for (t = strstr(t, "@?"), t = t ? t + 2 : ""; *t && count < 5; t++) {
        if (*t >= '0' && *t <= '9') continue;
        if (*t == '{' || *t == '(' || *t == '[') break; // passed in other ways
        if (*t == '^') {
            t++;
            count++;
            if (*t == '{') break;
            continue;
        }
        if (t[0] == '@' && t[1] == '"' && (end = strchr(t + 2, '"'))) {
            NSString *c = [[[NSString alloc] initWithBytes:t + 2 length:end - t - 2
                                                  encoding:NSUTF8StringEncoding] autorelease];
            if ([c isEqual:@"NSArray"])
                args[count] = (long)@[];
            else if ([c isEqual:@"NSDictionary"])
                args[count] = (long)@{};
            else if ([c isEqual:@"NSSet"])
                args[count] = (long)[NSSet set];
            else if ([c isEqual:@"NSError"])
                error = count;
            if (error != count) objects++;
            t = end;
        } else if (t[0] == '@') {
            objects++;
            if (t[1] == '?') t++;
        } else if (*t == 'f' || *t == 'd') {
            continue; // a floating point register
        }
        count++;
    }
    if (error >= 0 && objects) args[error] = (long)[NSError errorWithDomain:NSCocoaErrorDomain code:3328 userInfo:nil];
    if (getenv("SOW_LOG")) fprintf(stderr, "[answer] %s\n", _Block_signature(b) ?: "no signature");
    __asm__ volatile("xorps %%xmm0, %%xmm0; xorps %%xmm1, %%xmm1" ::: "xmm0", "xmm1");
    ((struct block *)b)->invoke(b, args[0], args[1], args[2], args[3], args[4]);
    Block_release(b);
}

// Later rather than at once, as the real methods do, and on the main thread for a caller on the main thread.
static id later(id b) {
    if (b) {
        dispatch_async_f(pthread_main_np() ? dispatch_get_main_queue() : dispatch_get_global_queue(0, 0),
                         Block_copy((void *)b), answer);
    }
    return nil;
}

static id m1(id s, SEL c, id b) { return later(b); }

static id m2(id s, SEL c, id p, id b) { return later(b); }

static id m3(id s, SEL c, id p, id q, id b) { return later(b); }

static id m4(id s, SEL c, id p, id q, id r, id b) { return later(b); }

static id m5(id s, SEL c, id p, id q, id r, id t, id b) { return later(b); }

static id m6(id s, SEL c, id p, id q, id r, id t, id u, id b) { return later(b); }

static id m7(id s, SEL c, id p, id q, id r, id t, id u, id v, id b) { return later(b); }

// The method for a selector whose last argument is a completion handler, or NULL. The stubs ask for it too.
__attribute__((visibility("default"))) IMP SOWCompletionMethod(SEL s) {
    static const IMP kMethods[] = {(IMP)m1, (IMP)m2, (IMP)m3, (IMP)m4, (IMP)m5, (IMP)m6, (IMP)m7};
    static const char *const kEnds[] = {
        "completion:", "completionHandler:", "completionBlock:", "reply:", "replyHandler:"};
    const char *n = sel_getName(s);
    size_t len = strlen(n), args = 0;
    if (!strncmp(n, "set", 3)) return NULL;
    for (const char *p = n; *p; p++)
        args += *p == ':';
    for (size_t i = 0; i < sizeof kEnds / sizeof *kEnds; i++) {
        size_t e = strlen(kEnds[i]);
        if (len >= e && !strcasecmp(n + len - e, kEnds[i])) return args <= 7 ? kMethods[args - 1] : NULL;
    }
    return NULL;
}
