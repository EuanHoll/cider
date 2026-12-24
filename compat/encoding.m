// VideoToolbox' encoder (VTCompressionSession) on Windows' own (native/src/encode.cpp): H.264 and HEVC for calls
// between browsers, for recordings a page makes (MediaRecorder) and for WebCodecs. Darling's asks an x264 that Cider
// does not have, and it begins anew, with a whole picture, at every change of the bit rate; a call changes that
// several times a second. Interposed, as WebKit's libwebrtc takes these functions directly and not by name.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <pthread.h>
#include <elfcalls.h>
#include "../native/media/media.h"

// Like media/media.h's LOG, for the same file of a test: WebKit's GPU process keeps nothing written to stderr
static FILE *talk(void) {
    static FILE *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (access("/usr/local/lib/media-log", F_OK)) return;
        char p[64];
        snprintf(p, sizeof p, "/private/tmp/media-%d.log", getpid());
        f = fopen(p, "a");
    });
    return f;
}

#define LOG(...)                                                                    \
    do {                                                                            \
        FILE *f_ = talk();                                                          \
        if (f_) fprintf(f_, "[encoder] " __VA_ARGS__), fputc('\n', f_), fflush(f_); \
    } while (0)

static uint64_t (*mediaCall)(uint32_t what, uint64_t argument);

static int64_t call(uint32_t what, uint64_t argument) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const struct elf_calls **e = dlsym(RTLD_DEFAULT, "_elfcalls");
        void *l = e && *e ? (*e)->dlopen("cider-media") : NULL;
        if (l) mediaCall = (*e)->dlsym(l, "media_call");
    });
    return mediaCall ? (int64_t)mediaCall(what, argument) : 0;
}

// For compat/devices.m
__attribute__((visibility("hidden"))) int64_t SOWWindowsMedia(uint32_t what, uint64_t argument) {
    return call(what, argument);
}

static int codecOf(CMVideoCodecType t) {
    return t == kCMVideoCodecType_H264 ? MEDIA_H264 : t == kCMVideoCodecType_HEVC ? MEDIA_HEVC : 0;
}

// Darling has a stub; libwebrtc's decoders put a packet into its buffer with it.
static OSStatus put(const void *from, CMBlockBufferRef b, size_t at, size_t n) {
    if (!from || !b) return kCMBlockBufferBadPointerParameterErr;
    if (at + n > CMBlockBufferGetDataLength(b)) return kCMBlockBufferBadLengthParameterErr;
    for (size_t here; n; from = (const char *)from + here, at += here, n -= here) {
        char *p;
        OSStatus e = CMBlockBufferGetDataPointer(b, at, &here, NULL, &p);
        if (e) return e;
        if (!here) return kCMBlockBufferBadLengthParameterErr;
        here = MIN(here, n);
        memcpy(p, from, here);
    }
    return 0;
}

typedef void (^Handler)(OSStatus, VTEncodeInfoFlags, CMSampleBufferRef);

// A picture on its way
@interface SOWEncoded : NSObject {
@public
    CVPixelBufferRef image;
    CMTime at, lasts;
    int64_t time;
    BOOL whole;
    void *refcon;
    Handler handler;
}
@end

@implementation SOWEncoded

- (void)dealloc {
    CVPixelBufferRelease(image);
    [handler release];
    [super dealloc];
}

@end

@interface SOWEncoder : NSObject {
@public
    int codec, width, height;
    OSType format;
    CVPixelBufferPoolRef pool;
    VTCompressionOutputCallback callback;
    void *refcon;
    dispatch_queue_t queue;
    dispatch_semaphore_t room;
    // under the lock
    pthread_mutex_t lock;
    NSMutableDictionary *properties;
    BOOL over, hurry;
    int waiting, bitrate;
    // Used on the queue only
    uint64_t encoder;
    int64_t last;
    NSMutableArray *under;
    CMFormatDescriptionRef description;
    NSData *sets;
}
@end

static BOOL number(SOWEncoder *s, NSString *k, double *v) {
    NSNumber *n = s->properties[k];
    if (![n isKindOfClass:[NSNumber class]]) return NO;
    *v = n.doubleValue;
    return YES;
}

// The parameter sets apart, everything else with its length before it as Apple's formats have it.
static void part(const uint8_t *p, size_t n, void (^f)(const uint8_t *, size_t)) {
    size_t from = 0;
    BOOL in = NO;
    for (size_t i = 0; i + 2 < n;) {
        if (p[i + 2] > 1) {
            i += 3;
            continue;
        }
        if (p[i] || p[i + 1] || p[i + 2] != 1) {
            i++;
            continue;
        }
        if (in) {
            size_t to = i;
            while (to > from && !p[to - 1])
                to--;
            f(p + from, to - from);
        }
        from = i += 3;
        in = YES;
    }
    if (in && from < n) f(p + from, n - from);
}

static void two(NSMutableData *d, size_t n) {
    uint8_t b[2] = {n >> 8, n};
    [d appendBytes:b length:2];
}

// avcC or hvcC; also for media/formats.m
NSData *SOWParameterRecord(int codec, NSArray<NSData *> *sets) {
    NSMutableData *c = [NSMutableData data];
    NSData *s = nil;
    NSMutableArray *kinds[3] = {[NSMutableArray array], [NSMutableArray array], [NSMutableArray array]};
    for (NSData *d in sets) {
        const uint8_t *p = d.bytes;
        int k = codec == MEDIA_H264 ? (p[0] & 31) - 6 : (p[0] >> 1 & 63) - 32;
        if (k < 0 || k > 2 || d.length < 4) continue;
        [kinds[k] addObject:d];
        if (k == 1) s = d;
    }
    if (!s || !kinds[2].count) return nil;
    const uint8_t *p = s.bytes;
    if (codec == MEDIA_H264) {
        uint8_t head[] = {1, p[1], p[2], p[3], 0xff};
        [c appendBytes:head length:5];
    } else {
        uint8_t plain[16] = {0};
        size_t n = 0;
        for (size_t i = 2, zeros = 0; i < s.length && n < 13; i++) {
            if (zeros >= 2 && p[i] == 3) {
                zeros = 0;
                continue;
            }
            zeros = p[i] ? 0 : zeros + 1;
            plain[n++] = p[i];
        }
        uint8_t head[23] = {1};
        memcpy(head + 1, plain + 1, 12);
        head[13] = 0xf0;
        head[15] = 0xfc;
        head[16] = 0xfd;
        head[17] = head[18] = 0xf8;
        head[21] = ((plain[0] >> 1 & 7) + 1) << 3 | (plain[0] & 1) << 2 | 3;
        head[22] = 3;
        [c appendBytes:head length:23];
    }
    for (int k = codec == MEDIA_H264; k < 3; k++) {
        if (codec == MEDIA_H264) {
            uint8_t n = (k == 1 ? 0xe0 : 0) | (uint8_t)kinds[k].count;
            [c appendBytes:&n length:1];
        } else {
            uint8_t type = 0x80 | (32 + k);
            [c appendBytes:&type length:1];
            two(c, kinds[k].count);
        }
        for (NSData *d in kinds[k]) {
            two(c, d.length);
            [c appendData:d];
        }
    }
    return c;
}

@implementation SOWEncoder

- (void)dealloc {
    if (encoder) call(MEDIA_ENCODE_CLOSE, encoder);
    if (description) CFRelease(description);
    if (pool) CVPixelBufferPoolRelease(pool);
    if (queue) dispatch_release(queue);
    if (room) dispatch_release(room);
    [properties release];
    [under release];
    [sets release];
    pthread_mutex_destroy(&lock);
    [super dealloc];
}

- (void)give:(SOWEncoded *)p status:(OSStatus)e flags:(VTEncodeInfoFlags)f sample:(CMSampleBufferRef)s {
    pthread_mutex_lock(&lock);
    BOOL no = over;
    pthread_mutex_unlock(&lock);
    if (no) return;
    if (e || f) LOG("picture %lld: %d, %x", p->time, (int)e, (int)f);
    if (p->handler)
        p->handler(e, f, s);
    else if (callback)
        callback(refcon, p->refcon, e, f, s);
}

- (BOOL)open {
    if (encoder) return YES;
    pthread_mutex_lock(&lock);
    double rate = 0, fps = 30, base = 1;
    number(self, (id)kVTCompressionPropertyKey_AverageBitRate, &rate);
    number(self, (id)kVTCompressionPropertyKey_ExpectedFrameRate, &fps);
    number(self, @"BaseLayerFrameRateFraction", &base);
    NSString *profile = [[properties[(id)kVTCompressionPropertyKey_ProfileLevel] retain] autorelease];
    bitrate = rate;
    id curve = properties[(id)kVTCompressionPropertyKey_TransferFunction];
    BOOL srgb = [curve isKindOfClass:[NSString class]] && [curve hasSuffix:@"sRGB"],
         sd = [properties[(id)kVTCompressionPropertyKey_YCbCrMatrix] isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_601_4];
    pthread_mutex_unlock(&lock);
    if (fps < 1 || fps > 120) fps = 30;
    if (rate <= 0) rate = MAX(300000., width * (double)height * fps * .1);
    struct media_encode_open o = {codec,
                                  width,
                                  height,
                                  (int)rate,
                                  (int)(fps + .5),
                                  !profile || [profile containsString:@"High"] ? 2
                                  : [profile containsString:@"Main"]           ? 1
                                                                               : 0,
                                  base < 1 ? 2 : 1,
                                  sd ? 6 : 1,
                                  srgb ? 13 : 1};
    encoder = call(MEDIA_ENCODE_OPEN, (uint64_t)&o);
    LOG("%d, %dx%d, %d bit/s, profile %d: %s", codec, width, height, o.bitrate, o.profile,
        encoder ? "open" : "cannot be opened");
    return encoder != 0;
}

- (CMSampleBufferRef)sampleOf:(struct media_encode *)m for:(SOWEncoded *)p CF_RETURNS_RETAINED {
    NSMutableData *d = [NSMutableData dataWithCapacity:m->size + 64];
    NSMutableArray *found = [NSMutableArray array];
    __block BOOL loose = codec == MEDIA_H264;
    part(m->data, m->size, ^(const uint8_t *b, size_t n) {
        if (!n) return;
        int type = codec == MEDIA_H264 ? b[0] & 31 : b[0] >> 1 & 63;
        BOOL set = codec == MEDIA_H264 ? type == 7 || type == 8 : type >= 32 && type <= 34;
        if (set) {
            [found addObject:[NSData dataWithBytes:b length:n]];
            return;
        }
        if (type == (codec == MEDIA_H264 ? 9 : 35)) return;
        if (type >= 1 && type <= 5 && b[0] & 0x60) loose = NO;
        uint32_t l = CFSwapInt32HostToBig((uint32_t)n);
        [d appendBytes:&l length:4];
        [d appendBytes:b length:n];
    });
    if (found.count) {
        NSData *r = SOWParameterRecord(codec, found);
        if (r && ![r isEqualToData:sets]) {
            LOG("description: %s", r.description.UTF8String);
            [sets release];
            sets = [r retain];
            if (description) CFRelease(description);
            description = NULL;
            CMVideoFormatDescriptionCreate(NULL, codec == MEDIA_H264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                                           width, height, (CFDictionaryRef) @{
                                               (id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms :
                                                   @{codec == MEDIA_H264 ? @"avcC" : @"hvcC" : r}
                                           },
                                           &description);
        }
    }
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef s = NULL;
    size_t n = d.length;
    if (!description || !n) return NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n, NULL, NULL, 0, n, kCMBlockBufferAssureMemoryNowFlag, &block))
        return NULL;
    put(d.bytes, block, 0, n);
    CMSampleTimingInfo t = {p->lasts, p->at, p->at};
    if (CMSampleBufferCreate(NULL, block, true, NULL, NULL, description, 1, 1, &t, 1, &n, &s)) s = NULL;
    CFRelease(block);
    if (!s) return NULL;
    NSArray *all = (id)CMSampleBufferGetSampleAttachmentsArray(s, true);
    NSMutableDictionary *a = all.count ? all[0] : nil;
    if (!m->key) a[(id)kCMSampleAttachmentKey_NotSync] = @YES;
    a[@"DependsOnOthers"] = @(!m->key);
    if (loose) a[(id)kCMSampleAttachmentKey_IsDependedOnByOthers] = @NO;
    return s;
}

// A packet; pictures from before its own that got none were left out by the encoder
- (void)take:(struct media_encode *)m {
    while (under.count) {
        SOWEncoded *p = [[under[0] retain] autorelease];
        if (p->time > m->time) return;
        [under removeObjectAtIndex:0];
        if (p->time < m->time) {
            [self give:p status:0 flags:kVTEncodeInfo_FrameDropped sample:NULL];
            continue;
        }
        CMSampleBufferRef s = [self sampleOf:m for:p];
        [self give:p status:s ? 0 : kVTVideoEncoderMalfunctionErr flags:0 sample:s];
        if (s) CFRelease(s);
        return;
    }
}

- (void)encode:(SOWEncoded *)p {
    pthread_mutex_lock(&lock);
    BOOL no = over;
    int rate = bitrate;
    pthread_mutex_unlock(&lock);
    if (no) return;
    if (![self open]) {
        [self give:p status:kVTVideoEncoderMalfunctionErr flags:0 sample:NULL];
        return;
    }
    OSType f = CVPixelBufferGetPixelFormatType(p->image);
    BOOL planes = f != kCVPixelFormatType_32BGRA;
    struct media_encode m = {.encoder = encoder,
                             .bitrate = rate,
                             .key = p->whole,
                             .width = (int)CVPixelBufferGetWidth(p->image),
                             .height = (int)CVPixelBufferGetHeight(p->image)};
    m.format = !planes                                               ? MEDIA_BGRA
               : f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? MEDIA_NV12_FULL
                                                                     : MEDIA_NV12;
    int64_t t =
        CMTIME_IS_NUMERIC(p->at) ? CMTimeConvertScale(p->at, 1000000, kCMTimeRoundingMethod_Default).value : last + 1;
    if (t <= last) t = last + 1;
    m.time = p->time = last = t;
    if (CVPixelBufferLockBaseAddress(p->image, kCVPixelBufferLock_ReadOnly)) {
        [self give:p status:kVTPixelTransferNotSupportedErr flags:0 sample:NULL];
        return;
    }
    for (int i = 0; i < 1 + planes; i++) {
        m.from[i] = planes ? CVPixelBufferGetBaseAddressOfPlane(p->image, i) : CVPixelBufferGetBaseAddress(p->image);
        m.stride[i] =
            (int)(planes ? CVPixelBufferGetBytesPerRowOfPlane(p->image, i) : CVPixelBufferGetBytesPerRow(p->image));
    }
    [under addObject:p];
    int64_t got = m.from[0] ? call(MEDIA_ENCODE, (uint64_t)&m) : -1;
    CVPixelBufferUnlockBaseAddress(p->image, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(p->image);
    p->image = NULL;
    LOG("picture %lld of %dx%d: %lld, %lld bytes%s", p->time, m.width, m.height, got, m.size, m.key ? ", whole" : "");
    if (got < 0) {
        NSArray *all = [[under copy] autorelease];
        [under removeAllObjects];
        call(MEDIA_ENCODE_CLOSE, encoder);
        encoder = 0;
        for (SOWEncoded *o in all)
            [self give:o status:kVTVideoEncoderMalfunctionErr flags:0 sample:NULL];
        return;
    }
    while (got == 1) {
        [self take:&m];
        struct media_encode more = {.encoder = encoder};
        m = more;
        got = under.count ? call(MEDIA_ENCODE, (uint64_t)&m) : 0;
    }
}

- (void)finish {
    for (int i = 0; i < 100 && encoder && under.count; i++) {
        struct media_encode m = {.encoder = encoder};
        int64_t got = call(MEDIA_ENCODE, (uint64_t)&m);
        if (got == 1)
            [self take:&m];
        else if (got < 0)
            break;
        else
            usleep(2000);
    }
    while (under.count) {
        SOWEncoded *p = [[under[0] retain] autorelease];
        [under removeObjectAtIndex:0];
        [self give:p status:0 flags:kVTEncodeInfo_FrameDropped sample:NULL];
    }
}

@end

static void *own;

static SOWEncoder *ours(CFTypeRef s) {
    return s && object_getClass((id)s) == [SOWEncoder class] ? (SOWEncoder *)s : nil;
}

static void on(SOWEncoder *s, void (^f)(void)) {
    if (dispatch_get_specific(&own) == s) {
        f();
    } else {
        dispatch_sync(s->queue, ^{
            @autoreleasepool {
                f();
            }
        });
    }
}

static OSStatus create(CFAllocatorRef a, int32_t w, int32_t h, CMVideoCodecType type, CFDictionaryRef wanted,
                       CFDictionaryRef source, CFAllocatorRef data, VTCompressionOutputCallback callback, void *refcon,
                       VTCompressionSessionRef *out) {
    if (!out || w <= 0 || h <= 0) return kVTParameterErr;
    *out = NULL;
    if (!codecOf(type) || !call(MEDIA_ENCODES, codecOf(type))) return kVTCouldNotFindVideoEncoderErr;
    SOWEncoder *s = [SOWEncoder new];
    s->codec = codecOf(type);
    s->width = w;
    s->height = h;
    s->callback = callback;
    s->refcon = refcon;
    s->last = INT64_MIN / 2;
    s->under = [NSMutableArray new];
    s->properties = [NSMutableDictionary new];
    pthread_mutex_init(&s->lock, NULL);
    s->queue = dispatch_queue_create(
        "sow.encoder", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_queue_set_specific(s->queue, &own, s, NULL);
    s->room = dispatch_semaphore_create(3);
    s->hurry = [((NSDictionary *)wanted)[(id)kVTCompressionPropertyKey_RealTime] boolValue];
    NSMutableDictionary *p = source ? [[(id)source mutableCopy] autorelease] : [NSMutableDictionary dictionary];
    id f = p[(id)kCVPixelBufferPixelFormatTypeKey];
    if ([f isKindOfClass:[NSArray class]]) f = [f firstObject];
    s->format = f ? [f unsignedIntValue] : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    p[(id)kCVPixelBufferPixelFormatTypeKey] = @(s->format);
    p[(id)kCVPixelBufferWidthKey] = @(w);
    p[(id)kCVPixelBufferHeightKey] = @(h);
    if (!p[(id)kCVPixelBufferIOSurfacePropertiesKey]) p[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolCreate(NULL, NULL, (CFDictionaryRef)p, &s->pool);
    *out = (VTCompressionSessionRef)s;
    return 0;
}

static OSStatus add(VTCompressionSessionRef session, CVImageBufferRef image, CMTime at, CMTime lasts,
                    CFDictionaryRef options, void *refcon, VTEncodeInfoFlags *info, Handler handler) {
    SOWEncoder *s = ours(session);
    if (info) *info = 0;
    if (!s || !image) return kVTParameterErr;
    OSType f = CVPixelBufferGetPixelFormatType(image);
    if (f != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && f != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
        f != kCVPixelFormatType_32BGRA)
        return kVTPixelTransferNotSupportedErr;
    pthread_mutex_lock(&s->lock);
    BOOL over = s->over, full = s->hurry && s->waiting > 2;
    if (!over && !full) s->waiting++;
    pthread_mutex_unlock(&s->lock);
    if (over) return kVTInvalidSessionErr;
    SOWEncoded *p = [SOWEncoded new];
    p->at = at;
    p->lasts = lasts;
    p->refcon = refcon;
    p->handler = [handler copy];
    p->whole = [((NSDictionary *)options)[(id)kVTEncodeFrameOptionKey_ForceKeyFrame] boolValue];
    if (info) *info = kVTEncodeInfo_Asynchronous;
    // A call that cannot keep up leaves pictures out rather than fall behind
    if (full) {
        dispatch_async(s->queue, ^{
            @autoreleasepool {
                [s give:p status:0 flags:kVTEncodeInfo_FrameDropped sample:NULL];
                [p release];
            }
        });
        return 0;
    }
    p->image = CVPixelBufferRetain(image);
    BOOL wait = !s->hurry && dispatch_get_specific(&own) != s;
    if (wait) dispatch_semaphore_wait(s->room, DISPATCH_TIME_FOREVER);
    dispatch_async(s->queue, ^{
        @autoreleasepool {
            [s encode:p];
            [p release];
            pthread_mutex_lock(&s->lock);
            s->waiting--;
            pthread_mutex_unlock(&s->lock);
            if (wait) dispatch_semaphore_signal(s->room);
        }
    });
    return 0;
}

static OSStatus encodeFrame(VTCompressionSessionRef s, CVImageBufferRef image, CMTime at, CMTime lasts,
                            CFDictionaryRef options, void *refcon, VTEncodeInfoFlags *info) {
    return add(s, image, at, lasts, options, refcon, info, nil);
}

static OSStatus encodeHandled(VTCompressionSessionRef s, CVImageBufferRef image, CMTime at, CMTime lasts,
                              CFDictionaryRef options, VTEncodeInfoFlags *info, Handler h) {
    return h ? add(s, image, at, lasts, options, NULL, info, h) : kVTParameterErr;
}

static OSStatus complete(VTCompressionSessionRef session, CMTime until) {
    SOWEncoder *s = ours(session);
    if (!s) return kVTParameterErr;
    if (s->over) return kVTInvalidSessionErr;
    on(s, ^{ [s finish]; });
    return 0;
}

static OSStatus prepare(VTCompressionSessionRef session) {
    SOWEncoder *s = ours(session);
    if (!s) return kVTParameterErr;
    __block BOOL ok = YES;
    on(s, ^{
        if (!s->over) ok = [s open];
    });
    return ok ? 0 : kVTCouldNotFindVideoEncoderErr;
}

static CVPixelBufferPoolRef poolOf(VTCompressionSessionRef session) {
    SOWEncoder *s = ours(session);
    return s && !s->over ? s->pool : NULL;
}

static void invalidate(VTCompressionSessionRef session) {
    SOWEncoder *s = ours(session);
    if (!s) return;
    pthread_mutex_lock(&s->lock);
    BOOL was = s->over;
    s->over = YES;
    pthread_mutex_unlock(&s->lock);
    if (was) return;
    // No callback after this returns
    on(s, ^{
        if (s->encoder) call(MEDIA_ENCODE_CLOSE, s->encoder);
        s->encoder = 0;
        [s->under removeAllObjects];
    });
}

static OSStatus setProperty(VTSessionRef session, CFStringRef key, CFTypeRef value) {
    SOWEncoder *s = ours(session);
    if (!s && session && !strcmp(object_getClassName((id)session), "SOWTransfer")) return 0;
    if (!s) return VTSessionSetProperty(session, key, value);
    if (!key) return kVTParameterErr;
    if (s->over) return kVTInvalidSessionErr;
    pthread_mutex_lock(&s->lock);
    s->properties[(id)key] = (id)value;
    if (CFEqual(key, kVTCompressionPropertyKey_AverageBitRate) && value) s->bitrate = [(id)value intValue];
    if (CFEqual(key, kVTCompressionPropertyKey_RealTime)) s->hurry = [(id)value boolValue];
    pthread_mutex_unlock(&s->lock);
    return 0;
}

static OSStatus setProperties(VTSessionRef session, CFDictionaryRef all) {
    if (!ours(session)) return VTSessionSetProperties(session, all);
    for (id k in (id)all)
        setProperty(session, (CFStringRef)k, (CFTypeRef)((NSDictionary *)all)[k]);
    return 0;
}

static OSStatus copyProperty(VTSessionRef session, CFStringRef key, CFAllocatorRef a, void *out) {
    SOWEncoder *s = ours(session);
    if (!s) return VTSessionCopyProperty(session, key, a, out);
    if (!key || !out) return kVTParameterErr;
    if (CFEqual(key, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)) {
        *(CFTypeRef *)out = s->codec == MEDIA_HEVC ? kCFBooleanTrue : kCFBooleanFalse;
        return 0;
    }
    pthread_mutex_lock(&s->lock);
    id v = [s->properties[(id)key] retain];
    pthread_mutex_unlock(&s->lock);
    *(id *)out = v;
    return v ? 0 : kVTPropertyNotSupportedErr;
}

// The parameter sets out of a description's hvcC; Darling has it for H.264 only.
static OSStatus hevcSet(CMFormatDescriptionRef d, size_t index, const uint8_t **set, size_t *size, size_t *count,
                        int *length) {
    NSDictionary *atoms =
        d ? (id)CMFormatDescriptionGetExtension(d, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) : nil;
    NSData *h = [atoms isKindOfClass:[NSDictionary class]] ? atoms[@"hvcC"] : nil;
    if (![h isKindOfClass:[NSData class]] || h.length < 23) return kCMFormatDescriptionError_InvalidParameter;
    const uint8_t *p = h.bytes, *end = p + h.length;
    if (length) *length = (p[21] & 3) + 1;
    size_t n = 0;
    BOOL found = NO;
    int arrays = p[22];
    p += 23;
    while (arrays-- && end - p >= 3) {
        int many = p[1] << 8 | p[2];
        p += 3;
        while (many-- && end - p >= 2) {
            size_t l = p[0] << 8 | p[1];
            p += 2;
            if (end - p < l) return kCMFormatDescriptionError_InvalidParameter;
            if (n++ == index) {
                found = YES;
                if (set) *set = p;
                if (size) *size = l;
            }
            p += l;
        }
    }
    if (count) *count = n;
    return found || (!set && !size) ? 0 : kCMFormatDescriptionError_InvalidParameter;
}

static struct {
    const void *n, *o;
    const char *name;
} const given[] = {

#define GIVEN(NEW, OLD) {(void *)NEW, (void *)OLD, #OLD},
// clang-format off
#define ALL \
    GIVEN(create, VTCompressionSessionCreate) \
    GIVEN(encodeFrame, VTCompressionSessionEncodeFrame) \
    GIVEN(encodeHandled, VTCompressionSessionEncodeFrameWithOutputHandler) \
    GIVEN(complete, VTCompressionSessionCompleteFrames) \
    GIVEN(prepare, VTCompressionSessionPrepareToEncodeFrames) \
    GIVEN(poolOf, VTCompressionSessionGetPixelBufferPool) \
    GIVEN(invalidate, VTCompressionSessionInvalidate) \
    GIVEN(setProperty, VTSessionSetProperty) \
    GIVEN(setProperties, VTSessionSetProperties) \
    GIVEN(copyProperty, VTSessionCopyProperty) \
    GIVEN(hevcSet, CMVideoFormatDescriptionGetHEVCParameterSetAtIndex) \
    GIVEN(put, CMBlockBufferReplaceDataBytes)
    // clang-format on
    ALL
#undef GIVEN
};
#define GIVEN(NEW, OLD) {(void *)NEW, (void *)OLD},

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *n, *o;
} interposed[] = {ALL};

// WebKit's own code asks for them by name (softlink.m)
const void *SOWFindEncoding(const char *name) {
    if (!strncmp(name, "VTC", 3) || !strncmp(name, "VTS", 3) ||
        !strcmp(name, "CMVideoFormatDescriptionGetHEVCParameterSetAtIndex")) {
        for (size_t i = 0; i < sizeof given / sizeof *given; i++)
            if (!strcmp(given[i].name, name)) return given[i].n;
    }
    return NULL;
}
