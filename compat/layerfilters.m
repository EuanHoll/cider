// Filters on layers. WebKit gives an element of its own layer (animated, or will-change) its CSS filters as
// CAFilters, and backdrop-filter as a CABackdropLayer with such filters; Darling's renderer keeps both without
// drawing them. Here a layer with filters is drawn into a picture of its own, or what lies behind a backdrop is
// copied, and that goes through the filters on the graphics card.
#import "sow.h"
#import <QuartzCore/CALayer.h>
#import <QuartzCore/CAAnimation.h>
#include <dlfcn.h>

typedef unsigned GLenum, GLuint;
typedef int GLint;
typedef float GLfloat;
typedef unsigned char GLboolean;
// clang-format off
#define GL_FUNCTIONS(F) \
    F(void, glGetIntegerv, (GLenum, GLint *)) \
    F(void, glGetFloatv, (GLenum, GLfloat *)) \
    F(void, glGetDoublev, (GLenum, double *)) \
    F(void, glEnable, (GLenum)) \
    F(void, glDisable, (GLenum)) \
    F(void, glPushAttrib, (GLuint)) \
    F(void, glPopAttrib, (void)) \
    F( void, glPushClientAttrib, (GLuint)) \
    F(void, glPopClientAttrib, (void)) \
    F(void, glEnableClientState, (GLenum)) \
    F(void, glLoadMatrixd, (const double *)) \
    F(void, glVertexPointer, (GLint, GLenum, GLint, const void *)) \
    F(void, glDrawArrays, (GLenum, GLint, GLint)) \
    F(void, glBlendFunc, (GLenum, GLenum)) \
    F( void, glViewport, (GLint, GLint, GLint, GLint)) \
    F(void, glClearColor, (GLfloat, GLfloat, GLfloat, GLfloat)) \
    F(void, glClear, (GLuint)) \
    F(void, glGenTextures, (GLint, GLuint *)) \
    F(void, glDeleteTextures, (GLint, const GLuint *)) \
    F(void, glBindTexture, (GLenum, GLuint)) \
    F( void, glTexImage2D, (GLenum, GLint, GLint, GLint, GLint, GLint, GLenum, GLenum, const void *)) \
    F(void, glTexParameteri, (GLenum, GLenum, GLint)) \
    F(void, glCopyTexImage2D, (GLenum, GLint, GLenum, GLint, GLint, GLint, GLint, GLint)) \
    F( void, glGenFramebuffers, (GLint, GLuint *)) \
    F(void, glDeleteFramebuffers, (GLint, const GLuint *)) \
    F(void, glBindFramebuffer, (GLenum, GLuint)) \
    F(void, glFramebufferTexture2D, (GLenum, GLenum, GLenum, GLuint, GLint)) \
    F(GLenum, glCheckFramebufferStatus, (GLenum)) \
    F(GLuint, glCreateShader, (GLenum)) \
    F( void, glShaderSource, (GLuint, GLint, const char **, const GLint *)) \
    F(void, glCompileShader, (GLuint)) \
    F(GLuint, glCreateProgram, (void)) \
    F(void, glAttachShader, (GLuint, GLuint)) \
    F(void, glDeleteShader, (GLuint)) \
    F(void, glLinkProgram, (GLuint)) \
    F(void, glGetProgramiv, (GLuint, GLenum, GLint *)) \
    F(void, glUseProgram, (GLuint)) \
    F(void, glActiveTexture, (GLenum)) \
    F( GLint, glGetUniformLocation, (GLuint, const char *)) \
    F(void, glUniform1i, (GLint, GLint)) \
    F(void, glUniform4f, (GLint, GLfloat, GLfloat, GLfloat, GLfloat)) \
    F(void, glUniform4fv, (GLint, GLint, const GLfloat *)) \
    F(void, glUniformMatrix4fv, (GLint, GLint, GLboolean, const GLfloat *)) \
    F(void, glScissor, (GLint, GLint, GLint, GLint)) \
    F( void, glCopyTexSubImage2D, (GLenum, GLint, GLint, GLint, GLint, GLint, GLint, GLint)) \
    F(void, glColorMask, (GLboolean, GLboolean, GLboolean, GLboolean))
// clang-format on
#define DECLARE(result, name, args) static result(*name) args;
GL_FUNCTIONS(DECLARE)
static void *(*current)(void);

static BOOL ready(void) {
    static int state;
    if (state) return state > 0;
    state = 1;
#define LOOK(result, name, args)                                                  \
    if (!(*(void **)&name = dlsym(RTLD_DEFAULT, #name))) {                        \
        state = -1;                                                               \
        fprintf(stderr, "[compat] no filters on layers: %s is missing\n", #name); \
    }
    GL_FUNCTIONS(LOOK) if (!(current = dlsym(RTLD_DEFAULT, "CGLGetCurrentContext"))) state = -1;
    return state > 0;
}

// mode 0: one direction of a Gaussian; 1: colours through a matrix; 2: onto the page, inside rounded corners
static const char *const vertices =
    "#version 120\nvarying vec2 at; uniform int mode;\nvoid main() { at = gl_Vertex.xy; if (mode == 2) { gl_ClipVertex "
    "= gl_ModelViewMatrix * gl_Vertex; gl_Position = ftransform(); } else gl_Position = vec4(gl_Vertex.xy * 2.0 - 1.0, "
    "0.0, 1.0); }\n";
static const char *const fragments =
    "#version 120\nvarying vec2 at; uniform int mode; uniform sampler2D picture; uniform vec4 p, box, round, move; "
    "uniform mat4 m; uniform vec4 add;\n"
    "void main() {\n"
    "  if (mode == 0) {\n" // p: step x, step y, sigma, samples
    "    vec4 sum = texture2D(picture, at); float all = 1.0;\n"
    "    for (float i = 1.0; i <= p.w; i += 2.0) { float a = exp(-0.5 * i * i / (p.z * p.z)), b = exp(-0.5 * (i + 1.0) "
    "* (i + 1.0) / (p.z * p.z)), w = a + b; vec2 d = p.xy * (i + b / w); sum += w * (texture2D(picture, at + d) + "
    "texture2D(picture, at - d)); all += 2.0 * w; }\n"
    "    gl_FragColor = sum / all;\n"
    "  } else if (mode == 1) {\n"
    "    vec4 c = texture2D(picture, at); if (c.a > 0.0) c.rgb /= c.a; c = clamp(m * c + add, 0.0, 1.0); gl_FragColor "
    "= vec4(c.rgb * c.a, c.a);\n"

    // p: 1 / size of the picture, opacity, pixels in a point; box: size, extent and exponent of the corners
    "  } else {\n"
    "    float cover = 1.0; if (box.z > 0.0) { vec2 e = min(at, box.xy - at); bool r = at.x > box.x * 0.5, t = at.y > "
    "box.y * 0.5; float k = t ? (r ? round.w : round.z) : (r ? round.y : round.x);\n"
    "      if (k > 0.5 && e.x < box.z && e.y < box.z) { vec2 u = (vec2(box.z) - e) / box.z; cover = clamp(0.5 - "
    "(pow(pow(u.x, box.w) + pow(u.y, box.w), 1.0 / box.w) - 1.0) * box.z * p.w, 0.0, 1.0); } }\n"
    "    gl_FragColor = texture2D(picture, (gl_FragCoord.xy - move.xy) * p.xy) * cover * p.z;\n"
    "  }\n}\n";

typedef struct {
    GLuint texture, target;
    int w, h;
} Picture;

enum { MODE, PICTURE, P, BOX, ROUND, MOVE, M, ADD, UNIFORMS };

// What belongs to one renderer, that is to one OpenGL context. Pictures are kept: making and deleting them for each
// frame took most of the time on youtube.com.
@interface SOWTools : NSObject {
@public
    GLuint program;
    GLint at[UNIFORMS];
    BOOL tried;

    struct {
        Picture p;
        unsigned last;
        BOOL out;
    } kept[48];

    int count;
    unsigned frame;
}
@end

@implementation SOWTools
@end
static __thread SOWTools *tools;

static BOOL use(int mode) {
    if (!tools->tried) {
        tools->tried = YES;
        GLuint program = tools->program = glCreateProgram();
        const char *source[2] = {vertices, fragments};
        const GLenum kind[2] = {0x8B31, 0x8B30};
        GLint ok = 0;
        for (int i = 0; i < 2; i++) {
            GLuint s = glCreateShader(kind[i]);
            glShaderSource(s, 1, &source[i], NULL);
            glCompileShader(s);
            glAttachShader(program, s);
            glDeleteShader(s);
        }
        glLinkProgram(program);
        glGetProgramiv(program, 0x8B82, &ok);
        if (!ok) {
            tools->program = 0;
            fprintf(stderr, "[compat] no filters on layers: the shader does not compile\n");
        }
        // Asking later would make the driver wait each time
        static const char *const names[UNIFORMS] = {"mode", "picture", "p", "box", "round", "move", "m", "add"};
        for (int i = 0; ok && i < UNIFORMS; i++)
            tools->at[i] = glGetUniformLocation(program, names[i]);
    }
    if (!tools->program) return NO;
    glUseProgram(tools->program);
    glUniform1i(tools->at[MODE], mode);
    glUniform1i(tools->at[PICTURE], 0);
    return YES;
}

static void set(int which, float a, float b, float c, float d) { glUniform4f(tools->at[which], a, b, c, d); }

// drawn into from now on; what is in it does not matter
static Picture picture(int w, int h) {
    w = MAX(w, 1);
    h = MAX(h, 1);
    for (int i = 0; i < tools->count; i++) {
        if (!tools->kept[i].out && tools->kept[i].p.w == w && tools->kept[i].p.h == h) {
            tools->kept[i].out = YES;
            tools->kept[i].last = tools->frame;
            glBindFramebuffer(0x8D40, tools->kept[i].p.target);
            glViewport(0, 0, w, h);
            return tools->kept[i].p;
        }
    }
    Picture p = {0, 0, w, h};
    glGenTextures(1, &p.texture);
    glBindTexture(0x0DE1, p.texture);
    glTexImage2D(0x0DE1, 0, 0x8058, p.w, p.h, 0, 0x1908, 0x1401, NULL);
    glTexParameteri(0x0DE1, 0x2801, 0x2601);
    glTexParameteri(0x0DE1, 0x2800, 0x2601);
    glTexParameteri(0x0DE1, 0x2802, 0x812F);
    glTexParameteri(0x0DE1, 0x2803, 0x812F);
    glGenFramebuffers(1, &p.target);
    glBindFramebuffer(0x8D40, p.target);
    glFramebufferTexture2D(0x8D40, 0x8CE0, 0x0DE1, p.texture, 0);
    glViewport(0, 0, p.w, p.h);
    if (tools->count < 48) {
        int i = tools->count++;
        tools->kept[i].p = p;
        tools->kept[i].out = YES;
        tools->kept[i].last = tools->frame;
    }
    return p;
}

static void discard(Picture p) {
    glDeleteFramebuffers(1, &p.target);
    glDeleteTextures(1, &p.texture);
}

static void drop(Picture p) {
    for (int i = 0; i < tools->count; i++) {
        if (tools->kept[i].p.target == p.target) {
            tools->kept[i].out = NO;
            return;
        }
    }
    discard(p);
}

static void tidy(void) {
    for (int i = 0; i < tools->count;) {
        if (tools->frame - tools->kept[i].last > 60) {
            discard(tools->kept[i].p);
            tools->kept[i] = tools->kept[--tools->count];
        } else {
            i++;
        }
    }
}

static const GLfloat unit[8] = {0, 0, 1, 0, 0, 1, 1, 1};

static void quad(const GLfloat *v) {
    glVertexPointer(2, 0x1406, 0, v);
    glDrawArrays(5, 0, 4);
}

static Picture through(Picture p, Picture next) {
    glBindTexture(0x0DE1, p.texture);
    quad(unit);
    drop(p);
    return next;
}

// Wide ones on a smaller copy: nobody sees the difference
static Picture blurred(Picture p, float sigma) {
    int w = p.w, h = p.h;
    while (sigma > 4 && w > 8 && h > 8) {
        w = (w + 1) / 2;
        h = (h + 1) / 2;
        Picture half = picture(w, h);
        use(0);
        set(P, 0, 0, 1, 0);
        p = through(p, half);
        sigma /= 2;
    }
    if (sigma < .1f) return p;
    float n = ceilf(3 * sigma);
    for (int i = 0; i < 2; i++) {
        Picture next = picture(w, h);
        use(0);
        set(P, i ? 0 : 1.f / w, i ? 1.f / h : 0, sigma, n);
        p = through(p, next);
    }
    return p;
}

// Rows for red, green, blue, alpha; each: red, green, blue, alpha, one
static Picture recolored(Picture p, const float m[20]) {
    Picture next = picture(p.w, p.h);
    use(1);
    GLfloat t[16];
    for (int r = 0; r < 4; r++) {
        for (int c = 0; c < 4; c++)
            t[c * 4 + r] = m[r * 5 + c];
    }
    glUniformMatrix4fv(tools->at[M], 1, 0, t);
    set(ADD, m[4], m[9], m[14], m[19]);
    return through(p, next);
}

@interface NSObject (SOWFilter)
- (NSString *)type;
- (BOOL)isEnabled;
- (NSArray *)presentationModifiers;
@end

static double amount(id f, NSString *key, double none) {
    id v = [f valueForKey:key];
    return [v isKindOfClass:NSNumber.class] ? [v doubleValue] : none;
}

// Of a filter that changes colours; the numbers are those of the filter effects specification
static BOOL matrix(id f, float m[20]) {
    NSString *t = [f type];
    memset(m, 0, 20 * sizeof *m);
    m[18] = 1;
    double a = amount(f, @"inputAmount", 1);
    if ([t isEqual:@"colorMatrix"]) {
        NSValue *v = [f valueForKey:@"inputColorMatrix"];
        NSUInteger n = 0;
        if (![v isKindOfClass:NSValue.class]) return NO;
        NSGetSizeAndAlignment(v.objCType, &n, NULL);
        if (n != 20 * sizeof *m) return NO;
        [v getValue:m];
        return YES;
    }
    if ([t isEqual:@"colorSaturate"] || [t isEqual:@"colorMonochrome"]) {
        double s = [t isEqual:@"colorSaturate"] ? a : 1 - a, l[3] = {.213, .715, .072};
        for (int r = 0; r < 3; r++) {
            for (int c = 0; c < 3; c++)
                m[r * 5 + c] = l[c] * (1 - s) + (r == c ? s : 0);
        }
        return YES;
    }
    if ([t isEqual:@"colorHueRotate"]) {
        double x = amount(f, @"inputAngle", 0), c = cos(x), s = sin(x);
        const double k[3][9] = {{.213, .715, .072, .213, .715, .072, .213, .715, .072},
                                {.787, -.715, -.072, -.213, .285, -.072, -.213, -.715, .928},
                                {-.213, -.715, .928, .143, .140, -.283, -.787, .715, .072}};
        for (int i = 0; i < 9; i++)
            m[i / 3 * 5 + i % 3] = k[0][i] + c * k[1][i] + s * k[2][i];
        return YES;
    }
    if ([t isEqual:@"colorInvert"]) {
        for (int i = 0; i < 3; i++)
            m[i * 6] = -1, m[i * 5 + 4] = 1;
        return YES;
    }
    if ([t isEqual:@"colorBrightness"]) {
        for (int i = 0; i < 3; i++)
            m[i * 6] = 1, m[i * 5 + 4] = a;
        return YES;
    }
    if ([t isEqual:@"colorContrast"]) {
        for (int i = 0; i < 3; i++)
            m[i * 6] = a, m[i * 5 + 4] = .5 - a / 2;
        return YES;
    }
    return NO;
}

extern id SOWAnimated(CALayer *layer, NSString *path, id value, CFTimeInterval now); // animations.m

// WebKit animates "filters.<name>.<input>"
static id moved(CALayer *layer, id filter, CFTimeInterval now) {
    if (!layer.animationKeys.count && ![(id)layer presentationModifiers].count) return filter;
    for (NSString *input in @[ @"inputRadius", @"inputAmount", @"inputAngle", @"inputColorMatrix" ]) {
        id was = [filter valueForKey:input],
           is = SOWAnimated(layer, [NSString stringWithFormat:@"filters.%@.%@", [filter valueForKey:@"name"], input],
                            was, now);
        if (is != was) {
            filter = [[filter copy] autorelease];
            [filter setValue:is forKey:input];
        }
    }
    return filter;
}

static Picture filtered(Picture p, CALayer *layer, double scale, CFTimeInterval now) {
    for (id g in layer.filters) {
        if (![g respondsToSelector:@selector(isEnabled)] || ![g isEnabled]) continue;
        id f = moved(layer, g, now);
        float m[20];
        if ([[f type] isEqual:@"gaussianBlur"]) {
            double r = amount(f, @"inputRadius", 0) * scale;
            if (r > 0 && isfinite(r)) p = blurred(p, MIN(r, 400));
        } else if (matrix(f, m)) {
            p = recolored(p, m);
        }
    }
    return p;
}

// These two as in Darling's CARenderer.m
typedef struct {
    double projection[16];
    GLint viewport[4];
    double loaded[16];
    BOOL valid;
} Frame;

typedef struct {
    BOOL scissor;
    GLint box[4], planes, most;
} Clip;

static double pixels(const double *m, const Frame *f) {
    double x = hypot(m[0], m[1]) * fabs(f->projection[0]) * f->viewport[2] / 2,
           y = hypot(m[4], m[5]) * fabs(f->projection[5]) * f->viewport[3] / 2;
    return x > 0 && y > 0 && isfinite(x + y) ? (x + y) / 2 : 1;
}

// What is drawn into, and where its lower left corner is on the page
typedef struct {
    GLuint target;
    int x, y, w, h;
} Place;

static __thread Place here;
static __thread GLuint page;

// Enabled things, viewport, colours and blending, scissor. What is bound is not asked for: that makes the driver wait
static void enter(void) {
    glPushAttrib(0x2000 | 0x800 | 0x4000 | 0x80000);
    glPushClientAttrib(2);
}

static void go(Place p) {
    here = p;
    glBindFramebuffer(0x8D40, p.target);
}

static void leave(void) {
    glPopClientAttrib();
    glPopAttrib();
    glUseProgram(0);
    glBindTexture(0x0DE1, 0);
}

// state for going through filters
static void plain(void) {
    // scissor, stencil, depth, alpha test, blending
    const GLenum off[] = {0x0C11, 0x0B90, 0x0B71, 0x0BC0, 0x0BE2};
    for (int i = 0; i < 5; i++)
        glDisable(off[i]);
    for (int i = 0; i < 6; i++)
        glDisable(0x3000 + i);
    glColorMask(1, 1, 1, 1);
    glEnableClientState(0x8074);
}

static void clear(void) {
    glClearColor(0, 0, 0, 0);
    glClear(0x4000);
    glClearColor(0, 0, 0, 0);
}

// `p`, a picture of `whole` (perhaps a smaller one), whose corner is at x, y of what is drawn into, over (0, 0, size)
// of `m`, inside the round corners of a layer.
static void put(Picture p, Place whole, int x, int y, Frame *f, const double *m, CGSize size, double opacity,
                CALayer *corners) {
    if (!use(2)) return;
    glEnable(0x0BE2);
    glBlendFunc(1, 0x0303);
    glBindTexture(0x0DE1, p.texture);
    glLoadMatrixd(m);
    f->valid = NO;
    double r = 0;
    BOOL smooth = NO;
    // As in Darling's CARenderer.m
    if (corners.cornerRadius > 0 && corners.maskedCorners) {
        smooth = [corners.cornerCurve isEqualToString:kCACornerCurveContinuous];
        r = MIN(corners.cornerRadius, MIN(size.width, size.height) / 2) * (smooth ? 1.5286 : 1);
    }
    set(P, 1.f / whole.w, 1.f / whole.h, opacity, pixels(m, f));
    set(MOVE, x, y, 0, 0);
    set(BOX, size.width, size.height, r, smooth ? 3.5 : 2);
    if (r) {
        CACornerMask c = corners.maskedCorners;
        set(ROUND, c & 1, (c & 2) != 0, (c & 4) != 0, (c & 8) != 0);
    }
    const GLfloat v[8] = {0, 0, size.width, 0, 0, size.height, size.width, size.height};
    quad(v);
}

// The same over the whole view, in the units of the projection
static void putAll(Picture p, Place r, int x, int y, Frame *f) {
    double same[16];
    for (int i = 0; i < 16; i++)
        same[i] = i % 5 ? 0 : 1;
    double sx = f->projection[0], sy = f->projection[5];
    same[0] = 2 / sx / f->viewport[2];
    same[5] = 2 / sy / f->viewport[3];
    same[12] = (-1 - f->projection[12]) / sx;
    same[13] = (-1 - f->projection[13]) / sy;
    put(p, r, x, y, f, same, CGSizeMake(f->viewport[2], f->viewport[3]), 1, nil);
}

// How far, in pixels, filters move colour
static double reach(CALayer *l, double scale) {
    double r = 0;
    for (id f in l.filters) {
        if ([f respondsToSelector:@selector(type)] && [[f type] isEqual:@"gaussianBlur"]) {
            double a = amount(f, @"inputRadius", 0);
            r += l.animationKeys.count || [(id)l presentationModifiers].count ? MAX(a, 100) : a;
        }
    }
    if (l.shadowOpacity > 0) r += l.shadowRadius + MAX(fabs(l.shadowOffset.width), fabs(l.shadowOffset.height));
    return ceil(3 * r * scale) + 2;
}

// The part of a target of w * h that matters for `box`, with `more` pixels around it
static Place part(double x0, double y0, double x1, double y1, double more) {
    Place r;
    r.x = MAX(0, floor(x0 - more));
    r.y = MAX(0, floor(y0 - more));
    r.w = MIN(here.w, ceil(x1 + more)) - r.x;
    r.h = MIN(here.h, ceil(y1 + more)) - r.y;
    r.target = 0;
    return r;
}

// drop-shadow of an element with a layer of its own; Safari's own window parts have theirs from controls.m
static BOOL shaded(CALayer *l) { return l.shadowOpacity > 0 && [l valueForKey:@"WKRemoteLayerTreeNode"]; }

// Where the layers in `l` are: Darling's -_renderLayer: works this out for itself only.
static void moveBy(double m[16], double x, double y) {
    for (int i = 0; i < 4; i++)
        m[12 + i] += m[i] * x + m[4 + i] * y;
}

static BOOL within(CALayer *l, CFTimeInterval now, const double *parent, double m[16]) {
    CGRect b = l.bounds;
    CGPoint p = l.position, a = l.anchorPoint;
    CATransform3D t =
        [SOWAnimated(l, @"transform", [NSValue valueWithCATransform3D:l.transform], now) CATransform3DValue];
    double was[16];
    memcpy(was, parent, sizeof was);
    moveBy(was, p.x, p.y);
    const CGFloat *k = &t.m11;
    for (int c = 0; c < 4; c++) {
        for (int r = 0; r < 4; r++) {
            m[c * 4 + r] = 0;
            for (int i = 0; i < 4; i++)
                m[c * 4 + r] += was[i * 4 + r] * k[c * 4 + i];
        }
    }
    moveBy(m, -b.size.width * a.x, -b.size.height * a.y);
    if (l.geometryFlipped) {
        moveBy(m, 0, b.size.height);
        for (int i = 4; i < 8; i++)
            m[i] = -m[i];
    }
    moveBy(m, -b.origin.x, -b.origin.y);
    return l.geometryFlipped;
}

// Nobody else asks a mask, nor what is in it: the soft edge of a long address was a gradient that never came
static void drawn(CALayer *l) {
    [l displayIfNeeded];
    for (CALayer *s in l.sublayers)
        drawn(s);
}

static __thread CALayer *inside; // the layer whose filters are being taken care of
static void (*old_layer)(id, SEL, CALayer *, CFTimeInterval, CGFloat, BOOL, const double *, Frame *, Clip *);

static void layer(id self, SEL s, CALayer *l, CFTimeInterval now, CGFloat opacity, BOOL flipped, const double *parent,
                  Frame *f, Clip *clip) {
    CALayer *mask = l == inside ? nil : l.mask; // of `mask`, only how opaque it is counts
    if (l == inside || (!mask && !l.filters.count && !shaded(l)) || !tools || l.hidden || opacity <= 0 ||
        l.opacity <= 0 || (!mask && [l isKindOfClass:objc_getClass("CABackdropLayer")]) || !use(1)) {
        old_layer(self, s, l, now, opacity, flipped, parent, f, clip);
        return;
    }
    glUseProgram(0);
    double scale = pixels(parent, f);
    Place outer = here, r = clip->scissor ? part(clip->box[0], clip->box[1], clip->box[0] + clip->box[2],
                                                 clip->box[1] + clip->box[3], reach(l, scale))
                                          : part(0, 0, here.w, here.h, 0);
    if (r.w <= 0 || r.h <= 0) return;
    double m[16];
    BOOL turned = mask && within(l, now, parent, m) != flipped;
    // A mask has no layer above it, so a shape doesn't know that it is upside down
    if (mask) drawn(mask);
    if ([mask isKindOfClass:objc_getClass("CAShapeLayer")]) turned = mask.contentsAreFlipped;
    enter();
    Picture p = picture(r.w, r.h);
    r.target = p.target;
    r.x += outer.x;
    r.y += outer.y;
    int x = r.x - outer.x, y = r.y - outer.y;
    here = r;
    Frame g = *f;
    g.viewport[0] -= x;
    g.viewport[1] -= y;
    glViewport(g.viewport[0], g.viewport[1], g.viewport[2], g.viewport[3]);
    glDisable(0x0C11);
    clear();
    glEnable(0x0C11);
    glScissor(0, 0, r.w, r.h);
    Clip all = *clip;
    all.scissor = YES;
    all.box[0] = all.box[1] = 0;
    all.box[2] = r.w;
    all.box[3] = r.h;
    CALayer *was = inside;
    inside = l;
    g.valid = NO;
    old_layer(self, s, l, now, opacity, flipped, parent, &g, &all);
    f->valid = NO;
    Picture seen = {0};
    if (mask) {
        seen = picture(r.w, r.h);
        here.target = seen.target;
        glViewport(g.viewport[0], g.viewport[1], g.viewport[2], g.viewport[3]);
        glDisable(0x0C11);
        clear();
        glEnable(0x0C11);
        glScissor(0, 0, r.w, r.h);
        glEnableClientState(0x8074);
        g.valid = NO;
        inside = nil;
        layer(self, s, mask, now, 1, turned, m, &g, &all);
    }
    inside = was;
    glPushAttrib(0x2000 | 0x800 | 0x4000 | 0x80000);
    plain();
    if (![l isKindOfClass:objc_getClass("CABackdropLayer")]) p = filtered(p, l, scale, now);
    if (mask) {
        if (p.w != r.w || p.h != r.h) {
            Picture large = picture(r.w, r.h);
            use(0);
            set(P, 0, 0, 1, 0);
            p = through(p, large);
        }
        glBindFramebuffer(0x8D40, p.target);
        glViewport(0, 0, p.w, p.h);
        use(0);
        set(P, 0, 0, 1, 0);
        glEnable(0x0BE2);
        glBlendFunc(0, 0x0302);
        glBindTexture(0x0DE1, seen.texture);
        quad(unit);
        glDisable(0x0BE2);
        drop(seen);
    }
    Picture under = {0};
    double dx = 0, dy = 0;
    if (shaded(l)) {
        CGColorRef color = l.shadowColor;
        size_t n = color ? CGColorGetNumberOfComponents(color) : 0;
        const CGFloat *c = n ? CGColorGetComponents(color) : NULL;
        CGSize o = l.shadowOffset;
        float t[20] = {0};
        t[18] = l.shadowOpacity * (n ? c[n - 1] : 1);
        for (int i = 0; i < 3; i++)
            t[i * 5 + 4] = n > 3 ? c[i] : n > 1 ? c[0] : 0;
        under = picture(r.w, r.h);
        use(0);
        set(P, 0, 0, 1, 0);
        glBindTexture(0x0DE1, p.texture);
        quad(unit);
        under = blurred(recolored(under, t), MIN(l.shadowRadius * scale, 400));
        dx = (parent[0] * o.width + parent[4] * o.height) * f->projection[0] * f->viewport[2] / 2;
        dy = (parent[1] * o.width + parent[5] * o.height) * f->projection[5] * f->viewport[3] / 2;
    }
    glPopAttrib();
    go(outer);
    glViewport(f->viewport[0], f->viewport[1], f->viewport[2], f->viewport[3]);
    GLint *b = clip->box;
    if (clip->scissor) {
        glScissor(b[0], b[1], b[2], b[3]);
    } else {
        glEnable(0x0C11);
        glScissor(x, y, r.w, r.h);
    }
    glEnableClientState(0x8074);
    if (under.texture) {
        putAll(under, r, x + lround(dx), y + lround(dy), f);
        drop(under);
    }
    putAll(p, r, x, y, f);
    drop(p);
    leave();
}

static void (*old_backdrop)(id, SEL, CALayer *, CGRect, CGFloat, const Clip *, const double *, Frame *);

static void backdrop(id self, SEL s, CALayer *l, CGRect bounds, CGFloat opacity, const Clip *clip, const double *m,
                     Frame *f) {
    if (!l.filters.count || !tools) {
        old_backdrop(self, s, l, bounds, opacity, clip, m, f);
        return;
    }
    // Where it is on the screen
    double x0 = INFINITY, y0 = INFINITY, x1 = -INFINITY, y1 = -INFINITY, scale = pixels(m, f);
    const double *q = f->projection;
    for (int i = 0; i < 4; i++) {
        double x = i & 1 ? bounds.size.width : 0, y = i & 2 ? bounds.size.height : 0, a[4], c[4];
        for (int k = 0; k < 4; k++)
            a[k] = m[k] * x + m[4 + k] * y + m[12 + k];
        for (int k = 0; k < 4; k++)
            c[k] = q[k] * a[0] + q[4 + k] * a[1] + q[8 + k] * a[2] + q[12 + k] * a[3];
        if (c[3] <= 0) {
            x0 = y0 = 0;
            x1 = here.w;
            y1 = here.h;
            break;
        }
        double X = f->viewport[0] + (c[0] / c[3] + 1) / 2 * f->viewport[2],
               Y = f->viewport[1] + (c[1] / c[3] + 1) / 2 * f->viewport[3];
        x0 = MIN(x0, X);
        x1 = MAX(x1, X);
        y0 = MIN(y0, Y);
        y1 = MAX(y1, Y);
    }
    double ex = x0, ey = y0, fx = x1, fy = y1;
    if (clip->scissor) {
        x0 = MAX(x0, clip->box[0]);
        y0 = MAX(y0, clip->box[1]);
        x1 = MIN(x1, clip->box[0] + clip->box[2]);
        y1 = MIN(y1, clip->box[1] + clip->box[3]);
    }
    // Only what the layer itself covers, or a button beside it colours its edge
    if (x0 >= x1 || y0 >= y1 || opacity <= 0) return;
    double more = reach(l, scale);
    Place outer = here, r = part(MAX(x0 - more, ex), MAX(y0 - more, ey), MIN(x1 + more, fx), MIN(y1 + more, fy), 0);
    if (r.w <= 0 || r.h <= 0 || !use(1)) return;
    enter();
    plain();
    Picture p = picture(r.w, r.h);
    glBindTexture(0x0DE1, p.texture);
    glBindFramebuffer(0x8CA8, page);
    glCopyTexSubImage2D(0x0DE1, 0, 0, 0, outer.x + r.x, outer.y + r.y, r.w, r.h);
    if (outer.target != page) { // inside a group (round corners, a filter): what that has so far lies over the page
        Picture over = picture(r.w, r.h);
        glBindTexture(0x0DE1, over.texture);
        glBindFramebuffer(0x8CA8, outer.target);
        glCopyTexSubImage2D(0x0DE1, 0, 0, 0, r.x, r.y, r.w, r.h);
        glBindFramebuffer(0x8CA9, p.target);
        glEnable(0x0BE2);
        glBlendFunc(1, 0x0303);
        use(0);
        set(P, 0, 0, 1, 0);
        quad(unit);
        glDisable(0x0BE2);
        drop(over);
    }
    p = filtered(p, l, scale, CACurrentMediaTime());
    go(outer);
    leave();
    enter();
    glEnableClientState(0x8074);
    put(p, r, r.x, r.y, f, m, bounds.size, opacity, l);
    drop(p);
    leave();
}

// Round corners: Darling draws such a layer into a picture first and makes a new one each time. The same with the
// kept ones. As in CARenderer.m
typedef struct {
    GLuint texture, target;
    GLint draw, read, w, h;
} Offscreen;

static BOOL (*old_begin)(id, SEL, Offscreen *);
static void (*old_end)(id, SEL, Offscreen *, CALayer *, CGSize, const double *, Frame *);

static __thread struct {
    Offscreen *o;
    Place outer;
} open_[32];

static __thread int opened;

static BOOL begin(id self, SEL s, Offscreen *o) {
    if (!tools || opened >= 32 || !use(2)) return NO;
    glUseProgram(0);
    glPushAttrib(0x800);
    Picture p = picture(here.w, here.h);
    glPopAttrib();
    open_[opened].o = o;
    open_[opened++].outer = here;
    // Only what may be drawn on is cleared
    here.target = p.target;
    o->texture = p.texture;
    o->target = p.target;
    o->w = p.w;
    o->h = p.h;
    clear();
    return YES;
}

static void end(id self, SEL s, Offscreen *o, CALayer *l, CGSize size, const double *m, Frame *f) {
    if (!opened) return;
    go(open_[--opened].outer);
    Picture p = {o->texture, o->target, o->w, o->h};
    enter();
    glEnableClientState(0x8074);
    put(p, here, 0, 0, f, m, size, 1, l);
    drop(p);
    leave();
}

static void (*old_render)(id, SEL);

static void render(id self, SEL s) {
    static char key;
    SOWTools *was = tools;
    Place outer = here;
    GLuint outerPage = page;
    if (!ready()) {
        tools = nil;
        old_render(self, s);
        tools = was;
        return;
    }
    if (!(tools = objc_getAssociatedObject(self, &key))) {
        tools = [[[SOWTools alloc] init] autorelease];
        objc_setAssociatedObject(self, &key, tools, OBJC_ASSOCIATION_RETAIN);
    }
    GLint t = 0, v[4];
    glGetIntegerv(0x8CA6, &t);
    glGetIntegerv(0x0BA2, v);
    page = t;
    here = (Place){t, 0, 0, v[0] + v[2], v[1] + v[3]};
    tools->frame++;
    old_render(self, s);
    tidy();
    tools = was;
    here = outer;
    page = outerPage;
}

__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("CARenderer");

    struct {
        const char *name;
        IMP f;
        void *old;
    } all[] = {
        {"render", (IMP)render, &old_render},
        {"_renderLayer:currentTime:parentOpacity:parentFlipped:parentMatrix:frame:clip:", (IMP)layer, &old_layer},
        {"_blurBackdropOfLayer:bounds:opacity:clip:matrix:frame:", (IMP)backdrop, &old_backdrop},
        {"_beginOffscreen:", (IMP)begin, &old_begin},
        {"_endOffscreen:layer:size:matrix:frame:", (IMP)end, &old_end}};

    for (int i = 0; i < 5; i++)
        if (!class_getInstanceMethod(c, sel_getUid(all[i].name))) return;
    for (int i = 0; i < 5; i++)
        *(IMP *)all[i].old = method_setImplementation(class_getInstanceMethod(c, sel_getUid(all[i].name)), all[i].f);
}
