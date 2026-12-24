// Asset catalog pictures in the "deepmap2" compression, which Darling's AppKit reads only when they are black or
// stored plain. The layout was worked out from the data itself. After "dmp2" comes the form of the picture:
//   2: the alpha of every pixel, a predictor for every row, then the high and the low bytes of what is left after prediction
//   4: a palette, then an index into it for every pixel
// When a catalog is opened these forms get another number, so that AppKit hands them to its LZFSE decoder as plain
// pixels; that call is answered here with the real ones.
#include "interpose.h"
#import "sow.h"
#import <objc/runtime.h>
#include <compression.h>
#include <CommonCrypto/CommonDigest.h>

enum { Predicted = 2, Palette = 4, Marked = 0x80 };

static size_t unpack(uint8_t *out, size_t size, const uint8_t *in, size_t length) {
    if (length < 4) return 0;
    if (!memcmp(in, "bvx", 3)) return compression_decode_buffer(out, size, in, length, NULL, COMPRESSION_LZFSE);
    // Small ones are bare LZVN: give them the block header they lack.
    uint8_t *block = malloc(length + 16);
    uint32_t sizes[2] = {(uint32_t)size, (uint32_t)length};
    memcpy(block, "bvxn", 4);
    memcpy(block + 4, sizes, 8);
    memcpy(block + 12, in, length);
    memcpy(block + 12 + length, "bvx$", 4);
    size_t n = compression_decode_buffer(out, size, block, length + 16, NULL, COMPRESSION_LZFSE);
    free(block);
    return n;
}

static uint8_t within(int v, int most) { return v < 0 ? 0 : v > most ? most : v; }

static size_t predicted(uint8_t *out, const uint8_t *in, size_t length, int w, int h, int channels) {
    size_t all = (size_t)w * h, planes = all + h + 2 * all * channels, size = planes + 64;
    uint8_t *raw = malloc(size);
    int16_t *values = calloc((size_t)(w + 1) * 2, channels * sizeof(int16_t));
    BOOL ok = unpack(raw, size, in, length) >= planes;
    const uint8_t *alpha = raw, *rows = raw + all, *high = rows + h, *low = high + all * channels;
    // One pixel of zeros before each row stands for what is outside the picture.
    int16_t *up = values + channels, *now = up + (w + 1) * channels;
    for (int y = 0; ok && y < h; y++) {
        for (int x = 0; x < w; x++, now += channels, up += channels, high += channels, low += channels, alpha++) {
            int16_t *left = now - channels, *corner = up - channels;
            BOOL useLeft = rows[y] == 2 || (rows[y] == 1 && abs(up[0] - corner[0]) <= abs(left[0] - corner[0]));
            for (int c = 0; c < channels; c++) {
                int rest = low[c] | high[c] << 8, guess = rows[y] == 0   ? 0
                                                          : rows[y] == 4 ? (left[c] + up[c] + 1) >> 1
                                                          : useLeft      ? left[c]
                                                                         : up[c];
                now[c] = guess + (rest & 1 ? -(rest >> 1) : rest >> 1);
            }
            if (channels == 1) {
                *out++ = within(now[0], *alpha);
            } else { // luma, orange, green
                *out++ = within(now[0] + now[1] - now[2], *alpha);
                *out++ = within(now[0] + now[2], *alpha);
                *out++ = within(now[0] - now[1] - now[2], *alpha);
            }
            *out++ = *alpha;
        }
        int16_t *start = now - w * channels;
        up = start;
        now = start == values + channels ? start + (w + 1) * channels : values + channels;
    }
    free(raw);
    free(values);
    return ok ? all * (channels + 1) : 0;
}

static size_t palette(uint8_t *out, const uint8_t *in, const uint8_t *entries, int count, BOOL opaque, int w, int h) {
    size_t all = (size_t)w * h;
    uint32_t length;
    memcpy(&length, entries + 4 * count, 4);
    uint8_t *indexes = malloc(all + 64);
    const uint8_t *data = entries + 4 * count + 4;
    size_t got = unpack(indexes, all, data, length); // LZVN needs the exact size
    for (size_t i = 0; i < all && got >= all; i++, out += 4) {
        memcpy(out, entries + 4 * MIN(indexes[i], count - 1), 4);
        if (opaque) out[3] = 255;
    }
    free(indexes);
    return got >= all ? all * 4 : 0;
}

// Opened catalogs, which AppKit keeps
static struct {
    const uint8_t *from, *to;
} gCatalogs[32];

static int gCount;

static BOOL marked(const uint8_t *in) {
    for (int i = 0; i < gCount; i++)
        if (in > gCatalogs[i].from + 16 && in < gCatalogs[i].to) return !memcmp(in - 16, "dmp2", 4) && in[-12] & Marked;
    return NO;
}

static size_t decode(uint8_t *out, size_t size, const uint8_t *in, size_t length, void *scratch,
                     compression_algorithm algorithm) {
    const uint8_t *head = in - 16; // "dmp2", form, 2 bytes, kind of pixels, width, height, length
    if (!marked(in)) return compression_decode_buffer(out, size, in, length, scratch, algorithm);
    int w = head[8] | head[9] << 8, h = head[10] | head[11] << 8, channels = head[7] == 2 ? 1 : 3;
    if ((size_t)w * h * (channels + 1) > size) return 0;
    if (head[4] == (Marked | Predicted)) return predicted(out, in, length, w, h, channels);
    return palette(out, in, in, head[5] + 1, head[6] == 3, w, h);
}

INTERPOSE(decode, compression_decode_buffer);

static id (*old_initCatalog)(id, SEL, NSData *);

static id initCatalog(id self, SEL s, NSData *data) {
    NSMutableData *copy = [[data mutableCopy] autorelease];
    uint8_t *p = copy.mutableBytes, *end = p + copy.length;
    BOOL room = gCount < 32;
    while (room && p && (p = memmem(p, end - p, "dmp2", 4)) && end - p > 32) {
        // Before it: "MLEC", version, compression, length and 16 bytes that end with the length of the picture.
        uint32_t compression, length;
        memcpy(&compression, p - 24, 4);
        memcpy(&length, p - 8, 4);
        if (!memcmp(p - 32, "MLEC", 4) && compression == 11 && (p[7] == 2 || p[7] == 4)) {
            if (p[4] == Predicted) {
                p[4] |= Marked;
            } else if (p[4] == Palette && p[7] == 4) { // the length AppKit looks for is the size of the palette here
                p[5] = p[12] - 1;
                p[6] = p[14];
                length -= 16;
                memcpy(p + 12, &length, 4);
                p[4] |= Marked;
            }
        }
        p += 4;
    }
    if (room) {
        gCatalogs[gCount].from = copy.bytes;
        gCatalogs[gCount++].to = end;
    }
    return old_initCatalog(self, s, copy);
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod(objc_getClass("NSAssetCatalog"), @selector(initWithData:));
    if (m) *(IMP *)&old_initCatalog = method_setImplementation(m, (IMP)initCatalog);
}

// A small picture whose middle is stretched is drawn once, at its own size, as on a Mac. Darling draws each of its
// nine parts at the size of the result: for a rounded plate as wide as the window that is 700 times the picture, and
// seconds of work.
static char plainKey, piecesKey;
static BOOL (*old_ninePart)(NSImage *, SEL, NSRect, NSRect, NSCompositingOperation, CGFloat);

static BOOL ninePart(NSImage *self, SEL s, NSRect to, NSRect from, NSCompositingOperation op, CGFloat fraction) {
    NSCustomImageRep *rep = (id)self.representations.firstObject;
    NSEdgeInsets caps = self.capInsets;
    NSSize size = self.size;
    CGContextRef port = [[NSGraphicsContext currentContext] graphicsPort];
    BOOL stretched = caps.left + caps.right + caps.top + caps.bottom > 0 &&
                     (to.size.width > size.width + 1 || to.size.height > size.height + 1);
    if (!port || !stretched || self.cacheMode == NSImageCacheNever || ![rep isKindOfClass:[NSCustomImageRep class]] ||
        !rep.drawingHandler || size.width < 1 || size.height < 1)
        return old_ninePart(self, s, to, from, op, fraction);
    CGAffineTransform m = CGContextGetUserSpaceToDeviceSpaceTransform(port);
    int scale = MIN(MAX(ceil(hypot(m.a, m.b) - 0.01), 1), 3);
    NSArray *key =
                @[ @(scale), [NSValue valueWithSize:size], [NSAppearance currentAppearance] ?: (id)[NSNull null], rep ],
            *kept = objc_getAssociatedObject(self, &plainKey);
    NSImage *plain = [kept[0] isEqual:key] ? kept[1] : nil;
    if (!plain) {
        NSInteger w = ceil(size.width * scale), h = ceil(size.height * scale);
        NSBitmapImageRep *bits = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                          pixelsWide:w
                                                                          pixelsHigh:h
                                                                       bitsPerSample:8
                                                                     samplesPerPixel:4
                                                                            hasAlpha:YES
                                                                            isPlanar:NO
                                                                      colorSpaceName:NSDeviceRGBColorSpace
                                                                         bytesPerRow:w * 4
                                                                        bitsPerPixel:32] autorelease];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:bits]];
        CGContextScaleCTM([[NSGraphicsContext currentContext] graphicsPort], w / size.width, h / size.height);
        NSRect all = {NSZeroPoint, size};
        [self drawInRect:all fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
        [NSGraphicsContext restoreGraphicsState];
        plain = [[[NSImage alloc] initWithSize:size] autorelease];
        bits.size = size;
        [plain addRepresentation:bits];
        plain.capInsets = caps;
        plain.resizingMode = self.resizingMode;
        objc_setAssociatedObject(plain, &piecesKey, [NSMutableDictionary dictionary], OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(self, &plainKey, @[ key, plain ], OBJC_ASSOCIATION_RETAIN);
    }
    return old_ninePart(plain, s, to, from, op, fraction);
}

// A piece of a bitmap is cut out of it. Darling draws it into a new window first, on Windows a real one: with nine
// pieces for each plate that was more than half of the time it took to draw Safari's window.
static void (*old_plain)(NSImage *, SEL, NSRect, NSRect, NSCompositingOperation, CGFloat);

static NSImage *piece(NSImage *self, NSRect from) {
    NSArray *reps = self.representations;
    NSBitmapImageRep *bits = reps.firstObject;
    NSSize size = self.size;
    NSMutableDictionary *kept = objc_getAssociatedObject(self, &piecesKey);
    NSValue *key = [NSValue valueWithRect:from];
    if (kept[key]) return kept[key];
    if (NSIsEmptyRect(from) || NSEqualRects(from, (NSRect){NSZeroPoint, size}) || reps.count != 1 ||
        ![bits isKindOfClass:[NSBitmapImageRep class]] || self.isFlipped || self.backgroundColor.alphaComponent > 0 ||
        bits.isPlanar || bits.bitsPerPixel != 32 || bits.samplesPerPixel != 4)
        return nil;
    double sx = bits.pixelsWide / size.width, sy = bits.pixelsHigh / size.height, x = from.origin.x * sx,
           y = (size.height - NSMaxY(from)) * sy, w = from.size.width * sx, h = from.size.height * sy;
    const uint8_t *data = bits.bitmapData;
    if (!data || fabs(x - round(x)) + fabs(y - round(y)) + fabs(w - round(w)) + fabs(h - round(h)) > 0.01 ||
        round(x) < 0 || round(y) < 0 || round(x) + round(w) > bits.pixelsWide || round(y) + round(h) > bits.pixelsHigh)
        return nil;
    NSInteger W = round(w), H = round(h), row = bits.bytesPerRow;
    NSBitmapImageRep *part = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                      pixelsWide:W
                                                                      pixelsHigh:H
                                                                   bitsPerSample:8
                                                                 samplesPerPixel:4
                                                                        hasAlpha:YES
                                                                        isPlanar:NO
                                                                  colorSpaceName:bits.colorSpaceName
                                                                    bitmapFormat:bits.bitmapFormat
                                                                     bytesPerRow:W * 4
                                                                    bitsPerPixel:32] autorelease];
    for (NSInteger i = 0; i < H; i++)
        memcpy(part.bitmapData + i * W * 4, data + ((NSInteger)round(y) + i) * row + (NSInteger)round(x) * 4, W * 4);
    NSImage *image = [[[NSImage alloc] initWithSize:from.size] autorelease];
    part.size = from.size;
    [image addRepresentation:part];
    image.cacheMode = self.cacheMode;
    kept[key] = image;
    return image;
}

static void drawPlain(NSImage *self, SEL s, NSRect to, NSRect from, NSCompositingOperation op, CGFloat fraction) {
    NSImage *part = NSIsEmptyRect(from) ? nil : piece(self, from);
    if (part)
        old_plain(part, s, to, NSZeroRect, op, fraction);
    else
        old_plain(self, s, to, from, op, fraction);
}

__attribute__((constructor)) static void installNinePart(void) {
    Method m =
        class_getInstanceMethod([NSImage class], sel_registerName("_drawNinePartInRect:fromRect:operation:fraction:"));
    if (m) old_ninePart = (void *)method_setImplementation(m, (IMP)ninePart);
    m = class_getInstanceMethod([NSImage class], sel_registerName("_drawPlainInRect:fromRect:operation:fraction:"));
    if (m) old_plain = (void *)method_setImplementation(m, (IMP)drawPlain);
}

// Some of Safari's PDF pictures hold a photo of many megapixels for a small card, which takes seconds to decode. What
// was slow once is kept on disk.
static BOOL (*old_drawPDF)(NSPDFImageRep *, SEL, NSRect);

static BOOL drawPDF(NSPDFImageRep *self, SEL s, NSRect r) {
    CGContextRef port = [[NSGraphicsContext currentContext] graphicsPort];
    NSData *pdf = self.PDFRepresentation;
    if (!port || pdf.length < 100000) return old_drawPDF(self, s, r);
    CGAffineTransform m = CGContextGetUserSpaceToDeviceSpaceTransform(port);
    size_t w = ceil(r.size.width * hypot(m.a, m.b) - 0.01), h = ceil(r.size.height * hypot(m.c, m.d) - 0.01);
    if (w < 1 || h < 1 || w > 2000 || h > 2000) return old_drawPDF(self, s, r);
    uint8_t sum[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(pdf.bytes, (CC_LONG)pdf.length, sum);
    NSMutableString *name = [NSMutableString stringWithFormat:@"%zux%zu-%d-", w, h, (int)self.currentPage];
    for (int i = 0; i < 16; i++)
        [name appendFormat:@"%02x", sum[i]];
    NSString *folder = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                 stringByAppendingPathComponent:@"DrawnPictures"],
             *file = [folder stringByAppendingPathComponent:name];
    NSMutableData *bits = [NSMutableData dataWithContentsOfFile:file];
    BOOL kept = bits.length == w * h * 4;
    if (!kept) bits = [NSMutableData dataWithLength:w * h * 4];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(bits.mutableBytes, w, h, 8, w * 4, rgb, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb);
    if (!c) return old_drawPDF(self, s, r);
    if (!kept) {
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithGraphicsPort:c flipped:NO]];
        BOOL done = old_drawPDF(self, s, NSMakeRect(0, 0, w, h));
        [NSGraphicsContext restoreGraphicsState];
        if (!done) {
            CGContextRelease(c);
            return NO;
        }
        if (CFAbsoluteTimeGetCurrent() - start > 0.1) {
            [[NSFileManager defaultManager] createDirectoryAtPath:folder
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:NULL];
            [bits writeToFile:file atomically:YES];
        }
    }
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGContextDrawImage(port, NSRectToCGRect(r), image);
    CGImageRelease(image);
    CGContextRelease(c);
    return YES;
}

__attribute__((constructor)) static void installPDF(void) {
    old_drawPDF = (void *)method_setImplementation(
        class_getInstanceMethod([NSPDFImageRep class], @selector(drawInRect:)), (IMP)drawPDF);
}

// Safari draws the small icons of a bookmark folder this way into a picture that runs from the top down, and counts
// on it that they come out upright.
static void drawUpright(NSImage *self, SEL s, NSRect r) {
    [self drawInRect:r
              fromRect:NSZeroRect
             operation:NSCompositingOperationSourceOver
              fraction:1
        respectFlipped:YES
                 hints:nil];
}

__attribute__((constructor)) static void installUpright(void) {
    method_setImplementation(class_getInstanceMethod([NSImage class], @selector(drawInRect:)), (IMP)drawUpright);
}

// A tint takes the place of the one before it. Safari colours the picture its button shows, which has a colour
// already; Darling's tint only covers what is there, so a colour of a quarter's strength was a sixteenth the next
// time, and the icon of Reader in the address field was soon gone.
static char UNTINTED;
static NSImage *(*old_tint)(NSImage *, SEL, NSColor *);

static NSImage *tint(NSImage *self, SEL s, NSColor *c) {
    NSImage *plain = objc_getAssociatedObject(self, &UNTINTED) ?: self, *n = old_tint(plain, s, c);
    if (n && n != plain) objc_setAssociatedObject(n, &UNTINTED, plain, OBJC_ASSOCIATION_RETAIN);
    return n;
}

static id (*old_copyImage)(NSImage *, SEL, NSZone *);

static id copyImage(NSImage *self, SEL s, NSZone *z) {
    NSImage *n = old_copyImage(self, s, z), *plain = objc_getAssociatedObject(self, &UNTINTED);
    if (plain) objc_setAssociatedObject(n, &UNTINTED, plain, OBJC_ASSOCIATION_RETAIN);
    return n;
}

__attribute__((constructor)) static void tints(void) {
    Method c = class_getInstanceMethod([NSImage class], @selector(copyWithZone:));
    old_copyImage = (void *)method_setImplementation(c, (IMP)copyImage);
    Method m = class_getInstanceMethod([NSImage class], sel_getUid("_imageByApplyingTintColor:"));
    if (m) old_tint = (void *)method_setImplementation(m, (IMP)tint);
}
