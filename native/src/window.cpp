// Mac windows as Win32 windows. A thread of its own owns them all and runs their messages; Mac threads hand it work
// with SendMessage and get events from a queue, so neither side waits for the other's event loop. (The thread never
// calls Mac code.)
#include "window_state.h"
#include <dwmapi.h>
#include <objbase.h>
#include <wincrypt.h>
#pragma comment(lib, "user32")
#pragma comment(lib, "gdi32")
#pragma comment(lib, "dwmapi")
#pragma comment(lib, "shell32")
#pragma comment(lib, "ole32")
#pragma comment(lib, "crypt32")
#pragma comment(lib, "delayimp")

namespace ui {

Lock windows_lock, queue_lock; // the pixels and the list; the events
std::map<HWND, Win *> windows;
std::map<u64, Surface *> surfaces;
std::deque<win_event> queue;
std::deque<std::wstring> addresses;
FileP signal_file;

// strips_hide: a menu strip comes out when the pointer rests on the handle at the window's top. background: tests; no
// window takes the user's focus
std::vector<Monitor> monitors;
HWND control = 0;
bool background = false, strips_hide = true;

HCURSOR cursor = 0;
HWND focused = 0, capture = 0;
POINT last_move{INT_MIN};
HWND last_window = 0;
u32 held = 0; // modifier keys that are down (their CGEventFlags device bits)
u32 buttons = 0;
int clicks = 0, click_button = -1;
DWORD click_time = 0;
POINT click_at{};

HWND dragged_from = 0; // the window whose drag Windows goes on with (drag.cpp)

void post(win_event e) {
    std::lock_guard g(queue_lock);
    auto same = [&](win_event &l) { return l.kind == e.kind && l.window == e.window; };
    if (!queue.empty() && same(queue.back()) &&
        (e.kind == WE_PAINT ||
         e.kind == WE_MOUSE && e.code < 0 && queue.back().code < 0 && queue.back().buttons == e.buttons)) {
        queue.back() = e;
        return;
    }
    // A window and its strip move in turns
    if (e.kind == WE_FRAME) {
        for (auto l = queue.rbegin(); l != queue.rend() && l->kind == WE_FRAME; ++l) {
            if (same(*l)) {
                e.code |= l->code;
                *l = e;
                return;
            }
        }
    }
    queue.push_back(e);
    IoLock io;
    signal_file->count = 1;
    io_ready(*signal_file);
}

// CGEventFlags, with the device bits
u32 flags() {
    u32 f = held | 0x100;
    if (held & 0x6) f |= 0x20000;
    if (held & 0x2001) f |= 0x40000;
    if (held & 0x60) f |= 0x80000;
    if (held & 0x18) f |= 0x100000;
    return f | (GetKeyState(VK_CAPITAL) & 1 ? 0x10000 : 0);
}

win_event event(u32 kind, Win *w, int code) {
    win_event e{};
    e.kind = kind;
    e.code = code;
    e.flags = flags();
    e.buttons = buttons;
    if (w) {
        e.window = (u64)w->h;
        e.rect = w->frame;
    }
    return e;
}

// Windows has given the window another place or size
void window_placed(Win *w) {
    HWND h = w->h;
    bool min = IsIconic(h);
    if (min != w->minimized) {
        w->minimized = min;
        post(event(WE_MINIMIZED, w, min));
    }
    SIZE old = {w->px.right - w->px.left, w->px.bottom - w->px.top};
    read_frame(w);
    // now, not with a later message: nothing black at the new edges
    if (!min && (w->grown || w->px.right - w->px.left != old.cx || w->px.bottom - w->px.top != old.cy)) {
        RedrawWindow(h, 0, 0, RDW_INVALIDATE | RDW_UPDATENOW);
        if (w->looping && !w->together) wait_for_refresh();
        if (w->grown) place_strip(w);
        w->grown = false;
    }
}

void scaled(Win *w, double scale, const RECT &r) {
    double old = w->scale;
    w->scale = scale;
    if (w->scale == old) return;
    auto e = event(WE_SCALE, w);
    e.dx = old;
    post(e);
    if (!w->setting) {
        SetWindowPos(w->h, 0, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
    }
}

// The window with its borders at another scale: it keeps its size in points
SIZE size_at(Win *w, double s) {
    double old = w->scale;
    w->scale = s;
    RECT b = around(w);
    w->scale = old;
    return {lround(w->frame.w * s) + b.left + b.right, lround(w->frame.h * s) + b.top + b.bottom};
}

void limits(Win *w, MINMAXINFO &i) {
    RECT b = around(w);
    auto px = [&](double v) { return (LONG)lround(v * w->scale); };
    i.ptMinTrackSize = {px(std::max(1.0, w->limits[0])) + b.left + b.right,
                        px(std::max(1.0, w->limits[1])) + b.top + b.bottom};
    if (w->limits[2] > 0 && w->limits[2] < 30000) i.ptMaxTrackSize.x = px(w->limits[2]) + b.left + b.right;
    if (w->limits[3] > 0 && w->limits[3] < 30000) i.ptMaxTrackSize.y = px(w->limits[3]) + b.top + b.bottom;
}

// From a second start of Safari.exe (an address to open), or from a test (what is copied or dropped)
LRESULT received(HWND h, const COPYDATASTRUCT &d) {
    if (background && d.dwData == WM_COPYDATA_DROP) {
        // "c": is copied, in lines like those of a drag
        std::wstring s((wchar_t *)d.lpData, d.cbData / 2);
        if (s[0] != L'c') return drop_test(h, s);
        copy_test(s);
        post(event(WE_CLIPBOARD));
        return TRUE;
    }
    if (d.dwData != WM_COPYDATA_ADDRESS || d.cbData > 65536) return FALSE;
    {
        std::lock_guard g(queue_lock);
        addresses.emplace_back((wchar_t *)d.lpData, d.cbData / 2);
    }
    post(event(WE_OPEN));
    return TRUE;
}

LRESULT CALLBACK procedure(HWND h, UINT m, WPARAM wp, LPARAM lp) {
    Win *w = (Win *)GetWindowLongPtrW(h, GWLP_USERDATA);
    if (!w) return DefWindowProcW(h, m, wp, lp);
    POINT at = {GET_X_LPARAM(lp), GET_Y_LPARAM(lp)}, screen = at;
    if (m >= WM_MOUSEFIRST && m <= WM_MOUSELAST && m != WM_MOUSEWHEEL && m != WM_MOUSEHWHEEL)
        ClientToScreen(h, &screen);
    // A test's window ignores the user
    if (background && (m >= WM_MOUSEFIRST && m <= WM_MOUSELAST || m >= WM_NCMOUSEMOVE && m <= WM_NCXBUTTONDBLCLK ||
                       m >= WM_KEYFIRST && m <= WM_KEYLAST)) {
        INPUT_MESSAGE_SOURCE s{};
        if (GetCurrentInputMessageSource(&s) && s.deviceType != IMDT_UNAVAILABLE) return 0;
        // Windows makes these itself when a window changes under the user's pointer, without a source
        POINT p;
        if (m == WM_MOUSEMOVE && GetCursorPos(&p) && p.x == screen.x && p.y == screen.y) return 0;
    }
    switch (m) {
    case WM_NCCALCSIZE: {
        if (!(w->style & WS_MAC_TITLED)) break; // the first thing at lp is the rectangle, whatever wp says
        RECT &r = *(RECT *)lp, b = borders(w);
        r.left += b.left;
        r.top += b.top;
        r.right -= b.right;
        r.bottom -= b.bottom;
        return 0;
    }
    case WM_NCHITTEST: return hit_test(w, at, DefWindowProcW(h, m, wp, lp));
    case WM_NCACTIVATE: return DefWindowProcW(h, m, wp, -1); // -1: does not draw Windows' own title bar
    case WM_ERASEBKGND: return 1;
    case WM_PAINT: paint(w); return 0;
    case WM_TIMER:
        if (wp > 1) {
            move_strip(w, wp);
            return 0;
        }
        [[fallthrough]];
    case M_SHOW: show(w); return 0;
    case WM_CLOSE: post(event(WE_CLOSE, w)); return 0;
    case WM_WINDOWPOSCHANGING:
        if (w->quiet) ((WINDOWPOS *)lp)->flags |= SWP_NOACTIVATE | SWP_NOZORDER;
        if (w->looping) {
            LRESULT r = DefWindowProcW(h, m, wp, lp);
            step_together(w, *(WINDOWPOS *)lp);
            return r;
        }
        break;
    case WM_WINDOWPOSCHANGED: window_placed(w); return 0;
    case WM_DPICHANGED: scaled(w, LOWORD(wp) / 96.0, *(RECT *)lp); return 0;
    case WM_GETDPISCALEDSIZE: *(SIZE *)lp = size_at(w, wp / 96.0); return TRUE;
    case WM_GETMINMAXINFO: {
        LRESULT r = DefWindowProcW(h, m, wp, lp);
        limits(w, *(MINMAXINFO *)lp);
        return r;
    }
    case WM_ENTERSIZEMOVE:
        w->looping = true;
        w->asked_at = 0;
        w->took = 20000000;
        w->apart = false;
        return 0;
    case WM_SIZING:
        if (!w->sizing) {
            w->sizing = true;
            post(event(WE_SIZING, w, 1));
        }
        break;
    case WM_MOVING:
        if (!w->moving) {
            w->moving = true;
            post(event(WE_MOVING, w, 1));
        }
        break;
    case WM_EXITSIZEMOVE:
        w->looping = false;
        if (w->sizing) post(event(WE_SIZING, w, 0));
        if (w->moving) post(event(WE_MOVING, w, 0));
        w->sizing = w->moving = false;
        buttons = 0;
        return 0;
    case WM_MOUSEACTIVATE:
        if (w->above) return SendMessageW(w->above->h, m, wp, lp);
        if (w->style & WS_MAC_POPUP || background) return MA_NOACTIVATE;
        w->activating = focused != h;
        return MA_ACTIVATE;
    case WM_SETFOCUS:
        if (background) return 0;
        focused = h;
        read_modifiers(w);
        post(event(WE_FOCUS, w, 1));
        return 0;
    case WM_KILLFOCUS:
        if (background) return 0;
        focused = 0;
        if (held) {
            held = 0;
            post(event(WE_FLAGS, w, 0xffff));
        }
        post(event(WE_FOCUS, w, 0));
        return 0;
    case WM_ACTIVATEAPP:
        if (!wp && !background) {
            click_outside(nullptr);
            post(event(WE_INACTIVE));
        }
        return 0;
    case WM_CAPTURECHANGED:
        if (buttons && !dragged_from && !w->looping && (HWND)lp != h) capture_lost(w);
        return 0;
    case WM_NCMOUSEMOVE: watch_strip(w); [[fallthrough]];
    case WM_NCLBUTTONDOWN:
    case WM_NCLBUTTONDBLCLK:
    case WM_NCLBUTTONUP:
        if (mouse_on_frame(w, m, wp, at)) return 0;
        break;
    case WM_NCMOUSELEAVE:
    case WM_MOUSELEAVE:
        w->tracking = false;
        watch_strip(w, true);
        post(event(WE_LEAVE, w));
        return 0;
    case WM_MOUSEMOVE: mouse_moved(w, screen, wp & MK_LBUTTON); return 0;
    // Windows itself does this for the user's clicks
    case WM_LBUTTONDOWN:
        if (background && !(w->style & (WS_MAC_POPUP | WS_MAC_TOOL)) && !w->above) focus(w);
        [[fallthrough]];
    case WM_LBUTTONDBLCLK:
    case WM_LBUTTONUP:
        if (w->pulled_out && m == WM_LBUTTONUP) {
            w->pulled_out = false;
            ReleaseCapture();
            return 0;
        }
        read_modifiers(w);
        mouse_button(w, screen, 0, m != WM_LBUTTONUP);
        return 0;
    case WM_RBUTTONDOWN:
    case WM_RBUTTONDBLCLK:
    case WM_RBUTTONUP:
        read_modifiers(w);
        mouse_button(w, screen, 1, m != WM_RBUTTONUP);
        return 0;
    case WM_MBUTTONDOWN:
    case WM_MBUTTONDBLCLK:
    case WM_MBUTTONUP:
        read_modifiers(w);
        mouse_button(w, screen, 2, m != WM_MBUTTONUP);
        return 0;
    case WM_XBUTTONDOWN:
    case WM_XBUTTONDBLCLK:
    case WM_XBUTTONUP:
        read_modifiers(w);
        mouse_button(w, screen, 2 + HIWORD(wp), m != WM_XBUTTONUP);
        return TRUE;
    case WM_MOUSEWHEEL:
    case WM_MOUSEHWHEEL: wheel(w, at, GET_WHEEL_DELTA_WPARAM(wp), m == WM_MOUSEWHEEL); return 0;
    case WM_SETCURSOR:
        if (LOWORD(lp) == HTCLIENT) {
            SetCursor(cursor);
            return TRUE;
        }
        break;
    case WM_KEYDOWN:
    case WM_KEYUP:
    case WM_SYSKEYDOWN:
    case WM_SYSKEYUP: {
        MSG msg = {h, m, wp, lp, (DWORD)GetMessageTime()};
        if (key(w, msg)) return 0;
        break;
    }
    case WM_CHAR:
    case WM_IME_CHAR: typed(w, (u16)wp); return 0;
    case WM_SYSCHAR: return 0;
    case WM_COPYDATA: return received(h, *(COPYDATASTRUCT *)lp);
    case WM_INPUTLANGCHANGE: post(event(WE_LAYOUT)); break;
    }
    return DefWindowProcW(h, m, wp, lp);
}

LRESULT CALLBACK control_procedure(HWND h, UINT m, WPARAM wp, LPARAM lp) {
    if (m == M_CALL) return call((int)wp, *(win_call *)lp);
    if (m == M_DRAG) {
        drag_out();
        return 0;
    }
    if (m == WM_CLIPBOARDUPDATE) post(event(WE_CLIPBOARD));
    if (m == WM_SETTINGCHANGE && lp && !lstrcmpiW((const wchar_t *)lp, L"ImmersiveColorSet")) {
        static int last = -1;
        int now = dark_look();
        if (now != last) {
            last = now;
            post(event(WE_LOOK));
        }
    }
    if (m == WM_DISPLAYCHANGE || m == WM_SETTINGCHANGE && wp == SPI_SETWORKAREA) {
        read_monitors();
        post(event(WE_SCREENS));
    }
    return DefWindowProcW(h, m, wp, lp);
}

// Maximising a window makes it active too, whatever its style says
LRESULT CALLBACK no_activation(int code, WPARAM wp, LPARAM lp) {
    if (code == HCBT_ACTIVATE) {
        auto i = windows.find((HWND)wp);
        if (background || i != windows.end() && i->second->quiet) return 1;
    }
    return CallNextHookEx(0, code, wp, lp);
}

DWORD WINAPI windows_main(void *ready) {
    // It does little, but pictures and the mouse wait for it
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
    SetWindowsHookExW(WH_CBT, no_activation, 0, GetCurrentThreadId());
    // set: they always show
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    read_monitors();
    cursor = LoadCursorW(0, IDC_ARROW);
    wchar_t v[2];
    background = GetEnvironmentVariableW(L"CIDER_BACKGROUND", v, 2);
    strips_hide = !GetEnvironmentVariableW(L"CIDER_MENU_STRIP", v, 2);
    WNDCLASSEXW c = {sizeof c, 0, procedure, 0, 0, GetModuleHandleW(0), 0, 0, 0, 0, L"cider"};
    RegisterClassExW(&c);
    c.lpfnWndProc = control_procedure;
    c.lpszClassName = L"cider control";
    RegisterClassExW(&c);
    control = CreateWindowExW(WS_EX_TOOLWINDOW, c.lpszClassName, L"", WS_POPUP, 0, 0, 0, 0, 0, 0, c.hInstance, 0);
    if (!private_clipboard()) AddClipboardFormatListener(control);
    SetEvent((HANDLE)ready);
    for (MSG m; GetMessageW(&m, 0, 0, 0) > 0; DispatchMessageW(&m)) {
        if (m.message < WM_KEYFIRST || m.message > WM_KEYLAST || m.wParam == VK_PROCESSKEY || m.wParam == VK_PACKET)
            TranslateMessage(&m);
    }
    return 0;
}

} // namespace ui

u64 window_call(u32 op, u64 arguments) {
    static int fd = -1;
    win_call &c = *(win_call *)arguments;
    if (op == WIN_START) {
        if (fd >= 0) return fd;
        fd = fd_put(signal_file = io_event(), true);
        HANDLE ready = CreateEventW(0, 0, 0, 0);
        CloseHandle(CreateThread(0, 0, windows_main, ready, 0, 0));
        WaitForSingleObject(ready, INFINITE);
        CloseHandle(ready);
        return fd;
    }
    if (op == WIN_EVENTS) {
        std::lock_guard g(queue_lock);
        i64 n = 0;
        for (; n < c.a && !queue.empty(); n++) {
            ((win_event *)c.p)[n] = queue.front();
            queue.pop_front();
        }
        if (queue.empty()) {
            IoLock io;
            signal_file->count = 0;
        }
        return n;
    }
    if (op == WIN_ADDRESS) {
        std::lock_guard g(queue_lock);
        if (addresses.empty()) return 0;
        auto a = addresses.front();
        i64 n = std::min((i64)a.size(), c.a);
        memcpy(c.p, a.data(), n * 2);
        addresses.pop_front();
        return n;
    }
    if (op == WIN_PRESENT) return present(c);
    if (op == WIN_READ) return read_text(*(win_read *)c.p); // on the thread that asks: the windows go on
    // For Safari itself, which has checked who asks; never for the programs that run pages
    if (op == WIN_PASSKEYS || op == WIN_PASSKEY || op == WIN_PASSKEY_END) {
        static bool safari = exe_path.find(".app/Contents/MacOS/Safari") != std::string::npos;
        if (!safari) return 0;
        if (op == WIN_PASSKEYS) return passkeys_able();
        if (op == WIN_PASSKEY_END) {
            passkey_cancel(c.a);
            return 1;
        }
        {
            std::lock_guard g(windows_lock);
            auto i = windows.find((HWND)c.window);
            if (i == windows.end() || !i->second->wanted) return PASSKEY_REFUSED;
        }
        return passkey((HWND)c.window, c.a, *(win_passkey *)c.p, background);
    }
    if (op == WIN_LOCK) { // Windows' own store for programs' secrets (DPAPI), tied to the user's Windows account
        auto &l = *(win_lock *)c.p;
        DATA_BLOB in{(DWORD)l.size, (BYTE *)l.in}, out{};
        if (l.size < 0 || l.size > 1 << 20) return -1;
        if (!(c.a ? CryptProtectData(&in, L"Cider", 0, 0, 0, CRYPTPROTECT_UI_FORBIDDEN, &out)
                  : CryptUnprotectData(&in, 0, 0, 0, 0, CRYPTPROTECT_UI_FORBIDDEN, &out)))
            return -1;
        i64 n = out.cbData <= l.room ? out.cbData : -1;
        if (n >= 0) memcpy(l.out, out.pbData, n);
        SecureZeroMemory(out.pbData, out.cbData);
        LocalFree(out.pbData);
        return n;
    }
    if (op == WIN_DROP) return drop_data(c.b, c.p, c.a);
    if (op == WIN_DROP_ANSWER) {
        drop_answer(c.a, c.b);
        return 1;
    }
    if (op == WIN_DRAG_OUT) return SendMessageW(control, M_CALL, op, (LPARAM)&c);
    if (op == WIN_DARK) return dark_look();
    if (op == WIN_DUE) return picture_due(c.rect.x);
    if (op == WIN_CLOCK) {
        DWM_TIMING_INFO i{};
        i.cbSize = sizeof i;
        if (DwmGetCompositionTimingInfo(0, &i) || !i.qpcRefreshPeriod) return 0;
        LARGE_INTEGER f, q;
        QueryPerformanceFrequency(&f);
        QueryPerformanceCounter(&q);
        ((double *)c.p)[0] = clock_ns(1) / 1e9 - (double)(q.QuadPart - (i64)i.qpcVBlank) / f.QuadPart;
        ((double *)c.p)[1] = i.rateRefresh.uiNumerator ? (double)i.rateRefresh.uiDenominator / i.rateRefresh.uiNumerator
                                                       : (double)i.qpcRefreshPeriod / f.QuadPart;
        return 1;
    }
    if (op >= WIN_SURFACE) return surface(op, c);
    if (op == WIN_KEYS) return call(op, c); // asked at each drawing of a menu; needs no window
    return SendMessageW(control, M_CALL, op, (LPARAM)&c);
}

void note_clicked(i64 id) { post(event(WE_NOTE, nullptr, (int)id)); }
