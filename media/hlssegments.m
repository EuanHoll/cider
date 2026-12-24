// The segments of HTTP Live Streaming, which are MPEG-TS, plain AAC or fragmented MP4: taken apart into samples.
#import "hlsparts.h"

struct es {
    int pid, kind;
    NSMutableData *data;

    struct mark {
        size_t at;
        int64_t pts, dts;
    } *marks;

    int count;
};

static BOOL note(struct es *e, int64_t pts, int64_t dts) {
    if (!(e->count & (e->count - 1))) {
        void *m = realloc(e->marks, MAX(e->count * 2, 1) * sizeof *e->marks);
        if (!m) return NO;
        e->marks = m;
    }
    e->marks[e->count++] = (struct mark){e->data.length, pts, dts};
    return YES;
}

static int64_t stamp(const uint8_t *p) {
    return (int64_t)(p[0] >> 1 & 7) << 30 | p[1] << 22 | (p[2] >> 1) << 15 | p[3] << 7 | p[4] >> 1;
}

typedef struct {
    const uint8_t *p;
    size_t n, at;
} Bits;

static uint32_t bit(Bits *b, int count) {
    uint32_t v = 0;
    while (count--) {
        v = v << 1 | (b->at < b->n * 8 ? b->p[b->at / 8] >> (7 - b->at % 8) & 1 : 0);
        b->at++;
    }
    return v;
}

static uint32_t ue(Bits *b) {
    int z = 0;
    while (z < 32 && b->at < b->n * 8 && !bit(b, 1))
        z++;
    return z ? (1u << z) - 1 + bit(b, z) : 0;
}

static int se(Bits *b) {
    uint32_t v = ue(b);
    return v & 1 ? (v + 1) / 2 : -(int)(v / 2);
}

static CGSize sizeOf(const uint8_t *sps, size_t n) {
    uint8_t clean[512];
    size_t c = 0;
    for (size_t i = 1, zeros = 0; i < n && c < sizeof clean; i++) {
        if (zeros >= 2 && sps[i] == 3) {
            zeros = 0;
            continue;
        }
        zeros = sps[i] ? 0 : zeros + 1;
        clean[c++] = sps[i];
    }
    Bits b = {clean, c, 0};
    int profile = bit(&b, 8), chroma = 1;
    bit(&b, 16);
    ue(&b);
    if (profile == 100 || profile == 110 || profile == 122 || profile == 244 || profile == 44 || profile == 83 ||
        profile == 86 || profile == 118 || profile == 128) {
        chroma = ue(&b);
        if (chroma == 3) bit(&b, 1);
        ue(&b);
        ue(&b);
        bit(&b, 1);
        if (bit(&b, 1)) {
            for (int i = 0; i < (chroma == 3 ? 12 : 8); i++) {
                if (bit(&b, 1)) {
                    int last = 8, next = 8;
                    for (int j = 0; j < (i < 6 ? 16 : 64); j++) {
                        if (next) next = (last + se(&b) + 256) % 256;
                        last = next ?: last;
                    }
                }
            }
        }
    }
    ue(&b);
    int order = ue(&b);
    if (!order) {
        ue(&b);
    } else if (order == 1) {
        bit(&b, 1);
        se(&b);
        se(&b);
        int k = ue(&b);
        while (k-- > 0 && b.at < b.n * 8)
            se(&b);
    }
    ue(&b);
    bit(&b, 1);
    int w = (ue(&b) + 1) * 16, h = (ue(&b) + 1) * 16, frames = bit(&b, 1);
    if (!frames) {
        h *= 2;
        bit(&b, 1);
    }
    bit(&b, 1);
    if (bit(&b, 1)) {
        int l = ue(&b), r = ue(&b), t = ue(&b), u = ue(&b), x = chroma == 1 || chroma == 2 ? 2 : 1,
            y = (chroma == 1 ? 2 : 1) * (2 - frames);
        w -= (l + r) * x;
        h -= (t + u) * y;
    }
    return CGSizeMake(w, h);
}

static SOWSample *put(struct piece *p, int k, SOWSample s) {
    if (!(p->n[k] & (p->n[k] - 1))) {
        void *m = realloc(p->s[k], MAX(p->n[k] * 2, 1) * sizeof s);
        if (!m) return NULL;
        p->s[k] = m;
    }
    p->s[k][p->n[k]] = s;
    return &p->s[k][p->n[k]++];
}

static void pictures(struct es *e, struct piece *out) {
    const uint8_t *all = e->data.bytes;
    size_t total = e->data.length;
    NSData *sps = nil;
    NSMutableArray *pps = [NSMutableArray array];
    for (int i = 0; i < e->count; i++) {
        const uint8_t *p = all + e->marks[i].at, *end = i + 1 < e->count ? all + e->marks[i + 1].at : all + total;
        size_t from = out->out.length;
        BOOL key = NO, some = NO;
        while (p + 3 < end && !(p[0] == 0 && p[1] == 0 && p[2] == 1))
            p++;
        while (p + 3 < end) { // from one start code to the next
            p += 3;
            const uint8_t *q = p;
            while (q + 2 < end && !(q[0] == 0 && q[1] == 0 && q[2] <= 1)) {
                const uint8_t *z = memchr(q + 1, 0, end - q - 1);
                q = z && z + 2 < end ? z : end;
                if (q == end) break;
            }
            if (q + 2 >= end) q = end;
            size_t n = q - p;
            int kind = n ? p[0] & 31 : 0;
            if (kind == 7) {
                sps = [NSData dataWithBytes:p length:n];
            } else if (kind == 8) {
                NSData *x = [NSData dataWithBytes:p length:n];
                if (pps.count < 31 && n < 65536 && ![pps containsObject:x]) [pps addObject:x];
            }
            if (kind && kind != 9 && kind != 12) {
                uint8_t l[4] = {n >> 24, n >> 16, n >> 8, n};
                [out->out appendBytes:l length:4];
                [out->out appendBytes:p length:n];
                if (kind == 5) key = YES;
                if (kind <= 5) some = YES;
            }
            if (kind == 7) key = YES;
            p = q;
            while (p + 2 < end && !(p[0] == 0 && p[1] == 0 && p[2] == 1))
                p++;
            if (p + 2 >= end) break;
        }
        if (some) {
            put(out, 0,
                (SOWSample){from, out->out.length - from, 0, e->marks[i].dts,
                            (int32_t)(e->marks[i].pts - e->marks[i].dts), key, 0});
        }
    }
    if (sps.length < 4 || !pps.count) return;
    const uint8_t *x = sps.bytes;
    NSMutableData *c = [NSMutableData data];
    uint8_t head[8] = {1, x[1], x[2], x[3], 0xff, 0xe1, sps.length >> 8, sps.length}, many = pps.count;
    [c appendBytes:head length:8];
    [c appendData:sps];
    [c appendBytes:&many length:1];
    for (NSData *x in pps) {
        uint8_t l[2] = {x.length >> 8, x.length};
        [c appendBytes:l length:2];
        [c appendData:x];
    }
    CGSize s = out->size = sizeOf(x, sps.length);
    if (s.width < 16 || s.height < 16 || s.width > 8192 || s.height > 8192) return;
    CMVideoFormatDescriptionCreate(
        NULL, kCMVideoCodecType_H264, s.width, s.height,
        (CFDictionaryRef)
            @{(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms : @{@"avcC" : c}},
        &out->format[0]);
    for (size_t i = 0; i < out->n[0]; i++) {
        int64_t d = i + 1 < out->n[0] ? out->s[0][i + 1].decode - out->s[0][i].decode
                    : i               ? out->s[0][i - 1].duration
                                      : HZ / 30;
        out->s[0][i].duration = d > 0 && d < HZ * 10 ? (uint32_t)d : HZ / 30;
    }
}

// ADTS frames; a timestamp is that of the first frame that begins after it
static void sounds(struct es *e, struct piece *out) {
    static const int rates[16] = {96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                  22050, 16000, 12000, 11025, 8000,  7350};
    const uint8_t *p = e->data.bytes;
    size_t n = e->data.length, i = 0, base = out->out.length;
    int m = 0, since = 0;
    int64_t time = e->count ? e->marks[0].pts : 0;
    [out->out appendData:e->data];
    while (i + 7 <= n) {
        if (p[i] != 0xff || (p[i + 1] & 0xf6) != 0xf0) {
            i++;
            continue;
        }
        int rate = rates[p[i + 2] >> 2 & 15], channels = (p[i + 2] & 1) << 2 | p[i + 3] >> 6,
            head = p[i + 1] & 1 ? 7 : 9;
        size_t l = (p[i + 3] & 3) << 11 | p[i + 4] << 3 | p[i + 5] >> 5;
        if (!rate || l <= head) {
            i++;
            continue;
        }
        if (i + l > n) break;
        while (m < e->count && e->marks[m].at <= i) {
            time = e->marks[m++].pts;
            since = 0;
        }
        if (!out->format[1]) {
            uint8_t c[2] = {2 << 3 | (p[i + 2] >> 2 & 15) >> 1, (p[i + 2] >> 2 & 1) << 7 | channels << 3};
            AudioStreamBasicDescription a = {
                rate, kAudioFormatMPEG4AAC, 0, 0, 1024, 0, channels == 7 ? 8 : channels ?: 2};
            CMAudioFormatDescriptionCreate(NULL, &a, 0, NULL, 2, c, NULL, &out->format[1]);
        }
        put(out, 1,
            (SOWSample){base + i + head, l - head, 1024 * HZ / rate, time + (int64_t)since++ * 1024 * HZ / rate, 0, YES,
                        0});
        i += l;
    }
}

BOOL transport(NSData *d, struct piece *out) {
    const uint8_t *p = d.bytes;
    size_t n = d.length;
    int program = -1;
    struct es es[2] = {{-1}, {-1}};
    for (int k = 0; k < 2; k++)
        es[k].data = [NSMutableData data];
    for (size_t i = 0; i + 188 <= n; i += 188) {
        const uint8_t *q = p + i;
        if (q[0] != 0x47) {
            size_t j = i + 1;
            while (j + 188 < n && !(p[j] == 0x47 && p[j + 188] == 0x47))
                j++;
            if (j + 188 >= n) break;
            i = j - 188;
            continue;
        }
        int pid = (q[1] & 31) << 8 | q[2], start = q[1] & 64, has = q[3] >> 4 & 3;
        const uint8_t *b = q + 4, *end = q + 188;
        if (!(has & 1)) continue;
        if (has & 2) b += 1 + b[0];
        if (b >= end) continue;
        if (pid == 0 || pid == program) {
            if (!start) continue;
            b += 1 + b[0];
            if (b + 12 > end) continue;
            int l = (b[1] & 15) << 8 | b[2];
            const uint8_t *stop = MIN(end, b + 3 + l - 4);
            if (pid == 0) {
                for (b += 8; b + 4 <= stop; b += 4) {
                    if (b[0] << 8 | b[1]) {
                        program = (b[2] & 31) << 8 | b[3];
                        break;
                    }
                }
                continue;
            }
            b += 10;
            b += 2 + ((b[0] & 15) << 8 | b[1]);
            for (; b + 5 <= stop; b += 5 + ((b[3] & 15) << 8 | b[4])) {
                int kind = b[0], to = (b[1] & 31) << 8 | b[2], k = kind == 0x1b ? 0 : kind == 0x0f ? 1 : -1;
                if (k >= 0 && es[k].pid < 0) {
                    es[k].pid = to;
                    es[k].kind = kind;
                } else if (k < 0) {
                    static uint8_t told[32];
                    if (!(told[kind >> 3] & 1 << (kind & 7))) {
                        told[kind >> 3] |= 1 << (kind & 7);
                        LOG("stream: data of kind %x left out", kind);
                    }
                }
            }
            continue;
        }
        struct es *e = pid == es[0].pid ? &es[0] : pid == es[1].pid ? &es[1] : NULL;
        if (!e) continue;
        if (start && b + 9 <= end && b[0] == 0 && b[1] == 0 && b[2] == 1) {
            int f = b[7] >> 6;
            const uint8_t *body = b + 9 + b[8];
            if (f & 2 && b + 14 <= end) {
                int64_t t = stamp(b + 9);
                note(e, t, f == 3 && b + 19 <= end ? stamp(b + 14) : t);
            }
            b = body;
        } else if (!e->count) {
            continue;
        }
        if (b < end) [e->data appendBytes:b length:end - b];
    }
    // 33 bits run over after a day
    for (int k = 0; k < 2; k++) {
        for (int i = 1; i < es[k].count; i++) {
            struct mark *m = es[k].marks;
            int64_t was = m[i - 1].dts, d = m[i].dts - was, w = d < -(1ll << 32) ? 1ll << 33 : 0;
            if (w) {
                m[i].dts += w;
                m[i].pts += w;
            }
            if (m[i].pts < m[i].dts - (1ll << 32)) m[i].pts += 1ll << 33;
        }
    }
    pictures(&es[0], out);
    sounds(&es[1], out);
    free(es[0].marks);
    free(es[1].marks);
    return out->n[0] || out->n[1];
}

// AAC, with its time in a tag of Apple's
BOOL plainSound(NSData *d, struct piece *out) {
    struct es e = {0};
    const uint8_t *p = d.bytes;
    size_t n = d.length, i = 0;
    int64_t t = 0;
    static const char name[] = "com.apple.streaming.transportStreamTimestamp";
    while (i + 10 < n && !memcmp(p + i, "ID3", 3)) {
        size_t l = 10 + ((p[i + 6] & 127) << 21 | (p[i + 7] & 127) << 14 | (p[i + 8] & 127) << 7 | (p[i + 9] & 127));
        if (l > n - i) return NO;
        const uint8_t *x = memmem(p + i, l, name, sizeof name);
        if (x && x + sizeof name + 8 <= p + i + l) {
            x += sizeof name;
            for (int k = 0; k < 8; k++)
                t = t << 8 | x[k];
        }
        i += l;
    }
    e.data = [NSMutableData data];
    note(&e, t & 0x1ffffffffll, t);
    [e.data appendBytes:p + i length:n - i];
    sounds(&e, out);
    free(e.marks);
    return out->n[1] > 0;
}

static int64_t rescale(int64_t v, uint32_t from) { return v / from * HZ + v % from * HZ / from; }

BOOL fragments(NSData *d, SOWMovie *init, struct piece *out) {
    if (!init) return NO;
    const uint8_t *p = d.bytes;
    SOWBox all = {p, p + d.length}, b;
    uint32_t type;
    SOWPending *due = NULL;
    size_t room = 0;
    [out->out appendData:d];
    while (left(&all)) {
        const uint8_t *at = all.p;
        if (!SOWNextBox(&all, &b, &type)) break;
        if (type != 'moof') continue;
        size_t c = SOWReadFragment(init, b, at - p, &due, &room);
        for (size_t i = 0; i < c; i++) {
            SOWMovieTrack *t = due[i].t;
            SOWSample s = due[i].s;
            if (s.at + s.size > d.length) continue;
            int k = t->video ? 0 : 1;
            if (!out->format[k]) {
                out->format[k] = (void *)CFRetain(t->format);
                if (!k) out->size = t->size;
            }
            int64_t from = rescale(s.decode - t->start, t->scale),
                    to = rescale(s.decode - t->start + s.duration, t->scale);
            s.shift = (int32_t)(rescale(s.decode - t->start + s.shift, t->scale) - from);
            s.decode = from;
            s.duration = (uint32_t)(to - from);
            put(out, k, s);
        }
    }
    free(due);
    return out->n[0] || out->n[1];
}
