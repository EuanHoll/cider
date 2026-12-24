// Emoji in colour. Darling's CoreText draws outlines only and takes any font that has a character. Here emoji come
// from the computer's own colour font (Windows' Segoe UI Emoji, read where Windows keeps it), and libsow_text.dylib
// (text/) paints their layers into pictures.
#include "interpose.h"
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <unicode/ubrk.h>
#include <unicode/uchar.h>
#include "../text/shape.h"
#import "emoji.h"
typedef struct CGGState *GState;
extern GState CGContextGetGState(CGContextRef);
extern CGFontRef CGGStateGetFont(GState);
extern CGFloat CGGStateGetFontSize(GState), CGGStateGetAlpha(GState);
extern CGColorRef CGGStateGetFillColor(GState);
extern CFBitVectorRef CTFontCopyColorGlyphCoverage(CTFontRef);
extern CTFontSymbolicTraits CTFontGetPhysicalSymbolicTraits(CTFontRef);
extern CTFontRef CTFontCreateForCharactersWithLanguageAndOption(CTFontRef, const UniChar *, CFIndex, CFStringRef,
                                                                CFIndex option, CFIndex *covered),
    CTFontCreateForStringWithLanguage(CTFontRef, CFStringRef, CFRange, CFStringRef);

// nil: this computer has no such font
static NSString *name;
static typeof(&sow_color_glyph) paint;

static CTFontRef emoji(void) {
    static CTFontRef font;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CTFontRef f = CTFontCreateWithName(CFSTR("SegoeUIEmoji"), 16, NULL);
        NSString *n = [(id)CTFontCopyPostScriptName(f) autorelease];
        if (![n isEqual:@"SegoeUIEmoji"]) return;
        void *h = dlopen("/usr/local/lib/libsow_text.dylib", RTLD_LAZY);
        if (h) paint = dlsym(h, "sow_color_glyph");
        if (paint) {
            name = [n copy];
            font = f;
        }
    });
    return font;
}

// kept, as WebKit asks for each emoji
CTFontRef SOWEmojiFont(CGFloat size) {
    static NSMutableDictionary *all;
    if (!emoji()) return NULL;
    @synchronized(@"SOWEmojiFont") {
        if (!all) all = [NSMutableDictionary new];
        id f = all[@(size)];
        if (f) return (CTFontRef)f;
        if (all.count > 100) [all removeAllObjects];
        CTFontRef made = CTFontCreateCopyWithAttributes(emoji(), size, NULL, NULL);
        if (made) {
            all[@(size)] = (id)made;
            CFRelease(made);
        }
        return made;
    }
}

static UChar32 at(const UniChar *t, CFIndex n, CFIndex i, CFIndex *length) {
    if (i >= n) return 0;
    BOOL pair = i + 1 < n && CFStringIsSurrogateHighCharacter(t[i]) && CFStringIsSurrogateLowCharacter(t[i + 1]);
    *length = 1 + pair;
    return pair ? CFStringGetLongCharacterForSurrogatePair(t[i], t[i + 1]) : t[i];
}

// How many UTF-16 units the emoji at i has, with its skin colour and what is joined to it; 0: no emoji, or one that
// is to look like text.
CFIndex SOWEmojiLength(const UniChar *t, CFIndex n, CFIndex i) {
    UniChar next = i + 1 < n ? t[i + 1] : 0;
    if (t[i] < 0x231a && next != 0xfe0f && next != 0x20e3) return 0;
    CFIndex l = 0, m;
    UChar32 c = at(t, n, i, &l), d = at(t, n, i + l, &m);
    CFIndex from = i;
    // A key: 1️⃣
    if (c < 0x80)
        return !u_hasBinaryProperty(c, UCHAR_EMOJI) ? 0 : d == 0x20e3 ? 2 : i + 2 < n && t[i + 2] == 0x20e3 ? 3 : 0;
    if (c >= 0x1f1e6 && c <= 0x1f1ff) return d >= 0x1f1e6 && d <= 0x1f1ff ? 4 : 2; // a flag
    if (d == 0xfe0e ||
        !(u_hasBinaryProperty(c, UCHAR_EMOJI_PRESENTATION) || (d == 0xfe0f && u_hasBinaryProperty(c, UCHAR_EMOJI))))
        return 0;
    for (;;) {
        i += l;
        while ((d = at(t, n, i, &m)) == 0xfe0f || d == 0x20e3 || (d >= 0x1f3fb && d <= 0x1f3ff) ||
               (d >= 0xe0020 && d <= 0xe007f))
            i += m;
        if (d != 0x200d || !(c = at(t, n, i + 1, &l)) || !u_hasBinaryProperty(c, UCHAR_EMOJI)) return i - from;
        i++;
    }
}

static CTFontRef forCharacters(CTFontRef font, const UniChar *t, CFIndex n, CFStringRef language, CFIndex option,
                               CFIndex *covered) {
    CFIndex all = 0, l;
    while (font && t && all < n && (l = SOWEmojiLength(t, n, all)))
        all += l;
    CTFontRef f = all ? SOWEmojiFont(CTFontGetSize(font)) : NULL;
    if (!f) return CTFontCreateForCharactersWithLanguageAndOption(font, t, n, language, option, covered);
    if (covered) *covered = all;
    return CFRetain(f);
}

static CTFontRef forStringIn(CTFontRef font, CFStringRef s, CFRange r, CFStringRef language) {
    UniChar t[32];
    CFIndex n = MIN(r.length, 32);
    if (font && s && n > 0 && r.location >= 0 && r.location + n <= CFStringGetLength(s)) {
        CFStringGetCharacters(s, CFRangeMake(r.location, n), t);
        CTFontRef f = SOWEmojiLength(t, n, 0) ? SOWEmojiFont(CTFontGetSize(font)) : NULL;
        if (f) return CFRetain(f);
    }
    return CTFontCreateForStringWithLanguage(font, s, r, language);
}

static CTFontRef forString(CTFontRef font, CFStringRef s, CFRange r) { return forStringIn(font, s, r, NULL); }

// Whether a font (CGFont or CTFont) is the emoji font, remembered with the font: this is asked for all text that is
// drawn.
static BOOL isEmoji(const void *font, CFStringRef (*nameOf)(const void *)) {
    static char key;
    if (!font || !emoji()) return NO;
    NSNumber *is = objc_getAssociatedObject((id)font, &key);
    if (!is) {
        is = @([[(id)nameOf(font) autorelease] isEqual:name]);
        objc_setAssociatedObject((id)font, &key, is, OBJC_ASSOCIATION_RETAIN);
    }
    return is.boolValue;
}

#define IS_EMOJI(f) isEmoji(f, (void *)CTFontCopyPostScriptName)

static CTFontSymbolicTraits traits(CTFontRef f) {
    return CTFontGetSymbolicTraits(f) | (IS_EMOJI(f) ? kCTFontTraitColorGlyphs : 0);
}

static CTFontSymbolicTraits physicalTraits(CTFontRef f) {
    return CTFontGetPhysicalSymbolicTraits(f) | (IS_EMOJI(f) ? kCTFontTraitColorGlyphs : 0);
}

static CFBitVectorRef coverage(CTFontRef f) {
    if (!IS_EMOJI(f)) return CTFontCopyColorGlyphCoverage(f);
    static CFBitVectorRef all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFIndex n = CTFontGetGlyphCount(emoji());
        CFMutableBitVectorRef v = CFBitVectorCreateMutable(NULL, n);
        CFBitVectorSetCount(v, n);
        struct ColorGlyph g;
        for (CFIndex i = 0; i < n; i++)
            if (paint(emoji(), i, 0, &g)) CFBitVectorSetBitAtIndex(v, i, 1);
        all = v;
    });
    return CFRetain(all);
}

// place: in pixels, from the glyph's origin, y up
@interface SOWGlyph : NSObject {
@public
    CGImageRef image;
    CGRect place;
}
@end

@implementation SOWGlyph

- (void)dealloc {
    CGImageRelease(image);
    [super dealloc];
}

@end

static void done(void *info, const void *data, size_t size) { free((void *)data); }

// quarters: of a pixel, for an em
static SOWGlyph *picture(CGGlyph glyph, int quarters) {
    static NSMutableDictionary *kept;
    NSNumber *k = @((uint64_t)quarters << 16 | glyph);
    @synchronized(@"SOWGlyph") {
        if (!kept) kept = [NSMutableDictionary new];
        SOWGlyph *g = kept[k];
        if (g) return [[g retain] autorelease];
        if (kept.count > 600) [kept removeAllObjects];
        struct ColorGlyph c;
        g = [[SOWGlyph new] autorelease];
        kept[k] = g;
        if (!paint(emoji(), glyph, quarters / 4., &c) || !c.pixels) return g;
        CGDataProviderRef p = CGDataProviderCreateWithData(NULL, c.pixels, (size_t)c.width * c.height * 4, done);
        CGColorSpaceRef s = CGColorSpaceCreateDeviceRGB();
        g->image = CGImageCreate(c.width, c.height, 8, 32, c.width * 4, s,
                                 kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, p, NULL, true,
                                 kCGRenderingIntentDefault);
        g->place = CGRectMake(c.x, c.y, c.width, c.height);
        CGColorSpaceRelease(s);
        CGDataProviderRelease(p);
        return g;
    }
}

extern BOOL SOWShadowed(CGContextRef c, CGRect where, void (^paint)(void)); // painting.m

static void show(CGContextRef c, const CGGlyph *glyphs, const CGPoint *positions, size_t count) {
    if (c && glyphs && positions && count && !CGContextGetDelegate(c) && CGContextGetGState(c)) {
        CGAffineTransform all =
            CGAffineTransformConcat(CGContextGetTextMatrix(c), CGContextGetUserSpaceToDeviceSpaceTransform(c));
        double size = 2 * CGGStateGetFontSize(CGContextGetGState(c)) * sqrt(fabs(all.a * all.d - all.b * all.c)) + 2;
        CGRect r = CGRectNull;
        for (size_t i = 0; i < count; i++) {
            CGPoint p = CGPointApplyAffineTransform(positions[i], all);
            r = CGRectUnion(r, CGRectMake(p.x - size, p.y - size, 2 * size, 2 * size));
        }
        if (SOWShadowed(c, r, ^{ show(c, glyphs, positions, count); })) return;
    }
    if (!c || !glyphs || !positions) return;
    GState state = CGContextGetGState(c);
    struct ColorGlyph asked;
    // All but the glyphs that are none
    if (!state || CGContextGetDelegate(c) || !isEmoji(CGGStateGetFont(state), (void *)CGFontCopyPostScriptName)) {
        for (size_t i = 0, n; i < count; i += n) {
            for (n = 0; i + n < count && glyphs[i + n] != 0xffff; n++)
                ;
            if (n)
                CGContextShowGlyphsAtPositions(c, glyphs + i, positions + i, n);
            else
                n = 1;
        }
        return;
    }
    // The letters of a flag
    for (size_t i = 0; i < count; i++) {
        if (glyphs[i] != 0xffff && !paint(emoji(), glyphs[i], 0, &asked))
            CGContextShowGlyphsAtPositions(c, glyphs + i, positions + i, 1);
    }
    CGAffineTransform text = CGContextGetTextMatrix(c), page = CGContextGetCTM(c),
                      all = CGAffineTransformConcat(text, page);
    double scale = sqrt(fabs(all.a * all.d - all.b * all.c));
    if (scale < 1e-6) return;
    CGColorRef fill = CGGStateGetFillColor(state);
    CGFloat alpha = CGGStateGetAlpha(state) * (fill ? CGColorGetAlpha(fill) : 1);
    int em = lround(MIN(CGGStateGetFontSize(state) * scale, 1000) * 4);
    double fit = CGGStateGetFontSize(state) * scale / (em / 4.);
    // From here on in pixels
    CGContextSaveGState(c);
    CGContextConcatCTM(c, CGAffineTransformInvert(page));
    CGContextSetAlpha(c, alpha);
    for (size_t i = 0; em && i < count; i++) {
        @autoreleasepool {
            SOWGlyph *g = picture(glyphs[i], em);
            if (!g->image) continue;
            CGPoint p = CGPointApplyAffineTransform(positions[i], all);
            double k = fit / scale;
            // Whole points keep an upright picture sharp
            CGAffineTransform m = {all.a * k, all.b * k, all.c * k, all.d * k, p.x, p.y};
            if (fabs(m.b) < 1e-3 && fabs(m.c) < 1e-3) {
                m.tx = round(p.x);
                m.ty = round(p.y);
            }
            CGContextSaveGState(c);
            CGContextConcatCTM(c, m);
            CGContextDrawImage(c, g->place, g->image);
            CGContextRestoreGState(c);
        }
    }
    CGContextRestoreGState(c);
}

// AppKit's text
static void showAdvances(CGContextRef c, const CGGlyph *glyphs, const CGSize *advances, size_t count) {
    GState state = c && glyphs && advances && count < 1 << 16 ? CGContextGetGState(c) : NULL;
    if (!state || !isEmoji(CGGStateGetFont(state), (void *)CGFontCopyPostScriptName))
        return CGContextShowGlyphsWithAdvances(c, glyphs, advances, count);
    CGPoint *at = calloc(count + 1, sizeof *at);
    for (size_t i = 0; i < count; i++)
        at[i + 1] = CGPointMake(at[i].x + advances[i].width, at[i].y + advances[i].height);
    show(c, glyphs, at, count);
    CGPoint end = CGPointApplyAffineTransform(at[count], CGContextGetTextMatrix(c));
    CGContextSetTextPosition(c, end.x, end.y);
    free(at);
}

INTERPOSE(showAdvances, CGContextShowGlyphsWithAdvances);
// WebKit gives the second half of a character of two UTF-16 units glyph 0 without a width; Darling makes an empty box
// of it. 0xffff: no glyph.
extern CGSize CTFontShapeGlyphs(CTFontRef, CGGlyph *, CGSize *, CGPoint *, CFIndex *, const UniChar *, CFIndex,
                                CFOptionFlags, CFStringRef,
                                void (^)(CFRange, CGGlyph **, CGSize **, CGPoint **, CFIndex **));

static CGSize shaped(CTFontRef f, CGGlyph *g, CGSize *a, CGPoint *o, CFIndex *x, const UniChar *t, CFIndex n,
                     CFOptionFlags options, CFStringRef language,
                     void (^more)(CFRange, CGGlyph **, CGSize **, CGPoint **, CFIndex **)) {
    for (CFIndex i = 0; g && a && i < n; i++)
        if (!g[i] && !a[i].width) g[i] = 0xffff;
    CGSize s = CTFontShapeGlyphs(f, g, a, o, x, t, n, options, language, more);
    for (CFIndex i = 0; g && a && i < n; i++)
        if (g[i] == 0xffff) a[i] = CGSizeZero;
    return s;
}

INTERPOSE(shaped, CTFontShapeGlyphs);
// Joined emoji are one character for the cursor and for WebKit's choice of fonts. CoreFoundation knows only the
// oldest of them, ICU all.
extern CFRange CFStringGetRangeOfCharacterClusterAtIndex(CFStringRef, CFIndex, CFIndex type);

static CFRange whole(CFStringRef s, CFIndex at, CFRange own) {
    enum { Around = 128 };

    UniChar t[2 * Around];
    CFIndex n = CFStringGetLength(s), from = MAX(own.location - Around, 0), end = MIN(own.location + Around, n);
    BOOL near = NO;
    if (own.location < 0 || at < own.location || at >= end) return own;
    for (CFIndex i = MAX(own.location - 1, 0); i < MIN(own.location + own.length + 1, n) && !near; i++) {
        UniChar c = CFStringGetCharacterAtIndex(s, i);
        near = c == 0x200d || (c >= 0xd83c && c <= 0xd83e);
    }
    if (!near) return own;
    CFStringGetCharacters(s, CFRangeMake(from, end - from), t);
    UErrorCode e = U_ZERO_ERROR;
    UBreakIterator *b = ubrk_open(UBRK_CHARACTER, "en", t, end - from, &e);
    if (U_FAILURE(e)) return own;
    int32_t last = ubrk_following(b, at - from), first = ubrk_previous(b);
    ubrk_close(b);
    return last > first && first >= 0 && last - first > own.length ? CFRangeMake(from + first, last - first) : own;
}

static CFRange composed(CFStringRef s, CFIndex i) {
    CFRange r = CFStringGetRangeOfComposedCharactersAtIndex(s, i);
    return whole(s, i, r);
}

static CFRange cluster(CFStringRef s, CFIndex i, CFIndex type) {
    CFRange r = CFStringGetRangeOfCharacterClusterAtIndex(s, i, type);
    return whole(s, i, r);
}

INTERPOSE(composed, CFStringGetRangeOfComposedCharactersAtIndex);
INTERPOSE(cluster, CFStringGetRangeOfCharacterClusterAtIndex);
INTERPOSE(forCharacters, CTFontCreateForCharactersWithLanguageAndOption);
INTERPOSE(forStringIn, CTFontCreateForStringWithLanguage);
INTERPOSE(forString, CTFontCreateForString);
INTERPOSE(traits, CTFontGetSymbolicTraits);
INTERPOSE(physicalTraits, CTFontGetPhysicalSymbolicTraits);
INTERPOSE(coverage, CTFontCopyColorGlyphCoverage);
INTERPOSE(show, CGContextShowGlyphsAtPositions);
