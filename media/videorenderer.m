// AVSampleBufferVideoRenderer and AVSampleBufferDisplayLayer: decode the pictures of a film ahead of time and show each
// at its time.
#import "renderers.h"
#import <IOSurface/IOSurface.h>

NOTE(AVSampleBufferVideoRendererDidFailToDecodeNotification)
NOTE(AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification)
NOTE(AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey)
NOTE(AVSampleBufferDisplayLayerReadyForDisplayDidChangeNotification)

// shown: as BGRA
@interface SOWFrame : NSObject {
@public
    CVPixelBufferRef pixels, shown;
    CMTime time;
    BOOL now;
}
@end

@implementation SOWFrame

- (void)dealloc {
    CVPixelBufferRelease(pixels);
    CVPixelBufferRelease(shown);
    [super dealloc];
}

@end

@interface SOWMetrics : NSObject
@property unsigned long totalNumberOfVideoFrames, numberOfDroppedVideoFrames, numberOfCorruptedVideoFrames,
    numberOfDisplayCompositedVideoFrames, numberOfNonDisplayCompositedVideoFrames;
@property double totalFrameDelay;
@end

@implementation SOWMetrics

- (unsigned long)totalNumberOfFrames {
    return self.totalNumberOfVideoFrames;
}

- (unsigned long)numberOfDroppedFrames {
    return self.numberOfDroppedVideoFrames;
}

- (unsigned long)numberOfCorruptedFrames {
    return self.numberOfCorruptedVideoFrames;
}

@end

@implementation AVSampleBufferVideoRenderer

- (instancetype)init {
    if (!(self = [super init])) return nil;
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&lock, &a);
    queue = dispatch_queue_create("sow.video", NULL);
    work = dispatch_queue_create("sow.decode", NULL);
    dispatch_queue_t first = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_set_target_queue(queue, first);
    dispatch_set_target_queue(work, first);
    waiting = [NSMutableArray new];
    frames = [NSMutableArray new];
    fresh = YES;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    __block AVSampleBufferVideoRenderer *me = self;
    dispatch_source_set_event_handler(timer, ^{ [me step]; });
    dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(timer);
    return self;
}

// work on the queue keeps us, so only the timer can still be running here
- (void)dealloc {
    dispatch_source_cancel(timer);
    dispatch_queue_t q = queue;
    dispatch_source_t t = timer;
    if (dispatch_get_current_queue() != q) dispatch_sync(q, ^{});
    dispatch_release(t);
    dispatch_release(q);
    dispatch_release(work);
    [self endSession];
    if (base) CFRelease(base);
    [ask release];
    if (asker) dispatch_release(asker);
    [waiting release];
    [frames release];
    CVPixelBufferRelease(shown);
    emptyRing(&ring);
    [film release];
    [stand release];
    [_error release];
    pthread_mutex_destroy(&lock);
    [super dealloc];
}

- (void)endSession {
    if (session) {
        VTDecompressionSessionWaitForAsynchronousFrames(session);
        VTDecompressionSessionInvalidate(session);
        CFRelease(session);
        session = NULL;
    }
    if (format) {
        CFRelease(format);
        format = NULL;
    }
}

- (void)wake {
    dispatch_async(queue, ^{ [self step]; });
}

- (void)sowSetTimebase:(CMTimebaseRef)b {
    pthread_mutex_lock(&lock);
    if (b) CFRetain(b);
    if (base) CFRelease(base);
    base = b;
    pthread_mutex_unlock(&lock);
    [self wake];
}

- (void)sowClockChanged {
    [self wake];
}

- (void)sowSetFilm:(SOWFilm *)f {
    pthread_mutex_lock(&lock);
    [film autorelease];
    film = [f retain];
    pthread_mutex_unlock(&lock);
}

- (NSDictionary *)recommendedPixelBufferAttributes {
    return @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}, SOWForRenderer : [SOWWeak to:self]};
}

- (void)sowFilmHasRoom {
    [self wake];
}

- (void)sowFilmFailed:(int32_t)code {
    [self fail:code];
}

- (void)sowFilmShows:(id)surface {
    pthread_mutex_lock(&lock);
    [stand autorelease];
    stand = [surface retain];
    CVPixelBufferRelease(shown);
    shown = NULL;
    pthread_mutex_unlock(&lock);
    [self show];
}

// Only while it plays protected samples
- (SOWFilm *)film {
    pthread_mutex_lock(&lock);
    SOWFilm *f = away ? [[film retain] autorelease] : nil;
    pthread_mutex_unlock(&lock);
    return f;
}

- (CMTimebaseRef)timebase {
    return base;
}

- (double)now {
    pthread_mutex_lock(&lock);
    double t = base ? seconds(CMTimebaseGetTime(base)) : NAN;
    pthread_mutex_unlock(&lock);
    return t;
}

static BOOL marked(CMSampleBufferRef s, NSString *key) {
    NSArray *a = (id)CMSampleBufferGetSampleAttachmentsArray(s, false);
    return a.count && [a[0][key] boolValue];
}

- (void)enqueueSampleBuffer:(CMSampleBufferRef)s {
    if (!s || SOWIsNoPicture(CMSampleBufferGetImageBuffer(s))) return;
    pthread_mutex_lock(&lock);
    BOOL protected = SOWProtection(s) != NULL;
    if (protected && film) away = YES;
    SOWFilm *f = protected ? [[film retain] autorelease] : nil;
    if (!protected) {
        [waiting addObject:(id)s];
        total++;
    }
    pthread_mutex_unlock(&lock);
    if (protected)
        [f take:s track:0 from:self];
    else
        [self wake];
}

static void decoded(void *me, void *info, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef pixels,
                    CMTime time, CMTime duration) {
    static int told;
    if ((status || !pixels) && told++ < 3) LOG("no frame: %d", (int)status);
    if (!status && pixels) [(id)me addFrame:pixels time:time now:info == (void *)1];
}

- (void)addFrame:(CVPixelBufferRef)p time:(CMTime)t now:(BOOL)now {
    SOWFrame *f = [[SOWFrame new] autorelease];
    f->pixels = CVPixelBufferRetain(p);
    f->time = t;
    f->now = now;
    pthread_mutex_lock(&lock);
    NSUInteger i = frames.count;
    while (i && CMTimeCompare(((SOWFrame *)frames[i - 1])->time, t) > 0)
        i--;
    [frames insertObject:f atIndex:i];
    pthread_mutex_unlock(&lock);
}

- (void)decode:(CMSampleBufferRef)s {
    CMTime t = SOWTimeOf(s);
    BOOL now = marked(s, (id)kCMSampleAttachmentKey_DisplayImmediately) || !base,
         hidden = marked(s, @"kCMSampleAttachmentKey_DoNotDisplay") || marked(s, @"DoNotDisplay");
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(s);
    if (image) {
        if (!hidden) [self addFrame:image time:t now:now];
        return;
    }
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s);
    if (!f || !CMSampleBufferGetDataBuffer(s)) return;
    if (!session || !format || !CMFormatDescriptionEqual(format, f)) {
        [self endSession];
        format = (void *)CFRetain(f);
        VTDecompressionOutputCallbackRecord c = {decoded, self};
        // What is shown becomes BGRA later
        OSStatus e = VTDecompressionSessionCreate(NULL, f, NULL, (CFDictionaryRef) @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        },
                                                  &c, &session);
        LOG("video decoder for %.4s: %d", (char *)&(FourCharCode){CFSwapInt32(CMFormatDescriptionGetMediaSubType(f))},
            (int)e);
        if (e) {
            session = NULL;
            [self fail:e];
            return;
        }
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{ takeBuffers(); });
    forUs = YES;
    VTDecodeInfoFlags info;
    OSStatus e = VTDecompressionSessionDecodeFrame(session, s, hidden ? kVTDecodeFrame_DoNotOutputFrame : 0,
                                                   (void *)(long)now, &info);
    forUs = NO;
    failures = e ? failures + 1 : 0;
    if (failures == 1) LOG("frame refused: %d", (int)e);
    if (failures == 10) [self fail:e];
}

- (void)fail:(OSStatus)code {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *e = [NSError errorWithDomain:AVFoundationErrorDomain
                                         code:-11821
                                     userInfo:@{
                                         NSUnderlyingErrorKey : [NSError errorWithDomain:NSOSStatusErrorDomain
                                                                                    code:code
                                                                                userInfo:nil]
                                     }];
        self.status = 2;
        self.error = e;
        [[NSNotificationCenter defaultCenter]
            postNotificationName:note_AVSampleBufferVideoRendererDidFailToDecodeNotification
                          object:self
                        userInfo:@{note_AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey : e}];
    });
}

- (BOOL)isReadyForMoreMediaData {
    SOWFilm *f = self.film;
    if (f) return [f roomFor:0];
    pthread_mutex_lock(&lock);
    BOOL r = waiting.count < 30 && frames.count < 24;
    pthread_mutex_unlock(&lock);
    return r;
}

- (BOOL)hasSufficientMediaDataForReliablePlaybackStart {
    pthread_mutex_lock(&lock);
    BOOL r = waiting.count + frames.count > 0 || shown || (away && [film holds:0]);
    pthread_mutex_unlock(&lock);
    return r;
}

// Pictures leave at the screen's refreshes, each at the one nearest to its time: then those of a film with 60 a
// second stay on a screen with 144 for two and three refreshes in turn, and a little delay on the way to the window
// changes nothing.
extern double SOWNearestRefresh(double t, double *period);

// Two queues: `work` decodes ahead, `queue` shows the picture whose time has come, makes the next one ready and
// sleeps until then. So a picture neither waits for the decoding of the next, nor comes sooner because a new one has
// arrived. Only what is shown becomes BGRA: a film that is behind has no time for pictures that nobody sees.
// seconds until a picture leaves
static double until(double t, double now, double rate) {
    double period, at = CACurrentMediaTime(), wait = (t - now) / rate, then = SOWNearestRefresh(at + wait, &period);
    return period && fabs(wait) < 1 ? then - at : wait;
}

- (void)feed {
    pthread_mutex_lock(&lock);
    BOOL go = !feeding;
    feeding = YES;
    pthread_mutex_unlock(&lock);
    if (go) {
        dispatch_async(work, ^{
            // One for each picture: with one around all, a film that was behind kept every picture (3 MB), and freeing
            // them stopped the decoding for seconds
            for (;;) {
                @autoreleasepool {
                    pthread_mutex_lock(&lock);
                    int g = generation;
                    id s = frames.count < 12 ? [[waiting firstObject] retain] : nil;
                    if (s)
                        [waiting removeObjectAtIndex:0];
                    else
                        feeding = NO;
                    void (^more)(void) = ask && waiting.count < 30 && frames.count < 24 && (!away || [film roomFor:0])
                                             ? [ask retain]
                                             : nil;
                    dispatch_queue_t on = asker;
                    if (more) dispatch_retain(on);
                    pthread_mutex_unlock(&lock);
                    if (more) {
                        dispatch_async(on, ^{
                            if ([self asksWith:more]) more();
                        });
                        [more release];
                        dispatch_release(on);
                    }
                    if (!s) break;
                    if (g != sessionGeneration) {
                        [self endSession];
                        sessionGeneration = g;
                    }
                    [self decode:(CMSampleBufferRef)s];
                    [s release];
                    dispatch_async(queue, ^{ [self step]; });
                }
            }
        });
    }
}

- (void)step {
    @autoreleasepool {
        double now = self.now, wait = INFINITY, rate = base ? CMTimebaseGetRate(base) : 0;
        SOWFrame *f = nil;
        pthread_mutex_lock(&lock);
        int g = generation;
        while (frames.count) {
            SOWFrame *n = frames[0];
            double t = seconds(n->time), left = n->now || isnan(now) || isnan(t) ? 0
                                                : rate > 0                       ? until(t, now, rate)
                                                                                 : t - now;
            if (left > (rate > 0 ? 0.0005 : 0.002) && (f || !fresh)) {
                if (rate > 0) wait = left;
                break;
            }
            if (f) dropped++;
            f = [[n retain] autorelease];
            [frames removeObjectAtIndex:0];
            // On the way to the right place, or far behind: not a film played too fast
            if (left < -0.05 && rate > 0 && waiting.count && wall() - last < (fresh ? 0.5 : 0.1)) {
                dropped++;
                f = nil;
                continue;
            }
            if (fresh) {
                fresh = NO;
                if (left > 0) {
                    if (frames.count && rate > 0) wait = until(seconds(((SOWFrame *)frames[0])->time), now, rate);
                    break;
                }
            }
        }
        pthread_mutex_unlock(&lock);
        [self feed];
        if (f) {
            LOG("picture %.3f at %.3f, wall %.4f, %d waiting, %d ready", seconds(f->time), now, CACurrentMediaTime(),
                (int)waiting.count, (int)frames.count);
            CVPixelBufferRef b = f->shown ? CVPixelBufferRetain(f->shown) : copyAsBGRA(f->pixels, &ring);
            if (!b) LOG("frame not usable");
            pthread_mutex_lock(&lock);
            if (b && g == generation) {
                CVPixelBufferRelease(shown);
                shown = CVPixelBufferRetain(b);
                last = wall();
            }
            pthread_mutex_unlock(&lock);
            CVPixelBufferRelease(b);
            if (b) [self show];
            pthread_mutex_lock(&lock);
            f = rate > 0 && frames.count ? [[frames[0] retain] autorelease] : nil;
            pthread_mutex_unlock(&lock);
            if (f && !f->shown) {
                double began = CACurrentMediaTime();
                f->shown = copyAsBGRA(f->pixels, &ring);
                wait -= CACurrentMediaTime() - began;
            }
        }
        dispatch_source_set_timer(timer,
                                  isinf(wait) ? DISPATCH_TIME_FOREVER
                                              : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0.0002) * 1e9)),
                                  DISPATCH_TIME_FOREVER, 200000);
    }
}

- (BOOL)asksWith:(id)block {
    pthread_mutex_lock(&lock);
    BOOL r = ask == block;
    pthread_mutex_unlock(&lock);
    return r;
}

// Layers belong to the main thread; if it is busy, frames in between are left out
- (void)show {
    pthread_mutex_lock(&lock);
    BOOL go = !showing;
    showing = YES;
    pthread_mutex_unlock(&lock);
    if (!go) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&lock);
        showing = NO;
        CVPixelBufferRef p = CVPixelBufferRetain(shown);
        id s = p ? nil : [[stand retain] autorelease];
        CALayer *l = [layer retain], *o = [told ?: layer retain];
        pthread_mutex_unlock(&lock);
        if ((p || s) && l) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            l.contents = p ? (id)CVPixelBufferGetIOSurface(p) : s;
            [CATransaction commit];
            if ([o respondsToSelector:@selector(sowDidShow)]) [o performSelector:@selector(sowDidShow)];
        }
        CVPixelBufferRelease(p);
        [l release];
        [o release];
    });
}

- (void)flush {
    LOG("flush at %.3f", self.now);
    [self.film flush:0];
    pthread_mutex_lock(&lock);
    away = NO;
    [waiting removeAllObjects];
    [frames removeAllObjects];
    generation++;
    fresh = YES;
    last = wall();
    CALayer *l = [layer retain];
    pthread_mutex_unlock(&lock);
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([l respondsToSelector:@selector(sowDidFlush)]) [l performSelector:@selector(sowDidFlush)];
        [l release];
    });
    if (self.error) {
        self.error = nil;
        self.status = 0;
    }
    [self wake];
}

- (void)flushWithRemovalOfDisplayedImage:(BOOL)remove completionHandler:(void (^)(void))done {
    [self flush];
    if (remove) {
        pthread_mutex_lock(&lock);
        CVPixelBufferRelease(shown);
        shown = NULL;
        [stand autorelease];
        stand = nil;
        pthread_mutex_unlock(&lock);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (remove) layer.contents = nil;
        if (done) done();
    });
}

- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))block {
    pthread_mutex_lock(&lock);
    id old = ask;
    dispatch_queue_t oldQueue = asker;
    ask = [block copy];
    dispatch_retain(asker = q);
    pthread_mutex_unlock(&lock);
    [old release];
    if (oldQueue) dispatch_release(oldQueue);
    [self wake];
}

- (void)stopRequestingMediaData {
    pthread_mutex_lock(&lock);
    id old = ask;
    ask = nil;
    pthread_mutex_unlock(&lock);
    [old autorelease];
}

- (void)sowSetLayer:(CALayer *)l owner:(CALayer *)o {
    pthread_mutex_lock(&lock);
    layer = l;
    told = o;
    BOOL some = shown || stand;
    pthread_mutex_unlock(&lock);
    if (l && some) [self show];
}

// While the asker keeps it, the ring leaves it alone
- (CVPixelBufferRef)copyDisplayedPixelBuffer {
    pthread_mutex_lock(&lock);
    CVPixelBufferRef p = CVPixelBufferRetain(shown);
    pthread_mutex_unlock(&lock);
    return p;
}

- (id)videoPerformanceMetrics {
    SOWMetrics *m = [[SOWMetrics new] autorelease];
    pthread_mutex_lock(&lock);
    m.totalNumberOfVideoFrames = total + (film ? film->pictures + film->dropped : 0);
    m.numberOfDroppedVideoFrames = dropped + (film ? film->dropped : 0);
    pthread_mutex_unlock(&lock);
    return m;
}

- (void)loadVideoPerformanceMetricsWithCompletionHandler:(void (^)(id))done {
    done(self.videoPerformanceMetrics);
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    NSMethodSignature *m = [super methodSignatureForSelector:s];
    if (!m) {
        LOG("video renderer: %s is missing", sel_getName(s));
        m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
    }
    return m;
}

// Hints that allow showing a picture earlier
- (void)expectMinimumUpcomingSampleBufferPresentationTime:(CMTime)t {
}

- (void)expectMonotonicallyIncreasingUpcomingSampleBufferPresentationTimes {
}

- (void)resetUpcomingSampleBufferPresentationTimeExpectations {
}

- (void)forwardInvocation:(NSInvocation *)i {
    void *none = NULL;
    [i setReturnValue:&none];
}

@end

@implementation SOWDisplayLayer

- (instancetype)init {
    if ((self = [super init])) {
        renderer = [AVSampleBufferVideoRenderer new];
        renderer->layer = self;
        self.contentsGravity = kCAGravityResizeAspect;
        self.opaque = NO;
    }
    return self;
}

// super stops the renderer once more
- (void)dealloc {
    renderer->layer = nil;
    [renderer release];
    renderer = nil;
    [super dealloc];
}

- (id)sampleBufferRenderer {
    return renderer;
}

- (void)setVideoGravity:(NSString *)g {
    [super setVideoGravity:g];
    self.contentsGravity = [g isEqualToString:AVLayerVideoGravityResize]             ? kCAGravityResize
                           : [g isEqualToString:AVLayerVideoGravityResizeAspectFill] ? kCAGravityResizeAspectFill
                                                                                     : kCAGravityResizeAspect;
}

- (BOOL)isReadyForDisplay {
    return ready;
}

- (void)sowDidShow {
    if (ready) return;
    [self willChangeValueForKey:@"readyForDisplay"];
    ready = YES;
    [self didChangeValueForKey:@"readyForDisplay"];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:note_AVSampleBufferDisplayLayerReadyForDisplayDidChangeNotification
                      object:self];
}

// WebKit ends a seek at the next frame that makes it ready
- (void)sowDidFlush {
    if (!ready) return;
    [self willChangeValueForKey:@"readyForDisplay"];
    ready = NO;
    [self didChangeValueForKey:@"readyForDisplay"];
}

- (void)sowSetTimebase:(CMTimebaseRef)b {
    [renderer sowSetTimebase:b];
}

- (void)sowClockChanged {
    [renderer sowClockChanged];
}

- (void)sowSetFilm:(SOWFilm *)f {
    [renderer sowSetFilm:f];
}

- (void)setControlTimebase:(CMTimebaseRef)b {
    [renderer sowSetTimebase:b];
}

- (CMTimebaseRef)controlTimebase {
    return renderer.timebase;
}

- (CMTimebaseRef)timebase {
    return renderer.timebase;
}

- (void)enqueueSampleBuffer:(CMSampleBufferRef)s {
    [renderer enqueueSampleBuffer:s];
}

- (void)flush {
    [renderer flush];
}

- (NSDictionary *)recommendedPixelBufferAttributes {
    return renderer.recommendedPixelBufferAttributes;
}

- (void)flushAndRemoveImage {
    [renderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
}

- (void)flushWithRemovalOfDisplayedImage:(BOOL)r completionHandler:(void (^)(void))d {
    [renderer flushWithRemovalOfDisplayedImage:r completionHandler:d];
}

- (BOOL)isReadyForMoreMediaData {
    return renderer.isReadyForMoreMediaData;
}

- (BOOL)hasSufficientMediaDataForReliablePlaybackStart {
    return renderer.hasSufficientMediaDataForReliablePlaybackStart;
}

- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))b {
    [renderer requestMediaDataWhenReadyOnQueue:q usingBlock:b];
}

- (void)stopRequestingMediaData {
    [renderer stopRequestingMediaData];
}

- (CVPixelBufferRef)copyDisplayedPixelBuffer {
    return [renderer copyDisplayedPixelBuffer];
}

- (id)videoPerformanceMetrics {
    return renderer.videoPerformanceMetrics;
}

- (NSError *)error {
    return renderer.error;
}

- (AVQueuedSampleBufferRenderingStatus)status {
    return renderer.status;
}

- (BOOL)requiresFlushToResumeDecoding {
    return NO;
}

- (BOOL)outputObscuredDueToInsufficientExternalProtection {
    return NO;
}

@end
