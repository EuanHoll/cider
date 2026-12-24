// See pictures.h. WebP with libwebp and AVIF with libavif; the other formats are read here.
#include "pictures.h"
#include <avif/avif.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <webp/decode.h>
#include <webp/demux.h>

// What happens to a frame's place before the next one
enum { Keep, Clear, Restore };

struct frame {
    struct sow_frame f;
    int dispose;
    bool blend;
    const uint8_t *data;
    size_t length;
    int extra;
    const uint8_t *colors;
    int colorCount;
    bool interlaced;
};

struct sow_picture {
    struct sow_info info;
    const uint8_t *data, *end;
    sow_png_decoder png;
    struct frame *frames;
    int room;
    WebPDemuxer *webp;
    avifDecoder *avif;
    size_t headLength;    // APNG: the chunks before the first picture data
    pthread_mutex_t lock; // WebKit decodes on several threads

    // An animation's last frame, to continue from
    uint32_t *canvas, *saved;
    int shown;
};

typedef const uint8_t *Bytes;

static unsigned le16(Bytes p) { return p[0] | p[1] << 8; }

static uint32_t le32(Bytes p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static uint32_t be32(Bytes p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

static uint32_t pixel(unsigned r, unsigned g, unsigned b, unsigned a) {
    if (a != 255) {
        r = (r * a + 127) / 255;
        g = (g * a + 127) / 255;
        b = (b * a + 127) / 255;
    }
    return b | g << 8 | r << 16 | (uint32_t)a << 24;
}

static bool sane(int64_t w, int64_t h) { return w > 0 && h > 0 && w <= 32767 && h <= 32767 && w * h <= 1 << 28; }

static struct frame *add(sow_picture *p) {
    if (p->info.frames == p->room) {
        int room = p->room ? p->room * 2 : 8;
        struct frame *f = realloc(p->frames, room * sizeof *f);
        if (!f) return NULL;
        p->frames = f;
        p->room = room;
    }
    struct frame *f = &p->frames[p->info.frames++];
    memset(f, 0, sizeof *f);
    return f;
}

// WebP
static bool openWebP(sow_picture *p, size_t n) {
    WebPData d = {p->data, n};
    WebPDemuxState state;
    WebPBitstreamFeatures features;
    if (n < 12 || memcmp(p->data, "RIFF", 4) || memcmp(p->data + 8, "WEBP", 4)) return false;
    p->info.kind = SOW_WEBP;
    p->webp = WebPDemuxPartial(&d, &state);
    if (!p->webp) { // only the start is there: the size may be known already
        if (WebPGetFeatures(p->data, n, &features) != VP8_STATUS_OK || !sane(features.width, features.height))
            return true;
        p->info.width = features.width;
        p->info.height = features.height;
        return true;
    }
    p->info.width = WebPDemuxGetI(p->webp, WEBP_FF_CANVAS_WIDTH);
    p->info.height = WebPDemuxGetI(p->webp, WEBP_FF_CANVAS_HEIGHT);
    if (!sane(p->info.width, p->info.height)) return false;
    if (WebPDemuxGetI(p->webp, WEBP_FF_FORMAT_FLAGS) & ANIMATION_FLAG)
        p->info.loops = WebPDemuxGetI(p->webp, WEBP_FF_LOOP_COUNT);
    WebPIterator i;
    if (WebPDemuxGetFrame(p->webp, 1, &i)) {
        do {
            struct frame *f = add(p);
            if (!f) break;
            f->f = (struct sow_frame){i.x_offset, i.y_offset, i.width, i.height, i.duration, 0, 0, i.complete};
            f->dispose = i.dispose_method == WEBP_MUX_DISPOSE_BACKGROUND ? Clear : Keep;
            f->blend = i.blend_method == WEBP_MUX_BLEND;
            f->data = i.fragment.bytes;
            f->length = i.fragment.size;
        } while (WebPDemuxNextFrame(&i));
    }
    WebPDemuxReleaseIterator(&i);
    return true;
}

static bool readWebP(struct frame *f, uint32_t *out) {
    WebPDecoderConfig c;
    if (!WebPInitDecoderConfig(&c)) return false;
    c.output.colorspace = MODE_bgrA;
    c.output.is_external_memory = 1;
    c.options.use_threads = (int64_t)f->f.width * f->f.height >= 1000000;
    c.output.u.RGBA = (WebPRGBABuffer){(uint8_t *)out, f->f.width * 4, (size_t)f->f.width * f->f.height * 4};
    if (WebPGetFeatures(f->data, f->length, &c.input) != VP8_STATUS_OK || c.input.width != f->f.width ||
        c.input.height != f->f.height)
        return false;
    if (f->f.complete) return WebPDecode(f->data, f->length, &c) == VP8_STATUS_OK;
    // The rows that are there
    WebPIDecoder *d = WebPIDecode(NULL, 0, &c);
    if (!d) return false;
    VP8StatusCode s = WebPIAppend(d, f->data, f->length);
    WebPIDelete(d);
    return s == VP8_STATUS_OK || s == VP8_STATUS_SUSPENDED;
}

// AVIF. Threads of its own only for large pictures: starting and ending three took longer than decoding a small one,
// and a page's main thread, which decodes them, did little else while figma.com loaded.
static int threadsFor(int64_t w, int64_t h) { return w * h >= 2000000 ? 4 : 1; }

static bool openAVIF(sow_picture *p, size_t n) {
    if (n < 16 || memcmp(p->data + 4, "ftyp", 4)) return false;
    bool found = false;
    size_t box = be32(p->data);
    for (size_t i = 8; i + 4 <= n && i < box && !found; i += i == 8 ? 8 : 4)
        found = !memcmp(p->data + i, "avif", 4) || !memcmp(p->data + i, "avis", 4);
    if (!found) return false;
    p->info.kind = SOW_AVIF;
    avifDecoder *d = p->avif = avifDecoderCreate();
    if (!d) return false;
    d->strictFlags = AVIF_STRICT_DISABLED;
    d->maxThreads = 1;
    d->ignoreXMP = d->ignoreExif = AVIF_TRUE;
    if (avifDecoderSetIOMemory(d, p->data, n) != AVIF_RESULT_OK || avifDecoderParse(d) != AVIF_RESULT_OK ||
        !sane(d->image->width, d->image->height))
        return true;
    avifImage *m = d->image;
    d->maxThreads = threadsFor(m->width, m->height);
    p->info.width = m->width;
    p->info.height = m->height;
    // The file says "turn left n times, then mirror"; EXIF has a number for each combination.
    int turns = m->transformFlags & AVIF_TRANSFORM_IROT ? m->irot.angle & 3 : 0;
    p->info.orientation = m->transformFlags & AVIF_TRANSFORM_IMIR
                              ? (m->imir.axis ? (int[]){2, 5, 4, 7} : (int[]){4, 7, 2, 5})[turns]
                              : (int[]){1, 8, 3, 6}[turns];
    if (d->imageCount > 1) p->info.loops = d->repetitionCount < 0 ? 0 : d->repetitionCount + 1;
    for (int i = 0; i < d->imageCount; i++) {
        struct frame *f = add(p);
        if (!f) break;
        avifImageTiming t;
        avifExtent e;
        f->f = (struct sow_frame){0, 0, m->width, m->height};
        if (d->imageCount > 1 && avifDecoderNthImageTiming(d, i, &t) == AVIF_RESULT_OK)
            f->f.delay = (int)(t.duration * 1000 + 0.5);
        f->f.complete = avifDecoderNthImageMaxExtent(d, i, &e) == AVIF_RESULT_OK && e.offset + e.size <= n;
    }
    return true;
}

static bool readAVIF(sow_picture *p, int index, uint32_t *out) {
    if (avifDecoderNthImage(p->avif, index) != AVIF_RESULT_OK) return false;
    avifRGBImage rgb;
    avifRGBImageSetDefaults(&rgb, p->avif->image);
    if (rgb.width != p->info.width || rgb.height != p->info.height) return false;
    rgb.format = AVIF_RGB_FORMAT_BGRA;
    rgb.depth = 8;
    rgb.alphaPremultiplied = AVIF_TRUE;
    rgb.maxThreads = threadsFor(rgb.width, rgb.height);
    rgb.pixels = (uint8_t *)out;
    rgb.rowBytes = rgb.width * 4;
    return avifImageYUVToRGB(p->avif->image, &rgb) == AVIF_RESULT_OK;
}

// GIF
// Past the data blocks
static Bytes blocks(Bytes b, Bytes end) {
    while (b < end && *b)
        b += *b + 1;
    return b < end ? b + 1 : NULL;
}

static bool openGIF(sow_picture *p, size_t n) {
    Bytes b = p->data, end = p->end;
    if (n < 13 || memcmp(b, "GIF8", 4)) return false;
    p->info.kind = SOW_GIF;
    p->info.width = le16(b + 6);
    p->info.height = le16(b + 8);
    Bytes global = b[10] & 0x80 ? b + 13 : NULL;
    int globalCount = global ? 2 << (b[10] & 7) : 0, transparent = -1, delay = 0, dispose = 0, loops = -1;
    for (b += 13 + 3 * globalCount; b && end - b > 1;) {
        if (*b == 0x21) {
            if (b[1] == 0xf9 && end - b >= 8 && b[2] >= 4) {
                dispose = b[3] >> 2 & 7;
                transparent = b[3] & 1 ? b[6] : -1;
                delay = le16(b + 4) * 10;
            }
            if (b[1] == 0xff && end - b >= 19 && b[2] == 11 &&
                (!memcmp(b + 3, "NETSCAPE2.0", 11) || !memcmp(b + 3, "ANIMEXTS1.0", 11)) && b[14] >= 3 && b[15] == 1)
                loops = le16(b + 16);
            b = blocks(b + 2, end);
        } else if (*b == 0x2c) {
            if (end - b < 11) break;
            struct frame *f = add(p);
            if (!f) break;
            f->f = (struct sow_frame){le16(b + 1), le16(b + 3), le16(b + 5), le16(b + 7), delay};
            f->blend = true;
            f->dispose = dispose == 2 ? Clear : dispose == 3 ? Restore : Keep;
            f->extra = transparent;
            f->interlaced = b[9] & 0x40;
            f->colors = global;
            f->colorCount = globalCount;
            int own = b[9] & 0x80 ? 2 << (b[9] & 7) : 0;
            b += 10;
            if (own) {
                f->colors = b;
                f->colorCount = own;
                b += 3 * own;
            }
            // The first frame can be larger than the screen the file states.
            if (p->info.frames == 1) {
                if (f->f.x + f->f.width > p->info.width) p->info.width = f->f.x + f->f.width;
                if (f->f.y + f->f.height > p->info.height) p->info.height = f->f.y + f->f.height;
            }
            if (!f->colors || end - b < 2 || !f->f.width || !f->f.height || f->colors + 3 * f->colorCount > end) {
                p->info.frames--;
                break;
            }
            f->data = b;
            Bytes after = blocks(b + 1, end);
            f->length = (after ?: end) - b;
            f->f.complete = after != NULL;
            b = after;
            transparent = -1;
            delay = dispose = 0;
        } else {
            break; // the trailer, or rubbish
        }
    }
    if (p->info.frames > 1) p->info.loops = loops < 0 ? 1 : loops;
    return sane(p->info.width, p->info.height);
}

static bool readGIF(struct frame *f, uint32_t *out) {
    struct {
        uint16_t before;
        uint8_t last, first;
    } table[4096];

    int least = f->data[0], clear = 1 << least, next, bits, was = -1, held = 0, w = f->f.width, h = f->f.height, x = 0,
        y = 0, pass = 0;
    uint32_t have = 0;
    if (least < 1 || least > 11) return false;
    for (int i = 0; i < clear; i++) {
        table[i].last = table[i].first = i;
        table[i].before = 0xffff;
    }
    next = clear + 2;
    bits = least + 1;
    uint32_t colors[256];
    memset(out, 0, (size_t)w * h * 4);
    for (int i = 0; i < 256; i++) {
        colors[i] = i < f->colorCount && i != f->extra
                        ? pixel(f->colors[3 * i], f->colors[3 * i + 1], f->colors[3 * i + 2], 255)
                        : 0;
    }
    Bytes b = f->data + 1, end = f->data + f->length, stop = b;
    uint8_t string[4097];
    while (y < h) {
        while (held < bits) {
            if (b >= stop) {
                if (b >= end || !*b) return true;
                stop = b + 1 + *b;
                b++;
                if (stop > end) stop = end;
                if (b >= stop) return true;
            }
            have |= (uint32_t)*b++ << held;
            held += 8;
        }
        int code = have & ((1 << bits) - 1), n = 0;
        have >>= bits;
        held -= bits;
        if (code == clear) {
            next = clear + 2;
            bits = least + 1;
            was = -1;
            continue;
        }
        if (code == clear + 1 || code > next || (code == next && was < 0)) return true;
        int c = code;
        if (code == next) {
            string[n++] = table[was].first;
            c = was;
        }
        for (; c != 0xffff && n < 4097; c = table[c].before)
            string[n++] = table[c].last;
        if (was >= 0 && next < 4096) {
            table[next].before = was;
            table[next].last = string[n - 1];
            table[next].first = table[was].first;
            next++;
            if (next == 1 << bits && bits < 12) bits++;
        }
        was = code;
        while (n && y < h) {
            out[(size_t)y * w + x] = colors[string[--n]];
            if (++x < w) continue;
            x = 0;
            if (!f->interlaced) {
                y++;
                continue;
            }
            y += (int[]){8, 8, 4, 2}[pass];
            while (y >= h && pass < 3)
                y = (int[]){4, 2, 1}[pass++];
        }
    }
    return true;
}

// Animated PNG: every frame is made into a PNG of its own.
static uint32_t table[256];

static void fillTable(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t v = i;
        for (int k = 0; k < 8; k++)
            v = v & 1 ? 0xedb88320 ^ v >> 1 : v >> 1;
        table[i] = v;
    }
}

static uint32_t crc(uint32_t c, Bytes b, size_t n) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, fillTable);
    while (n--)
        c = table[(c ^ *b++) & 255] ^ c >> 8;
    return c;
}

static bool openAPNG(sow_picture *p, size_t n) {
    if (n < 41 || memcmp(p->data, "\x89PNG\r\n\x1a\n", 8) || memcmp(p->data + 12, "IHDR", 4)) return false;
    bool animated = false, data = false;
    struct frame *f = NULL;
    p->info.width = be32(p->data + 16);
    p->info.height = be32(p->data + 20);
    if (!sane(p->info.width, p->info.height)) return false;
    for (Bytes b = p->data + 8; p->end - b >= 12;) {
        size_t length = be32(b);
        bool whole = length <= (size_t)(p->end - b) - 12;
        if (!memcmp(b + 4, "acTL", 4) && whole && length >= 8 && !data) {
            animated = true;
            p->info.loops = be32(b + 12) & 0x7fffffff;
        } else if (!memcmp(b + 4, "IDAT", 4)) {
            if (!animated) return false;
            if (!data) p->headLength = b - p->data;
            data = true;
        }
        if (f && (!memcmp(b + 4, "IDAT", 4) || !memcmp(b + 4, "fdAT", 4))) {
            if (!f->data) f->data = b;
            f->length = (whole ? b + 12 + length : p->end) - f->data;
        }
        if (!memcmp(b + 4, "fcTL", 4) || !memcmp(b + 4, "IEND", 4)) {
            if (f) {
                if (f->data)
                    f->f.complete = true;
                else
                    p->info.frames--;
            }
            f = NULL;
        }
        if (!memcmp(b + 4, "fcTL", 4) && whole && length >= 26 && animated) {
            Bytes c = b + 8;
            int64_t w = be32(c + 4), h = be32(c + 8), x = be32(c + 12), y = be32(c + 16);
            int num = c[20] << 8 | c[21], den = c[22] << 8 | c[23];
            if (!sane(w, h) || x + w > p->info.width || y + h > p->info.height || !(f = add(p))) break;
            f->f = (struct sow_frame){x, y, w, h, num * 1000 / (den ?: 100)};
            f->blend = c[25] == 1;
            f->dispose = c[24] == 1 ? Clear : c[24] == 2 ? (p->info.frames == 1 ? Clear : Restore) : Keep;
        }
        if (!whole) break;
        b += 12 + length;
    }
    if (f && !f->data) p->info.frames--;
    p->info.kind = SOW_APNG;
    return animated && data && p->info.frames;
}

static uint8_t *chunk(uint8_t *to, const char *name, Bytes data, size_t n) {
    for (int i = 0; i < 4; i++)
        to[i] = n >> (24 - 8 * i);
    memcpy(to + 4, name, 4);
    if (n) memcpy(to + 8, data, n);
    uint32_t c = ~crc(~0u, to + 4, n + 4);
    to += 8 + n;
    for (int i = 0; i < 4; i++)
        to[i] = c >> (24 - 8 * i);
    return to + 4;
}

static bool readAPNG(sow_picture *p, struct frame *f, uint32_t *out) {
    uint8_t *file = malloc(p->headLength + f->length + 64), *to = file, head[13];
    if (!file) return false;
    memcpy(to, p->data, 8);
    to += 8;
    memcpy(head, p->data + 16, 13);
    for (int i = 0; i < 4; i++) {
        head[i] = f->f.width >> (24 - 8 * i);
        head[4 + i] = f->f.height >> (24 - 8 * i);
    }
    to = chunk(to, "IHDR", head, 13);
    for (Bytes b = p->data + 33; b < p->data + p->headLength; b += 12 + be32(b)) // the palette and the like
    {
        if (memcmp(b + 4, "acTL", 4) && memcmp(b + 4, "fcTL", 4)) {
            size_t n = 12 + be32(b);
            memcpy(to, b, n);
            to += n;
        }
    }
    for (Bytes b = f->data, end = b + f->length; end - b >= 12;) {
        size_t length = be32(b), there = length <= (size_t)(end - b) - 12 ? length : end - b - 8;
        int skip = b[4] == 'f' ? 4 : 0;
        if ((!memcmp(b + 4, "IDAT", 4) || !memcmp(b + 4, "fdAT", 4)) && there >= skip)
            to = chunk(to, "IDAT", b + 8 + skip, there - skip);
        if (there != length) break;
        b += 12 + length;
    }
    to = chunk(to, "IEND", NULL, 0);
    int w = 0, h = 0;
    uint32_t *pixels = p->png(file, to - file, &w, &h);
    free(file);
    bool ok = pixels && w == f->f.width && h == f->f.height;
    if (ok) memcpy(out, pixels, (size_t)w * h * 4);
    free(pixels);
    return ok;
}

// ICO, CUR and BMP: rows of pixels as Windows keeps them
static bool openBitmap(sow_picture *p, struct frame *f, bool icon) {
    Bytes d = f->data;
    if (f->length < 40) return false;
    if (icon && !memcmp(d, "\x89PNG", 4)) {
        f->f.width = be32(d + 16);
        f->f.height = be32(d + 20);
        return sane(f->f.width, f->f.height);
    }
    int64_t w = (int32_t)le32(d + 4), h = (int32_t)le32(d + 8);
    if (h < 0) h = -h;
    int bits = le16(d + 14);
    uint32_t how = le32(d + 16), size = le32(d);
    if (icon) h /= 2;
    f->f.width = w;
    f->f.height = h;
    f->extra = bits;
    return sane(w, h) && size >= 40 && size <= f->length &&
           (bits == 1 || bits == 4 || bits == 8 || bits == 16 || bits == 24 || bits == 32) &&
           (how == 0 || ((how == 3 || how == 6) && bits >= 16 && bits != 24));
}

static unsigned channel(uint32_t v, uint32_t mask) {
    if (!mask) return 0;
    int s = __builtin_ctz(mask);
    return (uint64_t)((v & mask) >> s) * 255 / (mask >> s);
}

static bool readBitmap(sow_picture *p, struct frame *f, uint32_t *out, bool icon) {
    Bytes d = f->data, end = d + f->length;
    int w = f->f.width, h = f->f.height;
    if (icon && !memcmp(d, "\x89PNG", 4)) {
        int pw = 0, ph = 0;
        uint32_t *pixels = p->png(d, f->length, &pw, &ph);
        bool ok = pixels && pw == w && ph == h;
        if (ok) memcpy(out, pixels, (size_t)w * h * 4);
        free(pixels);
        return ok;
    }
    int bits = le16(d + 14);
    uint32_t size = le32(d), how = le32(d + 16), used = le32(d + 32), mask[4] = {0xff0000, 0xff00, 0xff, 0};
    bool down = (int32_t)le32(d + 8) < 0, alpha = false;
    if (bits == 16) {
        mask[0] = 0x7c00;
        mask[1] = 0x3e0;
        mask[2] = 0x1f;
    }
    if (how) {
        if (f->length < 56) return false;
        for (int i = 0; i < 3 + (size >= 56 || how == 6); i++)
            mask[i] = le32(d + 40 + 4 * i);
    } else if (bits == 32 && icon) {
        mask[3] = 0xff000000;
    }
    Bytes colors = d + size, rows;
    int count = bits <= 8 ? used && used < 1 << bits ? used : 1 << bits : 0;
    rows = colors + 4 * (size_t)count + (how && size == 40 ? how == 6 ? 16 : 12 : 0);
    // The file says where they start
    if (!icon && f->colorCount && (size_t)f->colorCount < f->length) rows = d + f->colorCount;
    size_t row = ((size_t)w * bits + 31) / 32 * 4, maskRow = ((size_t)w + 31) / 32 * 4;
    memset(out, 0, (size_t)w * h * 4);
    for (int y = 0; y < h; y++) {
        size_t at = row * y;
        if (rows > end || (size_t)(end - rows) < at + row) break;
        Bytes s = rows + at;
        uint32_t *o = out + (size_t)(down ? y : h - 1 - y) * w;
        for (int x = 0; x < w; x++) {
            if (bits <= 8) {
                int i = s[x * bits / 8] >> (8 - bits - x * bits % 8) & ((1 << bits) - 1);
                Bytes c = colors + 4 * i;
                if (i < count && c + 4 <= end) o[x] = pixel(c[2], c[1], c[0], 255);
            } else if (bits == 24) {
                o[x] = pixel(s[3 * x + 2], s[3 * x + 1], s[3 * x], 255);
            } else {
                uint32_t v = bits == 16 ? le16(s + 2 * x) : le32(s + 4 * x), a = mask[3] ? channel(v, mask[3]) : 255;
                alpha |= mask[3] && a;
                o[x] = pixel(channel(v, mask[0]), channel(v, mask[1]), channel(v, mask[2]), a);
            }
        }
    }
    if (mask[3] && !alpha) {
        for (int y = 0; y < h; y++) { // an alpha channel of only zeros means there is none
            size_t at = row * y;
            if (rows > end || (size_t)(end - rows) < at + row) break;
            uint32_t *o = out + (size_t)(down ? y : h - 1 - y) * w;
            for (int x = 0; x < w; x++) {
                uint32_t v = le32(rows + at + 4 * x);
                o[x] = pixel(channel(v, mask[0]), channel(v, mask[1]), channel(v, mask[2]), 255);
            }
        }
    }
    if (icon && !alpha) {
        for (int y = 0; y < h; y++) {
            size_t at = row * h + maskRow * y;
            if (rows > end || (size_t)(end - rows) < at + maskRow) break;
            Bytes s = rows + at;
            uint32_t *o = out + (size_t)(down ? y : h - 1 - y) * w;
            for (int x = 0; x < w; x++)
                if (s[x / 8] & 0x80 >> x % 8) o[x] = 0;
        }
    }
    return true;
}

static int largestFirst(const void *a, const void *b) {
    const struct frame *f = a, *g = b;
    int64_t x = (int64_t)f->f.width * f->f.height, y = (int64_t)g->f.width * g->f.height;
    return x != y ? x < y ? 1 : -1 : g->extra - f->extra;
}

static bool openIcon(sow_picture *p, size_t n) {
    Bytes b = p->data;
    if (n < 22 || le16(b) || (le16(b + 2) != 1 && le16(b + 2) != 2) || !le16(b + 4) || b[9]) return false;
    int count = le16(b + 4);
    p->info.kind = le16(b + 2) == 1 ? SOW_ICO : SOW_CUR;
    for (int i = 0; i < count && 6 + 16 * (size_t)(i + 1) <= n; i++) {
        Bytes e = b + 6 + 16 * i;
        size_t length = le32(e + 8), at = le32(e + 12);
        if (at < 6 + 16 * (size_t)count) return false;
        if (at >= n) continue;
        struct frame *f = add(p);
        if (!f) break;
        f->data = b + at;
        f->length = length < n - at ? length : n - at;
        f->f.complete = length <= n - at;
        if (!openBitmap(p, f, true)) {
            p->info.frames--;
            continue;
        }
        if (p->info.kind == SOW_CUR) {
            f->f.hotX = le16(e + 4);
            f->f.hotY = le16(e + 6);
        }
    }
    if (p->info.frames) {
        qsort(p->frames, p->info.frames, sizeof *p->frames, largestFirst);
        p->info.width = p->frames[0].f.width;
        p->info.height = p->frames[0].f.height;
    }
    return true;
}

static bool openBMP(sow_picture *p, size_t n) {
    if (n < 54 || memcmp(p->data, "BM", 2)) return false;
    struct frame *f = add(p);
    if (!f) return false;
    uint32_t start = le32(p->data + 10);
    f->data = p->data + 14;
    f->length = n - 14;
    f->colorCount = start > 14 && start < 1 << 30 ? start - 14 : 0;
    f->f.complete = le32(p->data + 2) <= n;
    p->info.kind = SOW_BMP;
    if (!openBitmap(p, f, false)) return false;
    p->info.width = f->f.width;
    p->info.height = f->f.height;
    return true;
}

sow_picture *sow_open(const uint8_t *data, size_t length, sow_png_decoder png) {
    static bool (*const kinds[])(sow_picture *, size_t) = {openWebP, openAVIF, openGIF, openAPNG, openIcon, openBMP};
    for (int i = 0; i < sizeof kinds / sizeof *kinds; i++) {
        sow_picture *p = calloc(1, sizeof *p);
        if (!p) return NULL;
        p->data = data;
        p->end = data + length;
        p->png = png;
        p->info.orientation = 1;
        p->info.loops = p->shown = -1;
        pthread_mutex_init(&p->lock, NULL);
        if (kinds[i](p, length)) return p;
        sow_close(p);
    }
    return NULL;
}

void sow_close(sow_picture *p) {
    if (!p) return;
    if (p->webp) WebPDemuxDelete(p->webp);
    if (p->avif) avifDecoderDestroy(p->avif);
    free(p->frames);
    free(p->canvas);
    free(p->saved);
    pthread_mutex_destroy(&p->lock);
    free(p);
}

struct sow_info sow_info(const sow_picture *p) { return p->info; }

struct sow_frame sow_frame(const sow_picture *p, int i) {
    return i >= 0 && i < p->info.frames ? p->frames[i].f : (struct sow_frame){0};
}

static bool read(sow_picture *p, int i, uint32_t *out) {
    struct frame *f = &p->frames[i];
    switch (p->info.kind) {
    case SOW_WEBP: return readWebP(f, out);
    case SOW_AVIF: return readAVIF(p, i, out);
    case SOW_GIF: return readGIF(f, out);
    case SOW_APNG: return readAPNG(p, f, out);
    default: return readBitmap(p, f, out, p->info.kind != SOW_BMP);
    }
}

static bool whole(sow_picture *p, struct frame *f) {
    return !f->f.x && !f->f.y && f->f.width == p->info.width && f->f.height == p->info.height;
}

// Clears a frame's place, or puts back what was there.
static void place(sow_picture *p, struct frame *f, const uint32_t *from) {
    int w = p->info.width, right = f->f.x + f->f.width < w ? f->f.x + f->f.width : w,
        bottom = f->f.y + f->f.height < p->info.height ? f->f.y + f->f.height : p->info.height;
    for (int y = f->f.y; y < bottom; y++) {
        for (int x = f->f.x; x < right; x++)
            p->canvas[(size_t)y * w + x] = from ? from[(size_t)y * w + x] : 0;
    }
}

static bool compose(sow_picture *p, int index, uint32_t *out) {
    size_t w = p->info.width, all = w * p->info.height;
    int i = index;
    if (!p->canvas && !(p->canvas = malloc(all * 4))) return false;
    if (p->shown >= 0 && p->shown <= index) {
        i = p->shown + 1;
    } else { // start from the last frame that does not need the ones before it
        while (i && !(whole(p, &p->frames[i]) && !p->frames[i].blend && p->frames[i].dispose != Restore))
            i--;
        memset(p->canvas, 0, all * 4);
        p->shown = -1;
    }
    for (; i <= index; i++) {
        struct frame *f = &p->frames[i], *before = p->shown >= 0 ? &p->frames[p->shown] : NULL;
        if (before && before->dispose == Clear) place(p, before, NULL);
        if (before && before->dispose == Restore && p->saved) place(p, before, p->saved);
        if (f->dispose == Restore) {
            if (!p->saved && !(p->saved = malloc(all * 4))) return false;
            memcpy(p->saved, p->canvas, all * 4);
        }
        if (!sane(f->f.width, f->f.height)) return false;
        uint32_t *pixels = calloc((size_t)f->f.width * f->f.height, 4);
        if (!pixels) return false;
        bool ok = read(p, i, pixels);
        const uint32_t *s = pixels;
        for (int y = f->f.y; ok && y < f->f.y + f->f.height; y++) {
            for (int x = f->f.x; x < f->f.x + f->f.width; x++, s++) {
                if (x >= w || y >= p->info.height) continue;
                uint32_t *d = p->canvas + y * w + x, a = *s >> 24;
                if (!f->blend || a == 255) {
                    *d = *s;
                } else if (a) {
                    uint32_t v = 0;
                    for (int c = 0; c < 32; c += 8) {
                        uint32_t n = (*s >> c & 255) + ((*d >> c & 255) * (255 - a) + 127) / 255;
                        v |= (n > 255 ? 255 : n) << c;
                    }
                    *d = v;
                }
            }
        }
        free(pixels);
        p->shown = i;
        if (!ok && i == index) return false;
    }
    memcpy(out, p->canvas, all * 4);
    if (!p->frames[index].f.complete) p->shown = -1;
    return true;
}

bool sow_decode(sow_picture *p, int i, uint32_t *out) {
    if (i < 0 || i >= p->info.frames) return false;
    pthread_mutex_lock(&p->lock);
    bool still =
             p->info.kind >= SOW_ICO || p->info.kind == SOW_AVIF || (p->info.frames == 1 && whole(p, &p->frames[0])),
         ok = still ? read(p, i, out) : compose(p, i, out);
    pthread_mutex_unlock(&p->lock);
    return ok;
}
