// Darling's CoreText places one glyph for each character, from left to right. Lines with letters that join, reorder
// or combine (Arabic, Hebrew, Hindi, Thai, ..., and accents that are characters of their own) get their runs made
// anew here, by libsow_text.dylib (text/).
#include "interpose.h"
#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>
#include <CoreFoundation/CFRuntime.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <unicode/ubidi.h>
#include "../text/shape.h"
#import "emoji.h"

// Darling's CTLine and CTRun
struct Object {
    CFRuntimeBase base;
    CFMutableDictionaryRef values;
};

#define VALUES(x) ((NSMutableDictionary *)((struct Object *)(x))->values)
static NSString *const Status = @"SOWStatus", *const Origins = @"SOWOrigins";

enum { RightToLeft = 1, NonMonotonic = 2, HasOrigins = 16 };

static BOOL needsShaping(const UniChar *t, CFIndex n) {
    for (CFIndex i = 0; i < n; i++) {
        UniChar c = t[i];
        if (SOWEmojiLength(t, n, i) || c >= 0x300 && c < 0x370 || (c >= 0x1ab0 && c < 0x1b00) ||
            (c >= 0x1dc0 && c < 0x1e00) || (c >= 0x20d0 && c < 0x2100) || (c >= 0xfe20 && c < 0xfe30) ||
            c >= 0x590 && (c < 0x10a0 || (c >= 0x1780 && c < 0x18b0) || (c >= 0x1900 && c < 0x1c80) ||
                           (c >= 0xa800 && c < 0xabff) || (c >= 0xfb1d && c < 0xfe00) || (c >= 0xfe70 && c < 0xfeff)))
            return YES;
    }
    return NO;
}

struct Piece {
    CFIndex from, count;
    UBiDiLevel level;
    unsigned script;
    CTRunRef run;
    CTFontRef font;
};

static void shape(CTLineRef line, int forced) {
    static typeof(&sow_shape) shaper;
    static typeof(&sow_script) script;
    static dispatch_once_t once;
    NSString *string = [VALUES(line)[@"KTLineAttributedString"] string];
    CFRange range = CTLineGetStringRange(line);
    if (range.length <= 0 || range.length > 1 << 20) return;
    UniChar *t = malloc(range.length * sizeof *t);
    [string getCharacters:t range:NSMakeRange(range.location, range.length)];
    if (forced <= 0 && !needsShaping(t, range.length)) {
        free(t);
        return;
    }
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/local/lib/libsow_text.dylib", RTLD_LAZY);
        if (h) {
            shaper = dlsym(h, "sow_shape");
            script = dlsym(h, "sow_script");
        } else {
            fprintf(stderr, "[text] %s\n", dlerror());
        }
    });
    if (!shaper) {
        free(t);
        return;
    }

    // The direction of each character.
    UBiDiLevel *levels = malloc(range.length);
    memset(levels, forced > 0, range.length);
    if (forced < 0) {
        UErrorCode e = U_ZERO_ERROR;
        UBiDi *b = ubidi_openSized(range.length, 0, &e);
        ubidi_setPara(b, t, range.length, UBIDI_DEFAULT_LTR, NULL, &e);
        const UBiDiLevel *l = U_SUCCESS(e) ? ubidi_getLevels(b, &e) : NULL;
        if (l && U_SUCCESS(e)) memcpy(levels, l, range.length);
        ubidi_close(b);
    }
    // Pieces of one direction, script and font. A character that the font lacks has a run of its own with another
    // font; these are joined again.
    NSArray *runs = VALUES(line)[@"KTLineRuns"];
    struct Piece *p = calloc(range.length + 1, sizeof *p);
    CFIndex n = 0, next = 0;
    for (id r in runs) {
        CFRange own = CTRunGetStringRange((CTRunRef)r);
        own.location -= range.location;
        CTFontRef font =
            (CTFontRef)[(NSDictionary *)CTRunGetAttributes((CTRunRef)r) objectForKey:(id)kCTFontAttributeName];
        for (CFIndex i = own.location; i < own.location + own.length && i < range.length; i++) {
            // With all that is joined to it
            if (i < next) continue;
            CFIndex e = SOWEmojiLength(t, range.length, i);
            CTFontRef color = e && font ? SOWEmojiFont(CTFontGetSize(font)) : NULL;
            if (color) {
                struct Piece *l = n ? p + n - 1 : NULL;
                next = i + e;
                if (l && l->from + l->count == i && l->level == levels[i] && l->font == color)
                    l->count += e;
                else
                    p[n++] = (struct Piece){i, e, levels[i], 0, (CTRunRef)r, color};
                continue;
            }
            BOOL pair = i + 1 < range.length && CFStringIsSurrogateHighCharacter(t[i]) &&
                        CFStringIsSurrogateLowCharacter(t[i + 1]);
            unsigned s = script(pair ? CFStringGetLongCharacterForSurrogatePair(t[i], t[i + 1]) : t[i]);
            struct Piece *l = n ? p + n - 1 : NULL;
            if (l && l->from + l->count == i && l->level == levels[i] && (!s || !l->script || s == l->script) &&
                (l->run == (CTRunRef)r || (l->font && font && CFEqual(l->font, font)))) {
                l->count++;
                if (s) l->script = s;
            } else {
                p[n++] = (struct Piece){i, 1, levels[i], s, (CTRunRef)r, font};
            }
            if (pair) {
                p[n - 1].count++;
                i++;
            }
        }
    }
    int32_t *order = malloc((n + 1) * sizeof *order);
    UBiDiLevel *each = malloc(n + 1);
    for (CFIndex i = 0; i < n; i++)
        each[i] = p[i].level;
    ubidi_reorderVisual(each, n, order);

    NSMutableArray *made = [NSMutableArray array];
    CGFloat width = 0;
    for (CFIndex k = 0; k < n; k++) {
        struct Piece q = p[order[k]];
        BOOL rtl = q.level & 1, origins = NO;
        struct ShapedGlyph *g = NULL;
        NSDictionary *a = (id)CTRunGetAttributes(q.run);
        if (!q.font) continue;
        unsigned c = shaper(q.font, t, range.length, q.from, q.count, rtl, !a[(id)kCTKernAttributeName], &g);
        CGGlyph *glyphs = calloc(c + 1, sizeof *glyphs);
        CGPoint *at = calloc(c + 1, sizeof *at), *shift = calloc(c + 1, sizeof *shift);
        CGSize *advances = calloc(c + 1, sizeof *advances);
        CFIndex *indices = calloc(c + 1, sizeof *indices);
        CGFloat start = width;
        const double u = SHAPE_UNIT;
        for (unsigned i = 0; i < c; i++) {
            glyphs[i] = g[i].glyph;
            advances[i].width = g[i].advance / u;
            shift[i] = CGPointMake(g[i].x / u, g[i].y / u);
            origins |= g[i].x || g[i].y;
            indices[i] = range.location + g[i].index;
            at[i] = CGPointMake(width + shift[i].x, shift[i].y);
            width += advances[i].width;
        }
        NSMutableDictionary *d = [[VALUES(q.run) mutableCopy] autorelease];
        d[@"KTRunGlyphs"] = [NSData dataWithBytes:glyphs length:c * sizeof *glyphs];
        d[@"KTRunPositions"] = [NSData dataWithBytes:at length:c * sizeof *at];
        d[@"KTRunAdvances"] = [NSData dataWithBytes:advances length:c * sizeof *advances];
        d[@"KTRunIndices"] = [NSData dataWithBytes:indices length:c * sizeof *indices];
        d[@"KTRunGlyphCount"] = @(c);
        d[@"KTRunRangeLocation"] = @(range.location + q.from);
        d[@"KTRunRangeLength"] = @(q.count);
        d[@"KTRunWidth"] = @(width - start);
        if (q.font != (CTFontRef)a[(id)kCTFontAttributeName]) {
            NSMutableDictionary *b = [[a mutableCopy] autorelease];
            b[(id)kCTFontAttributeName] = (id)q.font;
            d[@"KTRunAttributes"] = b;
        }
        d[Status] = @((rtl ? RightToLeft : 0) | (origins ? HasOrigins : 0));
        if (origins) d[Origins] = [NSData dataWithBytes:shift length:c * sizeof *shift];
        struct Object *o = (void *)_CFRuntimeCreateInstance(kCFAllocatorDefault, CFGetTypeID(q.run),
                                                            sizeof *o - sizeof(CFRuntimeBase), NULL);
        o->values = (CFMutableDictionaryRef)[d retain];
        [made addObject:(id)o];
        CFRelease(o);
        free(g);
        free(glyphs);
        free(at);
        free(shift);
        free(advances);
        free(indices);
    }
    if (made.count) {
        VALUES(line)[@"KTLineRuns"] = made;
        VALUES(line)[@"KTLineWidth"] = @(width);
    }
    free(order);
    free(each);
    free(p);
    free(levels);
    free(t);
}

static CTLineRef typesetterLine(CTTypesetterRef ts, CFRange range) {
    CTLineRef line = CTTypesetterCreateLine(ts, range);
    if (!line) return line;
    static Ivar options;
    if (!options) options = class_getInstanceVariable(object_getClass((id)ts), "_options");
    id forced = options ? [*(NSDictionary **)((char *)ts + ivar_getOffset(options))
                              objectForKey:(id)kCTTypesetterOptionForcedEmbeddingLevel]
                        : nil;
    shape(line, forced ? [forced intValue] & 1 : -1);
    return line;
}

static CTLineRef attributedLine(CFAttributedStringRef s) {
    CTLineRef line = CTLineCreateWithAttributedString(s);
    if (line) shape(line, -1);
    return line;
}

typedef const UniChar *(*Provider)(CFIndex, CFIndex *, CFDictionaryRef *, void *);
typedef void (*Dispose)(const UniChar *, void *);
extern CTLineRef CTLineCreateWithUniCharProvider(Provider, Dispose, void *);
extern CGSize CTRunGetInitialAdvance(CTRunRef);

static CTLineRef providedLine(Provider p, Dispose d, void *c) {
    CTLineRef line = CTLineCreateWithUniCharProvider(p, d, c);
    if (line) shape(line, -1);
    return line;
}

static CTRunStatus status(CTRunRef run) { return run ? [VALUES(run)[Status] intValue] : 0; }

static void origins(CTRunRef run, CFRange range, CGSize *advances, CGPoint *to) {
    if (!run || !VALUES(run)[Status]) return CTRunGetBaseAdvancesAndOrigins(run, range, advances, to);
    if (advances) CTRunGetAdvances(run, range, advances);
    CFIndex n = CTRunGetGlyphCount(run);
    if (!range.length) range.length = n - range.location;
    const CGPoint *from = [VALUES(run)[Origins] bytes];
    for (CFIndex i = 0; to && i < range.length; i++)
        to[i] = from && range.location + i < n ? from[range.location + i] : CGPointZero;
}

static CGSize initialAdvance(CTRunRef run) {
    const CGPoint *o = run && CTRunGetGlyphCount(run) ? [VALUES(run)[Origins] bytes] : NULL;
    return o ? CGSizeMake(o->x, o->y) : CTRunGetInitialAdvance(run);
}

INTERPOSE(typesetterLine, CTTypesetterCreateLine);
INTERPOSE(attributedLine, CTLineCreateWithAttributedString);
INTERPOSE(providedLine, CTLineCreateWithUniCharProvider);
INTERPOSE(initialAdvance, CTRunGetInitialAdvance);
INTERPOSE(status, CTRunGetStatus);
INTERPOSE(origins, CTRunGetBaseAdvancesAndOrigins);

// Two CTFonts made alike are equal. WebKit counts on it: letters with "different" fonts are never shaped together.
static BOOL fontsEqual(id a, SEL s, id b) {
    if (a == b) return YES;
    if (![b isKindOfClass:objc_getClass("KTFont")] || [a hash] != [b hash]) return NO;
    CGAffineTransform m = CTFontGetMatrix((CTFontRef)a), n = CTFontGetMatrix((CTFontRef)b);
    if (CTFontGetSize((CTFontRef)a) != CTFontGetSize((CTFontRef)b) || !CGAffineTransformEqualToTransform(m, n))
        return NO;
    id d = [(id)CTFontCopyFontDescriptor((CTFontRef)a) autorelease],
       e = [(id)CTFontCopyFontDescriptor((CTFontRef)b) autorelease];
    return [d isEqual:e];
}

static NSUInteger fontHash(id self, SEL s) {
    static char key;
    NSNumber *h = objc_getAssociatedObject(self, &key);
    if (!h) {
        NSString *n = [(id)CTFontCopyPostScriptName((CTFontRef)self) autorelease];
        h = @(n.hash ^ (NSUInteger)(CTFontGetSize((CTFontRef)self) * 64));
        objc_setAssociatedObject(self, &key, h, OBJC_ASSOCIATION_RETAIN);
    }
    return h.unsignedIntegerValue;
}

__attribute__((constructor)) static void SOWInstallFontEquality(void) {
    Class c = objc_getClass("KTFont");
    if (!c) return;
    class_addMethod(c, @selector(isEqual:), (IMP)fontsEqual, "c@:@");
    class_addMethod(c, @selector(hash), (IMP)fontHash, "Q@:");
}

// Three functions of Apple's text library that Darling answers by ending the program. Safari's favourites bar asks
// for the first.
extern CTLineRef CTLineCreateWithString(CFStringRef, CFDictionaryRef),
    CTLineCreateTruncatedLineWithTokenHandler(CTLineRef, double, CTLineTruncationType,
                                              CTLineRef (^)(CFIndex, CFDictionaryRef));
extern bool CTLineIsRightToLeft(CTLineRef);

static CTLineRef stringLine(CFStringRef t, CFDictionaryRef how) {
    if (!t) return NULL;
    NSMutableDictionary *d = how ? [[(NSDictionary *)how mutableCopy] autorelease] : [NSMutableDictionary dictionary];
    if (!d[(id)kCTFontAttributeName])
        d[(id)kCTFontAttributeName] = [(id)CTFontCreateWithName(CFSTR("Helvetica"), 12, NULL) autorelease];
    CFAttributedStringRef a = CFAttributedStringCreate(NULL, t, (CFDictionaryRef)d);
    CTLineRef l = a ? attributedLine(a) : NULL;
    if (!l) fprintf(stderr, "[gap] no line for a text of %ld letters\n", CFStringGetLength(t));
    if (a) CFRelease(a);
    return l;
}

static CTLineRef shortLine(CTLineRef l, double width, CTLineTruncationType kind,
                           CTLineRef (^token)(CFIndex, CFDictionaryRef)) {
    CFArrayRef runs = CTLineGetGlyphRuns(l);
    CFIndex n = CFArrayGetCount(runs);
    CFDictionaryRef how =
        n ? CTRunGetAttributes((CTRunRef)CFArrayGetValueAtIndex(runs, kind == kCTLineTruncationStart ? 0 : n - 1))
          : NULL;
    CTLineRef dots = token ? token(CTLineGetStringRange(l).length, how) : NULL,
              mine = dots ? NULL : stringLine(CFSTR("\u2026"), how),
              r = CTLineCreateTruncatedLine(l, width, kind, dots ?: mine);
    if (mine) CFRelease(mine);
    return r;
}

static bool leftward(CTLineRef l) {
    CFArrayRef runs = CTLineGetGlyphRuns(l);
    for (CFIndex i = 0; i < CFArrayGetCount(runs); i++)
        if (!(CTRunGetStatus((CTRunRef)CFArrayGetValueAtIndex(runs, i)) & kCTRunStatusRightToLeft)) return false;
    return CFArrayGetCount(runs) > 0;
}

// a view that is drawn without a window has no context: no picture then, as on the Mac
static CGImageRef pictureOf(CGContextRef c) { return c ? CGBitmapContextCreateImage(c) : NULL; }

INTERPOSE(pictureOf, CGBitmapContextCreateImage);
INTERPOSE(stringLine, CTLineCreateWithString);
INTERPOSE(shortLine, CTLineCreateTruncatedLineWithTokenHandler);
INTERPOSE(leftward, CTLineIsRightToLeft);
