// Safari.exe: the one thing to double-click. It starts Safari through cider.exe without a console window, shows a
// small note until the first window is there, and stops the Mac system behind it when Safari ends. A second start
// brings the window of the first to the front. Options: an address to open, --keep (leave the Mac system up).
#define UNICODE
#include <windows.h>
#include <dwmapi.h>
#include <string>
#pragma comment(lib, "user32")
#pragma comment(lib, "gdi32")
#pragma comment(lib, "dwmapi")

static const wchar_t *APP = L"/Applications/Safari Technology Preview.app/Contents", *TITLE = L"Safari", *INSTANCE = L"safari";
static std::wstring here, log_file;
static DWORD pid; static HWND found;

static int problem(const std::wstring &text) { MessageBoxW(0, text.c_str(), TITLE, MB_ICONERROR | MB_SETFOREGROUND); return 1; }
static HWND window_of(DWORD process) {                  // its first visible window that is not a menu or panel of another
    pid = process; found = 0;
    EnumWindows([](HWND h, LPARAM) -> BOOL { DWORD p; GetWindowThreadProcessId(h, &p); if (p != pid || !IsWindowVisible(h) || GetWindow(h, GW_OWNER)) return TRUE; found = h; return FALSE; }, 0);
    return found;
}
static std::wstring quoted(const std::wstring &s) {     // as Windows programs split their command line
    std::wstring r = L"\""; int slashes = 0;
    for (wchar_t c : s) { if (c == '\\') slashes++; else { if (c == '"') r.append(slashes + 1, '\\'); slashes = 0; } r += c; }
    return r.append(slashes, '\\') + L"\"";
}
static HANDLE run(const std::wstring &arguments, HANDLE log, DWORD *id = nullptr) {
    std::wstring line = quoted(here + L"cider.exe") + L" --instance " + INSTANCE + L" " + arguments;
    STARTUPINFOW s{sizeof s}; PROCESS_INFORMATION p; s.dwFlags = STARTF_USESTDHANDLES; s.hStdOutput = s.hStdError = log;
    if (!CreateProcessW(0, line.data(), 0, 0, TRUE, CREATE_NO_WINDOW, 0, here.c_str(), &s, &p)) return 0;
    CloseHandle(p.hThread); if (id) *id = p.dwProcessId; return p.hProcess;
}
static LRESULT CALLBACK note_proc(HWND h, UINT m, WPARAM w, LPARAM l) {
    if (m != WM_PAINT) return DefWindowProcW(h, m, w, l);
    PAINTSTRUCT p; HDC dc = BeginPaint(h, &p); RECT r; GetClientRect(h, &r); FillRect(dc, &r, (HBRUSH)GetStockObject(WHITE_BRUSH));
    HFONT f = CreateFontW(-MulDiv(15, GetDpiForWindow(h), 96), 0, 0, 0, 400, 0, 0, 0, 0, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI"); SelectObject(dc, f); SetTextColor(dc, RGB(60, 60, 60));
    DrawTextW(dc, L"Starting Safari\x2026", -1, &r, DT_CENTER | DT_VCENTER | DT_SINGLELINE); SelectObject(dc, GetStockObject(SYSTEM_FONT)); DeleteObject(f); EndPaint(h, &p); return 0;
}
static HWND note() {
    WNDCLASSW c{}; c.lpfnWndProc = note_proc; c.lpszClassName = L"SafariStart"; c.hCursor = LoadCursorW(0, IDC_APPSTARTING); RegisterClassW(&c);
    int scale = GetDpiForSystem(), w = MulDiv(240, scale, 96), h = MulDiv(72, scale, 96); RECT r; SystemParametersInfoW(SPI_GETWORKAREA, 0, &r, 0);
    HWND n = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"SafariStart", TITLE, WS_POPUP, (r.left + r.right - w) / 2, (r.top + r.bottom - h) / 2, w, h, 0, 0, 0, 0);
    int round = DWMWCP_ROUND; DwmSetWindowAttribute(n, DWMWA_WINDOW_CORNER_PREFERENCE, &round, sizeof round); ShowWindow(n, SW_SHOWNOACTIVATE); return n;
}
static bool wait(HANDLE process, DWORD ms) {            // true: it ended; keeps the note drawn meanwhile
    ULONGLONG end = GetTickCount64() + ms;
    for (;;) {
        ULONGLONG now = GetTickCount64(); if (now >= end) return false;
        if (MsgWaitForMultipleObjects(1, &process, FALSE, (DWORD)(end - now), QS_ALLINPUT) == WAIT_OBJECT_0) return true;
        for (MSG m; PeekMessageW(&m, 0, 0, 0, PM_REMOVE);) DispatchMessageW(&m);
    }
}

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    wchar_t self[MAX_PATH]; GetModuleFileNameW(0, self, MAX_PATH); here = self; here.resize(here.rfind(L'\\') + 1);
    std::wstring base = here; if (GetFileAttributesW((here + L"cider.exe").c_str()) == INVALID_FILE_ATTRIBUTES) here += L"build\\";      // started from native/ or from native/build/
    else base.resize(base.rfind(L'\\', base.size() - 2) + 1);
    bool keep = false; std::wstring address;
    for (int i = 1; i < __argc; i++) if (!wcscmp(__wargv[i], L"--keep")) keep = true; else address = __wargv[i];

    // The running Safari's process number is in a small piece of shared memory, which ends with its starter.
    HANDLE map = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, 4096, L"Local\\safari-on-windows-native"); bool running = GetLastError() == ERROR_ALREADY_EXISTS;
    DWORD *shared = map ? (DWORD *)MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, 0) : nullptr; if (!shared) return problem(L"Windows gave no shared memory.");
    if (running) { if (HWND h = window_of(*shared)) { if (IsIconic(h)) ShowWindow(h, SW_RESTORE); if (!GetEnvironmentVariableW(L"CIDER_BACKGROUND", 0, 0)) SetForegroundWindow(h); } return 0; }

    if (GetFileAttributesW((base + L"root\\Applications\\Safari Technology Preview.app").c_str()) == INVALID_FILE_ATTRIBUTES) return problem(L"Safari's own files are not in\n" + base + L"root\n\nnative\\README.md says how to put them there (once).");
    log_file = base + L"build\\safari.log"; SECURITY_ATTRIBUTES inherit{sizeof inherit, 0, TRUE};
    HANDLE log = CreateFileW(log_file.c_str(), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, CREATE_ALWAYS, 0, 0);
    std::wstring app = APP, frameworks = app + L"/Frameworks", line;
    for (std::wstring e : {L"DYLD_FRAMEWORK_PATH=" + frameworks, L"DYLD_LIBRARY_PATH=" + frameworks, std::wstring(L"DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib")}) line += L"--env " + quoted(e) + L" ";
    line += quoted(app + L"/MacOS/Safari Technology Preview"); if (!address.empty()) line += L" " + quoted(address);
    HWND n = note(); HANDLE safari = run(line, log, shared); if (!safari) return problem(L"cider.exe did not start. Build it with native\\build.cmd.");
    bool ended = false, shown = false;
    for (int i = 0; i < 1200 && !shown && !ended; i++) { ended = wait(safari, 100); shown = window_of(*shared) != 0; }      // up to two minutes
    DestroyWindow(n);
    if (!ended) WaitForSingleObject(safari, INFINITE);
    if (HANDLE stop = keep ? 0 : run(L"stop", log)) WaitForSingleObject(stop, 15000);
    return shown ? 0 : problem(L"Safari ended before it showed a window. What it said is in\n" + log_file);
}
