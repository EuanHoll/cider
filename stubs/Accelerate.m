// Pixel conversions WebKit uses for canvases and screenshots.
typedef unsigned char u8;
struct image { u8 *data; unsigned long height, width, rowBytes; };
#define EACH_PIXEL(...) \
    for (unsigned long y = 0; y < to->height; y++) { const u8 *s = from->data + y * from->rowBytes; u8 *d = to->data + y * to->rowBytes; \
        for (unsigned long x = 0; x < to->width; x++, s += 4, d += 4) { __VA_ARGS__ } } return 0;

PROVIDE_C(long, unpremultiply, "_vImageUnpremultiplyData_RGBA8888", (const struct image *from, const struct image *to, unsigned flags)) {
    EACH_PIXEL(unsigned a = s[3]; for (int i = 0; i < 3; i++) { unsigned v = a ? (s[i] * 255 + a / 2) / a : 0; d[i] = v > 255 ? 255 : v; } d[3] = a;)
}
PROVIDE_C(long, premultiply, "_vImagePremultiplyData_RGBA8888", (const struct image *from, const struct image *to, unsigned flags)) {
    EACH_PIXEL(unsigned a = s[3]; for (int i = 0; i < 3; i++) d[i] = (s[i] * a + 127) / 255; d[3] = a;)
}
// Bit 3 of a mask stands for the first channel.
PROVIDE_C(long, permuteInsert, "_vImagePermuteChannelsWithMaskedInsert_ARGB8888", (const struct image *from, const struct image *to, const u8 map[4], u8 mask, const u8 color[4], unsigned flags)) {
    EACH_PIXEL(u8 p[4]; for (int i = 0; i < 4; i++) p[i] = s[i]; for (int i = 0; i < 4; i++) d[i] = mask & (8 >> i) ? color[i] : p[map[i]];)
}
PROVIDE_C(long, overwriteScalar, "_vImageOverwriteChannelsWithScalar_ARGB8888", (u8 scalar, const struct image *from, const struct image *to, u8 mask, unsigned flags)) {
    EACH_PIXEL(for (int i = 0; i < 4; i++) d[i] = mask & (8 >> i) ? scalar : s[i];)
}
