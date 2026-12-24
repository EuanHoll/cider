// VideoToolbox' call with which WebKit decodes H.264 and HEVC itself: when a page counts or draws a film's pictures,
// instead of leaving them to the renderers of renderers.m. Darling lacks it. WebKit gives a picture and waits until
// its handler was called before it gives the next one. Apple's decoders answer in the order of decoding; Darling's
// (FFmpeg, Media Foundation) in that of the times, so with B-frames the first come out some calls later. Each call
// therefore gets the oldest picture that is ready, and the word "nothing to show" when there is none yet.
#import "protected.h"
#import <objc/runtime.h>
#import <VideoToolbox/VideoToolbox.h>

@interface SOWDecoding : NSObject {
@public
    dispatch_queue_t queue;
    NSMutableArray *ready;
    CMTime last;
    int round;
    SOWWeak *renderer;
    BOOL given;
}
@end

@interface SOWPicture : NSObject {
@public
    CVImageBufferRef image;
    CMTime at, lasts;
}
@end

@implementation SOWPicture

- (void)dealloc {
    CVBufferRelease(image);
    [super dealloc];
}

@end

@implementation SOWDecoding

- (instancetype)init {
    if ((self = [super init])) {
        queue = dispatch_queue_create("sow.decoding", NULL);
        ready = [NSMutableArray new];
        last = kCMTimeInvalid;
    }
    return self;
}

- (void)dealloc {
    dispatch_release(queue);
    [ready release];
    [renderer release];
    [super dealloc];
}

@end

@implementation SOWWeak

+ (SOWWeak *)to:(id)o {
    SOWWeak *w = [[SOWWeak new] autorelease];
    objc_initWeak(&w->object, o);
    return w;
}

- (id)get {
    return [objc_loadWeakRetained(&object) autorelease];
}

- (void)dealloc {
    objc_destroyWeak(&object);
    [super dealloc];
}

@end

CVPixelBufferRef SOWNoPicture(void) {
    static CVPixelBufferRef none;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (CVPixelBufferCreate(
                NULL, 16, 16, kCVPixelFormatType_32BGRA,
                (CFDictionaryRef)
                    @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}},
                &none))
            return;
        CVPixelBufferLockBaseAddress(none, 0);
        uint32_t *p = CVPixelBufferGetBaseAddress(none);
        for (size_t i = 0, n = CVPixelBufferGetBytesPerRow(none) * 16 / 4; i < n; i++)
            p[i] = 0xff000000;
        CVPixelBufferUnlockBaseAddress(none, 0);
    });
    return none;
}

BOOL SOWIsNoPicture(CVImageBufferRef b) { return b && b == SOWNoPicture(); }

// session -> SOWDecoding
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static CFMutableDictionaryRef all;

static SOWDecoding *of(VTDecompressionSessionRef s) {
    pthread_mutex_lock(&lock);
    if (!all) all = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    SOWDecoding *d = [(id)CFDictionaryGetValue(all, s) retain];
    if (!d) {
        d = [SOWDecoding new];
        CFDictionarySetValue(all, s, d);
    }
    pthread_mutex_unlock(&lock);
    return [d autorelease];
}

// What is held back of a protected film belongs to its renderer: WebKit makes a new session at each change of quality
static SOWDecoding *film(id renderer) {
    static char key;
    @synchronized(renderer) {
        SOWDecoding *d = objc_getAssociatedObject(renderer, &key);
        if (!d) {
            d = [[SOWDecoding new] autorelease];
            objc_setAssociatedObject(renderer, &key, d, OBJC_ASSOCIATION_RETAIN);
        }
        return [[d retain] autorelease];
    }
}

static BOOL whole(CMSampleBufferRef s) {
    NSArray *a = (id)CMSampleBufferGetSampleAttachmentsArray(s, NO);
    return !a.count || ![a[0][(id)kCMSampleAttachmentKey_NotSync] boolValue];
}

typedef void (^Handler)(OSStatus, VTDecodeInfoFlags, CVImageBufferRef, CFTypeRef, CMTime, CMTime);

GIVE(OSStatus, VTDecompressionSessionCreate,
     (CFAllocatorRef a, CMVideoFormatDescriptionRef f, CFDictionaryRef wanted, CFDictionaryRef pixels,
      const VTDecompressionOutputCallbackRecord *c, VTDecompressionSessionRef *out)) {
    NSDictionary *p = (id)pixels;
    SOWWeak *r = p[SOWForRenderer];
    if (r) {
        NSMutableDictionary *m = [[p mutableCopy] autorelease];
        [m removeObjectForKey:SOWForRenderer];
        p = m;
    }
    OSStatus e = VTDecompressionSessionCreate(a, f, wanted, (CFDictionaryRef)p, c, out);
    if (!e && r) of(*out)->renderer = [r retain];
    return e;
}

GIVE(OSStatus, VTDecompressionSessionDecodeFrameWithMultiImageCapableOutputHandler,
     (VTDecompressionSessionRef session, CMSampleBufferRef sample, VTDecodeFrameFlags flags, VTDecodeInfoFlags *info,
      Handler handler)) {
    if (!session || !sample || !handler) return kVTParameterErr;
    if (info) *info = kVTDecodeInfo_Asynchronous;
    SOWDecoding *d = [of(session) retain];
    // The pictures of a call come without a time and a size of their own, only with one to be shown at (which is the
    // sender's count, not seconds). They are never reordered.
    if (!CMTIME_IS_VALID(CMSampleBufferGetPresentationTimeStamp(sample))) {
        CMSampleTimingInfo t = {kCMTimeInvalid, SOWTimeOf(sample), kCMTimeInvalid};
        CMBlockBufferRef b = CMSampleBufferGetDataBuffer(sample);
        size_t n = b ? CMBlockBufferGetDataLength(b) : 0;
        CMSampleBufferRef timed = NULL;
        CMTime at = t.presentationTimeStamp;
        if (!CMTIME_IS_VALID(at)) at = t.presentationTimeStamp = kCMTimeZero;
        if (!n || CMSampleBufferCreate(NULL, b, true, NULL, NULL, CMSampleBufferGetFormatDescription(sample), 1, 1, &t,
                                       1, &n, &timed)) {
            [d release];
            return kVTParameterErr;
        }
        CFRetain(session);
        handler = [handler copy];
        dispatch_async(d->queue, ^{
            @autoreleasepool {
                __block BOOL told = NO; // a decoder that keeps pictures back gives each one's with a later call
                OSStatus e = VTDecompressionSessionDecodeFrameWithOutputHandler(
                    session, timed, flags & ~kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
                    ^(OSStatus status, VTDecodeInfoFlags f, CVImageBufferRef image, CMTime when, CMTime l) {
                        if (told) return;
                        told = YES;
                        if (status || !image) LOG("decoding for a call: %d, %zu bytes", (int)status, n);
                        handler(image ? 0 : status, image ? 0 : kVTDecodeInfo_FrameDropped, image, NULL, at,
                                kCMTimeInvalid);
                    });
                if (e && !told) {
                    told = YES;
                    LOG("decoding for a call: %d", (int)e);
                    handler(e, kVTDecodeInfo_FrameDropped, NULL, NULL, at, kCMTimeInvalid);
                }
                [handler release];
                CFRelease(timed);
                CFRelease(session);
                [d release];
            }
        });
        return 0;
    }
    // Protected: the renderer has Windows show it, and WebKit gets the piece's time with an empty picture. WebKit
    // stops giving pieces when it has pictures for a moment ahead; Windows' player needs more than that to begin. So
    // the first picture comes at once and the others a second of film later, like a slow decoder's.
    if (SOWProtection(sample)) {
        id r = [d->renderer get];
        if (r) {
            [d release];
            d = [film(r) retain];
        }
        [r enqueueSampleBuffer:sample];
        BOOL hidden = (flags & kVTDecodeFrame_DoNotOutputFrame) != 0, starts = whole(sample);
        handler = [handler copy];
        CMTime now = CMSampleBufferGetDecodeTimeStamp(sample), at = CMSampleBufferGetPresentationTimeStamp(sample),
               lasts = CMSampleBufferGetDuration(sample);
        if (!CMTIME_IS_VALID(now)) now = at;
        dispatch_async(d->queue, ^{
            @autoreleasepool {
                double step = CMTIME_IS_VALID(d->last) ? CMTimeGetSeconds(CMTimeSubtract(now, d->last)) : -1;
                if (starts && (step < 0 || step > 2)) {
                    [d->ready removeAllObjects];
                    d->given = NO;
                }
                d->last = now;
                if (!hidden) {
                    SOWPicture *p = [SOWPicture new];
                    p->at = at;
                    p->lasts = lasts;
                    NSUInteger i = d->ready.count;
                    while (i && CMTimeCompare(((SOWPicture *)d->ready[i - 1])->at, at) > 0)
                        i--;
                    [d->ready insertObject:p atIndex:i];
                    [p release];
                }
                SOWPicture *p = !hidden && d->ready.count ? d->ready[0] : nil;
                if (p && d->given && CMTimeGetSeconds(CMTimeSubtract(now, p->at)) < 1) p = nil;
                if (p) {
                    [[p retain] autorelease];
                    [d->ready removeObjectAtIndex:0];
                    d->given = YES;
                }
                handler(r ? 0 : kVTVideoDecoderBadDataErr, p ? 0 : kVTDecodeInfo_FrameDropped,
                        p ? SOWNoPicture() : NULL, NULL, p ? p->at : at, p ? p->lasts : lasts);
                [handler release];
                [d release];
            }
        });
        return 0;
    }
    CFRetain(session);
    CFRetain(sample);
    handler = [handler copy];
    dispatch_async(d->queue, ^{
        @autoreleasepool {
            CMTime now = CMSampleBufferGetDecodeTimeStamp(sample), at = CMSampleBufferGetPresentationTimeStamp(sample),
                   lasts = CMSampleBufferGetDuration(sample);
            if (!CMTIME_IS_VALID(now)) now = at;
            BOOL hidden = (flags & kVTDecodeFrame_DoNotOutputFrame) != 0;
            // Another place in the film: what the decoder still holds belongs to the old one
            if (CMTIME_IS_VALID(d->last) && whole(sample)) {
                double step = CMTimeGetSeconds(CMTimeSubtract(now, d->last));
                if (step < 0 || step > 2) {
                    d->round++;
                    [d->ready removeAllObjects];
                    VTDecompressionSessionFinishDelayedFrames(session);
                }
            }
            d->last = now;
            int round = d->round;
            __block OSStatus bad = 0;
            OSStatus e = VTDecompressionSessionDecodeFrameWithOutputHandler(
                session, sample, flags & ~kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
                ^(OSStatus status, VTDecodeInfoFlags f, CVImageBufferRef image, CMTime t, CMTime l) {
                    if (round != d->round) return;
                    if (status) bad = status;
                    if (!image) return;
                    SOWPicture *p = [SOWPicture new];
                    p->image = CVBufferRetain(image);
                    p->at = t;
                    p->lasts = l;
                    [d->ready addObject:p];
                    [p release];
                });
            // A hidden call's picture would be thrown away
            SOWPicture *p = !hidden && d->ready.count ? [[d->ready[0] retain] autorelease] : nil;
            if (p) [d->ready removeObjectAtIndex:0];
            if (e || bad) LOG("decoding: %d %d", (int)e, (int)bad);
            handler(p   ? 0
                    : e ? e
                        : bad,
                    p ? 0 : kVTDecodeInfo_FrameDropped, p ? p->image : NULL, NULL, p ? p->at : at,
                    p ? p->lasts : lasts);
            [handler release];
            CFRelease(sample);
            CFRelease(session);
            [d release];
        }
    });
    return 0;
}

GIVE(void, VTDecompressionSessionInvalidate, (VTDecompressionSessionRef session)) {
    if (!session) return;
    pthread_mutex_lock(&lock);
    if (all) CFDictionaryRemoveValue(all, session);
    pthread_mutex_unlock(&lock);
    VTDecompressionSessionInvalidate(session);
}
