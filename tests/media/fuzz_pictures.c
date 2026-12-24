// Damaged pictures must never harm the page process: libFuzzer with AddressSanitizer on codecs/pictures.c. Run by
// fuzz.sh.
#include "../../codecs/pictures.h"
#include <stdlib.h>
#include <string.h>

// Stands for Darling's decoder: the size from the header, reads everything
static uint32_t *png(const uint8_t *data, size_t length, int *w, int *h) {
    if (length < 33) return NULL;
    *w = data[18] << 8 | data[19];
    *h = data[22] << 8 | data[23];
    if (!*w || !*h || *w > 2048 || *h > 2048) return NULL;
    uint32_t *p = calloc((size_t)*w * *h, 4), sum = 0;
    for (size_t i = 0; i < length; i++)
        sum += data[i];
    if (p) p[0] = sum;
    return p;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t length) {
    sow_picture *p = sow_open(data, length, png);
    if (!p) return 0;
    struct sow_info i = sow_info(p);
    if (i.width < 0 || i.height < 0 || i.frames < 0) abort();
    for (int n = 0; n < i.frames && n < 6; n++) {
        int k = n == 4 ? i.frames - 1 : n == 5 ? 0 : n;
        struct sow_frame f = sow_frame(p, k);
        int w = i.width, h = i.height;
        if (i.kind == SOW_ICO || i.kind == SOW_CUR) {
            w = f.width;
            h = f.height;
        }
        if (w <= 0 || h <= 0 || (uint64_t)w * h > 1 << 22) continue;
        uint32_t *pixels = malloc((size_t)w * h * 4);
        if (sow_decode(p, k, pixels)) {
            volatile uint32_t last = pixels[(size_t)w * h - 1];
            (void)last;
        }
        free(pixels);
    }
    sow_close(p);
    return 0;
}
