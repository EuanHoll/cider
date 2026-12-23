// CSS filters. WebKit sets a CoreGraphics style (blur, or a colour matrix for grayscale(), invert(), sepia() and the like) and draws the element as a
// group. Darling keeps the style but uses it for shadows only; here the finished group's pixels go through it before they are laid on the page.
// Also: layers turned in 3D were cut off, because the renderer's space is only one point deep to either side.
#import "sow.h"
#import <CoreGraphics/CoreGraphicsPrivate.h>
#include <dlfcn.h>

static void *(*currentState)(id); static CFTypeRef (*getStyle)(void *); static void (*setStyle)(void *, CFTypeRef);
static id (*layerSurface)(id); static uint8_t *(*pixelBytes)(id); static size_t (*width)(id), (*height)(id), (*rowBytes)(id);

static id top(id context) { NSArray *stack = nil; object_getInstanceVariable(context, "_layerStack", (void **)&stack); return stack.lastObject; }

// One pass of a box d pixels wide over n pixels, seen from `ahead` pixels further on; outside the line is transparent.
static void box(const uint8_t *in, uint8_t *out, size_t step, int n, int d, int ahead) {
    unsigned sum[4] = { d / 2, d / 2, d / 2, d / 2 };
    for (int i = 0; i < ahead && i < n; i++) for (int k = 0; k < 4; k++) sum[k] += in[i * step + k];
    for (int i = 0; i < n; i++) {
        int next = i + ahead, last = next - d; for (int k = 0; k < 4; k++) { if (next < n) sum[k] += in[next * step + k]; if (last >= 0 && last < n) sum[k] -= in[last * step + k]; out[i * 4 + k] = sum[k] / d; }
    }
}
// Three boxes after each other come close to a Gaussian (the filter effects specification describes this way).
static void line(uint8_t *p, size_t step, int n, int d, uint8_t *a, uint8_t *b) {
    int half = d / 2; if (d & 1) { box(p, a, step, n, d, half); box(a, b, 4, n, d, half); box(b, a, 4, n, d, half); }
    else { box(p, a, step, n, d, half); box(a, b, 4, n, d, half - 1); box(b, a, 4, n, d + 1, half); }
    for (int i = 0; i < n; i++) memcpy(p + i * step, a + i * 4, 4);
}
static void blur(uint8_t *p, size_t row, int w, int h, CGFloat radius) {
    int d = (int)(radius + .5); if (d < 2) return; int x0 = w, x1 = -1, y0 = h, y1 = -1;  // only where something is drawn
    for (int y = 0; y < h; y++) { const uint32_t *l = (uint32_t *)(p + y * row); int a = 0, b = w - 1; while (a < w && !l[a]) a++; if (a == w) continue; while (!l[b]) b--; x0 = MIN(x0, a); x1 = MAX(x1, b); if (y0 == h) y0 = y; y1 = y; }
    if (x1 < 0) return; int reach = d * 3 / 2 + 2; x0 = MAX(0, x0 - reach); y0 = MAX(0, y0 - reach); x1 = MIN(w - 1, x1 + reach); y1 = MIN(h - 1, y1 + reach); int cw = x1 - x0 + 1, ch = y1 - y0 + 1; p += y0 * row + x0 * 4;
    void (^each)(int, void (^)(size_t, uint8_t *, uint8_t *)) = ^(int n, void (^f)(size_t, uint8_t *, uint8_t *)) {
        dispatch_apply((n + 63) / 64, dispatch_get_global_queue(0, 0), ^(size_t g) { uint8_t *a = malloc(8 * (size_t)MAX(cw, ch)); if (!a) return; for (size_t i = g * 64; i < MIN(g * 64 + 64, (size_t)n); i++) f(i, a, a + 4 * (size_t)MAX(cw, ch)); free(a); });
    };
    each(ch, ^(size_t y, uint8_t *a, uint8_t *b) { line(p + y * row, 4, cw, d, a, b); }); each(cw, ^(size_t x, uint8_t *a, uint8_t *b) { line(p + x * 4, row, ch, d, a, b); });
}
static void recolor(uint8_t *p, size_t row, int w, int h, const CGFloat *m) {  // red, green, blue, alpha from red, green, blue, alpha and one; the colors not multiplied by alpha
    float f[20]; for (int i = 0; i < 20; i++) f[i] = m[i]; BOOL everywhere = f[19] > 0;
    for (int y = 0; y < h; y++) {
        uint32_t was = 0, is = 0; BOOL known = NO; uint32_t *l = (uint32_t *)(p + y * row);
        for (int x = 0; x < w; x++) {
            uint32_t v = l[x]; if (!v && !everywhere) continue; if (known && v == was) { l[x] = is; continue; } was = v; known = YES;
            float a = v >> 24, c[4] = { a ? (v >> 16 & 255) / a : 0, a ? (v >> 8 & 255) / a : 0, a ? (v & 255) / a : 0, a / 255 }, o[4]; for (int i = 0; i < 4; i++) { const float *r = f + i * 5; o[i] = fminf(1, fmaxf(0, r[0] * c[0] + r[1] * c[1] + r[2] * c[2] + r[3] * c[3] + r[4])); }
            float s = o[3] * 255; l[x] = is = (uint32_t)(s + .5f) << 24 | (uint32_t)(o[0] * s + .5f) << 16 | (uint32_t)(o[1] * s + .5f) << 8 | (uint32_t)(o[2] * s + .5f);
        }
    }
}

static char key;
static void (*old_begin)(id, SEL, id); static void (*old_end)(id, SEL);
static void begin(id self, SEL s, id info) {
    CGStyleRef style = (CGStyleRef)getStyle(currentState(self)); CGStyleType type = CGStyleGetType(style); if (type != kCGStyleGaussianBlur && type != kCGStyleColorMatrix) { old_begin(self, s, info); return; }
    CFRetain(style); old_begin(self, s, info); setStyle(currentState(self), NULL); id layer = top(self); if (layer) objc_setAssociatedObject(layer, &key, (id)style, OBJC_ASSOCIATION_RETAIN); CFRelease(style);  // groups inside must not have it too
}
static void end(id self, SEL s) {
    id layer = top(self); CGStyleRef style = layer ? (CGStyleRef)objc_getAssociatedObject(layer, &key) : NULL; id surface = style ? layerSurface(layer) : nil; uint8_t *p = surface ? pixelBytes(surface) : NULL;
    if (p && rowBytes(surface) >= width(surface) * 4) {
        const void *d = CGStyleGetData(style); size_t row = rowBytes(surface); int w = (int)width(surface), h = (int)height(surface);
        if (CGStyleGetType(style) == kCGStyleGaussianBlur) blur(p, row, w, h, ((CGGaussianBlurStyle *)d)->radius); else recolor(p, row, w, h, ((CGColorMatrixStyle *)d)->matrix);
    }
    old_end(self, s);
}

#define GL_PROJECTION 0x1701
#define GL_PROJECTION_MATRIX 0x0BA7
static void (*old_render)(id, SEL);
static void render(id self, SEL s) {
    static void (*get)(unsigned, double *), (*mode)(unsigned), (*load)(const double *); if (!get) { mode = dlsym(RTLD_DEFAULT, "glMatrixMode"); load = dlsym(RTLD_DEFAULT, "glLoadMatrixd"); get = dlsym(RTLD_DEFAULT, "glGetDoublev"); }
    double m[16]; if (get && mode && load) { get(GL_PROJECTION_MATRIX, m); if (fabs(m[10]) == 1) { m[10] /= 100000; mode(GL_PROJECTION); load(m); } }  // nothing there is sorted by depth, so flatter is harmless
    old_render(self, s);
}
__attribute__((constructor)) static void start(void) {
    Method m = class_getInstanceMethod(objc_getClass("CARenderer"), @selector(render)); if (m) old_render = (void *)method_setImplementation(m, (IMP)render);
    struct { void *f; const char *name; } need[] = { { &currentState, "O2ContextCurrentGState" }, { &getStyle, "O2GStateGetStyle" }, { &setStyle, "O2GStateSetStyle" }, { &layerSurface, "O2LayerGetSurface" }, { &pixelBytes, "O2SurfaceGetPixelBytes" }, { &width, "O2SurfaceGetWidth" }, { &height, "O2SurfaceGetHeight" }, { &rowBytes, "O2SurfaceGetBytesPerRow" } };
    for (int i = 0; i < 8; i++) if (!(*(void **)need[i].f = dlsym(RTLD_DEFAULT, need[i].name))) { fprintf(stderr, "[compat] no filters: %s is missing\n", need[i].name); return; }
    Class c = objc_getClass("O2Context_builtin"); Method mb = class_getInstanceMethod(c, sel_getUid("beginTransparencyLayerWithInfo:")), me = class_getInstanceMethod(c, sel_getUid("endTransparencyLayer")); if (!mb || !me) return;
    old_begin = (void *)method_setImplementation(mb, (IMP)begin); old_end = (void *)method_setImplementation(me, (IMP)end);
}
