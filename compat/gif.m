// GIFs without any colour table: Darling's decoder reads the table without asking whether there is one, and the page
// process ends. Many sites have such a picture, a transparent dot. An empty table (all black) is put in before it is
// decoded.
#import "sow.h"

// The start of giflib's structures (gif_lib.h, version 5)
typedef struct {
    int left, top, width, height;
    bool interlace;
    void *colors;
} Description;

typedef struct {
    Description image;
    unsigned char *raster;
    int extensions;
    void *extension;
} Saved;

typedef struct {
    int width, height, resolution, background;
    unsigned char aspect;
    void *colors;
    int count;
    Description image;
    Saved *saved;
} Gif;

static struct {
    int count, bits;
    bool sorted;
    unsigned char (*colors)[3];
} none;

static id (*old_create)(id, SEL, NSUInteger, id);

static id create(id self, SEL s, NSUInteger i, id options) {
    Gif *g = NULL;
    object_getInstanceVariable(self, "_gif", (void **)&g);
    if (!g || i >= g->count || g->colors || g->saved[i].image.colors) return old_create(self, s, i, options);
    // Giflib would free it
    g->saved[i].image.colors = &none;
    id r = old_create(self, s, i, options);
    g->saved[i].image.colors = NULL;
    return r;
}

__attribute__((constructor)) static void start(void) {
    static unsigned char black[256][3];
    none.count = 256;
    none.bits = 8;
    none.colors = black;
    Method m = class_getInstanceMethod(objc_getClass("O2ImageSource_GIF"), @selector(createImageAtIndex:options:));
    if (m) old_create = (void *)method_setImplementation(m, (IMP)create);
}
