// CSS filters. WebKit sets a CoreGraphics style (blur, or a colour matrix for grayscale(), invert(), sepia() and the
// like) and draws the element as a group. Darling keeps the style but uses it for shadows only; here the finished
// group's pixels go through it before they are laid on the page.
// Also: layers turned in 3D were cut off, because the renderer's space is only one point deep to either side.
#import "sow.h"
#import <CoreGraphics/CoreGraphicsPrivate.h>
#include <dlfcn.h>
#include <emmintrin.h>

static void *(*currentState)(id);
static CFTypeRef (*getStyle)(void *);
static void (*setStyle)(void *, CFTypeRef);
static id (*layerSurface)(id);
static uint8_t *(*pixelBytes)(id);
static size_t (*width)(id), (*height)(id), (*rowBytes)(id);

static id top(id context) {
    NSArray *stack = nil;
    object_getInstanceVariable(context, "_layerStack", (void **)&stack);
    return stack.lastObject;
}

// One pass of a box d rows high over n rows of WIDE bytes, seen from `ahead` rows further on; outside is transparent.
// All of a row at once: each byte has its own sum.
#define WIDE 128

static void box(const uint8_t *in, uint8_t *out, int n, int d, int ahead) {
    static const uint8_t none[WIDE] __attribute__((aligned(16)));
    const __m128i zero = _mm_setzero_si128();
    if (d <= 256) {
        __m128i sum[WIDE / 8], part = _mm_set1_epi16((short)((65535 + d) / d));
        for (int j = 0; j < WIDE / 8; j++)
            sum[j] = _mm_set1_epi16((short)(d / 2));
        for (int i = -ahead; i < n; i++, out += i > 0 ? WIDE : 0) {
            int next = i + ahead, last = next - d;
            const __m128i *x = (const __m128i *)(next < n ? in + (size_t)next * WIDE : none),
                          *y = (const __m128i *)(last >= 0 ? in + (size_t)last * WIDE : none);
            for (int j = 0; j < WIDE / 16; j++) {
                __m128i u = _mm_load_si128(x + j), v = _mm_load_si128(y + j),
                        l = _mm_add_epi16(sum[2 * j],
                                          _mm_sub_epi16(_mm_unpacklo_epi8(u, zero), _mm_unpacklo_epi8(v, zero))),
                        h = _mm_add_epi16(sum[2 * j + 1],
                                          _mm_sub_epi16(_mm_unpackhi_epi8(u, zero), _mm_unpackhi_epi8(v, zero)));
                sum[2 * j] = l;
                sum[2 * j + 1] = h;
                if (i >= 0) {
                    _mm_store_si128((__m128i *)out + j,
                                    _mm_packus_epi16(_mm_mulhi_epu16(l, part), _mm_mulhi_epu16(h, part)));
                }
            }
        }
        return;
    }
    // Sums too large for 16 bits
    uint32_t sum[WIDE];
    for (int j = 0; j < WIDE; j++)
        sum[j] = d / 2;
    float part = 1.f / d;
    for (int i = -ahead; i < n; i++) {
        int next = i + ahead, last = next - d;
        const uint8_t *x = next < n ? in + (size_t)next * WIDE : none, *y = last >= 0 ? in + (size_t)last * WIDE : none;
        for (int j = 0; j < WIDE; j++)
            sum[j] += x[j] - y[j];
        if (i < 0) continue;
        for (int j = 0; j < WIDE; j++)
            out[j] = (uint8_t)(int)((float)(int)sum[j] * part);
        out += WIDE;
    }
}

// Three boxes after each other come close to a Gaussian (the filter effects specification describes this way).
static void strip(uint8_t *p, int n, int d, uint8_t *a, uint8_t *b) {
    int half = d / 2;
    if (d & 1) {
        box(p, a, n, d, half);
        box(a, b, n, d, half);
        box(b, p, n, d, half);
    } else {
        box(p, a, n, d, half);
        box(a, b, n, d, half - 1);
        box(b, p, n, d + 1, half);
    }
}

// quick: most of a layer is
BOOL SOWEmpty(const uint32_t *l, int w) {
    int x = 0;
    for (; x + 16 <= w; x += 16) {
        const uint64_t *q = (const uint64_t *)(l + x);
        if (q[0] | q[1] | q[2] | q[3] | q[4] | q[5] | q[6] | q[7]) return NO;
    }
    for (; x < w; x++)
        if (l[x]) return NO;
    return YES;
}

void SOWBlur(uint8_t *p, size_t row, int w, int h, CGFloat radius) {
    // Only where something is drawn
    int d = (int)(radius + .5);
    if (d < 2) return;
    int x0 = w, x1 = -1, y0 = h, y1 = -1;
    for (int y = 0; y < h; y++) {
        const uint32_t *l = (uint32_t *)(p + y * row);
        int a = 0, b = w - 1;
        if (SOWEmpty(l, w)) continue;
        while (!l[a])
            a++;
        while (!l[b])
            b--;
        x0 = MIN(x0, a);
        x1 = MAX(x1, b);
        if (y0 == h) y0 = y;
        y1 = y;
    }
    if (x1 < 0) return;
    int reach = d * 3 / 2 + 2;
    x0 = MAX(0, x0 - reach);
    y0 = MAX(0, y0 - reach);
    x1 = MIN(w - 1, x1 + reach);
    y1 = MIN(h - 1, y1 + reach);
    int cw = x1 - x0 + 1, ch = y1 - y0 + 1;
    p += y0 * row + x0 * 4;

    // N lines or columns at a time, as rows of N pixels
    enum { N = WIDE / 4 };

    size_t most = (size_t)MAX(cw, ch) * WIDE;
    void (^each)(int, void (^)(int, int, uint8_t *)) = ^(int n, void (^f)(int, int, uint8_t *)) {
        void (^group)(size_t) = ^(size_t g) {
            uint8_t *t;
            if (posix_memalign((void **)&t, 64, 3 * most)) return;
            for (int i = (int)g * 4 * N; i < MIN((int)g * 4 * N + 4 * N, n); i += N)
                f(i, MIN(N, n - i), t);
            free(t);
        };
        // Small ones are done before another thread wakes up
        size_t groups = (n + 4 * N - 1) / (4 * N);
        if ((size_t)cw * ch < 1 << 16) {
            for (size_t g = 0; g < groups; g++)
                group(g);
        } else {
            dispatch_apply(groups, dispatch_get_global_queue(0, 0), group);
        }
    };
    each(ch, ^(int y, int n, uint8_t *t) {
        if (n < N) memset(t, 0, (size_t)cw * WIDE);
        uint32_t *o = (uint32_t *)t;
        int k, x;
#define TURN(IN, INSTEP, OUT, OUTSTEP)                                                                    \
    {                                                                                                     \
        __m128i a = _mm_loadu_si128((__m128i *)(IN)), b = _mm_loadu_si128((__m128i *)((IN) + (INSTEP))),  \
                c = _mm_loadu_si128((__m128i *)((IN) + 2 * (INSTEP))),                                    \
                e = _mm_loadu_si128((__m128i *)((IN) + 3 * (INSTEP))), q = _mm_unpacklo_epi32(a, b),      \
                r = _mm_unpackhi_epi32(a, b), s = _mm_unpacklo_epi32(c, e), u = _mm_unpackhi_epi32(c, e); \
        _mm_storeu_si128((__m128i *)(OUT), _mm_unpacklo_epi64(q, s));                                     \
        _mm_storeu_si128((__m128i *)((OUT) + (OUTSTEP)), _mm_unpackhi_epi64(q, s));                       \
        _mm_storeu_si128((__m128i *)((OUT) + 2 * (OUTSTEP)), _mm_unpacklo_epi64(r, u));                   \
        _mm_storeu_si128((__m128i *)((OUT) + 3 * (OUTSTEP)), _mm_unpackhi_epi64(r, u));                   \
    }
        for (k = 0; k < n; k += k + 4 <= n ? 4 : 1) {
            uint32_t *l = (uint32_t *)(p + (y + k) * row);
            x = 0;
            if (k + 4 <= n) {
                for (; x + 4 <= cw; x += 4)
                    TURN(l + x, row / 4, o + x * N + k, N);
                for (; x < cw; x++) {
                    for (int j = 0; j < 4; j++)
                        o[x * N + k + j] = l[x + j * (row / 4)];
                }
            } else {
                for (; x < cw; x++)
                    o[x * N + k] = l[x];
            }
        }
        strip(t, cw, d, t + most, t + 2 * most);
        for (k = 0; k < n; k += k + 4 <= n ? 4 : 1) {
            uint32_t *l = (uint32_t *)(p + (y + k) * row);
            x = 0;
            if (k + 4 <= n) {
                for (; x + 4 <= cw; x += 4)
                    TURN(o + x * N + k, N, l + x, row / 4);
                for (; x < cw; x++) {
                    for (int j = 0; j < 4; j++)
                        l[x + j * (row / 4)] = o[x * N + k + j];
                }
            } else {
                for (; x < cw; x++)
                    l[x] = o[x * N + k];
            }
        }
    });
    each(cw, ^(int x, int n, uint8_t *t) {
        if (n < N) memset(t, 0, (size_t)ch * WIDE);
        for (int y = 0; y < ch; y++)
            memcpy(t + (size_t)y * WIDE, p + y * row + x * 4, n * 4);
        strip(t, ch, d, t + most, t + 2 * most);
        for (int y = 0; y < ch; y++)
            memcpy(p + y * row + x * 4, t + (size_t)y * WIDE, n * 4);
    });
}

// Red, green, blue, alpha from red, green, blue, alpha and one; the colors not multiplied by alpha
static void recolor(uint8_t *p, size_t row, int w, int h, const CGFloat *m) {
    float f[20];
    for (int i = 0; i < 20; i++)
        f[i] = m[i];
    BOOL everywhere = f[19] > 0;
    for (int y = 0; y < h; y++) {
        uint32_t was = 0, is = 0;
        BOOL known = NO;
        uint32_t *l = (uint32_t *)(p + y * row);
        for (int x = 0; x < w; x++) {
            uint32_t v = l[x];
            if (!v && !everywhere) continue;
            if (known && v == was) {
                l[x] = is;
                continue;
            }
            was = v;
            known = YES;
            float a = v >> 24,
                  c[4] = {a ? (v >> 16 & 255) / a : 0, a ? (v >> 8 & 255) / a : 0, a ? (v & 255) / a : 0, a / 255},
                  o[4];
            for (int i = 0; i < 4; i++) {
                const float *r = f + i * 5;
                o[i] = fminf(1, fmaxf(0, r[0] * c[0] + r[1] * c[1] + r[2] * c[2] + r[3] * c[3] + r[4]));
            }
            float s = o[3] * 255;
            l[x] = is = (uint32_t)(s + .5f) << 24 | (uint32_t)(o[0] * s + .5f) << 16 | (uint32_t)(o[1] * s + .5f) << 8 |
                        (uint32_t)(o[2] * s + .5f);
        }
    }
}

static char key;
static void (*old_begin)(id, SEL, id);
static void (*old_end)(id, SEL);

static void begin(id self, SEL s, id info) {
    CGStyleRef style = (CGStyleRef)getStyle(currentState(self));
    CGStyleType type = CGStyleGetType(style);
    if (type != kCGStyleGaussianBlur && type != kCGStyleColorMatrix) {
        old_begin(self, s, info);
        return;
    }
    // groups inside must not have it too
    CFRetain(style);
    old_begin(self, s, info);
    setStyle(currentState(self), NULL);
    id layer = top(self);
    if (layer) objc_setAssociatedObject(layer, &key, (id)style, OBJC_ASSOCIATION_RETAIN);
    CFRelease(style);
}

extern void SOWEndGroup(id context, id surface, void (^end)(void)); // painting.m

static void end(id self, SEL s) {
    id layer = top(self);
    CGStyleRef style = layer ? (CGStyleRef)objc_getAssociatedObject(layer, &key) : NULL;
    id surface = style ? layerSurface(layer) : nil;
    uint8_t *p = surface ? pixelBytes(surface) : NULL;
    if (p && rowBytes(surface) >= width(surface) * 4) {
        const void *d = CGStyleGetData(style);
        size_t row = rowBytes(surface);
        int w = (int)width(surface), h = (int)height(surface);
        if (CGStyleGetType(style) == kCGStyleGaussianBlur)
            SOWBlur(p, row, w, h, ((CGGaussianBlurStyle *)d)->radius);
        else
            recolor(p, row, w, h, ((CGColorMatrixStyle *)d)->matrix);
    }
    SOWEndGroup(self, layer ? layerSurface(layer) : nil, ^{ old_end(self, s); });
}

#define GL_PROJECTION 0x1701
#define GL_PROJECTION_MATRIX 0x0BA7
static void (*old_render)(id, SEL);

static void render(id self, SEL s) {
    static void (*get)(unsigned, double *), (*mode)(unsigned), (*load)(const double *);
    if (!get) {
        mode = dlsym(RTLD_DEFAULT, "glMatrixMode");
        load = dlsym(RTLD_DEFAULT, "glLoadMatrixd");
        get = dlsym(RTLD_DEFAULT, "glGetDoublev");
    }
    // Nothing there is sorted by depth, so flatter is harmless
    double m[16];
    if (get && mode && load) {
        get(GL_PROJECTION_MATRIX, m);
        if (fabs(m[10]) == 1) {
            m[10] /= 100000;
            mode(GL_PROJECTION);
            load(m);
        }
    }
    old_render(self, s);
}

__attribute__((constructor)) static void start(void) {
    Method m = class_getInstanceMethod(objc_getClass("CARenderer"), @selector(render));
    if (m) old_render = (void *)method_setImplementation(m, (IMP)render);

    struct {
        void *f;
        const char *name;
    } need[] = {{&currentState, "O2ContextCurrentGState"}, {&getStyle, "O2GStateGetStyle"},
                {&setStyle, "O2GStateSetStyle"},           {&layerSurface, "O2LayerGetSurface"},
                {&pixelBytes, "O2SurfaceGetPixelBytes"},   {&width, "O2SurfaceGetWidth"},
                {&height, "O2SurfaceGetHeight"},           {&rowBytes, "O2SurfaceGetBytesPerRow"}};

    for (int i = 0; i < 8; i++) {
        if (!(*(void **)need[i].f = dlsym(RTLD_DEFAULT, need[i].name))) {
            fprintf(stderr, "[compat] no filters: %s is missing\n", need[i].name);
            return;
        }
    }
    Class c = objc_getClass("O2Context_builtin");
    Method mb = class_getInstanceMethod(c, sel_getUid("beginTransparencyLayerWithInfo:")),
           me = class_getInstanceMethod(c, sel_getUid("endTransparencyLayer"));
    if (!mb || !me) return;
    old_begin = (void *)method_setImplementation(mb, (IMP)begin);
    old_end = (void *)method_setImplementation(me, (IMP)end);
}
