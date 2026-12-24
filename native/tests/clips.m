// Clips of simple shapes: compat/clips.m works their masks out itself; they must look as when Darling paints the same
// shape. Also how long a clip takes. Run by tests/run.py.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <time.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static double any(double a, double b) { return a + (b - a) * (random() / 2147483647.); }

// A rectangle with round corners, as WebKit makes it
static void corners(CGMutablePathRef p, CGRect r, double c, BOOL back) {
    double k = c * .447715, l = r.origin.x, t = r.origin.y, R = l + r.size.width, b = t + r.size.height;
    CGPathMoveToPoint(p, NULL, l + c, t);
    if (!back) {
        CGPathAddLineToPoint(p, NULL, R - c, t);
        CGPathAddCurveToPoint(p, NULL, R - k, t, R, t + k, R, t + c);
        CGPathAddLineToPoint(p, NULL, R, b - c);
        CGPathAddCurveToPoint(p, NULL, R, b - k, R - k, b, R - c, b);
        CGPathAddLineToPoint(p, NULL, l + c, b);
        CGPathAddCurveToPoint(p, NULL, l + k, b, l, b - k, l, b - c);
        CGPathAddLineToPoint(p, NULL, l, t + c);
        CGPathAddCurveToPoint(p, NULL, l, t + k, l + k, t, l + c, t);
    } else {
        CGPathAddCurveToPoint(p, NULL, l + k, t, l, t + k, l, t + c);
        CGPathAddLineToPoint(p, NULL, l, b - c);
        CGPathAddCurveToPoint(p, NULL, l, b - k, l + k, b, l + c, b);
        CGPathAddLineToPoint(p, NULL, R - c, b);
        CGPathAddCurveToPoint(p, NULL, R - k, b, R, b - k, R, b - c);
        CGPathAddLineToPoint(p, NULL, R, t + c);
        CGPathAddCurveToPoint(p, NULL, R, t + k, R - k, t, R - c, t);
    }
    CGPathCloseSubpath(p);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        enum { W = 300, H = 220 };

        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        int bad = 0;
        double worst = 0;
        long wrong = 0, all = 0;
        uint8_t *a = malloc(W * H * 4), *b = malloc(W * H * 4);
        srandom(7);
        CGContextRef x = CGBitmapContextCreate(a, W, H, 8, W * 4, rgb,
                                               kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little),
                     y = CGBitmapContextCreate(b, W, H, 8, W * 4, rgb,
                                               kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        for (int i = 0; i < 900; i++) {
            int kind = i % 6;
            CGMutablePathRef p = CGPathCreateMutable();
            CGRect r = CGRectMake(any(-60, 200), any(-60, 150), any(8, 330), any(8, 260)),
                   in = CGRectInset(r, r.size.width * .2, r.size.height * .2);
            double c = any(0, MIN(r.size.width, r.size.height) / 2);
            if (i % 2) {
                r = CGRectIntegral(r);
                c = floor(c);
            }
            CGAffineTransform turn = CGAffineTransformMakeRotation(any(-3, 3));
            BOOL odd = kind == 1 || kind == 4;
            if (kind < 3) corners(p, r, c, NO);
            if (kind == 1) corners(p, in, c * .5, NO);
            if (kind == 2) corners(p, in, c * .5, YES);
            if (kind == 3) CGPathAddEllipseInRect(p, i % 4 ? &turn : NULL, r);
            if (kind == 4) {
                CGPathAddRect(p, NULL, CGRectMake(-16, -16, W + 32, H + 32));
                corners(p, r, c, i % 4 == 0);
            }
            if (kind == 5) {
                CGPathMoveToPoint(p, NULL, r.origin.x, r.origin.y);
                CGPathAddLineToPoint(p, NULL, CGRectGetMaxX(r), r.origin.y + 7.3);
                CGPathAddLineToPoint(p, NULL, r.origin.x + 20.6, CGRectGetMaxY(r));
                CGPathCloseSubpath(p);
            }
            CGContextClearRect(x, CGRectMake(0, 0, W, H));
            CGContextClearRect(y, CGRectMake(0, 0, W, H));
            CGContextSaveGState(x);
            CGContextAddPath(x, p);
            if (odd)
                CGContextEOClip(x);
            else
                CGContextClip(x);
            CGContextSetRGBFillColor(x, 1, 1, 1, 1);
            CGContextFillRect(x, CGRectMake(0, 0, W, H));
            CGContextRestoreGState(x);
            CGContextSetRGBFillColor(y, 1, 1, 1, 1);
            CGContextAddPath(y, p);
            if (odd)
                CGContextEOFillPath(y);
            else
                CGContextFillPath(y);
            CGPathRelease(p);
            int most = 0;
            long sum = 0;
            for (int j = 3; j < W * H * 4; j += 4) {
                int d = abs(a[j] - b[j]);
                if (d > most) most = d;
                sum += d > 24;
            }
            all++;
            if (most > worst) worst = most;
            if (sum > 6 || most > 90) {
                wrong++;
                if (bad++ < 6) {
                    printf("differs: %d, kind %d, most %d, pixels %ld, box %.2f %.2f %.2f %.2f corner %.2f\n", i, kind,
                           most, sum, r.origin.x, r.origin.y, r.size.width, r.size.height, c);
                }
            }
        }
        printf("%ld shapes, %ld differ, at most by %.0f of 255\n", all, wrong, worst);
        CGContextRef big = CGBitmapContextCreate(NULL, 1100, 1024, 8, 0, rgb,
                                                 kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGContextSetRGBFillColor(big, .2, .4, .6, 1);
        for (int size = 0; size < 3; size++) {
            double t = now();
            for (int i = 0; i < 60; i++) {
                CGMutablePathRef p = CGPathCreateMutable();
                corners(p,
                        size == 0   ? CGRectMake(10, 10, 40, 40)
                        : size == 1 ? CGRectMake(10, 10, 256, 144)
                                    : CGRectMake(10, 10, 1000, 900),
                        8, NO);
                CGContextSaveGState(big);
                CGContextAddPath(big, p);
                CGContextClip(big);
                CGContextFillRect(big, CGRectMake(20, 20, 4, 4));
                CGContextRestoreGState(big);
                CGPathRelease(p);
            }
            printf("a clip of %s: %.3f ms\n", (const char *[]){"40x40", "256x144", "1000x900"}[size], (now() - t) / 60);
        }
        // As WebKit does for the shadow of a box in a round one: all but the box, within a round clip
        double t = now();
        for (int i = 0; i < 60; i++) {
            CGMutablePathRef p = CGPathCreateMutable(), q = CGPathCreateMutable();
            corners(p, CGRectMake(4, 4, 1010, 1000), 12, NO);
            CGPathAddRect(q, NULL, CGRectMake(0, 0, 1024, 1024));
            corners(q, CGRectMake(20, 20, 960, 950), 12, NO);
            CGContextSaveGState(big);
            CGContextAddPath(big, p);
            CGContextClip(big);
            CGContextAddPath(big, q);
            CGContextEOClip(big);
            CGContextFillRect(big, CGRectMake(20, 20, 4, 4));
            CGContextRestoreGState(big);
            CGPathRelease(p);
            CGPathRelease(q);
        }
        printf("one in another, 1000x900: %.3f ms\n", (now() - t) / 60);
        return bad != 0;
    }
}
