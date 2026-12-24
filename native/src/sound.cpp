// Sound for the Mac side's libpulse (media/pulse.c), played by Windows (WASAPI, shared mode, on the default output;
// it follows when that changes). Tests stay silent: with CIDER_BACKGROUND set nothing is ever played, a clock takes
// the sound at its proper speed instead.
//   CIDER_SOUND_FILE=C:\folder\name   what would have been heard goes to name-<process>-<number>.wav
//   CIDER_SOUND=silent                Windows' output is opened, to test that path, but told to play silence
//   CIDER_SOUND_STATS=C:\folder\name  name-<process>-<number>.json, renewed each second: seconds played,
//                                     loudness, and when sound was missing
#define _WIN32_WINNT 0x0A00
#include "host.h"
#include "../media/media.h"
#include <audioclient.h>
#include <audiopolicy.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <ksmedia.h>
#include <io.h>
#include <wrl/client.h>
#pragma comment(lib, "ole32")
#pragma comment(lib, "avrt")
using Microsoft::WRL::ComPtr;

namespace {
struct Out {
    int format, rate, channels;
    u32 frame, size, step;
    FileP file;

    std::mutex lock;
    std::vector<u8> queue; // a ring
    u32 head = 0, used = 0;

    // started: the queue has been full once. beyond: microseconds from the queue to the ear
    bool playing = false, started = false;
    std::atomic<bool> over = false;
    std::atomic<u32> beyond = 0;

    HANDLE wake = CreateEventW(0, 0, 0, 0);

    struct {
        std::wstring name;
        u64 played = 0, missing = 0, holes = 0, last = 0;
        double power = 0;
        bool hole = false;
        std::string list;
        FILE *file = nullptr;
    } stats;
};

bool background() {
    static bool b = GetEnvironmentVariableW(L"CIDER_BACKGROUND", 0, 0) != 0;
    return b;
}

std::wstring variable(const wchar_t *name) {
    wchar_t v[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(name, v, MAX_PATH);
    return n && n < MAX_PATH ? std::wstring(v, n) : L"";
}

// For tests: how much was there and what was missing while it should have played.
void count(Out &o, const u8 *p, u32 n, u32 got) {
    auto &s = o.stats;
    FILETIME t;
    GetSystemTimePreciseAsFileTime(&t);
    double now = ((u64)t.dwHighDateTime << 32 | t.dwLowDateTime) / 1e7 - 11644473600.0;
    s.played += got;
    s.missing += n - got;
    if (got < n && !s.hole && ++s.holes <= 200) {
        char b[64];
        snprintf(b, sizeof b, "%s[%.2f,%.1f]", s.list.empty() ? "" : ",", now, (n - got) * 1000.0 / o.rate);
        s.list += b;
    }
    s.hole = got < n;
    if (o.format == SOUND_FLOAT) {
        for (u32 i = 0; i < got; i++) {
            float v = ((const float *)(p + (size_t)i * o.frame))[0];
            s.power += v * v;
        }
    } else if (o.format == SOUND_S16) {
        for (u32 i = 0; i < got; i++) {
            float v = ((const short *)(p + (size_t)i * o.frame))[0] / 32768.f;
            s.power += v * v;
        }
    }
    if ((u64)now == s.last) return;
    s.last = (u64)now;
    // (it only gets longer)
    if (FILE *f = s.file) {
        rewind(f);
        fprintf(f, "{\"seconds\":%.2f,\"loudness\":%.4f,\"holes\":%llu,\"missing_ms\":%.1f,\"rate\":%d,\"when\":[%s]}",
                (double)s.played / o.rate, s.played ? sqrt(s.power / s.played) : 0, s.holes,
                s.missing * 1000.0 / o.rate, o.rate, s.list.c_str());
        fflush(f);
    }
}

// The next `n` frames for the output; what is missing is silence. Tells the writer when there is room again.
u32 take(Out &o, u8 *to, u32 n) {
    u32 bytes = n * o.frame, got = 0;
    bool news, on;
    {
        std::lock_guard g(o.lock);
        if (!o.started && o.used >= o.size) o.started = true;
        on = o.playing && o.started;
        if (o.playing && o.started) {
            got = std::min(bytes, o.used);
            u32 first = std::min(got, o.size - o.head);
            memcpy(to, &o.queue[o.head], first);
            memcpy(to + first, o.queue.data(), got - first);
            o.head = (o.head + got) % o.size;
            o.used -= got;
        }
        news = o.playing && o.size - o.used >= o.step;
    }
    memset(to + got, o.format == SOUND_U8 ? 0x80 : 0, bytes - got);
    if (on && !o.stats.name.empty()) count(o, to, n, got / o.frame);
    if (news && !o.over) {
        IoLock io;
        o.file->count = 1;
        io_ready(*o.file);
    }
    return got / o.frame;
}

WAVEFORMATEXTENSIBLE describe(const Out &o) {
    static const DWORD places[] = {0, 4, 3, 7, 0x33, 0x37, 0x3f, 0x13f, 0x63f};
    WAVEFORMATEXTENSIBLE w{};
    u32 bytes = o.frame / o.channels;
    w.Format = {WAVE_FORMAT_EXTENSIBLE,
                (WORD)o.channels,
                (DWORD)o.rate,
                o.rate * o.frame,
                (WORD)o.frame,
                (WORD)(bytes * 8),
                22};
    w.Samples.wValidBitsPerSample = bytes * 8;
    w.dwChannelMask = places[o.channels];
    w.SubFormat = o.format == SOUND_FLOAT ? KSDATAFORMAT_SUBTYPE_IEEE_FLOAT : KSDATAFORMAT_SUBTYPE_PCM;
    return w;
}

// No output, or a test: a clock takes the sound. Returns after about `ms` (0: when the stream is over).
void play_nowhere(Out &o, u64 ms) {
    static std::atomic<int> number;
    std::wstring name = variable(L"CIDER_SOUND_FILE");
    HANDLE f = INVALID_HANDLE_VALUE;
    std::vector<u8> b;
    DWORD n;
    o.beyond = 10000;
    if (background() && !name.empty()) {
        f = CreateFileW(
            (name + L"-" + std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(++number) + L".wav").c_str(),
            GENERIC_WRITE, FILE_SHARE_READ, 0, CREATE_ALWAYS, 0, 0);

        struct {
            char riff[4];
            u32 all;
            char wave[8];
            u32 size;
            WAVEFORMATEXTENSIBLE w;
            char data[4];
            u32 bytes;
        } h = {{'R', 'I', 'F', 'F'},
               0x7ffffff0,
               {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '},
               sizeof(WAVEFORMATEXTENSIBLE),
               describe(o),
               {'d', 'a', 't', 'a'},
               0x7fffff00};

        WriteFile(f, &h, sizeof h, &n, 0);
    }
    LARGE_INTEGER start, now, hz;
    QueryPerformanceFrequency(&hz);
    QueryPerformanceCounter(&start);
    u64 done = 0;
    while (!o.over) {
        WaitForSingleObject(o.wake, 10);
        QueryPerformanceCounter(&now);
        u64 passed = now.QuadPart - start.QuadPart, due = passed * o.rate / hz.QuadPart;
        if (ms && passed * 1000 / hz.QuadPart > ms) break;
        while (done < due && !o.over) { // a busy computer makes this late; the frames stay in step with the clock
            u32 k = (u32)std::min<u64>(due - done, std::max(1u, o.step / o.frame));
            b.resize(k * o.frame);
            bool on;
            {
                std::lock_guard g(o.lock);
                on = o.playing;
            }
            take(o, b.data(), k);
            done += k;
            if (on && f != INVALID_HANDLE_VALUE) WriteFile(f, b.data(), k * o.frame, &n, 0);
        }
    }
    if (f != INVALID_HANDLE_VALUE) CloseHandle(f);
}

// Plays on the default output until the stream is over or that output is gone or no longer the default. False: could
// not.
bool play(Out &o, IMMDeviceEnumerator *all) {
    // One entry in Windows' volume mixer
    static const GUID one = {0x3f1ab0c2, 0x51d7, 0x4b0e, {0x9b, 0x5e, 0x0c, 0x1d, 0xe7, 0x5a, 0xfa, 0x21}};
    ComPtr<IMMDevice> device;
    ComPtr<IAudioClient> client;
    ComPtr<IAudioRenderClient> render;
    ComPtr<IAudioSessionControl> session;
    LPWSTR id = nullptr;
    if (FAILED(all->GetDefaultAudioEndpoint(eRender, eMultimedia, &device)) || FAILED(device->GetId(&id))) return false;
    std::wstring name = id;
    CoTaskMemFree(id);
    WAVEFORMATEXTENSIBLE w = describe(o);
    UINT32 room = 0;
    REFERENCE_TIME delay = 0;
    HANDLE turn = CreateEventW(0, 0, 0, 0);
    bool quiet = background();
    bool ok = SUCCEEDED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, 0, &client)) &&
              SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                           AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                                               AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                           200000, 0, &w.Format, &one)) &&
              SUCCEEDED(client->SetEventHandle(turn)) && SUCCEEDED(client->GetBufferSize(&room)) &&
              SUCCEEDED(client->GetService(IID_PPV_ARGS(&render)));
    if (ok && SUCCEEDED(client->GetService(IID_PPV_ARGS(&session)))) {
        session->SetDisplayName(L"Safari", 0);
        session->SetGroupingParam(&one, 0);
    }
    if (ok) client->GetStreamLatency(&delay);
    bool running = false;
    u32 idle = 0;
    ULONGLONG looked = GetTickCount64();
    while (ok && !o.over) {
        {
            std::lock_guard g(o.lock);
            idle = o.playing ? 0 : idle + 1;
        }
        if (idle > 20) { // paused: Windows may switch the output off
            if (running) {
                client->Stop();
                client->Reset();
                running = false;
            }
            WaitForSingleObject(o.wake, 1000);
        } else if (running) {
            HANDLE h[] = {turn, o.wake};
            if (WaitForMultipleObjects(2, h, 0, 500) == WAIT_TIMEOUT) {
                UINT32 p;
                if (FAILED(client->GetCurrentPadding(&p))) break;
            }
        }
        if (idle <= 20) {
            UINT32 waiting = 0;
            BYTE *p;
            if (FAILED(client->GetCurrentPadding(&waiting))) break;
            if (u32 n = room - waiting) {
                if (FAILED(render->GetBuffer(n, &p))) break;
                take(o, p, n);
                if (FAILED(render->ReleaseBuffer(n, quiet ? AUDCLNT_BUFFERFLAGS_SILENT : 0))) break;
            }
            o.beyond = (u32)((u64)room * 1000000 / o.rate + delay / 10);
            if (!running) {
                if (FAILED(client->Start())) break;
                running = true;
            }
        }
        if (GetTickCount64() - looked > 1000) { // is this still the output that the user has chosen?
            ComPtr<IMMDevice> d;
            LPWSTR i = nullptr;
            looked = GetTickCount64();
            if (FAILED(all->GetDefaultAudioEndpoint(eRender, eMultimedia, &d)) || FAILED(d->GetId(&i))) break;
            bool same = name == i;
            CoTaskMemFree(i);
            if (!same) break;
        }
    }
    if (client && running) client->Stop();
    CloseHandle(turn);
    return ok;
}

DWORD WINAPI run(void *p) {
    std::shared_ptr<Out> o = *(std::shared_ptr<Out> *)p;
    delete (std::shared_ptr<Out> *)p;
    if (background() && variable(L"CIDER_SOUND") != L"silent") {
        play_nowhere(*o, 0);
        return 0;
    }
    CoInitializeEx(0, COINIT_MULTITHREADED);
    {
        ComPtr<IMMDeviceEnumerator> all;
        CoCreateInstance(__uuidof(MMDeviceEnumerator), 0, CLSCTX_ALL, IID_PPV_ARGS(&all));
        DWORD task = 0;
        HANDLE h = LoadLibraryW(L"avrt.dll") ? AvSetMmThreadCharacteristicsW(L"Pro Audio", &task) : 0;
        // No output now; there may be one in a second
        while (!o->over)
            if (!all || !play(*o, all.Get())) play_nowhere(*o, 1000);
        if (h) AvRevertMmThreadCharacteristics(h);
    }
    CoUninitialize();
    return 0;
}

std::mutex outs_lock;
std::map<u64, std::shared_ptr<Out>> outs;
u64 last = 0;

std::shared_ptr<Out> out(u64 id) {
    std::lock_guard g(outs_lock);
    auto i = outs.find(id);
    return i == outs.end() ? nullptr : i->second;
}
} // namespace

u64 sound_call(u32 what, u64 argument) {
    if (what == SOUND_OPEN) {
        auto &s = *(sound_open *)argument;
        int bytes = s.format == SOUND_U8                               ? 1
                    : s.format == SOUND_S16                            ? 2
                    : s.format == SOUND_S24                            ? 3
                    : s.format == SOUND_FLOAT || s.format == SOUND_S32 ? 4
                                                                       : 0;
        if (!bytes || s.channels < 1 || s.channels > 8 || s.rate < 1000 || s.rate > 384000) return 0;
        auto o = std::make_shared<Out>();
        o->format = s.format;
        o->rate = s.rate;
        o->channels = s.channels;
        o->frame = bytes * s.channels;
        o->size = std::max<u32>(s.size / o->frame, 64) * o->frame;
        o->step = std::clamp<u32>(s.step, 1, o->size);
        o->queue.resize(o->size);
        o->file = io_event();
        s.fd = fd_put(o->file, true);
        u64 id;
        {
            std::lock_guard g(outs_lock);
            outs[id = ++last] = o;
        }
        if (std::wstring v = variable(L"CIDER_SOUND_STATS"); !v.empty())
            o->stats.name = v + L"-" + std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(id) + L".json";
        // Here, as the thread that counts may ask the server nothing
        if (!o->stats.name.empty()) {
            if (HANDLE h = file_open(o->stats.name, GENERIC_WRITE, CREATE_ALWAYS); h != INVALID_HANDLE_VALUE)
                o->stats.file = _fdopen(_open_osfhandle((intptr_t)h, 0), "w");
        }
        // There is room from the start
        {
            IoLock io;
            o->file->count = 1;
            io_ready(*o->file);
        }
        CloseHandle(CreateThread(0, 0, run, new std::shared_ptr<Out>(o), 0, 0));
        return id;
    }
    if (what == SOUND_WRITE) {
        auto &d = *(sound_data *)argument;
        auto o = out(d.stream);
        if (!o) return 0;
        std::lock_guard g(o->lock);
        u32 n = (u32)std::min<u64>(d.size, o->size - o->used), at = (o->head + o->used) % o->size,
            first = std::min(n, o->size - at);
        memcpy(&o->queue[at], d.data, first);
        memcpy(o->queue.data(), (u8 *)d.data + first, n - first);
        o->used += n;
        return n;
    }
    auto o = out(argument);
    if (!o) return 0;
    switch (what) {
    case SOUND_ROOM: {
        {
            IoLock io;
            o->file->count = 0;
            io_ready(*o->file);
        }
        std::lock_guard g(o->lock);
        return o->size - o->used;
    }
    case SOUND_LATENCY: {
        std::lock_guard g(o->lock);
        return (u64)(o->used / o->frame) * 1000000 / o->rate + o->beyond;
    }
    case SOUND_PLAY: {
        std::lock_guard g(o->lock);
        o->playing = true;
    }
        SetEvent(o->wake);
        return 0;
    case SOUND_PAUSE: {
        std::lock_guard g(o->lock);
        o->playing = false;
    }
        return 0;
    case SOUND_FLUSH: {
        std::lock_guard g(o->lock);
        o->used = 0;
        o->started = false;
    }
        return 0;
    case SOUND_CLOSE: {
        std::lock_guard g(outs_lock);
        outs.erase(argument);
    }
        o->over = true;
        SetEvent(o->wake);
        return 0;
    }
    return 0;
}
