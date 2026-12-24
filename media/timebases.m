// CoreMedia's clocks: timebases whose timers fire and whose changes are told, which Darling's do not do.
#import "media.h"

CFStringRef const SOWRateChanged = CFSTR("kCMTimebaseNotification_EffectiveRateChanged");
TABLE(kCMTimebaseNotification_EffectiveRateChanged, &SOWRateChanged)
static CFStringRef const timeJumped = CFSTR("kCMTimebaseNotification_TimeJumped");
TABLE(kCMTimebaseNotification_TimeJumped, &timeJumped)

static struct timer {
    CMTimebaseRef base;
    dispatch_source_t source;
    CMTime when;
    struct timer *next;
} *timers;

static pthread_mutex_t timerLock = PTHREAD_MUTEX_INITIALIZER;

// With the lock held. A timer of a clock that stands still, or without a time, waits forever.
static void arm(struct timer *t) {
    double rate = CMTimebaseGetRate(t->base), wait = (seconds(t->when) - seconds(CMTimebaseGetTime(t->base))) / rate;
    BOOL go = CMTIME_IS_NUMERIC(t->when) && rate != 0 && !isnan(wait) && wait < 1e6;
    dispatch_source_set_timer(
        t->source, go ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0) * 1e9)) : DISPATCH_TIME_FOREVER,
        DISPATCH_TIME_FOREVER, 500000);
}

static void changed(CMTimebaseRef b, BOOL rate, BOOL time) {
    pthread_mutex_lock(&timerLock);
    for (struct timer *t = timers; t; t = t->next)
        if (t->base == b) arm(t);
    pthread_mutex_unlock(&timerLock);
    if (rate) CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(), SOWRateChanged, b, NULL, true);
    if (time) CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(), timeJumped, b, NULL, true);
}

void SOWSetTimebase(CMTimebaseRef b, double rate, CMTime time, CMTime host) {
    double before = CMTimebaseGetRate(b);
    CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
    BOOL jump = CMTIME_IS_NUMERIC(time);
    CMTimebaseSetRateAndAnchorTime(b, rate, jump ? time : CMTimebaseGetTime(b), CMTIME_IS_NUMERIC(host) ? host : now);
    changed(b, before != rate, jump);
}

GIVE(OSStatus, CMTimebaseSetRate, (CMTimebaseRef b, Float64 rate)) {
    double before = CMTimebaseGetRate(b);
    OSStatus e = CMTimebaseSetRate(b, rate);
    if (!e) changed(b, before != rate, NO);
    return e;
}

GIVE(OSStatus, CMTimebaseSetTime, (CMTimebaseRef b, CMTime t)) {
    OSStatus e = CMTimebaseSetTime(b, t);
    if (!e) changed(b, NO, YES);
    return e;
}

GIVE(OSStatus, CMTimebaseSetAnchorTime, (CMTimebaseRef b, CMTime t, CMTime m)) {
    OSStatus e = CMTimebaseSetAnchorTime(b, t, m);
    if (!e) changed(b, NO, YES);
    return e;
}

GIVE(OSStatus, CMTimebaseSetRateAndAnchorTime, (CMTimebaseRef b, Float64 rate, CMTime t, CMTime m)) {
    double before = CMTimebaseGetRate(b);
    OSStatus e = CMTimebaseSetRateAndAnchorTime(b, rate, t, m);
    if (!e) changed(b, before != rate, YES);
    return e;
}

GIVE(OSStatus, CMTimebaseAddTimerDispatchSource, (CMTimebaseRef b, dispatch_source_t s)) {
    if (!b || !s) return kCMTimebaseError_MissingRequiredParameter;
    struct timer *t = calloc(1, sizeof *t);
    t->base = (void *)CFRetain(b);
    t->source = s;
    dispatch_retain(s);
    t->when = kCMTimeInvalid;
    pthread_mutex_lock(&timerLock);
    t->next = timers;
    timers = t;
    arm(t);
    pthread_mutex_unlock(&timerLock);
    return 0;
}

GIVE(OSStatus, CMTimebaseRemoveTimerDispatchSource, (CMTimebaseRef b, dispatch_source_t s)) {
    struct timer *found = NULL;
    pthread_mutex_lock(&timerLock);
    for (struct timer **t = &timers; *t; t = &(*t)->next) {
        if ((*t)->base == b && (*t)->source == s) {
            found = *t;
            *t = found->next;
            break;
        }
    }
    pthread_mutex_unlock(&timerLock);
    if (!found) return kCMTimebaseError_InvalidParameter;
    dispatch_source_set_timer(s, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_release(found->source);
    CFRelease(found->base);
    free(found);
    return 0;
}

GIVE(OSStatus, CMTimebaseSetTimerDispatchSourceNextFireTime,
     (CMTimebaseRef b, dispatch_source_t s, CMTime when, uint32_t flags)) {
    OSStatus e = kCMTimebaseError_InvalidParameter;
    pthread_mutex_lock(&timerLock);
    for (struct timer *t = timers; t; t = t->next) {
        if (t->base == b && t->source == s) {
            t->when = when;
            arm(t);
            e = 0;
        }
    }
    pthread_mutex_unlock(&timerLock);
    return e;
}

GIVE(OSStatus, CMTimebaseSetTimerDispatchSourceToFireImmediately, (CMTimebaseRef b, dispatch_source_t s)) {
    dispatch_source_set_timer(s, DISPATCH_TIME_NOW, DISPATCH_TIME_FOREVER, 0);
    return 0;
}

// Darling has one clock, the host's; sound is played along it.
GIVE(OSStatus, CMAudioClockCreate, (CFAllocatorRef a, CMClockRef *out)) {
    *out = (void *)CFRetain(CMClockGetHostTimeClock());
    return 0;
}

GIVE(OSStatus, CMAudioDeviceClockCreate, (CFAllocatorRef a, CFStringRef device, CMClockRef *out)) {
    *out = (void *)CFRetain(CMClockGetHostTimeClock());
    return 0;
}
