// Shows video frames and plays sound at their times. WebKit hands over sample buffers, compressed or already decoded,
// ahead of time; a synchronizer owns the clock. Darling's classes show a frame as soon as it comes and take plain
// sound only, so WebKit gets these instead.
#import "renderers.h"
#include <dlfcn.h>
#include <execinfo.h>

@interface SOWObserver : NSObject {
@public
    dispatch_queue_t queue;
    dispatch_source_t timer;
    void (^periodic)(CMTime);
    void (^boundary)(void);
    double interval, before;
    NSArray *times;
    BOOL dead;
}
@end

@implementation SOWObserver

- (void)dealloc {
    dispatch_source_cancel(timer);
    dispatch_release(timer);
    dispatch_release(queue);
    [periodic release];
    [boundary release];
    [times release];
    [super dealloc];
}

@end

// still: WebKit has stopped the clock for new sound, and it runs on
@interface SOWSynchronizer : AVSampleBufferRenderSynchronizer <SOWFilmClock> {
    CMTimebaseRef base;
    NSMutableArray *all, *observers;
    SOWFilm *film;
    int still;
}
@end

@implementation SOWSynchronizer

- (instancetype)init {
    if ((self = [super init])) {
        all = [NSMutableArray new];
        observers = [NSMutableArray new];
        CMTimebaseCreateWithMasterClock(NULL, CMClockGetHostTimeClock(), &base);
        SOWSetTimebase(base, 0, kCMTimeZero, kCMTimeInvalid);
        film = [[SOWFilm alloc] initWithClock:self timebase:base];
    }
    return self;
}

- (void)dealloc {
    for (id r in all) {
        [r sowSetTimebase:NULL];
        [r sowSetFilm:nil];
    }
    [film release];
    for (SOWObserver *o in observers) {
        o->dead = YES;
        dispatch_source_set_timer(o->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    }
    [all release];
    [observers release];
    CFRelease(base);
    [super dealloc];
}

- (CMTimebaseRef)timebase {
    return base;
}

- (CMTime)currentTime {
    return CMTimebaseGetTime(base);
}

- (float)rate {
    return still ? 0 : CMTimebaseGetRate(base);
}

- (void)setRate:(float)r {
    [self setRate:r time:kCMTimeInvalid atHostTime:kCMTimeInvalid];
}

- (void)setRate:(float)r time:(CMTime)t {
    [self setRate:r time:t atHostTime:kCMTimeInvalid];
}

- (void)setRate:(float)r time:(CMTime)t atHostTime:(CMTime)h {
    LOG("clock: rate %g at %g, now %g, wall %.4f", r, seconds(t), seconds(CMTimebaseGetTime(base)),
        CACurrentMediaTime());
    static int count;
    int was = still;
    still = 0;
    double at = CMTimebaseGetRate(base);
    if (was && r == at && isnan(seconds(t))) return; // goes on, and had never stopped
    if (r == 0 && at > 0 && isnan(seconds(t)) && !was && [self forNewSound]) {
        int mine = still = ++count;
        LOG("clock: runs on until there is new sound");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (still == mine) {
                still = 0;
                LOG("clock: no new sound came");
                [self sowRun:0 time:kCMTimeInvalid host:kCMTimeInvalid];
            }
        });
        return;
    }
    if (![film setRate:r time:t]) [self sowRun:r time:t host:h];
}

// Whether WebKit stops the clock because it empties a sound renderer, not because the page wants a pause: that is
// AudioVideoRendererAVFObjC::flushTrack in the calls that lead here.
- (BOOL)forNewSound {
    BOOL sound = NO;
    for (id r in self.renderers)
        if ([r isKindOfClass:[SOWAudioRenderer class]] && [r sowPlaysOn]) sound = YES;
    if (!sound) return NO;
    void *a[16];
    int n = backtrace(a, 16);
    for (int i = 1; i < n; i++) {
        Dl_info d;
        if (dladdr(a[i], &d) && d.dli_sname && strstr(d.dli_sname, "AudioVideoRendererAVFObjC") &&
            strstr(d.dli_sname, "flushTrack"))
            return YES;
    }
    return NO;
}

- (void)sowRun:(double)r time:(CMTime)t host:(CMTime)h {
    SOWSetTimebase(base, r, t, h);
    NSArray *each;
    @synchronized(self) {
        each = [[all copy] autorelease];
    }
    for (id<SOWClocked> x in each)
        [x sowClockChanged];
    @synchronized(self) {
        each = [[observers copy] autorelease];
    }
    for (SOWObserver *o in each)
        [self schedule:o told:YES];
}

- (NSArray *)renderers {
    @synchronized(self) {
        return [[all copy] autorelease];
    }
}

- (void)addRenderer:(id)r {
    @synchronized(self) {
        if ([all containsObject:r]) return;
        [all addObject:r];
    }
    [r sowSetTimebase:base];
    [r sowSetFilm:film];
}

- (void)removeRenderer:(id)r atTime:(CMTime)t completionHandler:(void (^)(BOOL))done {
    BOOL had;
    @synchronized(self) {
        had = [all containsObject:r];
        if (had) {
            [[r retain] autorelease];
            [all removeObject:r];
        }
    }
    if (had) {
        [r sowSetTimebase:NULL];
        [r sowSetFilm:nil];
    }
    if (done) {
        done = [[done copy] autorelease];
        dispatch_async(dispatch_get_main_queue(), ^{ done(had); });
    }
}

// Periodic observers are also told when the clock jumps, starts or stops; boundary observers only when playing passes
// a time.
- (void)schedule:(SOWObserver *)o told:(BOOL)tell {
    double now = seconds(CMTimebaseGetTime(base)), rate = CMTimebaseGetRate(base), next = INFINITY;
    @synchronized(o) {
        if (tell) o->before = now;
    }
    if (o->periodic) {
        next = (floor(now / o->interval + 1e-6) + 1) * o->interval;
    } else {
        for (NSValue *v in o->times) {
            double t = seconds([v CMTimeValue]);
            if (t > now - 1e-4 && t < next) next = t;
        }
    }
    double wait = rate > 0 ? (next - now) / rate : INFINITY;
    dispatch_source_set_timer(o->timer,
                              isfinite(wait) && wait < 1e6
                                  ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0.0005) * 1e9))
                                  : DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 500000);
    if (tell && o->periodic) {
        CMTime t = CMTimebaseGetTime(base);
        dispatch_async(o->queue, ^{
            if (!o->dead) o->periodic(t);
        });
    }
}

- (id)observe:(SOWObserver *)o on:(dispatch_queue_t)q {
    dispatch_retain(o->queue = q ?: dispatch_get_main_queue());
    o->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, o->queue);
    __block SOWSynchronizer *me = self;
    __block SOWObserver *x = o;
    o->before = seconds(CMTimebaseGetTime(base));
    dispatch_source_set_event_handler(o->timer, ^{
        if (x->dead) return;
        [[x retain] autorelease];
        CMTime t = CMTimebaseGetTime(me->base);
        double now = seconds(t) + 0.001, from;
        @synchronized(x) {
            from = x->before;
            x->before = now;
        }
        BOOL passed = NO;
        for (NSValue *v in x->times) {
            double b = seconds([v CMTimeValue]);
            passed |= b >= from - 0.001 && b <= now;
        }
        [me schedule:x told:NO];
        if (x->periodic)
            x->periodic(t);
        else if (passed)
            x->boundary();
    });
    @synchronized(self) {
        [observers addObject:o];
    }
    [self schedule:o told:NO];
    dispatch_resume(o->timer);
    return o;
}

- (id)addPeriodicTimeObserverForInterval:(CMTime)i queue:(dispatch_queue_t)q usingBlock:(void (^)(CMTime))b {
    SOWObserver *o = [[SOWObserver new] autorelease];
    o->interval = MAX(seconds(i), 0.001);
    o->periodic = [b copy];
    return [self observe:o on:q];
}

- (id)addBoundaryTimeObserverForTimes:(NSArray *)t queue:(dispatch_queue_t)q usingBlock:(void (^)(void))b {
    SOWObserver *o = [[SOWObserver new] autorelease];
    o->times = [t copy];
    o->boundary = [b copy];
    return [self observe:o on:q];
}

- (void)removeTimeObserver:(SOWObserver *)o {
    if (![o isKindOfClass:[SOWObserver class]]) return;
    [[o retain] autorelease];
    o->dead = YES;
    dispatch_source_set_timer(o->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    @synchronized(self) {
        [observers removeObjectIdenticalTo:o];
    }
}

@end

// Whoever makes one of Darling's classes gets ours, which is a subclass, so checks for the kind of an object still
// hold.
static void stand(NSString *theirs, Class ours) {
    Class c = NSClassFromString(theirs), meta = object_getClass(c);
    SEL s = @selector(allocWithZone:);
    IMP old = class_getMethodImplementation(meta, s);
    IMP new = imp_implementationWithBlock(
        ^id(Class me, void *zone) { return ((id (*)(Class, SEL, void *))old)(me == c ? ours : me, s, zone); });
    class_replaceMethod(meta, s, new, "@@:^v");
    SEL a = @selector(alloc);
    class_replaceMethod(meta, a, imp_implementationWithBlock(^id(Class me) { return [me allocWithZone:NULL]; }), "@@:");
}

__attribute__((constructor)) static void start(void) {
    stand(@"AVSampleBufferDisplayLayer", [SOWDisplayLayer class]);
    stand(@"AVSampleBufferAudioRenderer", [SOWAudioRenderer class]);
    stand(@"AVSampleBufferRenderSynchronizer", [SOWSynchronizer class]);
}
