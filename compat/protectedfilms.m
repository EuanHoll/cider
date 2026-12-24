// Protected films (Netflix and the like). A Mac's protection, FairPlay, does not exist here, but Windows' own,
// PlayReady, does. Two parts, both in Safari's own process:
// 1. A script in each page (playready.js) offers PlayReady under its usual names and turns a page's requests into the
// shape that WebKit's code for FairPlay takes; media/keys.m
//    hands them to Windows. It adds no more than that: Safari still says that it is Safari, and what Windows refuses is refused.
// 2. The film's picture is a surface that only Windows can show. What comes here instead is a small transparent
// picture with four marked pixels (native/media/film.h):
//    where it would be drawn, Safari's picture gets a hole, and cider puts the film there (native/src/film.cpp).
#import "sow.h"
#import <IOSurface/IOSurface.h>
#import <OpenGL/gl.h>
#import <QuartzCore/QuartzCore.h>
#include <elfcalls.h>
#include "../native/gl/gl.h"
#include "../native/media/film.h"

__asm__(".section __TEXT,__const\n_sow_playready: .incbin \"playready.js\"\n.byte 0\n.text");
extern const char script[] __asm__("_sow_playready");
__asm__(".section __TEXT,__const\n_sow_filmlog: .incbin \"filmlog.js\"\n.byte 0\n.text");
extern const char filmlog[] __asm__("_sow_filmlog");

// ---- the script goes into every page ----
@protocol SOWScripts
- (id)initWithSource:(NSString *)s injectionTime:(NSInteger)t forMainFrameOnly:(BOOL)m;
- (void)addUserScript:(id)s;
@end
void sow_film_try(id controller, BOOL fresh); // useragent.m

static void add(id controller) {
    static id ours;
    if (!ours) {
        ours = [(id<SOWScripts>)[objc_getClass("WKUserScript") alloc] initWithSource:@(script)
                                                                       injectionTime:0
                                                                    forMainFrameOnly:NO];
    }
    static id log;
    if (!log && getenv("SOW_FILMLOG")) {
        log = [(id<SOWScripts>)[objc_getClass("WKUserScript") alloc] initWithSource:@(filmlog)
                                                                      injectionTime:0
                                                                   forMainFrameOnly:NO];
    }
    if (ours) [(id<SOWScripts>)controller addUserScript:ours];
    if (log) [(id<SOWScripts>)controller addUserScript:log];
}

static id (*old_init)(id, SEL);

static id began(id self, SEL s) {
    if ((self = old_init(self, s))) {
        add(self);
        sow_film_try(self, YES);
    }
    return self;
}

static void (*old_none)(id, SEL);

static void none(id self, SEL s) {
    old_none(self, s);
    add(self);
    sow_film_try(self, NO);
}

// ---- the hole ----

// The beginning of Darling's CARendererFrameState
extern const struct elf_calls *_elfcalls;

typedef struct {
    GLdouble projection[16];
    GLint viewport[4];
} Frame;

@interface CALayer (SOWContents)
- (id)_contentsForRendering:(CGRect *)r;
@end
static uint64_t (*gl_call)(uint64_t, const uint64_t *, uint64_t);
static Class host;

static const uint32_t *film(id c) {
    if (!c || CFGetTypeID((CFTypeRef)c) != IOSurfaceGetTypeID()) return NULL;
    IOSurfaceRef s = (IOSurfaceRef)c;
    if (IOSurfaceGetPixelFormat(s) != 'BGRA' || IOSurfaceGetWidth(s) < 16) return NULL;
    const uint32_t *p = IOSurfaceGetBaseAddress(s);
    return p && p[0] == FILM_PIXEL_0 && p[1] == FILM_PIXEL_1 ? p : NULL;
}

static BOOL hole(CALayer *l, const uint32_t *f, CGRect r, const GLdouble *m, const Frame *frame) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *lib = _elfcalls ? _elfcalls->dlopen("cider-gl") : NULL;
        if (lib) gl_call = _elfcalls->dlsym(lib, "gl_call");
    });
    if (!gl_call) return NO;
    double x0 = INFINITY, y0 = INFINITY, x1 = -INFINITY, y1 = -INFINITY;
    const GLdouble *p = frame->projection;
    const GLint *v = frame->viewport;
    for (int i = 0; i < 4; i++) {
        double x = i & 1 ? CGRectGetMaxX(r) : r.origin.x, y = i & 2 ? CGRectGetMaxY(r) : r.origin.y, a[4], b[4];
        for (int k = 0; k < 4; k++)
            a[k] = m[k] * x + m[4 + k] * y + m[12 + k];
        for (int k = 0; k < 4; k++)
            b[k] = p[k] * a[0] + p[4 + k] * a[1] + p[8 + k] * a[2] + p[12 + k] * a[3];
        if (b[3] <= 0) return NO;
        double X = v[0] + (b[0] / b[3] + 1) / 2 * v[2], Y = v[1] + (b[1] / b[3] + 1) / 2 * v[3];
        x0 = MIN(x0, X);
        x1 = MAX(x1, X);
        y0 = MIN(y0, Y);
        y1 = MAX(y1, Y);
    }
    long left = lround(x0), low = lround(y0), wide = lround(x1) - left, high = lround(y1) - low;
    GLint box[4], c[4] = {v[0], v[1], v[2], v[3]};
    if (wide < 1 || high < 1) return YES;
    GLboolean cut = glIsEnabled(GL_SCISSOR_TEST);
    glGetIntegerv(GL_SCISSOR_BOX, box);
    if (cut) {
        GLint X = MAX(c[0], box[0]), Y = MAX(c[1], box[1]);
        c[2] = MIN(c[0] + c[2], box[0] + box[2]) - X;
        c[3] = MIN(c[1] + c[3], box[1] + box[3]) - Y;
        c[0] = X;
        c[1] = Y;
    }
    long X = MAX(left, c[0]), Y = MAX(low, c[1]), W = MIN(left + wide, c[0] + c[2]) - X,
         H = MIN(low + high, c[1] + c[3]) - Y;
    if (W < 1 || H < 1) return YES;
    GLfloat was[4];
    glGetFloatv(GL_COLOR_CLEAR_VALUE, was);
    glEnable(GL_SCISSOR_TEST);
    glScissor(X, Y, W, H);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glClearColor(was[0], was[1], was[2], was[3]);
    glScissor(box[0], box[1], box[2], box[3]);
    if (!cut) glDisable(GL_SCISSOR_TEST);
    uint64_t a[10] = {f[2], f[3], left, low, wide, high, X, Y, W, H};
    gl_call(EGL_FILM, a, 10);
    return YES;
}

static void (*old_draw)(id, SEL, CALayer *, CGRect, CGFloat, BOOL, BOOL, const GLdouble *, Frame *, CFTimeInterval);

static void draw(id self, SEL s, CALayer *l, CGRect bounds, CGFloat opacity, BOOL flipped, BOOL animated,
                 const GLdouble *matrix, Frame *frame, CFTimeInterval now) {
    if ([l isKindOfClass:host]) {
        CGRect r = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
        const uint32_t *f = film([l _contentsForRendering:&r]);
        if (f && hole(l, f, r, matrix, frame)) return;
    }
    old_draw(self, s, l, bounds, opacity, flipped, animated, matrix, frame, now);
}

static void *swap(Class c, const char *name, void *by) {
    Method m = class_getInstanceMethod(c, sel_getUid(name));
    return m ? (void *)method_setImplementation(m, (IMP)by) : NULL;
}

__attribute__((constructor)) static void begin(void) {
    if (getenv("SOW_SERVICE")) return;
    Class c = objc_getClass("WKUserContentController");
    if (c && objc_getClass("WKUserScript")) {
        old_init = swap(c, "init", began);
        old_none = swap(c, "removeAllUserScripts", none);
    }
    if ((host = objc_getClass("CALayerHost"))) {
        old_draw = swap(objc_getClass("CARenderer"),
                        "_drawContentsOfLayer:bounds:opacity:flipped:hasAnimations:matrix:frame:atTime:", draw);
    }
}
