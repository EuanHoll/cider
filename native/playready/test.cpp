// Plays a protected test film with Windows' PlayReady: playready.exe --ask [system type ...], or video.mp4 audio.mp4
// [seconds] [--hardware] [--licence URL] [--front] [--no-licence] [--no-sound] [--warm seconds] Silent, in a small
// window behind the others. Prints what happens; it never sees a key or a decoded picture.
#include "protected.h"
#include <dcomp.h>
#include <dwmapi.h>
#include <winhttp.h>
#include <wincrypt.h>
#include <roapi.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <thread>
#pragma comment(lib, "dcomp")
#pragma comment(lib, "user32")
#pragma comment(lib, "winhttp")
#pragma comment(lib, "crypt32")
using namespace film;

static ULONGLONG began = GetTickCount64();
#define SAY(...) \
    (printf("%6.2f  ", (GetTickCount64() - began) / 1000.0), printf(__VA_ARGS__), printf("\n"), fflush(stdout))

// ---- MP4 pieces with common encryption ----
static UINT64 num(const BYTE *p, int n) {
    UINT64 v = 0;
    while (n--)
        v = v << 8 | *p++;
    return v;
}

struct Movie {
    std::shared_ptr<Track> track = std::make_shared<Track>();
    Bytes sets, pssh;
    int length = 4, iv = 0;
    UINT32 scale = 1, width = 0, height = 0, usual_time = 0, usual_size = 0;
    GUID kid{};
    UINT64 at = 0;
    std::vector<Sample> piece, all;

    void give(LONGLONG from) {
        size_t i = 0;
        for (size_t k = 0; k < all.size() && all[k].time <= from; k++)
            if (all[k].key) i = k;
        for (; i < all.size(); i++)
            track->add(Sample(all[i]));
        track->finish();
    }
};

static GUID guid(const BYTE *p) {
    GUID g;
    g.Data1 = (ULONG)num(p, 4);
    g.Data2 = (USHORT)num(p + 4, 2);
    g.Data3 = (USHORT)num(p + 6, 2);
    memcpy(g.Data4, p + 8, 8);
    return g;
}

// 4-byte lengths become start codes; key pictures get SPS and PPS in front, as clear bytes
static void annex_b(Movie &m, Sample &s) {
    for (size_t o = 0; m.length == 4 && o + 4 <= s.data.size();) {
        size_t n = (size_t)num(&s.data[o], 4);
        s.data[o] = s.data[o + 1] = s.data[o + 2] = 0;
        s.data[o + 3] = 1;
        o += 4 + n;
    }
    if (s.key) {
        s.data.insert(s.data.begin(), m.sets.begin(), m.sets.end());
        if (!s.parts.empty()) s.parts[0].first += (DWORD)m.sets.size();
    }
}

static void sound_type(Movie &m, const BYTE *p, size_t n, UINT32 rate, UINT32 channels) {
    size_t i = 0;
    while (i < n && p[i] != 5)
        i++;
    Bytes config;
    if (i < n) {
        size_t k = i + 1;
        size_t len = 0;
        do
            len = len << 7 | (p[k] & 0x7f);
        while (p[k++] & 0x80);
        if (k + len <= n) config.assign(p + k, p + k + len);
    }
    Bytes user(12);
    user[2] = 0xfe;
    user.insert(user.end(), config.begin(), config.end());
    auto &t = m.track->type;
    MFCreateMediaType(&t);
    t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
    t->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC);
    t->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, rate);
    t->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, channels);
    t->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0);
    t->SetBlob(MF_MT_USER_DATA, user.data(), (UINT32)user.size());
}

static void boxes(Movie &m, const BYTE *p, const BYTE *end, const BYTE *moof) {
    while (p + 8 <= end) {
        size_t n = (size_t)num(p, 4);
        if (n < 8 || p + n > end) break;
        std::string t((const char *)p + 4, 4);
        const BYTE *b = p + 8, *e = p + n;
        if (t == "moov" || t == "trak" || t == "mdia" || t == "minf" || t == "stbl" || t == "mvex" || t == "traf" ||
            t == "sinf" || t == "schi") {
            boxes(m, b, e, moof);
        } else if (t == "moof") {
            m.piece.clear();
            boxes(m, b, e, p);
            for (auto &s : m.piece) {
                if (m.track->video) annex_b(m, s);
                m.all.push_back(std::move(s));
            }
        } else if (t == "stsd") {
            boxes(m, b + 8, e, moof);
        } else if (t == "encv" || t == "avc1") {
            m.track->video = true;
            m.width = (UINT32)num(b + 24, 2);
            m.height = (UINT32)num(b + 26, 2);
            auto &y = m.track->type;
            MFCreateMediaType(&y);
            y->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
            y->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
            MFSetAttributeSize(y.Get(), MF_MT_FRAME_SIZE, m.width, m.height);
            MFSetAttributeRatio(y.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
            y->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
            boxes(m, b + 78, e, moof);
        } else if (t == "enca" || t == "mp4a") {
            UINT32 channels = (UINT32)num(b + 16, 2), rate = (UINT32)num(b + 24, 2);
            for (const BYTE *q = b + 28; q + 8 < e; q += num(q, 4)) {
                if (!memcmp(q + 4, "esds", 4)) sound_type(m, q + 12, (size_t)num(q, 4) - 12, rate, channels);
                if (num(q, 4) < 8) break;
            }
            boxes(m, b + 28, e, moof);
        } else if (t == "avcC") {
            m.length = (b[4] & 3) + 1;
            const BYTE *q = b + 5;
            for (int kind = 0; kind < 2; kind++) {
                int count = *q++ & (kind ? 0xff : 0x1f);
                while (count--) {
                    size_t k = (size_t)num(q, 2);
                    BYTE start[] = {0, 0, 0, 1};
                    m.sets.insert(m.sets.end(), start, start + 4);
                    m.sets.insert(m.sets.end(), q + 2, q + 2 + k);
                    q += 2 + k;
                }
            }
        } else if (t == "mdhd") {
            m.scale = (UINT32)num(b + (b[0] ? 20 : 12), 4);
        } else if (t == "tenc") {
            m.track->encrypted = b[6] != 0;
            m.iv = b[7];
            m.kid = guid(b + 8);
        } else if (t == "trex") {
            m.usual_time = (UINT32)num(b + 12, 4);
            m.usual_size = (UINT32)num(b + 16, 4);
        } else if (t == "pssh") {
            m.pssh.assign(p, e);
        } else if (t == "tfdt") {
            m.at = num(b + 4, b[0] ? 8 : 4);
        } else if (t == "tfhd") {
            UINT32 f = (UINT32)num(b + 1, 3);
            const BYTE *q = b + 8;
            if (f & 1) q += 8;
            if (f & 2) q += 4;
            if (f & 8) {
                m.usual_time = (UINT32)num(q, 4);
                q += 4;
            }
            if (f & 16) {
                m.usual_size = (UINT32)num(q, 4);
                q += 4;
            }
        } else if (t == "trun") {
            UINT32 f = (UINT32)num(b + 1, 3), count = (UINT32)num(b + 4, 4), first = 0;
            const BYTE *q = b + 8, *data = moof;
            if (f & 1) {
                data += (INT32)num(q, 4);
                q += 4;
            }
            if (f & 4) {
                first = (UINT32)num(q, 4);
                q += 4;
            }
            for (UINT32 i = 0; i < count; i++) {
                UINT32 time = m.usual_time, size = m.usual_size, flags = i || !(f & 4) ? 0x10000 : first;
                INT64 shift = 0;
                if (f & 0x100) {
                    time = (UINT32)num(q, 4);
                    q += 4;
                }
                if (f & 0x200) {
                    size = (UINT32)num(q, 4);
                    q += 4;
                }
                if (f & 0x400) {
                    flags = (UINT32)num(q, 4);
                    q += 4;
                }
                if (f & 0x800) {
                    shift = (INT32)num(q, 4);
                    q += 4;
                }
                Sample s;
                s.time = (LONGLONG)((double)((INT64)m.at + shift) * 1e7 / m.scale);
                s.duration = (LONGLONG)((double)time * 1e7 / m.scale);
                s.key = !m.track->video || !(flags & 0x10000);
                s.data.assign(data, data + size);
                data += size;
                m.at += time;
                m.piece.push_back(std::move(s));
            }
        } else if (t == "senc") {
            bool parts = b[3] & 2;
            size_t count = (size_t)num(b + 4, 4);
            const BYTE *q = b + 8;
            for (size_t i = 0; i < count && i < m.piece.size(); i++) {
                Sample &s = m.piece[i];
                s.encrypted = true;
                s.kid = m.kid;
                s.iv.assign(q, q + m.iv);
                q += m.iv;
                if (parts) {
                    int k = (int)num(q, 2);
                    q += 2;
                    while (k--) {
                        s.parts.push_back({(DWORD)num(q, 2), (DWORD)num(q + 2, 4)});
                        q += 6;
                    }
                }
            }
        }
        p = e;
    }
}

static bool load(const char *name, Movie &m) {
    FILE *f = fopen(name, "rb");
    if (!f) return false;
    Bytes d;
    BYTE b[65536];
    size_t n;
    while ((n = fread(b, 1, sizeof b, f)) > 0)
        d.insert(d.end(), b, b + n);
    fclose(f);
    boxes(m, d.data(), d.data() + d.size(), nullptr);
    if (m.all.empty()) return false;
    m.give(0);
    return m.track->type != nullptr;
}

// ---- the licence server ----
static std::wstring between(const std::wstring &s, const wchar_t *a, const wchar_t *b, size_t from = 0,
                            size_t *next = nullptr) {
    size_t i = s.find(a, from);
    if (i == s.npos) return L"";
    i = s.find(L'>', i) + 1;
    size_t j = s.find(b, i);
    if (j == s.npos) return L"";
    if (next) *next = j;
    return s.substr(i, j - i);
}

static DWORD post(const std::wstring &url, const Bytes &body, const std::wstring &headers, Bytes &answer) {
    URL_COMPONENTS u{sizeof u};
    wchar_t host[256], path[2048];
    u.lpszHostName = host;
    u.dwHostNameLength = 256;
    u.lpszUrlPath = path;
    u.dwUrlPathLength = 2048;
    if (!WinHttpCrackUrl(url.c_str(), 0, 0, &u)) return 0;
    HINTERNET s = WinHttpOpen(L"Mozilla/5.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, 0, 0, 0),
              c = WinHttpConnect(s, host, u.nPort, 0),
              r = WinHttpOpenRequest(c, L"POST", path, 0, 0, 0,
                                     u.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0);
    DWORD status = 0, n = sizeof status;
    WinHttpSetTimeouts(r, 10000, 10000, 10000, 15000);
    if (WinHttpSendRequest(r, headers.c_str(), (DWORD)-1, (void *)body.data(), (DWORD)body.size(), (DWORD)body.size(),
                           0) &&
        WinHttpReceiveResponse(r, 0)) {
        WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, 0, &status, &n, 0);
        BYTE b[8192];
        while (WinHttpReadData(r, b, sizeof b, &n) && n)
            answer.insert(answer.end(), b, b + n);
    }
    WinHttpCloseHandle(r);
    WinHttpCloseHandle(c);
    WinHttpCloseHandle(s);
    return status;
}

// The message may be bare, or packed in XML with the headers to send
static void ask(Session &session, const Bytes &message, const std::wstring &url) {
    std::wstring x((const wchar_t *)message.data(), message.size() / 2), headers;
    Bytes body = message;
    if (x.find(L"<PlayReadyKeyMessage") != x.npos) {
        std::wstring c = between(x, L"<Challenge", L"</Challenge>");
        DWORD n = 0;
        CryptStringToBinaryW(c.c_str(), 0, CRYPT_STRING_BASE64, 0, &n, 0, 0);
        body.resize(n);
        CryptStringToBinaryW(c.c_str(), 0, CRYPT_STRING_BASE64, body.data(), &n, 0, 0);
        for (size_t at = 0;;) {
            size_t e;
            std::wstring name = between(x, L"<name", L"</name>", at, &e);
            if (name.empty()) break;
            std::wstring v = between(x, L"<value", L"</value>", e, &e);
            headers += name + L": " + v + L"\r\n";
            at = e;
        }
    }
    if (headers.empty()) headers = L"Content-Type: text/xml; charset=utf-8\r\n";
    Bytes answer;
    DWORD status = post(url, body, headers, answer);
    SAY("licence server: HTTP %lu, %zu bytes", status, answer.size());
    if (status != 200) {
        SAY("  %.400s", std::string(answer.begin(), answer.end()).c_str());
        return;
    }
    HRESULT r = session.update(answer);
    SAY("licence taken: 0x%08lx", r);
}

// What this computer says it can play, for each protection level.
static int list() {
    RoInitialize(RO_INIT_MULTITHREADED);
    MFStartup(MF_VERSION);
    Microsoft::WRL::ComPtr<IMFExtendedDRMTypeSupport> t;
    if (FAILED(CoCreateInstance(CLSID_MFMediaEngineClassFactory, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&t)))) return 1;
    const wchar_t *kinds[] = {L"video/mp4;codecs=\"avc1.640028\"", L"video/mp4;codecs=\"hvc1.2.4.L120.90\"",
                              L"video/mp4;codecs=\"av01.0.08M.08\"", L"audio/mp4;codecs=\"mp4a.40.2\""},
                  *extra[] = {L"", L";features=\"hdcp=1\"", L";features=\"hdcp=2\""};
    const char *said[] = {"no", "maybe", "yes"};
    for (const wchar_t *system :
         {L"com.microsoft.playready.recommendation", L"com.microsoft.playready.recommendation.3000"}) {
        for (const wchar_t *k : kinds) {
            printf("%-46ls %-42ls", system, k);
            for (const wchar_t *x : extra) {
                std::wstring q = std::wstring(k) + x;
                BSTR a = SysAllocString(q.c_str()), b = SysAllocString(system);
                MF_MEDIA_ENGINE_CANPLAY c{};
                HRESULT r = S_OK;
                for (int i = 0; i < 5; i++) {
                    r = t->IsTypeSupportedEx(a, b, &c);
                    if (FAILED(r) || c != MF_MEDIA_ENGINE_CANPLAY_MAYBE) break;
                    Sleep(500);
                }
                if (FAILED(r))
                    printf(" 0x%08lx", r);
                else
                    printf(" %-6s", said[c]);
                SysFreeString(a);
                SysFreeString(b);
            }
            printf("\n");
        }
    }
    printf("columns: by itself, with a copy-protected cable (HDCP), with HDCP 2.2\n");
    return 0;
}

int main(int count, char **word) {
    std::vector<std::string> names;
    bool hardware = false, front = false, bare = false, mute = false, here = false;
    double aim = 30, by = 0, warm = -1;
    std::wstring server = L"https://test.playready.microsoft.com/service/rightsmanager.asmx?cfg=(persist:false,sl:150)";
    for (int i = 1; i < count; i++) {
        std::string w = word[i];
        if (w == "--hardware") {
            hardware = true;
        } else if (w == "--front") {
            front = true;
        } else if (w == "--no-licence") {
            bare = true;
        } else if (w == "--no-sound") {
            mute = true;
        } else if (w == "--warm" && i + 1 < count) {
            warm = atof(word[++i]);
        } else if (w == "--here") {
            here = true;
        } else if (w == "--by" && i + 1 < count) {
            here = true;
            by = atof(word[++i]);
        } else if (w == "--to" && i + 1 < count) {
            aim = atof(word[++i]);
        } else if (w == "--ask" && i + 2 < count) {
            RoInitialize(RO_INIT_MULTITHREADED);
            MFStartup(MF_VERSION);
            for (; i + 2 < count; i += 2) {
                std::string a = word[i + 1], b = word[i + 2];
                printf("%-3s %s  %s\n",
                       can_play(std::wstring(a.begin(), a.end()).c_str(), std::wstring(b.begin(), b.end()).c_str()) == 1
                           ? "yes"
                           : "no",
                       a.c_str(), b.c_str());
            }
            return 0;
        } else if (w == "--ask") {
            return list();
        } else if (w == "--licence" && i + 1 < count) {
            std::string u = word[++i];
            server.assign(u.begin(), u.end());
        } else {
            names.push_back(w);
        }
    }
    if (names.size() < 2) {
        printf("playready.exe --ask [system type ...], or video.mp4 audio.mp4 [seconds] [--hardware] [--licence URL] "
               "[--front] [--no-licence] [--no-sound] [--warm seconds] [--to second: jump there after half the time | "
               "--here: to where it is | --by seconds: from there]\n");
        return 2;
    }
    double seconds = names.size() > 2 ? atof(names[2].c_str()) : 15;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    RoInitialize(RO_INIT_MULTITHREADED);
    MFStartup(MF_VERSION);
    Movie picture, sound;
    if (!load(names[0].c_str(), picture) || !load(names[1].c_str(), sound)) {
        SAY("cannot read the films");
        return 2;
    }
    SAY("film: %zu pictures %ux%u, %zu pieces of sound, encrypted %d/%d", picture.all.size(), picture.width,
        picture.height, sound.all.size(), picture.track->encrypted, sound.track->encrypted);

    Cdm cdm;
    Session session;
    Player player;
    HANDLE usable = CreateEventW(0, 1, 0, 0), first = CreateEventW(0, 0, 0, 0);
    std::atomic<long> failed{0};
    HRESULT r;
    bool guarded = picture.track->encrypted;
    if (guarded) {
        wchar_t folder[MAX_PATH];
        GetTempPathW(MAX_PATH, folder);
        wcscat(folder, hardware ? L"cider-playready-test-3000"
                       : bare   ? L"cider-playready-test-none"
                                : L"cider-playready-test");
        CreateDirectoryW(folder, 0);
        session.on_message = [&](int kind, const Bytes &m, const std::wstring &url) {
            SAY("message of kind %d for the licence server, %zu bytes, address \"%ls\"", kind, m.size(), url.c_str());
            if (!bare) {
                std::thread([&, m] {
                    RoInitialize(RO_INIT_MULTITHREADED);
                    ask(session, m, server);
                }).detach();
            }
        };
        session.on_keys = [&](const std::vector<std::pair<GUID, int>> &k) {
            static const char *names[] = {"usable",  "expired",        "output downscaled", "output not allowed",
                                          "pending", "internal error", "released",          "output restricted"};
            for (auto &x : k) {
                SAY("key %08lx...: %s", x.first.Data1, x.second < 8 ? names[x.second] : "?");
                if (x.second == MF_MEDIAKEY_STATUS_USABLE) SetEvent(usable);
            }
        };
        const wchar_t *system =
            hardware ? L"com.microsoft.playready.recommendation.3000" : L"com.microsoft.playready.recommendation";
        if (FAILED(r = cdm.open(system, L"cider-test", folder, hardware ? L"3000" : L""))) {
            SAY("PlayReady does not open: 0x%08lx at %s", r, cdm.step);
            return 1;
        }
        SAY("PlayReady is open: %ls", system);
        if (FAILED(r = cdm.start(session)) || FAILED(r = session.request(L"cenc", picture.pssh))) {
            SAY("no request: 0x%08lx", r);
            return 1;
        }
        if (!bare && WaitForSingleObject(usable, 30000)) {
            SAY("no usable key");
            return 1;
        }
    }
    HWND w;
    {
        WNDCLASSW c{};
        c.lpfnWndProc = DefWindowProcW;
        c.hInstance = GetModuleHandleW(0);
        c.lpszClassName = L"cider-playready-test";
        RegisterClassW(&c);
        w = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_NOREDIRECTIONBITMAP, c.lpszClassName,
                            L"PlayReady test", WS_POPUP, 60, 60, 640, 288, 0, 0, c.hInstance, 0);
        SetWindowPos(w, front ? HWND_TOP : HWND_BOTTOM, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
    player.on_event = [&](DWORD e, DWORD_PTR a, DWORD b) {
        if (e == MF_MEDIA_ENGINE_EVENT_ERROR) {
            SAY("player: error %llu, 0x%08lx", (unsigned long long)a, b);
            failed = b ? (long)b : -1;
        } else if (e == MF_MEDIA_ENGINE_EVENT_FIRSTFRAMEREADY) {
            SAY("player: first picture ready");
            SetEvent(first);
        } else if (e == MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA) {
            SAY("player: knows the film");
        } else if (e == MF_MEDIA_ENGINE_EVENT_PLAYING) {
            SAY("player: playing");
        } else if (e == MF_MEDIA_ENGINE_EVENT_SEEKED) {
            SAY("player: jumped");
        } else if (e == MF_MEDIA_ENGINE_EVENT_WAITING) {
            SAY("player: waits for data");
        }
    };
    // An empty film first, as ciderfilm.exe does it: Windows' check of itself then runs before the film needs it
    if (warm >= 0) {
        static Player early;
        early.on_event = [](DWORD e, DWORD_PTR, DWORD b) {
            if (e == MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA || e == MF_MEDIA_ENGINE_EVENT_ERROR)
                SAY("empty film: %s 0x%08lx", e == MF_MEDIA_ENGINE_EVENT_ERROR ? "error" : "ready", b);
        };
        r = early.warm(&cdm);
        SAY("empty film: opened, 0x%08lx", r);
        Sleep((DWORD)(warm * 1000));
    }
    player.on_step = [](const char *what) { SAY("player: asks: %s", what); };
    if (FAILED(r = player.open(guarded ? &cdm : nullptr,
                               mute ? std::vector{picture.track} : std::vector{picture.track, sound.track}, true))) {
        SAY("the player does not open: 0x%08lx at %s", r, player.step);
        return 1;
    }
    player.engine->Play();
    Microsoft::WRL::ComPtr<IDCompositionDevice> dc;
    Microsoft::WRL::ComPtr<IDCompositionTarget> target;
    Microsoft::WRL::ComPtr<IDCompositionVisual> visual;
    bool shown = false, jumped = false;
    ULONGLONG start = 0, report = 0;
    double from = 0, played = 0, last = -1;
    ULONGLONG moved = 0;
    bool stands = false, frozen = false;
    ULONG count_then = 0;
    ULONGLONG counted = 0;
    double lands = 0;
    for (ULONGLONG open = GetTickCount64(); !failed;) {
        MSG msg;
        while (PeekMessageW(&msg, 0, 0, 0, PM_REMOVE))
            DispatchMessageW(&msg);
        MsgWaitForMultipleObjects(1, &first, FALSE, 50, QS_ALLINPUT);
        ULONGLONG now = GetTickCount64();
        DWORD wide = 0, high = 0;
        player.engine->GetNativeVideoSize(&wide, &high);
        if (!shown && wide && player.engine->GetReadyState() >= 2) {
            RECT at{0, 0, 640, 288};
            MFARGB black{0, 0, 0, 255};
            player.engine->UpdateVideoStream(nullptr, &at, &black);
            HANDLE surface = nullptr;
            r = player.engine->GetVideoSwapchainHandle(&surface);
            if (SUCCEEDED(r) && surface && surface != INVALID_HANDLE_VALUE) {
                Microsoft::WRL::ComPtr<IUnknown> content;
                Microsoft::WRL::ComPtr<IDXGIDevice> dxgi;
                player.device.As(&dxgi);
                HRESULT q = DCompositionCreateDevice(dxgi.Get(), IID_PPV_ARGS(&dc));
                if (SUCCEEDED(q)) q = dc->CreateTargetForHwnd(w, TRUE, &target);
                if (SUCCEEDED(q)) q = dc->CreateVisual(&visual);
                if (SUCCEEDED(q)) q = dc->CreateSurfaceFromHandle(surface, &content);
                if (SUCCEEDED(q)) q = visual->SetContent(content.Get());
                if (SUCCEEDED(q)) q = target->SetRoot(visual.Get());
                if (SUCCEEDED(q)) q = dc->Commit();
                SAY("the film's surface is in the window: 0x%08lx (%lux%lu)", q, wide, high);
                shown = true;
                start = now;
                from = player.engine->GetCurrentTime();
            }
        }
        if (shown && now - report >= 1000) {
            report = now;
            PROPVARIANT f{}, d{};
            player.engine->GetStatistics(MF_MEDIA_ENGINE_STATISTIC_FRAMES_RENDERED, &f);
            player.engine->GetStatistics(MF_MEDIA_ENGINE_STATISTIC_FRAMES_DROPPED, &d);
            SAY("film at %.2f s, pictures shown %lu, dropped %lu", player.engine->GetCurrentTime(), f.ulVal, d.ulVal);
        }
        if (shown) {
            double t = player.engine->GetCurrentTime();
            if (t != last) {
                if (stands) SAY("goes on after %.2f s", (now - moved) / 1000.0);
                last = t;
                moved = now;
                stands = false;
            } else if (!stands && now - moved > 400) {
                stands = true;
                SAY("stands still at %.2f s", t);
            }
        }
        if (shown) {
            PROPVARIANT f{};
            player.engine->GetStatistics(MF_MEDIA_ENGINE_STATISTIC_FRAMES_RENDERED, &f);
            if (f.ulVal != count_then) {
                if (frozen) SAY("pictures again after %.2f s", (now - counted) / 1000.0);
                count_then = f.ulVal;
                counted = now;
                frozen = false;
            } else if (!frozen && counted && now - counted > 700) {
                frozen = true;
                SAY("the picture is frozen at %.2f s, %lu shown", player.engine->GetCurrentTime(), f.ulVal);
            }
        }
        if (shown && !jumped && now - start > seconds * 500) {
            played = player.engine->GetCurrentTime() - from;
            double to = here ? player.engine->GetCurrentTime() + by : aim;
            lands = to;
            count_then = 0;
            counted = now;
            frozen = false;
            SAY("film ran %.2f s in %.2f s; jumping to %.2f s", played, (now - start) / 1000.0, to);
            for (Movie *m : {&picture, &sound}) {
                m->track->clear();
                m->give((LONGLONG)(to * 1e7));
            }
            player.jump(to);
            jumped = true;
        }
        if (shown && now - start > seconds * 1000) {
            double t = player.engine->GetCurrentTime();
            SAY("at the end the film is at %.2f s", t);
            player.close();
            return played > seconds * 0.3 && !frozen && t > lands + 0.3 * seconds ? 0 : 1;
        }
        if (!shown && now - open > 25000) {
            SAY("no picture after 25 s; ready state %d, last 0x%08lx", player.engine->GetReadyState(), r);
            break;
        }
    }
    player.close();
    return 1;
}
