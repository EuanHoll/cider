// Notifications from pages, shown by Windows. Each is a balloon of an icon next to the clock (the way that needs no
// installed program), on a thread of its own.
#include "host.h"
#include "window.h"
#include <shellapi.h>
#include <thread>

struct Note {
    i64 id;
    HICON icon;
    std::wstring title, text;
};

static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM wp, LPARAM lp) {
    if (m == WM_TIMER || m == WM_APP && (LOWORD(lp) == NIN_BALLOONTIMEOUT || LOWORD(lp) == NIN_BALLOONUSERCLICK ||
                                         LOWORD(lp) == WM_LBUTTONUP)) {
        if (m == WM_APP && LOWORD(lp) != NIN_BALLOONTIMEOUT) note_clicked(GetWindowLongPtrW(h, GWLP_USERDATA));
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(h, m, wp, lp);
}

void note(i64 id, HICON icon, const char *title, const char *text, bool background) {
    if (background) {
        fprintf(stderr, "cider: notification: %s: %s\n", title, text);
        if (const char *e = getenv("CIDER_NOTES"); e && !strcmp(e, "click")) note_clicked(id);
        return;
    }
    std::thread([n = Note{id, icon ? CopyIcon(icon) : 0, utf8_to_wide(title), utf8_to_wide(text)}] {
        WNDCLASSW c = {};
        c.lpfnWndProc = proc;
        c.hInstance = GetModuleHandleW(0);
        c.lpszClassName = L"CiderNote";
        RegisterClassW(&c);
        HWND h = CreateWindowExW(WS_EX_TOOLWINDOW, c.lpszClassName, L"", WS_POPUP, 0, 0, 0, 0, 0, 0, c.hInstance, 0);
        SetWindowLongPtrW(h, GWLP_USERDATA, n.id);
        NOTIFYICONDATAW d = {sizeof d};
        d.hWnd = h;
        d.uID = 1;
        d.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_INFO;
        d.uCallbackMessage = WM_APP;
        d.hIcon = d.hBalloonIcon = n.icon ? n.icon : LoadIconW(0, (LPCWSTR)IDI_APPLICATION);
        d.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON | NIIF_RESPECT_QUIET_TIME;
        wcsncpy_s(d.szTip, n.title.c_str(), _TRUNCATE);
        wcsncpy_s(d.szInfoTitle, n.title.c_str(), _TRUNCATE);
        wcsncpy_s(d.szInfo, n.text.empty() ? L" " : n.text.c_str(), _TRUNCATE);
        if (Shell_NotifyIconW(NIM_ADD, &d)) {
            SetTimer(h, 1, 60000, 0);
            MSG m;
            while (GetMessageW(&m, 0, 0, 0) > 0)
                DispatchMessageW(&m);
            Shell_NotifyIconW(NIM_DELETE, &d);
        }
        DestroyWindow(h);
        if (n.icon) DestroyIcon(n.icon);
    }).detach();
}
