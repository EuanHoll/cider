// Round gradients took Darling 0.1 s for a million pixels and conic ones 0.4 s, because it works out the color of
// each pixel from the gradient's stops, with one processor. Large ones are common behind a page's title. Here the
// colors come from a table, which Darling's quick straight gradient fills, and all processors help.
#include "interpose.h"
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <dispatch/dispatch.h>
#include <math.h>
extern void CGContextDrawConicGradient(CGContextRef c, CGGradientRef g, CGPoint center, CGFloat angle);

enum { COLORS = 2048 };

static void freed(void *info, const void *data, size_t size) { free((void *)data); }

static BOOL ours(CGContextRef c) {
    static Class k;
    if (!k) k = objc_getClass("O2Context_builtin");
    return c && [(id)c isKindOfClass:k];
}

static BOOL table(CGGradientRef g, uint32_t *to) {
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(to, COLORS, 1, 8, COLORS * 4, rgb,
                                           kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(rgb);
    if (!c) return NO;
    CGContextDrawLinearGradient(c, g, CGPointMake(.5, 0), CGPointMake(COLORS - .5, 0),
                                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGContextFlush(c);
    CGContextRelease(c);
    return YES;
}

// line: fills one row of pixels; the place of the first one and the way to the next are in the coordinates of the
// page
static BOOL paint(CGContextRef c, void (^line)(uint32_t *to, int n, double x, double y, double dx, double dy)) {
    CGRect clip = CGContextGetClipBoundingBox(c);
    if (CGRectIsEmpty(clip)) return YES;
    CGAffineTransform t = CGContextGetUserSpaceToDeviceSpaceTransform(c);
    if (CGRectIsInfinite(clip) || fabs(t.a * t.d - t.b * t.c) < 1e-9) return NO;
    CGRect r = CGRectIntegral(CGRectApplyAffineTransform(clip, t));
    if (!(r.size.width * r.size.height < 64e6)) return NO;
    int w = r.size.width, h = r.size.height;
    uint32_t *p = w > 0 && h > 0 ? malloc((size_t)w * h * 4) : NULL;
    if (!p) return NO;
    CGAffineTransform back = CGAffineTransformInvert(t);
    void (^row)(size_t) = ^(size_t y) {
        CGPoint a = CGPointApplyAffineTransform(CGPointMake(r.origin.x + .5, r.origin.y + y + .5), back);
        line(p + y * w, w, a.x, a.y, back.a, back.b);
    };
    int bands = MIN(8, (size_t)w * h / 32768);
    if (bands < 2) {
        for (int y = 0; y < h; y++)
            row(y);
    } else {
        dispatch_apply(bands, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t b) {
            for (size_t y = b * h / bands, end = (b + 1) * h / bands; y < end; y++)
                row(y);
        });
    }
    CGDataProviderRef d = CGDataProviderCreateWithData(NULL, p, (size_t)w * h * 4, freed);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef i =
        CGImageCreate(w, h, 8, 32, (size_t)w * 4, rgb, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, d,
                      NULL, false, kCGRenderingIntentDefault);
    // Now a unit is a pixel, and the first row the one above
    CGColorSpaceRelease(rgb);
    CGDataProviderRelease(d);
    CGContextSaveGState(c);
    CGContextConcatCTM(c, back);
    CGContextScaleCTM(c, 1, -1);
    CGContextSetInterpolationQuality(c, kCGInterpolationNone);
    CGContextDrawImage(c, CGRectMake(r.origin.x, -r.origin.y - h, w, h), i);
    CGContextRestoreGState(c);
    CGImageRelease(i);
    return YES;
}

static void radial(CGContextRef c, CGGradientRef g, CGPoint c0, CGFloat r0, CGPoint c1, CGFloat r1,
                   CGGradientDrawingOptions options) {
    uint32_t *all = ours(c) && g ? calloc(COLORS + 2, 4) : NULL;
    if (!all || !table(g, all + 1)) {
        free(all);
        return CGContextDrawRadialGradient(c, g, c0, r0, c1, r1, options);
    }
    // One more at each end for what lies outside
    BOOL before = options & kCGGradientDrawsBeforeStartLocation, after = options & kCGGradientDrawsAfterEndLocation;
    all[0] = before ? all[1] : 0;
    all[COLORS + 1] = after ? all[COLORS] : 0;
    double cx = c1.x - c0.x, cy = c1.y - c0.y, dr = r1 - r0, a = cx * cx + cy * cy - dr * dr;
    BOOL done = paint(c, ^(uint32_t *to, int n, double x, double y, double dx, double dy) {
        // Around one point, nearly always
        x -= c0.x;
        y -= c0.y;
        if (!cx && !cy) {
            if (!dr) {
                memset(to, 0, n * 4);
                return;
            }
            float k = COLORS / dr, o = r0 * k;
            for (int i = 0; i < n; i++) {
                float px = x + i * dx, py = y + i * dy, s = sqrtf(px * px + py * py) * k - o;
                to[i] = all[s < 0 ? 0 : s >= COLORS ? COLORS + 1 : (int)s + 1];
            }
            return;
        }
        // The circle through the point that was drawn last: r0 + s dr away from c0 + s (c1 - c0)
        for (int i = 0; i < n; i++) {
            double px = x + i * dx, py = y + i * dy, b = px * cx + py * cy + r0 * dr, q = px * px + py * py - r0 * r0,
                   s[2];
            int many = 0;
            to[i] = 0;
            if (fabs(a) < 1e-9) {
                if (b) s[many++] = q / (2 * b);
            } else {
                double d = b * b - a * q;
                if (d < 0) continue;
                d = sqrt(d);
                s[0] = (b + d) / a;
                s[1] = (b - d) / a;
                many = 2;
                if (s[0] < s[1]) {
                    double k = s[0];
                    s[0] = s[1];
                    s[1] = k;
                }
            }
            for (int j = 0; j < many; j++) {
                if (r0 + s[j] * dr >= 0 && (s[j] >= 0 || before) && (s[j] <= 1 || after)) {
                    to[i] = all[s[j] < 0 ? 0 : s[j] >= 1 ? (s[j] > 1 ? COLORS + 1 : COLORS) : (int)(s[j] * COLORS) + 1];
                    break;
                }
            }
        }
    });
    free(all);
    if (!done) CGContextDrawRadialGradient(c, g, c0, r0, c1, r1, options);
}

INTERPOSE(radial, CGContextDrawRadialGradient);

// atan2 as a part of a whole turn, 0 to 1; wrong by less than a thousandth of a degree
static float turn(float y, float x) {
    float ax = fabsf(x), ay = fabsf(y), big = MAX(ax, ay), k = big > 0 ? MIN(ax, ay) / big : 0, s = k * k;
    float r = ((((((-.0040540580f * s + .0218612288f) * s - .0559098861f) * s + .0964200441f) * s - .1390853351f) * s +
                .1994653599f) *
                   s -
               .3332985605f) *
                  s * k +
              k * .9999993329f;
    if (ay > ax) r = (float)M_PI_2 - r;
    if (x < 0) r = (float)M_PI - r;
    r *= (float)(.5 / M_PI);
    return y < 0 ? 1 - r : r;
}

static void conic(CGContextRef c, CGGradientRef g, CGPoint m, CGFloat angle) {
    uint32_t *all = ours(c) && g ? calloc(COLORS, 4) : NULL;
    if (!all || !table(g, all)) {
        free(all);
        return CGContextDrawConicGradient(c, g, m, angle);
    }
    float start = angle / (2 * M_PI);
    start -= floorf(start);
    BOOL done = paint(c, ^(uint32_t *to, int n, double x, double y, double dx, double dy) {
        for (int i = 0; i < n; i++) {
            float s = turn(y - m.y + i * dy, x - m.x + i * dx) - start;
            if (s < 0) s += 1;
            int k = s * COLORS;
            to[i] = all[k < 0 ? 0 : k >= COLORS ? COLORS - 1 : k];
        }
    });
    free(all);
    if (!done) CGContextDrawConicGradient(c, g, m, angle);
}

INTERPOSE(conic, CGContextDrawConicGradient);

// Black to clear, given as grey, in a gradient of a red, green and blue space: Darling made no gradient of that at
// all. So the soft end of a long address was missing.
static CGGradientRef made(CGColorSpaceRef space, CFArrayRef colors, const CGFloat *at) {
    CFIndex n = colors ? CFArrayGetCount(colors) : 0;
    BOOL grey = NO;
    if (!space || CGColorSpaceGetModel(space) != kCGColorSpaceModelRGB)
        return CGGradientCreateWithColors(space, colors, at);
    for (CFIndex i = 0; i < n; i++)
        if (CGColorGetNumberOfComponents((CGColorRef)CFArrayGetValueAtIndex(colors, i)) == 2) grey = YES;
    if (!grey) return CGGradientCreateWithColors(space, colors, at);
    CFMutableArrayRef all = CFArrayCreateMutable(NULL, n, &kCFTypeArrayCallBacks);
    for (CFIndex i = 0; i < n; i++) {
        CGColorRef c = (CGColorRef)CFArrayGetValueAtIndex(colors, i);
        if (CGColorGetNumberOfComponents(c) != 2) {
            CFArrayAppendValue(all, c);
            continue;
        }
        const CGFloat *k = CGColorGetComponents(c), v[4] = {k[0], k[0], k[0], k[1]};
        CGColorRef o = CGColorCreate(space, v);
        CFArrayAppendValue(all, o);
        CGColorRelease(o);
    }
    CGGradientRef g = CGGradientCreateWithColors(space, all, at);
    CFRelease(all);
    return g;
}

INTERPOSE(made, CGGradientCreateWithColors);
