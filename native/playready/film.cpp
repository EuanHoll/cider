// ciderfilm.exe: plays the protected films of Safari's pages with Windows' own PlayReady and player (protected.cpp).
// A process of its own, because Windows' protection checks the process that it runs in, and cider.exe is full of Mac
// code. src/film.cpp starts it, media/film.h has the messages. It ends when Safari's GPU process ends. ciderfilm.exe
// <pipe with messages for us> <pipe for ours> <folder for PlayReady's data>
#include "protected.h"
#include "../media/film.h"
#include <dxgi1_2.h>
#include <roapi.h>
#include <sddl.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <thread>
#pragma comment(lib, "user32")
#pragma comment(lib, "advapi32")
#pragma comment(lib, "dxgi")
using namespace film;

static HANDLE to_safari;
static std::mutex say_lock;
static std::wstring folder;
static bool talk;

static void say(film_message m, const void *data = nullptr, size_t size = 0) {
    m.size = (uint32_t)size;
    std::lock_guard<std::mutex> g(say_lock);
    DWORD n;
    if (!WriteFile(to_safari, &m, sizeof m, &n, 0) || (size && !WriteFile(to_safari, data, (DWORD)size, &n, 0)))
        ExitProcess(0);
}

#define LOG(...)                                                                            \
    do {                                                                                    \
        if (talk) {                                                                         \
            printf("[film] %8.3f ", GetTickCount64() % 1000000 / 1e3), printf(__VA_ARGS__); \
            printf("\n");                                                                   \
            fflush(stdout);                                                                 \
        }                                                                                   \
    } while (0)

static void failed(uint32_t id, HRESULT r, const char *where) {
    LOG("%u: 0x%08lx at %s", id, r, where);
    film_message m{FILM_FAILED, id};
    m.number = (double)(int64_t)(int32_t)r;
    say(m, where, strlen(where));
}

static GUID guid(const uint8_t *p) {
    GUID g;
    g.Data1 = p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];
    g.Data2 = p[4] << 8 | p[5];
    g.Data3 = p[6] << 8 | p[7];
    memcpy(g.Data4, p + 8, 8);
    return g;
}

// For the log: some sites number their keys so that they differ only somewhere in the middle
static unsigned brief(const GUID &g) {
    unsigned h = 0;
    for (size_t i = 0; i < sizeof g; i++)
        h = h * 31 + ((const uint8_t *)&g)[i];
    return h & 0xffff;
}

static void bytes(const GUID &g, uint8_t *p) {
    p[0] = g.Data1 >> 24;
    p[1] = g.Data1 >> 16;
    p[2] = g.Data1 >> 8;
    p[3] = g.Data1;
    p[4] = g.Data2 >> 8;
    p[5] = g.Data2 & 255;
    p[6] = g.Data3 >> 8;
    p[7] = g.Data3 & 255;
    memcpy(p + 8, g.Data4, 8);
}

static LONGLONG clock_now() {
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return (LONGLONG)((double)t.QuadPart / f.QuadPart * 1e7);
}

// ---- keys: one Cdm for each MediaKeys of a page ----

// The sessions' MediaKeys with them
static std::mutex keys_lock;
static std::map<uint32_t, std::shared_ptr<Cdm>> modules;
static std::map<uint32_t, std::pair<uint32_t, std::shared_ptr<Session>>> sessions;

// Of each session
static std::map<uint32_t, std::vector<std::pair<GUID, int>>> usable;
static std::map<uint32_t, uint32_t> waits;

static void look_for_keys(); // films that wait for one

// Grows with each change of a key
static std::atomic<unsigned> news{0};

// held: also a key that is here but whose pictures this screen may not show now
static std::shared_ptr<Cdm> module_for(const GUID &kid, bool held = false) {
    std::lock_guard<std::mutex> g(keys_lock);
    for (auto &[id, keys] : usable) {
        for (auto &k : keys) {
            if (k.first == kid &&
                (k.second == MF_MEDIAKEY_STATUS_USABLE || k.second == MF_MEDIAKEY_STATUS_OUTPUT_DOWNSCALED ||
                 (held && (k.second == MF_MEDIAKEY_STATUS_OUTPUT_RESTRICTED ||
                           k.second == MF_MEDIAKEY_STATUS_OUTPUT_NOT_ALLOWED))))
                if (auto s = sessions.find(id); s != sessions.end()) return modules[s->second.first];
        }
    }
    return nullptr;
}

// See Player::warm. One at a time is enough. Windows' check counts for all processes, and for about 80 s after its
// last use When; wanted: when a page last did something with keys or films; showing: when a real film last had a
// picture
static std::atomic<ULONGLONG> warmed, wanted, showing;

// A real film keeps Windows' check fresh, and an empty one beside it may never get ready
static bool busy() { return GetTickCount64() - showing < 1000; }

static void warm_up(std::shared_ptr<Cdm> cdm) {
    static std::mutex one;
    std::unique_lock<std::mutex> g(one, std::try_to_lock);
    if (!g || busy()) return;
    warmed = GetTickCount64();
    CoInitializeEx(0, COINIT_MULTITHREADED);
    HANDLE done = CreateEventW(0, 1, 0, 0);
    ULONGLONG t = GetTickCount64();
    {
        Player p;
        p.on_event = [done](DWORD e, DWORD_PTR, DWORD) {
            if (e == MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA || e == MF_MEDIA_ENGINE_EVENT_ERROR) SetEvent(done);
        };
        HRESULT r = p.warm(cdm.get());
        bool ready = false;
        while (SUCCEEDED(r) && !busy() && GetTickCount64() - t < 40000 &&
               !(ready = WaitForSingleObject(done, 250) == WAIT_OBJECT_0))
            ;
        LOG("an empty film was %s after %llu ms, 0x%08lx", ready ? "ready" : "given up", GetTickCount64() - t, r);
        p.close();
    }
    CloseHandle(done);
    CoUninitialize();
}

// Before there are keys, with a module of its own
static void warm_soon() {
    if (warmed && GetTickCount64() - warmed < 60000) return;
    warmed = GetTickCount64();
    std::thread([] {
        CoInitializeEx(0, COINIT_MULTITHREADED);
        {
            std::wstring none(40, L'0'), f = folder + L"\\" + none;
            CreateDirectoryW(folder.c_str(), 0);
            CreateDirectoryW(f.c_str(), 0);
            auto cdm = std::make_shared<Cdm>();
            Session s;
            const char kid[] = "{\"kids\":[\"AAAAAAAAAAAAAAAAAAAAAA\"]}";
            // The film waits for ever without a session that has asked for something. Its message goes nowhere
            if (SUCCEEDED(cdm->open(L"com.microsoft.playready.recommendation", none.c_str(), f.c_str(), L"")) &&
                SUCCEEDED(cdm->start(s))) {
                HRESULT r = s.request(L"keyids", Bytes(kid, kid + sizeof kid - 1));
                LOG("getting ready for a film, 0x%08lx", r);
                warm_up(cdm);
                s.close();
            }
        }
        CoUninitialize();
    }).detach();
}

// Somebody who looks for a film among many should not wait for the check at each
static void stay_warm() {
    for (;;) {
        Sleep(5000);
        ULONGLONG now = GetTickCount64();
        if (busy()) warmed = now;
        if (now - warmed < 60000 || now - wanted > 600000) continue;
        std::shared_ptr<Cdm> cdm;
        {
            std::lock_guard<std::mutex> g(keys_lock);
            for (auto &x : modules)
                if (x.second) cdm = x.second;
        }
        if (cdm) warm_up(cdm);
    }
}

static void tell_keys(uint32_t id) {
    std::vector<uint8_t> out;
    film_message m{FILM_STATUS, id};
    {
        std::lock_guard<std::mutex> g(keys_lock);
        if (!sessions.count(id)) return;
        m.track = waits[id];
        for (auto &x : usable[id]) {
            out.resize(out.size() + 17);
            bytes(x.first, &out[out.size() - 17]);
            out.back() = (uint8_t)x.second;
        }
    }
    say(m, out.data(), out.size());
}

// A film has come to a piece whose key is here but cannot be used. The page has to hear that ("waitingforkey"), or it
// waits for a picture that never comes
static bool tell_wait(const GUID &kid) {
    uint32_t of = 0;
    {
        std::lock_guard<std::mutex> g(keys_lock);
        for (auto &[id, keys] : usable) {
            for (auto &k : keys)
                if (k.first == kid && k.second != MF_MEDIAKEY_STATUS_STATUS_PENDING) of = id;
        }
        if (of) waits[of]++;
    }
    if (of) tell_keys(of);
    return of != 0;
}

static void keys_start(const film_message &m, const Bytes &d) {
    wanted = GetTickCount64();
    if (d.size() < 40) return failed(m.id, E_INVALIDARG, "request");
    std::string site((char *)d.data(), 40);
    for (char c : site)
        if (!isxdigit((unsigned char)c)) return failed(m.id, E_INVALIDARG, "site");
    bool strong = m.number >= 3000;
    std::shared_ptr<Cdm> cdm;
    {
        std::lock_guard<std::mutex> g(keys_lock);
        cdm = modules[m.track];
    }
    if (!cdm) {
        cdm = std::make_shared<Cdm>();
        std::wstring w(site.begin(), site.end()), f = folder + L"\\" + w + (strong ? L"-3000" : L"");
        CreateDirectoryW(folder.c_str(), 0);
        CreateDirectoryW(f.c_str(), 0);
        LOG("session %u: a new module", m.id);
        HRESULT r = cdm->open(strong ? L"com.microsoft.playready.recommendation.3000"
                                     : L"com.microsoft.playready.recommendation",
                              w.c_str(), f.c_str(), strong ? L"3000" : L"");
        if (FAILED(r)) return failed(m.id, r, cdm->step);
        LOG("session %u: the module is ready", m.id);
        {
            std::lock_guard<std::mutex> g(keys_lock);
            modules[m.track] = cdm;
        }
        std::thread(warm_up, cdm).detach();
    }
    uint32_t id = m.id;
    auto s = std::make_shared<Session>();
    s->on_message = [id](int kind, const Bytes &b, const std::wstring &) {
        LOG("session %u: message of kind %d, %zu bytes", id, kind, b.size());
        say({FILM_REQUEST, id, (uint32_t)kind}, b.data(), b.size());
    };
    s->on_keys = [id](const std::vector<std::pair<GUID, int>> &k) {
        {
            std::lock_guard<std::mutex> g(keys_lock);
            if (!sessions.count(id)) return;
            usable[id] = k;
        }
        for (auto &x : k)
            LOG("session %u: key ...%04x is %d", id, brief(x.first), x.second);
        tell_keys(id);
        look_for_keys();
    };
    {
        std::lock_guard<std::mutex> g(keys_lock);
        sessions[id] = {m.track, s};
    }
    HRESULT r = cdm->start(*s);
    if (SUCCEEDED(r)) r = s->request(m.time ? L"keyids" : L"cenc", Bytes(d.begin() + 40, d.end()));
    if (FAILED(r)) failed(id, r, "GenerateRequest");
    LOG("session %u: asked, 0x%08lx", id, r);
}

static std::shared_ptr<Session> session(uint32_t id) {
    std::lock_guard<std::mutex> g(keys_lock);
    auto i = sessions.find(id);
    return i == sessions.end() ? nullptr : i->second.second;
}

static void keys_end(uint32_t id) {
    std::shared_ptr<Session> s;
    std::shared_ptr<Cdm> last;
    {
        std::lock_guard<std::mutex> g(keys_lock);
        auto i = sessions.find(id);
        if (i == sessions.end()) return;
        s = i->second.second;
        uint32_t of = i->second.first;
        sessions.erase(i);
        usable.erase(id);
        waits.erase(id);
        bool more = false;
        for (auto &x : sessions)
            more |= x.second.first == of;
        if (!more) {
            last = modules[of];
            modules.erase(of);
        }
    }
    s->close(); // a film that still plays keeps its Cdm
}

// ---- films ----
struct Film {
    uint32_t id;
    std::mutex lock;
    std::shared_ptr<Track> tracks[2];
    Bytes sets[2];
    int length[2] = {4, 4};
    std::shared_ptr<Cdm> cdm;
    std::unique_ptr<Player> player;
    double rate = 0, loud = 1;
    LONGLONG at = 0;
    unsigned heard = 0;
    bool waits = false, moved = false, jumping = false, cut = false, flushed = false, tell = false, closed = false,
         waiting_said = false, slow_said = false, stood_said = false, froze_said = false;
    ULONG shown_now = 0, dropped_now = 0, shown_before = 0, dropped_before = 0, pictures = 0;
    ULONGLONG ran = 0, drew = 0, opened = 0, since = 0, told = 0, asked = 0, started = 0, ordered = 0;
    DWORD wide = 0, high = 0;
    std::atomic<int> surface{0};
    uint32_t turn = 0;
    HANDLE shown = 0;
    std::atomic<long> broken{0};
    std::atomic<bool> starving{false}, seeked{false};
    double last = -1;
};

// something: there is work for the films' thread
static std::mutex films_lock;
static std::map<uint32_t, std::shared_ptr<Film>> films;
static HANDLE something;

static void look_for_keys() {
    news++;
    SetEvent(something);
}

static std::shared_ptr<Film> film_of(uint32_t id, bool make) {
    std::lock_guard<std::mutex> g(films_lock);
    auto &f = films[id];
    if (!f && make) {
        f = std::make_shared<Film>();
        f->id = id;
        f->since = GetTickCount64();
    }
    auto r = f;
    if (!f) films.erase(id);
    return r;
}

static uint64_t num(const uint8_t *p, int n) {
    uint64_t v = 0;
    while (n--)
        v = v << 8 | *p++;
    return v;
}

// 2-byte lengths -> start codes
static void parameter_sets(const uint8_t *p, const uint8_t *end, int count, Bytes &out) {
    while (count-- && p + 2 <= end) {
        size_t n = (size_t)num(p, 2);
        p += 2;
        if (n > (size_t)(end - p)) return;
        const uint8_t start[] = {0, 0, 0, 1};
        out.insert(out.end(), start, start + 4);
        out.insert(out.end(), p, p + n);
        p += n;
    }
}

static const uint8_t *after(const uint8_t *p, const uint8_t *end, int count) {
    while (count-- && p + 2 <= end)
        p += 2 + num(p, 2);
    return std::min(p, end);
}

static void track(Film &f, uint32_t n, const Bytes &d) {
    if (n > 1 || d.size() < sizeof(film_track)) return;
    film_track t;
    memcpy(&t, d.data(), sizeof t);
    const uint8_t *p = d.data() + sizeof t, *end = d.data() + d.size();
    if (t.setup > (size_t)(end - p)) return;
    end = p + t.setup;
    bool known = f.tracks[n] != nullptr;
    Bytes sets;
    int length = 4;
    if (t.codec == 'avc1' && end - p > 6) {
        length = (p[4] & 3) + 1;
        int k = p[5] & 31;
        parameter_sets(p + 6, end, k, sets);
        const uint8_t *q = after(p + 6, end, k);
        if (q < end) parameter_sets(q + 1, end, *q, sets);
    }
    if (t.codec == 'hvc1' && end - p > 22) {
        length = (p[21] & 3) + 1;
        const uint8_t *q = p + 23;
        for (int k = p[22]; k-- && q + 3 <= end;) {
            int c = (int)num(q + 1, 2);
            parameter_sets(q + 3, end, c, sets);
            q = after(q + 3, end, c);
        }
    }
    // Another quality: the decoder reads that from the parameter sets in front of its first picture
    f.sets[n] = sets;
    f.length[n] = length;
    if (known) return;
    ComPtr<IMFMediaType> y;
    MFCreateMediaType(&y);
    if (!n) {
        y->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        y->SetGUID(MF_MT_SUBTYPE, t.codec == 'hvc1' ? MFVideoFormat_HEVC : MFVideoFormat_H264);
        MFSetAttributeSize(y.Get(), MF_MT_FRAME_SIZE, t.width, t.height);
        MFSetAttributeRatio(y.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        y->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    } else {
        Bytes user(12);
        user[2] = 0xfe;
        user.insert(user.end(), p, end);
        y->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
        y->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC);
        y->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, t.rate);
        y->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, t.channels);
        y->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0);
        y->SetBlob(MF_MT_USER_DATA, user.data(), (UINT32)user.size());
    }
    auto o = std::make_shared<Track>();
    o->video = !n;
    o->encrypted = t.encrypted != 0;
    o->type = y;
    f.tracks[n] = o;
    LOG("film %u: track %u, %ux%u, %u Hz, encrypted %u", f.id, n, t.width, t.height, t.rate, t.encrypted);
}

static void sample(Film &f, const film_message &m, const Bytes &d) {
    if (m.track > 1 || !f.tracks[m.track] || d.size() < sizeof(film_sample)) return;
    film_sample h;
    memcpy(&h, d.data(), sizeof h);
    size_t at = sizeof h;
    if (h.mark != FILM_MARK || h.iv_size > 16 || h.parts > 65536 || h.parts * sizeof(film_part) > d.size() - at) return;
    Sample s;
    s.time = m.time;
    s.duration = m.duration;
    s.key = m.track || (h.flags & FILM_KEY);
    s.encrypted = h.flags & FILM_ENCRYPTED;
    s.cbc = h.flags & FILM_CBCS;
    s.crypt = h.crypt;
    s.skip = h.skip;
    s.kid = guid(h.kid);
    s.iv.assign(h.iv, h.iv + h.iv_size);
    s.parts.resize(h.parts);
    for (auto &p : s.parts) {
        film_part x;
        memcpy(&x, &d[at], sizeof x);
        at += sizeof x;
        p = {x.clear, x.encrypted};
    }
    s.data.assign(d.begin() + at, d.end());
    // Lengths become start codes; key pictures get the parameter sets in front of them, as clear bytes
    if (!m.track) {
        for (size_t o = 0; f.length[0] == 4 && o + 4 <= s.data.size();) {
            size_t n = (size_t)num(&s.data[o], 4);
            s.data[o] = s.data[o + 1] = s.data[o + 2] = 0;
            s.data[o + 3] = 1;
            if (n > s.data.size() - o - 4) break;
            o += 4 + n;
        }
        if (s.key) {
            s.data.insert(s.data.begin(), f.sets[0].begin(), f.sets[0].end());
            if (!s.parts.empty())
                s.parts[0].first += (DWORD)f.sets[0].size();
            else if (s.encrypted)
                s.parts.push_back({(DWORD)f.sets[0].size(), (DWORD)(s.data.size() - f.sets[0].size())});
        }
    }
    f.tracks[m.track]->add(std::move(s));
}

// Windows takes up to 1.4 s for each question about screens, and a page asks about thirty. Its answers are kept for a
// day in a file beside PlayReady's data, as long as Windows, the graphics driver and the screens are the same. Not
// those about HDCP: that comes and goes with a cable.
static std::string surroundings() {
    std::string s = "1";
    auto put = [&s](const void *p, size_t n) {
        const BYTE *b = (const BYTE *)p;
        uint64_t h = 14695981039346656037ull;
        while (n--)
            h = (h ^ *b++) * 1099511628211ull;
        char t[24];
        sprintf_s(t, " %llx", h);
        s += t;
    };
    wchar_t build[64] = L"";
    DWORD n = sizeof build, part = 0, size = 4;
    RegGetValueW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", L"CurrentBuild", RRF_RT_REG_SZ,
                 0, build, &n);
    RegGetValueW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", L"UBR", RRF_RT_REG_DWORD, 0,
                 &part, &size);
    put(build, wcslen(build) * 2);
    put(&part, 4);
    ComPtr<IDXGIFactory1> f;
    ComPtr<IDXGIAdapter1> a;
    if (SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&f)))) {
        for (UINT i = 0; SUCCEEDED(f->EnumAdapters1(i, &a)); i++) {
            DXGI_ADAPTER_DESC1 d{};
            LARGE_INTEGER v{};
            a->GetDesc1(&d);
            a->CheckInterfaceSupport(__uuidof(IDXGIDevice), &v);
            put(&d.AdapterLuid, sizeof d.AdapterLuid);
            put(&v, sizeof v);
        }
    }
    UINT32 paths = 0, modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &paths, &modes)) return "";
    std::vector<DISPLAYCONFIG_PATH_INFO> p(paths);
    std::vector<DISPLAYCONFIG_MODE_INFO> m(modes);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &paths, p.data(), &modes, m.data(), 0)) return "";
    for (UINT32 i = 0; i < paths; i++) {
        auto &t = p[i].targetInfo;
        DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO c{};
        c.header = {DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO, sizeof c, t.adapterId, t.id};
        DisplayConfigGetDeviceInfo(&c.header);
        UINT32 x[] = {t.id,    (UINT32)t.outputTechnology, t.refreshRate.Numerator, t.refreshRate.Denominator,
                      c.value, c.bitsPerColorChannel};
        put(x, sizeof x);
    }
    for (UINT32 i = 0; i < modes; i++)
        if (m[i].infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) put(&m[i].sourceMode, sizeof m[i].sourceMode);
    return s;
}

// q: "system\ntype"
static bool plays(const std::string &q) {
    size_t n = q.find('\n');
    std::wstring system(q.begin(), q.begin() + n), type(q.begin() + n + 1, q.end()), path = folder + L"\\answers.txt";
    std::string line = q, now;
    line[n] = ' ';
    static std::mutex one;
    std::lock_guard<std::mutex> g(one);
    bool keep =
        q.find("hdcp") == q.npos && q.find('\n', n + 1) == q.npos && q.size() < 2000 && !(now = surroundings()).empty();
    if (!keep) return can_play(system.c_str(), type.c_str()) == 1;
    std::string all;
    bool good = false;
    if (HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0,
                               OPEN_EXISTING, 0, 0);
        h != INVALID_HANDLE_VALUE) {
        FILETIME t;
        GetSystemTimeAsFileTime(&t);
        auto num = [](FILETIME x) { return (uint64_t)x.dwHighDateTime << 32 | x.dwLowDateTime; };
        DWORD size = GetFileSize(h, 0), got = 0;
        if (size < 1 << 20) {
            all.resize(size);
            ReadFile(h, all.data(), size, &got, 0);
            all.resize(got);
        }
        CloseHandle(h);
        size_t e = all.find('\n');
        good = e != all.npos && e > now.size() && all.compare(0, now.size(), now) == 0 && all[now.size()] == ' ' &&
               _strtoui64(all.c_str() + now.size() + 1, 0, 10) + 864000000000ull > num(t);
    }
    if (good) {
        for (char a : {'0', '1'})
            if (all.find("\n" + std::string(1, a) + " " + line + "\n") != all.npos) return a == '1';
    }
    int r = can_play(system.c_str(), type.c_str());
    if (r < 0) return false;
    CreateDirectoryW(folder.c_str(), 0);
    std::string out = std::string(r ? "1 " : "0 ") + line + "\n";
    if (!good) {
        FILETIME t;
        GetSystemTimeAsFileTime(&t);
        out = now + " " + std::to_string((uint64_t)t.dwHighDateTime << 32 | t.dwLowDateTime) + "\n" + out;
    }
    if (HANDLE h = CreateFileW(path.c_str(), good ? FILE_APPEND_DATA : GENERIC_WRITE,
                               FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0,
                               good ? OPEN_ALWAYS : CREATE_ALWAYS, 0, 0);
        h != INVALID_HANDLE_VALUE) {
        DWORD w;
        WriteFile(h, out.data(), (DWORD)out.size(), &w, 0);
        CloseHandle(h);
    }
    return r;
}

// On the thread that reads the pipe
static void handle(const film_message &m, const Bytes &d) {
    switch (m.kind) {
    case FILM_ASK: {
        std::string s(d.begin(), d.end());
        if (s.find('\n') == s.npos) return;
        if (m.track) warm_soon();
        std::thread([s, id = m.id] {
            CoInitializeEx(0, COINIT_MULTITHREADED);
            film_message a{FILM_ANSWER, id};
            ULONGLONG t = GetTickCount64();
            a.number = plays(s);
            LOG("%s: %g, %llu ms", s.c_str(), a.number, GetTickCount64() - t);
            say(a);
            CoUninitialize();
        }).detach();
        return;
    }
    case FILM_KEYS: keys_start(m, d); return;
    case FILM_LICENCE: {
        auto s = session(m.id);
        HRESULT r = s ? s->update(d) : E_INVALIDARG;
        LOG("session %u: licence of %zu bytes: 0x%08lx", m.id, d.size(), r);
        film_message a{FILM_TAKEN, m.id};
        a.number = (double)(int32_t)r;
        say(a);
        return;
    }
    case FILM_KEYS_END: keys_end(m.id); return;
    case FILM_CLOSE: {
        std::shared_ptr<Film> f;
        {
            std::lock_guard<std::mutex> g(films_lock);
            auto i = films.find(m.id);
            if (i == films.end()) return;
            f = i->second;
        }
        std::lock_guard<std::mutex> g(f->lock);
        f->closed = true;
        SetEvent(something);
        return;
    }
    }
    auto f = film_of(m.id, m.kind == FILM_TRACK);
    if (!f) return;
    std::lock_guard<std::mutex> g(f->lock);
    switch (m.kind) {
    case FILM_TRACK: track(*f, m.track, d); break;
    case FILM_SAMPLE:
        sample(*f, m, d);
        if (!f->player) SetEvent(something);
        break;
    case FILM_FLUSH:
        if (m.track < 2 && f->tracks[m.track]) {
            bool jump = f->tracks[m.track]->clear();
            f->flushed |= jump;
            f->tell = true;
            f->asked = GetTickCount64();
            LOG("film %u: track %u starts anew%s", m.id, m.track, jump ? ", with a jump" : "");
        }
        break;
    case FILM_CLOCK:
        LOG("film %u: speed %g at %.3f", m.id, m.number, m.time / 1e7);
        f->rate = m.number;
        f->turn = m.track;
        if (m.time != INT64_MIN) {
            f->at = m.time;
            f->moved = true;
            f->ordered = GetTickCount64();
        }
        SetEvent(something);
        break;
    case FILM_SOUND:
        f->loud = std::clamp(m.number, 0.0, 1.0);
        if (f->player) f->player->engine->SetVolume(f->loud);
        break;
    }
}

static void open(Film &f) {
    // With sound that comes a moment later than the picture, or the other way round, the player has to know of both
    bool ready = false;
    Sample first;
    for (auto &t : f.tracks) {
        if (t) {
            if (!t->front(first)) return;
            ready = true;
        }
    }
    if (!ready || (!(f.tracks[0] && f.tracks[1]) && GetTickCount64() - f.since < 1000)) return;
    std::shared_ptr<Cdm> cdm;
    for (auto &t : f.tracks) {
        if (t && t->encrypted && !cdm) {
            GUID kid{};
            if (!t->key(kid)) continue;
            if (!(cdm = module_for(kid, true))) {
                if (!f.waiting_said) LOG("film %u: waits for its key ...%04x", f.id, brief(kid));
                f.waiting_said = true;
                if (!f.waits) f.waits = tell_wait(kid);
                return;
            }
        }
    }
    f.cdm = cdm;
    auto p = std::make_unique<Player>();
    std::vector<std::shared_ptr<Track>> all;
    for (auto &t : f.tracks)
        if (t) all.push_back(t);
    Film *me = &f;
    // Pages bring some pieces before the licence, and so before they can hear that this screen may not show pictures
    // with that key. Windows' player gets ready with them all the same, and ends the film when it comes to show them.
    // Pages bring others once the film is ready (Netflix). So from there on such pieces wait, until there are others
    // or the key's status changes.
    for (auto &t : all)
        t->may = [me](const GUID &kid) { return module_for(kid, !me->surface) != nullptr; };
    p->on_event = [me](DWORD e, DWORD_PTR a, DWORD b) {
        if (e == MF_MEDIA_ENGINE_EVENT_ERROR)
            me->broken = b ? (long)b : (long)E_FAIL;
        else if (e == MF_MEDIA_ENGINE_EVENT_WAITING)
            me->starving = true;
        else if (e == MF_MEDIA_ENGINE_EVENT_PLAYING)
            me->starving = false;
        else if (e == MF_MEDIA_ENGINE_EVENT_SEEKED)
            me->seeked = true;
        if (e != MF_MEDIA_ENGINE_EVENT_TIMEUPDATE) {
            LOG("film %u: player event %lu, %llu, 0x%08lx", me->id, e, (unsigned long long)a, b);
        }
        SetEvent(something);
    };
    p->on_step = [me](const char *what) { LOG("film %u: the player asks: %s", me->id, what); };
    LOG("film %u: opens the player", f.id);
    HRESULT r = p->open(cdm.get(), all, GetEnvironmentVariableW(L"CIDER_SOUND", 0, 0) != 0);
    if (FAILED(r)) {
        f.closed = true;
        failed(f.id, r, p->step);
        return;
    }
    p->engine->SetVolume(f.loud);
    f.player = std::move(p);
    f.opened = GetTickCount64();
    f.moved = f.at != 0;
    LOG("film %u: the player is open", f.id);
}

// For the log: what the player has of each
static void tracks(Film &f) {
    for (int i = 0; i < 2; i++) {
        if (auto &t = f.tracks[i]) {
            std::lock_guard<std::mutex> g(t->lock);
            auto at = [](const Sample &s) { return s.time / 1e7; };
            LOG("  track %d: %zu waiting, %.3f to %.3f (key %d), %zu taken, up to %.3f, held %d", i, t->samples.size(),
                t->samples.empty() ? -1 : at(t->samples.front()), t->samples.empty() ? -1 : at(t->samples.back()),
                !t->samples.empty() && t->samples.front().key, t->past.size(),
                t->past.empty() ? -1 : at(t->past.back()), t->held);
        }
    }
}

// Asks the player for the surface it draws on, once it has a picture
static void find_surface(Film &f, IMFMediaEngineEx *e) {
    DWORD w = 0, h = 0;
    e->GetNativeVideoSize(&w, &h);
    if (w && e->GetReadyState() >= MF_MEDIA_ENGINE_READY_HAVE_CURRENT_DATA) {
        RECT r{0, 0, (LONG)w, (LONG)h};
        MFARGB black{0, 0, 0, 255};
        e->UpdateVideoStream(nullptr, &r, &black);
        HANDLE s = 0;
        if (SUCCEEDED(e->GetVideoSwapchainHandle(&s)) && s && s != INVALID_HANDLE_VALUE) {
            f.wide = w;
            f.high = h;
            f.shown = s;
            film_message m{FILM_SHOWN, f.id, w | h << 16};
            m.time = GetCurrentProcessId();
            m.number = ++f.surface;
            LOG("film %u: surface of %lux%lu", f.id, w, h);
            say(m);
        }
    }
}

// Jumps, one after the other: what was asked last counts
static void look_after_jumps(Film &f, IMFMediaEngineEx *e, ULONGLONG now) {
    // New pieces for the same place. While a jump is under way that is where it goes: a jump that was given up leaves
    // the player at the film's end
    if (f.flushed && !f.moved && now - f.asked > 60) {
        if (!f.jumping && !f.cut) f.at = (LONGLONG)(e->GetCurrentTime() * 1e7);
        f.moved = true;
    }
    bool busy = f.jumping && !f.seeked && now - f.started < 5000;
    if (busy && (f.moved || f.flushed) && !f.cut) {
        f.cut = true;
        for (auto &t : f.tracks)
            if (t) t->cut();
        LOG("film %u: gives up its jump for the next one", f.id);
    }
    if (f.moved && !busy && now - f.ordered > 25 && e->GetReadyState() >= MF_MEDIA_ENGINE_READY_HAVE_METADATA) {
        f.moved = false;
        double to = f.at / 1e7, is = e->GetCurrentTime();
        if (f.cut) {
            for (auto &t : f.tracks)
                if (t) t->uncut();
        }
        if (f.flushed || f.cut || fabs(to - is) > 0.25) {
            f.cut = f.seeked = false;
            f.jumping = true;
            f.started = now;
            f.player->jump(to);
            LOG("film %u: jumps from %.3f to %.3f", f.id, is, to);
        }
        f.flushed = false;
    }
    if (f.jumping && !(f.cut && f.moved) && (f.seeked || now - f.started > 5000)) {
        f.jumping = false;
        f.tell = true;
        if (!f.flushed) {
            for (auto &t : f.tracks)
                if (t) t->release();
        }
    }
    if (f.tell && !f.jumping && !f.moved && !f.flushed && f.shown) {
        f.tell = false;
        say({FILM_JUMPED, f.id});
    }
}

static void set_rate(const Film &f, IMFMediaEngineEx *e) {
    if (f.rate <= 0) {
        if (!e->IsPaused()) e->Pause();
        return;
    }
    if (e->GetPlaybackRate() != f.rate) {
        e->SetDefaultPlaybackRate(f.rate);
        e->SetPlaybackRate(f.rate);
    }
    if (e->IsPaused()) e->Play();
}

// Tells Safari when the film stands still because the next piece has a key that is not there
static void look_for_key(Film &f, ULONGLONG now, double at, bool runs) {
    GUID kid{};
    bool blocked = false;
    for (auto &t : f.tracks)
        blocked = blocked || (t && t->blocked(kid));
    if (!blocked) {
        f.waits = false;
    } else if (!f.waits && !runs && (f.rate > 0 || f.jumping) && now - f.ran > 100) {
        LOG("film %u: waits for its key ...%04x at %.3f", f.id, brief(kid), at);
        f.waits = tell_wait(kid);
    }
}

static void tell_time(Film &f, ULONGLONG now, double at, bool runs) {
    film_message m{FILM_TIME, f.id, f.turn};
    m.time = (LONGLONG)(at * 1e7);
    m.duration = clock_now();
    m.number = runs ? f.rate : 0;
    say(m);
    // The lowest bit: it stood still when it should go, so tell at once when it does
    f.told = (now & ~1ull) | (f.rate > 0 && !runs);
}

// How many pictures were shown and left out
static void tell_pictures(Film &f, IMFMediaEngineEx *e, ULONGLONG now, double at, bool runs) {
    // It counts anew after a jump
    PROPVARIANT a{}, b{};
    e->GetStatistics(MF_MEDIA_ENGINE_STATISTIC_FRAMES_RENDERED, &a);
    if (a.ulVal != f.pictures || !runs || !f.tracks[0]) {
        f.pictures = a.ulVal;
        f.drew = now;
        f.froze_said = false;
    } else if (talk && !f.froze_said && now - f.drew > 700) {
        f.froze_said = true;
        LOG("film %u: the picture is frozen at %.3f, %lu shown", f.id, at, a.ulVal);
        tracks(f);
    }
    e->GetStatistics(MF_MEDIA_ENGINE_STATISTIC_FRAMES_DROPPED, &b);
    if (a.ulVal < f.shown_now) f.shown_before += f.shown_now;
    if (b.ulVal < f.dropped_now) f.dropped_before += f.dropped_now;
    f.shown_now = a.ulVal;
    f.dropped_now = b.ulVal;
    film_message c{FILM_COUNT, f.id};
    c.time = f.shown_before + a.ulVal;
    c.duration = f.dropped_before + b.ulVal;
    say(c);
}

// Looks after one film; -> how soon to look again, in milliseconds
static DWORD step(Film &f) {
    ULONGLONG now = GetTickCount64();
    if (!f.player) {
        open(f);
        if (!f.player) return 100;
    }
    if (unsigned n = news; n != f.heard) {
        f.heard = n;
        for (auto &t : f.tracks)
            if (t) t->wake();
    }
    IMFMediaEngineEx *e = f.player->engine.Get();
    if (long b = f.broken.exchange(0); b) {
        failed(f.id, b, "playing");
        f.closed = true;
        return 0;
    }
    if (talk && !f.shown && !f.slow_said && now > f.opened + 5000) {
        f.slow_said = true;
        LOG("film %u: no picture yet, ready %u, network %u", f.id, e->GetReadyState(), e->GetNetworkState());
        tracks(f);
    }
    if (!f.wide || !f.shown) {
        find_surface(f, e);
    } else { // another quality can have another size
        DWORD w = 0, h = 0;
        e->GetNativeVideoSize(&w, &h);
        if (w && h && (w != f.wide || h != f.high)) {
            f.wide = 0;
            return 10;
        }
    }
    look_after_jumps(f, e, now);
    if (!f.jumping && !f.cut) set_rate(f, e);
    double at = e->GetCurrentTime();
    bool runs = f.rate > 0 && !f.jumping && !e->IsPaused() && !f.starving && f.last >= 0 && at > f.last;
    ULONGLONG gap = f.rate > 0 ? 200 : 1000;
    look_for_key(f, now, at, runs);
    if (runs || f.rate <= 0) {
        f.ran = now;
        f.stood_said = false;
    } else if (talk && !f.stood_said && f.shown && now - f.ran > 500) {
        f.stood_said = true;
        LOG("film %u: stands still at %.3f, starving %d, jumping %d, paused %d, ready %u", f.id, at, (int)f.starving,
            f.jumping, e->IsPaused(), e->GetReadyState());
        tracks(f);
    }
    if (!f.jumping && !f.moved && !f.flushed && (now - f.told >= gap || (runs && f.told & 1))) {
        tell_time(f, now, at, runs);
        tell_pictures(f, e, now, at, runs);
    }
    if (f.shown) showing = now;
    f.last = at;
    return f.rate > 0 || f.jumping || !f.shown ? 15 : 100;
}

static void films_main() {
    CoInitializeEx(0, COINIT_MULTITHREADED);
    DWORD wait = INFINITE;
    for (;;) {
        WaitForSingleObject(something, wait);
        wait = INFINITE;
        std::vector<std::shared_ptr<Film>> all;
        {
            std::lock_guard<std::mutex> g(films_lock);
            for (auto &x : films)
                if (x.second) all.push_back(x.second);
        }
        for (auto &f : all) {
            std::unique_ptr<Player> over;
            {
                std::lock_guard<std::mutex> g(f->lock);
                if (!f->closed) wait = std::min(wait, step(*f));
                if (!f->closed) continue;
                over = std::move(f->player);
            }
            {
                std::lock_guard<std::mutex> g(films_lock);
                films.erase(f->id);
            }
            if (over) over->close();
            wanted = GetTickCount64();
            LOG("film %u: closed", f->id);
        }
    }
}

// Safari's own process fetches the film's surface, to put it into its window (src/window.cpp)
static void surfaces_main() {
    wchar_t name[64];
    swprintf(name, 64, L"\\\\.\\pipe\\cider-film-%lu", GetCurrentProcessId());
    for (;;) {
        HANDLE p =
            CreateNamedPipeW(name, PIPE_ACCESS_DUPLEX,
                             PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_REJECT_REMOTE_CLIENTS, 4, 64, 64, 0, 0);
        if (p == INVALID_HANDLE_VALUE) return;
        if (ConnectNamedPipe(p, 0) || GetLastError() == ERROR_PIPE_CONNECTED) {
            uint32_t in[2];

            struct {
                uint64_t handle;
                uint32_t w, h;
            } out{};

            DWORD n = 0;
            ULONG who = 0;
            if (ReadFile(p, in, sizeof in, &n, 0) && n == sizeof in && GetNamedPipeClientProcessId(p, &who) &&
                who == in[1]) {
                if (auto f = film_of(in[0], false)) {
                    std::lock_guard<std::mutex> g(f->lock);
                    HANDLE other = OpenProcess(PROCESS_DUP_HANDLE, 0, who), copy = 0;
                    if (f->shown && other &&
                        DuplicateHandle(GetCurrentProcess(), f->shown, other, &copy, 0, 0, DUPLICATE_SAME_ACCESS))
                        out = {(uint64_t)copy, f->wide, f->high};
                    if (other) CloseHandle(other);
                }
            }
            WriteFile(p, &out, sizeof out, &n, 0);
            FlushFileBuffers(p);
        }
        DisconnectNamedPipe(p);
        CloseHandle(p);
    }
}

int wmain(int n, wchar_t **a) {
    if (n < 4) return 2;
    wchar_t v[2];
    talk = GetEnvironmentVariableW(L"CIDER_FILM_LOG", v, 2) != 0;
    if (talk) {
        wchar_t to[MAX_PATH];
        if (GetEnvironmentVariableW(L"CIDER_FILM_LOG", to, MAX_PATH)) (void)_wfreopen(to, L"a", stdout);
    }
    HANDLE from = CreateFileW(a[1], GENERIC_READ, 0, 0, OPEN_EXISTING, 0, 0);
    to_safari = CreateFileW(a[2], GENERIC_WRITE, 0, 0, OPEN_EXISTING, 0, 0);
    folder = a[3];
    if (from == INVALID_HANDLE_VALUE || to_safari == INVALID_HANDLE_VALUE) return 1;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    RoInitialize(RO_INIT_MULTITHREADED);
    if (FAILED(MFStartup(MF_VERSION))) return 1;
    something = CreateEventW(0, 0, 0, 0);
    std::thread(films_main).detach();
    std::thread(surfaces_main).detach();
    std::thread(stay_warm).detach();
    auto all = [&](void *p, DWORD size) {
        for (DWORD got = 0; size; size -= got, p = (char *)p + got)
            if (!ReadFile(from, p, size, &got, 0) || !got) return false;
        return true;
    };
    LOG("ready");
    film_message m;
    Bytes d;
    while (all(&m, sizeof m) && m.size <= 64 << 20) {
        d.resize(m.size);
        if (m.size && !all(d.data(), m.size)) break;
        handle(m, d);
    }
    // At once: the player's threads need no goodbye
    LOG("Safari's side has ended");
    TerminateProcess(GetCurrentProcess(), 0);
}
