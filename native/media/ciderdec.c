/*
 * H.264, HEVC and AAC decoders for FFmpeg that hold no decoder: they hand the data to Windows' own (Media Foundation) through
 * cider's media_call, see media.h. build-ffmpeg.sh puts this file into libavcodec.
 *
 * This file is free software; you can redistribute it and/or modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either version 2.1 of the License, or (at your option) any later
 * version. It comes without any warranty.
 */
#include "config_components.h"
#include <pthread.h>
#include <elfcalls.h>
#include "libavutil/channel_layout.h"
#include "libavutil/imgutils.h"
#include "libavutil/mem.h"
#include "avcodec.h"
#include "codec_internal.h"
#include "decode.h"
#include "internal.h"
#include "media.h"

extern const struct elf_calls *_elfcalls;
static uint64_t (*media_call)(uint32_t what, uint64_t argument);

static void find(void) {
    void *lib = _elfcalls ? _elfcalls->dlopen("cider-media") : NULL;
    if (lib) media_call = _elfcalls->dlsym(lib, "media_call");
}

static int64_t call(uint32_t what, const void *argument) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, find);
    return media_call ? (int64_t)media_call(what, (uint64_t)argument) : 0;
}

static int number_of(enum AVCodecID id) {
    return id == AV_CODEC_ID_H264 ? MEDIA_H264 : id == AV_CODEC_ID_HEVC ? MEDIA_HEVC : MEDIA_AAC;
}

// Asked by avcodec_find_decoder(): a codec that this Windows lacks is one that FFmpeg does not have.
int ff_cider_has(enum AVCodecID id);

int ff_cider_has(enum AVCodecID id) { return call(MEDIA_HAS, (void *)(intptr_t)number_of(id)) == 1; }

#define KEPT 64

typedef struct Cider {
    uint64_t decoder;
    AVPacket *packet;
    int ended, whole;
    int64_t sent, received;

    // Of the last packets, for their frames
    struct {
        int64_t pts, duration;
        void *opaque;
        int waits;
    } kept[KEPT];
} Cider;

static av_cold int cider_init(AVCodecContext *c) {
    Cider *s = c->priv_data;
    s->packet = av_packet_alloc();
    if (!s->packet) return AVERROR(ENOMEM);
    if (!ff_cider_has(c->codec_id)) return AVERROR(ENOSYS);
    if (c->codec_type == AVMEDIA_TYPE_VIDEO)
        c->pix_fmt = AV_PIX_FMT_YUV420P;
    else
        c->sample_fmt = AV_SAMPLE_FMT_FLT;
    return 0;
}

static void shut(Cider *s) {
    if (s->decoder) call(MEDIA_CLOSE, (void *)s->decoder);
    s->decoder = 0;
}

static av_cold int cider_close(AVCodecContext *c) {
    Cider *s = c->priv_data;
    shut(s);
    av_packet_free(&s->packet);
    return 0;
}

static void cider_flush(AVCodecContext *c) {
    Cider *s = c->priv_data;
    if (s->decoder) call(MEDIA_FLUSH, (void *)s->decoder);
    av_packet_unref(s->packet);
    s->ended = 0;
    s->received = s->sent;
    memset(s->kept, 0, sizeof s->kept);
}

static int start(AVCodecContext *c, const AVPacket *p) {
    Cider *s = c->priv_data;
    uint8_t made[2];
    struct media_open o = {number_of(c->codec_id), c->width, c->height, c->sample_rate, c->ch_layout.nb_channels};
    if (o.codec == MEDIA_AAC) {
        static const int rates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                    22050, 16000, 12000, 11025, 8000,  7350};
        if (c->extradata_size >= 2) {
            o.setup = c->extradata;
            o.setup_size = c->extradata_size;
        } else {
            int profile = 2, rate = 4, channels = o.channels;
            // ADTS: every packet has its own description
            const uint8_t *d = p->data;
            s->whole = p->size > 7 && d[0] == 0xff && (d[1] & 0xf6) == 0xf0;
            if (s->whole) {
                profile = (d[2] >> 6) + 1;
                rate = d[2] >> 2 & 15;
                channels = (d[2] & 1) << 2 | d[3] >> 6;
                if (rate > 12) return AVERROR_INVALIDDATA;
                o.rate = rates[rate];
                o.channels = channels;
            } else {
                for (rate = 0; rate < 12 && rates[rate] != o.rate; rate++)
                    ;
                if (channels == 8) channels = 7;
            }
            made[0] = profile << 3 | rate >> 1;
            made[1] = rate << 7 | channels << 3;
            o.setup = made;
            o.setup_size = 2;
        }
    }
    s->decoder = call(MEDIA_OPEN, &o);
    return s->decoder ? 0 : AVERROR_EXTERNAL;
}

// Windows gives NV12; Darling's VideoToolbox makes every kind of picture only from the three planes FFmpeg's own
// decoders give.
static int picture(AVCodecContext *c, AVFrame *f, const struct media_frame *m) {
    int r, w = (m->width + 1) / 2, h = (m->height + 1) / 2;
    if ((c->width != m->width || c->height != m->height) && (r = ff_set_dimensions(c, m->width, m->height)) < 0)
        return r;
    c->pix_fmt = m->full ? AV_PIX_FMT_YUVJ420P : AV_PIX_FMT_YUV420P;
    c->colorspace = m->matrix;
    c->color_range = m->full ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
    if ((r = ff_get_buffer(c, f, 0)) < 0) return r;
    av_image_copy_plane(f->data[0], f->linesize[0], m->data[0], m->stride, m->width, m->height);
    for (int y = 0; y < h; y++) {
        const uint8_t *restrict from = m->data[1] + (size_t)m->stride * y;
        uint8_t *restrict u = f->data[1] + (size_t)f->linesize[1] * y, *restrict v =
                                                                           f->data[2] + (size_t)f->linesize[2] * y;
        for (int x = 0; x < w; x++) {
            u[x] = from[2 * x];
            v[x] = from[2 * x + 1];
        }
    }
    return 0;
}

static int sound(AVCodecContext *c, AVFrame *f, const struct media_frame *m) {
    int r;
    c->sample_rate = m->rate;
    c->sample_fmt = AV_SAMPLE_FMT_FLT;
    if (c->ch_layout.nb_channels != m->channels) {
        av_channel_layout_uninit(&c->ch_layout);
        av_channel_layout_default(&c->ch_layout, m->channels);
    }
    f->nb_samples = m->samples;
    if ((r = ff_get_buffer(c, f, 0)) < 0) return r;
    memcpy(f->data[0], m->data[0], (size_t)m->samples * m->channels * 4);
    return 0;
}

static int cider_receive(AVCodecContext *c, AVFrame *f) {
    Cider *s = c->priv_data;
    int r;
    for (;;) {
        if (s->decoder) {
            struct media_frame m = {s->decoder};
            int64_t got = call(MEDIA_RECEIVE, &m), n;
            if (got < 0) return AVERROR_EXTERNAL;
            if (got == 2) return AVERROR_EOF;
            if (got == 1) {
                if ((r = c->codec_type == AVMEDIA_TYPE_VIDEO ? picture(c, f, &m) : sound(c, f, &m)) < 0) return r;
                n = FFMIN(s->received, s->sent - 1);
                s->received++;
                // Pictures come in the order of their times, not in that of their packets.
                if (c->codec_type == AVMEDIA_TYPE_VIDEO) {
                    n = -1;
                    for (int64_t i = FFMAX(0, s->sent - KEPT); i < s->sent; i++) {
                        if (s->kept[i % KEPT].waits &&
                            (n < 0 || FFABS(s->kept[i % KEPT].pts - m.time) < FFABS(s->kept[n % KEPT].pts - m.time)))
                            n = i;
                    }
                }
                if (n >= 0) {
                    f->pts = s->kept[n % KEPT].pts;
                    f->duration = s->kept[n % KEPT].duration;
                    s->kept[n % KEPT].waits = 0;
                    if (c->flags & AV_CODEC_FLAG_COPY_OPAQUE) f->opaque = s->kept[n % KEPT].opaque;
                }
                return 0;
            }
        }
        if (!s->packet->size) {
            if (s->ended) return AVERROR_EOF;
            if ((r = ff_decode_get_packet(c, s->packet)) == AVERROR_EOF) {
                s->ended = 1;
                if (!s->decoder) return r;
                struct media_data end = {s->decoder};
                call(MEDIA_SEND, &end);
                continue;
            }
            if (r < 0) return r;
            if (!s->packet->size) {
                av_packet_unref(s->packet);
                continue;
            }
        }
        if (!s->decoder && (r = start(c, s->packet)) < 0) {
            av_packet_unref(s->packet);
            return r;
        }
        int head = s->whole && s->packet->size > 9 ? s->packet->data[1] & 1 ? 7 : 9 : 0;
        struct media_data d = {s->decoder, s->packet->data + head, s->packet->size - head,
                               s->packet->pts == AV_NOPTS_VALUE ? s->sent : s->packet->pts};
        int64_t sent = call(MEDIA_SEND, &d);
        if (sent == 1) continue;
        s->kept[s->sent % KEPT].waits = 1;
        s->kept[s->sent % KEPT].pts = s->packet->pts;
        s->kept[s->sent % KEPT].duration = s->packet->duration;
        s->kept[s->sent % KEPT].opaque = s->packet->opaque;
        s->sent++;
        av_packet_unref(s->packet);
        if (sent < 0) {
            s->received++;
            return AVERROR_INVALIDDATA;
        }
    }
}

#define DECODER(NAME, TYPE, ID, FILTER)                                                                     \
    const FFCodec ff_##NAME##_cider_decoder = {                                                             \
        .p.name = #NAME "_cider",                                                                           \
        CODEC_LONG_NAME(#NAME " by Windows"),                                                               \
        .p.type = TYPE,                                                                                     \
        .p.id = ID,                                                                                         \
        .priv_data_size = sizeof(Cider),                                                                    \
        .init = cider_init,                                                                                 \
        .close = cider_close,                                                                               \
        .flush = cider_flush,                                                                               \
        FF_CODEC_RECEIVE_FRAME_CB(cider_receive),                                                           \
        .bsfs = FILTER,                                                                                     \
        .p.capabilities =                                                                                   \
            AV_CODEC_CAP_DR1 | AV_CODEC_CAP_DELAY | AV_CODEC_CAP_AVOID_PROBING | AV_CODEC_CAP_CHANNEL_CONF, \
        .caps_internal = FF_CODEC_CAP_NOT_INIT_THREADSAFE | FF_CODEC_CAP_INIT_CLEANUP,                      \
        .p.wrapper_name = "cider"};
DECODER(h264, AVMEDIA_TYPE_VIDEO, AV_CODEC_ID_H264, "h264_mp4toannexb")
DECODER(hevc, AVMEDIA_TYPE_VIDEO, AV_CODEC_ID_HEVC, "hevc_mp4toannexb")
DECODER(aac, AVMEDIA_TYPE_AUDIO, AV_CODEC_ID_AAC, NULL)
