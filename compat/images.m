// Asset catalog pictures in the "deepmap2" compression, which Darling's AppKit reads only when they are black or stored plain.
// The layout was worked out from the data itself. After "dmp2" comes the form of the picture:
//   2: the alpha of every pixel, a predictor for every row, then the high and the low bytes of what is left after prediction
//   4: a palette, then an index into it for every pixel
// When a catalog is opened these forms get another number, so that AppKit hands them to its LZFSE decoder as plain pixels;
// that call is answered here with the real ones.
#import "sow.h"
#include <compression.h>
enum { Predicted = 2, Palette = 4, Marked = 0x80 };

static size_t unpack(uint8_t *out, size_t size, const uint8_t *in, size_t length) {
    if (length < 4) return 0;
    if (!memcmp(in, "bvx", 3)) return compression_decode_buffer(out, size, in, length, NULL, COMPRESSION_LZFSE);
    // Small ones are bare LZVN: give them the block header they lack.
    uint8_t *block = malloc(length + 16); uint32_t sizes[2] = { (uint32_t)size, (uint32_t)length };
    memcpy(block, "bvxn", 4); memcpy(block + 4, sizes, 8); memcpy(block + 12, in, length); memcpy(block + 12 + length, "bvx$", 4);
    size_t n = compression_decode_buffer(out, size, block, length + 16, NULL, COMPRESSION_LZFSE);
    free(block); return n;
}

static uint8_t within(int v, int most) { return v < 0 ? 0 : v > most ? most : v; }

static size_t predicted(uint8_t *out, const uint8_t *in, size_t length, int w, int h, int channels) {
    size_t all = (size_t)w * h, planes = all + h + 2 * all * channels, size = planes + 64;
    uint8_t *raw = malloc(size); int16_t *values = calloc((size_t)(w + 1) * 2, channels * sizeof(int16_t));
    BOOL ok = unpack(raw, size, in, length) >= planes;
    const uint8_t *alpha = raw, *rows = raw + all, *high = rows + h, *low = high + all * channels;
    // One pixel of zeros before each row stands for what is outside the picture.
    int16_t *up = values + channels, *now = up + (w + 1) * channels;
    for (int y = 0; ok && y < h; y++) {
        for (int x = 0; x < w; x++, now += channels, up += channels, high += channels, low += channels, alpha++) {
            int16_t *left = now - channels, *corner = up - channels;
            BOOL useLeft = rows[y] == 2 || (rows[y] == 1 && abs(up[0] - corner[0]) <= abs(left[0] - corner[0]));
            for (int c = 0; c < channels; c++) {
                int rest = low[c] | high[c] << 8, guess = rows[y] == 0 ? 0 : rows[y] == 4 ? (left[c] + up[c] + 1) >> 1 : useLeft ? left[c] : up[c];
                now[c] = guess + (rest & 1 ? -(rest >> 1) : rest >> 1);
            }
            if (channels == 1) *out++ = within(now[0], *alpha);
            else {  // luma, orange, green
                *out++ = within(now[0] + now[1] - now[2], *alpha); *out++ = within(now[0] + now[2], *alpha); *out++ = within(now[0] - now[1] - now[2], *alpha);
            }
            *out++ = *alpha;
        }
        int16_t *start = now - w * channels; up = start; now = start == values + channels ? start + (w + 1) * channels : values + channels;
    }
    free(raw); free(values);
    return ok ? all * (channels + 1) : 0;
}

static size_t palette(uint8_t *out, const uint8_t *in, const uint8_t *entries, int count, BOOL opaque, int w, int h) {
    size_t all = (size_t)w * h; uint32_t length; memcpy(&length, entries + 4 * count, 4);
    uint8_t *indexes = malloc(all + 64); const uint8_t *data = entries + 4 * count + 4;
    size_t got = unpack(indexes, all, data, length);  // LZVN needs the exact size
    for (size_t i = 0; i < all && got >= all; i++, out += 4) { memcpy(out, entries + 4 * MIN(indexes[i], count - 1), 4); if (opaque) out[3] = 255; }
    free(indexes); return got >= all ? all * 4 : 0;
}

static struct { const uint8_t *from, *to; } gCatalogs[32]; static int gCount;  // opened catalogs, which AppKit keeps
static BOOL marked(const uint8_t *in) {
    for (int i = 0; i < gCount; i++) if (in > gCatalogs[i].from + 16 && in < gCatalogs[i].to) return !memcmp(in - 16, "dmp2", 4) && in[-12] & Marked;
    return NO;
}
static size_t decode(uint8_t *out, size_t size, const uint8_t *in, size_t length, void *scratch, compression_algorithm algorithm) {
    const uint8_t *head = in - 16;  // "dmp2", form, 2 bytes, kind of pixels, width, height, length
    if (!marked(in)) return compression_decode_buffer(out, size, in, length, scratch, algorithm);
    int w = head[8] | head[9] << 8, h = head[10] | head[11] << 8, channels = head[7] == 2 ? 1 : 3;
    if ((size_t)w * h * (channels + 1) > size) return 0;
    if (head[4] == (Marked | Predicted)) return predicted(out, in, length, w, h, channels);
    return palette(out, in, in, head[5] + 1, head[6] == 3, w, h);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iDecode = { (void *)decode, (void *)compression_decode_buffer };

static id (*old_initCatalog)(id, SEL, NSData *);
static id initCatalog(id self, SEL s, NSData *data) {
    NSMutableData *copy = [[data mutableCopy] autorelease]; uint8_t *p = copy.mutableBytes, *end = p + copy.length;
    BOOL room = gCount < 32;
    while (room && p && (p = memmem(p, end - p, "dmp2", 4)) && end - p > 32) {
        // Before it: "MLEC", version, compression, length and 16 bytes that end with the length of the picture.
        uint32_t compression, length; memcpy(&compression, p - 24, 4); memcpy(&length, p - 8, 4);
        if (!memcmp(p - 32, "MLEC", 4) && compression == 11 && (p[7] == 2 || p[7] == 4)) {
            if (p[4] == Predicted) p[4] |= Marked;
            else if (p[4] == Palette && p[7] == 4) {  // the length AppKit looks for is the size of the palette here
                p[5] = p[12] - 1; p[6] = p[14]; length -= 16; memcpy(p + 12, &length, 4); p[4] |= Marked;
            }
        }
        p += 4;
    }
    if (room) { gCatalogs[gCount].from = copy.bytes; gCatalogs[gCount++].to = end; }
    return old_initCatalog(self, s, copy);
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod(objc_getClass("NSAssetCatalog"), @selector(initWithData:));
    if (m) *(IMP *)&old_initCatalog = method_setImplementation(m, (IMP)initCatalog);
}
