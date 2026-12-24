// What a server sends, handed on in fewer pieces. curl gives at most 16 KB at a time, and Darling made each of these
// a message of its own to WebKit: an operation in a queue, and in the network process a piece of shared memory that
// the page's process maps, reads and gives back, a dozen changes of thread in all. With a wall of films loading, as
// on figma.com, a page's main thread did little else for 40 % of its time. macOS hands over what has gathered. So
// here: the first piece goes at once, and what comes within the next few milliseconds goes together, for all loads at
// the same moment. The end of a load waits for nothing.
#import "sow.h"
#include <pthread.h>

// What has arrived for one load and was not handed over yet
@interface SOWPieces : NSObject {
@public
    pthread_mutex_t lock;
    NSMutableData *waiting;
    int64_t all;
    uint64_t last;
    BOOL over;
}
@end

@implementation SOWPieces

- (id)init {
    if ((self = [super init])) {
        pthread_mutexattr_t a;
        pthread_mutexattr_init(&a);
        pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&lock, &a);
        pthread_mutexattr_destroy(&a);
    }
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&lock);
    [waiting release];
    [super dealloc];
}

@end

enum { MS = 1000000, LARGE = 512 << 10 };

static char key;
static ptrdiff_t handlerAt;
static void (*old_data)(NSURLSessionTask *, SEL, NSData *), (*old_finish)(NSURLSessionTask *, SEL, NSError *);

// The loads that have something waiting
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t some = PTHREAD_COND_INITIALIZER;
static NSMutableArray *due;

static int64_t stats[3];

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// Small things are waited for, large ones just come
static uint64_t pause_of(SOWPieces *p) { return (p->all < 64 << 10 ? 7 : p->all < 512 << 10 ? 15 : 31) * MS; }

// Under its lock, so that pieces stay in order and the end comes last
static void hand_over(NSURLSessionTask *t, SOWPieces *p) {
    NSMutableData *d = p->waiting;
    p->waiting = nil;
    if (!d) return;
    p->last = now();
    stats[1]++;
    old_data(t, @selector(_deliverData:), d);
    [d release];
}

static void *clockwork(void *x) {
    pthread_setname_np("pieces");
    for (;;) {
        @autoreleasepool {
            pthread_mutex_lock(&lock);
            while (!due.count)
                pthread_cond_wait(&some, &lock);
            pthread_mutex_unlock(&lock);
            struct timespec ms = {0, 8 * MS};
            nanosleep(&ms, NULL);
            uint64_t n = now();
            pthread_mutex_lock(&lock);
            NSArray *l = [NSArray arrayWithArray:due];
            pthread_mutex_unlock(&lock);
            for (NSURLSessionTask *t in l) {
                SOWPieces *p = objc_getAssociatedObject(t, &key);
                pthread_mutex_lock(&p->lock);
                BOOL ready = n - p->last >= pause_of(p);
                if (ready) hand_over(t, p);
                BOOL more = p->waiting != nil;
                if (!more) {
                    pthread_mutex_lock(&lock);
                    [due removeObjectIdenticalTo:t];
                    pthread_mutex_unlock(&lock);
                }
                pthread_mutex_unlock(&p->lock);
            }
        }
    }
    return NULL;
}

static void data(NSURLSessionTask *self, SEL s, NSData *d) {
    if (*(id *)((char *)self + handlerAt)) return old_data(self, s, d); // it gathers everything itself
    SOWPieces *p = objc_getAssociatedObject(self, &key);
    if (!p) {
        p = [SOWPieces new];
        objc_setAssociatedObject(self, &key, p, OBJC_ASSOCIATION_RETAIN);
        [p release];
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pthread_t t;
        if (!pthread_create(&t, NULL, clockwork, NULL)) pthread_detach(t);
    });
    pthread_mutex_lock(&p->lock);
    if (p->over) {
        pthread_mutex_unlock(&p->lock);
        return;
    }
    p->all += d.length;
    stats[0]++;
    stats[2] += d.length;
    if (p->waiting) {
        [p->waiting appendData:d];
        if (p->waiting.length >= LARGE) hand_over(self, p);
    } else if (now() - p->last >= pause_of(p)) {
        p->last = now();
        stats[1]++;
        old_data(self, s, d);
    } else {
        p->waiting = [[NSMutableData alloc] initWithCapacity:4 * d.length];
        [p->waiting appendData:d];
        pthread_mutex_lock(&lock);
        if ([due indexOfObjectIdenticalTo:self] == NSNotFound) {
            [due addObject:self];
            if (due.count == 1) pthread_cond_signal(&some);
        }
        pthread_mutex_unlock(&lock);
    }
    pthread_mutex_unlock(&p->lock);
}

static void finish(NSURLSessionTask *self, SEL s, NSError *e) {
    SOWPieces *p = [objc_getAssociatedObject(self, &key) retain];
    if (!p) return old_finish(self, s, e);
    pthread_mutex_lock(&p->lock);
    hand_over(self, p);
    p->over = YES;
    pthread_mutex_unlock(&p->lock);
    [p release];
    old_finish(self, s, e);
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("__NSCFURLSessionDataTask");
    Method m = class_getInstanceMethod(c, sel_registerName("_deliverData:")),
           f = class_getInstanceMethod(c, sel_registerName("_finishWithError:"));
    Ivar h = class_getInstanceVariable(c, "_completionHandler");
    if (!m || !f || !h || SOWOldWay("pieces")) return;
    handlerAt = ivar_getOffset(h);
    due = [NSMutableArray new];
    old_data = (void *)method_setImplementation(m, (IMP)data);
    old_finish = (void *)method_setImplementation(f, (IMP)finish);
    if (SOWOldWay("count-pieces")) {
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
            for (int64_t was = 0;; sleep(1)) {
                if (stats[0] != was) {
                    was = stats[0];
                    FILE *f = fopen("/private/tmp/pieces", "w");
                    if (f) {
                        fprintf(f, "%lld from curl, %lld handed on, %lld KB\n", stats[0], stats[1], stats[2] >> 10);
                        fclose(f);
                    }
                }
            }
        });
    }
}
