// Layers that move by parts of a point.
//
// WebKit puts a layer on whole pixels and paints its contents with the part that is left over. Where a script moves
// or scales an element in small steps, that part is another one at every picture, so WebKit paints the whole layer
// again each time (RenderLayerBacking::updateGeometry), although nothing in it changed; often its size goes to and
// fro by one point too, which means new tiles. A Mac's graphics chip does that in passing, but our painting took 200
// ms for a pop-up window with a page of pictures and text. So such a layer keeps the picture it has while it moves,
// and is painted once, for the place where it stays, as soon as it rests. Whatever really changes in it takes other
// ways through WebKit and is painted at once, as before.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach_time.h>
#include <math.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "sow.h"

// When it last moved, how long that took at most lately, since when it is held; the size it should have and the one
// it has
typedef struct {
    double last, step, since;
    float size[2], shown[2];
    BOOL held, sized, scaled;
} Moving;

// All on the main thread, as WebKit's layers are
static CFMutableDictionaryRef layers;
static CFRunLoopTimerRef timer;
static int holding;

static void (*oldAll)(void *), (*oldRect)(void *, const float *, int), (*oldSize)(void *, const float *),
    (*oldTransform)(void *, const double *), (*oldFree)(void *);

static double now(void) {
    static mach_timebase_info_data_t b;
    if (!b.denom) mach_timebase_info(&b);
    return mach_absolute_time() * (double)b.numer / b.denom / 1e6;
}

static Moving *of(void *layer) {
    return layers && pthread_main_np() ? (Moving *)CFDictionaryGetValue(layers, layer) : NULL;
}

static void moved(Moving *m) {
    double t = now();
    if (t - m->last > 1) {
        m->step = MAX(t - m->last, m->step * .8);
        m->last = t;
    }
}

// How long nothing has to happen before it counts as at rest: the pictures of a busy page come at odd times, and a
// paint in between makes the next one late in turn
static double quiet(Moving *m) { return MAX(160, MIN(600, m->step * 2.5)); }

// scaled: its points aren't the screen's anyway
static BOOL moves(Moving *m) { return m->scaled || now() - m->last < quiet(m); }

static void rest(void *layer, Moving *m) {
    m->held = NO;
    holding--;
    if (m->sized) {
        m->sized = NO;
        m->shown[0] = m->size[0];
        m->shown[1] = m->size[1];
        oldSize(layer, m->size);
    }
    oldAll(layer);
}

static void tick(CFRunLoopTimerRef t, void *info) {
    long n = CFDictionaryGetCount(layers);
    const void *k[n], *v[n];
    CFDictionaryGetKeysAndValues(layers, k, v);
    double at = now();
    for (long i = 0; i < n; i++) {
        Moving *m = (Moving *)v[i];
        if (m->held && (at - m->last > quiet(m) || at - m->since > 2000)) rest((void *)k[i], m);
    }
    if (!holding) CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + 1e9);
}

static void hold(Moving *m) {
    if (m->held) return;
    m->held = YES;
    m->since = now();
    if (holding++) return;
    if (!timer) {
        timer = CFRunLoopTimerCreate(NULL, 0, .03, 0, 0, tick, NULL);
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
    }
    CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + .03);
}

// Whether WebKit asks for the picture only because of the layer's place: 2 the function that sets it, 1 its helper.
// Told by their names, once for each place in the code
static int kind(void *from) {
    static struct {
        void *at;
        int k;
    } seen[64];

    static int n;
    for (int i = 0; i < n; i++)
        if (seen[i].at == from) return seen[i].k;
    Dl_info d = {0};
    dladdr(from, &d);
    const char *s = d.dli_sname ?: "";
    int k = strstr(s, "RenderLayerBacking14updateGeometry")           ? 2
            : strstr(s, "RenderLayerBacking22setContentsNeedDisplay") ? 1
                                                                      : 0;
    if (n < 64) {
        seen[n].at = from;
        seen[n++].k = k;
    }
    return k;
}

static BOOL placed(void *layer, int k) {
    if (k != 2 || !pthread_main_np()) return NO;
    Moving *m = of(layer);
    // The first picture
    if (!m) {
        m = calloc(1, sizeof *m);
        m->last = now();
        m->step = 0;
        if (!layers) layers = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        CFDictionarySetValue(layers, layer, m);
        return NO;
    }
    BOOL keep = moves(m);
    moved(m);
    if (keep) hold(m);
    return keep;
}

#define FROM                                            \
    ({                                                  \
        int k = kind(__builtin_return_address(0));      \
        k == 1 ? kind(__builtin_return_address(1)) : k; \
    })

static void all(void *layer) {
    if (!placed(layer, FROM)) oldAll(layer);
}

static void rect(void *layer, const float *r, int clip) {
    if (r[0] > 0 || r[1] > 0 || !placed(layer, FROM)) oldRect(layer, r, clip);
}

static void size(void *layer, const float *s) {
    Moving *m = of(layer);
    if (!m) return oldSize(layer, s);
    // To and fro by a point
    if (m->shown[0] && fabsf(s[0] - m->shown[0]) <= 1 && fabsf(s[1] - m->shown[1]) <= 1 && moves(m)) {
        m->sized = s[0] != m->shown[0] || s[1] != m->shown[1];
        m->size[0] = s[0];
        m->size[1] = s[1];
        if (m->sized) hold(m);
        return;
    }
    m->sized = NO;
    m->shown[0] = s[0];
    m->shown[1] = s[1];
    oldSize(layer, s);
}

static void transform(void *layer, const double *t) {
    Moving *m = of(layer);
    if (m) {
        BOOL s = t[0] != 1 || t[5] != 1 || t[1] || t[4];
        if (s || m->scaled) moved(m);
        m->scaled = s;
    }
    oldTransform(layer, t);
}

static void destroy(void *layer) {
    Moving *m = of(layer);
    if (m) {
        if (m->held) holding--;
        CFDictionaryRemoveValue(layers, layer);
        free(m);
    }
    oldFree(layer);
}

// The layers are of WebKit's class GraphicsLayerCARemote, whose table of functions has WebCore's among its own
__attribute__((constructor)) static void SOWInstallMoving(void) {
    const char *name = getprogname();
    if (!name || !strstr(name, "WebContent")) return;

    struct {
        const char *name;
        void *to, **old;
        void **at;
    } h[] = {
        {"_ZN7WebCore15GraphicsLayerCA15setNeedsDisplayEv", all, (void **)&oldAll},
        {"_ZN7WebCore15GraphicsLayerCA21setNeedsDisplayInRectERKNS_9FloatRectENS_30GraphicsLayerShouldClipToLayerE",
         rect, (void **)&oldRect},
        {"_ZN7WebCore15GraphicsLayerCA7setSizeERKNS_9FloatSizeE", size, (void **)&oldSize},
        {"_ZN7WebCore15GraphicsLayerCA12setTransformERKNS_20TransformationMatrixE", transform, (void **)&oldTransform}};
    const struct mach_header_64 *webkit = NULL;
    void **table = NULL, **end = NULL, **from = NULL;
    unsigned long n = 0;
    const int count = sizeof h / sizeof *h;
    for (int k = 0; k < count; k++)
        if (!(*h[k].old = dlsym(RTLD_DEFAULT, h[k].name))) return;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (strstr(_dyld_get_image_name(i), "/WebKit.framework/Versions/A/WebKit"))
            webkit = (const void *)_dyld_get_image_header(i);
    }
    if (webkit) {
        table = (void **)getsectiondata(webkit, "__DATA_CONST", "__const", &n)
                    ?: (void **)getsectiondata(webkit, "__DATA", "__const", &n);
    }
    for (void **p = table; p && p < table + n / 8; p++) {
        for (int k = 0; k < count; k++) {
            if (*p == *h[k].old) {
                if (h[k].at) return;
                h[k].at = p;
                if (!from || p < from) from = p;
                if (p > end) end = p;
            }
        }
    }
    for (int k = 0; k < count; k++)
        if (!h[k].at) return;
    for (void **p = from; p > table && p > from - 200; p--) {
        Dl_info d = {0};
        if (*p && dladdr(*p, &d) && d.dli_sname && strstr(d.dli_sname, "21GraphicsLayerCARemoteD0Ev")) {
            oldFree = *p;
            from = p;
            break;
        }
    }
    uintptr_t page = (uintptr_t)from & ~4095ul;
    if (!oldFree || mprotect((void *)page, (uintptr_t)(end + 1) - page, PROT_READ | PROT_WRITE)) return;
    *from = destroy;
    for (int k = 0; k < count; k++)
        *h[k].at = h[k].to;
}
