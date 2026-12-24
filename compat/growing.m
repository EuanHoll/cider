// NSMutableData that grows in steps. Darling makes it exactly as large as each append needs, so what is gathered in
// many small pieces, such as a download or the parts of a film, is copied whole for every piece: a megabyte in pieces
// of 184 bytes meant 3 GB of copying. As on a Mac it now gets room for more than was asked for.
#import "sow.h"
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

static ptrdiff_t bytesAt, lengthAt, roomAt;
static void (*old_append)(id, SEL, const void *, NSUInteger), (*old_set)(id, SEL, NSUInteger);
#define PART(type, at) (*(type *)((char *)self + at))

static void append(id self, SEL s, const void *p, NSUInteger n) {
    NSUInteger need = PART(unsigned, lengthAt) + n, room = PART(unsigned, roomAt), more = need + need / 2;
    if (need > room && need >= n && need > 1024 && more < 0x7fffffff) {
        // Its own contents once more
        const char *own = PART(char *, bytesAt);
        ptrdiff_t inside = (const char *)p >= own && (const char *)p < own + room ? (const char *)p - own : -1;
        void *b = realloc((void *)own, more);
        if (b) {
            PART(void *, bytesAt) = b;
            PART(unsigned, roomAt) = (unsigned)more;
            if (inside >= 0) p = (char *)b + inside;
        }
    }
    old_append(self, s, p, n);
}

// What setLength: adds is zero; Darling forgets that when there is room already.
static void setLength(id self, SEL s, NSUInteger n) {
    NSUInteger had = PART(unsigned, lengthAt);
    old_set(self, s, n);
    if (n > had && PART(unsigned, lengthAt) == n) memset(PART(char *, bytesAt) + had, 0, n - had);
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("NSConcreteMutableData");
    Ivar b = class_getInstanceVariable(c, "_bytes"), l = class_getInstanceVariable(c, "_length"),
         r = class_getInstanceVariable(c, "_capacity");
    Method m = class_getInstanceMethod(c, @selector(appendBytes:length:)),
           z = class_getInstanceMethod(c, @selector(setLength:));
    if (!b || !l || !r || !m || !z) return;
    // Both are 32 bits wide
    bytesAt = ivar_getOffset(b);
    lengthAt = ivar_getOffset(l);
    roomAt = ivar_getOffset(r);
    if (roomAt - lengthAt != 4) return;
    old_append = (void *)method_setImplementation(m, (IMP)append);
    old_set = (void *)method_setImplementation(z, (IMP)setLength);
}
