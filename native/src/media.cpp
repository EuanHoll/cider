// Windows' own decoders (Media Foundation) for H.264, HEVC and AAC, asked by the Mac side's FFmpeg
// (media/ciderdec.c). Cider ships no decoder for these formats. A Windows without one ("N" editions; HEVC without
// Microsoft's extension) has the format missing.
#define _WIN32_WINNT 0x0A00
#include "host.h"
#include "../media/media.h"
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <codecapi.h>
#include <wincodec.h>
#include <d3d11_4.h>
#include <wrl/client.h>
#pragma comment(lib, "mfplat")
#pragma comment(lib, "mfuuid")
#pragma comment(lib, "ole32")
#pragma comment(lib, "windowscodecs")
#pragma comment(lib, "d3d11")
using Microsoft::WRL::ComPtr;

namespace {
// MFVideoFormat_HEVC
const GUID HEVC = {0x43564548, 0, 0x10, {0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71}};

struct Decoder {
    // card: the graphics card decodes; copy: its picture in memory, open: by whom it can be read just now
    bool video;
    int codec = 0;
    ComPtr<IMFMediaType> in;
    bool card = false;
    ComPtr<ID3D11Texture2D> copy;
    ComPtr<ID3D11DeviceContext> open;
    ComPtr<IMFTransform> t;
    MFT_OUTPUT_STREAM_INFO info{};
    ComPtr<IMFSample> own;
    ComPtr<IMFMediaBuffer> shown;

    // deep: 10 bits, brought down to 8 here
    int deep = 0;
    bool ended = false, input = false;
    std::vector<u8> eight;

    int width = 0, height = 0, stride = 0, left = 0, top = 0, lines = 0, matrix = 1, full = 0, rate = 0, channels = 0,
        bits = 32;
};

const GUID &format_of(int codec) {
    return codec == MEDIA_H264 ? MFVideoFormat_H264 : codec == MEDIA_HEVC ? HEVC : MFAudioFormat_AAC;
}

// COM and Media Foundation stay started for as long as this thread sleeps, for all threads of the program.
bool ready() {
    static std::once_flag once;
    static bool ok = false;
    std::call_once(once, [] {
        if (!LoadLibraryW(L"mfplat.dll")) return;
        static HANDLE done = CreateEventW(0, 1, 0, 0);
        CloseHandle(CreateThread(
            0, 0,
            [](void *) -> DWORD {
                ok = SUCCEEDED(CoInitializeEx(0, COINIT_MULTITHREADED)) &&
                     SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_LITE));
                SetEvent(done);
                Sleep(INFINITE);
                return 0;
            },
            0, 0, 0));
        WaitForSingleObject(done, INFINITE);
    });
    return ok;
}

ComPtr<IMFTransform> find(int codec) {
    bool sound = codec == MEDIA_AAC;
    MFT_REGISTER_TYPE_INFO type = {sound ? MFMediaType_Audio : MFMediaType_Video, format_of(codec)};
    IMFActivate **list = nullptr;
    UINT32 n = 0;
    ComPtr<IMFTransform> t;
    if (FAILED(MFTEnumEx(sound ? MFT_CATEGORY_AUDIO_DECODER : MFT_CATEGORY_VIDEO_DECODER,
                         MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, &type, nullptr, &list, &n)))
        return t;
    for (u32 i = 0; i < n; i++) {
        if (!t) list[i]->ActivateObject(IID_PPV_ARGS(&t));
        list[i]->Release();
    }
    CoTaskMemFree(list);
    return t;
}

bool has(int codec) {
    if (codec < MEDIA_H264 || codec > MEDIA_AAC || !ready()) return false;
    static std::once_flag once[4];
    static bool known[4];
    std::call_once(once[codec], [&] { known[codec] = find(codec) != nullptr; });
    return known[codec];
}

// Films are decoded by the graphics card, whose part for that has nothing else to do; only the smallest are not worth
// the way there and back. A wall of eight films of 640x800 cost the GPU process half as much as with Windows' decoder
// on the processor (55 % of one, not 105). CIDER_CARD_FILMS=pixels: above which size, to compare. Windows' decoder on
// the processor has to give every picture at once here (see
// open()), which leaves most of its threads without work: 1920x1080 with 60 pictures a second was more than it could
// do beside anything else, and a site that sees pictures dropped sends a smaller film. CIDER_SOFTWARE_FILMS=1:
// without the card, to compare.
struct Card {
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<IMFDXGIDeviceManager> manager;
};

std::mutex card_lock;
Card the_card;
int card_tries = 0;

// empty: there is none, or it was lost too often
Card card() {
    std::lock_guard g(card_lock);
    if (the_card.device && SUCCEEDED(the_card.device->GetDeviceRemovedReason())) return the_card;
    the_card = {};
    if (card_tries++ > 2 || GetEnvironmentVariableW(L"CIDER_SOFTWARE_FILMS", 0, 0)) return the_card;
    Card c;
    UINT token = 0;
    ComPtr<ID3D11Multithread> many;
    ComPtr<IDXGIDevice> first;
    HRESULT r = D3D11CreateDevice(0, D3D_DRIVER_TYPE_HARDWARE, 0,
                                  D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT, 0, 0,
                                  D3D11_SDK_VERSION, &c.device, 0, &c.context);
    if (SUCCEEDED(r)) r = c.context.As(&many);
    if (SUCCEEDED(r)) {
        many->SetMultithreadProtected(TRUE);
        r = MFCreateDXGIDeviceManager(&token, &c.manager);
    }
    if (SUCCEEDED(r)) r = c.manager->ResetDevice(c.device.Get(), token);
    // Behind a game's work the copy to memory would wait
    if (SUCCEEDED(r) && SUCCEEDED(c.device.As(&first))) first->SetGPUThreadPriority(7);
    trace("      films by the graphics card: %lx\n", r);
    if (SUCCEEDED(r)) the_card = c;
    return the_card;
}

// Picks what comes out: NV12 (or its 10-bit form) for pictures, 32-bit float for sound; and learns its measures.
bool choose_output(Decoder &d) {
    ComPtr<IMFMediaType> best;
    int score = 0;
    for (DWORD i = 0;; i++) {
        ComPtr<IMFMediaType> o;
        GUID s;
        if (FAILED(d.t->GetOutputAvailableType(0, i, &o))) break;
        if (FAILED(o->GetGUID(MF_MT_SUBTYPE, &s))) continue;
        int v = d.video                    ? s == MFVideoFormat_NV12   ? 2
                                             : s == MFVideoFormat_P010 ? 1
                                                                       : 0
                : s == MFAudioFormat_Float ? 2
                : s == MFAudioFormat_PCM   ? 1
                                           : 0;
        if (v > score) {
            score = v;
            best = o;
        }
    }
    if (!best || FAILED(d.t->SetOutputType(0, best.Get(), 0)) || FAILED(d.t->GetOutputStreamInfo(0, &d.info)))
        return false;
    d.own.Reset();
    d.copy.Reset();
    ComPtr<IMFMediaType> o;
    if (FAILED(d.t->GetOutputCurrentType(0, &o))) o = best;
    if (d.video) {
        UINT32 w = 0, h = 0, v = 0;
        MFGetAttributeSize(o.Get(), MF_MT_FRAME_SIZE, &w, &h);
        d.deep = score == 1;
        d.width = w;
        d.height = d.lines = h;
        d.left = d.top = 0;
        d.stride = SUCCEEDED(o->GetUINT32(MF_MT_DEFAULT_STRIDE, &v)) && (int)v > 0 ? v : w << d.deep;
        MFVideoArea a;
        if (SUCCEEDED(o->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, (UINT8 *)&a, sizeof a, 0)) && a.Area.cx > 0 &&
            a.OffsetX.value + a.Area.cx <= (int)w && a.OffsetY.value + a.Area.cy <= (int)h) {
            d.left = a.OffsetX.value & ~1;
            d.top = a.OffsetY.value & ~1;
            d.width = a.Area.cx;
            d.height = a.Area.cy;
        }
        d.matrix = SUCCEEDED(o->GetUINT32(MF_MT_YUV_MATRIX, &v)) ? v == MFVideoTransferMatrix_BT601 ? 6
                                                                   : v >= 4 && v <= 5               ? 9
                                                                                                    : 1
                   : h >= 720                                    ? 1
                                                                 : 6;
        d.full = SUCCEEDED(o->GetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, &v)) && v == MFNominalRange_0_255;
    } else {
        UINT32 v = 0;
        if (SUCCEEDED(o->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &v))) d.rate = v;
        if (SUCCEEDED(o->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &v))) d.channels = v;
        d.bits = SUCCEEDED(o->GetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, &v)) ? v : score == 2 ? 32 : 16;
    }
    return true;
}

// Makes the transform and begins; also in the middle of a film, when the graphics card was lost.
bool begin(Decoder &d, bool by_card) {
    d.t = find(d.codec);
    d.card = false;
    if (!d.t) return false;
    ComPtr<IMFAttributes> a;
    if (d.video && SUCCEEDED(d.t->GetAttributes(&a))) {
        // Without this it keeps up to 37 pictures back, and WebKit, which gives a few and then waits for the first,
        // waits for ever.
        a->SetUINT32(CODECAPI_AVLowLatencyMode, 1);
        UINT32 able = 0;
        if (by_card && SUCCEEDED(a->GetUINT32(MF_SA_D3D11_AWARE, &able)) && able) {
            if (Card c = card(); c.manager)
                d.card = SUCCEEDED(d.t->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)c.manager.Get()));
        }
        // On the processor it starts a thread for each of the PC's, and wakes them all for every picture, which for a
        // small film costs more than the film. With a wall of films it was over a hundred threads.
        if (!d.card && !GetEnvironmentVariableW(L"CIDER_MANY_WORKERS", 0, 0))
            a->SetUINT32(CODECAPI_AVDecNumWorkerThreads, 1);
    }
    if (FAILED(d.t->SetInputType(0, d.in.Get(), 0)) || !choose_output(d)) return d.card && begin(d, false);
    d.t->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    d.t->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    return true;
}

Decoder *open(const media_open &m) {
    if (!has(m.codec)) return nullptr;
    auto d = std::make_unique<Decoder>();
    d->codec = m.codec;
    d->video = m.codec != MEDIA_AAC;
    if (FAILED(MFCreateMediaType(&d->in))) return nullptr;
    IMFMediaType *in = d->in.Get();
    in->SetGUID(MF_MT_MAJOR_TYPE, d->video ? MFMediaType_Video : MFMediaType_Audio);
    in->SetGUID(MF_MT_SUBTYPE, format_of(m.codec));
    if (d->video) {
        if (m.width > 0 && m.height > 0) MFSetAttributeSize(in, MF_MT_FRAME_SIZE, m.width, m.height);
        in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_MixedInterlaceOrProgressive);
    } else { // HEAACWAVEINFO's end, then the AudioSpecificConfig
        std::vector<u8> u(12 + m.setup_size);
        u[2] = 0xfe;
        memcpy(u.data() + 12, m.setup, m.setup_size);
        in->SetBlob(MF_MT_USER_DATA, u.data(), (UINT32)u.size());
        in->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0);
        in->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, d->rate = m.rate);
        in->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, d->channels = m.channels);
    }
    static const i64 least = [] {
        wchar_t v[16];
        return GetEnvironmentVariableW(L"CIDER_CARD_FILMS", v, 16) ? _wtoi64(v) : 100000;
    }();
    return begin(*d, (i64)m.width * m.height > least) ? d.release() : nullptr;
}

i64 send(Decoder &d, const media_data &m) {
    if (!m.data || m.size <= 0) {
        d.ended = true;
        d.t->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        d.t->ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0);
        return 0;
    }
    ComPtr<IMFSample> s;
    ComPtr<IMFMediaBuffer> b;
    BYTE *p;
    if (FAILED(MFCreateSample(&s)) || FAILED(MFCreateMemoryBuffer(m.size, &b)) || FAILED(b->Lock(&p, 0, 0))) return -1;
    memcpy(p, m.data, m.size);
    b->Unlock();
    b->SetCurrentLength(m.size);
    s->AddBuffer(b.Get());
    s->SetSampleTime(m.time * 100);
    s->SetSampleDuration(100);
    HRESULT r = d.t->ProcessInput(0, s.Get(), 0);
    return r == MF_E_NOTACCEPTING ? 1 : FAILED(r) ? -1 : 0;
}

// A picture that lies in the card, brought to memory. The decoder's textures are often larger than the picture, and
// hold many of them.
bool fetch(Decoder &d, IMFDXGIBuffer *b, BYTE *&p, DWORD &n) {
    Card c = card();
    ComPtr<ID3D11Texture2D> t;
    ComPtr<ID3D11Device> its;
    UINT which = 0;
    D3D11_TEXTURE2D_DESC w{}, have{};
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(b->GetResource(IID_PPV_ARGS(&t))) || FAILED(b->GetSubresourceIndex(&which))) return false;
    t->GetDevice(&its);
    if (its != c.device) return false;
    t->GetDesc(&w);
    if (d.copy) d.copy->GetDesc(&have);
    if (have.Width != w.Width || have.Height != w.Height || have.Format != w.Format) {
        d.copy.Reset();
        w.ArraySize = w.MipLevels = 1;
        w.Usage = D3D11_USAGE_STAGING;
        w.BindFlags = w.MiscFlags = 0;
        w.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        if (FAILED(c.device->CreateTexture2D(&w, 0, &d.copy))) return false;
    }
    c.context->CopySubresourceRegion(d.copy.Get(), 0, 0, 0, 0, t.Get(), which, 0);
    if (FAILED(c.context->Map(d.copy.Get(), 0, D3D11_MAP_READ, 0, &m))) return false;
    d.open = c.context;
    p = (BYTE *)m.pData;
    d.stride = m.RowPitch;
    d.lines = w.Height;
    n = (DWORD)(m.RowPitch * w.Height * 3 / 2);
    return true;
}

void drop(Decoder &d) {
    if (d.open) {
        d.open->Unmap(d.copy.Get(), 0);
        d.open.Reset();
    }
    if (d.shown) {
        d.shown->Unlock();
        d.shown.Reset();
    }
}

i64 receive(Decoder &d, media_frame &m) {
    // From the next whole picture on it goes on, with the card's new start or without it
    drop(d);
    auto lost = [&] { return d.card && begin(d, card_tries < 3) ? 0 : -1; };
    for (int tries = 0; tries < 8; tries++) {
        MFT_OUTPUT_DATA_BUFFER o{};
        DWORD status = 0;
        ComPtr<IMFSample> s;
        if (!(d.info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
            if (!d.own) {
                ComPtr<IMFMediaBuffer> b;
                if (FAILED(MFCreateSample(&d.own)) ||
                    FAILED(MFCreateAlignedMemoryBuffer(std::max<DWORD>(d.info.cbSize, 4096), MF_64_BYTE_ALIGNMENT, &b)))
                    return -1;
                d.own->AddBuffer(b.Get());
            }
            ComPtr<IMFMediaBuffer> b;
            d.own->GetBufferByIndex(0, &b);
            b->SetCurrentLength(0);
            o.pSample = d.own.Get();
            o.pSample->AddRef();
        }
        HRESULT r = d.t->ProcessOutput(0, 1, &o, &status);
        s.Attach(o.pSample);
        if (o.pEvents) o.pEvents->Release();
        if (r == MF_E_TRANSFORM_NEED_MORE_INPUT) return d.ended ? 2 : 0;
        if (r == MF_E_TRANSFORM_STREAM_CHANGE || r == MF_E_TRANSFORM_TYPE_NOT_SET) {
            if (!choose_output(d)) return -1;
            continue;
        }
        if (FAILED(r) || !s) return lost();
        BYTE *p;
        DWORD n = 0;
        LONGLONG at = 0;
        ComPtr<IMFMediaBuffer> one;
        ComPtr<IMFDXGIBuffer> there;
        if (d.card && SUCCEEDED(s->GetBufferByIndex(0, &one)) && SUCCEEDED(one.As(&there))) {
            if (!fetch(d, there.Get(), p, n)) return lost();
        } else if (FAILED(s->ConvertToContiguousBuffer(&d.shown)) || FAILED(d.shown->Lock(&p, 0, &n))) {
            d.shown.Reset();
            return -1;
        }
        s->GetSampleTime(&at);
        if (!n) {
            drop(d);
            continue;
        }
        if (d.video) {
            m.time = (at + (at < 0 ? -50 : 50)) / 100;
            m.width = d.width;
            m.height = d.height;
            m.matrix = d.matrix;
            m.full = d.full;
            m.stride = d.stride;
            if (d.info.cbSize && n < (u64)d.stride * d.lines * 3 / 2) return -1;
            const u8 *y = p + (size_t)d.stride * d.top + (d.left << d.deep),
                     *c = p + (size_t)d.stride * d.lines + (size_t)d.stride * (d.top / 2) + (d.left << d.deep);
            if (d.deep) { // the upper 8 of every 16 bits
                int w = (d.width + 1) & ~1, h = (d.height + 1) & ~1;
                d.eight.resize((size_t)w * h * 3 / 2);
                __m128i low = _mm_set1_epi16(0xff);
                for (int line = 0; line < h * 3 / 2; line++) {
                    const u16 *from =
                        (const u16 *)(line < h ? y + (size_t)d.stride * line : c + (size_t)d.stride * (line - h));
                    u8 *to = &d.eight[(size_t)w * line];
                    int x = 0;
                    for (; x + 16 <= w; x += 16) {
                        _mm_storeu_si128(
                            (__m128i *)(to + x),
                            _mm_packus_epi16(
                                _mm_and_si128(_mm_srli_epi16(_mm_loadu_si128((__m128i *)(from + x)), 8), low),
                                _mm_and_si128(_mm_srli_epi16(_mm_loadu_si128((__m128i *)(from + x + 8)), 8), low)));
                    }
                    for (; x < w; x++)
                        to[x] = from[x] >> 8;
                }
                m.stride = w;
                y = d.eight.data();
                c = y + (size_t)w * h;
            }
            m.data[0] = y;
            m.data[1] = c;
            return 1;
        }
        m.rate = d.rate;
        m.channels = d.channels;
        m.samples = n / (d.bits / 8 * d.channels);
        m.data[0] = p;
        if (d.bits == 16) {
            d.eight.resize(n * 2);
            for (DWORD i = 0; i < n / 2; i++)
                ((float *)d.eight.data())[i] = ((int16_t *)p)[i] / 32768.f;
            m.data[0] = d.eight.data();
        }
        return 1;
    }
    return 0;
}
} // namespace

// HEIC pictures: Windows reads them when it has the HEIF and HEVC extensions.
static bool picture(media_picture &p) {
    ComPtr<IWICImagingFactory> f;
    ComPtr<IWICStream> s;
    ComPtr<IWICBitmapDecoder> d;
    ComPtr<IWICBitmapFrameDecode> one;
    ComPtr<IWICBitmapSource> out;
    UINT w = 0, h = 0;
    if (p.size > UINT32_MAX || !ready() ||
        FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f))) ||
        FAILED(f->CreateStream(&s)) || FAILED(s->InitializeFromMemory((BYTE *)p.data, (DWORD)p.size)))
        return false;
    if (FAILED(f->CreateDecoderFromStream(s.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &d)) ||
        FAILED(d->GetFrame(0, &one)) || FAILED(one->GetSize(&w, &h)) || !w || !h)
        return false;
    if (!p.pixels) {
        p.width = w;
        p.height = h;
        return true;
    }
    if ((int)w != p.width || (int)h != p.height || (u64)w * h * 4 > UINT32_MAX) return false;
    return SUCCEEDED(WICConvertBitmapSource(GUID_WICPixelFormat32bppPBGRA, one.Get(), &out)) &&
           SUCCEEDED(out->CopyPixels(nullptr, w * 4, w * h * 4, (BYTE *)p.pixels));
}

// The card's start takes a quarter of a second, and a program learns of its first film only half of that before the
// pictures are due: the film began with a gap of 20. So the program that shows films does it soon after its own
// start, when Safari's window is there.
void media_ahead() {
    CloseHandle(CreateThread(
        0, 0,
        [](void *) -> DWORD {
            Sleep(2000);
            if (ready()) card();
            return 0;
        },
        0, 0, 0));
}

bool media_ready() { return ready(); }

u64 media_call(u32 what, u64 argument) {
    if (what >= MEDIA_FILM_SEND && what <= MEDIA_FILM_ASK) return film_call(what, argument);
    if (what >= MEDIA_ENCODES && what <= MEDIA_NV12_FROM) return encode_call(what, argument);
    if (what >= CAPTURE_LIST && what <= CAPTURE_UNPICK) return capture_call(what, argument);
    Decoder *d = (Decoder *)argument;
    switch (what) {
    case MEDIA_HAS: return has((int)argument);
    case MEDIA_OPEN: return (u64)open(*(media_open *)argument);
    case MEDIA_SEND: {
        auto &m = *(media_data *)argument;
        return send(*(Decoder *)m.decoder, m);
    }
    case MEDIA_RECEIVE: {
        auto &m = *(media_frame *)argument;
        return receive(*(Decoder *)m.decoder, m);
    }
    case MEDIA_FLUSH:
        drop(*d);
        d->t->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        if (d->ended) d->t->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
        d->ended = false;
        return 0;
    case MEDIA_CLOSE:
        drop(*d);
        delete d;
        return 0;
    case MEDIA_PICTURE: return picture(*(media_picture *)argument);
    }
    return 0;
}
