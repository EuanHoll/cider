// CoreMedia's queues of buffers (CMBufferQueue), as an Objective-C object: CFRetain and CFRelease work on those.
#import "media.h"

@interface SOWBufferQueue : NSObject {
@public
    CMBufferCallbacks calls;
    NSMutableArray *items, *triggers;
    BOOL ended;
    pthread_mutex_t lock;
}
@end

@interface SOWTrigger : NSObject {
@public
    CMBufferQueueTriggerCallback call;
    void *refcon;
    CMBufferQueueTriggerCondition condition;
    CMTime time;
    CMItemCount count;
    BOOL was;
}
@end

@implementation SOWTrigger
@end

@implementation SOWBufferQueue

- (instancetype)init {
    if ((self = [super init])) {
        items = [NSMutableArray new];
        triggers = [NSMutableArray new];
        pthread_mutexattr_t a;
        pthread_mutexattr_init(&a);
        pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&lock, &a);
    }
    return self;
}

- (void)dealloc {
    [items release];
    [triggers release];
    pthread_mutex_destroy(&lock);
    [super dealloc];
}

- (CMTime)duration {
    CMTime t = kCMTimeZero;
    if (calls.getDuration) {
        for (id b in items)
            t = CMTimeAdd(t, calls.getDuration((CMBufferRef)b, calls.refcon));
    }
    return t;
}

- (CMTime)timeOf:(id)b {
    return b && calls.getPresentationTimeStamp ? calls.getPresentationTimeStamp((CMBufferRef)b, calls.refcon)
                                               : kCMTimeInvalid;
}

- (BOOL)holds:(SOWTrigger *)t {
    int32_t c;
    CMItemCount n = items.count;
    switch (t->condition) {
    case 1: /* WhenDurationBecomesLessThan */ return CMTimeCompare(self.duration, t->time) < 0;
    case 2: /* WhenDurationBecomesLessThanOrEqualTo */ return CMTimeCompare(self.duration, t->time) <= 0;
    case 3: /* WhenDurationBecomesGreaterThan */ return CMTimeCompare(self.duration, t->time) > 0;
    case 4: /* WhenDurationBecomesGreaterThanOrEqualTo */ return CMTimeCompare(self.duration, t->time) >= 0;
    case 8: /* WhenEndOfDataReached */ return ended && !n;
    case 7: /* WhenDataBecomesReady */
        return n && (!calls.isDataReady || calls.isDataReady((CMBufferRef)items[0], calls.refcon));
    case 10: /* WhenBufferCountBecomesLessThan */ return n < t->count;
    case 11: /* WhenBufferCountBecomesGreaterThan */ return n > t->count;
    default: return NO;
    }
}

- (void)look {
    for (SOWTrigger *t in [[triggers copy] autorelease]) {
        BOOL now = [self holds:t];
        if (now && !t->was && t->call) {
            t->was = now;
            t->call(t->refcon, (CMBufferQueueTriggerToken)t);
        }
        t->was = now;
    }
}

@end

#define LOCKED(q, ...)                                     \
    ({                                                     \
        SOWBufferQueue *Q = (id)(q);                       \
        pthread_mutex_lock(&Q->lock);                      \
        typeof(({ __VA_ARGS__; })) r = ({ __VA_ARGS__; }); \
        pthread_mutex_unlock(&Q->lock);                    \
        r;                                                 \
    })

GIVE(OSStatus, CMBufferQueueCreate,
     (CFAllocatorRef a, CMItemCount capacity, const CMBufferCallbacks *c, CMBufferQueueRef *out)) {
    SOWBufferQueue *q = [SOWBufferQueue new];
    q->calls = *c;
    *out = (CMBufferQueueRef)q;
    return 0;
}

GIVE(OSStatus, CMBufferQueueEnqueue, (CMBufferQueueRef q, CMBufferRef b)) {
    return LOCKED(
        q, OSStatus e = 0; if (Q->ended) { e = -12763; } else {
            [Q->items addObject:(id)b];
            [Q look];
        } e);
}

GIVE(CMBufferRef, CMBufferQueueDequeueAndRetain, (CMBufferQueueRef q)) {
    return LOCKED(
        q, id b = nil; if (Q->items.count) {
            b = [Q->items[0] retain];
            [Q->items removeObjectAtIndex:0];
            [Q look];
        }(CMBufferRef)b);
}

GIVE(CMBufferRef, CMBufferQueueGetHead, (CMBufferQueueRef q)) { return LOCKED(q, (CMBufferRef)[Q->items firstObject]); }

GIVE(Boolean, CMBufferQueueIsEmpty, (CMBufferQueueRef q)) { return q ? LOCKED(q, !Q->items.count) : true; }

GIVE(CMItemCount, CMBufferQueueGetBufferCount, (CMBufferQueueRef q)) {
    return q ? LOCKED(q, (CMItemCount)Q->items.count) : 0;
}

GIVE(CMTime, CMBufferQueueGetDuration, (CMBufferQueueRef q)) { return LOCKED(q, [Q duration]); }

GIVE(CMTime, CMBufferQueueGetFirstPresentationTimeStamp, (CMBufferQueueRef q)) {
    return LOCKED(q, [Q timeOf:[Q->items firstObject]]);
}

GIVE(CMTime, CMBufferQueueGetMaxPresentationTimeStamp, (CMBufferQueueRef q)) {
    return LOCKED(
        q, CMTime t = kCMTimeInvalid; for (id b in Q->items) {
            CMTime u = [Q timeOf:b];
            t = CMTIME_IS_VALID(t) ? CMTimeMaximum(t, u) : u;
        } t);
}

GIVE(CMTime, CMBufferQueueGetEndPresentationTimeStamp, (CMBufferQueueRef q)) {
    return LOCKED(
        q, CMTime t = kCMTimeInvalid; for (id b in Q->items) {
            CMTime u = CMTimeAdd([Q timeOf:b], Q->calls.getDuration((CMBufferRef)b, Q->calls.refcon));
            t = CMTIME_IS_VALID(t) ? CMTimeMaximum(t, u) : u;
        } t);
}

GIVE(OSStatus, CMBufferQueueMarkEndOfData, (CMBufferQueueRef q)) {
    return LOCKED(q, Q->ended = YES;[Q look]; (OSStatus)0);
}

GIVE(Boolean, CMBufferQueueContainsEndOfData, (CMBufferQueueRef q)) { return LOCKED(q, Q->ended); }

GIVE(Boolean, CMBufferQueueIsAtEndOfData, (CMBufferQueueRef q)) {
    return LOCKED(q, (Boolean)(Q->ended && !Q->items.count));
}

GIVE(OSStatus, CMBufferQueueReset, (CMBufferQueueRef q)) {
    return LOCKED(q, [Q->items removeAllObjects]; Q->ended = NO;[Q look]; (OSStatus)0);
}

GIVE(OSStatus, CMBufferQueueCallForEachBuffer,
     (CMBufferQueueRef q, OSStatus (*call)(CMBufferRef, void *), void *refcon)) {
    NSArray *all = LOCKED(q, [[Q->items copy] autorelease]);
    for (id b in all) {
        OSStatus e = call((CMBufferRef)b, refcon);
        if (e) return e;
    }
    return 0;
}

static OSStatus addTrigger(CMBufferQueueRef q, CMBufferQueueTriggerCallback call, void *refcon,
                           CMBufferQueueTriggerCondition condition, CMTime time, CMItemCount count,
                           CMBufferQueueTriggerToken *out) {
    SOWTrigger *t = [[SOWTrigger new] autorelease];
    t->call = call;
    t->refcon = refcon;
    t->condition = condition;
    t->time = time;
    t->count = count;
    return LOCKED(q, t->was = [Q holds:t]; [Q->triggers addObject:t]; if (out) * out = (CMBufferQueueTriggerToken)t;
                  (OSStatus)0);
}

GIVE(OSStatus, CMBufferQueueInstallTrigger,
     (CMBufferQueueRef q, CMBufferQueueTriggerCallback call, void *refcon, CMBufferQueueTriggerCondition condition,
      CMTime time, CMBufferQueueTriggerToken *out)) {
    return addTrigger(q, call, refcon, condition, time, 0, out);
}

GIVE(OSStatus, CMBufferQueueInstallTriggerWithIntegerThreshold,
     (CMBufferQueueRef q, CMBufferQueueTriggerCallback call, void *refcon, CMBufferQueueTriggerCondition condition,
      CMItemCount n, CMBufferQueueTriggerToken *out)) {
    return addTrigger(q, call, refcon, condition, kCMTimeInvalid, n, out);
}

GIVE(OSStatus, CMBufferQueueRemoveTrigger, (CMBufferQueueRef q, CMBufferQueueTriggerToken t)) {
    return LOCKED(q, [Q->triggers removeObjectIdenticalTo:(id)t]; (OSStatus)0);
}

static CMTime bufferDecodeTime(CMBufferRef b, void *r) {
    return CMSampleBufferGetDecodeTimeStamp((CMSampleBufferRef)b);
}

static CMTime bufferTime(CMBufferRef b, void *r) { return SOWTimeOf((CMSampleBufferRef)b); }

static CMTime bufferDuration(CMBufferRef b, void *r) { return CMSampleBufferGetDuration((CMSampleBufferRef)b); }

static Boolean bufferReady(CMBufferRef b, void *r) { return CMSampleBufferDataIsReady((CMSampleBufferRef)b); }

static const CMBufferCallbacks sampleCalls = {.getDecodeTimeStamp = bufferDecodeTime,
                                              .getPresentationTimeStamp = bufferTime,
                                              .getDuration = bufferDuration,
                                              .isDataReady = bufferReady};

GIVE(const CMBufferCallbacks *, CMBufferQueueGetCallbacksForUnsortedSampleBuffers, (void)) { return &sampleCalls; }

GIVE(const CMBufferCallbacks *, CMBufferQueueGetCallbacksForSampleBuffersSortedByOutputPTS, (void)) {
    return &sampleCalls;
}
