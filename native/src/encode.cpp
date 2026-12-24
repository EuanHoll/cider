// Windows' own encoders (Media Foundation) for H.264 and HEVC, asked by compat/encoding.m: calls between browsers,
// and recordings of a page. H.264 is made by the processor (Windows has that one everywhere but in the "N" editions,
// and it answers a picture with its packet at once), HEVC only by a graphics card that can.
#define _WIN32_WINNT 0x0A00
#include "host.h"
#include "../media/media.h"
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <codecapi.h>
#include <strmif.h>
#include <tmmintrin.h>
#include <wrl/client.h>
using Microsoft::WRL::ComPtr;

namespace {
// MFVideoFormat_HEVC
const GUID HEVC = {0x43564548, 0, 0x10, {0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71}};

struct Encoder {
    // events: a card's encoder says itself when it takes and gives
    ComPtr<IMFTransform> t;
    ComPtr<ICodecAPI> api;
    ComPtr<IMFMediaEventGenerator> events;

    int codec, width, height, bitrate, matrix, transfer;
    DWORD in = 0, out = 0;
    int wants = 0, has = 0, behind = 0;
    bool late = false;
    i64 last = -1;
    MFT_OUTPUT_STREAM_INFO info{};
    ComPtr<IMFSample> own;
    std::vector<u8> picture, reduced, packet;
};

bool set(Encoder &e, const GUID &what, u32 value) {
    VARIANT v{};
    v.vt = VT_UI4;
    v.ulVal = value;
    return e.api && SUCCEEDED(e.api->SetValue(&what, &v));
}

bool set_bool(Encoder &e, const GUID &what, bool value) {
    VARIANT v{};
    v.vt = VT_BOOL;
    v.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
    return e.api && SUCCEEDED(e.api->SetValue(&what, &v));
}

std::vector<ComPtr<IMFActivate>> list(int codec) {
    std::vector<ComPtr<IMFActivate>> all;
    MFT_REGISTER_TYPE_INFO type = {MFMediaType_Video, codec == MEDIA_H264 ? MFVideoFormat_H264 : HEVC};
    IMFActivate **found = nullptr;
    UINT32 n = 0;
    if (!media_ready() || FAILED(MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER,
                                           (codec == MEDIA_H264 ? MFT_ENUM_FLAG_SYNCMFT : MFT_ENUM_FLAG_HARDWARE) |
                                               MFT_ENUM_FLAG_SORTANDFILTER,
                                           nullptr, &type, &found, &n)))
        return all;
    for (u32 i = 0; i < n; i++) {
        all.emplace_back();
        all.back().Attach(found[i]);
    }
    CoTaskMemFree(found);
    return all;
}

ComPtr<IMFMediaType> type_of(const media_encode_open &m, const GUID &format) {
    ComPtr<IMFMediaType> t;
    if (FAILED(MFCreateMediaType(&t))) return t;
    t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    t->SetGUID(MF_MT_SUBTYPE, format);
    MFSetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, m.width, m.height);
    MFSetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, m.fps, 1);
    MFSetAttributeRatio(t.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    t->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
    t->SetUINT32(MF_MT_YUV_MATRIX, m.matrix == 6 ? MFVideoTransferMatrix_BT601 : MFVideoTransferMatrix_BT709);
    t->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
    t->SetUINT32(MF_MT_TRANSFER_FUNCTION, m.transfer == 13 ? MFVideoTransFunc_sRGB : MFVideoTransFunc_709);
    return t;
}

bool begin(Encoder &e, const media_encode_open &m, IMFActivate *a) {
    if (FAILED(a->ActivateObject(IID_PPV_ARGS(&e.t)))) return false;
    ComPtr<IMFAttributes> at;
    UINT32 async = 0;
    if (SUCCEEDED(e.t->GetAttributes(&at)) && at && SUCCEEDED(at->GetUINT32(MF_TRANSFORM_ASYNC, &async)) && async) {
        at->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, 1);
        if (FAILED(e.t.As(&e.events))) return false;
    }
    if (at) at->SetUINT32(MF_LOW_LATENCY, 1);
    if (FAILED(e.t->GetStreamIDs(1, &e.in, 1, &e.out))) e.in = e.out = 0;
    e.t.As(&e.api);
    ComPtr<IMFMediaType> out = type_of(m, m.codec == MEDIA_H264 ? MFVideoFormat_H264 : HEVC),
                         in = type_of(m, MFVideoFormat_NV12);
    if (!out || !in) return false;
    out->SetUINT32(MF_MT_AVG_BITRATE, m.bitrate);
    out->SetUINT32(MF_MT_MPEG2_PROFILE, m.codec == MEDIA_HEVC ? 1
                                        : m.profile == 2      ? eAVEncH264VProfile_High
                                        : m.profile == 1      ? eAVEncH264VProfile_Main
                                                              : eAVEncH264VProfile_ConstrainedBase);
    set(e, CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR);
    set(e, CODECAPI_AVEncCommonMeanBitRate, m.bitrate);
    set_bool(e, CODECAPI_AVLowLatencyMode, true);
    set(e, CODECAPI_AVEncMPVDefaultBPictureCount, 0);
    set(e, CODECAPI_AVEncMPVGOPSize, 7200);
    if (m.layers == 2) set(e, CODECAPI_AVEncVideoTemporalLayerCount, 2);
    if (m.codec == MEDIA_H264) {
        set(e, CODECAPI_AVEncNumWorkerThreads,
            std::min(4, std::max(1, (int)GetActiveProcessorCount(ALL_PROCESSOR_GROUPS) / 2)));
        if (m.profile) set_bool(e, CODECAPI_AVEncH264CABACEnable, true);
    }
    HRESULT r = e.t->SetOutputType(e.out, out.Get(), 0);
    if (FAILED(r) && m.codec == MEDIA_H264 && !m.profile) {
        out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base);
        r = e.t->SetOutputType(e.out, out.Get(), 0);
    }
    if (SUCCEEDED(r)) r = e.t->SetInputType(e.in, in.Get(), 0);
    if (SUCCEEDED(r)) r = e.t->GetOutputStreamInfo(e.out, &e.info);
    trace("      encoder %d, %dx%d, %d bit/s: %lx\n", m.codec, m.width, m.height, m.bitrate, r);
    if (FAILED(r)) return false;
    e.t->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    e.t->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    return true;
}

Encoder *open(media_encode_open m) {
    m.width &= ~1;
    m.height &= ~1;
    m.fps = std::clamp(m.fps, 1, 120);
    m.bitrate = std::max(m.bitrate, 20000);
    if (m.width < 2 || m.height < 2) return nullptr;
    for (auto &a : list(m.codec)) {
        auto e = std::make_unique<Encoder>();
        e->codec = m.codec;
        e->width = m.width;
        e->height = m.height;
        e->bitrate = m.bitrate;
        e->matrix = m.matrix;
        e->transfer = m.transfer;
        if (begin(*e, m, a.Get())) return e.release();
        a->ShutdownObject();
    }
    return nullptr;
}

// A driver may list an encoder that its card lacks, so one is opened
bool encodes(int codec) {
    if (codec != MEDIA_H264 && codec != MEDIA_HEVC) return false;
    static std::once_flag once[3];
    static bool known[3];
    std::call_once(once[codec], [&] {
        Encoder *e = open({codec, 640, 480, 500000, 30, 0, 1, 1, 1});
        known[codec] = e;
        delete e;
    });
    return known[codec];
}

// ---- The picture as the encoders take it: NV12 of their size, 16..235 ----
template <class T> void from_bgra(const T &m, int matrix, bool full, u8 *to, size_t step, u8 *c, size_t steps) {
    int w = m.width & ~1, h = m.height & ~1, k = (matrix == 6) + 2 * full, black = full ? 0 : 16;
    // Of 128
    static const char Y[4][4] = {{8, 79, 23}, {13, 64, 33}, {9, 92, 27}, {15, 75, 38}},
                      U[4][4] = {{56, -43, -13}, {56, -37, -19}, {64, -49, -15}, {64, -42, -22}},
                      V[4][4] = {{-5, -51, 56}, {-9, -47, 56}, {-6, -58, 64}, {-10, -54, 64}};
    const char *ky = Y[k], *ku = U[k], *kv = V[k];
    __m128i y4 = _mm_set1_epi32(*(int *)ky), u4 = _mm_set1_epi32(*(int *)ku), v4 = _mm_set1_epi32(*(int *)kv),
            half = _mm_set1_epi16(64), low = _mm_set1_epi16(black), mid = _mm_set1_epi16(128);
    auto shade = [&](const u8 *p) {
        return _mm_add_epi16(
            _mm_srai_epi16(_mm_add_epi16(_mm_hadd_epi16(_mm_maddubs_epi16(_mm_loadu_si128((__m128i *)p), y4),
                                                        _mm_maddubs_epi16(_mm_loadu_si128((__m128i *)(p + 16)), y4)),
                                         half),
                           7),
            low);
    };
    auto one = [](int b, int g, int r, const char *k, int add) {
        return (u8)std::clamp(((b * k[0] + g * k[1] + r * k[2] + 64) >> 7) + add, 0, 255);
    };
    for (int y = 0; y < h; y++) {
        const u8 *p = m.from[0] + (size_t)m.stride[0] * y;
        u8 *d = to + step * y;
        int x = 0;
        for (; x + 16 <= w; x += 16)
            _mm_storeu_si128((__m128i *)(d + x), _mm_packus_epi16(shade(p + x * 4), shade(p + x * 4 + 32)));
        for (; x < w; x++)
            d[x] = one(p[x * 4], p[x * 4 + 1], p[x * 4 + 2], ky, black);
        if (y & 1) continue;
        const u8 *q = p + m.stride[0];
        d = c + steps * (y / 2);
        x = 0;
        auto four = [&](int i) {
            __m128i a = _mm_avg_epu8(_mm_loadu_si128((__m128i *)(p + i)), _mm_loadu_si128((__m128i *)(q + i))),
                    b = _mm_avg_epu8(_mm_loadu_si128((__m128i *)(p + i + 16)),
                                     _mm_loadu_si128((__m128i *)(q + i + 16)));
            __m128 f = _mm_castsi128_ps(a), g = _mm_castsi128_ps(b);
            return _mm_avg_epu8(_mm_castps_si128(_mm_shuffle_ps(f, g, 0x88)),
                                _mm_castps_si128(_mm_shuffle_ps(f, g, 0xdd)));
        };
        for (; x + 16 <= w; x += 16) {
            __m128i a = four(x * 4), b = four(x * 4 + 32),
                    u = _mm_hadd_epi16(_mm_maddubs_epi16(a, u4), _mm_maddubs_epi16(b, u4)),
                    v = _mm_hadd_epi16(_mm_maddubs_epi16(a, v4), _mm_maddubs_epi16(b, v4));
            u = _mm_add_epi16(_mm_srai_epi16(_mm_add_epi16(u, half), 7), mid);
            v = _mm_add_epi16(_mm_srai_epi16(_mm_add_epi16(v, half), 7), mid);
            _mm_storeu_si128((__m128i *)(d + x), _mm_unpacklo_epi8(_mm_packus_epi16(u, u), _mm_packus_epi16(v, v)));
        }
        for (; x < w; x += 2) {
            int s[3];
            for (int i = 0; i < 3; i++)
                s[i] = (p[x * 4 + i] + p[x * 4 + 4 + i] + q[x * 4 + i] + q[x * 4 + 4 + i] + 2) >> 2;
            d[x] = one(s[0], s[1], s[2], ku, 128);
            d[x + 1] = one(s[0], s[1], s[2], kv, 128);
        }
    }
}

// One plane of `n` bytes a point to another size, between the four points around each; halved first as long as that
// would leave points out.
void resize(std::vector<u8> &half, const u8 *from, size_t stride, int w, int h, u8 *to, size_t step, int W, int H,
            int n) {
    std::vector<u8> next;
    while (w >= 2 * W && h >= 2 * H && w > 1 && h > 1) {
        int a = w / 2, b = h / 2;
        next.resize((size_t)a * b * n);
        for (int y = 0; y < b; y++) {
            const u8 *p = from + stride * 2 * y, *q = p + stride;
            u8 *d = &next[(size_t)a * n * y];
            for (int x = 0; x < a; x++) {
                for (int i = 0; i < n; i++) {
                    d[x * n + i] =
                        (p[2 * x * n + i] + p[(2 * x + 1) * n + i] + q[2 * x * n + i] + q[(2 * x + 1) * n + i] + 2) >>
                        2;
                }
            }
        }
        half.swap(next);
        from = half.data();
        stride = (size_t)a * n;
        w = a;
        h = b;
    }

    struct At {
        int a, b, f;
    };

    auto places = [](int from, int to) {
        std::vector<At> v(to);
        for (int i = 0; i < to; i++) {
            i64 p = std::max<i64>(0, ((2 * i + 1) * (i64)from * 128) / to - 128);
            int a = std::min<int>((int)(p >> 8), from - 1);
            v[i] = {a, std::min(a + 1, from - 1), (int)(p & 255)};
        }
        return v;
    };
    auto xs = places(w, W), ys = places(h, H);
    for (int y = 0; y < H; y++) {
        const u8 *p = from + stride * ys[y].a, *q = from + stride * ys[y].b;
        int g = ys[y].f;
        u8 *d = to + step * y;
        for (int x = 0; x < W; x++) {
            At a = xs[x];
            for (int i = 0; i < n; i++) {
                int s = p[a.a * n + i] * (256 - a.f) + p[a.b * n + i] * a.f,
                    t = q[a.a * n + i] * (256 - a.f) + q[a.b * n + i] * a.f;
                d[x * n + i] = (u8)((s * (256 - g) + t * g + 32768) >> 16);
            }
        }
    }
}

void prepare(Encoder &e, const media_encode &m, u8 *to) {
    int w = m.width & ~1, h = m.height & ~1, W = e.width, H = e.height;
    bool same = w == W && h == H;
    const u8 *y = m.from[0], *c = m.from[1];
    size_t ys = m.stride[0], cs = m.stride[1];
    if (m.format == MEDIA_BGRA) {
        u8 *at = to;
        if (!same) {
            e.picture.resize((size_t)w * h * 3 / 2);
            at = e.picture.data();
        }
        from_bgra(m, e.matrix, false, at, w, at + (size_t)w * h, w);
        if (same) return;
        y = at;
        c = at + (size_t)w * h;
        ys = cs = w;
    }
    if (same) {
        for (int i = 0; i < H; i++)
            memcpy(to + (size_t)W * i, y + ys * i, W);
        for (int i = 0; i < H / 2; i++)
            memcpy(to + (size_t)W * (H + i), c + cs * i, W);
    } else {
        resize(e.reduced, y, ys, w, h, to, W, W, H, 1);
        resize(e.reduced, c, cs, w / 2, h / 2, to + (size_t)W * H, W, W / 2, H / 2, 2);
    }
    if (m.format == MEDIA_NV12_FULL) {
        size_t n = (size_t)W * H;
        for (size_t i = 0; i < n; i++)
            to[i] = (u8)(((to[i] * 220 + 128) >> 8) + 16);
        for (size_t i = n; i < n * 3 / 2; i++)
            to[i] = (u8)((to[i] * 225 + 128 * 31 + 128) >> 8);
    }
}

// For VTPixelTransferSession (media/pixels.m)
bool change(const media_change &m) {
    int w = m.width & ~1, h = m.height & ~1, W = m.w & ~1, H = m.h & ~1;
    if (w < 2 || h < 2 || W < 2 || H < 2) return false;
    bool same = w == W && h == H;
    const u8 *y = m.from[0], *c = m.from[1];
    size_t ys = m.stride[0], cs = m.stride[1];
    bool full = m.format == MEDIA_NV12_FULL;
    std::vector<u8> own, half;
    if (m.format == MEDIA_BGRA) {
        if (same) {
            from_bgra(m, m.matrix, m.full, m.to[0], m.steps[0], m.to[1], m.steps[1]);
            return true;
        }
        own.resize((size_t)w * h * 3 / 2);
        u8 *at = own.data();
        from_bgra(m, m.matrix, m.full, at, w, at + (size_t)w * h, w);
        y = at;
        c = at + (size_t)w * h;
        ys = cs = w;
        full = m.full;
    }
    if (same) {
        for (int i = 0; i < H; i++)
            memcpy(m.to[0] + (size_t)m.steps[0] * i, y + ys * i, W);
        for (int i = 0; i < H / 2; i++)
            memcpy(m.to[1] + (size_t)m.steps[1] * i, c + cs * i, W);
    } else {
        resize(half, y, ys, w, h, m.to[0], m.steps[0], W, H, 1);
        resize(half, c, cs, w / 2, h / 2, m.to[1], m.steps[1], W / 2, H / 2, 2);
    }
    if (full != !!m.full) {
        for (int p = 0; p < 2; p++) {
            for (int i = 0; i < (p ? H / 2 : H); i++) {
                u8 *d = m.to[p] + (size_t)m.steps[p] * i;
                if (full) {
                    for (int x = 0; x < W; x++)
                        d[x] = (u8)(p ? (d[x] * 225 + 128 * 31 + 128) >> 8 : ((d[x] * 220 + 128) >> 8) + 16);
                } else {
                    for (int x = 0; x < W; x++) {
                        d[x] = (u8)std::clamp(
                            p ? ((d[x] - 128) * 291 + 128 * 256 + 128) >> 8 : ((d[x] - 16) * 298 + 128) >> 8, 0, 255);
                    }
                }
            }
        }
    }
    return true;
}

// What a card's encoder has to say; waits up to `ms` for one of the two.
void hear(Encoder &e, bool output, int ms) {
    ULONGLONG end = GetTickCount64() + ms;
    for (;;) {
        ComPtr<IMFMediaEvent> v;
        HRESULT r = e.events->GetEvent(MF_EVENT_FLAG_NO_WAIT, &v);
        MediaEventType what = MEUnknown;
        if (SUCCEEDED(r)) {
            v->GetType(&what);
            if (what == METransformNeedInput)
                e.wants++;
            else if (what == METransformHaveOutput)
                e.has++;
            continue;
        }
        if (r != MF_E_NO_EVENTS_AVAILABLE || (output ? e.has : e.wants) > 0 || GetTickCount64() >= end) return;
        Sleep(1);
    }
}

bool parameters(const u8 *p, size_t n, bool hevc) {
    for (size_t i = 0; i + 4 < n && i < 256; i++) {
        if (!p[i] && !p[i + 1] && p[i + 2] == 1 && (hevc ? (p[i + 3] >> 1 & 63) == 33 : (p[i + 3] & 31) == 7))
            return true;
    }
    return false;
}

// Windows' encoder does not write which colours it was told about, and who receives a picture without that guesses:
// BT.601 mostly, where WebKit made BT.709. So the words are put into the sequence parameter set, which every key
// picture brings.
void name_colours(std::vector<u8> &packet, int matrix, int transfer) {
    size_t from = 0, to = 0;
    for (size_t i = 0; i + 3 < packet.size() && !to; i++) {
        if (!packet[i] && !packet[i + 1] && packet[i + 2] == 1) {
            if (from)
                to = i;
            else if ((packet[i + 3] & 31) == 7)
                from = i + 3;
        }
    }
    if (!from) return;
    if (!to) to = packet.size();
    while (to > from && !packet[to - 1])
        to--;
    std::vector<u8> bits;
    int zeros = 0;
    for (size_t i = from; i < to; i++) {
        if (zeros >= 2 && packet[i] == 3) {
            zeros = 0;
            continue;
        }
        zeros = packet[i] ? 0 : zeros + 1;
        for (int b = 7; b >= 0; b--)
            bits.push_back(packet[i] >> b & 1);
    }
    size_t at = 8, n = bits.size();
    auto some = [&](int k) {
        u32 v = 0;
        while (k--) {
            v = v << 1 | (at < n ? (int)bits[at] : 0);
            at++;
        }
        return v;
    };
    auto golomb = [&] {
        int z = 0;
        while (at < n && !bits[at] && z < 31) {
            at++;
            z++;
        }
        return some(z + 1) - 1;
    };
    int profile = some(8);
    some(16);
    golomb();
    if (profile >= 100 || profile == 44) {
        if (golomb() == 3) some(1);
        golomb();
        golomb();
        some(1);
        if (some(1)) return;
    }
    golomb();
    u32 order = golomb();
    if (!order)
        golomb();
    else if (order == 1)
        return;
    golomb();
    some(1);
    golomb();
    golomb();
    if (!some(1)) some(1);
    some(1);
    if (some(1)) {
        for (int i = 0; i < 4; i++)
            golomb();
    }
    if (at >= n) return;
    std::vector<u8> add;
    auto put = [&](u32 v, int k) {
        while (k--)
            add.push_back(v >> k & 1);
    };
    auto signal = [&] {
        put(1, 1);
        put(5, 3);
        put(0, 1);
        put(1, 1);
        put(1, 8);
        put(transfer, 8);
        put(matrix == 6 ? 6 : 1, 8);
    };
    // No such words at all yet
    if (!some(1)) {
        size_t flag = at - 1;
        bits[flag] = 1;
        put(0, 2);
        signal();
        put(0, 5);
    } else {
        if (some(1)) {
            if (some(8) == 255) some(32);
        }
        if (some(1)) some(1);
        if (some(1)) return;
        bits.erase(bits.begin() + at - 1);
        at--;
        signal();
    }
    size_t end = bits.size();
    while (end && !bits[end - 1])
        end--;
    bits.resize(end);
    if (at > end) return;
    bits.insert(bits.begin() + at, add.begin(), add.end());
    while (bits.size() % 8)
        bits.push_back(0);
    std::vector<u8> made;
    zeros = 0;
    for (size_t i = 0; i < bits.size(); i += 8) {
        u8 v = 0;
        for (int b = 0; b < 8; b++)
            v = v << 1 | (u8)bits[i + b];
        if (zeros >= 2 && v <= 3) {
            made.push_back(3);
            zeros = 0;
        }
        made.push_back(v);
        zeros = v ? 0 : zeros + 1;
    }
    packet.erase(packet.begin() + from, packet.begin() + to);
    packet.insert(packet.begin() + from, made.begin(), made.end());
}

i64 packet(Encoder &e, media_encode &m) {
    for (int tries = 0; tries < 4; tries++) {
        MFT_OUTPUT_DATA_BUFFER o{};
        o.dwStreamID = e.out;
        DWORD status = 0;
        ComPtr<IMFSample> s;
        if (!(e.info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
            if (!e.own) {
                ComPtr<IMFMediaBuffer> b;
                if (FAILED(MFCreateSample(&e.own)) ||
                    FAILED(MFCreateMemoryBuffer(std::max<DWORD>(e.info.cbSize, e.width * e.height * 3 / 2 + 4096), &b)))
                    return -1;
                e.own->AddBuffer(b.Get());
            }
            ComPtr<IMFMediaBuffer> b;
            e.own->GetBufferByIndex(0, &b);
            b->SetCurrentLength(0);
            o.pSample = e.own.Get();
            o.pSample->AddRef();
        }
        HRESULT r = e.t->ProcessOutput(0, 1, &o, &status);
        s.Attach(o.pSample);
        if (o.pEvents) o.pEvents->Release();
        if (e.events && e.has) e.has--;
        if (r == MF_E_TRANSFORM_NEED_MORE_INPUT) return 0;
        if (r == MF_E_TRANSFORM_STREAM_CHANGE) {
            ComPtr<IMFMediaType> t;
            if (FAILED(e.t->GetOutputAvailableType(e.out, 0, &t)) || FAILED(e.t->SetOutputType(e.out, t.Get(), 0)))
                return -1;
            if (e.events) {
                hear(e, true, 100);
                if (!e.has) return 0;
            }
            continue;
        }
        if (FAILED(r) || !s) return -1;
        ComPtr<IMFMediaBuffer> b;
        BYTE *p;
        DWORD n = 0;
        LONGLONG at = 0;
        UINT32 clean = 0;
        if (FAILED(s->ConvertToContiguousBuffer(&b)) || FAILED(b->Lock(&p, 0, &n))) return -1;
        s->GetSampleTime(&at);
        s->GetUINT32(MFSampleExtension_CleanPoint, &clean);
        e.packet.clear();
        if (clean && !parameters(p, n, e.codec == MEDIA_HEVC)) {
            ComPtr<IMFMediaType> t;
            UINT32 size = 0;
            if (SUCCEEDED(e.t->GetOutputCurrentType(e.out, &t)) &&
                SUCCEEDED(t->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &size)) && size) {
                e.packet.resize(size);
                t->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, e.packet.data(), size, 0);
            }
        }
        e.packet.insert(e.packet.end(), p, p + n);
        b->Unlock();
        e.behind = std::max(0, e.behind - 1);
        if (clean && e.codec == MEDIA_H264) name_colours(e.packet, e.matrix, e.transfer);
        m.time = at / 10;
        m.key = clean != 0;
        m.data = e.packet.data();
        m.size = e.packet.size();
        return n ? 1 : 0;
    }
    return 0;
}

i64 encode(Encoder &e, media_encode &m) {
    if (m.from[0]) {
        if (m.bitrate > 0 && m.bitrate != e.bitrate) {
            e.bitrate = m.bitrate;
            set(e, CODECAPI_AVEncCommonMeanBitRate, std::max(m.bitrate, 20000));
        }
        if (m.key) set(e, CODECAPI_AVEncVideoForceKeyFrame, 1);
        ComPtr<IMFSample> s;
        ComPtr<IMFMediaBuffer> b;
        BYTE *p;
        DWORD n = e.width * e.height * 3 / 2;
        if (FAILED(MFCreateSample(&s)) || FAILED(MFCreateMemoryBuffer(n, &b)) || FAILED(b->Lock(&p, 0, 0))) return -1;
        prepare(e, m, p);
        b->Unlock();
        b->SetCurrentLength(n);
        s->AddBuffer(b.Get());
        if (m.time <= e.last) m.time = e.last + 1;
        s->SetSampleTime(m.time * 10);
        s->SetSampleDuration(333333);
        e.last = m.time;
        if (e.events) {
            hear(e, false, 500);
            if (!e.wants) return -1;
            e.wants--;
        }
        HRESULT r = e.t->ProcessInput(e.in, s.Get(), 0);
        if (FAILED(r)) {
            trace("      encoder: %lx\n", r);
            return -1;
        }
        e.behind++;
    }
    // One that always keeps a picture back is not waited for
    if (e.events) {
        hear(e, true, m.from[0] && !e.late ? 100 : 0);
        if (!e.has) {
            if (m.from[0] && e.behind > 1) e.late = true;
            return 0;
        }
    }
    return packet(e, m);
}
} // namespace

u64 encode_call(u32 what, u64 argument) {
    switch (what) {
    case MEDIA_ENCODES: return encodes((int)argument);
    case MEDIA_ENCODE_OPEN: {
        auto &m = *(media_encode_open *)argument;
        return (u64)open(m);
    }
    case MEDIA_ENCODE: {
        auto &m = *(media_encode *)argument;
        return encode(*(Encoder *)m.encoder, m);
    }
    case MEDIA_NV12_FROM: return change(*(media_change *)argument);
    case MEDIA_ENCODE_CLOSE: {
        Encoder *e = (Encoder *)argument;
        e->t->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        if (ComPtr<IMFShutdown> s; SUCCEEDED(e->t.As(&s))) s->Shutdown();
        delete e;
        return 0;
    }
    }
    return 0;
}
