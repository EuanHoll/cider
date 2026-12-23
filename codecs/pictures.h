// Pictures Darling's ImageIO cannot read, or not completely: WebP, AVIF, animated GIF and PNG, ICO/CUR and the odd kinds of BMP.
// Used by compat/pictures.m. The data must stay where it is until sow_close; it may be cut short, as while loading.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
enum sow_kind { SOW_WEBP = 1, SOW_AVIF, SOW_GIF, SOW_APNG, SOW_ICO, SOW_CUR, SOW_BMP };
struct sow_frame {
    int x, y, width, height, delay;  // the part of the picture it changes, and milliseconds
    int hotX, hotY;                  // of a cursor
    bool complete;
};
struct sow_info {
    enum sow_kind kind; int width, height, frames, orientation;  // orientation as in EXIF
    int loops;                                                   // 0: for ever, -1: not an animation
};
typedef struct sow_picture sow_picture;
// Decodes a plain PNG into width * height pixels (freed with free()), given by the caller because Darling has a decoder for those.
typedef uint32_t *(*sow_png_decoder)(const uint8_t *data, size_t length, int *width, int *height);
#define SOW_API __attribute__((visibility("default")))
SOW_API sow_picture *sow_open(const uint8_t *data, size_t length, sow_png_decoder png);  // NULL: not one of these, or too short to tell
SOW_API struct sow_info sow_info(const sow_picture *);
SOW_API struct sow_frame sow_frame(const sow_picture *, int index);
// The whole picture as it is when a frame shows: B, G, R, A with the colors multiplied by alpha. An ICO's frames have their own sizes.
SOW_API bool sow_decode(sow_picture *, int index, uint32_t *pixels);
SOW_API void sow_close(sow_picture *);
