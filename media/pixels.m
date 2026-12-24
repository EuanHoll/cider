// Pixel formats: WebKit asks VideoToolbox for a frame in a format it can draw (drawImage(video), createImageBitmap,
// WebGL textures). Darling has the transfer session, but no conformers and no CGImage from a frame.
#import "media.h"
#import <VideoToolbox/VideoToolbox.h>
#include "../native/media/media.h"
CVPixelBufferRef SOWCopyAsBGRA(CVPixelBufferRef);

@interface SOWConformer : NSObject {
@public
    NSArray *kinds;
    NSDictionary *attributes;
}
@end

@implementation SOWConformer

- (void)dealloc {
    [kinds release];
    [attributes release];
    [super dealloc];
}

@end

static OSStatus sow_VTPixelTransferSessionTransferImage(VTPixelTransferSessionRef, CVPixelBufferRef, CVPixelBufferRef);

GIVE(OSStatus, VTPixelBufferConformerCreateWithAttributes,
     (CFAllocatorRef a, CFDictionaryRef want, SOWConformer **out)) {
    SOWConformer *c = [SOWConformer new];
    id k = ((NSDictionary *)want)[(id)kCVPixelBufferPixelFormatTypeKey];
    c->attributes = [(NSDictionary *)want copy];
    c->kinds = [[k isKindOfClass:[NSArray class]] ? k : k ? @[ k ] : @[] copy];
    *out = c;
    return 0;
}

GIVE(Boolean, VTPixelBufferConformerIsConformantPixelBuffer, (SOWConformer * c, CVPixelBufferRef b)) {
    return c && b && (!c->kinds.count || [c->kinds containsObject:@(CVPixelBufferGetPixelFormatType(b))]);
}

GIVE(OSStatus, VTPixelBufferConformerCopyConformedPixelBuffer,
     (SOWConformer * c, CVPixelBufferRef b, Boolean modifiable, CVPixelBufferRef *out)) {
    *out = NULL;
    if (!c || !b) return -12902;
    if (!modifiable && sow_VTPixelBufferConformerIsConformantPixelBuffer(c, b)) {
        *out = CVPixelBufferRetain(b);
        return 0;
    }
    OSType to = [c->kinds.firstObject unsignedIntValue];
    CVPixelBufferRef r = NULL;
    if (!to) to = CVPixelBufferGetPixelFormatType(b);
    if (to == kCVPixelFormatType_32BGRA && CVPixelBufferGetPixelFormatType(b) != to && (*out = SOWCopyAsBGRA(b)))
        return 0;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:c->attributes];
    [d removeObjectForKey:(id)kCVPixelBufferPixelFormatTypeKey];
    if (!d[(id)kCVPixelBufferIOSurfacePropertiesKey]) d[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    OSStatus e =
        CVPixelBufferCreate(NULL, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), to, (CFDictionaryRef)d, &r);
    if (e) return e;
    e = sow_VTPixelTransferSessionTransferImage(NULL, b, r);
    if (e) {
        CVPixelBufferRelease(r);
        LOG("frame of kind %.4s cannot become %.4s: %d",
            (char *)&(OSType){CFSwapInt32(CVPixelBufferGetPixelFormatType(b))}, (char *)&(OSType){CFSwapInt32(to)},
            (int)e);
        return e;
    }
    *out = r;
    return 0;
}

static void letGo(void *b, const void *p, size_t n) {
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(b);
}

GIVE(OSStatus, VTCreateCGImageFromCVPixelBuffer, (CVPixelBufferRef in, CFDictionaryRef options, CGImageRef *out)) {
    CVPixelBufferRef b = SOWCopyAsBGRA(in);
    *out = NULL;
    if (!b) return -12902;
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CGDataProviderRef p =
        CGDataProviderCreateWithData(b, CVPixelBufferGetBaseAddress(b), CVPixelBufferGetDataSize(b), letGo);
    CGColorSpaceRef s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    *out = CGImageCreate(CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 8, 32, CVPixelBufferGetBytesPerRow(b), s,
                         kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, p, NULL, false,
                         kCGRenderingIntentDefault);
    CGDataProviderRelease(p);
    CGColorSpaceRelease(s);
    return *out ? 0 : -12902;
}

// To the two planes that encoders take, for calls and recordings: by Windows' side (native/src/encode.cpp), which has
// it for its encoder. The colours keep the picture's own matrix; what comes without one, as drawn pictures do, gets
// BT.709, which WebKit then says of it.
extern uint64_t SOWMediaCall(uint32_t what, uint64_t argument);

static BOOL toPlanes(CVPixelBufferRef in, CVPixelBufferRef out) {
    OSType from = CVPixelBufferGetPixelFormatType(in);
    BOOL planes = from != kCVPixelFormatType_32BGRA,
         full = CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (planes && from != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
        from != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        return NO;
    CFTypeRef matrix = CVBufferGetAttachment(in, kCVImageBufferYCbCrMatrixKey, NULL);
    struct media_change c = {.width = (int)CVPixelBufferGetWidth(in),
                             .height = (int)CVPixelBufferGetHeight(in),
                             .w = (int)CVPixelBufferGetWidth(out),
                             .h = (int)CVPixelBufferGetHeight(out),
                             .full = full,
                             .matrix = matrix && CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) ? 6 : 1};
    c.format = !planes                                                  ? MEDIA_BGRA
               : from == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? MEDIA_NV12_FULL
                                                                        : MEDIA_NV12;
    CVPixelBufferLockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(out, 0);
    for (int i = 0; i < 2; i++) {
        if (planes || !i) {
            c.from[i] = planes ? CVPixelBufferGetBaseAddressOfPlane(in, i) : CVPixelBufferGetBaseAddress(in);
            c.stride[i] = (int)(planes ? CVPixelBufferGetBytesPerRowOfPlane(in, i) : CVPixelBufferGetBytesPerRow(in));
        }
        c.to[i] = CVPixelBufferGetBaseAddressOfPlane(out, i);
        c.steps[i] = (int)CVPixelBufferGetBytesPerRowOfPlane(out, i);
    }
    BOOL ok = c.from[0] && c.to[0] && c.to[1] && SOWMediaCall(MEDIA_NV12_FROM, (uint64_t)&c) == 1;
    CVPixelBufferUnlockBaseAddress(out, 0);
    CVPixelBufferUnlockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    CVBufferPropagateAttachments(in, out);
    return ok;
}

// WebKit scales a camera's pictures and makes canvases ready for a call with a session of these; Darling makes none.
// What is set of it (how to scale, the colours it is to have) is what the transfer below does anyway;
// compat/encoding.m takes the properties.
@interface SOWTransfer : NSObject
@end

@implementation SOWTransfer
@end

GIVE(OSStatus, VTPixelTransferSessionCreate, (CFAllocatorRef a, VTPixelTransferSessionRef *out)) {
    if (!out) return -12902;
    *out = (VTPixelTransferSessionRef)[SOWTransfer new];
    return 0;
}

GIVE(void, VTPixelTransferSessionInvalidate, (VTPixelTransferSessionRef s)) {}

// Darling's only fails. To BGRA from every kind that can be shown, scaled so that it fills the target; to another
// kind only as a plain copy.
GIVE(OSStatus, VTPixelTransferSessionTransferImage,
     (VTPixelTransferSessionRef s, CVPixelBufferRef in, CVPixelBufferRef out)) {
    if (!in || !out) return -12902;
    OSType from = CVPixelBufferGetPixelFormatType(in), to = CVPixelBufferGetPixelFormatType(out);
    size_t w = CVPixelBufferGetWidth(in), h = CVPixelBufferGetHeight(in), W = CVPixelBufferGetWidth(out),
           H = CVPixelBufferGetHeight(out);
    BOOL same = from == to && w == W && h == H;
    if (!same &&
        (to == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
         to == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) &&
        toPlanes(in, out))
        return 0;
    if (!same && to != kCVPixelFormatType_32BGRA) {
        LOG("frames of kind %08x cannot become %08x", from, to);
        return -12905;
    }
    CVPixelBufferRef b = same ? CVPixelBufferRetain(in) : SOWCopyAsBGRA(in);
    if (!b) return -12905;
    CVBufferPropagateAttachments(in, out);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(out, 0);
    size_t planes = CVPixelBufferGetPlaneCount(b);
    if (w == W && h == H) {
        for (size_t i = 0; i < MAX(planes, 1); i++) {
            const char *p = planes ? CVPixelBufferGetBaseAddressOfPlane(b, i) : CVPixelBufferGetBaseAddress(b);
            char *q = planes ? CVPixelBufferGetBaseAddressOfPlane(out, i) : CVPixelBufferGetBaseAddress(out);
            size_t a = planes ? CVPixelBufferGetBytesPerRowOfPlane(b, i) : CVPixelBufferGetBytesPerRow(b),
                   c = planes ? CVPixelBufferGetBytesPerRowOfPlane(out, i) : CVPixelBufferGetBytesPerRow(out),
                   n = planes ? CVPixelBufferGetHeightOfPlane(b, i) : h;
            if (p && q) {
                for (size_t y = 0; y < n; y++)
                    memcpy(q + y * c, p + y * a, MIN(a, c));
            }
        }
    } else {
        const uint8_t *p = CVPixelBufferGetBaseAddress(b);
        uint8_t *q = CVPixelBufferGetBaseAddress(out);
        size_t a = CVPixelBufferGetBytesPerRow(b), c = CVPixelBufferGetBytesPerRow(out);
        // Cut what sticks out, then blend four pixels
        double k = MIN((double)w / W, (double)h / H), x0 = (w - W * k) / 2, y0 = (h - H * k) / 2;
        for (size_t y = 0; y < H; y++) {
            double v = MAX(0, MIN(h - 1.0, y0 + (y + 0.5) * k - 0.5));
            size_t v0 = v, v1 = MIN(v0 + 1, h - 1);
            int fv = (v - v0) * 256;
            const uint8_t *r0 = p + v0 * a, *r1 = p + v1 * a;
            uint8_t *o = q + y * c;
            for (size_t x = 0; x < W; x++) {
                double u = MAX(0, MIN(w - 1.0, x0 + (x + 0.5) * k - 0.5));
                size_t u0 = u, u1 = MIN(u0 + 1, w - 1);
                int fu = (u - u0) * 256;
                for (int i = 0; i < 4; i++) {
                    o[x * 4 + i] = ((r0[u0 * 4 + i] * (256 - fu) + r0[u1 * 4 + i] * fu) * (256 - fv) +
                                    (r1[u0 * 4 + i] * (256 - fu) + r1[u1 * 4 + i] * fu) * fv) >>
                                   16;
                }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(out, 0);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(b);
    return 0;
}

// Turning and mirroring frames, which phones' films need when they are drawn on a canvas. Darling can't make such a
// session.
@interface SOWTurner : NSObject {
@public
    NSString *turn;
    BOOL across, down;
}
@end

@implementation SOWTurner

- (void)dealloc {
    [turn release];
    [super dealloc];
}

@end

GIVE(OSStatus, VTPixelRotationSessionCreate, (CFAllocatorRef a, SOWTurner **out)) {
    *out = [SOWTurner new];
    return 0;
}

GIVE(void, VTPixelRotationSessionInvalidate, (SOWTurner * s)) {}

GIVE(OSStatus, VTSessionSetProperty, (id s, CFStringRef key, CFTypeRef value)) {
    if (![s isKindOfClass:[SOWTurner class]]) return VTSessionSetProperty((VTSessionRef)s, key, value);
    SOWTurner *t = s;
    NSString *k = (id)key;
    if ([k isEqual:@"Rotation"]) {
        [t->turn autorelease];
        t->turn = [(id)value copy];
    } else if ([k isEqual:@"FlipHorizontalOrientation"]) {
        t->across = [(id)value boolValue];
    } else if ([k isEqual:@"FlipVerticalOrientation"]) {
        t->down = [(id)value boolValue];
    }
    return 0;
}

GIVE(OSStatus, VTPixelRotationSessionRotateImage, (SOWTurner * t, CVPixelBufferRef in, CVPixelBufferRef out)) {
    if (!t || !in || !out) return -12902;
    OSType f = CVPixelBufferGetPixelFormatType(in);
    if (f != CVPixelBufferGetPixelFormatType(out)) return -12905;
    int planes = CVPixelBufferGetPlaneCount(in), size[3] = {1, 1, 1};
    BOOL deep = f == 'x420' || f == 'xf20';
    if (!planes) {
        size[0] = f == kCVPixelFormatType_32BGRA || f == kCVPixelFormatType_32ARGB ? 4 : 0;
    } else if (planes == 2) {
        size[0] = 1 + deep;
        size[1] = 2 + 2 * deep;
    }
    if (!size[0]) return -12905;
    BOOL right = [t->turn hasSuffix:@"CW90"] && ![t->turn hasSuffix:@"CCW90"], left = [t->turn hasSuffix:@"CCW90"],
         half = [t->turn hasSuffix:@"180"];
    CVBufferPropagateAttachments(in, out);
    CVPixelBufferLockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(out, 0);
    OSStatus e = 0;
    for (int i = 0; i < MAX(planes, 1); i++) {
        const uint8_t *p = planes ? CVPixelBufferGetBaseAddressOfPlane(in, i) : CVPixelBufferGetBaseAddress(in);
        uint8_t *q = planes ? CVPixelBufferGetBaseAddressOfPlane(out, i) : CVPixelBufferGetBaseAddress(out);
        long w = planes ? CVPixelBufferGetWidthOfPlane(in, i) : CVPixelBufferGetWidth(in),
             h = planes ? CVPixelBufferGetHeightOfPlane(in, i) : CVPixelBufferGetHeight(in),
             a = planes ? CVPixelBufferGetBytesPerRowOfPlane(in, i) : CVPixelBufferGetBytesPerRow(in);
        long W = planes ? CVPixelBufferGetWidthOfPlane(out, i) : CVPixelBufferGetWidth(out),
             H = planes ? CVPixelBufferGetHeightOfPlane(out, i) : CVPixelBufferGetHeight(out),
             b = planes ? CVPixelBufferGetBytesPerRowOfPlane(out, i) : CVPixelBufferGetBytesPerRow(out);
        int n = size[i];
        if (!p || !q || W != (left || right ? h : w) || H != (left || right ? w : h)) {
            e = -12902;
            break;
        }
        for (long y = 0; y < H; y++) { // where the row's first pixel comes from, and the step to the next
            // Mirrored after turning
            long X = 0, Y = y, dx = 1;
            if (t->across) {
                X = W - 1;
                dx = -1;
            }
            if (t->down) Y = H - 1 - y;
            long x0, y0, sx, sy;
            if (right) {
                x0 = Y;
                y0 = h - 1 - X;
                sx = 0;
                sy = -dx;
            } else if (left) {
                x0 = w - 1 - Y;
                y0 = X;
                sx = 0;
                sy = dx;
            } else if (half) {
                x0 = w - 1 - X;
                y0 = h - 1 - Y;
                sx = -dx;
                sy = 0;
            } else {
                x0 = X;
                y0 = Y;
                sx = dx;
                sy = 0;
            }
            const uint8_t *s = p + y0 * a + x0 * n;
            long step = sy * a + sx * n;
            uint8_t *o = q + y * b;
            if (n == 4) {
                for (long x = 0; x < W; x++, s += step)
                    ((uint32_t *)o)[x] = *(const uint32_t *)s;
            } else if (n == 2) {
                for (long x = 0; x < W; x++, s += step)
                    ((uint16_t *)o)[x] = *(const uint16_t *)s;
            } else {
                for (long x = 0; x < W; x++, s += step)
                    o[x] = *s;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(out, 0);
    CVPixelBufferUnlockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    return e;
}
