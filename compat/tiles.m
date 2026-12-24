// CGContextDrawTiledImage does nothing in Darling, so no web page had a repeated background picture or gradient.
#include "interpose.h"
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <string.h>
#include <sys/param.h>

// Many small tiles would be slow one by one: a picture of across * down of them.
static CGImageRef sheet(CGImageRef image, size_t across, size_t down) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, w * across, h * down, 8, 0, rgb,
                                           kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(rgb);
    if (!c) return NULL;
    // The last rows in memory; the others are copies: the shadows of boxes have tiles one pixel wide, hundreds of
    // them
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
    uint8_t *p = CGBitmapContextGetData(c);
    size_t row = CGBitmapContextGetBytesPerRow(c), wide = w * 4, all = wide * across;
    if (!p) {
        CGContextRelease(c);
        return NULL;
    }
    for (size_t y = h * (down - 1); y < h * down; y++) {
        for (size_t x = wide; x < all; x *= 2)
            memcpy(p + y * row + x, p + y * row, MIN(x, all - x));
    }
    for (size_t y = 0; y < h * (down - 1); y++)
        memcpy(p + y * row, p + (h * (down - 1) + y % h) * row, all);
    CGImageRef r = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return r;
}

static void drawTiled(CGContextRef c, CGRect tile, CGImageRef image) {
    tile = CGRectStandardize(tile);
    CGRect clip = c ? CGContextGetClipBoundingBox(c) : CGRectNull;
    if (!image || CGRectIsEmpty(clip) || CGRectIsInfinite(clip) || !(tile.size.width > 0) || !(tile.size.height > 0))
        return;
    double w = tile.size.width, h = tile.size.height, x0 = floor((clip.origin.x - tile.origin.x) / w),
           y0 = floor((clip.origin.y - tile.origin.y) / h), nx = ceil((CGRectGetMaxX(clip) - tile.origin.x) / w) - x0,
           ny = ceil((CGRectGetMaxY(clip) - tile.origin.y) / h) - y0;
    size_t iw = CGImageGetWidth(image), ih = CGImageGetHeight(image), across = 1, down = 1;
    if (!iw || !ih || !(nx * ny < 1e9)) return;
    CGImageRef big = NULL;
    if (nx * ny > 12) {
        across = MAX(1, MIN(512 / iw, nx));
        down = MAX(1, MIN(512 / ih, ny));
        if (across * down > 1 && !(big = sheet(image, across, down))) across = down = 1;
    }
    // Or thin lines show where two tiles meet
    CGContextSaveGState(c);
    CGContextSetShouldAntialias(c, false);
    for (double y = 0; y < ny; y += down) {
        for (double x = 0; x < nx; x += across) {
            CGContextDrawImage(
                c, CGRectMake(tile.origin.x + (x0 + x) * w, tile.origin.y + (y0 + y) * h, w * across, h * down),
                big ?: image);
        }
    }
    CGContextRestoreGState(c);
    CGImageRelease(big);
}

INTERPOSE(drawTiled, CGContextDrawTiledImage);
