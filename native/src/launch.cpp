// Safari.exe: the one thing to double-click. It starts Safari through cider.exe without a console window, shows its
// icon until the first window is there, and stops the Mac system behind it when Safari ends. A second start
// brings the window of the first to the front and opens its addresses there. Options: addresses or Internet shortcuts
// (.url, also dropped on Safari.exe) to open, --keep (leave the Mac system up), --log (what pages say, and what they
// ask about protected films, goes to safari.log).
#define UNICODE
#include <windows.h>
#include <dwmapi.h>
#include <shlobj.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <math.h>
#include <string>
#include <vector>
#include "window.h"
#pragma comment(lib, "user32")
#pragma comment(lib, "gdi32")
#pragma comment(lib, "dwmapi")
#pragma comment(lib, "shell32")
#pragma comment(lib, "ole32")
#pragma comment(lib, "windowscodecs")
using Microsoft::WRL::ComPtr;

static const wchar_t *APP = L"/Applications/Safari Technology Preview.app/Contents", *TITLE = L"Safari",
                     *INSTANCE = L"safari";
static std::wstring here, log_file;
static DWORD pid;
static HWND found;

static int problem(const std::wstring &text) {
    MessageBoxW(0, text.c_str(), TITLE, MB_ICONERROR | MB_SETFOREGROUND);
    return 1;
}

// Its first visible window that is not a menu or panel of another
static HWND window_of(DWORD process) {
    pid = process;
    found = 0;
    EnumWindows(
        [](HWND h, LPARAM) -> BOOL {
            DWORD p;
            GetWindowThreadProcessId(h, &p);
            if (p != pid || !IsWindowVisible(h) || GetWindow(h, GW_OWNER)) return TRUE;
            found = h;
            return FALSE;
        },
        0);
    return found;
}

// As Windows programs split their command line
static std::wstring quoted(const std::wstring &s) {
    std::wstring r = L"\"";
    int slashes = 0;
    for (wchar_t c : s) {
        if (c == '\\') {
            slashes++;
        } else {
            if (c == '"') r.append(slashes + 1, '\\');
            slashes = 0;
        }
        r += c;
    }
    return r.append(slashes, '\\') + L"\"";
}

static HANDLE run(const std::wstring &arguments, HANDLE log, DWORD *id = nullptr) {
    std::wstring line = quoted(here + L"cider.exe") + L" --instance " + INSTANCE + L" " + arguments;
    STARTUPINFOW s{sizeof s};
    PROCESS_INFORMATION p;
    s.dwFlags = STARTF_USESTDHANDLES;
    s.hStdOutput = s.hStdError = log;
    if (!CreateProcessW(0, line.data(), 0, 0, TRUE, CREATE_NO_WINDOW, 0, here.c_str(), &s, &p)) return 0;
    CloseHandle(p.hThread);
    if (id) *id = p.dwProcessId;
    return p.hProcess;
}

// ---- the note: Safari's icon on a round plate with a ring turning around it ----
// The icon is Apple's, so it is read from the user's own copy of Safari. The ring has the icon's strongest color.

// A pixel of the ring
struct Dot {
    DWORD *at;
    DWORD below;
    float cover, angle;
};

static struct {
    HWND h;
    HDC dc;
    int size;
    std::vector<Dot> ring;
    float r, g, b;
    ULONGLONG since;
} note;

// Premultiplied; a: 0 to 1
static DWORD over(DWORD below, float r, float g, float b, float a) {
    float k = 1 - a;
    auto one = [&](int shift, float v) { return (DWORD)((below >> shift & 255) * k + v * a + .5f) << shift; };
    return one(0, b) | one(8, g) | one(16, r) | one(24, 255);
}

// The largest picture (PNG) in it
static std::vector<BYTE> icon_of(const std::wstring &app) {
    std::vector<BYTE> r;
    WIN32_FIND_DATAW d;
    std::wstring folder = app + L"\\Contents\\Resources\\";
    HANDLE s = FindFirstFileW((folder + L"AppIcon*.icns").c_str(), &d);
    if (s == INVALID_HANDLE_VALUE) return r;
    FindClose(s);
    HANDLE f = CreateFileW((folder + d.cFileName).c_str(), GENERIC_READ, FILE_SHARE_READ, 0, OPEN_EXISTING, 0, 0);
    if (f == INVALID_HANDLE_VALUE) return r;
    std::vector<BYTE> b(GetFileSize(f, 0) & 0xffffff);
    DWORD n = 0;
    ReadFile(f, b.data(), (DWORD)b.size(), &n, 0);
    CloseHandle(f);
    b.resize(n);
    auto be = [&](size_t i) { return (DWORD)b[i] << 24 | b[i + 1] << 16 | b[i + 2] << 8 | b[i + 3]; };
    DWORD widest = 0;
    for (size_t i = 8; i + 32 <= b.size();) {
        DWORD size = be(i + 4);
        if (size < 32 || size > b.size() - i) break;
        if (!memcmp(&b[i + 8], "\x89PNG", 4) && be(i + 24) > widest) {
            widest = be(i + 24);
            r.assign(&b[i + 8], &b[i] + size);
        }
        i += size;
    }
    return r;
}

static std::vector<DWORD> pixels_of(std::vector<BYTE> png, int size) {
    std::vector<DWORD> p;
    ComPtr<IWICImagingFactory> f;
    ComPtr<IWICStream> s;
    ComPtr<IWICBitmapDecoder> d;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICFormatConverter> c;
    ComPtr<IWICBitmapScaler> z;
    if (png.empty()) return p;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f))) ||
        FAILED(f->CreateStream(&s)) || FAILED(s->InitializeFromMemory(png.data(), (DWORD)png.size())) ||
        FAILED(f->CreateDecoderFromStream(s.Get(), 0, WICDecodeMetadataCacheOnDemand, &d)) ||
        FAILED(d->GetFrame(0, &frame)) || FAILED(f->CreateFormatConverter(&c)) ||
        FAILED(c->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, 0, 0,
                             WICBitmapPaletteTypeCustom)) ||
        FAILED(f->CreateBitmapScaler(&z)) ||
        FAILED(z->Initialize(c.Get(), size, size, WICBitmapInterpolationModeHighQualityCubic)))
        return p;
    p.resize(size * size);
    if (FAILED(z->CopyPixels(0, size * 4, size * size * 4, (BYTE *)p.data()))) p.clear();
    return p;
}

// Called for each picture; seen: for fading out
static void draw_note(float seen = 1) {
    if (!note.h) return;
    float t = (GetTickCount64() - note.since) / 1000.f, head = fmodf(t * .85f + .12f * sinf(t * 2.6f), 1),
          length = .5f + .22f * sinf(t * 2.6f + 1);
    for (Dot &d : note.ring) {
        float behind = head - d.angle;
        behind -= floorf(behind);
        float a = behind < length ? 1 - behind / length : 0, edge = (1 - behind) * (float)note.ring.size() / 40;
        if (edge < 1) a = max(a, 1 - edge);
        *d.at = over(d.below, note.r, note.g, note.b, d.cover * a);
    }
    float in = min(1.f, t / .18f);
    BLENDFUNCTION blend{AC_SRC_OVER, 0, (BYTE)(255 * in * in * (3 - 2 * in) * seen), AC_SRC_ALPHA};
    SIZE size{note.size, note.size};
    POINT zero{};
    UpdateLayeredWindow(note.h, 0, 0, &size, note.dc, &zero, 0, &blend, ULW_ALPHA);
}

// The part without the taskbar of the screen where Safari will open (compat/screens.m): "{{x, y}, {width, height}}",
// y from the main screen's bottom
static RECT note_screen(const std::wstring &file) {
    RECT r;
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &r, 0);
    char text[100]{};
    DWORD n = 0;
    double x, y, w, h, scale = GetDpiForSystem() / 96.;
    HANDLE f = CreateFileW(file.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, 0, OPEN_EXISTING, 0, 0);
    if (f == INVALID_HANDLE_VALUE) return r;
    ReadFile(f, text, sizeof text - 1, &n, 0);
    CloseHandle(f);
    if (sscanf_s(text, "{{%lf, %lf}, {%lf, %lf}}", &x, &y, &w, &h) != 4) return r;
    POINT p{(LONG)((x + w / 2) * scale), GetSystemMetrics(SM_CYSCREEN) - (LONG)((y + h / 2) * scale)};
    MONITORINFO m{sizeof m};
    if (HMONITOR o = MonitorFromPoint(p, MONITOR_DEFAULTTONULL); o && GetMonitorInfoW(o, &m)) r = m.rcWork;
    return r;
}

static void show_note(const std::wstring &root) {
    CoInitializeEx(0, COINIT_APARTMENTTHREADED);
    WNDCLASSW c{};
    c.lpfnWndProc = DefWindowProcW;
    c.lpszClassName = L"SafariStart";
    c.hCursor = LoadCursorW(0, IDC_APPSTARTING);
    RegisterClassW(&c);
    float scale = GetDpiForSystem() / 96.f, plate = 92 * scale, ring = 79 * scale, half = 2.25f * scale;
    int size = note.size = (int)(232 * scale);
    RECT w = note_screen(root + L"\\private\\var\\db\\cider-screen");
    BITMAPINFO i{{sizeof(BITMAPINFOHEADER), size, -size, 1, 32}};
    DWORD *p = 0;
    note.dc = CreateCompatibleDC(0);
    HBITMAP map = CreateDIBSection(note.dc, &i, DIB_RGB_COLORS, (void **)&p, 0, 0);
    if (!map) return;
    SelectObject(note.dc, map);
    int n = (int)(124 * scale), at = (size - n) / 2;
    std::vector<DWORD> icon = pixels_of(icon_of(root + L"\\Applications\\Safari Technology Preview.app"), n);
    float middle = size / 2.f;
    note.r = 10;
    note.g = 132;
    note.b = 255;
    double sum[4]{};
    for (DWORD x : icon) {
        if (x >> 24 == 255) {
            int r = x >> 16 & 255, g = x >> 8 & 255, b = x & 255, s = max(r, max(g, b)) - min(r, min(g, b));
            if (s > 100) {
                sum[0] += r * s;
                sum[1] += g * s;
                sum[2] += b * s;
                sum[3] += s;
            }
        }
    }
    if (sum[3] > 0) {
        note.r = (float)(sum[0] / sum[3]);
        note.g = (float)(sum[1] / sum[3]);
        note.b = (float)(sum[2] / sum[3]);
    }
    for (int y = 0; y < size; y++) {
        for (int x = 0; x < size; x++) {
            float dx = x + .5f - middle, dy = y + .5f - middle, far_ = hypotf(dx, dy),
                  low = hypotf(dx, dy - 5 * scale) - plate, shade = low < 0 ? 1 : max(0.f, 1 - low / (18 * scale));
            DWORD &d = p[y * size + x];
            d = over(0, 0, 0, 0, .2f * shade * shade);
            d = over(d, 250, 250, 252, min(1.f, max(0.f, plate - far_ + .5f)));
            if (x >= at && y >= at && x < at + n && y < at + n && !icon.empty()) {
                DWORD q = icon[(y - at) * n + x - at], k = 255 - (q >> 24), r = 0;
                for (int s = 0; s < 32; s += 8)
                    r |= min(255u, (q >> s & 255) + ((d >> s & 255) * k + 127) / 255) << s;
                d = r;
            }
            float cover = min(1.f, max(0.f, half - fabsf(far_ - ring) + .5f));
            if (cover > 0) {
                d = over(d, 228, 228, 233, cover);
                float turn = atan2f(dx, -dy) / 6.2831853f;
                note.ring.push_back({&d, d, cover, turn < 0 ? turn + 1 : turn});
            }
        }
    }
    note.h =
        CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED, L"SafariStart", L"Starting Safari",
                        WS_POPUP, (w.left + w.right - size) / 2, (w.top + w.bottom - size) / 2, size, size, 0, 0, 0, 0);
    note.since = GetTickCount64();
    draw_note();
    ShowWindow(note.h, SW_SHOWNOACTIVATE);
}

static void end_note() {
    for (int i = 8; i--;) {
        draw_note(i / 8.f);
        Sleep(12);
    }
    if (note.h) DestroyWindow(note.h);
    note.h = 0;
}

// true: it ended; the ring turns meanwhile
static bool wait(HANDLE process, DWORD ms) {
    ULONGLONG end = GetTickCount64() + ms;
    for (;;) {
        ULONGLONG now = GetTickCount64();
        if (now >= end) return false;
        if (MsgWaitForMultipleObjects(1, &process, FALSE, min((DWORD)(end - now), 15ul), QS_ALLINPUT) == WAIT_OBJECT_0)
            return true;
        for (MSG m; PeekMessageW(&m, 0, 0, 0, PM_REMOVE);)
            DispatchMessageW(&m);
        draw_note();
    }
}

// What a person or a program may give: an address, with or without https://, or a shortcut to one
static bool address_of(std::wstring s, std::wstring &r) {
    if (GetFileAttributesW(s.c_str()) != INVALID_FILE_ATTRIBUTES) {
        wchar_t full[MAX_PATH], url[4096];
        if (s.size() < 4 || _wcsicmp(s.c_str() + s.size() - 4, L".url") ||
            !GetFullPathNameW(s.c_str(), MAX_PATH, full, 0))
            return false;
        GetPrivateProfileStringW(L"InternetShortcut", L"URL", L"", url, 4096, full);
        s = url;
    } else if (s.find(L"://") == s.npos) {
        s = L"https://" + s;
    }
    // Nothing else is any other program's business
    r = s;
    return !_wcsnicmp(s.c_str(), L"http://", 7) || !_wcsnicmp(s.c_str(), L"https://", 8);
}

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    wchar_t self[MAX_PATH];
    GetModuleFileNameW(0, self, MAX_PATH);
    here = self;
    here.resize(here.rfind(L'\\') + 1);
    // Started from native/ or from native/build/
    std::wstring base = here;
    if (GetFileAttributesW((here + L"cider.exe").c_str()) == INVALID_FILE_ATTRIBUTES)
        here += L"build\\";
    else
        base.resize(base.rfind(L'\\', base.size() - 2) + 1);
    bool keep = false, films = false;
    std::vector<std::wstring> addresses;
    for (int i = 1; i < __argc; i++) {
        if (!wcscmp(__wargv[i], L"--keep")) {
            keep = true;
        } else if (!wcscmp(__wargv[i], L"--log")) {
            films = true;
        } else if (std::wstring a; address_of(__wargv[i], a)) {
            addresses.push_back(a);
        } else {
            return problem(std::wstring(__wargv[i]) +
                           L"\n\nSafari opens web addresses (http or https) and shortcuts to them.");
        }
    }

    // The running Safari's process number is in a small piece of shared memory, which ends with its starter.
    HANDLE map =
        CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, 4096, L"Local\\safari-on-windows-native");
    bool running = GetLastError() == ERROR_ALREADY_EXISTS;
    DWORD *shared = map ? (DWORD *)MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, 0) : nullptr;
    if (!shared) return problem(L"Windows gave no shared memory.");
    if (running) {
        // The first is still starting
        HWND h;
        for (int i = 0; !(h = window_of(*shared)) && i < 600 && !addresses.empty(); i++)
            Sleep(100);
        for (auto &a : addresses) {
            COPYDATASTRUCT d{WM_COPYDATA_ADDRESS, (DWORD)a.size() * 2, a.data()};
            DWORD_PTR r;
            if (h) SendMessageTimeoutW(h, WM_COPYDATA, 0, (LPARAM)&d, SMTO_ABORTIFHUNG, 10000, &r);
        }
        if (h) {
            if (IsIconic(h)) ShowWindow(h, SW_RESTORE);
            if (!GetEnvironmentVariableW(L"CIDER_BACKGROUND", 0, 0)) SetForegroundWindow(h);
        }
        return 0;
    }

    if (GetFileAttributesW((base + L"root\\Applications\\Safari Technology Preview.app").c_str()) ==
        INVALID_FILE_ATTRIBUTES) {
        return problem(L"Safari's own files are not in\n" + base +
                       L"root\n\nnative\\README.md says how to put them there (once).");
    }
    log_file = base + L"build\\safari.log";
    SECURITY_ATTRIBUTES inherit{sizeof inherit, 0, TRUE};
    HANDLE log =
        CreateFileW(log_file.c_str(), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, CREATE_ALWAYS, 0, 0);
    std::wstring app = APP, frameworks = app + L"/Frameworks", line;
    for (std::wstring e : {L"DYLD_FRAMEWORK_PATH=" + frameworks, L"DYLD_LIBRARY_PATH=" + frameworks,
                           std::wstring(L"DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib")})
        line += L"--env " + quoted(e) + L" ";
    if (films) line += L"--env SOW_FILMLOG=1 ";
    line += quoted(app + L"/MacOS/Safari Technology Preview");
    for (auto &a : addresses)
        line += L" " + quoted(a);
    // What Safari saves goes where the user looks for it
    if (PWSTR p; SUCCEEDED(SHGetKnownFolderPath(FOLDERID_Downloads, 0, 0, &p))) {
        SetEnvironmentVariableW(L"CIDER_DOWNLOADS", p);
        CoTaskMemFree(p);
    }
    show_note(base + L"root");
    HANDLE safari = run(line, log, shared);
    if (!safari) return problem(L"cider.exe did not start. Build it with native\\build.cmd.");
    // Windows gives a started program the right to come to the front, but not what that program starts
    AllowSetForegroundWindow(*shared);
    bool ended = false, shown = false;
    // Up to two minutes
    for (int i = 0; i < 2400 && !shown && !ended; i++) {
        ended = wait(safari, 50);
        shown = window_of(*shared) != 0;
    }
    end_note();
    if (!ended) WaitForSingleObject(safari, INFINITE);
    if (HANDLE stop = keep ? 0 : run(L"stop", log)) WaitForSingleObject(stop, 15000);
    return shown ? 0 : problem(L"Safari ended before it showed a window. What it said is in\n" + log_file);
}
