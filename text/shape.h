#define SHAPE_UNIT 64 // positions are in 1/64 of a point
struct ShapedGlyph { unsigned glyph, index; int advance, x, y; }; // index: the UTF-16 unit in the text
// Shapes `count` units of `text` from `from`, one font, script and direction; the glyphs come from left to right. The caller frees *out.
unsigned sow_shape(CTFontRef font, const UniChar *text, int length, int from, int count, int rtl, int kerning, struct ShapedGlyph **out);
unsigned sow_script(uint32_t c);
