// Shows video frames and plays sound at their times. WebKit hands over sample buffers, compressed or already decoded, ahead of time; a
// synchronizer owns the clock. Darling's classes show a frame as soon as it comes and take plain sound only, so WebKit gets these instead.
#import "media.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

@protocol SOWClocked - (void)sowSetTimebase:(CMTimebaseRef)b; - (void)sowClockChanged; @end
#define NOTE(name) static NSString *const note_##name = @#name; TABLE(name, &note_##name)
NOTE(AVSampleBufferVideoRendererDidFailToDecodeNotification) NOTE(AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification) NOTE(AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey)
NOTE(AVSampleBufferDisplayLayerReadyForDisplayDidChangeNotification) NOTE(AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification)

#pragma mark Pixels

static CVPixelBufferRef newFrame(size_t w, size_t h) {
    CVPixelBufferRef b = NULL; CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (CFDictionaryRef)@{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} }, &b); return b;
}
// One row of Y'CbCr with half-width color to BGRA, in 1/64 steps so that 16 bits are enough and the compiler can do many pixels at once.
static void row(const uint8_t *restrict y, const uint8_t *restrict cb, const uint8_t *restrict cr, int step, uint8_t *restrict out, size_t w, const short k[6]) {
    short u[16], v[16];
    for (size_t x = 0; x < w; x += 16) {
        size_t n = MIN(16, w - x); for (size_t i = 0; i < n; i++) { size_t c = (x + i) / 2 * step; u[i] = cb[c] - 128; v[i] = cr[c] - 128; }
        for (size_t i = 0; i < n; i++) {
            int l = (y[x + i] - k[0]) * k[1] + 32, b = (l + u[i] * k[2]) >> 6, g = (l - u[i] * k[3] - v[i] * k[4]) >> 6, r = (l + v[i] * k[5]) >> 6;
            uint8_t *o = out + (x + i) * 4; o[0] = b < 0 ? 0 : b > 255 ? 255 : b; o[1] = g < 0 ? 0 : g > 255 ? 255 : g; o[2] = r < 0 ? 0 : r > 255 ? 255 : r; o[3] = 255;
        }
    }
}
// The same frame as BGRA in an IOSurface, which a layer can show in another process.
CVPixelBufferRef SOWCopyAsBGRA(CVPixelBufferRef in) {
    OSType f = CVPixelBufferGetPixelFormatType(in); if (f == kCVPixelFormatType_32BGRA && CVPixelBufferGetIOSurface(in)) return CVPixelBufferRetain(in);
    size_t w = CVPixelBufferGetWidth(in), h = CVPixelBufferGetHeight(in); CVPixelBufferRef out = newFrame(w, h); if (!out) return NULL;
    BOOL planar = f == 'y420' || f == 'f420', pair = f == '420v' || f == '420f', deep = f == 'x420' || f == 'xf20', full = f == 'f420' || f == '420f' || f == 'xf20', ok = YES;
    CFTypeRef matrix = CVBufferGetAttachment(in, kCVImageBufferYCbCrMatrixKey, NULL); BOOL hd = matrix ? !CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) : h > 576;
    static const short tables[4][6] = { { 16, 75, 129, 25, 52, 102 }, { 0, 64, 113, 22, 46, 90 }, { 16, 75, 135, 14, 34, 115 }, { 0, 64, 119, 12, 30, 101 } }; const short *k = tables[hd * 2 + full];
    CVPixelBufferLockBaseAddress(in, kCVPixelBufferLock_ReadOnly); CVPixelBufferLockBaseAddress(out, 0);
    uint8_t *to = CVPixelBufferGetBaseAddress(out); size_t line = CVPixelBufferGetBytesPerRow(out);
    if (planar || pair || deep) {
        const uint8_t *p[3] = { 0 }; size_t s[3] = { 0 }; for (int i = 0; i < (planar ? 3 : 2); i++) p[i] = CVPixelBufferGetBaseAddressOfPlane(in, i), s[i] = CVPixelBufferGetBytesPerRowOfPlane(in, i);
        uint8_t *narrow = deep ? malloc(w * 2 + 32) : NULL;
        for (size_t y = 0; y < h && p[0] && p[1]; y++) {
            const uint8_t *l = p[0] + y * s[0], *c = p[1] + y / 2 * s[1], *d = planar ? p[2] + y / 2 * s[2] : c + 1;
            if (deep) { for (size_t x = 0; x < w; x++) narrow[x] = l[x * 2 + 1]; for (size_t x = 0; x < (w + 1) / 2 * 2; x++) narrow[w + x] = c[x * 2 + 1]; l = narrow; c = narrow + w; d = c + 1; }  // the high byte of 10 bits
            row(l, c, d, planar ? 1 : 2, to + y * line, w, k);
        }
        free(narrow);
    } else if (f == kCVPixelFormatType_32BGRA) for (size_t y = 0; y < h; y++) memcpy(to + y * line, (char *)CVPixelBufferGetBaseAddress(in) + y * CVPixelBufferGetBytesPerRow(in), w * 4);
    else { ok = NO; static OSType told; if (told != f) { told = f; LOG("frames of kind %c%c%c%c cannot be shown", f >> 24, f >> 16, f >> 8, f); } }
    CVPixelBufferUnlockBaseAddress(out, 0); CVPixelBufferUnlockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    if (!ok) { CVPixelBufferRelease(out); return NULL; } return out;
}

#pragma mark Video

@interface SOWFrame : NSObject { @public CVPixelBufferRef pixels; CMTime time; BOOL now; } @end
@implementation SOWFrame - (void)dealloc { CVPixelBufferRelease(pixels); [super dealloc]; } @end

@interface SOWMetrics : NSObject @property unsigned long totalNumberOfVideoFrames, numberOfDroppedVideoFrames, numberOfCorruptedVideoFrames, numberOfDisplayCompositedVideoFrames, numberOfNonDisplayCompositedVideoFrames; @property double totalFrameDelay; @end
@implementation SOWMetrics - (unsigned long)totalNumberOfFrames { return self.totalNumberOfVideoFrames; } - (unsigned long)numberOfDroppedFrames { return self.numberOfDroppedVideoFrames; } - (unsigned long)numberOfCorruptedFrames { return self.numberOfCorruptedVideoFrames; } @end

@interface AVSampleBufferVideoRenderer : NSObject <SOWClocked> {
    pthread_mutex_t lock; dispatch_queue_t queue, asker; void (^ask)(void); dispatch_source_t timer; CMTimebaseRef base;
    NSMutableArray *waiting, *frames; CVPixelBufferRef shown; VTDecompressionSessionRef session; CMFormatDescriptionRef format; int failures, generation, sessionGeneration; unsigned long total, dropped; BOOL fresh, showing;
@public CALayer *layer, *told;  // not kept: the layer keeps us and clears this; told: who hears that a frame is shown, if not the layer
}
@property (nonatomic, retain) NSError *error; @property (nonatomic) long status; @property (nonatomic) BOOL preventsDisplaySleepDuringVideoPlayback, preventsAutomaticBackgroundingDuringVideoPlayback, preventsCapture, requiresFlushToResumeDecoding;
@property (nonatomic) BOOL outputObscuredDueToInsufficientExternalProtection;
@end
@implementation AVSampleBufferVideoRenderer
- (instancetype)init {
    if (!(self = [super init])) return nil;
    pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&lock, &a);
    queue = dispatch_queue_create("sow.video", NULL); waiting = [NSMutableArray new]; frames = [NSMutableArray new]; fresh = YES;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue); __block AVSampleBufferVideoRenderer *me = self;
    dispatch_source_set_event_handler(timer, ^{ [me step]; }); dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); dispatch_resume(timer); return self;
}
- (void)dealloc {  // work on the queue keeps us, so only the timer can still be running here
    dispatch_source_cancel(timer); dispatch_queue_t q = queue; dispatch_source_t t = timer; if (dispatch_get_current_queue() != q) dispatch_sync(q, ^{}); dispatch_release(t); dispatch_release(q);
    [self endSession]; if (base) CFRelease(base); [ask release]; if (asker) dispatch_release(asker); [waiting release]; [frames release]; CVPixelBufferRelease(shown); [_error release]; pthread_mutex_destroy(&lock); [super dealloc];
}
- (void)endSession { if (session) { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session); CFRelease(session); session = NULL; } if (format) { CFRelease(format); format = NULL; } }
- (void)wake { dispatch_async(queue, ^{ [self step]; }); }
- (void)sowSetTimebase:(CMTimebaseRef)b { pthread_mutex_lock(&lock); if (b) CFRetain(b); if (base) CFRelease(base); base = b; pthread_mutex_unlock(&lock); [self wake]; }
- (void)sowClockChanged { [self wake]; }
- (CMTimebaseRef)timebase { return base; }
- (double)now { pthread_mutex_lock(&lock); double t = base ? seconds(CMTimebaseGetTime(base)) : NAN; pthread_mutex_unlock(&lock); return t; }

static BOOL marked(CMSampleBufferRef s, NSString *key) { NSArray *a = (id)CMSampleBufferGetSampleAttachmentsArray(s, false); return a.count && [a[0][key] boolValue]; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)s {
    if (!s) return; pthread_mutex_lock(&lock); [waiting addObject:(id)s]; total++; pthread_mutex_unlock(&lock); [self wake];
}
static void decoded(void *me, void *info, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef pixels, CMTime time, CMTime duration) { if (!status && pixels) [(id)me addFrame:pixels time:time now:info == (void *)1]; }
- (void)addFrame:(CVPixelBufferRef)p time:(CMTime)t now:(BOOL)now {
    CVPixelBufferRef b = SOWCopyAsBGRA(p); if (!b) return; SOWFrame *f = [[SOWFrame new] autorelease]; f->pixels = b; f->time = t; f->now = now;
    pthread_mutex_lock(&lock); NSUInteger i = frames.count; while (i && CMTimeCompare(((SOWFrame *)frames[i - 1])->time, t) > 0) i--; [frames insertObject:f atIndex:i]; pthread_mutex_unlock(&lock);
}
- (void)decode:(CMSampleBufferRef)s {
    CMTime t = SOWTimeOf(s); BOOL now = marked(s, (id)kCMSampleAttachmentKey_DisplayImmediately) || !base, hidden = marked(s, @"kCMSampleAttachmentKey_DoNotDisplay") || marked(s, @"DoNotDisplay");
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(s); if (image) { if (!hidden) [self addFrame:image time:t now:now]; return; }
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s); if (!f || !CMSampleBufferGetDataBuffer(s)) return;
    if (!session || !format || !CMFormatDescriptionEqual(format, f)) {
        [self endSession]; format = (void *)CFRetain(f); VTDecompressionOutputCallbackRecord c = { decoded, self };
        OSStatus e = VTDecompressionSessionCreate(NULL, f, NULL, (CFDictionaryRef)@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferIOSurfacePropertiesKey: @{} }, &c, &session);
        LOG("video decoder for %.4s: %d", (char *)&(FourCharCode) { CFSwapInt32(CMFormatDescriptionGetMediaSubType(f)) }, (int)e); if (e) { session = NULL; [self fail:e]; return; }
    }
    VTDecodeInfoFlags info; OSStatus e = VTDecompressionSessionDecodeFrame(session, s, hidden ? kVTDecodeFrame_DoNotOutputFrame : 0, (void *)(long)now, &info); failures = e ? failures + 1 : 0; if (failures == 10) [self fail:e];
}
- (void)fail:(OSStatus)code {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *e = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:@{ NSUnderlyingErrorKey: [NSError errorWithDomain:NSOSStatusErrorDomain code:code userInfo:nil] }]; self.status = 2; self.error = e;
        [[NSNotificationCenter defaultCenter] postNotificationName:note_AVSampleBufferVideoRendererDidFailToDecodeNotification object:self userInfo:@{ note_AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey: e }];
    });
}
- (BOOL)isReadyForMoreMediaData { pthread_mutex_lock(&lock); BOOL r = waiting.count < 30 && frames.count < 24; pthread_mutex_unlock(&lock); return r; }
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart { pthread_mutex_lock(&lock); BOOL r = waiting.count + frames.count > 0 || shown; pthread_mutex_unlock(&lock); return r; }

// On the queue: decode ahead, show the frame whose time has come, sleep until the next one.
- (void)step { @autoreleasepool {
    pthread_mutex_lock(&lock); int g = generation; pthread_mutex_unlock(&lock); if (g != sessionGeneration) { [self endSession]; sessionGeneration = g; }
    for (;;) {
        pthread_mutex_lock(&lock); id s = frames.count < 12 && g == generation ? [[waiting firstObject] retain] : nil; if (s) [waiting removeObjectAtIndex:0]; pthread_mutex_unlock(&lock);
        if (!s) break; [self decode:(CMSampleBufferRef)s]; [s release];
    }
    double now = self.now, wait = INFINITY, rate = base ? CMTimebaseGetRate(base) : 0; SOWFrame *f = nil; pthread_mutex_lock(&lock);
    while (frames.count && g == generation) {
        SOWFrame *n = frames[0]; double t = seconds(n->time); if (!(n->now || isnan(now) || isnan(t) || t <= now + 0.002 || (fresh && !f))) { if (rate > 0) wait = (t - now) / rate; break; }
        if (f && !fresh) dropped++; f = [[n retain] autorelease]; [frames removeObjectAtIndex:0]; if (fresh) { fresh = NO; if (!isnan(now) && t > now) { if (frames.count && rate > 0) wait = (seconds(((SOWFrame *)frames[0])->time) - now) / rate; break; } }
    }
    if (f) { CVPixelBufferRelease(shown); shown = CVPixelBufferRetain(f->pixels); }
    void (^more)(void) = ask && waiting.count < 30 && frames.count < 24 ? [ask retain] : nil; dispatch_queue_t on = asker; if (more) dispatch_retain(on); pthread_mutex_unlock(&lock);
    if (f) [self show];
    dispatch_source_set_timer(timer, isinf(wait) ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0.001) * 1e9)), DISPATCH_TIME_FOREVER, 1000000);
    if (more) { dispatch_async(on, ^{ if ([self asksWith:more]) more(); }); [more release]; dispatch_release(on); }
} }
- (BOOL)asksWith:(id)block { pthread_mutex_lock(&lock); BOOL r = ask == block; pthread_mutex_unlock(&lock); return r; }
- (void)show {  // layers belong to the main thread; if it is busy, frames in between are left out
    pthread_mutex_lock(&lock); BOOL go = !showing; showing = YES; pthread_mutex_unlock(&lock); if (!go) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&lock); showing = NO; CVPixelBufferRef p = CVPixelBufferRetain(shown); CALayer *l = [layer retain], *o = [told ?: layer retain]; pthread_mutex_unlock(&lock);
        if (p && l) { [CATransaction begin]; [CATransaction setDisableActions:YES]; l.contents = (id)CVPixelBufferGetIOSurface(p); [CATransaction commit]; if ([o respondsToSelector:@selector(sowDidShow)]) [o performSelector:@selector(sowDidShow)]; }
        CVPixelBufferRelease(p); [l release]; [o release];
    });
}
- (void)flush { pthread_mutex_lock(&lock); [waiting removeAllObjects]; [frames removeAllObjects]; generation++; fresh = YES; CALayer *l = [layer retain]; pthread_mutex_unlock(&lock); dispatch_async(dispatch_get_main_queue(), ^{ if ([l respondsToSelector:@selector(sowDidFlush)]) [l performSelector:@selector(sowDidFlush)]; [l release]; }); if (self.error) { self.error = nil; self.status = 0; } [self wake]; }
- (void)flushWithRemovalOfDisplayedImage:(BOOL)remove completionHandler:(void (^)(void))done {
    [self flush]; if (remove) { pthread_mutex_lock(&lock); CVPixelBufferRelease(shown); shown = NULL; pthread_mutex_unlock(&lock); }
    dispatch_async(dispatch_get_main_queue(), ^{ if (remove) layer.contents = nil; if (done) done(); });
}
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))block {
    pthread_mutex_lock(&lock); id old = ask; dispatch_queue_t oldQueue = asker; ask = [block copy]; dispatch_retain(asker = q); pthread_mutex_unlock(&lock); [old release]; if (oldQueue) dispatch_release(oldQueue); [self wake];
}
- (void)stopRequestingMediaData { pthread_mutex_lock(&lock); id old = ask; ask = nil; pthread_mutex_unlock(&lock); [old autorelease]; }
- (void)sowSetLayer:(CALayer *)l owner:(CALayer *)o { pthread_mutex_lock(&lock); layer = l; told = o; BOOL some = shown != NULL; pthread_mutex_unlock(&lock); if (l && some) [self show]; }
- (CVPixelBufferRef)copyDisplayedPixelBuffer { pthread_mutex_lock(&lock); CVPixelBufferRef p = CVPixelBufferRetain(shown); pthread_mutex_unlock(&lock); return p; }
- (id)videoPerformanceMetrics { SOWMetrics *m = [[SOWMetrics new] autorelease]; m.totalNumberOfVideoFrames = total; m.numberOfDroppedVideoFrames = dropped; return m; }
- (void)loadVideoPerformanceMetricsWithCompletionHandler:(void (^)(id))done { done(self.videoPerformanceMetrics); }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { NSMethodSignature *m = [super methodSignatureForSelector:s]; if (!m) { LOG("video renderer: %s is missing", sel_getName(s)); m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"]; } return m; }
- (void)forwardInvocation:(NSInvocation *)i { void *none = NULL; [i setReturnValue:&none]; }
@end

@interface SOWDisplayLayer : AVSampleBufferDisplayLayer <SOWClocked> { AVSampleBufferVideoRenderer *renderer; BOOL ready; } @end
@implementation SOWDisplayLayer
- (instancetype)init { if ((self = [super init])) { renderer = [AVSampleBufferVideoRenderer new]; renderer->layer = self; self.contentsGravity = kCAGravityResizeAspect; self.opaque = NO; } return self; }
- (void)dealloc { renderer->layer = nil; [renderer release]; [super dealloc]; }
- (id)sampleBufferRenderer { return renderer; }
- (void)setVideoGravity:(NSString *)g { [super setVideoGravity:g]; self.contentsGravity = [g isEqualToString:AVLayerVideoGravityResize] ? kCAGravityResize : [g isEqualToString:AVLayerVideoGravityResizeAspectFill] ? kCAGravityResizeAspectFill : kCAGravityResizeAspect; }
- (BOOL)isReadyForDisplay { return ready; }
- (void)sowDidShow { if (ready) return; [self willChangeValueForKey:@"readyForDisplay"]; ready = YES; [self didChangeValueForKey:@"readyForDisplay"]; [[NSNotificationCenter defaultCenter] postNotificationName:note_AVSampleBufferDisplayLayerReadyForDisplayDidChangeNotification object:self]; }
- (void)sowDidFlush { if (!ready) return; [self willChangeValueForKey:@"readyForDisplay"]; ready = NO; [self didChangeValueForKey:@"readyForDisplay"]; }  // WebKit ends a seek at the next frame that makes it ready
- (void)sowSetTimebase:(CMTimebaseRef)b { [renderer sowSetTimebase:b]; }
- (void)sowClockChanged { [renderer sowClockChanged]; }
- (void)setControlTimebase:(CMTimebaseRef)b { [renderer sowSetTimebase:b]; }
- (CMTimebaseRef)controlTimebase { return renderer.timebase; }
- (CMTimebaseRef)timebase { return renderer.timebase; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)s { [renderer enqueueSampleBuffer:s]; }
- (void)flush { [renderer flush]; }
- (void)flushAndRemoveImage { [renderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil]; }
- (void)flushWithRemovalOfDisplayedImage:(BOOL)r completionHandler:(void (^)(void))d { [renderer flushWithRemovalOfDisplayedImage:r completionHandler:d]; }
- (BOOL)isReadyForMoreMediaData { return renderer.isReadyForMoreMediaData; }
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart { return renderer.hasSufficientMediaDataForReliablePlaybackStart; }
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))b { [renderer requestMediaDataWhenReadyOnQueue:q usingBlock:b]; }
- (void)stopRequestingMediaData { [renderer stopRequestingMediaData]; }
- (CVPixelBufferRef)copyDisplayedPixelBuffer { return [renderer copyDisplayedPixelBuffer]; }
- (id)videoPerformanceMetrics { return renderer.videoPerformanceMetrics; }
- (NSError *)error { return renderer.error; }
- (AVQueuedSampleBufferRenderingStatus)status { return renderer.status; }
- (BOOL)requiresFlushToResumeDecoding { return NO; }
- (BOOL)outputObscuredDueToInsufficientExternalProtection { return NO; }
@end

#pragma mark Sound

#define RATE 48000
struct sound { struct sound *next; double time; long frames; float s[]; };  // stereo
@interface SOWAudioRenderer : AVSampleBufferAudioRenderer <SOWClocked> {
    pthread_mutex_t lock; dispatch_queue_t queue, asker; void (^ask)(void); dispatch_source_t timer; CMTimebaseRef base; NSMutableArray *waiting; AudioConverterRef converter; CMFormatDescriptionRef format;
    struct sound *first, *last; double expected, playhead; AudioUnit unit; BOOL running, noDevice; float loud; BOOL quiet; int generation, seen; const uint8_t *input; const AudioStreamPacketDescription *packets; long inputPackets, given; size_t packetSize, inputSize; AudioStreamPacketDescription one;
}
@property (nonatomic, retain) NSError *error; @property (nonatomic, copy) NSString *audioTimePitchAlgorithm, *audioOutputDeviceUniqueID; @property (nonatomic) long status;
@end
@implementation SOWAudioRenderer
@synthesize error = myError, audioTimePitchAlgorithm = pitch, audioOutputDeviceUniqueID = device, status = myStatus;
- (instancetype)init {
    if (!(self = [super init])) return nil; pthread_mutex_init(&lock, NULL); queue = dispatch_queue_create("sow.sound", NULL); waiting = [NSMutableArray new]; loud = 1; expected = NAN; playhead = NAN;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue); __block SOWAudioRenderer *me = self; dispatch_source_set_event_handler(timer, ^{ [me step]; });
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 50000000, 5000000); dispatch_resume(timer); return self;
}
- (void)dealloc {
    dispatch_source_cancel(timer); if (dispatch_get_current_queue() != queue) dispatch_sync(queue, ^{}); [self stopUnit]; dispatch_release(timer); dispatch_release(queue); [self drop]; if (converter) AudioConverterDispose(converter);
    if (format) CFRelease(format); if (base) CFRelease(base); [ask release]; if (asker) dispatch_release(asker); [waiting release]; [myError release]; [pitch release]; [device release]; pthread_mutex_destroy(&lock); [super dealloc];
}
- (void)drop { while (first) { struct sound *n = first->next; free(first); first = n; } last = NULL; }
- (void)stopUnit { if (unit) { AudioOutputUnitStop(unit); AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit); unit = NULL; } running = NO; }
- (void)wake { dispatch_async(queue, ^{ [self step]; }); }
- (void)sowSetTimebase:(CMTimebaseRef)b { pthread_mutex_lock(&lock); if (b) CFRetain(b); if (base) CFRelease(base); base = b; pthread_mutex_unlock(&lock); [self wake]; }
- (void)sowClockChanged { [self wake]; }
- (CMTimebaseRef)timebase { return base; }
- (float)volume { return loud; } - (void)setVolume:(float)v { loud = v; } - (BOOL)isMuted { return quiet; } - (void)setMuted:(BOOL)m { quiet = m; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)s { if (!s) return; pthread_mutex_lock(&lock); [waiting addObject:(id)s]; pthread_mutex_unlock(&lock); [self wake]; }

static OSStatus feed(AudioConverterRef c, UInt32 *n, AudioBufferList *out, AudioStreamPacketDescription **d, void *info) {
    SOWAudioRenderer *me = info; long left = me->inputPackets - me->given; if (left <= 0) { *n = 0; return 1; }  // "no more for now"
    if (me->packets) {
        const AudioStreamPacketDescription *p = me->packets + me->given; out->mBuffers[0].mData = (void *)(me->input + p->mStartOffset); out->mBuffers[0].mDataByteSize = p->mDataByteSize;
        me->one = (AudioStreamPacketDescription) { 0, p->mVariableFramesInPacket, p->mDataByteSize }; if (d) *d = &me->one; *n = 1; me->given++;
    } else { long k = MIN(left, *n); out->mBuffers[0].mData = (void *)(me->input + me->given * me->packetSize); out->mBuffers[0].mDataByteSize = k * me->packetSize; *n = k; me->given += k; }
    return 0;
}
- (void)decode:(CMSampleBufferRef)s {
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s); const AudioStreamBasicDescription *in = CMAudioFormatDescriptionGetStreamBasicDescription(f); CMBlockBufferRef b = CMSampleBufferGetDataBuffer(s); char *bytes; size_t size;
    if (!in || !b || CMBlockBufferGetDataPointer(b, 0, NULL, &size, &bytes)) { static BOOL told; if (!told) { told = YES; LOG("sound without data: format %d, buffer %d", in != NULL, b != NULL); } return; }
    if (!converter || !format || !CMFormatDescriptionEqual(format, f)) {
        if (converter) AudioConverterDispose(converter); converter = NULL; if (format) CFRelease(format); format = (void *)CFRetain(f);
        AudioStreamBasicDescription out = { RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32 }; OSStatus e = AudioConverterNew(in, &out, &converter);
        size_t n = 0; const void *cookie = CMAudioFormatDescriptionGetMagicCookie(f, &n); if (!e && n) AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, n, cookie);
        LOG("sound decoder for %.4s, %g Hz, %u channels, cookie of %zu bytes: %d", (char *)&(FourCharCode) { CFSwapInt32(in->mFormatID) }, in->mSampleRate, (unsigned)in->mChannelsPerFrame, n, (int)e);
        if (e) { converter = NULL; self.status = 2; self.error = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:nil]; return; }
    }
    double t = seconds(SOWTimeOf(s)); if (isnan(expected) || fabs(t - expected) > 0.1) { if (!isnan(expected)) AudioConverterReset(converter); expected = t; }
    CMItemCount n; packets = SOWPackets(s, &n); input = (void *)bytes; inputSize = size; given = 0; packetSize = in->mBytesPerPacket ?: in->mBytesPerFrame ?: 1; inputPackets = packets ? n : in->mFormatID == kAudioFormatLinearPCM ? size / packetSize : 0;
    if (!packets && !inputPackets) {  // one packet after the other, told apart by the sample sizes
        n = CMSampleBufferGetNumSamples(s); AudioStreamPacketDescription *p = calloc(n, sizeof *p); size_t at = 0; size_t (*sizeAt)(CMSampleBufferRef, CMItemIndex) = SOWMediaSymbol("CMSampleBufferGetSampleSize");
        for (CMItemCount i = 0; i < n; i++) { p[i].mStartOffset = at; p[i].mDataByteSize = sizeAt(s, i); at += p[i].mDataByteSize; } if (at <= size) { packets = p; inputPackets = n; [NSData dataWithBytesNoCopy:p length:n * sizeof *p freeWhenDone:YES]; } else free(p);
    }
    while (converter) {
        UInt32 want = 4096; struct sound *c = malloc(sizeof *c + want * 8); AudioBufferList list = { 1, { { 2, want * 8, c->s } } }; OSStatus e = AudioConverterFillComplexBuffer(converter, feed, self, &want, &list, NULL);
        if (!want) { free(c); break; } c = realloc(c, sizeof *c + want * 8); c->next = NULL; c->time = expected; c->frames = want; expected += want / (double)RATE;
        pthread_mutex_lock(&lock); if (last) last->next = c; else first = c; last = c; pthread_mutex_unlock(&lock); if (e) break;
    }
}
- (double)ahead { pthread_mutex_lock(&lock); double now = base ? seconds(CMTimebaseGetTime(base)) : 0, end = last ? last->time + last->frames / (double)RATE : now; pthread_mutex_unlock(&lock); return isnan(now) ? 0 : end - now; }
- (BOOL)isReadyForMoreMediaData { double a = self.ahead; pthread_mutex_lock(&lock); BOOL r = waiting.count < 100 && a < 3; pthread_mutex_unlock(&lock); return r; }
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart { return self.ahead > 0.1; }
// Pulls the sound for the clock's time, so that it stays with the picture; at another rate it is read faster or slower.
static OSStatus play(void *info, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *stamp, UInt32 bus, UInt32 frames, AudioBufferList *out) {
    SOWAudioRenderer *me = info; float *to = out->mBuffers[0].mData; memset(to, 0, out->mBuffers[0].mDataByteSize); pthread_mutex_lock(&me->lock);
    double rate = me->base ? CMTimebaseGetRate(me->base) : 0, now = me->base ? seconds(CMTimebaseGetTime(me->base)) : NAN; float gain = me->quiet ? 0 : me->loud;
    uint64_t host = mach_absolute_time(); if (stamp && stamp->mFlags & kAudioTimeStampHostTimeValid && stamp->mHostTime > host) now += rate * MIN(0.5, AudioConvertHostTimeToNanos(stamp->mHostTime - host) / 1e9);  // when it will be heard
    if (rate > 0 && !isnan(now)) {
        if (isnan(me->playhead) || fabs(me->playhead - now) > 0.1) me->playhead = now; struct sound *c = me->first;
        for (UInt32 i = 0; i < frames; i++, me->playhead += rate / RATE) {
            while (c && me->playhead >= c->time + c->frames / (double)RATE) c = c->next; if (!c) break; double at = (me->playhead - c->time) * RATE; if (at < 0) continue;
            long k = at; float x = at - k; const float *a = c->s + k * 2, *b = k + 1 < c->frames ? a + 2 : a; to[i * 2] = gain * (a[0] + (b[0] - a[0]) * x); to[i * 2 + 1] = gain * (a[1] + (b[1] - a[1]) * x);
        }
    } else me->playhead = NAN;
    pthread_mutex_unlock(&me->lock); return 0;
}
- (void)startUnit {
    AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0 }; AudioComponent c = AudioComponentFindNext(NULL, &d); OSStatus e = c ? AudioComponentInstanceNew(c, &unit) : -1;
    AudioStreamBasicDescription f = { RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32 }; AURenderCallbackStruct r = { play, self };
    if (!e) e = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f); if (!e) e = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &r, sizeof r);
    if (!e) e = AudioUnitInitialize(unit); SOWSoundBuffer(2048); if (!e) e = AudioOutputUnitStart(unit); LOG("sound output: %d", (int)e); if (e) { if (unit) AudioComponentInstanceDispose(unit); unit = NULL; noDevice = YES; } else running = YES;
}
- (void)step { @autoreleasepool {
    pthread_mutex_lock(&lock); int g = generation; pthread_mutex_unlock(&lock); if (g != seen) { seen = g; expected = NAN; if (converter) AudioConverterReset(converter); }
    while (self.ahead < 2) { pthread_mutex_lock(&lock); id s = g == generation ? [[waiting firstObject] retain] : nil; if (s) [waiting removeObjectAtIndex:0]; pthread_mutex_unlock(&lock); if (!s) break; [self decode:(CMSampleBufferRef)s]; [s release]; }
    pthread_mutex_lock(&lock); double rate = base ? CMTimebaseGetRate(base) : 0, now = base ? seconds(CMTimebaseGetTime(base)) : NAN;
    while (first && !isnan(now) && first->time + first->frames / (double)RATE < now - 0.5) { struct sound *n = first->next; free(first); first = n; if (!n) last = NULL; }
    void (^more)(void) = ask && waiting.count < 100 ? [ask retain] : nil; dispatch_queue_t on = asker; if (more) dispatch_retain(on); BOOL sound = first != NULL; pthread_mutex_unlock(&lock);
    if (rate > 0 && sound && !unit && !noDevice) [self startUnit]; else if (rate <= 0 && unit) [self stopUnit];
    if (more) { if (self.ahead < 3) dispatch_async(on, ^{ pthread_mutex_lock(&lock); BOOL go = ask == more; pthread_mutex_unlock(&lock); if (go) more(); }); [more release]; dispatch_release(on); }
} }
- (void)flush { pthread_mutex_lock(&lock); [waiting removeAllObjects]; [self drop]; generation++; playhead = NAN; pthread_mutex_unlock(&lock); [self wake]; }
- (void)flushFromSourceTime:(CMTime)t completionHandler:(void (^)(BOOL))done { [self flush]; if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(YES); }); }
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))block {
    pthread_mutex_lock(&lock); id old = ask; dispatch_queue_t oldQueue = asker; ask = [block copy]; dispatch_retain(asker = q); pthread_mutex_unlock(&lock); [old release]; if (oldQueue) dispatch_release(oldQueue); [self wake];
}
- (void)stopRequestingMediaData { pthread_mutex_lock(&lock); id old = ask; ask = nil; pthread_mutex_unlock(&lock); [old autorelease]; }
@end

#pragma mark The clock

@interface SOWObserver : NSObject { @public dispatch_queue_t queue; dispatch_source_t timer; void (^periodic)(CMTime); void (^boundary)(void); double interval, before; NSArray *times; BOOL dead; } @end
@implementation SOWObserver
- (void)dealloc { dispatch_source_cancel(timer); dispatch_release(timer); dispatch_release(queue); [periodic release]; [boundary release]; [times release]; [super dealloc]; }
@end
@interface SOWSynchronizer : AVSampleBufferRenderSynchronizer { CMTimebaseRef base; NSMutableArray *all, *observers; } @end
@implementation SOWSynchronizer
- (instancetype)init { if ((self = [super init])) { all = [NSMutableArray new]; observers = [NSMutableArray new]; CMTimebaseCreateWithMasterClock(NULL, CMClockGetHostTimeClock(), &base); SOWSetTimebase(base, 0, kCMTimeZero, kCMTimeInvalid); } return self; }
- (void)dealloc { for (id r in all) [r sowSetTimebase:NULL]; for (SOWObserver *o in observers) o->dead = YES, dispatch_source_set_timer(o->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); [all release]; [observers release]; CFRelease(base); [super dealloc]; }
- (CMTimebaseRef)timebase { return base; }
- (CMTime)currentTime { return CMTimebaseGetTime(base); }
- (float)rate { return CMTimebaseGetRate(base); }
- (void)setRate:(float)r { [self setRate:r time:kCMTimeInvalid atHostTime:kCMTimeInvalid]; }
- (void)setRate:(float)r time:(CMTime)t { [self setRate:r time:t atHostTime:kCMTimeInvalid]; }
- (void)setRate:(float)r time:(CMTime)t atHostTime:(CMTime)h {
    LOG("clock: rate %g at %g", r, seconds(t)); SOWSetTimebase(base, r, t, h); NSArray *each; @synchronized (self) { each = [[all copy] autorelease]; } for (id<SOWClocked> x in each) [x sowClockChanged];
    @synchronized (self) { each = [[observers copy] autorelease]; } for (SOWObserver *o in each) [self schedule:o told:YES];
}
- (NSArray *)renderers { @synchronized (self) { return [[all copy] autorelease]; } }
- (void)addRenderer:(id)r { @synchronized (self) { if ([all containsObject:r]) return; [all addObject:r]; } [r sowSetTimebase:base]; }
- (void)removeRenderer:(id)r atTime:(CMTime)t completionHandler:(void (^)(BOOL))done {
    BOOL had; @synchronized (self) { had = [all containsObject:r]; if (had) { [[r retain] autorelease]; [all removeObject:r]; } } if (had) [r sowSetTimebase:NULL]; if (done) { done = [[done copy] autorelease]; dispatch_async(dispatch_get_main_queue(), ^{ done(had); }); }
}
// Periodic observers are also told when the clock jumps, starts or stops; boundary observers only when playing passes a time.
- (void)schedule:(SOWObserver *)o told:(BOOL)tell {
    double now = seconds(CMTimebaseGetTime(base)), rate = CMTimebaseGetRate(base), next = INFINITY; @synchronized (o) { if (tell) o->before = now; }
    if (o->periodic) next = (floor(now / o->interval + 1e-6) + 1) * o->interval; else for (NSValue *v in o->times) { double t = seconds([v CMTimeValue]); if (t > now - 1e-4 && t < next) next = t; }
    double wait = rate > 0 ? (next - now) / rate : INFINITY; dispatch_source_set_timer(o->timer, isfinite(wait) && wait < 1e6 ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0.0005) * 1e9)) : DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 500000);
    if (tell && o->periodic) { CMTime t = CMTimebaseGetTime(base); dispatch_async(o->queue, ^{ if (!o->dead) o->periodic(t); }); }
}
- (id)observe:(SOWObserver *)o on:(dispatch_queue_t)q {
    dispatch_retain(o->queue = q ?: dispatch_get_main_queue()); o->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, o->queue); __block SOWSynchronizer *me = self; __block SOWObserver *x = o; o->before = seconds(CMTimebaseGetTime(base));
    dispatch_source_set_event_handler(o->timer, ^{
        if (x->dead) return; [[x retain] autorelease]; CMTime t = CMTimebaseGetTime(me->base); double now = seconds(t) + 0.001, from; @synchronized (x) { from = x->before; x->before = now; }
        BOOL passed = NO; for (NSValue *v in x->times) { double b = seconds([v CMTimeValue]); passed |= b >= from - 0.001 && b <= now; } [me schedule:x told:NO]; if (x->periodic) x->periodic(t); else if (passed) x->boundary();
    });
    @synchronized (self) { [observers addObject:o]; } [self schedule:o told:NO]; dispatch_resume(o->timer); return o;
}
- (id)addPeriodicTimeObserverForInterval:(CMTime)i queue:(dispatch_queue_t)q usingBlock:(void (^)(CMTime))b { SOWObserver *o = [[SOWObserver new] autorelease]; o->interval = MAX(seconds(i), 0.001); o->periodic = [b copy]; return [self observe:o on:q]; }
- (id)addBoundaryTimeObserverForTimes:(NSArray *)t queue:(dispatch_queue_t)q usingBlock:(void (^)(void))b { SOWObserver *o = [[SOWObserver new] autorelease]; o->times = [t copy]; o->boundary = [b copy]; return [self observe:o on:q]; }
- (void)removeTimeObserver:(SOWObserver *)o { if (![o isKindOfClass:[SOWObserver class]]) return; [[o retain] autorelease]; o->dead = YES; dispatch_source_set_timer(o->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); @synchronized (self) { [observers removeObjectIdenticalTo:o]; } }
@end

// Whoever makes one of Darling's classes gets ours, which is a subclass, so checks for the kind of an object still hold.
static void stand(NSString *theirs, Class ours) {
    Class c = NSClassFromString(theirs), meta = object_getClass(c); SEL s = @selector(allocWithZone:); IMP old = class_getMethodImplementation(meta, s);
    IMP new = imp_implementationWithBlock(^id(Class me, void *zone) { return ((id (*)(Class, SEL, void *))old)(me == c ? ours : me, s, zone); }); class_replaceMethod(meta, s, new, "@@:^v");
    SEL a = @selector(alloc); class_replaceMethod(meta, a, imp_implementationWithBlock(^id(Class me) { return [me allocWithZone:NULL]; }), "@@:");
}
__attribute__((constructor)) static void start(void) {
    stand(@"AVSampleBufferDisplayLayer", [SOWDisplayLayer class]); stand(@"AVSampleBufferAudioRenderer", [SOWAudioRenderer class]); stand(@"AVSampleBufferRenderSynchronizer", [SOWSynchronizer class]);
}
