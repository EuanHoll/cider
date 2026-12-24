// See shape.c.
#define SHAPE_UNIT 64 // positions are in 1/64 of a point

// index: the UTF-16 unit in the text
struct ShapedGlyph {
    unsigned glyph, index;
    int advance, x, y;
};

// Shapes `count` units of `text` from `from`, one font, script and direction; the glyphs come from left to right. The
// caller frees *out.
unsigned sow_shape(CTFontRef font, const UniChar *text, int length, int from, int count, int rtl, int kerning,
                   struct ShapedGlyph **out);
unsigned sow_script(uint32_t c);

// A glyph of a font with coloured layers, painted `em` pixels large: premultiplied BGRA, the top row first; x, y: the
// lower left corner, from the glyph's origin in pixels, y up. 0: the glyph has no colours. em 0: only asks. The
// caller frees the pixels, which are NULL for an empty glyph.
struct ColorGlyph {
    int x, y;
    unsigned width, height;
    void *pixels;
};

int sow_color_glyph(CTFontRef font, unsigned glyph, double em, struct ColorGlyph *out);
