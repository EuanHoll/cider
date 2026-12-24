// Pictures and groups laid onto the page, four pixels at a time.
//
// Darling (Onyx2D, below CoreGraphics) asks for every pixel of a scaled picture four times, through a function for
// each, and computes with fractions for each colour as soon as a group is laid over the page as a mask. For a page of
// films that was a quarter of the painting. Here the usual case is computed as Darling does it, with the same steps
// and rounding, but in whole rows: a picture with 8 bits for each colour that stands upright, whatever its scale,
// with a clip, an opacity and the ways to blend that only need alpha. Pixels that a picture covers in part (its edges
// between two pixels) are still left to Darling, by narrowing the clip to them.
#import "sow.h"
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <emmintrin.h>

// clang-format off
#define FUNCTIONS(F) \
    F(id, O2ContextCurrentGState, (id)) \
    F(id, O2LayerGetSurface, (id)) \
    F(uint8_t *, O2SurfaceGetPixelBytes, (id)) \
    F(size_t, O2ImageGetWidth, (id)) \
    F(size_t, O2ImageGetHeight, (id)) \
    F(size_t, O2ImageGetBytesPerRow, (id)) \
    F(size_t, O2ImageGetBitsPerPixel, (id)) \
    F(size_t, O2ImageGetBitsPerComponent, (id)) \
    F(uint32_t, O2ImageGetBitmapInfo, (id)) \
    F(id, O2ImageGetMask, (id)) \
    F(BOOL, O2ImageIsMask, (id)) \
    F(const CGFloat *, O2ImageGetDecode, (id)) \
    F(id, O2ImageGetColorSpace, (id)) \
    F(CFStringRef, O2ColorSpaceGetName, (id)) \
    F(int, O2ColorSpaceGetModel, (id)) \
    F(id, O2ColorGetPattern, (id)) \
    F(id, O2ColorGetColorSpace, (id)) \
    F(size_t, O2ColorGetNumberOfComponents, (id)) \
    F(const CGFloat *, O2ColorGetComponents, (id)) \
    F(NSUInteger, O2PathGetRectangles, (id, CGRect *, NSUInteger, BOOL *)) \
    F(void, O2PathReset, (id))
// clang-format on
#define DECLARE(r, n, a) static r(*n) a;
FUNCTIONS(DECLARE)

@interface NSObject (SOWBlits)
- (const void *)directBytes;
- (NSData *)directData;
@end
static ptrdiff_t deviceAt, userAt, fillAt, pathAt, alphaAt, blendAt, qualityAt, layersAt, surfaceAt, maskAt, boxAt;
static BOOL ready;
#define AT(type, o, where) (*(type *)((char *)(o) + (where)))
typedef __m128i V;
#define ZERO _mm_setzero_si128()

// 1: the bytes are blue, green, red, alpha; 2: red, green, blue, alpha; plus 4 without alpha; 0: something else
static int kindOf(id i) {
    if (O2ImageGetBitsPerPixel(i) != 32 || O2ImageGetBitsPerComponent(i) != 8) return 0;
    uint32_t f = O2ImageGetBitmapInfo(i), a = f & kCGBitmapAlphaInfoMask, o = f & kCGBitmapByteOrderMask;
    if (f & kCGBitmapFloatComponents) return 0;
    if (o == kCGBitmapByteOrder32Little)
        return a == kCGImageAlphaPremultipliedFirst ? 1 : a == kCGImageAlphaNoneSkipFirst ? 5 : 0;
    return o && o != kCGBitmapByteOrder32Big     ? 0
           : a == kCGImageAlphaPremultipliedLast ? 2
           : a == kCGImageAlphaNoneSkipLast      ? 6
                                                 : 0;
}

// Darling converts pictures of another colour space first
static BOOL alike(id a, id b) {
    if (!a || !b || a == b) return YES;
    if (O2ColorSpaceGetModel(a) != kCGColorSpaceModelRGB || O2ColorSpaceGetModel(b) != kCGColorSpaceModelRGB) return NO;
    CFStringRef s = CFSTR("kCGColorSpaceSRGB"), x = O2ColorSpaceGetName(a) ?: s, y = O2ColorSpaceGetName(b) ?: s;
    return CFEqual(x, y);
}

// ---- eight values of 16 bits: two pixels
static inline V low(V p) { return _mm_unpacklo_epi8(p, ZERO); }

static inline V high(V p) { return _mm_unpackhi_epi8(p, ZERO); }

// Of 255, rounded
static inline V part(V v) {
    v = _mm_add_epi16(v, _mm_set1_epi16(128));
    return _mm_srli_epi16(_mm_add_epi16(v, _mm_srli_epi16(v, 8)), 8);
}

static inline V times(V a, V b) { return part(_mm_mullo_epi16(a, b)); }

static inline V alphas(V v) { return _mm_shufflehi_epi16(_mm_shufflelo_epi16(v, 0xff), 0xff); }

static inline V rest(V v) { return _mm_sub_epi16(_mm_set1_epi16(255), v); }

static inline V blended(int mode, V s, V d) {
    switch (mode) {
    case kCGBlendModeNormal: return _mm_add_epi16(s, times(d, rest(alphas(s))));
    case kCGBlendModeSourceIn: return times(s, alphas(d));
    case kCGBlendModeSourceOut: return times(s, rest(alphas(d)));
    case kCGBlendModeDestinationOver: return _mm_add_epi16(d, times(s, rest(alphas(d))));
    case kCGBlendModeDestinationIn: return times(d, alphas(s));
    case kCGBlendModeDestinationOut: return times(d, rest(alphas(s)));
    case kCGBlendModeDestinationAtop: return _mm_add_epi16(times(d, alphas(s)), times(s, rest(alphas(d))));
    default: return s; // copy
    }
}

static BOOL blends(int mode) {
    return mode == kCGBlendModeNormal || mode == kCGBlendModeCopy || mode == kCGBlendModeSourceIn ||
           mode == kCGBlendModeSourceOut ||
           (mode >= kCGBlendModeDestinationOver && mode <= kCGBlendModeDestinationAtop);
}

// A row laid onto the surface. mask: the clip, or NULL
static void lay(uint32_t *to, const uint32_t *from, const uint8_t *mask, int n, int mode, BOOL opaque) {
    const V full = _mm_set1_epi32(-1), solid = _mm_set1_epi32(0xff000000);
    if (opaque && mode == kCGBlendModeNormal) mode = kCGBlendModeCopy;
    if (!mask && mode == kCGBlendModeCopy) {
        memcpy(to, from, (size_t)n * 4);
        return;
    }
    for (int x = 0; x < n; x += 4) {
        int left = n - x;
        uint32_t s4[4] = {0}, d4[4] = {0}, m4 = 0;
        V s, d;
        uint32_t m = 0xffffffff;
        if (left >= 4) {
            if (mask) memcpy(&m, mask + x, 4);
            if (!m) continue;
            s = _mm_loadu_si128((V *)(from + x));
            d = _mm_loadu_si128((V *)(to + x));
        } else {
            if (mask) {
                memcpy(&m4, mask + x, left);
                if (!(m = m4)) continue;
            }
            memcpy(s4, from + x, left * 4);
            memcpy(d4, to + x, left * 4);
            s = _mm_loadu_si128((V *)s4);
            d = _mm_loadu_si128((V *)d4);
        }
        V r;
        int a = mode == kCGBlendModeNormal ? _mm_movemask_epi8(_mm_cmpeq_epi32(_mm_and_si128(s, solid), solid)) : 0;
        if (mode == kCGBlendModeCopy || a == 0xffff) {
            r = s;
        } else {
            if (mode == kCGBlendModeNormal && _mm_movemask_epi8(_mm_cmpeq_epi32(s, ZERO)) == 0xffff) continue;
            r = _mm_packus_epi16(blended(mode, low(s), low(d)), blended(mode, high(s), high(d)));
        }
        if (m != 0xffffffff) { // as much of it as the clip lets through, of 256
            V c = _mm_cvtsi32_si128(m);
            c = _mm_unpacklo_epi8(c, c);
            c = _mm_unpacklo_epi8(c, c);
            V cl = low(c), ch = high(c);
            const V half = _mm_set1_epi16(128), whole = _mm_set1_epi16(256);
            cl = _mm_add_epi16(cl, _mm_srli_epi16(_mm_add_epi16(cl, half), 8));
            ch = _mm_add_epi16(ch, _mm_srli_epi16(_mm_add_epi16(ch, half), 8));
            V u = _mm_packus_epi16(_mm_srli_epi16(_mm_mullo_epi16(low(r), cl), 8),
                                   _mm_srli_epi16(_mm_mullo_epi16(high(r), ch), 8)),
              v = _mm_packus_epi16(_mm_srli_epi16(_mm_mullo_epi16(low(d), _mm_sub_epi16(whole, cl)), 8),
                                   _mm_srli_epi16(_mm_mullo_epi16(high(d), _mm_sub_epi16(whole, ch)), 8));
            r = _mm_adds_epu8(u, v);
        }
        if (left >= 4) {
            _mm_storeu_si128((V *)(to + x), r);
        } else {
            _mm_storeu_si128((V *)d4, r);
            memcpy(to + x, d4, left * 4);
        }
    }
}

// Between two pixels of a row of the picture, and between two such rows
static void across(uint32_t *to, const uint32_t *row, const int *at, const int *next, const V *much, int n) {
    int x = 0;
    for (; x + 2 <= n; x += 2) {
        V a = _mm_mullo_epi16(low(_mm_unpacklo_epi32(_mm_cvtsi32_si128(row[at[x]]), _mm_cvtsi32_si128(row[next[x]]))),
                              much[x]),
          b = _mm_mullo_epi16(
              low(_mm_unpacklo_epi32(_mm_cvtsi32_si128(row[at[x + 1]]), _mm_cvtsi32_si128(row[next[x + 1]]))),
              much[x + 1]);
        V sum = _mm_srli_epi16(_mm_add_epi16(_mm_unpacklo_epi64(a, b), _mm_unpackhi_epi64(a, b)), 8);
        _mm_storel_epi64((V *)(to + x), _mm_packus_epi16(sum, sum));
    }
    if (x < n) {
        V a = _mm_mullo_epi16(low(_mm_unpacklo_epi32(_mm_cvtsi32_si128(row[at[x]]), _mm_cvtsi32_si128(row[next[x]]))),
                              much[x]);
        a = _mm_srli_epi16(_mm_add_epi16(a, _mm_srli_si128(a, 8)), 8);
        to[x] = _mm_cvtsi128_si32(_mm_packus_epi16(a, a));
    }
}

// Room for three more
static void between(uint32_t *to, const uint32_t *a, const uint32_t *b, int much, int n) {
    V p = _mm_set1_epi16(256 - much), q = _mm_set1_epi16(much);
    for (int x = 0; x < n; x += 4) {
        V u = _mm_loadu_si128((V *)(a + x)), v = _mm_loadu_si128((V *)(b + x));
        _mm_storeu_si128(
            (V *)(to + x),
            _mm_packus_epi16(
                _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(low(u), p), _mm_mullo_epi16(low(v), q)), 8),
                _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(high(u), p), _mm_mullo_epi16(high(v), q)), 8)));
    }
}

// The surface's order of colours, no alpha of its own, the opacity
static void dress(uint32_t *to, const uint32_t *from, int n, int kind, BOOL turned, int alpha) {
    const V green = _mm_set1_epi32(0xff00ff00), blue = _mm_set1_epi32(0xff),
            solid = _mm_set1_epi32(kind & 4 ? 0xff000000 : 0), much = _mm_set1_epi16(alpha);
    for (int x = 0; x < n; x += 4) {
        V v = _mm_loadu_si128((V *)(from + x));
        if (turned) {
            v = _mm_or_si128(_mm_and_si128(v, green), _mm_or_si128(_mm_slli_epi32(_mm_and_si128(v, blue), 16),
                                                                   _mm_and_si128(_mm_srli_epi32(v, 16), blue)));
        }
        v = _mm_or_si128(v, solid);
        if (alpha < 255) v = _mm_packus_epi16(times(low(v), much), times(high(v), much));
        _mm_storeu_si128((V *)(to + x), v);
    }
}

static BOOL nothing(const uint8_t *m, int n) {
    int x = 0;
    uint64_t v;
    for (; x + 8 <= n; x += 8)
        if (memcpy(&v, m + x, 8), v) return NO;
    for (; x < n; x++)
        if (m[x]) return NO;
    return YES;
}

static BOOL whole(double v) { return fabs(v - round(v)) < 1e-4; }

// NO: not this simple, nothing was painted. partly paints what the clip then lets through in Darling's way
BOOL SOWDrawImage(id self, id image, CGRect rect, void (^partly)(void)) {
    if (!ready || !image || O2ImageIsMask(image) || O2ImageGetMask(image) || O2ImageGetDecode(image)) return NO;
    id g = O2ContextCurrentGState(self), group = [AT(NSArray *, self, layersAt) lastObject],
       onto = group ? O2LayerGetSurface(group) : AT(id, self, surfaceAt), mask = AT(id, self, maskAt);
    int mode = AT(int, g, blendAt), kind = kindOf(image), order;
    if (!onto || !kind || !(order = kindOf(onto)) || order & 4 || !blends(mode) || AT(int, g, qualityAt) == 1 ||
        !alike(O2ImageGetColorSpace(AT(id, self, surfaceAt)), O2ImageGetColorSpace(image)))
        return NO;
    int w = (int)O2ImageGetWidth(image), h = (int)O2ImageGetHeight(image), W = (int)O2ImageGetWidth(onto),
        H = (int)O2ImageGetHeight(onto);
    if (w < 1 || h < 1 || (mask && ((int)O2ImageGetWidth(mask) < W || (int)O2ImageGetHeight(mask) < H))) return NO;
    CGAffineTransform t = CGAffineTransformConcat(
        CGAffineTransformMake(1, 0, 0, -1, 0, h),
        CGAffineTransformConcat(
            CGAffineTransformMake(rect.size.width / w, 0, 0, rect.size.height / h, rect.origin.x, rect.origin.y),
            AT(CGAffineTransform, g, deviceAt)));
    double x0 = t.tx, x1 = t.tx + t.a * w, y0 = MIN(t.ty, t.ty + t.d * h), y1 = MAX(t.ty, t.ty + t.d * h);
    if (t.b || t.c || !(t.a > 0) || !t.d || !(fabs(x0) < 1e6 && fabs(x1) < 1e6 && fabs(y0) < 1e6 && fabs(y1) < 1e6))
        return NO;
    size_t row = O2ImageGetBytesPerRow(image);
    const uint8_t *bytes = [image directBytes];
    if (!bytes || row % 4 || row < (size_t)w * 4 || [[image directData] length] < row * (h - 1) + w * 4) return NO;
    // Pixel for pixel: small ones Darling does as quickly
    BOOL same = fabs(t.a - 1) < 1e-4 && fabs(fabs(t.d) - 1) < 1e-4 && whole(t.tx) && whole(t.ty);
    if (same && !mask && !group && w * h < 1024) return NO;
    // What it covers entirely, and what the clip leaves of that
    int *box = &AT(int, self, boxAt), was[4] = {box[0], box[1], box[2], box[3]}, cx0 = MAX(was[0], 0),
        cy0 = MAX(was[1], 0), cx1 = MIN(was[0] + was[2], W), cy1 = MIN(was[1] + was[3], H), ix0 = (int)ceil(x0 - 1e-4),
        ix1 = (int)floor(x1 + 1e-4), iy0 = (int)ceil(y0 - 1e-4), iy1 = (int)floor(y1 + 1e-4);
    if (cx0 >= cx1 || cy0 >= cy1 || x0 >= cx1 || x1 <= cx0 || y0 >= cy1 || y1 <= cy0) return YES;
    if (ix1 <= ix0 || iy1 <= iy0) return NO;
    int l = MAX(ix0, cx0), r = MIN(ix1, cx1), top = MAX(iy0, cy0), bottom = MIN(iy1, cy1), n = r - l;
    if (n < 1 || bottom <= top || (n < 16 && bottom - top < 16)) return NO;
    int ex0 = MAX((int)floor(x0 + 1e-4), cx0), ex1 = MIN((int)ceil(x1 - 1e-4), cx1),
        ey0 = MAX((int)floor(y0 + 1e-4), cy0), ey1 = MIN((int)ceil(y1 - 1e-4), cy1),
        edges[4][4] = {{ex0, ey0, ex1, top}, {ex0, bottom, ex1, ey1}, {ex0, top, l, bottom}, {r, top, ex1, bottom}};
    for (int i = 0; i < 4; i++) {
        int *e = edges[i];
        if (e[0] >= e[2] || e[1] >= e[3]) continue;
        box[0] = e[0];
        box[1] = e[1];
        box[2] = e[2] - e[0];
        box[3] = e[3] - e[1];
        partly();
    }
    memcpy(box, was, sizeof was);

    CGFloat opacity = AT(CGFloat, g, alphaAt);
    int alpha = opacity >= .999f ? 255 : opacity <= 0 ? 0 : (int)(opacity * 255 + .5);
    BOOL opaque = kind & 4 && alpha == 255, turned = (kind & 3) != order, plain = kind == order && alpha == 255;
    uint8_t *pixels = O2SurfaceGetPixelBytes(onto);
    const uint8_t *cut = mask ? O2SurfaceGetPixelBytes(mask) : NULL;
    size_t across_ = O2ImageGetBytesPerRow(onto), cutRow = mask ? O2ImageGetBytesPerRow(mask) : 0;
    if (!pixels || (mask && !cut)) return NO;
    int left = same ? l - (int)lround(t.tx) : 0, *at = NULL, *next = NULL, tags[2] = {-1, -1};
    if (same && (left < 0 || left + n > w)) return NO;
    uint32_t *line = malloc((size_t)(n + 4) * 12), *rows[2] = {line + n + 4, line + 2 * (n + 4)};
    V *much = NULL;
    CGAffineTransform back = CGAffineTransformInvert(t);
    if (!same) {
        much = _mm_malloc((size_t)n * (sizeof(V) + 8) + 16, 16);
        at = (int *)(much + n);
        next = at + n;
        double u = ((l + .5) * back.a + back.tx - .5) * 256, step = back.a * 256;
        for (int x = 0; x < n; x++, u += step) {
            int v = (int)u, i = v >> 8, f = v & 255;
            at[x] = MIN(MAX(i, 0), w - 1);
            next[x] = MIN(MAX(i + 1, 0), w - 1);
            much[x] = _mm_set_epi16(f, f, f, f, 256 - f, 256 - f, 256 - f, 256 - f);
        }
    }
    for (int y = top; y < bottom; y++) {
        const uint8_t *c = cut ? cut + y * cutRow + l : NULL;
        if (c && nothing(c, n)) continue;
        const uint32_t *from;
        if (same) {
            int v = t.d > 0 ? y - (int)lround(t.ty) : (int)lround(t.ty) - y - 1;
            from = (const uint32_t *)(bytes + MIN(MAX(v, 0), h - 1) * row) + left;
            if (!plain) {
                int all = n & ~3;
                dress(line, from, all, kind, turned, alpha);
                if (all < n) {
                    uint32_t some[4] = {0};
                    memcpy(some, from + all, (n - all) * 4);
                    dress(line + all, some, n - all, kind, turned, alpha);
                }
                from = line;
            }
        } else {
            int v = (int)(((y + .5) * back.d + back.ty - .5) * 256), f = v & 255, r0 = MIN(MAX(v >> 8, 0), h - 1),
                r1 = MIN(MAX((v >> 8) + 1, 0), h - 1),
                a = tags[0] == r0   ? 0
                    : tags[1] == r0 ? 1
                                    : -1;
            if (a < 0) {
                a = tags[0] == r1 ? 1 : 0;
                tags[a] = r0;
                across(rows[a], (const uint32_t *)(bytes + r0 * row), at, next, much, n);
            }
            int b = tags[1 - a] == r1 ? 1 - a : r1 == r0 ? a : -1;
            if (b < 0 && f) {
                b = 1 - a;
                tags[b] = r1;
                across(rows[b], (const uint32_t *)(bytes + r1 * row), at, next, much, n);
            }
            if (f && a != b) {
                between(line, rows[a], rows[b], f, n);
                from = line;
            } else {
                from = rows[a];
            }
            if (!plain) {
                dress(line, from, n, kind, turned, alpha);
                from = line;
            }
        }
        lay((uint32_t *)(pixels + y * across_) + l, from, c, n, mode, opaque);
    }
    free(line);
    if (much) _mm_free(much);
    return YES;
}

// A box of one color through a clip that is not a box; without such a clip Darling has a quick way itself
BOOL SOWFillBox(id self, int way) {
    id mask = ready ? AT(id, self, maskAt) : nil, g = mask ? O2ContextCurrentGState(self) : nil,
       color = g ? AT(id, g, fillAt) : nil;
    CGRect r;
    BOOL same;
    if (!color || way < 0 || way > 1 || O2ColorGetPattern(color) ||
        O2PathGetRectangles(AT(id, self, pathAt), &r, 1, &same) != 1)
        return NO;
    id group = [AT(NSArray *, self, layersAt) lastObject],
       onto = group ? O2LayerGetSurface(group) : AT(id, self, surfaceAt), space = O2ColorGetColorSpace(color);
    int mode = AT(int, g, blendAt), W = (int)O2ImageGetWidth(onto), H = (int)O2ImageGetHeight(onto);
    size_t parts = O2ColorGetNumberOfComponents(color);
    const CGFloat *c = O2ColorGetComponents(color);
    if (kindOf(onto) != 1 || !blends(mode) || !c || (parts != 2 && parts != 4) || (int)O2ImageGetWidth(mask) < W ||
        (int)O2ImageGetHeight(mask) < H ||
        (parts == 4 ? !space || !alike(O2ImageGetColorSpace(AT(id, self, surfaceAt)), space)
                    : !space || O2ColorSpaceGetName(space) != NULL))
        return NO;
    CGAffineTransform user = AT(CGAffineTransform, g, userAt), t = AT(CGAffineTransform, g, deviceAt);
    if (fabs(user.a * user.d - user.b * user.c) < 1e-12) return NO;
    t = CGAffineTransformConcat(CGAffineTransformInvert(user), t);
    if (t.b || t.c || !t.a || !t.d) return NO;
    r = CGRectApplyAffineTransform(r, t);
    double x0 = round(CGRectGetMinX(r)), y0 = round(CGRectGetMinY(r)), x1 = round(CGRectGetMaxX(r)),
           y1 = round(CGRectGetMaxY(r));
    if (!(fabs(x0 - CGRectGetMinX(r)) < 1e-6 && fabs(y0 - CGRectGetMinY(r)) < 1e-6 &&
          fabs(x1 - CGRectGetMaxX(r)) < 1e-6 && fabs(y1 - CGRectGetMaxY(r)) < 1e-6))
        return NO;
    int *box = &AT(int, self, boxAt), l = MAX(x0, MAX(box[0], 0)), top = MAX(y0, MAX(box[1], 0)),
        right = MIN(x1, MIN(box[0] + box[2], W)), bottom = MIN(y1, MIN(box[1] + box[3], H)), n = right - l;
    if (n > 0 && bottom > top) {
#define ONE(v) MIN(MAX(v, 0), 1)
#define BYTE(v) (uint32_t)((v) * 255 + .5)
        CGFloat a = ONE(c[parts - 1] * AT(CGFloat, g, alphaAt)),
                q[3] = {ONE(c[0]), ONE(c[parts == 4 ? 1 : 0]), ONE(c[parts == 4 ? 2 : 0])};
        uint32_t v = BYTE(a) << 24 | BYTE(q[0] * a) << 16 | BYTE(q[1] * a) << 8 | BYTE(q[2] * a);
        uint32_t *line = malloc((size_t)n * 4);
        for (int x = 0; x < n; x++)
            line[x] = v;
        uint8_t *p = O2SurfaceGetPixelBytes(onto), *m = O2SurfaceGetPixelBytes(mask);
        size_t row = O2ImageGetBytesPerRow(onto), cutRow = O2ImageGetBytesPerRow(mask);
        for (int y = top; y < bottom; y++) {
            const uint8_t *k = m + y * cutRow + l;
            if (!nothing(k, n)) lay((uint32_t *)(p + y * row) + l, line, k, n, mode, a >= 1);
        }
        free(line);
    }
    O2PathReset(AT(id, self, pathAt));
    return YES;
}

__attribute__((constructor)) static void start(void) {
#define LOOK(r, n, a)                                                           \
    if (!(*(void **)&n = dlsym(RTLD_DEFAULT, #n))) {                            \
        fprintf(stderr, "[compat] pictures as they were: %s is missing\n", #n); \
        return;                                                                 \
    }
    FUNCTIONS(LOOK) Class c = objc_getClass("O2Context_builtin"), t = objc_getClass("O2GState");

    struct {
        Class c;
        const char *name;
        ptrdiff_t *at;
    } parts[] = {{t, "_deviceSpaceTransform", &deviceAt},
                 {t, "_alpha", &alphaAt},
                 {t, "_blendMode", &blendAt},
                 {t, "_interpolationQuality", &qualityAt},
                 {c, "_layerStack", &layersAt},
                 {c, "_surface", &surfaceAt},
                 {c, "_clipMask", &maskAt},
                 {c, "_vpx", &boxAt},
                 {t, "_userSpaceTransform", &userAt},
                 {t, "_fillColor", &fillAt},
                 {c, "_path", &pathAt}};

    for (int i = 0; i < 11; i++) {
        Ivar v = class_getInstanceVariable(parts[i].c, parts[i].name);
        if (!v) return;
        *parts[i].at = ivar_getOffset(v);
    }
    ready = [objc_getClass("O2Image") instancesRespondToSelector:@selector(directBytes)] &&
            [objc_getClass("O2Image") instancesRespondToSelector:@selector(directData)];
}
