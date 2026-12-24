// Pixel conversions WebKit uses for canvases and screenshots.
typedef unsigned char u8;

struct image {
    u8 *data;
    unsigned long height, width, rowBytes;
};

#define EACH_PIXEL(...)                                                 \
    for (unsigned long y = 0; y < to->height; y++) {                    \
        const u8 *s = from->data + y * from->rowBytes;                  \
        u8 *d = to->data + y * to->rowBytes;                            \
        for (unsigned long x = 0; x < to->width; x++, s += 4, d += 4) { \
            __VA_ARGS__                                                 \
        }                                                               \
    }                                                                   \
    return 0;

PROVIDE_C(long, unpremultiply, "_vImageUnpremultiplyData_RGBA8888",
          (const struct image *from, const struct image *to, unsigned flags)) {
    EACH_PIXEL(unsigned a = s[3]; for (int i = 0; i < 3; i++) {
        unsigned v = a ? (s[i] * 255 + a / 2) / a : 0;
        d[i] = v > 255 ? 255 : v;
    } d[3] = a;)
}

PROVIDE_C(long, premultiply, "_vImagePremultiplyData_RGBA8888",
          (const struct image *from, const struct image *to, unsigned flags)) {
    EACH_PIXEL(unsigned a = s[3]; for (int i = 0; i < 3; i++) d[i] = (s[i] * a + 127) / 255; d[3] = a;)
}

// Bit 3 of a mask stands for the first channel.
PROVIDE_C(long, permuteInsert, "_vImagePermuteChannelsWithMaskedInsert_ARGB8888",
          (const struct image *from, const struct image *to, const u8 map[4], u8 mask, const u8 color[4],
           unsigned flags)) {
    EACH_PIXEL(u8 p[4]; for (int i = 0; i < 4; i++) p[i] = s[i];
               for (int i = 0; i < 4; i++) d[i] = mask & (8 >> i) ? color[i] : p[map[i]];)
}

PROVIDE_C(long, overwriteScalar, "_vImageOverwriteChannelsWithScalar_ARGB8888",
          (u8 scalar, const struct image *from, const struct image *to, u8 mask, unsigned flags)) {
    EACH_PIXEL(for (int i = 0; i < 4; i++) d[i] = mask & (8 >> i) ? scalar : s[i];)
}

// Darling has these two only as a "not supported"; a definition here comes before its own. In place is allowed.
PROVIDE_C(long, permute, "_vImagePermuteChannels_ARGB8888",
          (const struct image *from, const struct image *to, const u8 map[4], unsigned flags)) {
    EACH_PIXEL(u8 p[4]; for (int i = 0; i < 4; i++) p[i] = s[i]; for (int i = 0; i < 4; i++) d[i] = p[map[i]];)
}

PROVIDE_C(long, unpremultiplyFirst, "_vImageUnpremultiplyData_ARGB8888",
          (const struct image *from, const struct image *to, unsigned flags)) {
    EACH_PIXEL(unsigned a = s[0]; for (int i = 1; i < 4; i++) {
        unsigned v = a ? (s[i] * 255 + a / 2) / a : 0;
        d[i] = v > 255 ? 255 : v;
    } d[0] = a;)
}

// Every channel becomes a mix of all four: CSS filters such as grayscale and sepia.
PROVIDE_C(long, matrix, "_vImageMatrixMultiply_ARGB8888",
          (const struct image *from, const struct image *to, const short m[16], int divisor, const short *before,
           const int *after, unsigned flags)) {
    EACH_PIXEL(
        int p[4]; for (int i = 0; i < 4; i++) p[i] = s[i] + (before ? before[i] : 0); for (int i = 0; i < 4; i++) {
            int v = (p[0] * m[i] + p[1] * m[4 + i] + p[2] * m[8 + i] + p[3] * m[12 + i] + (after ? after[i] : 0)) /
                    (divisor ? divisor : 1);
            d[i] = v < 0 ? 0 : v > 255 ? 255 : v;
        })
}
