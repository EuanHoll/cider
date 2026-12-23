// Windows' own decoders (Media Foundation) for H.264, HEVC and AAC, asked by the Mac side's FFmpeg (media/ciderdec.c).
// Cider ships no decoder for these formats. A Windows without one ("N" editions; HEVC without Microsoft's extension) has the format missing.
#define _WIN32_WINNT 0x0A00
#include "host.h"
#include "../media/media.h"
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <codecapi.h>
#include <wincodec.h>
#include <wrl/client.h>
#pragma comment(lib, "mfplat")
#pragma comment(lib, "mfuuid")
#pragma comment(lib, "ole32")
#pragma comment(lib, "windowscodecs")
using Microsoft::WRL::ComPtr;

namespace {
const GUID HEVC = {0x43564548, 0, 0x10, {0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71}};       // MFVideoFormat_HEVC
struct Decoder {
    bool video; ComPtr<IMFTransform> t; MFT_OUTPUT_STREAM_INFO info{}; ComPtr<IMFSample> own; ComPtr<IMFMediaBuffer> shown;
    int deep = 0; bool ended = false, input = false; std::vector<u8> eight;                  // deep: 10 bits, brought down to 8 here
    int width = 0, height = 0, stride = 0, left = 0, top = 0, lines = 0, matrix = 1, full = 0, rate = 0, channels = 0, bits = 32;
};
const GUID &format_of(int codec) { return codec == MEDIA_H264 ? MFVideoFormat_H264 : codec == MEDIA_HEVC ? HEVC : MFAudioFormat_AAC; }

// COM and Media Foundation stay started for as long as this thread sleeps, for all threads of the program.
bool ready() {
    static std::once_flag once; static bool ok = false;
    std::call_once(once, [] {
        if (!LoadLibraryW(L"mfplat.dll")) return;
        static HANDLE done = CreateEventW(0, 1, 0, 0);
        CloseHandle(CreateThread(0, 0, [](void *) -> DWORD { ok = SUCCEEDED(CoInitializeEx(0, COINIT_MULTITHREADED)) && SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_LITE)); SetEvent(done); Sleep(INFINITE); return 0; }, 0, 0, 0));
        WaitForSingleObject(done, INFINITE);
    });
    return ok;
}
ComPtr<IMFTransform> find(int codec) {
    bool sound = codec == MEDIA_AAC; MFT_REGISTER_TYPE_INFO type = {sound ? MFMediaType_Audio : MFMediaType_Video, format_of(codec)}; IMFActivate **list = nullptr; UINT32 n = 0; ComPtr<IMFTransform> t;
    if (FAILED(MFTEnumEx(sound ? MFT_CATEGORY_AUDIO_DECODER : MFT_CATEGORY_VIDEO_DECODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, &type, nullptr, &list, &n))) return t;
    for (u32 i = 0; i < n; i++) { if (!t) list[i]->ActivateObject(IID_PPV_ARGS(&t)); list[i]->Release(); }
    CoTaskMemFree(list); return t;
}
bool has(int codec) {
    if (codec < MEDIA_H264 || codec > MEDIA_AAC || !ready()) return false;
    static std::once_flag once[4]; static bool known[4]; std::call_once(once[codec], [&] { known[codec] = find(codec) != nullptr; }); return known[codec];
}

// Picks what comes out: NV12 (or its 10-bit form) for pictures, 32-bit float for sound; and learns its measures.
bool choose_output(Decoder &d) {
    ComPtr<IMFMediaType> best; int score = 0;
    for (DWORD i = 0;; i++) {
        ComPtr<IMFMediaType> o; GUID s; if (FAILED(d.t->GetOutputAvailableType(0, i, &o))) break;
        if (FAILED(o->GetGUID(MF_MT_SUBTYPE, &s))) continue;
        int v = d.video ? s == MFVideoFormat_NV12 ? 2 : s == MFVideoFormat_P010 ? 1 : 0 : s == MFAudioFormat_Float ? 2 : s == MFAudioFormat_PCM ? 1 : 0;
        if (v > score) score = v, best = o;
    }
    if (!best || FAILED(d.t->SetOutputType(0, best.Get(), 0)) || FAILED(d.t->GetOutputStreamInfo(0, &d.info))) return false;
    d.own.Reset(); ComPtr<IMFMediaType> o; if (FAILED(d.t->GetOutputCurrentType(0, &o))) o = best;
    if (d.video) {
        UINT32 w = 0, h = 0, v = 0; MFGetAttributeSize(o.Get(), MF_MT_FRAME_SIZE, &w, &h); d.deep = score == 1; d.width = w; d.height = d.lines = h; d.left = d.top = 0;
        d.stride = SUCCEEDED(o->GetUINT32(MF_MT_DEFAULT_STRIDE, &v)) && (int)v > 0 ? v : w << d.deep;
        MFVideoArea a; if (SUCCEEDED(o->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, (UINT8 *)&a, sizeof a, 0)) && a.Area.cx > 0 && a.OffsetX.value + a.Area.cx <= (int)w && a.OffsetY.value + a.Area.cy <= (int)h) d.left = a.OffsetX.value & ~1, d.top = a.OffsetY.value & ~1, d.width = a.Area.cx, d.height = a.Area.cy;
        d.matrix = SUCCEEDED(o->GetUINT32(MF_MT_YUV_MATRIX, &v)) ? v == MFVideoTransferMatrix_BT601 ? 6 : v >= 4 && v <= 5 ? 9 : 1 : h >= 720 ? 1 : 6;
        d.full = SUCCEEDED(o->GetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, &v)) && v == MFNominalRange_0_255;
    } else {
        UINT32 v = 0; if (SUCCEEDED(o->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &v))) d.rate = v; if (SUCCEEDED(o->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &v))) d.channels = v; d.bits = SUCCEEDED(o->GetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, &v)) ? v : score == 2 ? 32 : 16;
    }
    return true;
}

Decoder *open(const media_open &m) {
    if (!has(m.codec)) return nullptr;
    auto d = std::make_unique<Decoder>(); d->video = m.codec != MEDIA_AAC; d->t = find(m.codec); ComPtr<IMFMediaType> in; if (!d->t || FAILED(MFCreateMediaType(&in))) return nullptr;
    in->SetGUID(MF_MT_MAJOR_TYPE, d->video ? MFMediaType_Video : MFMediaType_Audio); in->SetGUID(MF_MT_SUBTYPE, format_of(m.codec));
    if (d->video) {
        if (m.width > 0 && m.height > 0) MFSetAttributeSize(in.Get(), MF_MT_FRAME_SIZE, m.width, m.height);
        in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_MixedInterlaceOrProgressive);
        // Without this it keeps up to 37 pictures back, and WebKit, which gives a few and then waits for the first, waits for ever.
        ComPtr<IMFAttributes> a; if (SUCCEEDED(d->t->GetAttributes(&a))) a->SetUINT32(CODECAPI_AVLowLatencyMode, 1);
    } else {                                                // HEAACWAVEINFO's end, then the AudioSpecificConfig
        std::vector<u8> u(12 + m.setup_size); u[2] = 0xfe; memcpy(u.data() + 12, m.setup, m.setup_size); in->SetBlob(MF_MT_USER_DATA, u.data(), (UINT32)u.size());
        in->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0); in->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, d->rate = m.rate); in->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, d->channels = m.channels);
    }
    if (FAILED(d->t->SetInputType(0, in.Get(), 0)) || !choose_output(*d)) return nullptr;
    d->t->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0); d->t->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0); return d.release();
}

i64 send(Decoder &d, const media_data &m) {
    if (!m.data || m.size <= 0) { d.ended = true; d.t->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0); d.t->ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0); return 0; }
    ComPtr<IMFSample> s; ComPtr<IMFMediaBuffer> b; BYTE *p;
    if (FAILED(MFCreateSample(&s)) || FAILED(MFCreateMemoryBuffer(m.size, &b)) || FAILED(b->Lock(&p, 0, 0))) return -1;
    memcpy(p, m.data, m.size); b->Unlock(); b->SetCurrentLength(m.size); s->AddBuffer(b.Get()); s->SetSampleTime(m.time * 100); s->SetSampleDuration(100);
    HRESULT r = d.t->ProcessInput(0, s.Get(), 0); return r == MF_E_NOTACCEPTING ? 1 : FAILED(r) ? -1 : 0;
}

void drop(Decoder &d) { if (d.shown) { d.shown->Unlock(); d.shown.Reset(); } }
i64 receive(Decoder &d, media_frame &m) {
    drop(d);
    for (int tries = 0; tries < 8; tries++) {
        MFT_OUTPUT_DATA_BUFFER o{}; DWORD status = 0; ComPtr<IMFSample> s;
        if (!(d.info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
            if (!d.own) { ComPtr<IMFMediaBuffer> b; if (FAILED(MFCreateSample(&d.own)) || FAILED(MFCreateAlignedMemoryBuffer(std::max<DWORD>(d.info.cbSize, 4096), MF_64_BYTE_ALIGNMENT, &b))) return -1; d.own->AddBuffer(b.Get()); }
            ComPtr<IMFMediaBuffer> b; d.own->GetBufferByIndex(0, &b); b->SetCurrentLength(0); o.pSample = d.own.Get(); o.pSample->AddRef();
        }
        HRESULT r = d.t->ProcessOutput(0, 1, &o, &status); s.Attach(o.pSample); if (o.pEvents) o.pEvents->Release();
        if (r == MF_E_TRANSFORM_NEED_MORE_INPUT) return d.ended ? 2 : 0;
        if (r == MF_E_TRANSFORM_STREAM_CHANGE || r == MF_E_TRANSFORM_TYPE_NOT_SET) { if (!choose_output(d)) return -1; continue; }
        if (FAILED(r) || !s) return -1;
        BYTE *p; DWORD n = 0; LONGLONG at = 0; if (FAILED(s->ConvertToContiguousBuffer(&d.shown)) || FAILED(d.shown->Lock(&p, 0, &n))) { d.shown.Reset(); return -1; }
        s->GetSampleTime(&at); if (!n) { drop(d); continue; }
        if (d.video) {
            m.time = (at + (at < 0 ? -50 : 50)) / 100; m.width = d.width; m.height = d.height; m.matrix = d.matrix; m.full = d.full; m.stride = d.stride;
            if (d.info.cbSize && n < (u64)d.stride * d.lines * 3 / 2) return -1;
            const u8 *y = p + (size_t)d.stride * d.top + (d.left << d.deep), *c = p + (size_t)d.stride * d.lines + (size_t)d.stride * (d.top / 2) + (d.left << d.deep);
            if (d.deep) {                                   // the upper 8 of every 16 bits
                int w = (d.width + 1) & ~1, h = (d.height + 1) & ~1; d.eight.resize((size_t)w * h * 3 / 2); __m128i low = _mm_set1_epi16(0xff);
                for (int line = 0; line < h * 3 / 2; line++) {
                    const u16 *from = (const u16 *)(line < h ? y + (size_t)d.stride * line : c + (size_t)d.stride * (line - h)); u8 *to = &d.eight[(size_t)w * line]; int x = 0;
                    for (; x + 16 <= w; x += 16) _mm_storeu_si128((__m128i *)(to + x), _mm_packus_epi16(_mm_and_si128(_mm_srli_epi16(_mm_loadu_si128((__m128i *)(from + x)), 8), low), _mm_and_si128(_mm_srli_epi16(_mm_loadu_si128((__m128i *)(from + x + 8)), 8), low)));
                    for (; x < w; x++) to[x] = from[x] >> 8;
                }
                m.stride = w; y = d.eight.data(); c = y + (size_t)w * h;
            }
            m.data[0] = y; m.data[1] = c; return 1;
        }
        m.rate = d.rate; m.channels = d.channels; m.samples = n / (d.bits / 8 * d.channels); m.data[0] = p;
        if (d.bits == 16) { d.eight.resize(n * 2); for (DWORD i = 0; i < n / 2; i++) ((float *)d.eight.data())[i] = ((int16_t *)p)[i] / 32768.f; m.data[0] = d.eight.data(); }
        return 1;
    }
    return 0;
}
}

// HEIC pictures: Windows reads them when it has the HEIF and HEVC extensions.
static bool picture(media_picture &p) {
    ComPtr<IWICImagingFactory> f; ComPtr<IWICStream> s; ComPtr<IWICBitmapDecoder> d; ComPtr<IWICBitmapFrameDecode> one; ComPtr<IWICBitmapSource> out; UINT w = 0, h = 0;
    if (p.size > UINT32_MAX || !ready() || FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f))) || FAILED(f->CreateStream(&s)) || FAILED(s->InitializeFromMemory((BYTE *)p.data, (DWORD)p.size))) return false;
    if (FAILED(f->CreateDecoderFromStream(s.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &d)) || FAILED(d->GetFrame(0, &one)) || FAILED(one->GetSize(&w, &h)) || !w || !h) return false;
    if (!p.pixels) { p.width = w; p.height = h; return true; }
    if ((int)w != p.width || (int)h != p.height || (u64)w * h * 4 > UINT32_MAX) return false;
    return SUCCEEDED(WICConvertBitmapSource(GUID_WICPixelFormat32bppPBGRA, one.Get(), &out)) && SUCCEEDED(out->CopyPixels(nullptr, w * 4, w * h * 4, (BYTE *)p.pixels));
}

u64 media_call(u32 what, u64 argument) {
    if (what >= MEDIA_FILM_SEND && what <= MEDIA_FILM_ASK) return film_call(what, argument);
    Decoder *d = (Decoder *)argument;
    switch (what) {
    case MEDIA_HAS: return has((int)argument);
    case MEDIA_OPEN: return (u64)open(*(media_open *)argument);
    case MEDIA_SEND: { auto &m = *(media_data *)argument; return send(*(Decoder *)m.decoder, m); }
    case MEDIA_RECEIVE: { auto &m = *(media_frame *)argument; return receive(*(Decoder *)m.decoder, m); }
    case MEDIA_FLUSH: drop(*d); d->t->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0); if (d->ended) d->t->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0); d->ended = false; return 0;
    case MEDIA_CLOSE: drop(*d); delete d; return 0;
    case MEDIA_PICTURE: return picture(*(media_picture *)argument);
    }
    return 0;
}
