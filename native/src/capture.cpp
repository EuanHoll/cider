// Cameras (Media Foundation) and microphones (WASAPI) for calls: asked by compat/devices.m and media/capture.m.
// WebKit opens one only after the user has said yes. A program started with CIDER_BACKGROUND, which is every test,
// can neither open a real device nor see one: it has the stand-ins that the file named by CIDER_CAPTURE lists, or
// none. One line each, read again at every question, so that a test can pull one out:
//   camera;id;name;hue 0..255     bars in the picture and a square that moves with the clock
//   microphone;id;name;hertz      a tone
//   screen;id;name;hue            what is picked at once when a page wants to show a screen; window;... the same for a window; none: as if the user had cancelled
//   forbidden;camera              as if switched off in Windows' privacy settings
// What is opened and closed goes to a file of the same name with .log added.
// Without CIDER_BACKGROUND the stand-ins do not exist.
#define _WIN32_WINNT 0x0A00
#include "host.h"
#include "screen.h"
#include "../media/media.h"
#include <audioclient.h>
#include <cfgmgr32.h>
#include <condition_variable>
#include <ks.h>
#include <ksmedia.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>
#pragma comment(lib, "cfgmgr32")
using Microsoft::WRL::ComPtr;

namespace {
// KSCATEGORY_VIDEO_CAMERA: without the infrared ones for signing in
const GUID VIDEO_CAMERAS = {0xe5323777, 0xf976, 0x4f5b, {0x9b, 0x55, 0xb9, 0x46, 0x99, 0xc4, 0x6e, 0x44}};

// PKEY_Device_FriendlyName
const PROPERTYKEY NAME = {{0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}}, 14};

bool testing() {
    static bool b = GetEnvironmentVariableW(L"CIDER_BACKGROUND", 0, 0) != 0;
    return b;
}

std::string narrow(const wchar_t *s) {
    std::string r(WideCharToMultiByte(CP_UTF8, 0, s, -1, 0, 0, 0, 0), 0);
    WideCharToMultiByte(CP_UTF8, 0, s, -1, r.data(), (int)r.size(), 0, 0);
    if (!r.empty()) r.pop_back();
    return r;
}

std::wstring widen(const std::string &s) {
    std::wstring r(MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), 0, 0), 0);
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), r.data(), (int)r.size());
    return r;
}

bool com() {
    static bool ok = [] {
        CO_MTA_USAGE_COOKIE c;
        return SUCCEEDED(CoIncrementMTAUsage(&c));
    }();
    return ok;
}

// Missing in Windows' "N" editions
template <class F> F from(const wchar_t *library, const char *name) {
    HMODULE m = LoadLibraryW(library);
    return m ? (F)GetProcAddress(m, name) : nullptr;
}

struct Device {
    int kind;
    std::string id, name;
    bool usual = false;
    int number = 0;
};

std::vector<Device> standins(std::vector<std::string> *forbidden = nullptr) {
    std::vector<Device> all;
    wchar_t path[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"CIDER_CAPTURE", path, MAX_PATH);
    if (!n || n >= MAX_PATH) return all;
    FILE *f = _wfopen(path, L"rb");
    if (!f) return all;
    char line[512];
    bool seen[6] = {};
    while (fgets(line, sizeof line, f)) {
        std::string s = line;
        while (!s.empty() && (u8)s.back() <= ' ')
            s.pop_back();
        std::vector<std::string> p(1);
        for (char c : s) {
            if (c == ';')
                p.emplace_back();
            else
                p.back() += c;
        }
        int kind = p[0] == "camera"       ? CAPTURE_CAMERA
                   : p[0] == "microphone" ? CAPTURE_MICROPHONE
                   : p[0] == "window"     ? CAPTURE_WINDOW
                   : p[0] == "screen"     ? CAPTURE_SCREEN
                                          : 0;
        if (p[0] == "forbidden" && p.size() > 1 && forbidden) forbidden->push_back(p[1]);
        if (kind && p.size() >= 4) {
            all.push_back({kind, p[1], p[2], !seen[kind], atoi(p[3].c_str())});
            seen[kind] = true;
        }
    }
    fclose(f);
    return all;
}

ComPtr<IMMDeviceEnumerator> sounds() {
    ComPtr<IMMDeviceEnumerator> e;
    if (com()) CoCreateInstance(__uuidof(MMDeviceEnumerator), 0, CLSCTX_ALL, IID_PPV_ARGS(&e));
    return e;
}

std::vector<ComPtr<IMFActivate>> cameras() {
    std::vector<ComPtr<IMFActivate>> all;
    ComPtr<IMFAttributes> a;
    IMFActivate **found = nullptr;
    UINT32 n = 0;
    static auto list =
        from<HRESULT(STDAPICALLTYPE *)(IMFAttributes *, IMFActivate ***, UINT32 *)>(L"mf.dll", "MFEnumDeviceSources");
    if (!com() || !media_ready() || !list || FAILED(MFCreateAttributes(&a, 2))) return all;
    a->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
    a->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_CATEGORY, VIDEO_CAMERAS);
    if (FAILED(list(a.Get(), &found, &n))) return all;
    for (u32 i = 0; i < n; i++) {
        all.emplace_back();
        all.back().Attach(found[i]);
    }
    CoTaskMemFree(found);
    return all;
}

std::string text(IMFActivate *a, const GUID &key) {
    LPWSTR s = nullptr;
    UINT32 n;
    if (FAILED(a->GetAllocatedString(key, &s, &n))) return "";
    std::string r = narrow(s);
    CoTaskMemFree(s);
    return r;
}

std::vector<Device> devices(int kind) {
    // The only list of these is the one Windows shows the user
    std::vector<Device> all;
    if (kind >= CAPTURE_WINDOW && !testing()) return all;
    if (testing()) {
        if (kind != CAPTURE_SPEAKER) {
            for (auto &d : standins())
                if (d.kind == kind) all.push_back(d);
        }
        return all;
    }
    if (kind == CAPTURE_CAMERA) {
        for (auto &a : cameras()) {
            all.push_back({kind, text(a.Get(), MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK),
                           text(a.Get(), MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME), all.empty()});
        }
    } else if (auto e = sounds()) {
        EDataFlow way = kind == CAPTURE_SPEAKER ? eRender : eCapture;
        ComPtr<IMMDeviceCollection> c;
        ComPtr<IMMDevice> d;
        UINT n = 0;
        LPWSTR id = nullptr;
        std::string usual;
        if (SUCCEEDED(e->GetDefaultAudioEndpoint(way, way == eCapture ? eCommunications : eMultimedia, &d)) &&
            SUCCEEDED(d->GetId(&id))) {
            usual = narrow(id);
            CoTaskMemFree(id);
        }
        if (FAILED(e->EnumAudioEndpoints(way, DEVICE_STATE_ACTIVE, &c)) || FAILED(c->GetCount(&n))) return all;
        for (UINT i = 0; i < n; i++) {
            ComPtr<IPropertyStore> p;
            PROPVARIANT v;
            PropVariantInit(&v);
            d.Reset();
            if (FAILED(c->Item(i, &d)) || FAILED(d->GetId(&id))) continue;
            Device m{kind, narrow(id), "", false};
            CoTaskMemFree(id);
            m.usual = m.id == usual;
            if (SUCCEEDED(d->OpenPropertyStore(STGM_READ, &p)) && SUCCEEDED(p->GetValue(NAME, &v)) && v.vt == VT_LPWSTR)
                m.name = narrow(v.pwszVal);
            PropVariantClear(&v);
            all.insert(m.usual ? all.begin() : all.end(), m);
        }
    }
    return all;
}

// The user's own switches in Windows' settings. A camera that they have switched off gives black pictures or an
// error; a page should hear a plain no instead.
bool allowed(int kind) {
    if (testing()) {
        std::vector<std::string> no;
        standins(&no);
        return std::find(no.begin(), no.end(), kind == CAPTURE_CAMERA ? "camera" : "microphone") == no.end();
    }
    std::wstring key =
        std::wstring(L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\") +
        (kind == CAPTURE_CAMERA ? L"webcam" : L"microphone");
    auto denied = [](HKEY root, const std::wstring &k) {
        wchar_t v[32] = L"";
        DWORD n = sizeof v;
        return !RegGetValueW(root, k.c_str(), L"Value", RRF_RT_REG_SZ, 0, v, &n) && !_wcsicmp(v, L"Deny");
    };
    return !denied(HKEY_LOCAL_MACHINE, key) && !denied(HKEY_CURRENT_USER, key) &&
           !denied(HKEY_CURRENT_USER, key + L"\\NonPackaged");
}

// ---- which sizes a camera has. Windows wakes the camera's program for that, but no picture is taken and its lamp
// stays dark.

// worth: raw pictures before packed ones
struct Kind {
    u32 index;
    int width, height;
    double fps;
    int worth;
};

std::vector<Kind> kinds(IMFMediaSource *source) {
    std::vector<Kind> all;
    ComPtr<IMFPresentationDescriptor> d;
    ComPtr<IMFStreamDescriptor> s;
    ComPtr<IMFMediaTypeHandler> h;
    BOOL on;
    DWORD n = 0, streams = 0;
    if (FAILED(source->CreatePresentationDescriptor(&d)) || FAILED(d->GetStreamDescriptorCount(&streams)) || !streams ||
        FAILED(d->GetStreamDescriptorByIndex(0, &on, &s)) || FAILED(s->GetMediaTypeHandler(&h)) ||
        FAILED(h->GetMediaTypeCount(&n)))
        return all;
    for (DWORD i = 0; i < n; i++) {
        ComPtr<IMFMediaType> t;
        UINT32 w = 0, H = 0, a = 0, b = 0;
        GUID sub{};
        if (FAILED(h->GetMediaTypeByIndex(i, &t)) || FAILED(MFGetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, &w, &H)) ||
            FAILED(MFGetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, &a, &b)) || !b)
            continue;
        t->GetGUID(MF_MT_SUBTYPE, &sub);
        double fps = (double)a / b;
        if (w < 16 || H < 16 || w > 7680 || H > 4320 || fps < 1) continue;
        all.push_back({i, (int)w, (int)H, fps,
                       sub == MFVideoFormat_NV12   ? 3
                       : sub == MFVideoFormat_YUY2 ? 2
                       : sub == MFVideoFormat_MJPG ? 1
                                                   : 0});
    }
    return all;
}

ComPtr<IMFMediaSource> wake(const std::string &id) {
    // No test wakes a real camera
    ComPtr<IMFMediaSource> s;
    if (testing()) return s;
    for (auto &a : cameras()) {
        if (text(a.Get(), MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK) == id) {
            a->ActivateObject(IID_PPV_ARGS(&s));
            break;
        }
    }
    return s;
}

std::vector<capture_size> sizes(const std::string &id) {
    // Asked several times for one call
    static std::mutex lock;
    static std::map<std::string, std::vector<capture_size>> known;
    std::lock_guard g(lock);
    auto &all = known[id];
    if (!all.empty()) return all;
    if (testing()) {
        for (auto &d : standins()) {
            if (d.kind == CAPTURE_CAMERA && d.id == id)
                all = {{1920, 1080, 30}, {1280, 720, 30}, {640, 480, 30}, {640, 360, 30}, {320, 240, 30}};
        }
        return all;
    }
    auto s = wake(id);
    if (!s) return all;
    for (auto &k : kinds(s.Get())) {
        auto i =
            std::find_if(all.begin(), all.end(), [&](auto &o) { return o.width == k.width && o.height == k.height; });
        if (i == all.end())
            all.push_back({k.width, k.height, k.fps});
        else
            i->fastest = std::max(i->fastest, k.fps);
    }
    s->Shutdown();
    std::sort(all.begin(), all.end(), [](auto &a, auto &b) { return a.width * a.height > b.width * b.height; });
    return all;
}

// ---- a device in use: a thread takes what it gives, the Mac side reads
struct Picture {
    std::vector<u8> data;
    int width = 0, height = 0, stride = 0, matrix = 1;
};

struct Stream {
    int kind, width, height, rate;
    bool call;
    double fps;
    Device device;
    HANDLE thread = 0, wakeup = CreateEventW(0, 0, 0, 0);
    std::mutex lock;
    std::condition_variable news;
    std::deque<Picture> pictures;
    std::vector<float> sound;
    bool gone = false;
    std::atomic<bool> over = false;

    // What the Mac side is reading
    Picture picture;
    std::vector<float> heard;

    ComPtr<IMFMediaSource> source;

    ~Stream() { CloseHandle(wakeup); }
};

// Who reads too slowly gets the newest
void give(Stream &s, Picture &&p) {
    std::lock_guard g(s.lock);
    if (s.pictures.size() >= 2) s.pictures.pop_front();
    s.pictures.push_back(std::move(p));
    s.news.notify_all();
}

void give(Stream &s, const float *f, size_t n) {
    std::lock_guard g(s.lock);
    size_t most = s.rate / 2;
    if (s.sound.size() + n > most)
        s.sound.erase(s.sound.begin(), s.sound.begin() + std::min(s.sound.size(), s.sound.size() + n - most));
    if (f)
        s.sound.insert(s.sound.end(), f, f + n);
    else
        s.sound.resize(s.sound.size() + n);
    s.news.notify_all();
}

void standin_camera(Stream &s) {
    LARGE_INTEGER hz, start, now;
    QueryPerformanceFrequency(&hz);
    QueryPerformanceCounter(&start);
    const int w = s.width & ~1, h = s.height & ~1;
    for (u64 n = 1; !s.over; n++) {
        // Eight bars from dark to bright, all of the camera's own colour
        Picture p;
        p.width = p.stride = w;
        p.height = h;
        p.data.resize((size_t)w * h * 3 / 2);
        u8 *y = p.data.data(), *c = y + (size_t)w * h;
        for (int i = 0; i < h; i++) {
            for (int x = 0; x < w; x++)
                y[(size_t)i * w + x] = (u8)(40 + x * 8 / w * 24);
        }
        double a = s.device.number * 6.2831853 / 256;
        for (int i = 0; i < h / 2; i++) {
            for (int x = 0; x < w; x += 2) {
                c[(size_t)i * w + x] = (u8)(128 + 60 * cos(a));
                c[(size_t)i * w + x + 1] = (u8)(128 + 60 * sin(a));
            }
        }
        // It crosses the picture
        QueryPerformanceCounter(&now);
        int side = h / 6, left = (int)((now.QuadPart - start.QuadPart) * 1000 / hz.QuadPart / 4 % (w - side));
        for (int i = 0; i < side; i++)
            memset(y + (size_t)(h / 2 + i) * w + left, 235, side);
        give(s, std::move(p));
        QueryPerformanceCounter(&now);
        i64 wait = (i64)(n * 1000 / s.fps) - (now.QuadPart - start.QuadPart) * 1000 / hz.QuadPart;
        WaitForSingleObject(s.wakeup, (DWORD)std::clamp<i64>(wait, 0, 1000));
        bool there = false;
        if (n % 10 == 0) {
            for (auto &d : standins())
                there |= d.kind == s.kind && d.id == s.device.id;
            if (!there) return;
        }
    }
}

void standin_microphone(Stream &s) {
    LARGE_INTEGER hz, start, now;
    QueryPerformanceFrequency(&hz);
    QueryPerformanceCounter(&start);
    u64 done = 0;
    std::vector<float> b;
    for (int turn = 1; !s.over; turn++) {
        WaitForSingleObject(s.wakeup, 10);
        QueryPerformanceCounter(&now);
        u64 due = (u64)(now.QuadPart - start.QuadPart) * s.rate / hz.QuadPart;
        b.clear();
        for (; done < due; done++)
            b.push_back(0.25f * (float)sin(done * 6.283185307 * s.device.number / s.rate));
        give(s, b.data(), b.size());
        bool there = false;
        if (turn % 30 == 0) {
            for (auto &d : standins())
                there |= d.kind == s.kind && d.id == s.device.id;
            if (!there) return;
        }
    }
}

void camera(Stream &s) {
    static auto read = from<HRESULT(STDAPICALLTYPE *)(IMFMediaSource *, IMFAttributes *, IMFSourceReader **)>(
        L"mfreadwrite.dll", "MFCreateSourceReaderFromMediaSource");
    const DWORD VIDEO = MF_SOURCE_READER_FIRST_VIDEO_STREAM;
    ComPtr<IMFAttributes> a;
    ComPtr<IMFSourceReader> r;
    ComPtr<IMFMediaType> own, out;
    if (testing() || !read) return;
    // The smallest speed that is enough for what was asked, and the kind of picture that costs least at that speed.
    const Kind *best = nullptr;
    auto all = kinds(s.source.Get());
    for (auto &k : all) {
        if (k.width == s.width && k.height == s.height) {
            auto rank = [&](const Kind &x) {
                bool enough = x.fps + 0.5 >= s.fps;
                return std::make_tuple(enough, enough ? -x.fps : x.fps, x.worth);
            };
            if (!best || rank(k) > rank(*best)) best = &k;
        }
    }
    if (!best || FAILED(MFCreateAttributes(&a, 3))) return;
    a->SetUINT32(MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, TRUE);
    a->SetUINT32(MF_SOURCE_READER_DISCONNECT_MEDIASOURCE_ON_SHUTDOWN, TRUE);
    a->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
    if (FAILED(read(s.source.Get(), a.Get(), &r)) || FAILED(r->GetNativeMediaType(VIDEO, best->index, &own)) ||
        FAILED(r->SetCurrentMediaType(VIDEO, nullptr, own.Get())) || FAILED(MFCreateMediaType(&out)))
        return;
    int matrix = best->height >= 720 ? 1 : 6;
    out->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    out->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
    MFSetAttributeSize(out.Get(), MF_MT_FRAME_SIZE, best->width, best->height);
    out->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
    out->SetUINT32(MF_MT_YUV_MATRIX, matrix == 1 ? MFVideoTransferMatrix_BT709 : MFVideoTransferMatrix_BT601);
    if (FAILED(r->SetCurrentMediaType(VIDEO, nullptr, out.Get()))) {
        out->DeleteItem(MF_MT_VIDEO_NOMINAL_RANGE);
        out->DeleteItem(MF_MT_YUV_MATRIX);
        if (FAILED(r->SetCurrentMediaType(VIDEO, nullptr, out.Get()))) return;
    }
    // A camera without so slow a speed: some pictures are left out
    double next = 0;
    bool dropping = best->fps > s.fps + 1;
    while (!s.over) {
        DWORD stream, flags = 0;
        LONGLONG time = 0;
        ComPtr<IMFSample> sample;
        ComPtr<IMFMediaBuffer> b;
        ComPtr<IMF2DBuffer> two;
        if (FAILED(r->ReadSample(VIDEO, 0, &stream, &flags, &time, &sample)) ||
            flags & (MF_SOURCE_READERF_ERROR | MF_SOURCE_READERF_ENDOFSTREAM))
            return;
        if (!sample) continue;
        double t = time / 1e7;
        if (dropping) {
            if (t + 0.4 / best->fps < next && next - t < 1) continue;
            next = std::max(next + 1 / s.fps, t);
        }
        BYTE *p = nullptr;
        LONG stride = 0;
        DWORD size = 0;
        if (FAILED(sample->ConvertToContiguousBuffer(&b))) continue;
        Picture q;
        q.width = q.stride = best->width & ~1;
        q.height = best->height & ~1;
        q.matrix = matrix;
        q.data.resize((size_t)q.width * q.height * 3 / 2);
        if (SUCCEEDED(b.As(&two)) && SUCCEEDED(two->Lock2D(&p, &stride))) {
            if (stride > 0) {
                for (int i = 0; i < q.height * 3 / 2; i++) {
                    memcpy(&q.data[(size_t)q.stride * i],
                           p + (size_t)stride * (i < q.height ? i : i - q.height + best->height), q.width);
                }
                give(s, std::move(q));
            }
            two->Unlock2D();
        } else if (SUCCEEDED(b->Lock(&p, 0, &size))) {
            if (size >= q.data.size()) {
                memcpy(q.data.data(), p, q.data.size());
                give(s, std::move(q));
            }
            b->Unlock();
        }
    }
}

void screen(Stream &s) {
    screen_watch((u32)atoi(s.device.id.c_str()), s.fps, s.over, s.wakeup,
                 [&](const u8 *bgra, int stride, int w, int h) {
                     Picture p;
                     p.width = p.stride = w & ~1;
                     p.height = h & ~1;
                     p.data.resize((size_t)p.width * p.height * 3 / 2);
                     media_change c{{bgra},
                                    {stride},
                                    w,
                                    h,
                                    MEDIA_BGRA,
                                    {p.data.data(), p.data.data() + (size_t)p.width * p.height},
                                    {p.width, p.width},
                                    p.width,
                                    p.height,
                                    0,
                                    1};
                     if (media_call(MEDIA_NV12_FROM, (u64)&c)) give(s, std::move(p));
                 });
}

void microphone(Stream &s) {
    auto e = sounds();
    ComPtr<IMMDevice> d;
    ComPtr<IAudioClient2> c;
    ComPtr<IAudioCaptureClient> take;
    HANDLE turn = CreateEventW(0, 0, 0, 0);
    WAVEFORMATEX w = {WAVE_FORMAT_IEEE_FLOAT, 1, (DWORD)s.rate, (DWORD)s.rate * 4, 4, 32, 0};
    bool ok = !testing() && e && SUCCEEDED(e->GetDevice(widen(s.device.id).c_str(), &d)) &&
              SUCCEEDED(d->Activate(__uuidof(IAudioClient2), CLSCTX_ALL, 0, &c));
    // Said to be a call, Windows (or the sound card's maker) takes out noise and what the loudspeakers play. Without:
    // the plain sound.
    if (ok) {
        AudioClientProperties p{sizeof p};
        p.eCategory = s.call ? AudioCategory_Communications : AudioCategory_Other;
        c->SetClientProperties(&p);
    }
    ok = ok &&
         SUCCEEDED(c->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                 AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                                     AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                 200000, 0, &w, nullptr)) &&
         SUCCEEDED(c->SetEventHandle(turn)) && SUCCEEDED(c->GetService(IID_PPV_ARGS(&take))) && SUCCEEDED(c->Start());
    while (ok && !s.over) {
        HANDLE h[] = {turn, s.wakeup};
        DWORD r = WaitForMultipleObjects(2, h, 0, 1000);
        if (r == WAIT_OBJECT_0 + 1) continue;
        UINT32 n = 0;
        HRESULT e = take->GetNextPacketSize(&n);
        while (SUCCEEDED(e) && n) {
            BYTE *p;
            DWORD flags;
            if (FAILED(e = take->GetBuffer(&p, &n, &flags, 0, 0))) break;
            give(s, flags & AUDCLNT_BUFFERFLAGS_SILENT ? nullptr : (float *)p, n);
            take->ReleaseBuffer(n);
            e = take->GetNextPacketSize(&n);
        }
        if (FAILED(e)) break; // pulled out, or taken by another program alone
    }
    if (c) c->Stop();
    CloseHandle(turn);
}

// For the tests: what is in use, and that it is let go.
void record(const Stream &s, const char *what) {
    wchar_t path[MAX_PATH];
    DWORD n = testing() ? GetEnvironmentVariableW(L"CIDER_CAPTURE", path, MAX_PATH) : 0;
    if (!n || n >= MAX_PATH) return;
    FILE *f = _wfopen((std::wstring(path) + L".log").c_str(), L"ab");
    if (!f) return;
    if (s.kind != CAPTURE_MICROPHONE)
        fprintf(f, "%s %s %dx%d %.0f\n", what, s.device.id.c_str(), s.width, s.height, s.fps);
    else
        fprintf(f, "%s %s %d %s\n", what, s.device.id.c_str(), s.rate, s.call ? "call" : "plain");
    fclose(f);
}

DWORD WINAPI run(void *p) {
    Stream &s = *(Stream *)p;
    CoInitializeEx(0, COINIT_MULTITHREADED);
    if (testing())
        s.kind == CAPTURE_MICROPHONE ? standin_microphone(s) : standin_camera(s);
    else
        s.kind == CAPTURE_CAMERA ? camera(s) : s.kind == CAPTURE_MICROPHONE ? microphone(s) : screen(s);
    {
        std::lock_guard g(s.lock);
        s.gone = true;
        s.news.notify_all();
    }
    CoUninitialize();
    return 0;
}

u64 open(const capture_open &o) {
    if (!allowed(o.kind) || !o.id) return 0;
    auto all = devices(o.kind);
    if (o.kind >= CAPTURE_WINDOW && !testing()) all.push_back({o.kind, o.id, ""});
    auto i = std::find_if(all.begin(), all.end(), [&](auto &d) { return d.id == o.id; });
    if (i == all.end()) return 0;
    auto s = std::make_unique<Stream>();
    s->kind = o.kind;
    s->width = o.width;
    s->height = o.height;
    s->rate = std::clamp(o.rate, 8000, 192000);
    s->call = o.call;
    s->fps = std::clamp(o.fps, 1.0, 240.0);
    s->device = *i;
    if (o.kind == CAPTURE_CAMERA && !testing() && !(s->source = wake(s->device.id))) return 0;
    record(*s, "open");
    s->thread = CreateThread(0, 0, run, s.get(), 0, 0);
    return s->thread ? (u64)s.release() : 0;
}

void close(Stream *s) {
    s->over = true;
    SetEvent(s->wakeup);
    // A camera that has stopped giving pictures is not waited for
    if (WaitForSingleObject(s->thread, 300) == WAIT_TIMEOUT && s->source) s->source->Shutdown();
    if (WaitForSingleObject(s->thread, 3000) == WAIT_TIMEOUT) return;
    if (s->source) s->source->Shutdown();
    CloseHandle(s->thread);
    record(*s, "close");
    delete s;
}

int read(capture_read &r) {
    Stream &s = *(Stream *)r.stream;
    std::unique_lock g(s.lock);
    auto ready = [&] { return s.gone || !s.pictures.empty() || !s.sound.empty(); };
    if (!s.news.wait_for(g, std::chrono::milliseconds(r.wait), ready)) return 0;
    if (!s.pictures.empty()) {
        s.picture = std::move(s.pictures.front());
        s.pictures.pop_front();
        auto &p = s.picture;
        r.width = p.width;
        r.height = p.height;
        r.stride = p.stride;
        r.matrix = p.matrix;
        r.data[0] = p.data.data();
        r.data[1] = p.data.data() + (size_t)p.stride * p.height;
        return 1;
    }
    if (!s.sound.empty()) {
        s.heard.swap(s.sound);
        s.sound.clear();
        r.samples = (int)s.heard.size();
        r.data[0] = (const u8 *)s.heard.data();
        return 1;
    }
    return -1;
}

// ---- devices that come and go
std::atomic<u32> changes = 1;

HANDLE changed() {
    static HANDLE h = CreateEventW(0, 1, 0, 0);
    return h;
}

void note() {
    changes++;
    SetEvent(changed());
}

struct Listener : IMMNotificationClient {
    STDMETHODIMP QueryInterface(REFIID i, void **o) {
        if (i == __uuidof(IUnknown) || i == __uuidof(IMMNotificationClient)) {
            *o = this;
            return S_OK;
        }
        *o = nullptr;
        return E_NOINTERFACE;
    }

    STDMETHODIMP_(ULONG) AddRef() { return 1; }

    STDMETHODIMP_(ULONG) Release() { return 1; }

    STDMETHODIMP OnDeviceStateChanged(LPCWSTR, DWORD) {
        note();
        return S_OK;
    }

    STDMETHODIMP OnDeviceAdded(LPCWSTR) {
        note();
        return S_OK;
    }

    STDMETHODIMP OnDeviceRemoved(LPCWSTR) {
        note();
        return S_OK;
    }

    STDMETHODIMP OnDefaultDeviceChanged(EDataFlow, ERole, LPCWSTR) {
        note();
        return S_OK;
    }

    STDMETHODIMP OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) { return S_OK; }
};

DWORD CALLBACK camera_changed(HCMNOTIFICATION, void *, CM_NOTIFY_ACTION, CM_NOTIFY_EVENT_DATA *, DWORD) {
    note();
    return 0;
}

u32 wait_for_change(u32 seen) {
    static std::once_flag once;
    static std::string last;
    std::call_once(once, [] {
        if (testing()) return;
        static Listener l;
        static ComPtr<IMMDeviceEnumerator> e = sounds();
        if (e) e->RegisterEndpointNotificationCallback(&l);
        CM_NOTIFY_FILTER f{sizeof f};
        f.FilterType = CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE;
        f.u.DeviceInterface.ClassGuid = VIDEO_CAMERAS;
        static HCMNOTIFICATION h;
        CM_Register_Notification(&f, 0, camera_changed, &h);
    });
    if (testing()) { // the list is a file
        for (int i = 0; i < 50 && changes == seen; i++) {
            std::string now;
            for (auto &d : standins())
                now += std::to_string(d.kind) + d.id + ";";
            static std::mutex m;
            std::lock_guard g(m);
            if (last.empty()) last = now + ".";
            if (now + "." != last) {
                last = now + ".";
                changes++;
            } else {
                Sleep(100);
            }
        }
        return changes;
    }
    // They come in heaps: one answer for all
    for (int i = 0; i < 60 && changes == seen; i++) {
        WaitForSingleObject(changed(), 1000);
        ResetEvent(changed());
    }
    Sleep(200);
    return changes;
}
} // namespace

u64 capture_call(u32 what, u64 argument) {
    switch (what) {
    case CAPTURE_LIST: {
        auto &l = *(capture_list *)argument;
        auto all = devices(l.kind);
        int n = 0;
        for (auto &d : all) {
            if (n < l.room && l.devices) {
                auto &o = l.devices[n];
                o.kind = d.kind;
                o.usual = d.usual;
                snprintf(o.id, sizeof o.id, "%s", d.id.c_str());
                snprintf(o.name, sizeof o.name, "%s", d.name.c_str());
            }
            n++;
        }
        return n;
    }
    case CAPTURE_SIZES: {
        auto &l = *(capture_sizes *)argument;
        auto all = sizes(l.id);
        for (int i = 0; i < (int)all.size() && i < l.room; i++)
            l.sizes[i] = all[i];
        return all.size();
    }
    case CAPTURE_OPEN: return open(*(capture_open *)argument);
    case CAPTURE_READ: return (u64)(i64)read(*(capture_read *)argument);
    case CAPTURE_CLOSE: close((Stream *)argument); return 0;
    case CAPTURE_CHANGES: return wait_for_change((u32)argument);
    case CAPTURE_ALLOWED: return allowed((int)argument);
    case CAPTURE_PICK: {
        auto &q = *(capture_pick *)argument;
        q.number = 0;
        if (!testing()) {
            screen_pick(q);
            return q.number != 0;
        }
        for (auto &d : standins()) {
            if (!q.number && d.kind >= CAPTURE_WINDOW && (!q.want || d.kind == q.want)) {
                q.kind = d.kind;
                q.number = (u32)atoi(d.id.c_str());
                q.width = 1280;
                q.height = 800;
                snprintf(q.name, sizeof q.name, "%s", d.name.c_str());
            }
        }
        return q.number != 0;
    }
    case CAPTURE_UNPICK: screen_unpick(); return 0;
    }
    return 0;
}
