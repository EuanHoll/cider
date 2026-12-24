// Three faults of Darling's painting (Onyx2D, below CoreGraphics).
// Shadows: a shape is cut to the clip and to the edge of the surface before its shadow is made. WebKit draws the
// shadow of a box with nothing inside by putting the box far outside and clipping out its place, so there was none.
// Here the shape is painted where its shadow falls, and cut afterwards.
// Patterns: only the picture of a tile was used, not its size, distance or direction (background-repeat: space,
// patterns in canvas and SVG).
// Letters: only the box around the clip was kept to, so repainting two parts of a page painted the text between them
// again, bolder each time.
#include "interpose.h"
#import "sow.h"
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>

// filters.m
extern void SOWBlur(uint8_t *pixels, size_t row, int w, int h, CGFloat size);
extern BOOL SOWEmpty(const uint32_t *line, int w);

// blits.m
extern BOOL SOWFillBox(id self, int mode), SOWDrawImage(id self, id image, CGRect rect, void (^partly)(void));
// clang-format off
#define FUNCTIONS(F) \
    F(id, O2ContextCurrentGState, (id)) \
    F(void, O2ContextSaveGState, (id)) \
    F(void, O2ContextRestoreGState, (id)) \
    F(void, O2ContextClip, (id)) \
    F(void, O2ContextEOClip, (id)) \
    F(void, O2GStateResetClip, (id)) \
    F(id, O2GStateClipState, (id)) \
    F(id, O2LayerGetSurface, (id)) \
    F(uint8_t *, O2SurfaceGetPixelBytes, (id)) \
    F(size_t, O2SurfaceGetWidth, (id)) \
    F(size_t, O2SurfaceGetHeight, (id)) \
    F(size_t, O2SurfaceGetBytesPerRow, (id)) \
    F(id, O2PathCreateCopy, (id)) \
    F(void, O2PathAddPath, (id, const CGAffineTransform *, id)) \
    F(void, O2PathReset, (id)) \
    F(id, O2ColorGetPattern, (id)) \
    F(size_t, O2ColorGetNumberOfComponents, (id)) \
    F(const CGFloat *, O2ColorGetComponents, (id)) \
    F(BOOL, O2PatternIsColored, (id)) \
    F(id, O2ColorGetColorSpace, (id)) \
    F(void, O2GStateSetFillColor, (id, id)) \
    F(void, O2GStateSetStrokeColor, (id, id)) \
    F(id, O2ColorCreateWithPattern, (id, id, const CGFloat *)) \
    F(CGAffineTransform, O2ContextGetTextRenderingMatrix, (id)) \
    F(CGFloat, O2GStatePointSize, (id)) \
    F(void, O2ContextGetDefaultAdvances, (id, const void *, CGSize *, size_t)) \
    F(size_t, O2ImageGetBitsPerPixel, (id)) \
    F(size_t, O2ImageGetBitsPerComponent, (id)) \
    F(uint32_t, O2ImageGetBitmapInfo, (id)) \
    F(id, O2LayerCreateWithContext, (id, CGSize, id)) \
    F(void, O2GStateSetAlpha, (id, CGFloat)) \
    F(void, O2GStateSetBlendMode, (id, int))
// clang-format on
#define DECLARE(r, n, a) static r(*n) a;
FUNCTIONS(DECLARE)
@interface NSObject (SOWPainting)
- (void)beginTransparencyLayerWithInfo:(id)i;
- (void)endTransparencyLayer;
- (void)clipToState:(id)s;
- (void)setShadowOffset:(CGSize)o blur:(CGFloat)b color:(id)c;
@end

// The methods of Darling's O2Pattern that are used here
@interface SOWTile : NSObject
- (CGRect)bounds;
- (CGAffineTransform)matrix;
- (CGFloat)xstep;
- (CGFloat)ystep;
- (void)drawInContext:(id)c;
@end

static ptrdiff_t kernelAt, offsetAt, blurAt, colorAt, deviceAt, userAt, fillAt, strokeAt, phaseAt, alphaAt, pathAt,
    layersAt, surfaceAt, maskAt, boxAt, blendAt, lineAt, miterAt;
#define AT(type, o, where) (*(type *)((char *)(o) + (where)))

// A color, for each opacity
static void shades(const CGFloat *c, size_t n, uint32_t *shade) {
    float a = c[n - 1], r = c[0], g = n == 4 ? c[1] : r, b = n == 4 ? c[2] : r;
    for (int i = 0; i < 256; i++) {
        float s = i * a;
        shade[i] = (uint32_t)(s + .5f) << 24 | (uint32_t)(r * s + .5f) << 16 | (uint32_t)(g * s + .5f) << 8 |
                   (uint32_t)(b * s + .5f);
    }
}

static CGAffineTransform baseOf(id g) {
    return CGAffineTransformConcat(CGAffineTransformInvert(AT(CGAffineTransform, g, userAt)),
                                   AT(CGAffineTransform, g, deviceAt));
}

#define DEVIATIONS 1.88 // the blur is twice the Gaussian's deviation; three boxes of 1.88 deviations come close to one

// Shadows of what is painted at a known place, letters most of all: a page can have hundreds of words with one
// (Netflix, Steam). A temporary picture as large as a tile, new for each and laid over the page as an image, took
// most of the time of painting them. These pictures are kept, and only the part around the word is painted, laid over
// the page and wiped.
static struct {
    id layer;
    int w, h;
} spare[4];

static id borrow(id context, int w, int h) {
    @synchronized(@"SOWShadow") {
        for (int i = 0; i < 4; i++) {
            if (spare[i].layer && spare[i].w == w && spare[i].h == h) {
                id l = spare[i].layer;
                spare[i].layer = nil;
                return l;
            }
        }
    }
    return O2LayerCreateWithContext(context, CGSizeMake(w, h), nil);
}

static void giveBack(id layer, int w, int h) {
    static int next;
    if ((size_t)w * h > 1 << 20) {
        [layer release];
        return;
    }
    @synchronized(@"SOWShadow") {
        int i = 0;
        while (i < 4 && spare[i].layer)
            i++;
        if (i == 4) {
            i = next++ % 4;
            [spare[i].layer release];
        }
        spare[i].layer = layer;
        spare[i].w = w;
        spare[i].h = h;
    }
}

static BOOL plain(id s) {
    uint32_t i = s ? O2ImageGetBitmapInfo(s) : 0, a = i & kCGBitmapAlphaInfoMask;
    return s && O2ImageGetBitsPerPixel(s) == 32 && O2ImageGetBitsPerComponent(s) == 8 &&
           !(i & kCGBitmapFloatComponents) && (i & kCGBitmapByteOrderMask) == kCGBitmapByteOrder32Little &&
           (a == kCGImageAlphaPremultipliedFirst || a == kCGImageAlphaNoneSkipFirst);
}

// Clips which are not rectangles leave only a part to paint: the shadow of a box is all but its edge cut away, in
// most tiles of a large one (a page's pop-up) nothing is left.
static CGRect remains(id mask, CGRect r) {
    if (!mask || CGRectIsNull(r) || CGRectIsEmpty(r)) return r;
    int x0 = r.origin.x, y0 = r.origin.y, x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r), a = x1, b = x0, top = y1,
        bottom = y0;
    size_t row = O2SurfaceGetBytesPerRow(mask);
    const uint8_t *m = O2SurfaceGetPixelBytes(mask);
    for (int y = y0; y < y1; y++) {
        const uint8_t *l = m + y * row;
        int from = x0, to = x1;
        uint64_t v;
        while (from + 8 <= to && (memcpy(&v, l + from, 8), !v))
            from += 8;
        while (from < to && !l[from])
            from++;
        if (from == to) continue;
        while (to - 8 >= from && (memcpy(&v, l + to - 8, 8), !v))
            to -= 8;
        while (!l[to - 1])
            to--;
        a = MIN(a, from);
        b = MAX(b, to);
        top = MIN(top, y);
        bottom = y + 1;
    }
    return b > a ? CGRectMake(a, top, b - a, bottom - top) : CGRectNull;
}

// The shadow of a large box is seen only as a ring around it, the box itself is cut out: the four sides of the ring,
// or r as it is
static int sides(id mask, CGRect r, CGRect *out) {
    out[0] = r;
    if (!mask || CGRectIsNull(r) || r.size.width < 200 || r.size.height < 200) return 1;
    int x0 = r.origin.x, y0 = r.origin.y, x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r), cy = (y0 + y1) / 2,
        a = (x0 + x1) / 2, b = a, top = cy, bottom = cy;
    size_t row = O2SurfaceGetBytesPerRow(mask);
    const uint8_t *m = O2SurfaceGetPixelBytes(mask);
    while (a > x0 && !m[cy * row + a - 1])
        a--;
    while (b < x1 && !m[cy * row + b])
        b++;
    if (b - a < 100) return 1;
#define EMPTY(y)                                         \
    ({                                                   \
        const uint8_t *l = m + (y) * row;                \
        int x = a;                                       \
        uint64_t v = 0;                                  \
        while (x + 8 <= b && (memcpy(&v, l + x, 8), !v)) \
            x += 8;                                      \
        if (x + 8 <= b)                                  \
            x = -1;                                      \
        else                                             \
            while (x < b && !l[x])                       \
                x++;                                     \
        x == b;                                          \
    })
    while (top > y0 && EMPTY(top - 1))
        top--;
    while (bottom < y1 && EMPTY(bottom))
        bottom++;
    if (bottom - top < 100) return 1;
    out[0] = CGRectMake(x0, y0, x1 - x0, top - y0);
    out[1] = CGRectMake(x0, bottom, x1 - x0, y1 - bottom);
    out[2] = CGRectMake(x0, top, a - x0, bottom - top);
    out[3] = CGRectMake(b, top, x1 - b, bottom - top);
    return 4;
}

// NO: not this simple, nothing was painted
static BOOL shadowedPart(id self, CGRect where, void (^paint)(void)) {
    id g = O2ContextCurrentGState(self), under = [AT(NSArray *, self, layersAt) lastObject],
       onto = under ? O2LayerGetSurface(under) : AT(id, self, surfaceAt), mask = AT(id, self, maskAt),
       color = AT(id, g, colorAt);
    size_t n = O2ColorGetNumberOfComponents(color);
    if (AT(int, g, blendAt) || !plain(onto) || (n != 2 && n != 4)) return NO;
    int w = (int)O2SurfaceGetWidth(onto), h = (int)O2SurfaceGetHeight(onto), *box = &AT(int, self, boxAt), bx = box[0],
        by = box[1], bw = box[2], bh = box[3];
    if (mask && ((int)O2SurfaceGetWidth(mask) < w || (int)O2SurfaceGetHeight(mask) < h)) return NO;
    CGSize offset = AT(CGSize, g, offsetAt);
    CGFloat size = AT(CGFloat, g, blurAt), alpha = AT(CGFloat, g, alphaAt);
    CGAffineTransform base = baseOf(g);
    int reach = (int)(size / 2 * DEVIATIONS * 1.5) + 4;
    double dx = offset.width * base.a + offset.height * base.c, dy = offset.width * base.b + offset.height * base.d;
    CGContextRef k = (CGContextRef)self;
    CGAffineTransform text = CGContextGetTextMatrix(k);
    CGPoint pen = CGContextGetTextPosition(k);
    id path = O2PathCreateCopy(AT(id, self, pathAt)), layer = nil, surface = nil;
    uint8_t *pixels = NULL;
    CGRect ring[4];
    int count =
        sides(mask, remains(mask, CGRectIntersection(CGRectMake(0, 0, w, h), CGRectMake(bx, by, bw, bh))), ring);
    for (int side = 0; side < count && alpha > 0; side++) {
        // What is just outside the clip has its shadow in it
        CGRect seen = ring[side],
               r = CGRectIntersection(CGRectIntegral(CGRectInset(CGRectOffset(where, dx, dy), -reach, -reach)),
                                      CGRectInset(seen, -reach, -reach));
        r = CGRectIntersection(r, CGRectMake(0, 0, w, h));
        CGRect to = CGRectIntersection(r, seen);
        if (CGRectIsNull(to) || CGRectIsEmpty(to)) continue;
        if (!layer) {
            layer = borrow(self, w, h);
            surface = layer ? O2LayerGetSurface(layer) : nil;
            pixels = surface ? O2SurfaceGetPixelBytes(surface) : NULL;
            if (!pixels || !plain(surface)) {
                [layer release];
                [path release];
                return NO;
            }
        }
        uint8_t *p = pixels;
        size_t row = O2SurfaceGetBytesPerRow(surface);
        uint32_t shade[256];
        shades(O2ColorGetComponents(color), n, shade);
        [AT(NSMutableArray *, self, layersAt) addObject:layer];
        O2ContextSaveGState(self);
        g = O2ContextCurrentGState(self);
        [g setShadowOffset:CGSizeZero blur:0 color:nil];
        O2GStateSetAlpha(g, 1);
        O2GStateSetBlendMode(g, 0);
        O2GStateResetClip(g);
        [self clipToState:O2GStateClipState(g)];
        CGAffineTransform user = AT(CGAffineTransform, g, userAt), device = AT(CGAffineTransform, g, deviceAt);
        CGContextConcatCTM(k, CGAffineTransformInvert(CGContextGetCTM(k)));
        CGContextClipToRect(k, CGRectApplyAffineTransform(r, CGAffineTransformInvert(base)));
        g = O2ContextCurrentGState(self);
        device.tx += dx;
        device.ty += dy;
        AT(CGAffineTransform, g, userAt) = user;
        AT(CGAffineTransform, g, deviceAt) = device;
        CGContextSetTextMatrix(k, text);
        CGContextSetTextPosition(k, pen.x, pen.y);
        // Clipping used up the path
        O2PathReset(AT(id, self, pathAt));
        if (path) O2PathAddPath(AT(id, self, pathAt), NULL, path);
        // Made again by the clip's return, not always in the same place (clips.m)
        paint();
        O2ContextRestoreGState(self);
        [AT(NSMutableArray *, self, layersAt) removeLastObject];
        mask = AT(id, self, maskAt);
        int left = r.origin.x, top = r.origin.y, rw = r.size.width, rh = r.size.height;
        p += top * row + left * 4;
        BOOL any = NO;
        for (int y = 0; y < rh; y++) {
            uint32_t *l = (uint32_t *)(p + y * row);
            if (SOWEmpty(l, rw)) continue;
            any = YES;
            for (int x = 0; x < rw; x++)
                if (l[x]) l[x] = shade[l[x] >> 24];
        }
        if (any) {
            SOWBlur(p, row, rw, rh, size / 2 * DEVIATIONS);
            uint8_t *o = O2SurfaceGetPixelBytes(onto), *m = mask ? O2SurfaceGetPixelBytes(mask) : NULL;
            size_t orow = O2SurfaceGetBytesPerRow(onto), mrow = m ? O2SurfaceGetBytesPerRow(mask) : 0;
            uint32_t all = lround(MIN(alpha, 1) * 255);
            int x0 = to.origin.x, x1 = CGRectGetMaxX(to), y1 = CGRectGetMaxY(to);
#define TIMES(v, k)                                                                                   \
    ({                                                                                                \
        uint32_t a_ = ((v) & 0xff00ff) * (k) + 0x800080, b_ = ((v) >> 8 & 0xff00ff) * (k) + 0x800080; \
        ((a_ + (a_ >> 8 & 0xff00ff)) >> 8 & 0xff00ff) | ((b_ + (b_ >> 8 & 0xff00ff)) & 0xff00ff00);   \
    })
            for (int y = to.origin.y; y < y1; y++) {
                const uint32_t *l = (uint32_t *)(p + (y - top) * row) - left;
                uint32_t *d = (uint32_t *)(o + y * orow);
                const uint8_t *c = m ? m + y * mrow : NULL;
                if (SOWEmpty(l + x0, x1 - x0)) continue;
                for (int x = x0; x < x1; x++) {
                    uint32_t v = l[x], much = c ? (all * c[x] + 127) / 255 : all;
                    if (!v || !much) continue;
                    if (much < 255) v = TIMES(v, much);
                    d[x] = v + TIMES(d[x], 255 - (v >> 24));
                }
            }
            for (int y = 0; y < rh; y++)
                memset(p + y * row, 0, (size_t)rw * 4);
        }
    }
    if (layer) giveBack(layer, w, h);
    id now = AT(id, self, pathAt);
    O2PathReset(now);
    if (path) O2PathAddPath(now, NULL, path);
    [path release];
    O2ContextSaveGState(self);
    [O2ContextCurrentGState(self) setShadowOffset:CGSizeZero blur:0 color:nil];
    CGContextSetTextMatrix(k, text);
    CGContextSetTextPosition(k, pen.x, pen.y);
    paint();
    O2ContextRestoreGState(self);
    return YES;
}

// where: what is painted lies in it, in pixels;    // NO: there is no shadow, nothing was painted
static BOOL shadowed(id self, CGRect where, void (^paint)(void)) {
    id g = O2ContextCurrentGState(self);
    if (!AT(void *, g, kernelAt)) return NO;
    if (!CGRectIsInfinite(where) && shadowedPart(self, where, paint)) return YES;
    CGSize offset = AT(CGSize, g, offsetAt);
    CGFloat size = AT(CGFloat, g, blurAt);
    id color = [[AT(id, g, colorAt) retain] autorelease], path = O2PathCreateCopy(AT(id, self, pathAt));
    CGAffineTransform text = CGContextGetTextMatrix((CGContextRef)self);
    CGPoint pen = CGContextGetTextPosition((CGContextRef)self);
    O2ContextSaveGState(self);
    [O2ContextCurrentGState(self) setShadowOffset:CGSizeZero blur:0 color:nil];
    [self beginTransparencyLayerWithInfo:nil];
    id surface = O2LayerGetSurface([AT(NSArray *, self, layersAt) lastObject]);
    uint8_t *p = surface ? O2SurfaceGetPixelBytes(surface) : NULL;
    BOOL narrow = NO;
    int w = p ? (int)O2SurfaceGetWidth(surface) : 0, h = p ? (int)O2SurfaceGetHeight(surface) : 0;
    size_t row = p ? O2SurfaceGetBytesPerRow(surface) : 0, n = O2ColorGetNumberOfComponents(color);
    const CGFloat *c = O2ColorGetComponents(color);
    if (p && row >= (size_t)w * 4 && (n == 2 || n == 4)) {
        g = O2ContextCurrentGState(self);
        O2GStateResetClip(g);
        [self clipToState:O2GStateClipState(g)];
        CGAffineTransform *device = &AT(CGAffineTransform, g, deviceAt), base = baseOf(g);
        device->tx += offset.width * base.a + offset.height * base.c;
        device->ty += offset.width * base.b + offset.height * base.d;
        paint();
        uint32_t shade[256];
        shades(c, n, shade);
        int x0 = w, x1 = -1, y0 = h, y1 = -1, reach = (int)(size / 2 * DEVIATIONS * 1.5) + 4;
        where = CGRectIsInfinite(where)
                    ? CGRectMake(0, 0, w, h)
                    : CGRectIntersection(
                          CGRectIntegral(CGRectInset(CGRectOffset(where, offset.width * base.a + offset.height * base.c,
                                                                  offset.width * base.b + offset.height * base.d),
                                                     -reach, -reach)),
                          CGRectMake(0, 0, w, h));
        // Only looking at the whole would cost more than the rest: new memory
        if (CGRectIsNull(where)) where = CGRectZero;
        int left = where.origin.x, top = where.origin.y;
        p += top * row + left * 4;
        w = where.size.width;
        h = where.size.height;
        for (int y = 0; y < h; y++) {
            uint32_t *l = (uint32_t *)(p + y * row);
            if (SOWEmpty(l, w)) continue;
            int from = x1;
            for (int x = 0; x < w; x++) {
                if (l[x]) {
                    l[x] = shade[l[x] >> 24];
                    x0 = MIN(x0, x);
                    x1 = MAX(x1, x);
                    from = -2;
                }
            }
            if (from == -2) {
                y0 = MIN(y0, y);
                y1 = y;
            }
        }
        SOWBlur(p, row, w, h, size / 2 * DEVIATIONS);
        // Only that part is laid over the page. It would take most of the time otherwise: a page has hundreds of
        // words with a shadow (Steam), a layer is as large as a tile.
        CGContextRef k = (CGContextRef)self;
        O2ContextRestoreGState(self);
        O2ContextSaveGState(self);
        CGContextConcatCTM(k, CGAffineTransformInvert(CGContextGetCTM(k)));
        CGContextClipToRect(
            k, x1 < 0 ? CGRectZero
                      : CGRectApplyAffineTransform(CGRectMake(left + x0 - reach, top + y0 - reach,
                                                              x1 - x0 + 1 + 2 * reach, y1 - y0 + 1 + 2 * reach),
                                                   CGAffineTransformInvert(base)));
        O2ContextSaveGState(self);
        narrow = YES;
    }
    [self endTransparencyLayer];
    if (narrow) O2ContextRestoreGState(self);
    id now = AT(id, self, pathAt);
    O2PathReset(now);
    if (path) O2PathAddPath(now, NULL, path);
    [path release];
    // letters move it on
    CGContextSetTextMatrix((CGContextRef)self, text);
    CGContextSetTextPosition((CGContextRef)self, pen.x, pen.y);
    // The shape itself, without a shadow
    paint();
    O2ContextRestoreGState(self);
    return YES;
}

// A group with a shadow (filter: drop-shadow). Darling's own blur computes with fractions for the whole surface, a
// quarter of a second for a large one. Called before the group is laid over what is below: its shadow is put under it
// in the group's own surface.
void SOWEndGroup(id self, id surface, void (^end)(void)) {
    if (!colorAt) return end();
    O2ContextRestoreGState(self);
    id g = O2ContextCurrentGState(self);
    void *kernel = AT(void *, g, kernelAt);
    id color = AT(id, g, colorAt);
    uint8_t *p = surface && kernel && color ? O2SurfaceGetPixelBytes(surface) : NULL;
    size_t n = p ? O2ColorGetNumberOfComponents(color) : 0;
    int w = p ? (int)O2SurfaceGetWidth(surface) : 0, h = p ? (int)O2SurfaceGetHeight(surface) : 0;
    size_t row = p ? O2SurfaceGetBytesPerRow(surface) : 0;
    uint32_t *t = p && row >= (size_t)w * 4 && (n == 2 || n == 4) ? calloc(h, (size_t)w * 4) : NULL;
    if (!t) {
        O2ContextSaveGState(self);
        return end();
    }
    CGSize offset = AT(CGSize, g, offsetAt);
    CGFloat size = AT(CGFloat, g, blurAt);
    CGAffineTransform base = baseOf(g);
    int dx = lround(offset.width * base.a + offset.height * base.c),
        dy = lround(offset.width * base.b + offset.height * base.d);
    uint32_t shade[256];
    shades(O2ColorGetComponents(color), n, shade);
    for (int y = MAX(0, -dy); y < MIN(h, h - dy); y++) {
        const uint32_t *l = (uint32_t *)(p + y * row);
        uint32_t *o = t + (size_t)(y + dy) * w + dx;
        for (int x = MAX(0, -dx); x < MIN(w, w - dx); x++)
            if (l[x]) o[x] = shade[l[x] >> 24];
    }
    SOWBlur((uint8_t *)t, (size_t)w * 4, w, h, size / 2 * DEVIATIONS);
    for (int y = 0; y < h; y++) {
        uint32_t *l = (uint32_t *)(p + y * row), *o = t + (size_t)y * w;
        for (int x = 0; x < w; x++) {
            if (o[x]) {
                uint32_t k = 255 - (l[x] >> 24);
                if (!k) continue;
                if (k == 255 && !l[x]) {
                    l[x] = o[x];
                    continue;
                }
                uint32_t a = (o[x] & 0xff00ff) * k + 0x800080, b = (o[x] >> 8 & 0xff00ff) * k + 0x800080;
                l[x] += ((a + (a >> 8 & 0xff00ff)) >> 8 & 0xff00ff) + ((b + (b >> 8 & 0xff00ff)) & 0xff00ff00);
            }
        }
    }
    free(t);
    [color retain];
    [g setShadowOffset:CGSizeZero blur:0 color:nil];
    O2ContextSaveGState(self);
    end();
    [O2ContextCurrentGState(self) setShadowOffset:offset blur:size color:color];
    [color release];
}

// 0: fill, 1: with the even-odd rule
static BOOL patterned(id self, int mode) {
    if (mode != 0 && mode != 1) return NO;
    id g = O2ContextCurrentGState(self), color = AT(id, g, fillAt);
    SOWTile *pattern = color ? O2ColorGetPattern(color) : nil;
    if (!pattern) return NO;
    CGRect box = [pattern bounds];
    CGFloat dx = fabs([pattern xstep]), dy = fabs([pattern ystep]);
    if (CGRectIsEmpty(box) || !(dx > 0) || !(dy > 0) || !isfinite(dx + dy)) return NO;
    CGContextRef c = (CGContextRef)self;
    CGSize phase = AT(CGSize, g, phaseAt);
    CGAffineTransform m =
        CGAffineTransformConcat([pattern matrix], CGAffineTransformMakeTranslation(phase.width, phase.height));
    if (fabs(m.a * m.d - m.b * m.c) < 1e-9) return NO;
    size_t n = O2ColorGetNumberOfComponents(color);
    const CGFloat *v = O2ColorGetComponents(color);
    CGFloat alpha = n && v ? v[n - 1] : 1, first = n > 1 ? v[0] : 0, second = n > 3 ? v[1] : first,
            third = n > 3 ? v[2] : first;
    BOOL own = O2PatternIsColored(pattern);
    [[pattern retain] autorelease];
    O2ContextSaveGState(self);
    if (mode)
        O2ContextEOClip(self);
    else
        O2ContextClip(self);
    CGContextConcatCTM(c, CGAffineTransformInvert(CGContextGetCTM(c)));
    CGContextConcatCTM(c, m);
    CGRect clip = CGContextGetClipBoundingBox(c);
    if (alpha < 1) {
        CGContextSetAlpha(c, alpha * AT(CGFloat, O2ContextCurrentGState(self), alphaAt));
    }
    if (!own) CGContextSetRGBFillColor(c, first, second, third, 1);
    double x0 = ceil((CGRectGetMinX(clip) - CGRectGetMaxX(box)) / dx),
           x1 = floor((CGRectGetMaxX(clip) - CGRectGetMinX(box)) / dx),
           y0 = ceil((CGRectGetMinY(clip) - CGRectGetMaxY(box)) / dy),
           y1 = floor((CGRectGetMaxY(clip) - CGRectGetMinY(box)) / dy), many = (x1 - x0 + 1) * (y1 - y0 + 1);
    if (!CGRectIsEmpty(clip) && !CGRectIsInfinite(clip) && many > 0 && many < 1e6) {
        CGImageRef cell = NULL;
        CGAffineTransform t = CGContextGetUserSpaceToDeviceSpaceTransform(c);
        double sx = MAX(1, ceil(box.size.width * hypot(t.a, t.b))),
               sy = MAX(1, ceil(box.size.height * hypot(t.c, t.d)));
        if (many > 64 && sx < 2048 && sy < 2048) { // small ones: painted once
            CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef one = CGBitmapContextCreate(NULL, sx, sy, 8, 0, rgb,
                                                     kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            CGColorSpaceRelease(rgb);
            if (one) {
                CGContextScaleCTM(one, sx / box.size.width, sy / box.size.height);
                CGContextTranslateCTM(one, -box.origin.x, -box.origin.y);
                if (!own) CGContextSetRGBFillColor(one, first, second, third, 1);
                [pattern drawInContext:(id)one];
                cell = CGBitmapContextCreateImage(one);
                CGContextRelease(one);
            }
        }
        CGContextSetShouldAntialias(c, false); // or thin lines show where two tiles meet
        for (double y = y0; y <= y1; y++) {
            for (double x = x0; x <= x1; x++) {
                if (cell) {
                    CGContextDrawImage(c, CGRectOffset(box, x * dx, y * dy), cell);
                    continue;
                }
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, x * dx, y * dy);
                CGContextClipToRect(c, box);
                [pattern drawInContext:self];
                CGContextRestoreGState(c);
            }
        }
        CGImageRelease(cell);
    }
    O2ContextRestoreGState(self);
    O2PathReset(AT(id, self, pathAt));
    return YES;
}

// Darling asks the preferences for every run of letters how bold they are to be; that was a tenth of the time of
// painting
static CFPropertyListRef preference(CFStringRef key, CFStringRef app, CFStringRef user, CFStringRef host) {
    static CFPropertyListRef known;
    static double asked;
    if (!key || app != kCFPreferencesAnyApplication || user != kCFPreferencesCurrentUser ||
        !CFEqual(key, CFSTR("AppleFontSmoothing")))
        return CFPreferencesCopyValue(key, app, user, host);
    static CFStringRef where;
    @synchronized(@"SOWBold") {
        double now = CFAbsoluteTimeGetCurrent();
        if (!asked || host != where || now - asked > 2 || now < asked) {
            if (known) CFRelease(known);
            known = CFPreferencesCopyValue(key, app, user, host);
            asked = now;
            where = host;
        }
        return known ? CFRetain(known) : NULL;
    }
}

INTERPOSE(preference, CFPreferencesCopyValue);

// CGContextSetFillPattern and its brother for lines did nothing: patterns in canvas and SVG were black.
static id colored(id space, id pattern, const CGFloat *c) {
    return space && pattern ? [O2ColorCreateWithPattern(space, pattern, c) autorelease] : nil;
}

static void setFill(id g, SEL s, id pattern, const CGFloat *c) {
    id color = colored(O2ColorGetColorSpace(AT(id, g, fillAt)), pattern, c);
    if (color) O2GStateSetFillColor(g, color);
}

static void setStroke(id g, SEL s, id pattern, const CGFloat *c) {
    id color = colored(O2ColorGetColorSpace(AT(id, g, strokeAt)), pattern, c);
    if (color) O2GStateSetStrokeColor(g, color);
}

// WebKit cuts a box out of the clip by adding an endless rectangle and the box; the endless one is more than Darling
// can compute with.
static void addRect(CGContextRef c, CGRect r) {
    if (c && CGRectIsInfinite(r)) r = CGRectInset(CGContextGetClipBoundingBox(c), -16, -16);
    CGContextAddRect(c, r);
}

static void addRects(CGContextRef c, const CGRect *r, size_t n) {
    for (size_t i = 0; r && i < n; i++)
        addRect(c, r[i]);
}

INTERPOSE(addRects, CGContextAddRects);
INTERPOSE(addRect, CGContextAddRect);

// CGContextReplacePathWithStrokedPath: the outline of the lines that would be drawn. WebKit measures with it how
// large SVG lines are.
static void strokedPath(id self, SEL s) {
    id g = O2ContextCurrentGState(self);
    CGPathRef line = CGContextCopyPath((CGContextRef)self);
    if (!line || !g) return;
#define PART(type, name) *(type *)((char *)g + ivar_getOffset(class_getInstanceVariable(object_getClass(g), name)))
    CGPathRef around = CGPathCreateCopyByStrokingPath(line, NULL, PART(CGFloat, "_lineWidth"), PART(int, "_lineCap"),
                                                      PART(int, "_lineJoin"), PART(CGFloat, "_miterLimit"));
    CGContextBeginPath((CGContextRef)self);
    if (around) {
        CGContextAddPath((CGContextRef)self, around);
        CGPathRelease(around);
    }
    CGPathRelease(line);
}

static void (*old_path)(id, SEL, int), (*old_shading)(id, SEL, id), (*old_image)(id, SEL, id, CGRect),
    (*old_glyphs)(id, SEL, const void *, const CGSize *, NSUInteger),
    (*old_letters)(id, SEL, const void *, const CGSize *, NSUInteger);

// Where it lies, in pixels
static CGRect ofPath(id self, int mode) {
    id g = O2ContextCurrentGState(self);
    CGRect r = CGRectApplyAffineTransform(CGContextGetPathBoundingBox((CGContextRef)self), baseOf(g));
    if (mode < 2) return CGRectInset(r, -1, -1);
    CGAffineTransform m = AT(CGAffineTransform, g, deviceAt);
    CGFloat reach =
        AT(CGFloat, g, lineAt) * MAX(2, AT(CGFloat, g, miterAt)) * MAX(hypot(m.a, m.b), hypot(m.c, m.d)) + 1;
    return CGRectInset(r, -reach, -reach);
}

static CGRect ofImage(id self, CGRect r) {
    return CGRectInset(CGRectApplyAffineTransform(r, AT(CGAffineTransform, O2ContextCurrentGState(self), deviceAt)), -1,
                       -1);
}

#define SHADE(self) AT(void *, O2ContextCurrentGState(self), kernelAt)

static void path(id self, SEL s, int mode) {
    if (!(SHADE(self) && shadowed(self, ofPath(self, mode), ^{ path(self, s, mode); })) && !patterned(self, mode) &&
        !SOWFillBox(self, mode))
        old_path(self, s, mode);
}

static void shading(id self, SEL s, id x) {
    if (!shadowed(self, CGRectInfinite, ^{ old_shading(self, s, x); })) old_shading(self, s, x);
}

static void picture(id self, SEL s, id i, CGRect r) {
    if (!SOWDrawImage(self, i, r, ^{ old_image(self, s, i, r); })) old_image(self, s, i, r);
}

static void image(id self, SEL s, id i, CGRect r) {
    if (!SHADE(self) || !shadowed(self, ofImage(self, r), ^{ picture(self, s, i, r); })) picture(self, s, i, r);
}

// Where a run of letters lies, in pixels
static CGRect around(id self, const void *g, const CGSize *a, NSUInteger n) {
    CGAffineTransform m = O2ContextGetTextRenderingMatrix(self);
    CGFloat x0 = m.tx, y0 = m.ty, x1 = x0, y1 = y0, x = x0, y = y0;
    CGSize some[64], *own = a ? NULL : n > 64 ? malloc(n * sizeof *own) : some;
    const CGSize *steps = a ?: own;
    if (own) O2ContextGetDefaultAdvances(self, g, own, n);
    for (NSUInteger i = 0; i < n; i++) {
        CGSize d = CGSizeApplyAffineTransform(steps[i], m);
        x += d.width;
        y += d.height;
        x0 = MIN(x0, x);
        x1 = MAX(x1, x);
        y0 = MIN(y0, y);
        y1 = MAX(y1, y);
    }
    if (own && own != some) free(own);
    // Far enough for any letter
    CGFloat reach =
        2 * fabs(O2GStatePointSize(O2ContextCurrentGState(self))) * MAX(hypot(m.a, m.b), hypot(m.c, m.d)) + 2;
    return CGRectMake(x0 - reach, y0 - reach, x1 - x0 + 2 * reach, y1 - y0 + 2 * reach);
}

static void glyphs(id self, SEL s, const void *g, const CGSize *a, NSUInteger n) {
    if (!n || !g || !SHADE(self) || !shadowed(self, around(self, g, a, n), ^{ old_glyphs(self, s, g, a, n); }))
        old_glyphs(self, s, g, a, n);
}

// letters and a clip that is not a rectangle
static void cut(id self, SEL s, const void *g, const CGSize *a, NSUInteger n) {
    id mask = AT(id, self, maskAt), surface = [AT(NSArray *, self, layersAt) lastObject];
    surface = surface ? O2LayerGetSurface(surface) : AT(id, self, surfaceAt);
    if (!mask || !surface || !g || !n || O2ImageGetBitsPerComponent(surface) != 8) {
        old_letters(self, s, g, a, n);
        return;
    }
    int *box = &AT(int, self, boxAt), was = box[2];
    CGRect r = around(self, g, a, n);
    CGFloat x0 = MAX(box[0], floor(r.origin.x)), y0 = MAX(box[1], floor(r.origin.y)),
            x1 = MIN(box[0] + box[2], ceil(CGRectGetMaxX(r))), y1 = MIN(box[1] + box[3], ceil(CGRectGetMaxY(r)));
    if (!(x1 > x0 && y1 > y0)) {
        old_letters(self, s, g, a, n);
        return;
    }
    size_t w = x1 - x0, h = y1 - y0, step = O2SurfaceGetBytesPerRow(mask), row = O2SurfaceGetBytesPerRow(surface),
           size = O2ImageGetBitsPerPixel(surface) / 8;
    uint8_t all = 255, any = 0;
    const uint8_t *k = O2SurfaceGetPixelBytes(mask) + (size_t)y0 * step + (size_t)x0;
    uint8_t *p = O2SurfaceGetPixelBytes(surface) + (size_t)y0 * row + (size_t)x0 * size, *before;
    for (size_t j = 0; j < h; j++) {
        const uint8_t *l = k + j * step;
        size_t i = 0;
        uint64_t v, a = ~0ull, o = 0;
        for (; i + 8 <= w; i += 8) {
            memcpy(&v, l + i, 8);
            a &= v;
            o |= v;
        }
        for (; i < w; i++) {
            all &= l[i];
            any |= l[i];
        }
        if (~a) all = 0;
        if (o) any = 1;
    }
    if (all == 255) {
        old_letters(self, s, g, a, n);
        return;
    }
    // Nothing to draw, but the pen still moves
    if (!any) {
        box[2] = 0;
        old_letters(self, s, g, a, n);
        box[2] = was;
        return;
    }
    if (!(before = malloc(w * h * size))) return;
    for (size_t j = 0; j < h; j++)
        memcpy(before + j * w * size, p + j * row, w * size);
    old_letters(self, s, g, a, n);
    for (size_t j = 0; j < h; j++) {
        for (size_t i = 0; i < w; i++) {
            uint64_t v;
            if (i + 8 <= w && (memcpy(&v, k + j * step + i, 8), !~v)) {
                i += 7;
                continue;
            }
            unsigned c = k[j * step + i];
            if (c == 255) continue;
            uint8_t *to = p + j * row + i * size, *from = before + (j * w + i) * size;
            if (!c) {
                memcpy(to, from, size);
            } else {
                for (size_t b = 0; b < size; b++)
                    to[b] = (to[b] * c + from[b] * (255 - c) + 127) / 255;
            }
        }
    }
    free(before);
}

// Of the class that draws with FreeType
static void letters(id self, SEL s, const void *g, const CGSize *a, NSUInteger n) {
    if (!n || !g || !SHADE(self) || !shadowed(self, around(self, g, a, n), ^{ cut(self, s, g, a, n); }))
        cut(self, s, g, a, n);
}

// A run of letters: Darling shows them one by one, each would have a layer of its own. where: as above
BOOL SOWShadowed(CGContextRef c, CGRect where, void (^paint)(void)) {
    static Class k;
    if (!k) k = objc_getClass("O2Context_builtin");
    return colorAt && [(id)c isKindOfClass:k] && shadowed((id)c, where, paint);
}

__attribute__((constructor)) static void start(void) {
#define LOOK(r, n, a)                                                                       \
    if (!(*(void **)&n = dlsym(RTLD_DEFAULT, #n))) {                                        \
        fprintf(stderr, "[compat] shadows and patterns as they were: %s is missing\n", #n); \
        return;                                                                             \
    }
    FUNCTIONS(LOOK) Class c = objc_getClass("O2Context_builtin"), t = objc_getClass("O2GState");

    struct {
        Class c;
        const char *name;
        ptrdiff_t *at;
    } parts[] = {{t, "_shadowKernel", &kernelAt},
                 {t, "_shadowOffset", &offsetAt},
                 {t, "_shadowBlur", &blurAt},
                 {t, "_shadowColor", &colorAt},
                 {t, "_deviceSpaceTransform", &deviceAt},
                 {t, "_userSpaceTransform", &userAt},
                 {t, "_fillColor", &fillAt},
                 {t, "_strokeColor", &strokeAt},
                 {t, "_patternPhase", &phaseAt},
                 {t, "_alpha", &alphaAt},
                 {c, "_path", &pathAt},
                 {c, "_layerStack", &layersAt},
                 {c, "_surface", &surfaceAt},
                 {c, "_clipMask", &maskAt},
                 {c, "_vpx", &boxAt},
                 {t, "_blendMode", &blendAt},
                 {t, "_lineWidth", &lineAt},
                 {t, "_miterLimit", &miterAt}};

    for (int i = 0; i < 18; i++) {
        Ivar v = class_getInstanceVariable(parts[i].c, parts[i].name);
        if (!v) return;
        *parts[i].at = ivar_getOffset(v);
    }

    struct {
        const char *name;
        IMP f;
        void *old;
    } all[] = {{"drawPath:", (IMP)path, &old_path},
               {"drawShading:", (IMP)shading, &old_shading},
               {"drawImage:inRect:", (IMP)image, &old_image},
               {"showGlyphs:advances:count:", (IMP)glyphs, &old_glyphs}};

    class_replaceMethod(objc_getClass("O2Context"), sel_getUid("replacePathWithStrokedPath"), (IMP)strokedPath, "v@:");
    for (int i = 0; i < 4; i++) {
        Method m = class_getInstanceMethod(c, sel_getUid(all[i].name));
        if (m) {
            *(IMP *)all[i].old = method_getImplementation(m);
            class_replaceMethod(c, sel_getUid(all[i].name), all[i].f, method_getTypeEncoding(m));
        }
    }
    Class f = objc_getClass("O2Context_builtin_FT");
    Method m = f ? class_getInstanceMethod(f, sel_getUid(all[3].name)) : NULL;
    if (m && method_getImplementation(m) != (IMP)glyphs)
        old_letters = (void *)method_setImplementation(m, (IMP)letters);
    class_replaceMethod(t, @selector(setFillPattern:components:), (IMP)setFill, "v@:@^d");
    class_replaceMethod(t, @selector(setStrokePattern:components:), (IMP)setStroke, "v@:@^d");
}
