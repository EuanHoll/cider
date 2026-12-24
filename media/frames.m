// Pictures of films in shared memory, as BGRA for layers and as the decoder makes them. Making shared memory for every
// picture costs more than filling it, so they take turns.
#import "renderers.h"
#import <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

static CVPixelBufferRef newFrame(size_t w, size_t h) {
    CVPixelBufferRef b = NULL;
    CVPixelBufferCreate(
        NULL, w, h, kCVPixelFormatType_32BGRA,
        (CFDictionaryRef)
            @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}},
        &b);
    return b;
}

// One row of Y'CbCr with half-width color to BGRA, in 1/64 steps so that 16 bits are enough and the compiler can do
// many pixels at once.
static void row(const uint8_t *restrict y, const uint8_t *restrict cb, const uint8_t *restrict cr, int step,
                uint8_t *restrict out, size_t w, const short k[6]) {
    short u[16], v[16];
    for (size_t x = 0; x < w; x += 16) {
        size_t n = MIN(16, w - x);
        for (size_t i = 0; i < n; i++) {
            size_t c = (x + i) / 2 * step;
            u[i] = cb[c] - 128;
            v[i] = cr[c] - 128;
        }
        for (size_t i = 0; i < n; i++) {
            int l = (y[x + i] - k[0]) * k[1] + 32, b = (l + u[i] * k[2]) >> 6, g = (l - u[i] * k[3] - v[i] * k[4]) >> 6,
                r = (l + v[i] * k[5]) >> 6;
            uint8_t *o = out + (x + i) * 4;
            o[0] = b < 0 ? 0 : b > 255 ? 255 : b;
            o[1] = g < 0 ? 0 : g > 255 ? 255 : g;
            o[2] = r < 0 ? 0 : r > 255 ? 255 : r;
            o[3] = 255;
        }
    }
}

double wall(void) { return CFAbsoluteTimeGetCurrent(); }

void emptyRing(struct ring *r) {
    for (int i = 0; i < 16; i++)
        CVPixelBufferRelease(r->b[i]);
    memset(r, 0, sizeof *r);
}

static CVPixelBufferRef ringFrame(struct ring *r, size_t w, size_t h) {
    if (r->b[0] && (CVPixelBufferGetWidth(r->b[0]) != w || CVPixelBufferGetHeight(r->b[0]) != h)) emptyRing(r);
    int i = 0;
    for (; i < 16 && r->b[i]; i++) {
        if (CFGetRetainCount(r->b[i]) > 1 || CFGetRetainCount(CVPixelBufferGetIOSurface(r->b[i])) > r->held[i]) {
            r->since[i] = 0;
            continue;
        }
        // A moment for a drawing that has begun
        if (!r->since[i]) r->since[i] = wall();
        if (wall() - r->since[i] > 0.04) {
            r->since[i] = 0;
            return CVPixelBufferRetain(r->b[i]);
        }
    }
    CVPixelBufferRef b = newFrame(w, h);
    if (b && i < 16 && CVPixelBufferGetIOSurface(b)) {
        r->held[i] = CFGetRetainCount(CVPixelBufferGetIOSurface(b));
        r->b[i] = CVPixelBufferRetain(b);
    }
    return b;
}

// The same frame as BGRA in an IOSurface, which a layer can show in another process.
CVPixelBufferRef SOWCopyAsBGRA(CVPixelBufferRef in) { return copyAsBGRA(in, NULL); }

CVPixelBufferRef copyAsBGRA(CVPixelBufferRef in, struct ring *ring) {
    OSType f = CVPixelBufferGetPixelFormatType(in);
    if (f == kCVPixelFormatType_32BGRA && CVPixelBufferGetIOSurface(in)) return CVPixelBufferRetain(in);
    size_t w = CVPixelBufferGetWidth(in), h = CVPixelBufferGetHeight(in);
    CVPixelBufferRef out = ring ? ringFrame(ring, w, h) : newFrame(w, h);
    if (!out) return NULL;
    BOOL planar = f == 'y420' || f == 'f420', pair = f == '420v' || f == '420f', deep = f == 'x420' || f == 'xf20',
         full = f == 'f420' || f == '420f' || f == 'xf20', ok = YES;
    CFTypeRef matrix = CVBufferGetAttachment(in, kCVImageBufferYCbCrMatrixKey, NULL);
    BOOL hd = matrix ? !CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) : h > 576;
    static const short tables[4][6] = {
        {16, 75, 129, 25, 52, 102}, {0, 64, 113, 22, 46, 90}, {16, 75, 135, 14, 34, 115}, {0, 64, 119, 12, 30, 101}};
    const short *k = tables[hd * 2 + full];
    CVPixelBufferLockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(out, 0);
    uint8_t *to = CVPixelBufferGetBaseAddress(out);
    size_t line = CVPixelBufferGetBytesPerRow(out);
    if (planar || pair || deep) {
        const uint8_t *p[3] = {0};
        size_t s[3] = {0};
        for (int i = 0; i < (planar ? 3 : 2); i++) {
            p[i] = CVPixelBufferGetBaseAddressOfPlane(in, i);
            s[i] = CVPixelBufferGetBytesPerRowOfPlane(in, i);
        }
        const uint8_t *p0 = p[0], *p1 = p[1], *p2 = p[2];
        size_t s0 = s[0], s1 = s[1], s2 = s[2], strips = w * h > 500000 ? 4 : 1, part = (h + strips - 1) / strips;
        if (p0 && p1) {
            dispatch_apply(strips, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^(size_t n) {
                uint8_t *narrow = deep ? malloc(w * 2 + 32) : NULL;
                for (size_t y = n * part; y < MIN(h, (n + 1) * part); y++) {
                    const uint8_t *l = p0 + y * s0, *c = p1 + y / 2 * s1, *d = planar ? p2 + y / 2 * s2 : c + 1;
                    // The high byte of 10 bits
                    if (deep) {
                        for (size_t x = 0; x < w; x++)
                            narrow[x] = l[x * 2 + 1];
                        for (size_t x = 0; x < (w + 1) / 2 * 2; x++)
                            narrow[w + x] = c[x * 2 + 1];
                        l = narrow;
                        c = narrow + w;
                        d = c + 1;
                    }
                    row(l, c, d, planar ? 1 : 2, to + y * line, w, k);
                }
                free(narrow);
            });
        }
    } else if (f == kCVPixelFormatType_32BGRA) {
        for (size_t y = 0; y < h; y++)
            memcpy(to + y * line, (char *)CVPixelBufferGetBaseAddress(in) + y * CVPixelBufferGetBytesPerRow(in), w * 4);
    } else {
        ok = NO;
        static OSType told;
        if (told != f) {
            told = f;
            LOG("frames of kind %c%c%c%c cannot be shown", f >> 24, f >> 16, f >> 8, f);
        }
    }
    CVPixelBufferUnlockBaseAddress(out, 0);
    CVPixelBufferUnlockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    if (!ok) {
        CVPixelBufferRelease(out);
        return NULL;
    }
    return out;
}

// WebKit decodes some kinds (AV1, VP9) in the page's process and copies every picture into a new frame here, for the
// renderer below. New shared memory for each cost more than the copying; nobody needs it shared, and its frames can
// take turns too.
#define KEPT 32

static struct {
    CVPixelBufferRef b[KEPT];
    double used[KEPT];
    BOOL sweeping;
} plain;

static pthread_mutex_t plainLock = PTHREAD_MUTEX_INITIALIZER;

// What nobody used for two seconds goes
static void sweep(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
        int left = 0;
        pthread_mutex_lock(&plainLock);
        for (int i = 0; i < KEPT; i++) {
            if (plain.b[i]) {
                if (CFGetRetainCount(plain.b[i]) == 1 && wall() - plain.used[i] > 2) {
                    CVPixelBufferRelease(plain.b[i]);
                    plain.b[i] = NULL;
                } else {
                    left++;
                }
            }
        }
        plain.sweeping = left > 0;
        pthread_mutex_unlock(&plainLock);
        if (left) sweep();
    });
}

GIVE(CVReturn, CVPixelBufferCreate,
     (CFAllocatorRef a, size_t w, size_t h, OSType f, CFDictionaryRef d, CVPixelBufferRef *out)) {
    BOOL ours =
        out && w * h > 50000 && (f == '420v' || f == '420f' || f == 'x420' || f == 'xf20') && getenv("SOW_SERVICE");
    if (!ours) return CVPixelBufferCreate(a, w, h, f, d, out);
    int room = -1;
    *out = NULL;
    pthread_mutex_lock(&plainLock);
    for (int i = 0; i < KEPT && !*out; i++) {
        CVPixelBufferRef b = plain.b[i];
        if (!b) {
            if (room < 0) room = i;
            continue;
        }
        if (CFGetRetainCount(b) > 1) {
            plain.used[i] = wall();
            continue;
        }
        if (CVPixelBufferGetWidth(b) == w && CVPixelBufferGetHeight(b) == h &&
            CVPixelBufferGetPixelFormatType(b) == f) {
            CVBufferRemoveAllAttachments(b);
            plain.used[i] = wall();
            *out = CVPixelBufferRetain(b);
        }
    }
    CVReturn e = *out ? 0 : CVPixelBufferCreate(a, w, h, f, NULL, out);
    if (!e && room >= 0 && CFGetRetainCount(*out) == 1) {
        plain.b[room] = CVPixelBufferRetain(*out);
        plain.used[room] = wall();
        if (!plain.sweeping) {
            plain.sweeping = YES;
            sweep();
        }
    }
    pthread_mutex_unlock(&plainLock);
    return e;
}

// Darling's decoder makes new shared memory for each picture as well: a quarter of the processor time of a film with
// 60 a second. The pictures of the renderer below are never shown as they are, so theirs come from the same frames.
// The decoder calls CoreVideo itself, hence its pointer is replaced. A picture is made on the thread that asks for
// it; those WebKit asks for (it may send them to another process) stay as they were.
__thread BOOL forUs;
static CVReturn (*makeBuffer)(CFAllocatorRef, size_t, size_t, OSType, CFDictionaryRef, CVPixelBufferRef *);

static CVReturn decoderBuffer(CFAllocatorRef a, size_t w, size_t h, OSType f, CFDictionaryRef d,
                              CVPixelBufferRef *out) {
    return forUs ? sow_CVPixelBufferCreate(a, w, h, f, d, out) : makeBuffer(a, w, h, f, d, out);
}

void takeBuffers(void) {
    Dl_info i;
    if (!dladdr((void *)VTDecompressionSessionCreate, &i)) return;
    const struct mach_header_64 *m = i.dli_fbase;
    makeBuffer = CVPixelBufferCreate;
    const struct load_command *c = (void *)(m + 1);
    const struct symtab_command *names = NULL;
    const struct dysymtab_command *more = NULL;
    const struct segment_command_64 *link = NULL;
    intptr_t slide = 0;
    for (uint32_t n = 0; n < m->ncmds; n++, c = (void *)((char *)c + c->cmdsize)) {
        if (c->cmd == LC_SYMTAB) names = (void *)c;
        if (c->cmd == LC_DYSYMTAB) more = (void *)c;
        if (c->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *g = (void *)c;
            if (!strcmp(g->segname, SEG_LINKEDIT)) link = g;
            if (!strcmp(g->segname, SEG_TEXT)) slide = (intptr_t)m - g->vmaddr;
        }
    }
    if (!names || !more || !link) return;
    const char *base = (char *)slide + link->vmaddr - link->fileoff, *text = base + names->stroff;
    const struct nlist_64 *symbols = (void *)(base + names->symoff);
    const uint32_t *which = (void *)(base + more->indirectsymoff);
    c = (void *)(m + 1);
    int found = 0;
    for (uint32_t n = 0; n < m->ncmds; n++, c = (void *)((char *)c + c->cmdsize)) {
        if (c->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *g = (void *)c;
            const struct section_64 *s = (void *)(g + 1);
            for (uint32_t k = 0; k < g->nsects; k++, s++) {
                if ((s->flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS ||
                    (s->flags & SECTION_TYPE) == S_NON_LAZY_SYMBOL_POINTERS) {
                    for (uint64_t j = 0; j < s->size / 8; j++) {
                        uint32_t y = which[s->reserved1 + j];
                        if (y & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) ||
                            strcmp(text + symbols[y].n_un.n_strx, "_CVPixelBufferCreate"))
                            continue;
                        void **at = (void **)(slide + s->addr) + j;
                        if (vm_protect(mach_task_self(), (vm_address_t)at & ~4095ul, 4096, 0,
                                       VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY))
                            continue;
                        *at = (void *)decoderBuffer;
                        found++;
                    }
                }
            }
        }
    }
    LOG("the decoder's buffers: %d places", found);
}
