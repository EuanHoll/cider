// Puts glyphs in place for scripts that join, reorder or combine letters (Arabic, Hebrew, Hindi, Thai, ...), with
// HarfBuzz. compat/shaping.m loads this library when the first such text appears.
#include <CoreText/CoreText.h>
#include <pthread.h>
#include <stdlib.h>
#include "hb.h"
#include "hb-ot.h"
#include "hb-raster.h"
#include <string.h>
#include "shape.h"

static void release(void *data) { CFRelease(data); }

static hb_blob_t *table(hb_face_t *face, hb_tag_t tag, void *font) {
    CFDataRef d = tag ? CTFontCopyTable(font, tag, 0) : NULL;
    return d ? hb_blob_create((const char *)CFDataGetBytePtr(d), CFDataGetLength(d), HB_MEMORY_MODE_READONLY, (void *)d,
                              release)
             : NULL;
}

// As wide as CoreText says, also for fonts that are changed by software
static hb_position_t advance(hb_font_t *f, void *font, hb_codepoint_t g, void *data) {
    CGGlyph glyph = g;
    return CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyph, NULL, 1) * SHAPE_UNIT;
}

#define KEPT 24 // the fonts used last; a page has only a few

static struct {
    CTFontRef font;
    hb_font_t *hb;
    unsigned used;
} kept[KEPT];

static hb_font_t *fontFor(CTFontRef font) {
    static unsigned now;
    static hb_font_funcs_t *funcs;
    int old = 0;
    now++;
    for (int i = 0; i < KEPT; i++) {
        if (kept[i].font == font) {
            kept[i].used = now;
            return kept[i].hb;
        }
        if (kept[i].used < kept[old].used) old = i;
    }
    if (!funcs) {
        funcs = hb_font_funcs_create();
        hb_font_funcs_set_glyph_h_advance_func(funcs, advance, NULL, NULL);
    }
    hb_face_t *face = hb_face_create_for_tables(table, (void *)font, NULL);
    hb_face_set_upem(face, CTFontGetUnitsPerEm(font));
    hb_font_t *plain = hb_font_create(face);
    int scale = CTFontGetSize(font) * SHAPE_UNIT;
    hb_font_set_scale(plain, scale, scale);
    hb_face_destroy(face);
    CFDictionaryRef v = CTFontCopyVariation(font);
    if (v) {
        CFIndex n = CFDictionaryGetCount(v);
        const void *k[n + 1], *x[n + 1];
        hb_variation_t set[n + 1];
        CFDictionaryGetKeysAndValues(v, k, x);
        for (CFIndex i = 0; i < n; i++) {
            int tag = 0;
            CFNumberGetValue(k[i], kCFNumberIntType, &tag);
            set[i].tag = tag;
            set[i].value = 0;
            CFNumberGetValue(x[i], kCFNumberFloatType, &set[i].value);
        }
        hb_font_set_variations(plain, set, n);
        CFRelease(v);
    }
    hb_font_t *hb = hb_font_create_sub_font(plain);
    hb_font_destroy(plain);
    hb_font_set_funcs(hb, funcs, (void *)font, NULL);
    if (kept[old].font) {
        hb_font_destroy(kept[old].hb);
        CFRelease(kept[old].font);
    }
    kept[old].font = CFRetain(font);
    kept[old].hb = hb;
    kept[old].used = now;
    return hb;
}

__attribute__((visibility("default"))) unsigned sow_shape(CTFontRef font, const UniChar *text, int length, int from,
                                                          int count, int rtl, int kerning, struct ShapedGlyph **out) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    // The text around it decides how the ends join
    hb_buffer_t *b = hb_buffer_create();
    hb_buffer_add_utf16(b, text, length, from, count);
    hb_buffer_set_direction(b, rtl ? HB_DIRECTION_RTL : HB_DIRECTION_LTR);
    hb_buffer_guess_segment_properties(b);
    hb_feature_t off = {HB_TAG('k', 'e', 'r', 'n'), 0, 0, (unsigned)-1};
    hb_shape(fontFor(font), b, &off, kerning ? 0 : 1);
    unsigned n;
    hb_glyph_info_t *g = hb_buffer_get_glyph_infos(b, &n);
    hb_glyph_position_t *p = hb_buffer_get_glyph_positions(b, &n);
    struct ShapedGlyph *r = *out = calloc(n + 1, sizeof *r);
    if (!r) n = 0;
    for (unsigned i = 0; i < n; i++)
        r[i] = (struct ShapedGlyph){g[i].codepoint, g[i].cluster, p[i].x_advance, p[i].x_offset, p[i].y_offset};
    hb_buffer_destroy(b);
    pthread_mutex_unlock(&lock);
    return n;
}

// 0: goes with the letters around it
__attribute__((visibility("default"))) unsigned sow_script(uint32_t c) {
    hb_script_t s = hb_unicode_script(hb_unicode_funcs_get_default(), c);
    return s == HB_SCRIPT_COMMON || s == HB_SCRIPT_INHERITED || s == HB_SCRIPT_UNKNOWN ? 0 : s;
}

__attribute__((visibility("default"))) int sow_color_glyph(CTFontRef font, unsigned glyph, double em,
                                                           struct ColorGlyph *out) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static CTFontRef last;
    static hb_font_t *hb;
    static hb_raster_paint_t *paint;
    pthread_mutex_lock(&lock);
    memset(out, 0, sizeof *out);
    if (last != font) { // there is one such font; its tables are large
        if (hb) {
            hb_font_destroy(hb);
            CFRelease(last);
        }
        last = CFRetain(font);
        hb_face_t *face = hb_face_create_for_tables(table, (void *)font, NULL);
        hb_face_set_upem(face, CTFontGetUnitsPerEm(font));
        hb = hb_font_create(face);
        hb_face_destroy(face);
    }
    hb_face_t *face = hb_font_get_face(hb);
    int has = hb_ot_color_glyph_has_paint(face, glyph) || hb_ot_color_glyph_get_layers(face, glyph, 0, NULL, NULL);
    hb_glyph_extents_t box;
    if (has && em > 0 && (paint || (paint = hb_raster_paint_create_or_fail()))) {
        hb_font_set_scale(hb, em * SHAPE_UNIT, em * SHAPE_UNIT);
        hb_raster_paint_reset(paint);
        hb_raster_paint_set_scale_factor(paint, SHAPE_UNIT, SHAPE_UNIT);
        if (hb_font_get_glyph_extents(hb, glyph, &box) && hb_raster_paint_set_glyph_extents(paint, &box)) {
            hb_raster_paint_glyph(paint, hb, glyph);
            hb_raster_image_t *i = hb_raster_paint_render(paint);
            hb_raster_extents_t e;
            if (i) hb_raster_image_get_extents(i, &e);
            if (i && e.width && e.height && (out->pixels = malloc((size_t)e.width * e.height * 4))) {
                out->x = e.x_origin;
                out->y = e.y_origin;
                out->width = e.width;
                out->height = e.height;
                const uint8_t *from = hb_raster_image_get_buffer(i);
                for (unsigned y = 0; y < e.height; y++) {
                    memcpy((char *)out->pixels + (size_t)y * e.width * 4, from + (size_t)(e.height - 1 - y) * e.stride,
                           e.width * 4);
                }
            }
            if (i) hb_raster_paint_recycle_image(paint, i);
        }
    }
    pthread_mutex_unlock(&lock);
    return has;
}
