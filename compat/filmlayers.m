// A film's picture goes to Safari's window as it is. Darling draws a remote context's layers with OpenGL into a
// surface, waits for the drawing and sends the surface; for a film that is a copy in the graphics card and back, on
// the GPU process's main thread. With a busy card (a game, a training job) each waits its turn, the thread falls
// behind, and the page, whose messages it handles too, stands still for many seconds. When all that a context shows
// is one opaque surface, that surface can be sent itself. Safari must then be told how large to draw it: the origin's
// two numbers carry the size too.
#include "interpose.h"
#import "sow.h"
#import <objc/runtime.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <pthread.h>
#include <dlfcn.h>

// QuartzCore's CARemoteFrameGeometry
struct place {
    int32_t x, y;
    float low, high;
};

#define BOTH(at, size) (0x40000000 | (size) << 16 | ((at) & 0xffff))
#define SIZED(v) (((v) & 0xc0000000) == 0x40000000)

// How many surfaces each side remembers. A film has five or six in turn, and a page can be a wall of films: with too
// few, every picture was mapped anew (a fifth of what Safari did for eight films).
#define KNOWN 160

// ---- the sender ----

// Main thread only. A surface keeps its port, so that Safari recognizes it
static struct {
    uint32_t id;
    mach_port_t port;
    double used;
} ports[KNOWN];

static mach_port_t portOf(IOSurfaceRef s) {
    uint32_t id = IOSurfaceGetID(s);
    double now = CACurrentMediaTime();
    int to = 0;
    for (int i = 0; i < KNOWN; i++) {
        if (ports[i].port && ports[i].id == id) {
            ports[i].used = now;
            return ports[i].port;
        }
        if (ports[i].used < ports[to].used) to = i;
    }
    for (int i = 0; i < KNOWN; i++) {
        if (ports[i].port && (i == to || now - ports[i].used > 2)) {
            mach_port_deallocate(mach_task_self(), ports[i].port);
            ports[i].port = 0;
            ports[i].used = 0;
        }
    }
    mach_port_t p = IOSurfaceCreateMachPort(s);
    if (p) {
        ports[to].id = id;
        ports[to].port = p;
        ports[to].used = now;
    }
    return p;
}

// The one picture of a tree, or nil if anything else would be seen of it. `ground`: a layer that has a background,
// which the picture must cover.
static BOOL look(CALayer *l, CALayer **film, CALayer **ground) {
    if (l.hidden) return YES;
    if (l.opacity < 1 || !CATransform3DIsIdentity(l.transform) || !CATransform3DIsIdentity(l.sublayerTransform) ||
        l.mask || l.filters.count || l.compositingFilter || l.cornerRadius || l.borderWidth || l.shadowOpacity ||
        l.animationKeys.count)
        return NO;
    if (l.backgroundColor && CGColorGetAlpha(l.backgroundColor)) {
        if (*film || *ground) return NO;
        *ground = l;
    }
    id c = l.contents;
    if (c) {
        if (*film || CFGetTypeID((CFTypeRef)c) != IOSurfaceGetTypeID() ||
            IOSurfaceGetPixelFormat((IOSurfaceRef)c) != 'BGRA' ||
            !CGRectEqualToRect(l.contentsRect, CGRectMake(0, 0, 1, 1)))
            return NO;
        *film = l;
    }
    for (CALayer *s in l.sublayers)
        if (!look(s, film, ground)) return NO;
    return YES;
}

static char key;
static Ivar layerPlace;
static void (*old_render)(id, SEL);
static mach_port_t (*old_port)(id, SEL);
static struct place (*old_place)(id, SEL);

static BOOL direct(CALayer *root, struct place *to, mach_port_t *port) {
    CALayer *film = nil, *ground = nil;
    if (!root || !look(root, &film, &ground) || !film) return NO;
    IOSurfaceRef s = (IOSurfaceRef)film.contents;
    double sw = IOSurfaceGetWidth(s), sh = IOSurfaceGetHeight(s);
    CGRect b = film.bounds, r = b, f = root.frame, all = root.bounds;
    NSString *g = film.contentsGravity;
    if (sw < 1 || sh < 1 || b.size.width < 1 || b.size.height < 1) return NO;
    if ([g isEqualToString:kCAGravityResizeAspect]) {
        double k = MIN(b.size.width / sw, b.size.height / sh);
        r.size = CGSizeMake(sw * k, sh * k);
        r.origin.x += (b.size.width - r.size.width) / 2;
        r.origin.y += (b.size.height - r.size.height) / 2;
    } else if (![g isEqualToString:kCAGravityResize]) {
        return NO;
    }
    r = [film convertRect:r toLayer:root];
    if (ground && !CGRectContainsRect(CGRectInset(r, -1, -1), [ground convertRect:ground.bounds toLayer:root]))
        return NO;
    double x = f.origin.x + r.origin.x - all.origin.x, y = f.origin.y + r.origin.y - all.origin.y;
    long x0 = lround(x), y0 = lround(y), w = lround(x + r.size.width) - x0, h = lround(y + r.size.height) - y0;
    if (w < 1 || h < 1 || w > 16383 || h > 16383 || labs(x0) > 32000 || labs(y0) > 32000 || !(*port = portOf(s)))
        return NO;
    *to = (struct place){BOTH(x0, w), BOTH(y0, h), CGRectGetMinY(f), CGRectGetMaxY(f)};
    return YES;
}

struct sent {
    struct place place;
    mach_port_t port;
};

static struct sent *last(id c) {
    NSData *d = objc_getAssociatedObject(c, &key);
    return (struct sent *)d.bytes;
}

static void render(id self, SEL _cmd) {
    CALayer *root = object_getIvar(self, layerPlace);
    struct sent s;
    [root layoutIfNeeded];
    if (direct(root, &s.place, &s.port)) {
        objc_setAssociatedObject(self, &key, [NSData dataWithBytes:&s length:sizeof s], OBJC_ASSOCIATION_RETAIN);
        return;
    }
    objc_setAssociatedObject(self, &key, nil, OBJC_ASSOCIATION_RETAIN);
    old_render(self, _cmd);
}

static mach_port_t port(id self, SEL s) {
    struct sent *l = last(self);
    return l ? l->port : old_port(self, s);
}

static struct place place(id self, SEL s) {
    struct sent *l = last(self);
    return l ? l->place : old_place(self, s);
}

// ---- the receiver: Safari ----

// Main thread only
static struct place (*old_got)(id, SEL);
static id (*old_contents)(id, SEL, CGRect *);
static struct place got;
static int across, down;

static struct place gotPlace(id self, SEL s) {
    struct place p = old_got(self, s);
    across = 0;
    if (SIZED(p.x) && SIZED(p.y)) {
        across = p.x >> 16 & 0x3fff;
        down = p.y >> 16 & 0x3fff;
        p.x = (int16_t)p.x;
        p.y = (int16_t)p.y;
    }
    return got = p;
}

id SOWFilmShown(CALayer *host, id picture, CGRect *where); // filmstill.m

static id sized(CALayer *self, SEL s, CGRect *r) {
    across = 0;
    id c = old_contents(self, s, r);
    if (!c || !across) return c;
    CGPoint o = self.bounds.origin;
    *r = CGRectMake(got.x - o.x, (self.contentsAreFlipped ? got.low + got.high - (got.y + down) : got.y) - o.y, across,
                    down);
    return c;
}

static id contents(CALayer *self, SEL s, CGRect *r) {
    id c = sized(self, s, r);
    return c ? SOWFilmShown(self, c, r) : nil;
}

// Darling remembers two surfaces of a context; a film has a few more in turn, and opening one maps its memory. The
// right that comes with it keeps the name.
static struct {
    mach_port_t port;
    IOSurfaceRef s;
    double used;
} open_[KNOWN];

static BOOL sweeping;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static void sweep(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
        int left = 0;
        pthread_mutex_lock(&lock);
        for (int i = 0; i < KNOWN; i++) {
            if (open_[i].s) {
                if (CACurrentMediaTime() - open_[i].used > 2) {
                    CFRelease(open_[i].s);
                    mach_port_deallocate(mach_task_self(), open_[i].port);
                    open_[i].s = NULL;
                    open_[i].used = 0;
                } else {
                    left++;
                }
            }
        }
        sweeping = left > 0;
        pthread_mutex_unlock(&lock);
        if (left) sweep();
    });
}

static IOSurfaceRef lookup(mach_port_t p) {
    if (!old_got || ![NSThread isMainThread]) return IOSurfaceLookupFromMachPort(p);
    double now = CACurrentMediaTime();
    int to = -1;
    IOSurfaceRef s = NULL;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < KNOWN && !s; i++) {
        if (open_[i].s) {
            if (open_[i].port == p) {
                open_[i].used = now;
                s = (IOSurfaceRef)CFRetain(open_[i].s);
            }
        } else {
            to = i;
        }
    }
    if (!s && (s = IOSurfaceLookupFromMachPort(p)) && to >= 0 &&
        !mach_port_mod_refs(mach_task_self(), p, MACH_PORT_RIGHT_SEND, 1)) {
        open_[to].port = p;
        open_[to].s = (IOSurfaceRef)CFRetain(s);
        open_[to].used = now;
        if (!sweeping) {
            sweeping = YES;
            sweep();
        }
    }
    pthread_mutex_unlock(&lock);
    return s;
}

INTERPOSE(lookup, IOSurfaceLookupFromMachPort);

// A layer that showed a surface and is then given an ordinary picture, as a page's is while it opens, kept the
// surface: OpenGL on a Mac leaves a texture that was filled from a surface to that surface, whatever is put into it
// later, Darling's does the same, and its renderer uses a layer's texture again. So nothing new was seen of the page
// until its window changed its size. The layer gets a new texture then. Only the renderer asks for contents this way,
// with its context current.
@interface CALayer (SOWTexture)
- (id)_textureContents;
- (void)_setTextureContents:(id)c;
- (NSNumber *)_textureId;
- (void)_setTextureId:(NSNumber *)n;
@end
static id (*old_drawn)(id, SEL, CGRect *);
static void (*delete)(int, const unsigned *), (*generate)(int, unsigned *);

static id drawn(CALayer *self, SEL s, CGRect *r) {
    id c = old_drawn(self, s, r), had = c ? self._textureContents : nil;
    if (!had || had == c || CFGetTypeID((CFTypeRef)had) != IOSurfaceGetTypeID() ||
        CFGetTypeID((CFTypeRef)c) == IOSurfaceGetTypeID())
        return c;
    unsigned name = self._textureId.unsignedIntValue;
    if (!name || !delete || !generate) return c;
    delete (1, &name);
    name = 0;
    generate(1, &name);
    [self _setTextureId:name ? @(name) : nil];
    [self _setTextureContents:nil];
    return c;
}

static void *swap(Class c, const char *name, void *by) {
    Method m = class_getInstanceMethod(c, sel_getUid(name));
    return m ? (void *)method_setImplementation(m, (IMP)by) : NULL;
}

__attribute__((constructor)) static void begin(void) {
    void *gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_NOLOAD);
    if (gl) delete = dlsym(gl, "glDeleteTextures"), generate = dlsym(gl, "glGenTextures");
    old_drawn = swap([CALayer class], "_contentsForRendering:", drawn);
    Class c = objc_getClass("CARemoteLayerContext"), h = objc_getClass("CALayerHostConnection"),
          l = objc_getClass("CALayerHost");
    if (!c || !h || !l || getenv("SOW_DRAW_FILMS")) return;
    if (getenv("SOW_SERVICE")) {
        if (!(layerPlace = class_getInstanceVariable(c, "_layer"))) return;
        old_port = swap(c, "currentSurfacePort", port);
        old_place = swap(c, "currentGeometry", place);
        old_render = swap(c, "render", render);
        return;
    }
    old_got = swap(h, "geometry", gotPlace);
    old_contents = swap(l, "_contentsForRendering:", contents);
}
