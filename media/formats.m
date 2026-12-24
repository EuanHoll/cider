// Descriptions of formats in CoreMedia: what WebKit asks of them, and making them from the parameter sets of H.264 and
// HEVC.
#import "media.h"

GIVE(CGSize, CMVideoFormatDescriptionGetPresentationDimensions,
     (CMVideoFormatDescriptionRef f, Boolean pixelShape, Boolean cleanAperture)) {
    CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f);
    double w = d.width, h = d.height;
    NSDictionary *a = cleanAperture ? (id)CMFormatDescriptionGetExtension(f, kCVImageBufferCleanApertureKey) : nil,
                 *r = pixelShape ? (id)CMFormatDescriptionGetExtension(f, kCVImageBufferPixelAspectRatioKey) : nil;
    if (a) {
        double x = [a[@"Width"] doubleValue], y = [a[@"Height"] doubleValue];
        if (x > 0 && y > 0) {
            w = x;
            h = y;
        }
    }
    if (r) {
        double x = [r[@"HorizontalSpacing"] doubleValue], y = [r[@"VerticalSpacing"] doubleValue];
        if (x > 0 && y > 0) w = w * x / y;
    }
    return CGSizeMake(w, h);
}

// The best format in a description is its only one here. The list items live as long as the process: there are few
// formats.
GIVE(const SOWFormatItem *, CMAudioFormatDescriptionGetRichestDecodableFormat, (CMAudioFormatDescriptionRef f)) {
    static struct known {
        SOWFormatItem item;
        struct known *next;
    } *all;

    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription(f);
    if (!d) return NULL;
    size_t n;
    const AudioChannelLayout *l = CMAudioFormatDescriptionGetChannelLayout(f, &n);
    AudioChannelLayoutTag tag = l                           ? l->mChannelLayoutTag
                                : d->mChannelsPerFrame == 1 ? kAudioChannelLayoutTag_Mono
                                                            : kAudioChannelLayoutTag_Stereo;
    pthread_mutex_lock(&lock);
    struct known *k = all;
    while (k && (memcmp(&k->item.mASBD, d, sizeof *d) || k->item.mChannelLayoutTag != tag))
        k = k->next;
    if (!k) {
        k = calloc(1, sizeof *k);
        k->item.mASBD = *d;
        k->item.mChannelLayoutTag = tag;
        k->next = all;
        all = k;
    }
    pthread_mutex_unlock(&lock);
    return &k->item;
}

GIVE(const SOWFormatItem *, CMAudioFormatDescriptionGetMostCompatibleFormat, (CMAudioFormatDescriptionRef f)) {
    return sow_CMAudioFormatDescriptionGetRichestDecodableFormat(f);
}

GIVE(const SOWFormatItem *, CMAudioFormatDescriptionGetFormatList, (CMAudioFormatDescriptionRef f, size_t *size)) {
    const SOWFormatItem *i = sow_CMAudioFormatDescriptionGetRichestDecodableFormat(f);
    if (size) *size = i ? sizeof *i : 0;
    return i;
}

// Reads the bits of an H.264 parameter set, without the bytes put in to keep start codes unique.
struct bits {
    const uint8_t *p;
    size_t size, at;
    int zeros, bit;
};

static unsigned bit(struct bits *b) {
    if (!b->bit) {
        if (b->at < b->size && b->zeros >= 2 && b->p[b->at] == 3) {
            b->at++;
            b->zeros = 0;
        }
        if (b->at < b->size) b->zeros = b->p[b->at] ? 0 : b->zeros + 1;
    }
    unsigned v = b->at < b->size ? b->p[b->at] >> (7 - b->bit) & 1 : 0;
    if (++b->bit == 8) {
        b->bit = 0;
        b->at++;
    }
    return v;
}

static unsigned some(struct bits *b, int n) {
    unsigned v = 0;
    while (n--)
        v = v << 1 | bit(b);
    return v;
}

static unsigned golomb(struct bits *b) {
    int n = 0;
    while (n < 32 && b->at < b->size && !bit(b))
        n++;
    return n ? (1u << n) - 1 + some(b, n) : 0;
}

static int signedGolomb(struct bits *b) {
    unsigned v = golomb(b);
    return v & 1 ? (int)(v / 2 + 1) : -(int)(v / 2);
}

// What a stream says of its colours, in the words Apple's descriptions have for them. Without it a small picture in
// BT.709, as WebKit sends them, is taken for BT.601.
static void coloursFrom(struct bits *b, NSMutableDictionary *d) {
    if (bit(b) && some(b, 8) == 255) some(b, 32);
    if (bit(b)) bit(b);
    if (!bit(b)) return;
    some(b, 3);
    if (bit(b)) d[(id)kCMFormatDescriptionExtension_FullRangeVideo] = @YES;
    if (!bit(b)) return;
    int primaries = some(b, 8), transfer = some(b, 8), matrix = some(b, 8);
    if (b->at >= b->size) return;
    id p = primaries == 1                     ? (id)kCVImageBufferColorPrimaries_ITU_R_709_2
           : primaries == 5                   ? (id)kCVImageBufferColorPrimaries_EBU_3213
           : primaries == 6 || primaries == 7 ? (id)kCVImageBufferColorPrimaries_SMPTE_C
           : primaries == 9                   ? (id)kCVImageBufferColorPrimaries_ITU_R_2020
                                              : nil;
    id t = transfer == 1 || transfer == 6 || transfer == 14 || transfer == 15
               ? (id)kCVImageBufferTransferFunction_ITU_R_709_2
           : transfer == 13 ? @"IEC_sRGB"
           : transfer == 16 ? @"SMPTE_ST_2084_PQ"
           : transfer == 18 ? @"ITU_R_2100_HLG"
                            : nil;
    id m = matrix == 1                  ? (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2
           : matrix == 5 || matrix == 6 ? (id)kCVImageBufferYCbCrMatrix_ITU_R_601_4
           : matrix == 9                ? (id)kCVImageBufferYCbCrMatrix_ITU_R_2020
                                        : nil;
    if (p) d[(id)kCVImageBufferColorPrimariesKey] = p;
    if (t) d[(id)kCVImageBufferTransferFunctionKey] = t;
    if (m) d[(id)kCVImageBufferYCbCrMatrixKey] = m;
}

static NSData *plain(const uint8_t *p, size_t n) {
    NSMutableData *d = [NSMutableData dataWithCapacity:n];
    int zeros = 0;
    for (size_t i = 0; i < n; i++) {
        if (zeros >= 2 && p[i] == 3) {
            zeros = 0;
            continue;
        }
        zeros = p[i] ? 0 : zeros + 1;
        [d appendBytes:p + i length:1];
    }
    return d;
}

static BOOL sizeFromSPS(const uint8_t *p, size_t n, int *width, int *height, NSMutableDictionary *more) {
    NSData *whole = plain(p, n);
    struct bits b = {whole.bytes, whole.length, 1};
    int profile = some(&b, 8), chroma = 1, separate = 0;
    some(&b, 16);
    golomb(&b);
    if (profile == 100 || profile == 110 || profile == 122 || profile == 244 || profile == 44 || profile == 83 ||
        profile == 86 || profile == 118 || profile == 128) {
        chroma = golomb(&b);
        if (chroma == 3) separate = bit(&b);
        golomb(&b);
        golomb(&b);
        bit(&b);
        if (bit(&b)) {
            for (int i = 0; i < (chroma == 3 ? 12 : 8); i++) {
                if (bit(&b)) {
                    int last = 8, next = 8;
                    for (int j = 0; j < (i < 6 ? 16 : 64); j++) {
                        if (next) next = (last + signedGolomb(&b) + 256) % 256;
                        if (next) last = next;
                    }
                }
            }
        }
    }
    golomb(&b);
    unsigned order = golomb(&b);
    if (!order) {
        golomb(&b);
    } else if (order == 1) {
        bit(&b);
        signedGolomb(&b);
        signedGolomb(&b);
        for (unsigned i = golomb(&b); i-- && b.at < b.size;)
            signedGolomb(&b);
    }
    golomb(&b);
    bit(&b);
    int w = (golomb(&b) + 1) * 16, h = golomb(&b) + 1, frames = bit(&b);
    if (!frames) bit(&b);
    h *= 16 * (2 - frames);
    bit(&b);
    if (bit(&b)) {
        int l = golomb(&b), r = golomb(&b), t = golomb(&b), m = golomb(&b),
            x = chroma && !separate && chroma < 3 ? 2 : 1, y = (chroma == 1 && !separate ? 2 : 1) * (2 - frames);
        w -= (l + r) * x;
        h -= (t + m) * y;
    }
    *width = w;
    *height = h;
    if (b.at < b.size && bit(&b)) coloursFrom(&b, more);
    return b.at <= b.size && w > 0 && h > 0 && w <= 16384 && h <= 16384;
}

GIVE(OSStatus, CMVideoFormatDescriptionCreateFromH264ParameterSets,
     (CFAllocatorRef a, size_t count, const uint8_t *const *sets, const size_t *sizes, int lengthSize,
      CMFormatDescriptionRef *out)) {
    if (!out) return kCMFormatDescriptionError_InvalidParameter;
    *out = NULL;
    NSMutableData *c = [NSMutableData data];
    NSMutableDictionary *more = [NSMutableDictionary dictionary];
    int w = 0, h = 0;
    for (int kind = 7; kind <= 8; kind++) {
        uint8_t n = 0;
        for (size_t i = 0; i < count; i++)
            n += sizes[i] > 3 && (sets[i][0] & 31) == kind;
        if (!n) return kCMFormatDescriptionError_InvalidParameter;
        if (kind == 7) {
            for (size_t i = 0; i < count; i++) {
                if (sizes[i] > 3 && (sets[i][0] & 31) == 7) {
                    uint8_t head[5] = {1, sets[i][1], sets[i][2], sets[i][3], 0xfc | (lengthSize - 1)};
                    [c appendBytes:head length:5];
                    if (!sizeFromSPS(sets[i], sizes[i], &w, &h, more))
                        return kCMFormatDescriptionError_InvalidParameter;
                    break;
                }
            }
        }
        uint8_t number = kind == 7 ? 0xe0 | n : n;
        [c appendBytes:&number length:1];
        for (size_t i = 0; i < count; i++) {
            if (sizes[i] > 3 && (sets[i][0] & 31) == kind) {
                uint8_t l[2] = {sizes[i] >> 8, sizes[i]};
                [c appendBytes:l length:2];
                [c appendBytes:sets[i] length:sizes[i]];
            }
        }
    }
    more[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{@"avcC" : c};
    return CMVideoFormatDescriptionCreate(a, kCMVideoCodecType_H264, w, h, (CFDictionaryRef)more, out);
}

// HEVC's sequence parameter set holds the colours behind its sets of reference pictures, each of which may be told as
// a change of another.
static BOOL hevcFromSPS(const uint8_t *p, size_t n, int *width, int *height, int *kinds, NSMutableDictionary *more) {
    NSData *whole = plain(p, n);
    struct bits s = {whole.bytes, whole.length, 2}, *b = &s;
    some(b, 4);
    int layers = some(b, 3), has[8] = {0};
    some(b, 1);
    for (int i = 0; i < 12; i++)
        some(b, 8);
    for (int i = 0; i < layers; i++)
        has[i] = some(b, 2);
    if (layers) {
        for (int i = layers; i < 8; i++)
            some(b, 2);
    }
    for (int i = 0; i < layers; i++) {
        if (has[i] & 2) {
            for (int j = 0; j < 11; j++)
                some(b, 8);
        }
        if (has[i] & 1) some(b, 8);
    }
    golomb(b);
    int chroma = golomb(b);
    if (chroma == 3) bit(b);
    int w = golomb(b), h = golomb(b);
    if (bit(b)) {
        int x = chroma == 1 || chroma == 2 ? 2 : 1, y = chroma == 1 ? 2 : 1, l = golomb(b), r = golomb(b),
            t = golomb(b), m = golomb(b);
        w -= (l + r) * x;
        h -= (t + m) * y;
    }
    kinds[0] = chroma;
    kinds[1] = golomb(b);
    kinds[2] = golomb(b);
    *width = w;
    *height = h;
    if (s.at >= s.size || w <= 0 || h <= 0 || w > 16384 || h > 16384 || chroma > 3 || kinds[1] > 8 || kinds[2] > 8)
        return NO;
    int order = golomb(b) + 4;
    for (int i = bit(b) ? 0 : layers; i <= layers; i++) {
        golomb(b);
        golomb(b);
        golomb(b);
    }
    for (int i = 0; i < 6; i++)
        golomb(b);
    if (bit(b) && bit(b)) {
        for (int size = 0; size < 4; size++) {
            for (int m = 0; m < 6; m += size == 3 ? 3 : 1) {
                if (!bit(b)) {
                    golomb(b);
                } else {
                    if (size > 1) signedGolomb(b);
                    for (int i = 0; i < MIN(64, 16 << (size * 2)); i++)
                        signedGolomb(b);
                }
            }
        }
    }
    some(b, 2);
    if (bit(b)) {
        some(b, 8);
        golomb(b);
        golomb(b);
        bit(b);
    }
    unsigned sets = golomb(b), had[65] = {0};
    if (sets > 64) return YES;
    for (unsigned i = 0; i < sets; i++) {
        if (i && bit(b)) {
            bit(b);
            golomb(b);
            for (unsigned j = 0, before = had[i - 1]; j <= before; j++) {
                BOOL used = bit(b);
                if (used || bit(b)) had[i]++;
            }
        } else {
            unsigned x = golomb(b), y = golomb(b);
            had[i] = x + y;
            if (had[i] > 16) return YES;
            for (unsigned j = 0; j < had[i]; j++) {
                golomb(b);
                bit(b);
            }
        }
    }
    if (bit(b)) {
        unsigned longs = golomb(b);
        if (longs > 32) return YES;
        for (unsigned i = 0; i < longs; i++) {
            some(b, order);
            bit(b);
        }
    }
    some(b, 2);
    if (s.at < s.size && bit(b)) coloursFrom(b, more);
    return YES;
}

extern NSData *SOWParameterRecord(int codec, NSArray<NSData *> *sets); // compat/encoding.m

GIVE(OSStatus, CMVideoFormatDescriptionCreateFromHEVCParameterSets,
     (CFAllocatorRef a, size_t count, const uint8_t *const *p, const size_t *n, int length, CFDictionaryRef given,
      CMFormatDescriptionRef *out)) {
    if (!out || !p || !n) return kCMFormatDescriptionError_InvalidParameter;
    *out = NULL;
    NSMutableArray *sets = [NSMutableArray array];
    NSMutableDictionary *more = [NSMutableDictionary dictionary];
    int w = 0, h = 0, kinds[3];
    for (size_t i = 0; i < count; i++) {
        if (n[i] < 3) return kCMFormatDescriptionError_InvalidParameter;
        [sets addObject:[NSData dataWithBytes:p[i] length:n[i]]];
        if ((p[i][0] >> 1 & 63) == 33 && !w && !hevcFromSPS(p[i], n[i], &w, &h, kinds, more))
            return kCMFormatDescriptionError_InvalidParameter;
    }
    NSMutableData *r = [[SOWParameterRecord(2, sets) mutableCopy] autorelease];
    if (!r || !w) return kCMFormatDescriptionError_InvalidParameter;
    uint8_t *c = r.mutableBytes;
    c[16] = 0xfc | kinds[0];
    c[17] = 0xf8 | kinds[1];
    c[18] = 0xf8 | kinds[2];
    c[21] = (c[21] & 0xfc) | (length - 1);
    if (kinds[1]) more[@"BitsPerComponent"] = @(8 + kinds[1]);
    if (given) [more addEntriesFromDictionary:(id)given];
    more[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{@"hvcC" : r};
    return CMVideoFormatDescriptionCreate(a, kCMVideoCodecType_HEVC, w, h, (CFDictionaryRef)more, out);
}
