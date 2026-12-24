// AVFoundation's camera classes, as far as WebKit uses them, on the cameras that native/src/capture.cpp opens.
// Darling's look for a Linux camera. One camera is opened once in a process and serves every page that has it ("feed"
// below): Windows gives a camera to one reader only.
#import "media.h"
#include "../native/media/media.h"
#include "pictures.h"
#include <stdatomic.h>
#include <objc/message.h>
#import <ImageIO/ImageIO.h>
extern uint64_t SOWMediaCall(uint32_t what, uint64_t argument);
extern id objc_initWeak(id *, id), objc_loadWeakRetained(id *);
extern void objc_destroyWeak(id *);

@interface AVCaptureDevice : NSObject
@end

@interface AVCaptureDeviceFormat : NSObject
@end

@interface AVFrameRateRange : NSObject
@end

@interface AVCaptureDeviceInput : NSObject
@end

@interface AVCaptureVideoDataOutput : NSObject
@end

@interface AVCaptureConnection : NSObject
@end

@interface AVCaptureSession : NSObject
@end

@interface AVCapturePhotoOutput : NSObject
@end

@interface AVCapturePhotoSettings : NSObject
@end
#define PLACE(name)                          \
    +(id)allocWithZone : (NSZone *)z {       \
        return NSAllocateObject(self, 0, z); \
    }                                        \
    +(id)alloc {                             \
        return [self allocWithZone:NULL];    \
    } // WebKit's names lead here, see start()

@interface SOWRange : AVFrameRateRange {
@public
    double fastest;
}
@end

@implementation SOWRange
PLACE()

- (double)minFrameRate {
    return 1;
}

- (double)maxFrameRate {
    return fastest;
}

- (CMTime)minFrameDuration {
    return CMTimeMake(1000, (int32_t)lround(fastest * 1000));
}

- (CMTime)maxFrameDuration {
    return CMTimeMake(1, 1);
}

@end

@interface SOWFormat : AVCaptureDeviceFormat {
@public
    int width, height;
    double fastest;
    CMFormatDescriptionRef described;
    NSArray *ranges;
}
@end

@implementation SOWFormat
PLACE()

- (CMFormatDescriptionRef)formatDescription {
    return described;
}

- (NSArray *)videoSupportedFrameRateRanges {
    return ranges;
}

- (NSString *)mediaType {
    return @"vide";
}

- (double)videoMaxZoomFactor {
    return 1;
}

- (BOOL)isVideoBinned {
    return NO;
}

- (BOOL)respondsToSelector:(SEL)s {
    return s != sel_getUid("supportedMaxPhotoDimensions") && [super respondsToSelector:s];
}

- (void)dealloc {
    if (described) CFRelease(described);
    [ranges release];
    [super dealloc];
}

@end

#pragma mark Cameras

@interface SOWCamera : AVCaptureDevice {
@public
    NSString *unique, *name;
    NSArray *formats;
    SOWFormat *active;
    CMTime shortest, longest;
    BOOL there;
}
@end
static NSMutableArray *cameras; // every one ever seen: WebKit compares them as objects
static void *watch(void *);

@implementation SOWCamera
PLACE()

+ (NSArray *)look {
    @synchronized(self) {
        if (!cameras) {
            cameras = [NSMutableArray new];
            pthread_t t;
            if (!pthread_create(&t, NULL, watch, NULL)) pthread_detach(t);
        }
        struct capture_device *d = calloc(32, sizeof *d);
        struct capture_list l = {CAPTURE_CAMERA, 32, d};
        int n = MIN(32, (int)SOWMediaCall(CAPTURE_LIST, (uint64_t)&l));
        NSMutableArray *now = [NSMutableArray array];
        for (int i = 0; i < n; i++) {
            NSString *u = @(d[i].id);
            SOWCamera *c = nil;
            for (SOWCamera *o in cameras)
                if ([o->unique isEqual:u]) c = o;
            if (!c) {
                c = [[SOWCamera new] autorelease];
                c->unique = [u copy];
                c->shortest = c->longest = kCMTimeInvalid;
                [cameras addObject:c];
            }
            [c->name release];
            c->name = [@(d[i].name) copy];
            [now addObject:c];
        }
        for (SOWCamera *c in cameras)
            c->there = [now containsObject:c];
        free(d);
        return now;
    }
}

+ (SOWCamera *)find:(NSString *)u {
    for (SOWCamera *c in [self look])
        if ([c->unique isEqual:u]) return c;
    return nil;
}

- (NSString *)uniqueID {
    return unique;
}

- (NSString *)localizedName {
    return name;
}

- (NSString *)modelID {
    return name;
}

- (NSString *)manufacturer {
    return @"";
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<camera %@>", name];
}

- (NSString *)deviceType {
    return @"AVCaptureDeviceTypeExternal";
}

- (NSInteger)position {
    return 0;
}

- (BOOL)hasMediaType:(NSString *)t {
    return [t isEqual:@"vide"];
}

- (BOOL)isConnected {
    return there;
}

- (BOOL)isSuspended {
    return NO;
}

- (BOOL)suspended {
    return NO;
}

- (BOOL)isContinuityCamera {
    return NO;
}

- (BOOL)isPortraitEffectActive {
    return NO;
}

- (BOOL)portraitEffectActive {
    return NO;
}

- (BOOL)isWhiteBalanceModeSupported:(NSInteger)m {
    return NO;
}

- (NSInteger)whiteBalanceMode {
    return 0;
}

- (BOOL)hasTorch {
    return NO;
}

- (NSInteger)torchMode {
    return 0;
}

- (BOOL)hasFlash {
    return NO;
}

- (NSInteger)minimumFocusDistance {
    return -1;
}

- (double)videoZoomFactor {
    return 1;
}

- (void)setVideoZoomFactor:(double)z {
}

- (BOOL)lockForConfiguration:(NSError **)e {
    return YES;
}

- (void)unlockForConfiguration {
}

- (BOOL)supportsAVCaptureSessionPreset:(NSString *)p {
    return YES;
}

- (NSArray *)formats {
    @synchronized(self) {
        if (formats.count) return formats;
        struct capture_size s[64];
        struct capture_sizes l = {unique.UTF8String, 64, s};
        int n = MIN(64, (int)SOWMediaCall(CAPTURE_SIZES, (uint64_t)&l));
        NSMutableArray *a = [NSMutableArray array];
        for (int i = 0; i < n; i++) {
            SOWFormat *f = [[SOWFormat new] autorelease];
            f->width = s[i].width;
            f->height = s[i].height;
            f->fastest = s[i].fastest;
            SOWRange *r = [[SOWRange new] autorelease];
            r->fastest = s[i].fastest;
            f->ranges = [@[ r ] copy];
            CMVideoFormatDescriptionCreate(NULL, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, f->width, f->height,
                                           NULL, &f->described);
            if (f->described) [a addObject:f];
        }
        [formats release];
        formats = [a copy];
        LOG("camera %s: %d sizes", name.UTF8String, n);
        return formats;
    }
}

- (id)activeFormat {
    return active ?: self.formats.firstObject;
}

- (void)setActiveFormat:(SOWFormat *)f {
    if (f != active) {
        [active release];
        active = [f retain];
    }
}

- (CMTime)activeVideoMinFrameDuration {
    return shortest;
}

- (CMTime)activeVideoMaxFrameDuration {
    return longest;
}

- (void)setActiveVideoMinFrameDuration:(CMTime)t {
    shortest = t;
}

- (void)setActiveVideoMaxFrameDuration:(CMTime)t {
    longest = t;
}

@end

static void tell(SOWCamera *c, BOOL came) {
    [c retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:came ? @"AVCaptureDeviceWasConnectedNotification"
                                                                        : @"AVCaptureDeviceWasDisconnectedNotification"
                                                            object:c];
        [c release];
    });
}

static void *watch(void *none) {
    pthread_setname_np("cameras that come and go");
    NSMutableSet *had = nil;
    for (uint32_t seen = 0;;) {
        @autoreleasepool {
            uint32_t now = (uint32_t)SOWMediaCall(CAPTURE_CHANGES, seen);
            if (!now) return NULL;
            if (now == seen) continue;
            seen = now;
            NSArray *all = [SOWCamera look];
            if (had) {
                for (SOWCamera *c in all)
                    if (![had containsObject:c]) tell(c, YES);
                for (SOWCamera *c in had)
                    if (![all containsObject:c]) tell(c, NO);
            }
            [had release];
            had = [[NSMutableSet alloc] initWithArray:all];
        }
    }
}

#pragma mark What a session is made of

@interface SOWInput : AVCaptureDeviceInput {
@public
    SOWCamera *camera;
}
@end

@implementation SOWInput
PLACE()

+ (id)deviceInputWithDevice:(id)d error:(NSError **)e {
    return [[[self alloc] initWithDevice:d error:e] autorelease];
}

- (id)initWithDevice:(SOWCamera *)c error:(NSError **)e {
    BOOL may = SOWMediaCall(CAPTURE_ALLOWED, CAPTURE_CAMERA) == 1;
    if (e) *e = nil;
    if ((self = [super init]) && may) camera = [c retain];
    if (camera) return self;
    if (e) *e = [NSError errorWithDomain:@"AVFoundationErrorDomain" code:-11852 userInfo:nil];
    [self release];
    return nil;
}

- (id)device {
    return camera;
}

- (void)dealloc {
    [camera release];
    [super dealloc];
}

@end

@interface SOWConnection : AVCaptureConnection {
@public
    CMTime shortest;
    SOWCamera *camera;
}
@end

@implementation SOWConnection
PLACE()

- (BOOL)supportsVideoMinFrameDuration {
    return YES;
}

- (BOOL)isVideoMinFrameDurationSupported {
    return YES;
}

- (BOOL)supportsVideoMaxFrameDuration {
    return YES;
}

- (BOOL)isVideoMaxFrameDurationSupported {
    return YES;
}

- (CMTime)videoMinFrameDuration {
    return shortest;
}

- (void)setVideoMinFrameDuration:(CMTime)t {
    shortest = camera->shortest = t;
}

- (CMTime)videoMaxFrameDuration {
    return camera->longest;
}

- (void)setVideoMaxFrameDuration:(CMTime)t {
    camera->longest = t;
}

- (NSInteger)videoOrientation {
    return 1;
}

- (BOOL)isVideoMirrored {
    return NO;
}

- (BOOL)isEnabled {
    return YES;
}

- (BOOL)isActive {
    return YES;
}

- (double)videoRotationAngle {
    return 0;
}

- (void)dealloc {
    [camera release];
    [super dealloc];
}

@end

// What Windows gave, as this page wants it: another size is cut from the middle, never stretched.
CMSampleBufferRef SOWPicture(struct sow_pictures *p, const struct capture_read *r, int w, int h, OSType kind,
                             CMTime t) {
    if (kind != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) kind = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if (!p->pool || w != p->width || h != p->height || kind != p->kind) {
        CVPixelBufferPoolRelease(p->pool);
        p->pool = NULL;
        CVPixelBufferPoolCreate(
            NULL, NULL, (CFDictionaryRef) @{
                (id)kCVPixelBufferPixelFormatTypeKey : @(kind),
                (id)kCVPixelBufferWidthKey : @(w),
                (id)kCVPixelBufferHeightKey : @(h),
                (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
            },
            &p->pool);
        p->width = w;
        p->height = h;
        p->kind = kind;
    }
    CVPixelBufferRef b = NULL;
    if (!p->pool || CVPixelBufferPoolCreatePixelBuffer(NULL, p->pool, &b)) return NULL;
    int cw = r->width, ch = r->height;
    if ((int64_t)cw * h > (int64_t)ch * w)
        cw = (int)((int64_t)ch * w / h) & ~1;
    else
        ch = (int)((int64_t)cw * h / w) & ~1;
    int x = (r->width - cw) / 2 & ~1, y = (r->height - ch) / 2 & ~1;
    struct media_change c = {{r->data[0] + (size_t)y * r->stride + x, r->data[1] + (size_t)(y / 2) * r->stride + x},
                             {r->stride, r->stride},
                             cw,
                             ch,
                             MEDIA_NV12,
                             .w = w,
                             .h = h,
                             .full = kind == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                             .matrix = r->matrix};
    CVPixelBufferLockBaseAddress(b, 0);
    for (int i = 0; i < 2; i++) {
        c.to[i] = CVPixelBufferGetBaseAddressOfPlane(b, i);
        c.steps[i] = (int)CVPixelBufferGetBytesPerRowOfPlane(b, i);
    }
    BOOL ok = SOWMediaCall(MEDIA_NV12_FROM, (uint64_t)&c) == 1;
    CVPixelBufferUnlockBaseAddress(b, 0);
    CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey,
                          r->matrix == 1 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                                         : kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CMVideoFormatDescriptionRef d = NULL;
    CMSampleBufferRef s = NULL;
    CMSampleTimingInfo info = {kCMTimeInvalid, t, kCMTimeInvalid};
    if (ok) CMVideoFormatDescriptionCreateForImageBuffer(NULL, b, &d);
    if (d) {
        CMSampleBufferCreateForImageBuffer(NULL, b, true, NULL, NULL, d, &info, &s);
        CFRelease(d);
    }
    CVPixelBufferRelease(b);
    return s;
}

@interface SOWPictures : AVCaptureVideoDataOutput {
@public
    NSDictionary *settings;
    id listener;
    dispatch_queue_t queue;
    SOWConnection *connection;
    struct sow_pictures pool;
    atomic_int waiting;
    double next;
    CVPixelBufferRef last;
}
@end

@implementation SOWPictures
PLACE()

- (id)init {
    if ((self = [super init])) objc_initWeak(&listener, nil);
    return self;
}

- (void)dealloc {
    objc_destroyWeak(&listener);
    if (queue) dispatch_release(queue);
    [settings release];
    [connection release];
    CVPixelBufferPoolRelease(pool.pool);
    CVPixelBufferRelease(last);
    [super dealloc];
}

- (NSDictionary *)videoSettings {
    return settings;
}

- (void)setVideoSettings:(NSDictionary *)s {
    @synchronized(self) {
        [settings release];
        settings = [s copy];
    }
}

- (void)setAlwaysDiscardsLateVideoFrames:(BOOL)b {
}

- (BOOL)alwaysDiscardsLateVideoFrames {
    return YES;
}

- (void)setSampleBufferDelegate:(id)d queue:(dispatch_queue_t)q {
    @synchronized(self) {
        objc_storeWeak(&listener, d);
        if (q) dispatch_retain(q);
        if (queue) dispatch_release(queue);
        queue = q;
    }
}

- (id)sampleBufferDelegate {
    return [objc_loadWeakRetained(&listener) autorelease];
}

- (dispatch_queue_t)sampleBufferCallbackQueue {
    return queue;
}

- (id)connectionWithMediaType:(NSString *)t {
    return [t isEqual:@"vide"] ? connection : nil;
}

- (NSArray *)connections {
    return connection ? @[ connection ] : @[];
}

- (NSArray *)availableVideoCVPixelFormatTypes {
    return @[ @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ];
}

- (void)take:(const struct capture_read *)r at:(uint64_t)host {
    CMTime t = CMClockMakeHostTimeFromSystemUnits(host), step = connection->shortest;
    double now = seconds(t);
    if (CMTIME_IS_NUMERIC(step) && seconds(step) > 0) {
        if (now + seconds(step) * 0.35 < next && next - now < 1) return;
        next = MAX(next + seconds(step), now - seconds(step) * 0.5);
    }
    if (atomic_load(&waiting) >= 2) return;
    id to;
    dispatch_queue_t q;
    int w, h;
    OSType kind;
    @synchronized(self) {
        to = objc_loadWeakRetained(&listener);
        q = queue;
        w = [settings[(id)kCVPixelBufferWidthKey] intValue] & ~1;
        h = [settings[(id)kCVPixelBufferHeightKey] intValue] & ~1;
        kind = [settings[(id)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue];
    }
    if (!to || !q) {
        [to release];
        return;
    }
    if (w < 2 || h < 2) {
        w = r->width;
        h = r->height;
    }
    CMSampleBufferRef s = SOWPicture(&pool, r, w, h, kind, t);
    if (!s) {
        [to release];
        return;
    }
    @synchronized(self) {
        CVPixelBufferRelease(last);
        last = CVPixelBufferRetain(CMSampleBufferGetImageBuffer(s));
    }
    atomic_fetch_add(&waiting, 1);
    [self retain];
    dispatch_async(q, ^{
        @autoreleasepool {
            ((void (*)(id, SEL, id, CMSampleBufferRef, id))objc_msgSend)(
                to, sel_getUid("captureOutput:didOutputSampleBuffer:fromConnection:"), self, s, connection);
        }
        CFRelease(s);
        atomic_fetch_sub(&waiting, 1);
        [to release];
        [self release];
    });
}

- (CVPixelBufferRef)copyLast {
    @synchronized(self) {
        return CVPixelBufferRetain(last);
    }
}

@end

#pragma mark One open camera and who watches it

@interface SOWFeed : NSObject {
@public
    SOWCamera *camera;
    NSMutableArray *watchers;
    uint64_t stream;
    pthread_t thread;
    atomic_bool over;
    int width, height;
    double fps;
}
@end

@interface SOWSession : AVCaptureSession {
@public
    NSMutableArray *inputs, *outputs;
    BOOL running;
    int changing;
}
- (void)wants:(int *)w:(int *)h:(double *)f;
- (SOWPictures *)pictures;
@end

// cameras are opened and closed on `work`, one after the other
static NSMutableDictionary *feeds;
static dispatch_queue_t work;

@implementation SOWFeed

static void *feed(void *p) {
    SOWFeed *f = p;
    pthread_setname_np("camera");
    BOOL gone = NO;
    while (!atomic_load(&f->over)) {
        @autoreleasepool {
            struct capture_read r = {f->stream, 200};
            int got = (int)SOWMediaCall(CAPTURE_READ, (uint64_t)&r);
            if (got < 0) {
                gone = YES;
                break;
            }
            if (!got) continue;
            uint64_t t = mach_absolute_time();
            NSArray *all;
            @synchronized(f) {
                all = [[f->watchers copy] autorelease];
            }
            for (SOWSession *s in all)
                [[s pictures] take:&r at:t];
        }
    }
    if (gone) {
        LOG("the camera is gone");
        tell(f->camera, NO);
    }
    return NULL;
}

- (void)close {
    if (!stream) return;
    atomic_store(&over, true);
    pthread_join(thread, NULL);
    SOWMediaCall(CAPTURE_CLOSE, stream);
    stream = 0;
    LOG("camera closed");
}

// Opens it so that the page that wants most gets it; the others' pictures are made smaller.
- (BOOL)fit {
    int w = 0, h = 0;
    double f = 0;
    for (SOWSession *s in watchers) {
        int a, b;
        double c;
        [s wants:&a:&b:&c];
        if ((int64_t)a * b > (int64_t)w * h) {
            w = a;
            h = b;
        }
        f = MAX(f, c);
    }
    if (!watchers.count) {
        [self close];
        return YES;
    }
    if (stream && w == width && h == height && fabs(f - fps) < 0.5) return YES;
    [self close];
    width = w;
    height = h;
    fps = f;
    atomic_store(&over, false);
    struct capture_open o = {CAPTURE_CAMERA, camera->unique.UTF8String, w, h, .fps = f};
    stream = SOWMediaCall(CAPTURE_OPEN, (uint64_t)&o);
    LOG("camera %s at %dx%d, %.0f a second", stream ? "open" : "refused", w, h, f);
    if (stream && pthread_create(&thread, NULL, feed, self)) {
        SOWMediaCall(CAPTURE_CLOSE, stream);
        stream = 0;
    }
    return stream != 0;
}

- (void)dealloc {
    [camera release];
    [watchers release];
    [super dealloc];
}

@end

@implementation SOWSession
PLACE()

- (id)init {
    if ((self = [super init])) {
        inputs = [NSMutableArray new];
        outputs = [NSMutableArray new];
    }
    return self;
}

// Darling's own calls stopRunning once more
- (void)dealloc {
    [self stopRunning];
    [inputs release];
    [outputs release];
    inputs = outputs = nil;
    [super dealloc];
}

- (NSArray *)inputs {
    return inputs;
}

- (NSArray *)outputs {
    return outputs;
}

- (BOOL)canAddInput:(id)i {
    return [i isKindOfClass:[SOWInput class]] && !inputs.count;
}

- (BOOL)canAddOutput:(id)o {
    return o != nil;
}

- (BOOL)canSetSessionPreset:(id)p {
    return YES;
}

- (void)setSessionPreset:(id)p {
}

- (BOOL)isRunning {
    return running;
}

- (BOOL)running {
    return running;
}

- (BOOL)isInterrupted {
    return NO;
}

- (void)join {
    SOWInput *i = inputs.firstObject;
    if (!i) return;
    for (SOWPictures *p in outputs) {
        if ([p isKindOfClass:[SOWPictures class]] && !p->connection) {
            SOWConnection *c = [SOWConnection new];
            c->camera = [i->camera retain];
            c->shortest = kCMTimeInvalid;
            p->connection = c;
        }
    }
}

- (void)addInput:(id)i {
    if (i) [inputs addObject:i];
    [self join];
}

- (void)removeInput:(id)i {
    [inputs removeObject:i];
}

- (void)addOutput:(id)o {
    if (o) [outputs addObject:o];
    if ([o respondsToSelector:@selector(sowSession:)]) [o sowSession:self];
    [self join];
}

- (void)removeOutput:(id)o {
    [outputs removeObject:o];
}

- (SOWPictures *)pictures {
    for (id p in outputs)
        if ([p isKindOfClass:[SOWPictures class]]) return p;
    return nil;
}

- (void)wants:(int *)w:(int *)h:(double *)f {
    SOWCamera *c = ((SOWInput *)inputs.firstObject)->camera;
    SOWPictures *p = [self pictures];
    NSDictionary *s = p.videoSettings;
    SOWFormat *a = nil;
    int W = [s[(id)kCVPixelBufferWidthKey] intValue], H = [s[(id)kCVPixelBufferHeightKey] intValue];
    for (SOWFormat *o in c.formats)
        if (o->width == W && o->height == H) a = o;
    if (!a) a = c.activeFormat;
    *w = a ? a->width : 640;
    *h = a ? a->height : 480;
    double t = p ? seconds(p->connection->shortest) : NAN;
    *f = t > 0 ? 1 / t : 30;
}

- (void)beginConfiguration {
    changing++;
}

- (void)commitConfiguration {
    if (changing && --changing) return;
    if (!running) return;
    [self retain];
    dispatch_async(work, ^{
        SOWFeed *f = feeds[((SOWInput *)inputs.firstObject)->camera->unique];
        if (f && [f->watchers containsObject:self]) [f fit];
        [self release];
    });
}

- (void)say:(BOOL)on {
    if (on == running) return;
    [self willChangeValueForKey:@"running"];
    running = on;
    [self didChangeValueForKey:@"running"];
}

// Opening takes a camera up to a second or two, and WebKit asks on its main thread; it hears by "running" when it is
// done.
- (void)startRunning {
    SOWInput *i = inputs.firstObject;
    if (!i || running) return;
    [self retain];
    dispatch_async(work, ^{
        @autoreleasepool {
            SOWCamera *c = i->camera;
            SOWFeed *f = feeds[c->unique];
            if (!f) {
                f = [[SOWFeed new] autorelease];
                f->camera = [c retain];
                f->watchers = [NSMutableArray new];
                feeds[c->unique] = f;
            }
            @synchronized(f) {
                if (![f->watchers containsObject:self]) [f->watchers addObject:self];
            }
            BOOL ok = [f fit];
            if (!ok) {
                @synchronized(f) {
                    [f->watchers removeObject:self];
                }
                if (!f->watchers.count) [feeds removeObjectForKey:c->unique];
                tell(c, NO);
            } else {
                [self say:YES];
            }
            [self release];
        }
    });
}

// When this returns nothing looks at the camera any more. WebKit does it twice
- (void)stopRunning {
    dispatch_sync(work, ^{
        @autoreleasepool {
            SOWInput *i = inputs.firstObject;
            if (!i) return;
            SOWFeed *f = [[feeds[i->camera->unique] retain] autorelease];
            if (!f) return;
            @synchronized(f) {
                [f->watchers removeObject:self];
            }
            [f fit];
            if (!f->watchers.count) [feeds removeObjectForKey:i->camera->unique];
        }
    });
    [self say:NO];
}

@end

#pragma mark Single photos (ImageCapture.takePhoto)

@interface SOWPhoto : NSObject {
@public
    NSData *jpeg;
}
@end

@implementation SOWPhoto

- (NSData *)fileDataRepresentation {
    return jpeg;
}

- (void)dealloc {
    [jpeg release];
    [super dealloc];
}

@end

@interface SOWPhotoSettings : AVCapturePhotoSettings
@end

@implementation SOWPhotoSettings

PLACE()

- (BOOL)respondsToSelector:(SEL)s {
    return s != sel_getUid("setMaxPhotoDimensions:") && [super respondsToSelector:s];
}

@end

@interface SOWPhotos : AVCapturePhotoOutput {
@public
    SOWSession *session;
}
@end

@implementation SOWPhotos
PLACE()

- (void)sowSession:(SOWSession *)s {
    session = s;
}

- (NSArray *)supportedFlashModes {
    return @[];
}

- (void)capturePhotoWithSettings:(id)s delegate:(id)d {
    CVPixelBufferRef b = [[session pictures] copyLast];
    CGImageRef i = NULL;
    OSStatus (*make)(CVPixelBufferRef, CFDictionaryRef, CGImageRef *) =
        SOWMediaSymbol("VTCreateCGImageFromCVPixelBuffer");
    if (b && make) make(b, NULL, &i);
    CVPixelBufferRelease(b);
    SOWPhoto *p = [[SOWPhoto new] autorelease];
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef to =
        i ? CGImageDestinationCreateWithData((CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL) : NULL;
    if (to) {
        CGImageDestinationAddImage(to, i, (CFDictionaryRef) @{(id)kCGImageDestinationLossyCompressionQuality : @0.95});
        if (CGImageDestinationFinalize(to)) p->jpeg = [out copy];
        CFRelease(to);
    }
    CGImageRelease(i);
    NSError *e = p->jpeg.length ? nil : [NSError errorWithDomain:@"AVFoundationErrorDomain" code:-11800 userInfo:nil];
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(d, sel_getUid("captureOutput:didFinishProcessingPhoto:error:"), self,
                                                  p, e);
}

@end

// Which way up a camera is held: these are never turned. WebKit ends the process when the class is missing.
@interface AVCaptureDeviceRotationCoordinator : NSObject {
    id device;
}
@end

@implementation AVCaptureDeviceRotationCoordinator

- (id)initWithDevice:(id)d previewLayer:(id)l {
    if ((self = [super init])) device = [d retain];
    return self;
}

- (id)device {
    return device;
}

- (id)previewLayer {
    return nil;
}

- (void)dealloc {
    [device release];
    [super dealloc];
}

- (double)videoRotationAngleForHorizonLevelPreview {
    return 0;
}

- (double)videoRotationAngleForHorizonLevelCapture {
    return 0;
}

@end

@interface AVCapturePhotoOutputReadinessCoordinator : NSObject
@end

@implementation AVCapturePhotoOutputReadinessCoordinator

- (id)initWithPhotoOutput:(id)o {
    return [super init];
}

- (void)setDelegate:(id)d {
}

- (id)delegate {
    return nil;
}

- (NSInteger)captureReadiness {
    return 1;
}

@end

#pragma mark Taking their places

static BOOL video(NSString *t) { return [t isEqual:@"vide"]; }

// 3: authorized, 2: denied. Who may is Safari's question to the user, for each site; this is only Windows' own switch
static NSInteger status(id me, SEL s, NSString *t) {
    return SOWMediaCall(CAPTURE_ALLOWED, video(t) ? CAPTURE_CAMERA : CAPTURE_MICROPHONE) == 1 ? 3 : 2;
}

static void ask(id me, SEL s, NSString *t, void (^done)(BOOL)) {
    BOOL yes = status(nil, 0, t) == 3;
    done = [done copy];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        done(yes);
        [done release];
    });
}

static NSArray *all(id me, SEL s) { return [SOWCamera look]; }

static NSArray *allOf(id me, SEL s, NSString *t) { return video(t) ? [SOWCamera look] : @[]; }

static id usual(id me, SEL s) { return [SOWCamera look].firstObject; }

static id usualOf(id me, SEL s, NSString *t) { return video(t) ? usual(nil, 0) : nil; }

static id called(id me, SEL s, NSString *u) { return [SOWCamera find:u]; }

static id discover(id me, SEL s, NSArray *types, NSString *t, NSInteger position) { return [[me new] autorelease]; }

static void ignore(id me, SEL s) {}

static id photoSettings(id me, SEL s, id format) { return [[SOWPhotoSettings new] autorelease]; }

__attribute__((constructor)) static void start(void) {
    feeds = [NSMutableDictionary new];
    work = dispatch_queue_create("cameras", NULL);
    NSDictionary *each = @{
        @"AVCaptureDeviceInput" : [SOWInput class],
        @"AVCaptureVideoDataOutput" : [SOWPictures class],
        @"AVCaptureSession" : [SOWSession class],
        @"AVCapturePhotoOutput" : [SOWPhotos class]
    };
    for (NSString *n in each) {
        Class c = NSClassFromString(n), ours = each[n];
        if (!c) continue;
        IMP make = imp_implementationWithBlock(^id(Class me) { return [ours alloc]; });
        class_replaceMethod(object_getClass(c), @selector(alloc), make, "@@:");
        class_replaceMethod(object_getClass(c), @selector(allocWithZone:), make, "@@:^v");
    }
    Class d = object_getClass(NSClassFromString(@"AVCaptureDevice")),
          f = object_getClass(NSClassFromString(@"AVCaptureDeviceDiscoverySession")),
          p = object_getClass(NSClassFromString(@"AVCapturePhotoSettings"));
#define SAY(c, name, f, types) class_replaceMethod(c, sel_getUid(name), (IMP)f, types)
    SAY(d, "devices", all, "@@:");
    SAY(d, "devicesWithMediaType:", allOf, "@@:@");
    SAY(d, "defaultDeviceWithMediaType:", usualOf, "@@:@");
    SAY(d, "deviceWithUniqueID:", called, "@@:@");
    SAY(d, "systemPreferredCamera", usual, "@@:");
    SAY(d, "userPreferredCamera", usual, "@@:");
    SAY(d, "authorizationStatusForMediaType:", status, "q@:@");
    SAY(d, "requestAccessForMediaType:completionHandler:", ask, "v@:@@?");
    SAY(f, "discoverySessionWithDeviceTypes:mediaType:position:", discover, "@@:@@q");
    SAY(NSClassFromString(@"AVCaptureDeviceDiscoverySession"), "devices", all, "@@:");
    // WebKit observes these two classes themselves for cameras that come and go. The notifications say the same, and
    // Darling's Foundation cannot observe a class.
    for (int i = 0; i < 2; i++) {
        Class c = i ? f : d;
        SAY(c, "addObserver:forKeyPath:options:context:", ignore, "v@:@@Q^v");
        SAY(c, "removeObserver:forKeyPath:", ignore, "v@:@@");
        SAY(c, "removeObserver:forKeyPath:context:", ignore, "v@:@@^v");
    }
    SAY(p, "photoSettings", photoSettings, "@@:");
    SAY(p, "photoSettingsWithFormat:", photoSettings, "@@:@");
}
