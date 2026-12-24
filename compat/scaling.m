// Pictures drawn at another size than their own. Darling's Onyx2D means to repeat the last pixel of a row where the
// drawing needs more, but compares a size without a sign: more than one pixel past the edge it read on, behind the
// row. At the last row that is behind the picture, and when the picture ended with a page of memory the graphics
// process ended ("address ...004"), all tabs white for a moment. Several heavy pages at once did that within seconds.
// It also asked for every pixel four times, through a function; here a line is read once.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <sys/mman.h>

typedef uint32_t *(*reader)(id image, int x, int y, uint32_t *to, int n); // fills `to`, or says where the pixels are
static ptrdiff_t widthAt, heightAt, readAt;
#define AT(type, o, where) (*(type *)((char *)(o) + (where)))

// n pixels from x on, the first and last of the picture repeated
static void row(id image, int x, int y, uint32_t *to, int n) {
    int w = (int)AT(size_t, image, widthAt), h = (int)AT(size_t, image, heightAt);
    reader read = AT(reader, image, readAt);
    if (n <= 0) return;
    if (w <= 0 || h <= 0 || !read) {
        memset(to, 0, n * 4ul);
        return;
    }
    y = y < 0 ? 0 : y >= h ? h - 1 : y;
    int from = x < 0 ? 0 : x >= w ? w - 1 : x, end = x + n > w ? w : x + n;
    if (end <= from) end = from + 1;
    int before = x < 0 ? MIN(-x, n - 1) : 0, count = MIN(end - from, n - before);
    uint32_t *at = to + before;
    at[0] = 0;
    if (count > 1) memset(at, 0, count * 4ul);
    uint32_t *there = read(image, from, y, at, count);
    if (there && there != at) memcpy(at, there, count * 4ul);
    for (int i = 0; i < before; i++)
        to[i] = at[0];
    for (int i = before + count; i < n; i++)
        to[i] = at[count - 1];
}

// A + b = 256
static inline uint32_t mix(uint32_t l, uint32_t a, uint32_t r, uint32_t b) {
    return ((l >> 8 & 0xff00ff) * a + (r >> 8 & 0xff00ff) * b & 0xff00ff00) |
           (((l & 0xff00ff) * a + (r & 0xff00ff) * b) >> 8 & 0xff00ff);
}

#define START(m) double du = (x + .5) * m.a + (y + .5) * m.c + m.tx, dv = (x + .5) * m.b + (y + .5) * m.d + m.ty

enum { MOST = 8192 };

static void bilinear(id image, int x, int y, uint32_t *to, int n, CGAffineTransform m) {
    START(m);
    double a = m.a * 256, b = m.b * 256;
    du = (du - .5) * 256;
    dv = (dv - .5) * 256;
    if (n <= 0) return;
    double last = du + a * (n - 1), lo = MIN(du, last) / 256 - 2, hi = MAX(du, last) / 256 + 4;
    if (!b && hi - lo < MOST && lo > -1e8 && hi < 1e8) { // not turned: two lines of the picture are enough
        int first = (int)floor(lo), count = (int)ceil(hi) - first, v = (int)dv;
        uint32_t f = v & 255, line0[count], line1[count];
        v >>= 8;
        row(image, first, v, line0, count);
        if (f) row(image, first, v + 1, line1, count);
        for (int i = 0; i < n; i++, du += a) {
            int at = (int)du;
            uint32_t p = at & 255;
            at = (at >> 8) - first;
            uint32_t c = mix(line0[at], 256 - p, line0[at + 1], p);
            to[i] = f ? mix(c, 256 - f, mix(line1[at], 256 - p, line1[at + 1], p), f) : c;
        }
        return;
    }
    for (int i = 0; i < n; i++, du += a, dv += b) {
        int u = (int)du, v = (int)dv;
        uint32_t p = u & 255, f = v & 255, c[2], d[2];
        row(image, u >> 8, v >> 8, c, 2);
        row(image, u >> 8, (v >> 8) + 1, d, 2);
        to[i] = mix(mix(c[0], 256 - p, c[1], p), 256 - f, mix(d[0], 256 - p, d[1], p), f);
    }
}

static void nearest(id image, int x, int y, uint32_t *to, int n, CGAffineTransform m) {
    START(m);
    for (int i = 0; i < n; i++, du += m.a, dv += m.b)
        row(image, (int)floor(du), (int)floor(dv), to + i, 1);
}

// By a part of a pixel
static void moved(id image, int x, int y, uint32_t *to, int n, CGAffineTransform m) {
    START(m);
    du -= .5;
    dv -= .5;
    if (n <= 0) return;
    int u = (int)floor(du), v = (int)floor(dv);
    uint32_t p = (uint32_t)((du - u) * 256), f = (uint32_t)((dv - v) * 256), line0[n + 1], line1[n + 1];
    row(image, u, v, line0, n + 1);
    if (f) row(image, u, v + 1, line1, n + 1);
    for (int i = 0; i < n; i++) {
        uint32_t c = mix(line0[i], 256 - p, line0[i + 1], p);
        to[i] = f ? mix(c, 256 - f, mix(line1[i], 256 - p, line1[i + 1], p), f) : c;
    }
}

static void whole(id image, int x, int y, uint32_t *to, int n, CGAffineTransform m) {
    row(image, (int)(x + m.tx), (int)(((y + .5) * m.d + m.ty) - .5), to, n);
}

// Onyx2D calls these by itself, not through the loader: a jump is written over them.
__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("O2Image");
    Ivar w = class_getInstanceVariable(c, "_width"), h = class_getInstanceVariable(c, "_height"),
         r = class_getInstanceVariable(c, "_read_argb8u");
    if (!w || !h || !r) return;
    widthAt = ivar_getOffset(w);
    heightAt = ivar_getOffset(h);
    readAt = ivar_getOffset(r);

    static const struct {
        const char *name;
        void *to;
    } all[] = {{"O2ImageBilinear_largb8u_PRE", bilinear},
               {"O2ImagePointSampling_largb8u_PRE", nearest},
               {"O2ImageBilinearFloatTranslate_largb8u_PRE", moved},
               {"O2ImageIntegerTranslate_largb8u_PRE", whole}};

    for (int i = 0; i < 4; i++) {
        unsigned char *f = dlsym(RTLD_DEFAULT, all[i].name);
        if (!f) {
            fprintf(stderr, "[gap] scaling: no %s\n", all[i].name);
            continue;
        }
        uintptr_t a = (uintptr_t)f & ~4095ul, e = ((uintptr_t)f + 14 + 4095) & ~4095ul;
        if (mprotect((void *)a, e - a, PROT_READ | PROT_WRITE)) {
            perror("[gap] scaling");
            return;
        }
        static const unsigned char jump[6] = {0xff, 0x25};
        memcpy(f, jump, 6);
        memcpy(f + 6, &all[i].to, 8);
        mprotect((void *)a, e - a, PROT_READ | PROT_EXEC);
    }
}
