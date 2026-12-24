// Clips of Darling's painting (Onyx2D, below CoreGraphics). It made the whole clip anew, from its first shape, each
// time a shape was added and each time the state from before was restored; with the round corners of today's pages
// that took WebKit's painting half its time. Clips only come and go at the end, so here one that was made stays until
// it is taken off. A shape is looked at only where something can still be painted, and when it covers all of that no
// mask is needed, with which every fill is slower.
#import "sow.h"
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>

// clang-format off
#define FUNCTIONS(F) \
    F(id, O2ContextCurrentGState, (id)) \
    F(id, O2GStateClipState, (id)) \
    F(int, O2ClipPhasePhaseType, (id)) \
    F(id, O2ClipPhaseObject, (id)) \
    F(BOOL, O2PathIsRect, (id, CGRect *)) \
    F(NSUInteger, O2PathGetRectangles, (id, CGRect *, NSUInteger, BOOL *)) \
    F(CGRect, O2PathGetBoundingBox, (id)) \
    F(id, O2PathCreateMutableCopy, (id)) \
    F(void, O2PathApplyTransform, (id, CGAffineTransform)) \
    F(size_t, O2ImageGetWidth, (id)) \
    F(size_t, O2ImageGetHeight, (id)) \
    F(uint8_t *, O2SurfaceGetPixelBytes, (id)) \
    F(size_t, O2SurfaceGetBytesPerRow, (id)) \
    F(id, O2ColorSpaceCreateDeviceGray, (void)) \
    F(id, O2ColorSpaceCreateDeviceRGB, (void)) \
    F(void, O2ContextAddPath, (id, id)) \
    F(void, O2ContextSetGrayFillColor, (id, CGFloat, CGFloat)) \
    F(void, O2ContextFillPath, (id)) \
    F(void, O2ContextEOFillPath, (id)) \
    F(void, O2ContextDeviceClipToNonZeroPath_builtin, (id, id)) \
    F(void, O2ContextDeviceClipToEvenOddPath_builtin, (id, id))
// clang-format on
#define DECLARE(r, n, a) static r(*n) a;
FUNCTIONS(DECLARE)
@interface NSObject (SOWClips)
- (NSArray *)clipPhases;
- (id)initWithSurface:(id)s flipped:(BOOL)f;
- (id)initWithBytes:(void *)p
               width:(size_t)w
              height:(size_t)h
    bitsPerComponent:(size_t)c
         bytesPerRow:(size_t)r
          colorSpace:(id)s
          bitmapInfo:(uint32_t)i;
@end
static ptrdiff_t surfaceAt, maskAt, boxAt;
#define AT(type, o, where) (*(type *)((char *)(o) + (where)))

// As _vpx to _vpheight of the context
typedef struct {
    int x, y, w, h;
} Box;

typedef struct {
    id phase, mask;
    BOOL own;
    Box box;
} Step;

@interface SOWClip : NSObject {
@public
    Step *steps;
    int count, room, w, h;
    id spare[2];
}
@end

@implementation SOWClip

- (void)cut:(int)n {
    while (count > n) {
        Step *s = &steps[--count];
        [s->phase release];
        if (!s->own) continue;
        if (!spare[0])
            spare[0] = s->mask;
        else if (!spare[1])
            spare[1] = s->mask;
        else
            [s->mask release];
    }
}

- (void)dealloc {
    [self cut:0];
    free(steps);
    [spare[0] release];
    [spare[1] release];
    [super dealloc];
}

@end

static id surface(int w, int h, BOOL gray) {
    id space = gray ? O2ColorSpaceCreateDeviceGray() : O2ColorSpaceCreateDeviceRGB(),
       s = [[objc_getClass("O2Surface") alloc] initWithBytes:NULL
                                                       width:w
                                                      height:h
                                            bitsPerComponent:8
                                                 bytesPerRow:0
                                                  colorSpace:space
                                                  bitmapInfo:gray ? 0 : 0x2002];
    [space release];
    return s;
}

static void setMask(id self, id mask) {
    id *m = &AT(id, self, maskAt);
    if (*m == mask) return;
    [mask retain];
    [*m release];
    *m = mask;
}

static BOOL whole(double v) { return v == floor(v); }

// ---- shapes without dents: rectangles with round corners, circles; nearly every clip of a page. Their mask is
// worked out here, row by row: only the ends of a row need a look, all between is 255. Painting one into a picture of
// its own took half the time of painting Netflix, megabytes for each card, and the page waited for it.
enum { SHAPES = 4, POINTS = 2048 };

typedef struct {
    CGPoint p[POINTS];
    int n, count, first[SHAPES + 1];
    BOOL bad;
    CGPoint pen;
} Outline;

static void put(Outline *o, CGPoint p) {
    CGPoint l = o->p[o->n - 1];
    if (o->n > o->first[o->count - 1] && fabs(p.x - l.x) < 1e-9 && fabs(p.y - l.y) < 1e-9) return;
    if (o->n >= POINTS)
        o->bad = YES;
    else
        o->p[o->n++] = p;
}

static void element(void *info, const CGPathElement *e) {
    Outline *o = info;
    const CGPoint *q = e->points;
    if (o->bad) return;
    if (e->type != kCGPathElementMoveToPoint && !o->count) {
        o->bad = YES;
        return;
    }
    CGPoint a = o->pen, c1, c2, z;
    switch (e->type) {
    case kCGPathElementMoveToPoint:
        if (o->count && o->n - o->first[o->count - 1] < 2) o->n = o->first[--o->count];
        if (o->count == SHAPES || o->n >= POINTS) {
            o->bad = YES;
            return;
        }
        o->first[o->count++] = o->n;
        o->p[o->n++] = o->pen = q[0];
        return;
    case kCGPathElementAddLineToPoint: put(o, o->pen = q[0]); return;
    case kCGPathElementCloseSubpath: o->pen = o->p[o->first[o->count - 1]]; return;
    case kCGPathElementAddQuadCurveToPoint:
        z = q[1];
        c1 = CGPointMake((a.x + 2 * q[0].x) / 3, (a.y + 2 * q[0].y) / 3);
        c2 = CGPointMake((z.x + 2 * q[0].x) / 3, (z.y + 2 * q[0].y) / 3);
        break;
    default:
        c1 = q[0];
        c2 = q[1];
        z = q[2];
    }
    double far =
        MAX(hypot(a.x - 2 * c1.x + c2.x, a.y - 2 * c1.y + c2.y), hypot(c1.x - 2 * c2.x + z.x, c1.y - 2 * c2.y + z.y));
    if (!isfinite(far)) {
        o->bad = YES;
        return;
    }
    // No straight piece is further than a fiftieth of a pixel from the curve
    int n = MIN(200, 1 + (int)sqrt(far * 38));
    for (int i = 1; i <= n; i++) {
        double t = (double)i / n, u = 1 - t, A = u * u * u, B = 3 * u * u * t, C = 3 * u * t * t, D = t * t * t;
        put(o,
            i == n ? z : CGPointMake(A * a.x + B * c1.x + C * c2.x + D * z.x, A * a.y + B * c1.y + C * c2.y + D * z.y));
    }
    o->pen = z;
}

// 1, -1: no dents, going round that way; 0: something else
static int turns(const CGPoint *p, int n) {
    double way = 0;
    int across = 0, side = 0, first = 0;
    if (n < 3) return 0;
    for (int i = 0; i < n; i++) {
        CGPoint a = p[i], b = p[(i + 1) % n], c = p[(i + 2) % n];
        double x = b.x - a.x, y = b.y - a.y, u = c.x - b.x, v = c.y - b.y, k = x * v - y * u,
               small = 1e-6 * (hypot(x, y) + hypot(u, v));
        if (!isfinite(k)) return 0;
        // Back along the same line
        if (fabs(k) > small) {
            if (way * k < 0) return 0;
            way = k;
        } else if (x * u + y * v < 0) {
            return 0;
        }
        int s = x > 1e-9 ? 1 : x < -1e-9 ? -1 : 0;
        if (s) {
            if (side && s != side)
                across++;
            else if (!side)
                first = s;
            side = s;
        }
    }
    // More than once around is a star
    if (side != first) across++;
    return across > 2 || !way ? 0 : way > 0 ? 1 : -1;
}

// What a row (y to y + 1) of one shape covers: line gets it from *from to *to, relative to left; all of *solid to
// *end is 255
typedef struct {
    const CGPoint *p;
    int n;
    double *sum;
} Shape;

// An edge from x0 to x1 that is h high, within a row: sum[c] is how much more is covered than one cell before
static void piece(double *sum, double x0, double x1, double h, int *lo, int *hi) {
    if (x0 > x1) {
        double t = x0;
        x0 = x1;
        x1 = t;
    }
    int i0 = (int)x0, i1 = MAX(i0, (int)ceil(x1) - 1);
    double before = 0, done = 0;
    for (int c = i0; c <= i1; c++) {
        double area;
        if (x1 - x0 < 1e-9) {
            area = h * (c + 1 - x0);
        } else {
            double p = MAX(x0, c), q = MIN(x1, c + 1), part = h * (q - p) / (x1 - x0);
            area = part * (c + 1 - (p + q) / 2) + done;
            done += part;
        }
        sum[c] += area - before;
        before = area;
    }
    sum[i1 + 1] += h - before;
    *lo = MIN(*lo, i0);
    *hi = MAX(*hi, i1 + 1);
}

static BOOL span(Shape *s, int y, int left, int w, uint8_t *line, int *from, int *to, int *solid, int *end) {
    // The cells that edges going down and going up touch
    double *sum = s->sum;
    int lo[2] = {w, w}, hi[2] = {-1, -1};
    for (int i = 0; i < s->n; i++) {
        CGPoint a = s->p[i], b = s->p[i + 1 == s->n ? 0 : i + 1];
        int up = a.y > b.y;
        if (up) {
            CGPoint t = a;
            a = b;
            b = t;
        }
        if (b.y <= y || a.y >= y + 1 || a.y == b.y) continue;
        double k = (b.x - a.x) / (b.y - a.y), y0 = MAX(a.y, y), y1 = MIN(b.y, y + 1), x0 = a.x + (y0 - a.y) * k - left,
               x1 = a.x + (y1 - a.y) * k - left, h = up ? y0 - y1 : y1 - y0, l = MIN(x0, x1), r = MAX(x0, x1),
               all = r - l;
        // What lies beside the box counts at its side
        double under = all > 1e-9 ? MIN(MAX(-l / all, 0), 1) : l < 0,
               over = all > 1e-9 ? MIN(MAX((r - w) / all, 0), 1) : l > w;
        if (under > 0) piece(sum, 0, 0, h * under, &lo[up], &hi[up]);
        if (over > 0) piece(sum, w, w, h * over, &lo[up], &hi[up]);
        if (under + over < 1) piece(sum, MAX(l, 0), MIN(r, w), h * (1 - under - over), &lo[up], &hi[up]);
    }
    if (hi[0] < 0 || hi[1] < 0) {
        for (int u = 0; u < 2; u++) {
            for (int c = lo[u]; c <= hi[u]; c++)
                sum[c] = 0;
        }
        return NO;
    }
    int l = lo[0] <= lo[1] ? 0 : 1, r = 1 - l;
    double v = 0;
    *from = lo[l];
    *to = MIN(w, MAX(hi[l], hi[r]) + 1);
    *solid = MIN(hi[l] + 1, *to);
    *end = MAX(*solid, MIN(lo[r], *to));
    for (int c = *from; c < *solid; c++) {
        v += sum[c];
        sum[c] = 0;
        line[c] = (uint8_t)(MIN(fabs(v), 1) * 255 + .5);
    }
    uint8_t between = (uint8_t)(MIN(fabs(v), 1) * 255 + .5);
    if (*end > *solid) {
        memset(line + *solid, between, *end - *solid);
        if (between < 255) *end = *solid;
    }
    for (int c = MAX(*solid, lo[r]); c < *to; c++) {
        v += sum[c];
        sum[c] = 0;
        line[c] = (uint8_t)(MIN(fabs(v), 1) * 255 + .5);
    }
    sum[w] = sum[w + 1] = 0;
    return YES;
}

static inline uint8_t times(unsigned a, unsigned b) {
    unsigned v = a * b + 128;
    return (v + (v >> 8)) >> 8;
}

// Most of a row is covered or not at all: eight pixels at a time then. t times b, and what only one of t and line
// covers, or both
static void both(uint8_t *t, const uint8_t *b, int w) {
    int x = 0;
    for (; x + 8 <= w; x += 8) {
        uint64_t v;
        memcpy(&v, t + x, 8);
        if (!v) continue;
        if (!~v) {
            memcpy(t + x, b + x, 8);
        } else {
            for (int i = x; i < x + 8; i++)
                t[i] = times(t[i], b[i]);
        }
    }
    for (; x < w; x++)
        t[x] = times(t[x], b[x]);
}

static void join(uint8_t *t, const uint8_t *line, int from, int to, BOOL odd) {
    int x = from;
    if (!odd) {
        for (; x < to; x++)
            t[x] = t[x] + line[x] - times(t[x], line[x]);
        return;
    }
    while (x < to) {
        uint64_t v;
        if (x + 8 <= to && (memcpy(&v, line + x, 8), !~v)) {
            memcpy(&v, t + x, 8);
            v = ~v;
            memcpy(t + x, &v, 8);
            x += 8;
            continue;
        }
        int k = t[x] + line[x] - 2 * times(t[x], line[x]);
        t[x++] = k < 0 ? 0 : MIN(255, k);
    }
}

// Which rows are not as the one above: 1 a corner lies on its upper edge, 3 something slants or ends within it, so
// the next is different too
static void changes(const Outline *o, uint8_t *row, int top, int h) {
    for (int i = 0; i < o->count; i++) {
        for (int j = o->first[i]; j < o->first[i + 1]; j++) {
            CGPoint a = o->p[j], b = o->p[j + 1 == o->first[i + 1] ? o->first[i] : j + 1];
            double y = a.y - top;
            if (y >= 0 && y < h) row[(int)y] |= whole(y) ? 1 : 3;
            if (a.x != b.x && a.y != b.y) {
                int from = MAX(floor(MIN(a.y, b.y)) - top, 0), to = MIN(ceil(MAX(a.y, b.y)) - top, h);
                if (to > from) memset(row + from, 3, to - from);
            }
        }
    }
}

// 0: not such a shape, nothing was done; 1: the mask is there; 2: all of the box is covered. to, from: the box's
// first pixel in the mask, and in the one so far or NULL
static int direct(id path, BOOL odd, const Box *box, uint8_t *to, size_t row, const uint8_t *from, size_t oldRow) {
    Outline *o = malloc(sizeof *o);
    int w = box->w, h = box->h, result = 0, way[SHAPES];
    double *sum = NULL;
    uint8_t *line = NULL, *row_ = NULL, *above;
    BOOL first = YES, all = NO;
    o->n = o->count = 0;
    o->bad = NO;
    CGPathApply((CGPathRef)path, o, element);
    if (o->count && o->n - o->first[o->count - 1] < 2) o->n = o->first[--o->count];
    if (o->bad || !o->count) goto out;
    o->first[o->count] = o->n;
    for (int i = 0; i < o->count; i++) {
        CGPoint *p = o->p + o->first[i];
        int n = o->first[i + 1] - o->first[i];
        if (n > 1 && fabs(p[0].x - p[n - 1].x) < 1e-9 && fabs(p[0].y - p[n - 1].y) < 1e-9) n--;
        if (!(way[i] = turns(p, n))) goto out;
    }
    // Two that go round different ways: what only one covers
    if (!odd && o->count > 1) {
        BOOL alike = YES;
        for (int i = 1; i < o->count; i++)
            alike &= way[i] == way[0];
        if (!alike && o->count > 2) goto out;
        odd = !alike;
    }
    if (!(sum = calloc(w + 3, sizeof *sum)) || !(line = malloc((size_t)(w + 2) * 2)) || !(row_ = calloc(h, 1)))
        goto out;
    result = 2;
    above = line + w + 2;
    changes(o, row_, box->y, h);
    for (int y = 0; y < h; y++) {
        uint8_t *t = to + y * row;
        const uint8_t *b = from ? from + y * oldRow : NULL;
        int f, e, s, z;
        // Most of a tall box is the same from row to row
        if (y && !row_[y] && row_[y - 1] != 3) {
            memcpy(t, above, w);
            goto ready;
        }
        first = YES;
        all = NO;
        for (int i = 0; i < o->count; i++) {
            Shape shape = {o->p + o->first[i], o->first[i + 1] - o->first[i], sum};
            if (!span(&shape, box->y + y, box->x, w, line, &f, &e, &s, &z)) continue;
            if (first) {
                memset(t, 0, f);
                memcpy(t + f, line + f, e - f);
                memset(t + e, 0, w - e);
                first = NO;
                all = s == 0 && z == w;
                if (!all && f == 0 && e == w) {
                    all = YES;
                    for (int x = 0; x < s; x++)
                        all &= line[x] == 255;
                    for (int x = z; x < w; x++)
                        all &= line[x] == 255;
                }
                continue;
            }
            all = NO;
            join(t, line, f, e, odd);
        }
        if (first) memset(t, 0, w);
        if (y + 1 < h && !row_[y + 1] && row_[y] != 3) memcpy(above, t, w);
    ready:
        if (!all) result = 1;
        if (b) {
            if (all)
                memcpy(t, b, w);
            else
                both(t, b, w);
        }
    }
out:
    free(o);
    free(sum);
    free(line);
    free(row_);
    return result;
}

// Adds a shape to what the context has now
static void add(id self, SOWClip *k, id phase) {
    Step *s = &k->steps[k->count];
    Box *box = &AT(Box, self, boxAt);
    id path = O2ClipPhaseObject(phase), old = AT(id, self, maskAt);
    BOOL odd = O2ClipPhasePhaseType(phase) == 1;
    CGRect r[16];
    s->own = NO;
    s->mask = old;
    if (O2PathIsRect(path, r)) {
        O2ContextDeviceClipToNonZeroPath_builtin(self, path);
        goto added;
    }
    r[0] = O2PathGetBoundingBox(path);
    double x0 = MAX(box->x, floor(CGRectGetMinX(r[0]))), y0 = MAX(box->y, floor(CGRectGetMinY(r[0]))),
           x1 = MIN(box->x + box->w, ceil(CGRectGetMaxX(r[0]))), y1 = MIN(box->y + box->h, ceil(CGRectGetMaxY(r[0])));
    if (!(x1 > x0 && y1 > y0)) {
        *box = (Box){0, 0, 0, 0};
        goto added;
    }
    *box = (Box){x0, y0, x1 - x0, y1 - y0};
    int i = k->spare[0] ? 0 : 1;
    id mask = k->spare[i];
    k->spare[i] = nil;
    if (!mask && !(mask = surface(k->w, k->h, YES))) goto added;
    size_t row = O2SurfaceGetBytesPerRow(mask), oldRow = old ? O2SurfaceGetBytesPerRow(old) : 0;
    uint8_t *to = O2SurfaceGetPixelBytes(mask) + box->y * row + box->x,
            *from = old ? O2SurfaceGetPixelBytes(old) + box->y * oldRow + box->x : NULL;
    BOOL same, simple = NO, full = !old;
    int done;
    NSUInteger n = O2PathGetRectangles(path, r, 16, &same);
    if (n) {
        simple = YES;
        for (NSUInteger j = 0; j < n; j++) {
            if (!whole(r[j].origin.x) || !whole(r[j].origin.y) || !whole(r[j].size.width) || !whole(r[j].size.height))
                simple = NO;
        }
    }
    if (simple) { // Darling is quick with rectangles of whole pixels
        for (int y = 0; y < box->h; y++) {
            if (from)
                memcpy(to + y * row, from + y * oldRow, box->w);
            else
                memset(to + y * row, 255, box->w);
        }
        setMask(self, mask);
        (odd ? O2ContextDeviceClipToEvenOddPath_builtin : O2ContextDeviceClipToNonZeroPath_builtin)(self, path);
        full = NO;
    } else if ((done = direct(path, odd, box, to, row, from, oldRow))) {
        full = !old && done == 2;
    } else { // painted, in the format it is quickest with
        id picture = surface(box->w, box->h, NO),
           c = picture ? [[object_getClass(self) alloc] initWithSurface:picture flipped:YES] : nil,
           moved = O2PathCreateMutableCopy(path);
        size_t across = picture ? O2SurfaceGetBytesPerRow(picture) : 0;
        uint8_t *p = picture ? O2SurfaceGetPixelBytes(picture) : NULL;
        if (p) memset(p, 0, across * box->h);
        O2PathApplyTransform(moved, CGAffineTransformMakeTranslation(-box->x, -box->y));
        O2ContextAddPath(c, moved);
        O2ContextSetGrayFillColor(c, 1, 1);
        (odd ? O2ContextEOFillPath : O2ContextFillPath)(c);
        [moved release];
        for (int y = 0; p && y < box->h; y++) {
            const uint8_t *a = p + y * across + 3, *b = from + y * oldRow;
            uint8_t *t = to + y * row, all = 255;
            if (from) {
                for (int x = 0; x < box->w; x++) {
                    unsigned v = a[x * 4] * b[x] + 128;
                    t[x] = (v + (v >> 8)) >> 8;
                }
            } else {
                for (int x = 0; x < box->w; x++)
                    all &= t[x] = a[x * 4];
                if (all != 255) full = NO;
            }
        }
        [c release];
        [picture release];
        if (full && !p) full = NO;
    }
    if (full) {
        k->spare[i] = mask;
        goto added;
    }
    setMask(self, mask);
    s->mask = mask;
    s->own = YES;
added:
    s->phase = [phase retain];
    s->box = *box;
    k->count++;
}

static void (*old_clip)(id, SEL, id);

static void clip(id self, SEL s, id state) {
    static char key;
    SOWClip *k = objc_getAssociatedObject(self, &key);
    NSArray *phases = [O2GStateClipState(O2ContextCurrentGState(self)) clipPhases];
    int n = (int)phases.count, same = 0, w = (int)O2ImageGetWidth(AT(id, self, surfaceAt)),
        h = (int)O2ImageGetHeight(AT(id, self, surfaceAt));
    BOOL shapes = w > 0 && h > 0;
    if (!k) {
        k = [[SOWClip alloc] init];
        objc_setAssociatedObject(self, &key, k, OBJC_ASSOCIATION_RETAIN);
        [k release];
    }
    for (int i = 0; i < n; i++)
        if (O2ClipPhasePhaseType(phases[i]) > 1) shapes = NO; // a picture as mask
    if (k->w != w || k->h != h || !shapes) {
        setMask(self, nil);
        [k cut:0];
        for (int i = 0; i < 2; i++) {
            [k->spare[i] release];
            k->spare[i] = nil;
        }
        k->w = w;
        k->h = h;
    }
    if (!shapes) {
        old_clip(self, s, state);
        return;
    }
    while (same < n && same < k->count && k->steps[same].phase == phases[same])
        same++;
    Step *last = same ? &k->steps[same - 1] : NULL;
    setMask(self, last ? last->mask : nil);
    AT(Box, self, boxAt) = last ? last->box : (Box){0, 0, w, h};
    [k cut:same];
    if (n > k->room) k->steps = realloc(k->steps, (k->room = n + 8) * sizeof(Step));
    for (int i = same; i < n; i++)
        add(self, k, phases[i]);
}

__attribute__((constructor)) static void start(void) {
#define LOOK(r, n, a)                                                        \
    if (!(*(void **)&n = dlsym(RTLD_DEFAULT, #n))) {                         \
        fprintf(stderr, "[compat] clips as they were: %s is missing\n", #n); \
        return;                                                              \
    }
    FUNCTIONS(LOOK) Class c = objc_getClass("O2Context_builtin");

    struct {
        const char *name;
        ptrdiff_t *at;
    } parts[] = {{"_surface", &surfaceAt}, {"_clipMask", &maskAt}, {"_vpx", &boxAt}};

    for (int i = 0; i < 3; i++) {
        Ivar v = class_getInstanceVariable(c, parts[i].name);
        if (!v) return;
        *parts[i].at = ivar_getOffset(v);
    }
    Method m = class_getInstanceMethod(c, sel_getUid("clipToState:"));
    if (m) {
        *(IMP *)&old_clip = method_getImplementation(m);
        class_replaceMethod(c, sel_getUid("clipToState:"), (IMP)clip, method_getTypeEncoding(m));
    }
}
