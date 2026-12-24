// Notifications find who listens to them by name. Darling's NSNotificationCenter keeps one list: every post copied
// all of it and compared each name, and every removeObserver: (each view does it when it goes) asked every entry.
// Safari has thousands of entries, some hundred more with each tab, and measuring a text alone posts twice, so
// everything got slower with every tab that was open.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <pthread.h>

// Darling's, one per registration; delivers and holds the observer weakly
@interface _NSNotificationObserver : NSObject
- (id)initWithObserver:(id)o
              selector:(SEL)s
                  name:(NSString *)n
                object:(id)obj
                 queue:(NSOperationQueue *)q
                 block:(void (^)(NSNotification *))b;
- (void)postNotification:(NSNotification *)n;
- (void)markRemoved;
@property (readonly) NSString *name;
@property (readonly) id object;
@end

// next: of the same observer
typedef struct Entry {
    _NSNotificationObserver *to;
    const void *who, *object;
    struct Named *in;
    struct Entry *next;
    unsigned long order;
} Entry;

// In the order they were added
typedef struct Named {
    CFStringRef name;
    int n, room;
    Entry **all;
} Named;

@interface SOWObservers : NSObject {
@public
    CFMutableDictionaryRef named, whose;
    Named any;
    unsigned long order;
}
@end
static ptrdiff_t listAt, lockAt, whoAt;

@implementation SOWObservers

- (id)init {
    named = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, NULL);
    whose = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    return self;
}

static void clear(Named *n) {
    for (int i = 0; i < n->n; i++) {
        [n->all[i]->to release];
        free(n->all[i]);
    }
    free(n->all);
}

static void freeNamed(const void *k, const void *v, void *x) {
    clear((Named *)v);
    free((void *)v);
}

- (void)dealloc {
    CFDictionaryApplyFunction(named, freeNamed, NULL);
    clear(&any);
    CFRelease(named);
    CFRelease(whose);
    [super dealloc];
}

@end

static void add(SOWObservers *s, _NSNotificationObserver *to, const void *who) {
    NSString *name = to.name;
    Named *n = &s->any;
    if (name && !(n = (Named *)CFDictionaryGetValue(s->named, name))) {
        n = calloc(1, sizeof *n);
        CFDictionarySetValue(s->named, name, n);
    }
    if (n->n == n->room) n->all = realloc(n->all, (n->room = n->room ? n->room * 2 : 2) * sizeof *n->all);
    Entry *e = calloc(1, sizeof *e);
    *e = (Entry){[to retain], who, to.object, n, (Entry *)CFDictionaryGetValue(s->whose, who), ++s->order};
    n->all[n->n++] = e;
    CFDictionarySetValue(s->whose, who, e);
}

static pthread_mutex_t *lock(id center) {
    pthread_mutex_t *m = (void *)((char *)center + lockAt);
    pthread_mutex_lock(m);
    return m;
}

// Under the lock
static SOWObservers *of(id center) {
    id *list = (id *)((char *)center + listAt);
    if (*list && object_getClass(*list) == [SOWObservers class]) return (SOWObservers *)*list;
    NSArray *old = *list;
    SOWObservers *s = [[SOWObservers alloc] init];
    for (_NSNotificationObserver *o in old) {
        const void *who = *(void **)((char *)o + whoAt);
        add(s, o, who ?: o);
    }
    [old release];
    *list = s;
    return s;
}

static void addObserver(id self, SEL c, id who, SEL s, NSString *name, id object) {
    _NSNotificationObserver *o = [[objc_getClass("_NSNotificationObserver") alloc] initWithObserver:who
                                                                                           selector:s
                                                                                               name:name
                                                                                             object:object
                                                                                              queue:nil
                                                                                              block:NULL];
    if (!o) return;
    pthread_mutex_t *m = lock(self);
    add(of(self), o, who);
    pthread_mutex_unlock(m);
    [o release];
}

static id addBlock(id self, SEL c, NSString *name, id object, NSOperationQueue *q, void (^block)(NSNotification *)) {
    _NSNotificationObserver *o = [[objc_getClass("_NSNotificationObserver") alloc] initWithObserver:nil
                                                                                           selector:NULL
                                                                                               name:name
                                                                                             object:object
                                                                                              queue:q
                                                                                              block:block];
    pthread_mutex_t *m = lock(self);
    add(of(self), o, o);
    pthread_mutex_unlock(m);
    return [o autorelease];
}

static void removeSome(id self, id who, NSString *name, id object) {
    if (!who) return;
    Entry *gone = NULL;
    pthread_mutex_t *m = lock(self);
    SOWObservers *s = of(self);
    Entry *first = (Entry *)CFDictionaryGetValue(s->whose, who), **at = &first;
    if (!first) {
        pthread_mutex_unlock(m);
        return;
    }
    while (*at) {
        Entry *e = *at;
        if ((object && e->object != object) || (name && ![e->to.name isEqualToString:name])) {
            at = &e->next;
            continue;
        }
        *at = e->next;
        e->next = gone;
        gone = e;
        Named *n = e->in;
        int lo = 0, hi = n->n;
        while (hi - lo > 1) {
            int k = (lo + hi) / 2;
            if (n->all[k]->order <= e->order)
                lo = k;
            else
                hi = k;
        }
        // An empty name stays: the same names come again
        memmove(n->all + lo, n->all + lo + 1, (--n->n - lo) * sizeof *n->all);
    }
    if (first)
        CFDictionarySetValue(s->whose, who, first);
    else
        CFDictionaryRemoveValue(s->whose, who);
    pthread_mutex_unlock(m);
    while (gone) {
        Entry *e = gone;
        gone = e->next;
        [e->to markRemoved];
        [e->to release];
        free(e);
    }
}

static void removeAll(id self, SEL c, id who) { removeSome(self, who, nil, nil); }

static void removeOne(id self, SEL c, id who, NSString *name, id object) { removeSome(self, who, name, object); }

static void post(id self, SEL c, NSNotification *note) {
    NSString *name = note.name;
    const void *object = note.object;
    Entry **a, **b;
    int i = 0, j = 0, n = 0, na, nb;
    _NSNotificationObserver *few[32], **to = few;
    pthread_mutex_t *m = lock(self);
    SOWObservers *s = of(self);
    Named *own = name ? (Named *)CFDictionaryGetValue(s->named, name) : NULL;
    a = own ? own->all : NULL;
    na = own ? own->n : 0;
    b = s->any.all;
    nb = s->any.n;
    if (na + nb > 32) to = malloc((na + nb) * sizeof *to);
    while (i < na || j < nb) {
        Entry *e = j >= nb || (i < na && a[i]->order < b[j]->order) ? a[i++] : b[j++];
        if (!object || !e->object || e->object == object) to[n++] = [e->to retain];
    }
    pthread_mutex_unlock(m);
    @try {
        for (i = 0; i < n; i++)
            [to[i] postNotification:note];
    } @finally {
        for (i = 0; i < n; i++)
            [to[i] release];
        if (to != few) free(to);
    }
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("NSNotificationCenter"), o = objc_getClass("_NSNotificationObserver");
    Ivar list = class_getInstanceVariable(c, "_observers"), l = class_getInstanceVariable(c, "_observersLock"),
         who = class_getInstanceVariable(o, "_observerIdentity");
    if (!list || !l || !who ||
        ![o instancesRespondToSelector:@selector(initWithObserver:selector:name:object:queue:block:)]) {
        fprintf(stderr, "[gap] notifications keep Darling's list\n");
        return;
    }
    listAt = ivar_getOffset(list);
    lockAt = ivar_getOffset(l);
    whoAt = ivar_getOffset(who);

    struct {
        const char *s;
        void *f;
    } all[] = {{"addObserver:selector:name:object:", addObserver},
               {"addObserverForName:object:queue:usingBlock:", addBlock},
               {"removeObserver:", removeAll},
               {"removeObserver:name:object:", removeOne},
               {"postNotification:", post}};

    for (int i = 0; i < 5; i++)
        method_setImplementation(class_getInstanceMethod(c, sel_registerName(all[i].s)), (IMP)all[i].f);
}
