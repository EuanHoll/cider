// Decodes films and sound with the FFmpeg of scripts/build-ffmpeg.sh: films [-seek] file...   prints what came out.
// Without files: which of Windows' decoders are there.
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/pixdesc.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// All of a picture's points in one number: the same film has to give the same on the graphics card and on the
// processor (CIDER_SOFTWARE_FILMS=1).
static uint64_t points(const AVFrame *o, uint64_t h) {
    for (int p = 0; p < 3 && o->data[p]; p++) {
        for (int y = 0; y < (p ? (o->height + 1) / 2 : o->height); y++) {
            const uint8_t *l = o->data[p] + (ptrdiff_t)o->linesize[p] * y;
            int n = p ? (o->width + 1) / 2 : o->width, x = 0;
            uint64_t v;
            for (; x + 8 <= n; x += 8) {
                memcpy(&v, l + x, 8);
                h = (h ^ v) * 0x100000001b3;
                h ^= h >> 29;
            }
            for (; x < n; x++)
                h = (h ^ l[x]) * 0x100000001b3;
        }
    }
    return h;
}

static int one(const char *name, int seek) {
    AVFormatContext *f = 0;
    int bad = 0;
    if (avformat_open_input(&f, name, 0, 0) < 0 || avformat_find_stream_info(f, 0) < 0) {
        printf("%s: cannot open\n", name);
        return 1;
    }
    for (unsigned i = 0; i < f->nb_streams; i++) {
        AVCodecParameters *p = f->streams[i]->codecpar;
        const AVCodec *d = avcodec_find_decoder(p->codec_id);
        AVCodecContext *c = d ? avcodec_alloc_context3(d) : 0;
        if (!c) {
            printf("%s: no decoder for %s\n", name, avcodec_get_name(p->codec_id));
            bad = 1;
            continue;
        }
        avcodec_parameters_to_context(c, p);
        c->pkt_timebase = f->streams[i]->time_base;
        int r = avcodec_open2(c, d, 0);
        if (r < 0) {
            printf("%s: %s does not open (%d)\n", name, d->name, r);
            bad = 1;
            continue;
        }
        long packets = 0;
        AVPacket *k = av_packet_alloc();
        AVFrame *o = av_frame_alloc();
        long frames = 0, samples = 0, back = 0;
        long begins = -1, given = 0, late = 0;
        double sum = 0, light = 0;
        uint64_t all = 0;
        int64_t last = INT64_MIN, first = INT64_MIN;
        double t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        for (int round = 0; round <= seek; round++) { // again after a flush, as when a film is moved to its start
            if (round || i) av_seek_frame(f, i, 0, AVSEEK_FLAG_BACKWARD);
            avcodec_flush_buffers(c);
            last = INT64_MIN;
            for (int end = 0; !end;) {
                r = av_read_frame(f, k);
                end = r < 0;
                packets += !end;
                if (!end && k->stream_index != i) {
                    av_packet_unref(k);
                    continue;
                }
                r = avcodec_send_packet(c, end ? 0 : k);
                given += !end;
                if (r < 0) {
                    printf("  send: %s\n", av_err2str(r));
                    bad = 1;
                }
                av_packet_unref(k);
                while ((r = avcodec_receive_frame(c, o)) >= 0) {
                    if (first == INT64_MIN) first = o->pts;
                    if (o->pts != AV_NOPTS_VALUE && o->pts <= last) back++;
                    last = o->pts;
                    frames++;
                    if (p->codec_type == AVMEDIA_TYPE_VIDEO) {
                        all = points(o, all);
                        for (int x = 0; x < o->width; x += 16)
                            light += o->data[0][o->linesize[0] * (o->height / 2) + x] / (o->width / 16.);
                    } else {
                        samples += o->nb_samples;
                        if (o->format == AV_SAMPLE_FMT_FLT || o->format == AV_SAMPLE_FMT_FLTP) {
                            for (int n = 0; n < o->nb_samples; n++) {
                                float v = ((float *)o->data[0])[n];
                                sum += v * v;
                                if (begins < 0 && fabsf(v) > .02) begins = samples - o->nb_samples + n;
                            }
                        }
                    }
                    av_frame_unref(o);
                }
                if (!end && given - frames > late) late = given - frames;
                if (r != AVERROR(EAGAIN) && r != AVERROR_EOF) {
                    printf("  receive: %s\n", av_err2str(r));
                    bad = 1;
                    break;
                }
            }
        }
        t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9 - t;
        if (p->codec_type == AVMEDIA_TYPE_VIDEO) {
            printf("%s: %s %dx%d %s, %ld frames, light %.1f, points %016llx, first %lld, %ld out of order, up to %ld "
                   "held back, %.2f s\n",
                   name, d->name, c->width, c->height, av_get_pix_fmt_name(c->pix_fmt), frames, light / frames,
                   (unsigned long long)all, (long long)first, back, late, t);
        } else {
            printf("%s: %s %d Hz, %d channels, %s, %ld frames, %ld samples, loudness %.4f from sample %ld, first %lld, "
                   "%.2f s\n",
                   name, d->name, c->sample_rate, c->ch_layout.nb_channels, av_get_sample_fmt_name(c->sample_fmt),
                   frames, samples, sqrt(sum / (samples ? samples : 1)), begins, (long long)first, t);
        }
        if (!frames || back) {
            bad = 1;
            printf("  %ld packets\n", packets);
        }
        avcodec_free_context(&c);
    }
    avformat_close_input(&f);
    return bad;
}

int main(int n, char **a) {
    setvbuf(stdout, 0, _IONBF, 0);
    av_log_set_level(AV_LOG_WARNING);
    int bad = 0, seek = n > 1 && !strcmp(a[1], "-seek");
    if (n < 2) {
        printf("h264 %d, hevc %d, aac %d\n", !!avcodec_find_decoder(AV_CODEC_ID_H264),
               !!avcodec_find_decoder(AV_CODEC_ID_HEVC), !!avcodec_find_decoder(AV_CODEC_ID_AAC));
        return 0;
    }
    for (int i = 1 + seek; i < n; i++)
        bad |= one(a[i], seek);
    return bad;
}
