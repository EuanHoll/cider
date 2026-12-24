// Mac windows as Win32 windows. A thread of its own owns them all and runs their messages; Mac threads hand it work with
// SendMessage and get events from a queue, so neither side waits for the other's event loop. (The thread never calls Mac code.)
#define _WIN32_WINNT 0x0A00
#define UNICODE
#include "host.h"
#include "window.h"
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <thread>
#include <objbase.h>
#include <wincrypt.h>
#include <wincodec.h>
#include <windowsx.h>
#include <math.h>
#pragma comment(lib, "user32")
#pragma comment(lib, "gdi32")
#pragma comment(lib, "dwmapi")
#pragma comment(lib, "shell32")
#pragma comment(lib, "ole32")
#pragma comment(lib, "windowscodecs")
#pragma comment(lib, "crypt32")
#pragma comment(lib, "delayimp")

namespace {
struct Surface { struct Win *window; RECT place{}, clip{}; bool visible = false, opaque = false; int width = 0, height = 0; std::vector<u32> pixels; std::vector<FilmHole> films; };      // pixels: what OpenGL drew last, upside down; films: holes in it
struct Win {
    bool pulled_out = false; POINT pull_from{};       // maximised, and its bar is held
    std::vector<Surface *> surfaces; std::vector<u32> own;                         // from back to front; own: the window's picture without them, when there are any
    HWND h; int style = 0; win_rect frame{}; double scale = 1; RECT px{};          // px: the client area on the screen, which `frame` stands for
    double limits[4]{}, alpha = 1, bar = 0; win_rect buttons[3]{};
    HDC dc = 0; HBITMAP bitmap = 0; u32 *bits = nullptr; int width = 0, height = 0;    // what the window shows
    bool wanted = false, want_focus = false, setting = false, quiet = false, minimized = false, full = false, sizing = false, moving = false, looping = false, tracking = false, activating = false, drops = false;
    Win *strip = nullptr, *above = nullptr; double strip_height = 0, menus = 0;    // the menu strip at the top of this window; above: this is the strip of that window
    int out = 0; bool pulled = false, hot = false;                                              // how far a hidden strip is out, in pixels; the pointer keeps it out
    WINDOWPLACEMENT before{}; HICON icon = 0;
};
struct Monitor { HMONITOR h; RECT px, work; double x, y, scale, hz; u32 id; wchar_t name[64]; };
Lock windows_lock, queue_lock;                          // the pixels and the list; the events
std::map<HWND, Win *> windows; std::map<u64, Surface *> surfaces; std::deque<win_event> queue; std::deque<std::wstring> addresses; FileP signal_file;
std::vector<Monitor> monitors; HWND control = 0; bool background = false, strips_hide = true;     // strips_hide: a menu strip comes out when the pointer rests on the handle at the window's top. background: tests; no window takes the user's focus
HCURSOR cursor = 0; HWND focused = 0, capture = 0; POINT last_move{INT_MIN}; HWND last_window = 0;
u32 held = 0;                                           // modifier keys that are down (their CGEventFlags device bits)
u32 buttons = 0; int clicks = 0, click_button = -1; DWORD click_time = 0; POINT click_at{};
enum { M_CALL = WM_APP, M_SHOW, M_DRAG };
std::string own[CLIP_KINDS]; i64 changes = 1;           // a test's clipboard
HWND dragged_from = 0;                                  // the window whose drag Windows goes on with (drag.cpp)

void post(win_event e) {
    std::lock_guard g(queue_lock);
    auto same = [&](win_event &l) { return l.kind == e.kind && l.window == e.window; };
    if (!queue.empty() && same(queue.back()) && (e.kind == WE_PAINT || e.kind == WE_MOUSE && e.code < 0 && queue.back().code < 0 && queue.back().buttons == e.buttons)) { queue.back() = e; return; }
    if (e.kind == WE_FRAME) for (auto l = queue.rbegin(); l != queue.rend() && l->kind == WE_FRAME; ++l) if (same(*l)) { e.code |= l->code; *l = e; return; }      // a window and its strip move in turns
    queue.push_back(e); IoLock io; signal_file->count = 1; io_ready(*signal_file);
}
u32 flags() {                                           // CGEventFlags, with the device bits
    u32 f = held | 0x100; if (held & 0x6) f |= 0x20000; if (held & 0x2001) f |= 0x40000; if (held & 0x60) f |= 0x80000; if (held & 0x18) f |= 0x100000;
    return f | (GetKeyState(VK_CAPITAL) & 1 ? 0x10000 : 0);
}
win_event event(u32 kind, Win *w = nullptr, int code = 0) { win_event e{}; e.kind = kind; e.code = code; e.flags = flags(); e.buttons = buttons; if (w) { e.window = (u64)w->h; e.rect = w->frame; } return e; }

// ---- monitors: points and pixels ----
void read_monitors() {
    std::vector<Monitor> found, placed;
    EnumDisplayMonitors(0, 0, [](HMONITOR h, HDC, RECT *, LPARAM p) -> BOOL {
        MONITORINFOEXW i; i.cbSize = sizeof i; if (!GetMonitorInfoW(h, &i)) return TRUE;
        Monitor m{h, i.rcMonitor, i.rcWork, 0, 0, 1, 0, 0, {}};
        HMODULE shcore = LoadLibraryW(L"shcore.dll"); UINT x = 96, y = 96;
        if (auto f = (HRESULT(WINAPI *)(HMONITOR, int, UINT *, UINT *))GetProcAddress(shcore, "GetDpiForMonitor")) f(h, 0, &x, &y);
        m.scale = x / 96.0; m.id = wcstoul(i.szDevice + wcscspn(i.szDevice, L"0123456789"), 0, 10);
        DEVMODEW mode{}; mode.dmSize = sizeof mode; if (EnumDisplaySettingsW(i.szDevice, ENUM_CURRENT_SETTINGS, &mode)) m.hz = mode.dmDisplayFrequency;
        DISPLAY_DEVICEW d{sizeof d}; if (EnumDisplayDevicesW(i.szDevice, 0, &d, 0)) wcsncpy(m.name, d.DeviceString, 63);
        auto &v = *(std::vector<Monitor> *)p; v.insert(i.dwFlags & MONITORINFOF_PRIMARY ? v.begin() : v.end(), m); return TRUE;
    }, (LPARAM)&found);
    wchar_t test[16]; if (GetEnvironmentVariableW(L"CIDER_SCALE", test, 16)) for (auto &m : found) m.scale = _wtof(test);       // for tests on a computer with ordinary monitors
    // The main one is at 0, 0. The others keep their place next to a neighbour, whose scale says how far along its edge they are.
    while (!found.empty()) {
        size_t pick = 0; bool ok = placed.empty();
        for (size_t i = 0; !ok && i < found.size(); i++) for (auto &q : placed) {
            auto &m = found[i]; RECT a = m.px, b = q.px; double w = (a.right - a.left) / m.scale, h = (a.bottom - a.top) / m.scale;
            bool beside = a.top < b.bottom && b.top < a.bottom, over = a.left < b.right && b.left < a.right;
            if (beside && (a.left == b.right || a.right == b.left)) { m.x = a.left == b.right ? q.x + (b.right - b.left) / q.scale : q.x - w; m.y = q.y + (a.top - b.top) / q.scale; ok = true; }
            else if (over && (a.top == b.bottom || a.bottom == b.top)) { m.y = a.top == b.bottom ? q.y + (b.bottom - b.top) / q.scale : q.y - h; m.x = q.x + (a.left - b.left) / q.scale; ok = true; }
            if (ok) { pick = i; break; }
        }
        if (!ok) { auto &m = found[0]; m.x = m.px.left / placed[0].scale; m.y = m.px.top / placed[0].scale; }     // it only touches a corner
        placed.push_back(found[pick]); found.erase(found.begin() + pick);
    }
    monitors = placed;
}
const Monitor &monitor(HMONITOR h) { for (auto &m : monitors) if (m.h == h) return m; return monitors[0]; }
win_rect to_points(const Monitor &m, RECT r) { return {m.x + (r.left - m.px.left) / m.scale, m.y + (r.top - m.px.top) / m.scale, (r.right - r.left) / m.scale, (r.bottom - r.top) / m.scale}; }
win_rect to_points(POINT p) { return to_points(monitor(MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST)), {p.x, p.y, p.x, p.y}); }
const Monitor &monitor_of(win_rect r) {                 // the one that shows most of it, or the nearest
    const Monitor *best = &monitors[0]; double most = -1e30;
    for (auto &m : monitors) {
        double mw = (m.px.right - m.px.left) / m.scale, mh = (m.px.bottom - m.px.top) / m.scale;
        double w = std::min(r.x + r.w, m.x + mw) - std::max(r.x, m.x), h = std::min(r.y + r.h, m.y + mh) - std::max(r.y, m.y), v = w > 0 && h > 0 ? w * h : std::min(w, 0.0) + std::min(h, 0.0);
        if (v > most) most = v, best = &m;
    }
    return *best;
}
POINT to_pixels(double x, double y) { auto &m = monitor_of({x, y, .01, .01}); return {m.px.left + lround((x - m.x) * m.scale), m.px.top + lround((y - m.y) * m.scale)}; }

// ---- frames ----
// A titled window keeps Windows' own frame at its sides and bottom: it is invisible and there for resizing, outside of what the
// Mac calls the window. Only the title bar goes: the client area starts at the very top, and the Mac side draws there.
RECT borders(Win *w) {                                  // how far the window reaches beyond its client area (all positive)
    RECT r{}; LONG s = GetWindowLongW(w->h, GWL_STYLE); if (!(s & WS_CAPTION) || w->full) return r;
    AdjustWindowRectExForDpi(&r, s, 0, 0, (UINT)lround(w->scale * 96)); return {-r.left, IsZoomed(w->h) ? -r.left : 0, r.right, r.bottom};
}
int strip_height(const Win *w) { return w->strip ? lround(w->strip_height * w->scale) : 0; }                   // in pixels
int strip(const Win *w) { return strips_hide ? w->out : w->full ? 0 : strip_height(w); }                       // how much of it shows, and so how far down the Mac's window is drawn
RECT around(Win *w) { RECT r = borders(w); if (!strips_hide) r.top += strip(w); return r; }                    // how far it reaches beyond what the Mac calls the window
RECT client_on_screen(Win *w) { RECT r; GetClientRect(w->h, &r); MapWindowPoints(w->h, 0, (POINT *)&r, 2); if (!strips_hide) r.top = std::min(r.top + strip(w), r.bottom - 1); return r; }       // without its strip
POINT inside(Win *w, POINT screen) { ScreenToClient(w->h, &screen); screen.y -= strip(w); return screen; }
void read_frame(Win *w);
void place_strip(Win *w) {                              // it follows its window
    Win *s = w->strip; if (!s) return;
    if (int high = strip_height(w); high && (strips_hide || !w->full)) {
        RECT r; GetClientRect(w->h, &r); if (s->scale != w->scale) { auto e = event(WE_SCALE, s); e.dx = s->scale; s->scale = w->scale; post(e); }
        SetWindowPos(s->h, 0, 0, strip(w) - high, r.right, high, SWP_NOZORDER | SWP_NOACTIVATE | (s->wanted ? SWP_SHOWWINDOW : 0)); read_frame(s);
    } else ShowWindow(s->h, SW_HIDE);
}
void read_frame(Win *w) {                               // after Windows moved or resized it
    if (IsIconic(w->h)) return;
    RECT r = client_on_screen(w); if (EqualRect(&r, &w->px)) return;        // the Mac side's fractions stay
    win_rect f = to_points(monitor(MonitorFromWindow(w->h, MONITOR_DEFAULTTONEAREST)), r); f.w = (r.right - r.left) / w->scale; f.h = (r.bottom - r.top) / w->scale;
    bool size = r.right - r.left != w->px.right - w->px.left || r.bottom - r.top != w->px.bottom - w->px.top;
    if (!size) f.w = w->frame.w, f.h = w->frame.h;
    w->px = r; w->frame = f; if (!w->setting) post(event(WE_FRAME, w, size));
    place_strip(w);
}
bool fills(win_rect f) {                                // all of a monitor but the taskbar's part
    auto &m = monitor_of(f); win_rect work = to_points(m, m.work); auto near_ = [](double a, double b) { return fabs(a - b) < 1; };
    return near_(f.x, work.x) && near_(f.y, work.y) && near_(f.w, work.w) && near_(f.h, work.h);
}
void set_frame(Win *w, win_rect f) {
    if (w->above) return;
    auto &m = monitor_of(f); w->setting = true; w->frame = f; bool fill = fills(f);
    if (!w->full && !IsZoomed(w->h) == fill && IsWindowVisible(w->h) && (w->style & WS_MAC_RESIZE)) {
        // The Mac's zoomed frame is Windows' maximised window: snapping, restoring and the taskbar then work as for other programs.
        w->quiet = GetForegroundWindow() != w->h; ShowWindow(w->h, fill ? SW_MAXIMIZE : SW_SHOWNOACTIVATE); w->quiet = false;
    }
    if (!fill || !IsZoomed(w->h)) for (int i = 0; i < 2; i++) {     // twice if that changes the scale, and so the borders
        POINT p = {m.px.left + lround((f.x - m.x) * m.scale), m.px.top + lround((f.y - m.y) * m.scale)};
        RECT r = {p.x, p.y, p.x + std::max(1l, lround(f.w * m.scale)), p.y + std::max(1l, lround(f.h * m.scale))}, b = around(w); double was = w->scale;
        if (int over = m.work.top - (r.top - b.top); w->strip && !strips_hide && over > 0) OffsetRect(&r, 0, over);      // the strip stays on the screen
        w->px = r;
        SetWindowPos(w->h, 0, r.left - b.left, r.top - b.top, r.right - r.left + b.left + b.right, r.bottom - r.top + b.top + b.bottom, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
        if (w->scale == was) break;
    }
    w->setting = false; read_frame(w);
}
void set_style(Win *w, int s) {
    if (w->above) { w->style = s; return; }
    win_rect frame = w->frame; bool setting = w->setting; w->setting = true;       // the client area moves until its frame is set again
    w->style = s; LONG st = WS_CLIPCHILDREN | WS_CLIPSIBLINGS, ex = 0;
    if ((s & WS_MAC_TITLED) && !w->full) st |= WS_CAPTION | WS_SYSMENU | (s & WS_MAC_MINIMIZE ? WS_MINIMIZEBOX : 0) | (s & WS_MAC_RESIZE ? WS_THICKFRAME | WS_MAXIMIZEBOX : 0); else st |= WS_POPUP;
    if (s & WS_MAC_POPUP || background) ex |= WS_EX_NOACTIVATE; if (s & (WS_MAC_POPUP | WS_MAC_TOOL)) ex |= WS_EX_TOOLWINDOW; else ex |= WS_EX_APPWINDOW;
    if (s & WS_MAC_CLICK_THROUGH) ex |= WS_EX_TRANSPARENT | WS_EX_LAYERED; if (w->alpha < 1) ex |= WS_EX_LAYERED;
    LONG now = GetWindowLongW(w->h, GWL_STYLE), now_ex = GetWindowLongW(w->h, GWL_EXSTYLE);
    st |= now & (WS_VISIBLE | WS_MINIMIZE | WS_MAXIMIZE); ex |= now_ex & WS_EX_TOPMOST;
    if (st != now) SetWindowLongW(w->h, GWL_STYLE, st);
    if ((ex ^ now_ex) & ~WS_EX_WINDOWEDGE) SetWindowLongW(w->h, GWL_EXSTYLE, ex);
    if (ex & WS_EX_LAYERED) SetLayeredWindowAttributes(w->h, 0, (BYTE)lround(w->alpha * 255), LWA_ALPHA);
    bool top = s & WS_MAC_TOPMOST && !background; if (top != !!(now_ex & WS_EX_TOPMOST)) SetWindowPos(w->h, top ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    int round = w->full ? DWMWCP_DONOTROUND : s & (WS_MAC_TITLED | WS_MAC_ROUND) ? DWMWCP_ROUND : s & WS_MAC_SMALL_ROUND ? DWMWCP_ROUNDSMALL : DWMWCP_DONOTROUND;     // rounded windows also get Windows' shadow
    DwmSetWindowAttribute(w->h, DWMWA_WINDOW_CORNER_PREFERENCE, &round, sizeof round);
    MARGINS edge = {0, 0, s & WS_MAC_TITLED && !w->full ? 1 : 0, 0}; DwmExtendFrameIntoClientArea(w->h, &edge);      // keeps the frame's line and shadow at the top
    HRGN none = CreateRectRgn(0, 0, -1, -1); DWM_BLURBEHIND blur = {DWM_BB_ENABLE | DWM_BB_BLURREGION, !!(s & WS_MAC_ALPHA), none, 0};
    DwmEnableBlurBehindWindow(w->h, &blur); DeleteObject(none);     // blurs nothing, but makes Windows respect the pixels' alpha
    if (st != now) { SetWindowPos(w->h, 0, 0, 0, 0, 0, SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE); if (!w->full && !IsZoomed(w->h)) set_frame(w, frame); }
    w->setting = setting;
}
// Tests stay behind the user's windows, but among each other their windows are in the order that the user would see.
HWND front_of_ours(HWND but) { for (HWND n = GetTopWindow(0); n; n = GetWindow(n, GW_HWNDNEXT)) if (auto i = windows.find(n); n != but && i != windows.end() && IsWindowVisible(n) && !(i->second->style & WS_MAC_TOPMOST)) return n; return 0; }
void to_front(HWND h, UINT more = 0) {
    const UINT f = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | more; if (HWND top = front_of_ours(h); !top) SetWindowPos(h, HWND_BOTTOM, 0, 0, 0, 0, f);
    else if (HWND above = GetWindow(top, GW_HWNDPREV); above != h) SetWindowPos(h, above ? above : HWND_TOP, 0, 0, 0, 0, f);
}
void focus(Win *w) {
    if (background) { to_front(w->h); if (focused == w->h) return; HWND old = focused; focused = w->h; if (windows.count(old)) post(event(WE_FOCUS, windows[old], 0)); post(event(WE_FOCUS, w, 1)); return; }
    if (IsIconic(w->h)) ShowWindow(w->h, SW_RESTORE);
    static bool had; if (SetForegroundWindow(w->h) || GetForegroundWindow() == w->h) had = true; SetFocus(w->h);
    if (!had) {                                         // the first window, and Windows keeps the keyboard where it is: the window is at least seen, not under another program's
        had = true; for (HWND z : {HWND_TOPMOST, HWND_NOTOPMOST}) SetWindowPos(w->h, z, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
}
void show(Win *w) {                                     // once there is something to see
    KillTimer(w->h, 1); if (!w->wanted) return;
    if (!IsWindowVisible(w->h)) {
        if (win_rect f = w->frame; !w->full && w->style & WS_MAC_RESIZE && w->style & WS_MAC_TITLED && !w->above && fills(f)) {      // it was maximised when the program ended: so again, with a smaller size to go back to
            win_rect less = {0, 0, std::min(1200.0, f.w * .8), std::min(900.0, f.h * .8)}; less.x = f.x + (f.w - less.w) / 2; less.y = f.y + (f.h - less.h) / 2; w->setting = true; set_frame(w, less); w->setting = true;
            w->quiet = true; ShowWindow(w->h, SW_MAXIMIZE); w->quiet = false; w->setting = false; read_frame(w);
        } else ShowWindow(w->h, SW_SHOWNA);
        if (background && (w->style & WS_MAC_TOPMOST || !front_of_ours(w->h))) to_front(w->h);
    }
    if (w->want_focus) { w->want_focus = false; focus(w); }
}
// A hidden strip leaves a small handle in the middle of the window's top. Resting there pulls it out, which moves the window's picture down, as a
// Mac does in full screen. The rest of the top is for moving the window.
POINT pointer() { POINT p = last_move; if (!background) GetCursorPos(&p); return p; }
RECT handle(Win *w) { RECT r; GetClientRect(w->h, &r); LONG c = r.right / 2, half = lround(60 * w->scale); return {c - half, 0, c + half, lround(8 * w->scale)}; }
bool has_handle(Win *w) { return strips_hide && w->strip && !w->out; }
bool on_handle(Win *w, POINT p) { RECT r = handle(w); return p.x >= r.left && p.x < r.right && p.y >= -2 && p.y < r.bottom; }
bool at_strip(Win *w) {
    POINT p = pointer(); ScreenToClient(w->h, &p); if (!w->pulled) return on_handle(w, p);
    RECT r; GetClientRect(w->h, &r); return p.x >= 0 && p.x < r.right && p.y >= -2 && p.y < strip_height(w) + lround(8 * w->scale);
}
void paint_handle(Win *w, HDC dc) {                     // onto the window's own picture, darker under the pointer
    RECT r = handle(w); int W = r.right - r.left, H = r.bottom; if (r.left < 0 || r.right > w->width || H > w->height) return;
    std::vector<u32> px(W * H); double k = w->scale, half = (w->hot ? 26 : 18) * k, radius = 1.75 * k, y0 = 3.75 * k;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        u32 c = w->bits[(size_t)y * w->width + r.left + x]; double d = hypot(std::max(0.0, fabs(x + .5 - W / 2.0) - half), y + .5 - y0) - radius, a = std::clamp(.5 - d, 0.0, 1.0) * (w->hot ? .6 : .3);
        u32 ink = (c >> 8 & 255) > 110 ? 0 : 255, o = 0; for (int i = 0; i < 24; i += 8) o |= (u32)lround((c >> i & 255) * (1 - a) + ink * a) << i; px[y * W + x] = o;
    }
    BITMAPINFOHEADER head = {sizeof head, W, -H, 1, 32}; SetDIBitsToDevice(dc, r.left, 0, W, H, 0, 0, 0, H, px.data(), (BITMAPINFO *)&head, DIB_RGB_COLORS); ExcludeClipRect(dc, r.left, 0, r.right, H);
}
bool menu_open() { for (auto &[h, w] : windows) if ((w->style & WS_MAC_MENU) && IsWindowVisible(h)) return true; return false; }
void watch_strip(Win *w, bool left = false) {
    bool hot = !left && has_handle(w) && !buttons && !w->looping && at_strip(w); if (hot == w->hot) return;
    w->hot = hot; RECT r = handle(w); InvalidateRect(w->h, &r, FALSE); if (hot) SetTimer(w->h, 3, 200, 0);
}
void move_strip(Win *w, UINT_PTR timer) {
    if (timer == 3) {                                   // was it a rest or a passage? later: is the pointer still there?
        bool stay = w->strip && !w->looping && (at_strip(w) || w->pulled && (buttons || menu_open()));
        if (stay == w->pulled) { if (!stay) KillTimer(w->h, 3); return; }
        w->pulled = stay; w->hot = false; SetTimer(w->h, 2, 10, 0); if (stay) SetTimer(w->h, 3, 300, 0); else KillTimer(w->h, 3); return;
    }
    int high = strip_height(w), step = std::max(1, high / 6), to = w->pulled ? high : 0;
    w->out = w->out < to ? std::min(to, w->out + step) : std::max(to, w->out - step); if (w->out == to) KillTimer(w->h, 2);
    place_strip(w); RedrawWindow(w->h, 0, 0, RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN);
}
void set_strip(Win *w, Win *s) {
    w->out = 0; w->pulled = false;
    if (Win *old = w->strip; old && old != s) { w->strip = old->above = nullptr; ShowWindow(old->h, SW_HIDE); SetParent(old->h, 0); }
    if (s && !s->above) { SetWindowLongW(s->h, GWL_STYLE, WS_CHILD | WS_CLIPSIBLINGS); SetWindowLongW(s->h, GWL_EXSTYLE, 0); SetParent(s->h, w->h); s->above = w; }
    w->strip = s; if (!IsZoomed(w->h) && !w->full) set_frame(w, w->frame); w->px = {}; read_frame(w); InvalidateRect(w->h, 0, FALSE);
}
void set_full(Win *w, bool on) {
    if (w->full == on) return;
    if (on) { w->before.length = sizeof w->before; GetWindowPlacement(w->h, &w->before); }
    w->full = on; set_style(w, w->style);
    if (on) { RECT r = monitor(MonitorFromWindow(w->h, MONITOR_DEFAULTTONEAREST)).px; SetWindowPos(w->h, 0, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED); }
    else SetWindowPlacement(w->h, &w->before);
    read_frame(w); post(event(WE_FULLSCREEN, w, on));
}
// A maximised window that is pulled by its bar gets its size back under the pointer, at the same part of its width, and goes on from there.
void pull_out(Win *w, POINT at) {
    w->pulled_out = false; ReleaseCapture(); RECT z, n; GetWindowRect(w->h, &z); WINDOWPLACEMENT p{sizeof p}; GetWindowPlacement(w->h, &p); n = p.rcNormalPosition; LONG wide = n.right - n.left, high = n.bottom - n.top;
    LONG left = at.x - (LONG)((i64)(at.x - z.left) * wide / std::max(1l, z.right - z.left)), top = at.y - std::min(at.y - client_on_screen(w).top, high - 1);
    p.showCmd = SW_SHOWNOACTIVATE; p.rcNormalPosition = {left, top, left + wide, top + high}; w->quiet = GetForegroundWindow() != w->h; SetWindowPlacement(w->h, &p); w->quiet = false;
    SetWindowPos(w->h, 0, left, top, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);      // the placement does not count the taskbar's part
    w->looping = true; PostMessageW(w->h, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0);
}

// ---- the mouse ----
void mouse(Win *w, POINT screen, int button, int count) {
    POINT p = inside(w, screen); auto e = event(WE_MOUSE, w, button); e.count = count; e.rect = to_points(screen); e.wx = p.x / w->scale; e.wy = p.y / w->scale;
    if (button >= 0 && count) e.first = w->activating, w->activating = false;
    post(e);
}
void mouse_button(Win *w, POINT at, int button, bool down) {
    if (down) {
        DWORD now = GetMessageTime(); bool again = button == click_button && now - click_time <= GetDoubleClickTime() && abs(at.x - click_at.x) <= GetSystemMetrics(SM_CXDOUBLECLK) && abs(at.y - click_at.y) <= GetSystemMetrics(SM_CYDOUBLECLK);
        clicks = again ? clicks + 1 : 1; click_button = button; click_time = now; click_at = at;
        if (!buttons) SetCapture(w->h); buttons |= 1 << button;
    } else { if (!(buttons & 1 << button)) return; buttons &= ~(1 << button); if (!buttons && GetCapture() == w->h) ReleaseCapture(); }
    mouse(w, at, button, down ? clicks : 0);
}
void click_outside(Win *except) {                       // a press the Mac side cannot see ends its open menus
    for (auto &[h, w] : windows) if (w != except && (w->style & WS_MAC_MENU) && IsWindowVisible(h)) { POINT p; GetCursorPos(&p); auto e = [&](int n) { mouse(w, p, 0, n); }; e(1); e(0); return; }
}
LRESULT hit_test(Win *w, POINT screen, LRESULT def) {
    if (w->above) { POINT c = inside(w, screen); return c.x < w->menus * w->scale && c.x > 8 && c.y > 3 ? HTCLIENT : HTTRANSPARENT; }       // what is no menu belongs to its window
    if (def != HTCLIENT || !(w->style & WS_MAC_TITLED) || w->full) return def;
    POINT c = inside(w, screen); double x = c.x / w->scale, y = c.y / w->scale; RECT r; GetClientRect(w->h, &r); double width = r.right / w->scale;
    auto in = [&](win_rect &b) { return b.w > 0 && x >= b.x && x < b.x + b.w && y >= b.y && y < b.y + b.h; };
    if (in(w->buttons[2]) && (w->style & WS_MAC_RESIZE)) return HTMAXBUTTON;     // Windows shows its snap layouts there
    if (in(w->buttons[0]) || in(w->buttons[1])) return HTCLIENT;
    if (has_handle(w) && on_handle(w, c)) return HTCAPTION;
    if ((w->style & WS_MAC_RESIZE) && !IsZoomed(w->h) && y + strip(w) / w->scale < 4) return x < 8 ? HTTOPLEFT : x > width - 8 ? HTTOPRIGHT : HTTOP;
    return y < w->bar ? HTCAPTION : HTCLIENT;
}

// ---- the keyboard ----
// Windows' Ctrl is the Mac's Command, Alt is Option and the Windows key is Control, so shortcuts are where Windows' users expect
// them. Ctrl+Tab stays Control+Tab.
const u8 mac_keys[0x59] = {0xff, 0x35, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1a, 0x1c, 0x19, 0x1d, 0x1b, 0x18, 0x33, 0x30, 0x0c, 0x0d, 0x0e, 0x0f, 0x11, 0x10, 0x20, 0x22, 0x1f, 0x23, 0x21, 0x1e, 0x24, 0x37, 0x00, 0x01,
    0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x29, 0x27, 0x32, 0x38, 0x2a, 0x06, 0x07, 0x08, 0x09, 0x0b, 0x2d, 0x2e, 0x2b, 0x2f, 0x2c, 0x3c, 0x43, 0x3a, 0x31, 0x39, 0x7a, 0x78, 0x63, 0x76, 0x60,
    0x61, 0x62, 0x64, 0x65, 0x6d, 0x47, 0x6b, 0x59, 0x5b, 0x5c, 0x4e, 0x56, 0x57, 0x58, 0x45, 0x53, 0x54, 0x55, 0x52, 0x41, 0xff, 0xff, 0x0a, 0x67, 0x6f};      // by scan code
int mac_key(u32 scan, bool extended) {
    if (!extended) return scan < sizeof mac_keys && mac_keys[scan] != 0xff ? mac_keys[scan] : -1;
    switch (scan) {
    case 0x1c: return 0x4c; case 0x1d: return 0x36; case 0x35: return 0x4b; case 0x37: return 0x69; case 0x38: return 0x3d; case 0x45: return 0x47; case 0x47: return 0x73; case 0x48: return 0x7e; case 0x49: return 0x74;
    case 0x4b: return 0x7b; case 0x4d: return 0x7c; case 0x4f: return 0x77; case 0x50: return 0x7d; case 0x51: return 0x79; case 0x52: return 0x72; case 0x53: return 0x75; case 0x5b: return 0x3b; case 0x5c: return 0x3e; case 0x5d: return 0x6e;
    }
    return -1;
}
u32 modifier_bit(int key) { switch (key) { case 0x38: return 2; case 0x3c: return 4; case 0x37: return 8; case 0x36: return 0x10; case 0x3a: return 0x20; case 0x3d: return 0x40; case 0x3b: return 1; case 0x3e: return 0x2000; } return 0; }
void read_modifiers(Win *w) {                           // the real keys, after events that this thread did not see
    INPUT_MESSAGE_SOURCE s{}; if (background || !GetCurrentInputMessageSource(&s) || s.deviceType == IMDT_UNAVAILABLE) return;    // a test's own messages count
    auto down = [](int vk) { return (GetKeyState(vk) & 0x8000) != 0; };
    u32 now = down(VK_LSHIFT) * 2 | down(VK_RSHIFT) * 4 | down(VK_LMENU) * 0x20 | down(VK_RMENU) * 0x40 | down(VK_LWIN) * 1 | down(VK_RWIN) * 0x2000 | (down(VK_LCONTROL) && !down(VK_RMENU)) * 8 | down(VK_RCONTROL) * 0x10;
    if (now != held) { held = now; post(event(WE_FLAGS, w, 0xffff)); }
}
u16 function_character(int key) {
    static const std::map<int, u16> c = {{0x7e, 0xf700}, {0x7d, 0xf701}, {0x7b, 0xf702}, {0x7c, 0xf703}, {0x7a, 0xf704}, {0x78, 0xf705}, {0x63, 0xf706}, {0x76, 0xf707}, {0x60, 0xf708}, {0x61, 0xf709}, {0x62, 0xf70a}, {0x64, 0xf70b}, {0x65, 0xf70c},
        {0x6d, 0xf70d}, {0x67, 0xf70e}, {0x6f, 0xf70f}, {0x69, 0xf710}, {0x6b, 0xf711}, {0x72, 0xf746}, {0x75, 0xf728}, {0x73, 0xf729}, {0x77, 0xf72b}, {0x74, 0xf72c}, {0x79, 0xf72d}, {0x33, 0x7f}, {0x35, 0x1b}, {0x24, 0x0d}, {0x4c, 3}, {0x30, 9}};
    auto i = c.find(key); return i == c.end() ? 0 : i->second;
}
bool key(Win *w, MSG &m) {                              // false: Windows' business
    u32 scan = m.lParam >> 16 & 0xff; bool extended = m.lParam >> 24 & 1, down = m.message == WM_KEYDOWN || m.message == WM_SYSKEYDOWN, again = down && m.lParam >> 30 & 1; int vk = (int)m.wParam;
    if (vk == VK_PROCESSKEY || vk == VK_PACKET) return false;
    if (!scan) { u32 s = MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX); scan = s & 0xff; extended = s >> 8 == 0xe0; }
    int code = mac_key(scan, extended); if (code < 0) return false;
    if (vk == VK_CONTROL && !extended) {                // AltGr arrives as Ctrl and Alt: that Ctrl is not a Command
        MSG next; if (PeekMessageW(&next, 0, WM_KEYFIRST, WM_KEYLAST, PM_NOREMOVE) && next.wParam == VK_MENU && next.lParam >> 24 & 1 && next.time == m.time) return true;
        if (!down && !(held & 8)) return true;
    }
    if (u32 bit = modifier_bit(code)) { u32 old = held; held = down ? held | bit : held & ~bit; if (old != held) post(event(WE_FLAGS, w, code)); return vk != VK_MENU || down; }
    if (code == 0x39) { if (down && !again) post(event(WE_FLAGS, w, code)); return true; }
    read_modifiers(w);
    if (vk == VK_F4 && (held & 0x60) || vk == VK_SPACE && (held & 0x60) && !(held & 0x18)) return false;      // Alt+F4, Alt+Space
    auto e = event(WE_KEY, w, code); e.count = down ? 1 + again : 0; e.rect = {}; POINT p; GetCursorPos(&p); if (!background) e.rect = to_points(p);
    if (vk == VK_TAB && (held & 0x18)) e.flags = e.flags & ~0x100018 | 0x40001;
    // Windows' keys for words, for the ends of a text and for the tabs: on a Mac Option goes by words, Command by lines, and Command up and down goes to the ends.
    if (held & 0x18 && !(held & 0x60)) switch (vk) {
    case VK_BACK: if (held & 6) break; [[fallthrough]];
    case VK_LEFT: case VK_RIGHT: case VK_DELETE: e.flags = e.flags & ~0x100018 | 0x80020; break;
    case VK_HOME: e.code = code = 0x7e; break;
    case VK_END: e.code = code = 0x7d; break;
    case VK_PRIOR: case VK_NEXT: e.code = code = 0x30; e.flags = e.flags & ~0x120018 & ~6 | 0x40001 | (vk == VK_PRIOR ? 0x20002 : 0); break;
    }
    if ((vk == VK_LEFT || vk == VK_RIGHT) && held & 0x60 && !(held & 0x1e)) { if (down && !again) for (int n = 1; n >= 0; n--) mouse(w, pointer(), vk == VK_LEFT ? 3 : 4, n); return true; }     // back and forward, like the mouse's own buttons for it
    if (u16 c = function_character(code)) e.text[0] = e.plain[0] = code == 0x30 && (held & 6 || vk == VK_PRIOR) ? 0x19 : c;
    else {
        bool altgr = held & 0x40; BYTE state[256]{}; HKL layout = GetKeyboardLayout(0); wchar_t text[16]{};
        if (held & 6) state[VK_SHIFT] = 0x80;
        ToUnicodeEx(vk, scan, state, (wchar_t *)e.plain, 4, 4, layout);          // 4: leaves dead keys alone
        state[VK_CAPITAL] = GetKeyState(VK_CAPITAL) & 1; state[VK_NUMLOCK] = 1; if (altgr) state[VK_CONTROL] = state[VK_MENU] = 0x80;
        if (!down) memcpy(e.text, e.plain, sizeof e.plain);
        else { int n = ToUnicodeEx(vk, scan, state, text, 16, 0, layout); if (n < 0) return true; memcpy(e.text, text, std::min(n, 15) * 2); }      // < 0: a dead key, part of the next one
    }
    post(e); return true;
}

// ---- messages ----
// While the user pulls an edge the window follows the mouse at each refresh, whatever Safari does: its next picture may take a tenth of a second. Until
// then the last one stays at the top left, and what is new beside it gets the colour that most of its edge has. A step comes right after a refresh, so
// that Windows never shows the new size without its picture.
void wait_for_refresh() {
    DWM_TIMING_INFO i{}; i.cbSize = sizeof i; if (DwmGetCompositionTimingInfo(0, &i) || !i.qpcRefreshPeriod) return; LARGE_INTEGER f, q, t; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&q);
    i64 since = (q.QuadPart - (i64)i.qpcVBlank) % (i64)i.qpcRefreshPeriod; if (since < 0) since += i.qpcRefreshPeriod;
    static HANDLE timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS); t.QuadPart = -(((i64)i.qpcRefreshPeriod - since) * 10000000 / f.QuadPart + 2000); SetWaitableTimer(timer, &t, 0, 0, 0, FALSE);
    while (MsgWaitForMultipleObjectsEx(1, &timer, 50, QS_SENDMESSAGE, 0) == WAIT_OBJECT_0 + 1) { MSG m; PeekMessageW(&m, 0, 0, 0, PM_NOREMOVE | PM_QS_SENDMESSAGE); }        // the Mac side's calls are answered meanwhile
}
u32 most(const u32 *p, size_t step, int n) {            // the colour that most of these have, if any has
    u32 c = n > 0 ? *p : 0; for (int i = 0, k = 0; i < n; i++, p += step) if (*p == c) k++; else if (!k) c = *p, k = 1; else k--; return c;
}
void fill(HDC dc, RECT r, u32 c) { if (IsRectEmpty(&r)) return; HBRUSH b = CreateSolidBrush(RGB(c >> 16 & 255, c >> 8 & 255, c & 255)); FillRect(dc, &r, b); DeleteObject(b); }
std::atomic<u64> showing; std::atomic<i64> cost = 1000000;      // when the surface that is about to be painted came; how long that takes
void paint(Win *w) {
    PAINTSTRUCT ps; HDC dc = BeginPaint(w->h, &ps); RECT r; GetClientRect(w->h, &r); std::lock_guard g(windows_lock); SetViewportOrgEx(dc, 0, strip(w), 0); r.bottom -= strip(w);
    if (w->bits) {
        if (has_handle(w)) paint_handle(w, dc);
        BitBlt(dc, 0, 0, w->width, w->height, w->dc, 0, 0, SRCCOPY); GdiFlush(); if (u64 t = showing.exchange(0)) cost = cost + (std::min<i64>(clock_ns(1) - t, 5000000) - cost) / 8; 
        if (int s[6] = {(int)r.right, (int)r.bottom, w->width, w->height}; true) { for (Surface *f : w->surfaces) if (f->visible && f->width * f->height > s[4] * s[5]) s[4] = f->width, s[5] = f->height; profile_film((u64)w->h, w->bits, w->width, w->height, s); }
        if (int bar = std::min((int)lround(w->bar * w->scale), w->height); r.right > w->width) {       // not drawn at this size yet
            if (bar) StretchBlt(dc, w->width, 0, r.right - w->width, bar, w->dc, w->width - 1, 0, 1, bar, SRCCOPY);
            fill(dc, {w->width, bar, r.right, w->height}, most(w->bits + (size_t)bar * w->width + w->width - 1, w->width, w->height - bar));
        }
        if (r.bottom > w->height) fill(dc, {0, w->height, r.right, r.bottom}, most(w->bits + (size_t)(w->height - 1) * w->width, 1, w->width));
        std::vector<FilmHole> holes; for (Surface *f : w->surfaces) if (f->visible) for (FilmHole x : f->films) { OffsetRect(&x.place, f->place.left, f->place.top); OffsetRect(&x.clip, f->place.left, f->place.top); IntersectRect(&x.clip, &x.clip, &f->clip); holes.push_back(x); }
        RECT changed = ps.rcPaint; OffsetRect(&changed, 0, -strip(w)); film_paint(w->h, holes, w->bits, w->width, w->height, changed, strip(w));
    }
    EndPaint(w->h, &ps);
}
LRESULT CALLBACK procedure(HWND h, UINT m, WPARAM wp, LPARAM lp) {
    Win *w = (Win *)GetWindowLongPtrW(h, GWLP_USERDATA); if (!w) return DefWindowProcW(h, m, wp, lp);
    POINT at = {GET_X_LPARAM(lp), GET_Y_LPARAM(lp)}, screen = at; if (m >= WM_MOUSEFIRST && m <= WM_MOUSELAST && m != WM_MOUSEWHEEL && m != WM_MOUSEHWHEEL) ClientToScreen(h, &screen);
    if (background && (m >= WM_MOUSEFIRST && m <= WM_MOUSELAST || m >= WM_NCMOUSEMOVE && m <= WM_NCXBUTTONDBLCLK || m >= WM_KEYFIRST && m <= WM_KEYLAST)) {      // a test's window ignores the user
        INPUT_MESSAGE_SOURCE s{}; if (GetCurrentInputMessageSource(&s) && s.deviceType != IMDT_UNAVAILABLE) return 0;
        POINT p; if (m == WM_MOUSEMOVE && GetCursorPos(&p) && p.x == screen.x && p.y == screen.y) return 0;       // Windows makes these itself when a window changes under the user's pointer, without a source
    }
    switch (m) {
    case WM_NCCALCSIZE: {
        if (!(w->style & WS_MAC_TITLED)) break;       // the first thing at lp is the rectangle, whatever wp says
        RECT &r = *(RECT *)lp, b = borders(w); r.left += b.left; r.top += b.top; r.right -= b.right; r.bottom -= b.bottom; return 0;
    }
    case WM_NCHITTEST: return hit_test(w, at, DefWindowProcW(h, m, wp, lp));
    case WM_NCACTIVATE: return DefWindowProcW(h, m, wp, -1);       // -1: does not draw Windows' own title bar
    case WM_ERASEBKGND: return 1;
    case WM_PAINT: paint(w); return 0;
    case WM_TIMER: if (wp > 1) { move_strip(w, wp); return 0; } [[fallthrough]];
    case M_SHOW: show(w); return 0;
    case WM_CLOSE: post(event(WE_CLOSE, w)); return 0;
    case WM_WINDOWPOSCHANGING: if (w->quiet) ((WINDOWPOS *)lp)->flags |= SWP_NOACTIVATE | SWP_NOZORDER; break;
    case WM_WINDOWPOSCHANGED: {
        bool min = IsIconic(h); if (min != w->minimized) { w->minimized = min; post(event(WE_MINIMIZED, w, min)); }
        SIZE old = {w->px.right - w->px.left, w->px.bottom - w->px.top}; read_frame(w);
        if (!min && (w->px.right - w->px.left != old.cx || w->px.bottom - w->px.top != old.cy)) { RedrawWindow(h, 0, 0, RDW_INVALIDATE | RDW_UPDATENOW); if (w->looping) wait_for_refresh(); }        // now, not with a later message: nothing black at the new edges
        return 0;
    }
    case WM_DPICHANGED: {
        double old = w->scale; w->scale = LOWORD(wp) / 96.0; if (w->scale == old) return 0;
        auto e = event(WE_SCALE, w); e.dx = old; post(e);
        if (!w->setting) { RECT &r = *(RECT *)lp; SetWindowPos(h, 0, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE); }
        return 0;
    }
    case WM_GETDPISCALEDSIZE: {                         // keeps the size in points
        double s = wp / 96.0; double old = w->scale; w->scale = s; RECT b = around(w); w->scale = old; *(SIZE *)lp = {lround(w->frame.w * s) + b.left + b.right, lround(w->frame.h * s) + b.top + b.bottom}; return TRUE;
    }
    case WM_GETMINMAXINFO: {
        auto &i = *(MINMAXINFO *)lp; RECT b = around(w); LRESULT r = DefWindowProcW(h, m, wp, lp); auto px = [&](double v) { return (LONG)lround(v * w->scale); };
        i.ptMinTrackSize = {px(std::max(1.0, w->limits[0])) + b.left + b.right, px(std::max(1.0, w->limits[1])) + b.top + b.bottom};
        if (w->limits[2] > 0 && w->limits[2] < 30000) i.ptMaxTrackSize.x = px(w->limits[2]) + b.left + b.right;
        if (w->limits[3] > 0 && w->limits[3] < 30000) i.ptMaxTrackSize.y = px(w->limits[3]) + b.top + b.bottom;
        return r;
    }
    case WM_ENTERSIZEMOVE: w->looping = true; return 0;
    case WM_SIZING: if (!w->sizing) { w->sizing = true; post(event(WE_SIZING, w, 1)); } break;
    case WM_MOVING: if (!w->moving) { w->moving = true; post(event(WE_MOVING, w, 1)); } break;
    case WM_EXITSIZEMOVE:
        w->looping = false; if (w->sizing) post(event(WE_SIZING, w, 0)); if (w->moving) post(event(WE_MOVING, w, 0)); w->sizing = w->moving = false; buttons = 0; return 0;
    case WM_MOUSEACTIVATE:
        if (w->above) return SendMessageW(w->above->h, m, wp, lp);
        if (w->style & WS_MAC_POPUP || background) return MA_NOACTIVATE;
        w->activating = focused != h; return MA_ACTIVATE;
    case WM_SETFOCUS: if (background) return 0; focused = h; read_modifiers(w); post(event(WE_FOCUS, w, 1)); return 0;
    case WM_KILLFOCUS: if (background) return 0; focused = 0; if (held) { held = 0; post(event(WE_FLAGS, w, 0xffff)); } post(event(WE_FOCUS, w, 0)); return 0;
    case WM_ACTIVATEAPP: if (!wp && !background) { click_outside(nullptr); post(event(WE_INACTIVE)); } return 0;
    case WM_CAPTURECHANGED: if (buttons && !dragged_from && !w->looping && (HWND)lp != h) { for (int b = 0; b < 5; b++) if (buttons & 1 << b) { buttons &= ~(1 << b); POINT p; GetCursorPos(&p); mouse(w, p, b, 0); } } return 0;
    case WM_NCMOUSEMOVE: watch_strip(w); [[fallthrough]];
    case WM_NCLBUTTONDOWN: case WM_NCLBUTTONDBLCLK: case WM_NCLBUTTONUP:
        if (wp == HTMAXBUTTON) {                        // the Mac side's own zoom button, which Windows only knows for the snap layouts
            if (m == WM_NCMOUSEMOVE) { TRACKMOUSEEVENT t = {sizeof t, TME_LEAVE | TME_NONCLIENT, h, 0}; TrackMouseEvent(&t); if (memcmp(&last_move, &at, sizeof at)) last_move = at, mouse(w, at, -1, 0); break; }
            if (m == WM_NCLBUTTONUP) mouse_button(w, at, 0, false); else mouse_button(w, at, 0, true);
            return 0;
        }
        if (m == WM_NCMOUSEMOVE) { if (w->tracking) { w->tracking = false; post(event(WE_LEAVE, w)); } } else if (m != WM_NCLBUTTONUP) click_outside(w);
        break;
    case WM_NCMOUSELEAVE: case WM_MOUSELEAVE: w->tracking = false; watch_strip(w, true); post(event(WE_LEAVE, w)); return 0;
    case WM_MOUSEMOVE:
        if (w->pulled_out) { if (!(wp & MK_LBUTTON)) w->pulled_out = false, ReleaseCapture(); else if (abs(screen.x - w->pull_from.x) > GetSystemMetrics(SM_CXDRAG) || abs(screen.y - w->pull_from.y) > GetSystemMetrics(SM_CYDRAG)) pull_out(w, screen); return 0; }
        if (!w->tracking) { TRACKMOUSEEVENT t = {sizeof t, TME_LEAVE, h, 0}; w->tracking = background || TrackMouseEvent(&t); }
        if (h == last_window && !memcmp(&last_move, &screen, sizeof screen)) return 0;
        last_window = h; last_move = screen; watch_strip(w); read_modifiers(w); mouse(w, screen, -1, 0); return 0;
    case WM_LBUTTONDOWN: if (background && !(w->style & (WS_MAC_POPUP | WS_MAC_TOOL)) && !w->above) focus(w); [[fallthrough]];     // Windows itself does this for the user's clicks
    case WM_LBUTTONDBLCLK: case WM_LBUTTONUP: if (w->pulled_out && m == WM_LBUTTONUP) { w->pulled_out = false; ReleaseCapture(); return 0; } read_modifiers(w); mouse_button(w, screen, 0, m != WM_LBUTTONUP); return 0;
    case WM_RBUTTONDOWN: case WM_RBUTTONDBLCLK: case WM_RBUTTONUP: read_modifiers(w); mouse_button(w, screen, 1, m != WM_RBUTTONUP); return 0;
    case WM_MBUTTONDOWN: case WM_MBUTTONDBLCLK: case WM_MBUTTONUP: read_modifiers(w); mouse_button(w, screen, 2, m != WM_MBUTTONUP); return 0;
    case WM_XBUTTONDOWN: case WM_XBUTTONDBLCLK: case WM_XBUTTONUP: read_modifiers(w); mouse_button(w, screen, 2 + HIWORD(wp), m != WM_XBUTTONUP); return TRUE;
    case WM_MOUSEWHEEL: case WM_MOUSEHWHEEL: {
        read_modifiers(w); int d = GET_WHEEL_DELTA_WPARAM(wp); bool whole = d % WHEEL_DELTA == 0; UINT lines = 3; SystemParametersInfoW(m == WM_MOUSEWHEEL ? SPI_GETWHEELSCROLLLINES : SPI_GETWHEELSCROLLCHARS, 0, &lines, 0); if (lines > 20) lines = 20;
        double v = (double)d / WHEEL_DELTA * lines * (whole ? 1 : 16); POINT p = inside(w, at); auto e = event(WE_WHEEL, w, !whole); e.rect = to_points(at); e.wx = p.x / w->scale; e.wy = p.y / w->scale;
        if (m == WM_MOUSEWHEEL) e.dy = v; else e.dx = -v;       // Windows' right is the Mac's negative
        post(e); return 0;
    }
    case WM_SETCURSOR: if (LOWORD(lp) == HTCLIENT) { SetCursor(cursor); return TRUE; } break;
    case WM_KEYDOWN: case WM_KEYUP: case WM_SYSKEYDOWN: case WM_SYSKEYUP: { MSG msg = {h, m, wp, lp, (DWORD)GetMessageTime()}; if (key(w, msg)) return 0; break; }
    case WM_CHAR: case WM_IME_CHAR: {
        static u16 high; auto e = event(WE_TEXT, w); if (IS_HIGH_SURROGATE(wp)) { high = (u16)wp; return 0; }
        if (IS_LOW_SURROGATE(wp)) e.text[0] = high, e.text[1] = (u16)wp; else e.text[0] = (u16)wp; post(e); return 0;
    }
    case WM_SYSCHAR: return 0;
    case WM_COPYDATA: {
        auto &d = *(COPYDATASTRUCT *)lp; if (background && d.dwData == WM_COPYDATA_DROP) {
            std::wstring s((wchar_t *)d.lpData, d.cbData / 2); if (s[0] != L'c') return drop_test(h, s); for (auto &o : own) o.clear();        // "c": is copied, in lines like those of a drag
            for (size_t a = s.find(L'\n'), b; a != s.npos; a = b) { b = s.find(L'\n', a + 1); std::wstring v = s.substr(a + 2, b == s.npos ? b : b - a - 2); if (s[a + 1] == L'f') own[CLIP_FILES] += from_windows(v) + '\0'; else if (s[a + 1] == L't') own[CLIP_TEXT].assign((char *)v.data(), v.size() * 2); }
            changes++; post(event(WE_CLIPBOARD)); return TRUE;
        }
        if (d.dwData != WM_COPYDATA_ADDRESS || d.cbData > 65536) return FALSE;
        { std::lock_guard g(queue_lock); addresses.emplace_back((wchar_t *)d.lpData, d.cbData / 2); } post(event(WE_OPEN)); return TRUE;
    }
    case WM_INPUTLANGCHANGE: post(event(WE_LAYOUT)); break;
    }
    return DefWindowProcW(h, m, wp, lp);
}

// ---- the Mac side's calls, on the windows' thread ----
HCURSOR make_cursor(const win_call &c) {
    static const wchar_t *const shapes[] = {IDC_ARROW, IDC_IBEAM, IDC_IBEAM, IDC_CROSS, IDC_SIZEALL, IDC_HAND, IDC_HAND, IDC_CROSS, IDC_CROSS, IDC_SIZENS, IDC_SIZENS, IDC_SIZEWE, IDC_SIZEWE, IDC_SIZEWE, IDC_SIZENS, IDC_SIZENWSE, IDC_SIZENESW, IDC_SIZENWSE, IDC_SIZENESW, IDC_SIZENWSE, IDC_SIZENESW, IDC_WAIT, IDC_HELP, IDC_APPSTARTING, IDC_NO};
    if (c.a >= 0) return LoadCursorW(0, shapes[c.a < 25 ? c.a : 0]);
    if (c.a == -1 || !c.p) return 0;
    int w = (int)c.b, h = (int)(c.b >> 32); HBITMAP color = CreateBitmap(w, h, 1, 32, c.p), mask = CreateBitmap(w, h, 1, 1, 0); ICONINFO i = {FALSE, (DWORD)c.rect.x, (DWORD)c.rect.y, mask, color};
    HCURSOR r = CreateIconIndirect(&i); DeleteObject(color); DeleteObject(mask); return r;
}
bool private_clipboard() {                              // a test on the user's desktop leaves the user's clipboard alone and has one of its own
    static int is = -1; if (is < 0) { USEROBJECTFLAGS f{}; is = background && (!GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS, &f, sizeof f, 0) || f.dwFlags & WSF_VISIBLE); } return is;
}
// Pictures: Windows' own codecs (WIC) turn a Mac picture file into PNG and a bitmap, and a bitmap into PNG.
template <class T> struct Com { T *p = nullptr; ~Com() { if (p) p->Release(); } T **operator&() { return &p; } T *operator->() { return p; } operator T *() { return p; } };
IWICImagingFactory *codecs() { static IWICImagingFactory *f; if (!f) { CoInitializeEx(0, COINIT_APARTMENTTHREADED); CoCreateInstance(CLSID_WICImagingFactory, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f)); } return f; }
std::string to_png(IWICBitmapSource *picture) {
    Com<IStream> out; Com<IWICBitmapEncoder> e; Com<IWICBitmapFrameEncode> f; HGLOBAL g; std::string r; if (FAILED(CreateStreamOnHGlobal(0, TRUE, &out))) return r;
    if (FAILED(codecs()->CreateEncoder(GUID_ContainerFormatPng, 0, &e)) || FAILED(e->Initialize(out, WICBitmapEncoderNoCache)) || FAILED(e->CreateNewFrame(&f, 0)) || FAILED(f->Initialize(0)) ||
        FAILED(f->WriteSource(picture, 0)) || FAILED(f->Commit()) || FAILED(e->Commit()) || FAILED(GetHGlobalFromStream(out, &g))) return r;
    STATSTG s; out->Stat(&s, STATFLAG_NONAME); r.assign((char *)GlobalLock(g), s.cbSize.QuadPart); GlobalUnlock(g); return r;
}
bool read_picture(const std::string &file, std::string &png, std::string &dib) {      // dib: for CF_DIB, on white, as programs that read that one do not know transparency
    Com<IWICStream> in; Com<IWICBitmapDecoder> d; Com<IWICBitmapFrameDecode> f; Com<IWICFormatConverter> c; UINT w, h;
    if (!codecs() || FAILED(codecs()->CreateStream(&in)) || FAILED(in->InitializeFromMemory((BYTE *)file.data(), (DWORD)file.size())) || FAILED(codecs()->CreateDecoderFromStream(in, 0, WICDecodeMetadataCacheOnDemand, &d)) || FAILED(d->GetFrame(0, &f)) ||
        FAILED(codecs()->CreateFormatConverter(&c)) || FAILED(c->Initialize(f, GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, 0, 0, WICBitmapPaletteTypeCustom)) || FAILED(c->GetSize(&w, &h)) || (u64)w * h > 1 << 28) return false;
    png = file.compare(0, 4, "\x89PNG") ? to_png(f) : file; size_t row = (size_t)w * 4; std::string from(row * h, 0); if (FAILED(c->CopyPixels(0, (UINT)row, (UINT)from.size(), (BYTE *)from.data()))) return false;
    BITMAPINFOHEADER head{sizeof head, (LONG)w, (LONG)h, 1, 32, BI_RGB}; dib.assign((char *)&head, sizeof head); dib.resize(sizeof head + from.size());
    for (UINT y = 0; y < h; y++) { u32 *a = (u32 *)&from[(h - 1 - y) * row], *b = (u32 *)&dib[sizeof head + y * row]; for (UINT x = 0; x < w; x++) b[x] = (a[x] & 0xffffff) + 0x10101 * (255 - (a[x] >> 24)); }
    return !png.empty();
}
// Windows' "HTML Format" has the places of the copied part in front, counted in bytes.
std::string html_format(const std::string &html) {
    static const char head[] = "Version:0.9\r\nStartHTML:%010zu\r\nEndHTML:%010zu\r\nStartFragment:%010zu\r\nEndFragment:%010zu\r\n", before[] = "<html><body><!--StartFragment-->", after[] = "<!--EndFragment--></body></html>";
    char h[256]; size_t n = snprintf(h, sizeof h, head, (size_t)0, (size_t)0, (size_t)0, (size_t)0), a = n + sizeof before - 1, b = a + html.size(); snprintf(h, sizeof h, head, n, b + sizeof after - 1, a, b); return h + (before + html) + after;
}
std::string html_part(const std::string &s) {
    auto number = [&](const char *name) { size_t i = s.find(name); return i == s.npos ? s.npos : (size_t)strtoull(s.c_str() + i + strlen(name), 0, 10); }; size_t a = number("StartFragment:"), b = number("EndFragment:");
    return a < b && b <= s.size() ? "<meta charset=\"utf-8\">" + s.substr(a, b - a) : "";
}
std::string file_list(HDROP h) {                        // of Explorer's: Mac paths, each with a zero at its end
    std::string r; UINT n = DragQueryFileW(h, 0xffffffff, 0, 0);
    for (UINT i = 0; i < n; i++) { std::wstring w(DragQueryFileW(h, i, 0, 0) + 1, 0); w.resize(DragQueryFileW(h, i, w.data(), (UINT)w.size())); if (std::string s = from_windows(w); !s.empty()) r += s + '\0'; } return r;
}
i64 clipboard(int op, win_call &c) {
    static const UINT html = RegisterClipboardFormatW(L"HTML Format"), png = RegisterClipboardFormatW(L"PNG"); bool apart = private_clipboard();
    auto give = [&](const std::string &s) { if (c.p) memcpy(c.p, s.data(), std::min((i64)s.size(), c.a)); return (i64)s.size(); };
    if (op == WIN_CLIPBOARD && apart) { int kinds = 0; for (int i = 0; i < CLIP_KINDS; i++) kinds |= !own[i].empty() << i; return c.a ? kinds : changes; }
    if (op == WIN_CLIPBOARD) return c.a ? !!IsClipboardFormatAvailable(CF_UNICODETEXT) << CLIP_TEXT | !!IsClipboardFormatAvailable(html) << CLIP_HTML | (IsClipboardFormatAvailable(png) || IsClipboardFormatAvailable(CF_BITMAP)) << CLIP_PICTURE | !!IsClipboardFormatAvailable(CF_HDROP) << CLIP_FILES : GetClipboardSequenceNumber();
    if (op == WIN_COPY) {
        std::string s[CLIP_KINDS], dib; for (int i = 0; i < CLIP_KINDS; i++) if (auto &p = ((win_clip *)c.p)[i]; p.size) s[i].assign((char *)p.data, p.size);
        if (!s[CLIP_PICTURE].empty() && !read_picture(std::string(s[CLIP_PICTURE]), s[CLIP_PICTURE], dib)) s[CLIP_PICTURE].clear();
        if (apart) { std::move(s, s + CLIP_KINDS, own); return ++changes; }
        for (int i = 0; !OpenClipboard(control); i++) { if (i == 20) return 0; Sleep(5); }
        auto put = [](UINT format, const std::string &s) { HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, s.size() + 2); memcpy(GlobalLock(g), s.data(), s.size()); GlobalUnlock(g); if (!SetClipboardData(format, g)) GlobalFree(g); };
        EmptyClipboard(); if (!s[CLIP_TEXT].empty()) put(CF_UNICODETEXT, s[CLIP_TEXT]); if (!s[CLIP_HTML].empty()) put(html, html_format(s[CLIP_HTML])); if (!s[CLIP_PICTURE].empty()) put(png, s[CLIP_PICTURE]), put(CF_DIB, dib);
        CloseClipboard(); return 1;
    }
    if (c.b < 0 || c.b >= CLIP_KINDS) return 0; if (apart) return give(own[c.b]);
    static std::string last[CLIP_KINDS]; static DWORD read[CLIP_KINDS]; DWORD now = GetClipboardSequenceNumber(); if (read[c.b] == now) return give(last[c.b]);      // the size is asked for first
    for (int i = 0; !OpenClipboard(control); i++) { if (i == 20) return 0; Sleep(5); }
    std::string &r = last[c.b]; r.clear(); auto get = [&](UINT format) { if (HANDLE g = GetClipboardData(format)) if (void *p = GlobalLock(g)) { r.assign((char *)p, GlobalSize(g)); GlobalUnlock(g); } };
    if (c.b == CLIP_TEXT) { get(CF_UNICODETEXT); r.resize(wcsnlen((wchar_t *)r.data(), r.size() / 2) * 2); }
    else if (c.b == CLIP_HTML) { get(html); r = html_part(r); }
    else if (c.b == CLIP_FILES) { if (HDROP h = (HDROP)GetClipboardData(CF_HDROP)) r = file_list(h); }
    else if (get(png); r.empty() && codecs()) if (HBITMAP b = (HBITMAP)GetClipboardData(CF_BITMAP)) if (Com<IWICBitmap> p; SUCCEEDED(codecs()->CreateBitmapFromHBITMAP(b, 0, WICBitmapIgnoreAlpha, &p))) r = to_png(p);
    CloseClipboard(); read[c.b] = now; return give(r);
}
bool dark_look() {                                      // CIDER_LOOK: dark, light, or a file: dark while it is there. Tests are light without it, so that their pictures stay the same
    wchar_t s[MAX_PATH]; DWORD n = GetEnvironmentVariableW(L"CIDER_LOOK", s, MAX_PATH);
    if (n && n < MAX_PATH) return !lstrcmpiW(s, L"dark") || lstrcmpiW(s, L"light") && GetFileAttributesW(s) != INVALID_FILE_ATTRIBUTES;
    DWORD light = 1, size = sizeof light; if (background) return false;
    return !RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", L"AppsUseLightTheme", RRF_RT_REG_DWORD, 0, &light, &size) && !light;
}
i64 call(int op, win_call &c) {
    switch (op) {
    case WIN_SCREENS: {
        int n = 0; for (auto &m : monitors) if (n < c.a) {
            win_screen &s = ((win_screen *)c.p)[n++]; s = {to_points(m, m.px), to_points(m, m.work), m.scale, m.hz, m.id, (u32)(m.px.right - m.px.left), (u32)(m.px.bottom - m.px.top), {}}; memcpy(s.name, m.name, sizeof s.name);
        } return n;
    }
    case WIN_DRAG_OUT: {
        if (dragged_from) return 1; HWND from = GetCapture(); if (background) from = focused; if (!(buttons & 1) || !windows.count(from) || own_window_at(pointer())) return 0; if (!c.p) return 1;
        if (!drag_take(*(win_drag *)c.p)) return 0; dragged_from = from; PostMessageW(control, M_DRAG, 0, 0); return 1;
    }
    case WIN_CREATE: {
        Win *w = new Win; w->frame = c.rect; w->scale = monitor_of(c.rect).scale;
        w->h = CreateWindowExW(c.a & WS_MAC_POPUP || background ? WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW : 0, L"cider", L"", WS_POPUP, 0, 0, 1, 1, 0, 0, GetModuleHandleW(0), 0); if (!w->h) { delete w; return 0; }
        { std::lock_guard g(windows_lock); windows[w->h] = w; } w->setting = true; SetWindowLongPtrW(w->h, GWLP_USERDATA, (LONG_PTR)w); set_style(w, (int)c.a); set_frame(w, c.rect); if (background) to_front(w->h); return (i64)w->h;
    }
    case WIN_CURSOR: { HCURSOR old = cursor; bool own = c.a == -2; static bool owned; cursor = make_cursor(c); POINT p; GetCursorPos(&p); HWND over = WindowFromPoint(p); if (windows.count(over) && SendMessageW(over, WM_NCHITTEST, 0, MAKELPARAM(p.x, p.y)) == HTCLIENT) SetCursor(cursor); if (owned) DestroyCursor(old); owned = own; return 0; }
    case WIN_POINTER: { POINT p; double *d = (double *)c.p; if (c.a) { p = to_pixels(d[0], d[1]); return SetCursorPos(p.x, p.y); } p = pointer(); win_rect r = to_points(p); d[0] = r.x; d[1] = r.y; return buttons; }
    case WIN_KEYS: {
        memset(c.p, 0, 32); if (background || !focused) return 0;
        for (int vk = 8; vk < 256; vk++) if (GetAsyncKeyState(vk) & 0x8000) { u32 s = MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX); int k = mac_key(s & 0xff, s >> 8 == 0xe0); if (k >= 0) ((u8 *)c.p)[k / 8] |= 1 << k % 8; }
        return 0;
    }
    case WIN_STACK: { int n = 0; for (HWND h = GetTopWindow(0); h && n < c.a; h = GetWindow(h, GW_HWNDNEXT)) if (windows.count(h) && IsWindowVisible(h)) ((u64 *)c.p)[n++] = (u64)h; return n; }
    case WIN_BEEP: if (!background) MessageBeep(MB_OK); return 0;  // tests stay silent
    case WIN_WRITE_TO: {                                    // only these two: other kinds of addresses can start anything
        std::string to = (char *)c.p; if (_strnicmp(to.c_str(), "mailto:", 7) && _strnicmp(to.c_str(), "tel:", 4)) return 0;
        if (background) { fprintf(stderr, "cider: would open %s\n", to.c_str()); return 1; }
        std::thread([w = utf8_to_wide(to)] { bool com = SUCCEEDED(CoInitializeEx(0, COINIT_APARTMENTTHREADED)); ShellExecuteW(0, L"open", w.c_str(), 0, 0, SW_SHOWNORMAL); if (com) CoUninitialize(); }).detach(); return 1;
    }
    case WIN_PDF: {
        std::wstring file = to_windows((char *)c.p); if (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES || file.size() < 4 || _wcsicmp(file.c_str() + file.size() - 4, L".pdf")) return 0;
        if (background) { fprintf(stderr, "cider: would open %s\n", wide_to_utf8(file).c_str()); return 1; }
        std::thread([file] { bool com = SUCCEEDED(CoInitializeEx(0, COINIT_APARTMENTTHREADED)); ShellExecuteW(0, L"open", file.c_str(), 0, 0, SW_SHOWNORMAL); if (com) CoUninitialize(); }).detach(); return 1;
    }
    case WIN_NOTE: {
        HICON icon = 0; for (auto &[h, w] : windows) if (w->icon) { icon = w->icon; break; }
        const char *t = (char *)c.p; note(c.a, icon, t, t + strlen(t) + 1, background); return 1;
    }
    case WIN_PLACE: return place((double *)c.p, c.a, background);
    case WIN_FILES: return files_dialog((HWND)c.window, *(win_files *)c.p, background);
    case WIN_FILES_ANSWER: return files_answer(c.a, (char *)c.p, c.b);
    case WIN_REVEAL: {
        std::wstring file = to_windows((char *)c.p); if (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES) return 0;
        if (background) { fprintf(stderr, "cider: would show %s\n", wide_to_utf8(file).c_str()); return 1; }
        std::thread([file] { if (FAILED(CoInitializeEx(0, COINIT_APARTMENTTHREADED))) return; if (auto l = ILCreateFromPathW(file.c_str())) { SHOpenFolderAndSelectItems(l, 0, 0, 0); ILFree(l); } CoUninitialize(); }).detach(); return 1;
    }
    case WIN_COPY: case WIN_PASTE: case WIN_CLIPBOARD: return clipboard(op, c);
    case WIN_CHARACTER: {
        BYTE state[256]{}; state[VK_SHIFT] = c.b & 1 ? 0x80 : 0; state[VK_CAPITAL] = c.b & 2 ? 1 : 0; if (c.b & 4) state[VK_CONTROL] = state[VK_MENU] = 0x80; HKL layout = GetKeyboardLayout(0);
        for (int s = 1; s < 0x159; s++) if (mac_key(s & 0xff, s >> 8) == c.a) {
            int vk = MapVirtualKeyExW(s & 0xff | (s >> 8 ? 0xe000 : 0), MAPVK_VSC_TO_VK_EX, layout); wchar_t t[4]{}; if (c.a >= 0x41 && c.a <= 0x5c && !(s >> 8)) { static const char pad[] = "789-456+1230."; return s >= 0x47 && s <= 0x53 ? pad[s - 0x47] : s == 0x37 ? '*' : 0; }
            int n = ToUnicodeEx(vk, s & 0xff, state, t, 4, 4, layout); return n ? t[0] | (n < 0 ? 0x80000000ll : 0) : 0;
        } return 0;
    }
    }
    auto i = windows.find((HWND)c.window); if (i == windows.end()) return 0; Win *w = i->second; HWND h = w->h;
    switch (op) {
    case WIN_DESTROY:
        if (w->above) set_strip(w->above, nullptr); if (w->strip) set_strip(w, nullptr);
        { std::lock_guard g(windows_lock); windows.erase(h); for (Surface *f : w->surfaces) f->window = 0; if (w->dc) { DeleteDC(w->dc); DeleteObject(w->bitmap); } } if (focused == h) focused = 0; if (capture == h) capture = 0;
        SetWindowLongPtrW(h, GWLP_USERDATA, 0); film_forget(h); if (w->drops) drops_end(h); DestroyWindow(h); if (w->icon) DestroyIcon(w->icon); delete w; return 1;
    case WIN_STYLE: if (c.a != w->style) set_style(w, (int)c.a); return 1;
    case WIN_FRAME: if (memcmp(&c.rect, &w->frame, sizeof c.rect)) set_frame(w, c.rect); return 1;
    case WIN_INFO: *(win_info *)c.p = {w->frame, w->scale, w->wanted, IsIconic(h), IsZoomed(h), w->full, focused == h}; return 1;
    case WIN_SHOW:
        if (c.a && !w->drops && !w->above && !(w->style & (WS_MAC_POPUP | WS_MAC_CLICK_THROUGH))) { w->drops = true; drops_start(h); }
        w->wanted = c.a; if (!c.a) { w->want_focus = false; KillTimer(h, 1); ShowWindow(h, SW_HIDE); if (background && focused == h) { focused = 0; for (HWND n = h; (n = GetWindow(n, GW_HWNDNEXT));) if (auto i = windows.find(n); i != windows.end() && IsWindowVisible(n) && !(i->second->style & WS_MAC_POPUP)) { focus(i->second); break; } } return 1; }
        if (w->bits) show(w); else SetTimer(h, 1, 300, 0); return 1;         // rather than an empty window, for a moment
    case WIN_ORDER: {
        if (w->above) return 1;
        HWND after = c.a && windows.count((HWND)c.a) ? (HWND)c.a : 0;
        if (after && c.b) { after = GetWindow(after, GW_HWNDPREV); if (after == h) return 1; if (!after) after = HWND_TOP; } else if (!after) after = c.b ? HWND_TOP : HWND_BOTTOM;
        if (background && after == HWND_TOP) return to_front(h, SWP_NOOWNERZORDER), 1;
        return SetWindowPos(h, after, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
    }
    case WIN_FOCUS: if (IsWindowVisible(h)) focus(w); else w->want_focus = true; return 1;
    case WIN_MINIMIZE: ShowWindow(h, c.a ? background ? SW_SHOWMINNOACTIVE : SW_MINIMIZE : background ? SW_SHOWNOACTIVATE : SW_RESTORE); return 1;
    case WIN_FULLSCREEN: set_full(w, c.a); return 1;
    case WIN_ZOOM:
        if (w->full || !(w->style & WS_MAC_RESIZE) || !IsWindowVisible(h)) return 0;
        w->quiet = GetForegroundWindow() != h; ShowWindow(h, !IsZoomed(h) ? SW_MAXIMIZE : w->quiet ? SW_SHOWNOACTIVATE : SW_RESTORE); w->quiet = false; return 1;
    case WIN_LIMITS: memcpy(w->limits, &c.rect, sizeof w->limits); return 1;
    case WIN_ALPHA: w->alpha = std::clamp(c.rect.x, 0.0, 1.0); set_style(w, w->style); return 1;
    case WIN_TITLE: return SetWindowTextW(h, std::wstring((wchar_t *)c.p, c.a).c_str());
    case WIN_OWNER: if (w->above) return 1; if (c.a != (i64)h) SetWindowLongPtrW(h, GWLP_HWNDPARENT, windows.count((HWND)c.a) ? c.a : 0); return 1;
    case WIN_STRIP: { auto s = windows.find((HWND)c.a); w->strip_height = c.rect.h; if (s != windows.end()) s->second->menus = c.rect.w; Win *n = s == windows.end() ? nullptr : s->second; if (n != w->strip) set_strip(w, n); return 1; }
    case WIN_BAR: w->bar = c.rect.h; memcpy(w->buttons, c.p, sizeof w->buttons); return 1;
    case WIN_DRAG:
        if (w->full) return 1;                          // stays where it is, as on a Mac
        if (IsZoomed(h)) { w->pulled_out = true; w->pull_from = last_move; buttons = 0; SetCapture(h); return 1; }      // it goes on when the pointer moves
        if (!(GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON) & 0x8000)) return 0;
        w->looping = true; buttons = 0; ReleaseCapture(); PostMessageW(h, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0); return 1;
    case WIN_ICON: { win_call i = c; i.a = -2; i.b = c.a | c.a << 32; i.rect = {}; HICON old = w->icon; w->icon = make_cursor(i); SendMessageW(h, WM_SETICON, ICON_BIG, (LPARAM)w->icon); SendMessageW(h, WM_SETICON, ICON_SMALL, (LPARAM)w->icon); if (old) DestroyIcon(old); return 1; }
    }
    return 0;
}
// ---- dragging to and from other programs (drag.cpp) ----
void drag_out() {
    HWND from = dragged_from; int r = drag_run(background); auto i = windows.find(from); dragged_from = 0; Win *w = i == windows.end() ? nullptr : i->second; auto e = event(WE_DRAGGED, w, r); if (!w) { buttons = 0; post(e); return; }
    if (r == DRAG_BACK && (background || GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON) & 0x8000)) { SetCapture(from); post(e); return; }      // goes on as a drag of the program's own
    post(e); if (r == DRAG_ESCAPED) for (int down = 1; down >= 0; down--) { auto k = event(WE_KEY, w, 0x35); k.count = down; k.text[0] = k.plain[0] = 0x1b; post(k); }
    if (buttons & 1) { buttons &= ~1; mouse(w, pointer(), 0, 0); }
}
LRESULT CALLBACK control_procedure(HWND h, UINT m, WPARAM wp, LPARAM lp) {
    if (m == M_CALL) return call((int)wp, *(win_call *)lp);
    if (m == M_DRAG) { drag_out(); return 0; }
    if (m == WM_CLIPBOARDUPDATE) post(event(WE_CLIPBOARD));
    if (m == WM_SETTINGCHANGE && lp && !lstrcmpiW((const wchar_t *)lp, L"ImmersiveColorSet")) { static int last = -1; int now = dark_look(); if (now != last) { last = now; post(event(WE_LOOK)); } }
    if (m == WM_DISPLAYCHANGE || m == WM_SETTINGCHANGE && wp == SPI_SETWORKAREA) { read_monitors(); post(event(WE_SCREENS)); }
    return DefWindowProcW(h, m, wp, lp);
}
LRESULT CALLBACK no_activation(int code, WPARAM wp, LPARAM lp) {        // maximising a window makes it active too, whatever its style says
    if (code == HCBT_ACTIVATE) { auto i = windows.find((HWND)wp); if (background || i != windows.end() && i->second->quiet) return 1; }
    return CallNextHookEx(0, code, wp, lp);
}
DWORD WINAPI windows_main(void *ready) {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);       // it does little, but pictures and the mouse wait for it
    SetWindowsHookExW(WH_CBT, no_activation, 0, GetCurrentThreadId());
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2); read_monitors(); cursor = LoadCursorW(0, IDC_ARROW); wchar_t v[2]; background = GetEnvironmentVariableW(L"CIDER_BACKGROUND", v, 2); strips_hide = !GetEnvironmentVariableW(L"CIDER_MENU_STRIP", v, 2);      // set: they always show
    WNDCLASSEXW c = {sizeof c, 0, procedure, 0, 0, GetModuleHandleW(0), 0, 0, 0, 0, L"cider"}; RegisterClassExW(&c); c.lpfnWndProc = control_procedure; c.lpszClassName = L"cider control"; RegisterClassExW(&c);
    control = CreateWindowExW(WS_EX_TOOLWINDOW, c.lpszClassName, L"", WS_POPUP, 0, 0, 0, 0, 0, 0, c.hInstance, 0); if (!private_clipboard()) AddClipboardFormatListener(control); SetEvent((HANDLE)ready);
    for (MSG m; GetMessageW(&m, 0, 0, 0) > 0; DispatchMessageW(&m)) if (m.message < WM_KEYFIRST || m.message > WM_KEYLAST || m.wParam == VK_PROCESSKEY || m.wParam == VK_PACKET) TranslateMessage(&m);
    return 0;
}
void show_changes(Win *w, RECT r) { OffsetRect(&r, 0, strip(w)); InvalidateRect(w->h, &r, FALSE); if (w->wanted && !IsWindowVisible(w->h)) PostMessageW(w->h, M_SHOW, 0, 0); }
u32 over(u32 below, u32 above) {                        // premultiplied; two channels at a time
    u32 k = 255 - (above >> 24), rb = (below & 0xff00ff) * k + 0x800080, ag = (below >> 8 & 0xff00ff) * k + 0x800080;
    return above + ((rb + (rb >> 8 & 0xff00ff)) >> 8 & 0xff00ff) + ((ag + (ag >> 8 & 0xff00ff)) & 0xff00ff00);
}
void missing(Win *w, Surface *f, RECT r) {              // where a surface has grown but not drawn yet, its edge goes on, as in paint
    int right = f->place.left + f->width, bottom = f->place.top + f->height, bar = lround(w->bar * w->scale); if (right >= f->place.right && bottom >= f->place.bottom || !IntersectRect(&r, &r, &f->clip) || !IntersectRect(&r, &r, &f->place)) return;
    const u32 *last = f->pixels.data(); auto put = [&](int y, int x, u32 c) { if (c >> 24 == 255) std::fill(w->bits + (size_t)y * w->width + x, w->bits + (size_t)y * w->width + std::max<int>(r.right, x), c); };       // the lowest row first
    if (u32 c = most(last + f->width - 1, f->width, std::max(bottom - std::max<int>(f->place.top, bar), 0)); right < r.right) for (int y = r.top; y < std::min<int>(r.bottom, bottom); y++) put(y, std::max<int>(right, r.left), y < bar ? last[(size_t)(bottom - y) * f->width - 1] : c);
    if (u32 c = most(last, 1, f->width); bottom < r.bottom) for (int y = std::max<int>(bottom, r.top); y < r.bottom; y++) put(y, r.left, c);
}
void compose(Win *w, RECT r) {                          // the window's own picture and its surfaces, in this part of the window
    RECT all = {0, 0, w->width, w->height}; if (!w->bits || !IntersectRect(&r, &r, &all)) return;
    auto part = [&](Surface *f, RECT &p) {
        RECT all = {f->place.left, f->place.top, std::min(f->place.right, f->place.left + f->width), std::min(f->place.bottom, f->place.top + f->height)};
        return f->visible && f->width && IntersectRect(&p, &all, &f->clip) && IntersectRect(&p, &p, &r);
    };
    size_t first = 0; bool covered = false;             // nothing below an opaque surface that fills this part needs drawing
    for (size_t i = w->surfaces.size(); i-- && !covered;) if (RECT p; w->surfaces[i]->opaque && part(w->surfaces[i], p) && EqualRect(&p, &r)) covered = true, first = i;
    if (!covered) for (int y = r.top; y < r.bottom; y++) memcpy(w->bits + (size_t)y * w->width + r.left, &w->own[(size_t)y * w->width + r.left], (r.right - r.left) * 4);
    for (size_t i = first; i < w->surfaces.size(); i++) if (RECT p; part(w->surfaces[i], p)) {
        Surface *f = w->surfaces[i];
        for (int y = p.top; y < p.bottom; y++) {
            const u32 *from = &f->pixels[(size_t)(f->height - 1 - (y - f->place.top)) * f->width + p.left - f->place.left]; u32 *to = w->bits + (size_t)y * w->width + p.left;
            if (f->opaque) memcpy(to, from, (p.right - p.left) * 4);
            else for (int n = p.right - p.left; n > 0;) {
                if (n >= 4) {                           // mostly four pixels that hide what is below, or show all of it
                    __m128i four = _mm_loadu_si128((__m128i *)from), a = _mm_srli_epi32(four, 24);
                    bool full = _mm_movemask_epi8(_mm_cmpeq_epi32(a, _mm_set1_epi32(255))) == 0xffff;
                    if (full) _mm_storeu_si128((__m128i *)to, four);
                    if (full || _mm_movemask_epi8(_mm_cmpeq_epi32(a, _mm_setzero_si128())) == 0xffff) { n -= 4; from += 4; to += 4; continue; }
                }
                for (int k = std::min(n, 4); k--; n--, from++, to++) if (u32 a = *from >> 24) *to = a == 255 ? *from : over(*to, *from);
            }
        }
        for (auto &x : f->films) {                      // nothing below shows through a hole: the film does
            RECT q = x.clip; OffsetRect(&q, f->place.left, f->place.top);
            if (!f->opaque && IntersectRect(&q, &q, &p)) for (int y = q.top; y < q.bottom; y++) memcpy(w->bits + (size_t)y * w->width + q.left, &f->pixels[(size_t)(f->height - 1 - (y - f->place.top)) * f->width + q.left - f->place.left], (q.right - q.left) * 4);
        }
        missing(w, f, r);
    }
}
i64 present(win_call &c) {                              // on the caller's thread
    std::lock_guard g(windows_lock); auto i = windows.find((HWND)c.window); if (i == windows.end()) return 0;
    Win *w = i->second; int width = (int)c.a, height = (int)(c.a >> 32); if (width < 1 || height < 1) return 0;
    if (width != w->width || height != w->height) {
        if (w->dc) { DeleteDC(w->dc); DeleteObject(w->bitmap); }
        BITMAPINFO b{{sizeof(BITMAPINFOHEADER), width, -height, 1, 32, BI_RGB}}; w->dc = CreateCompatibleDC(0); w->bitmap = CreateDIBSection(w->dc, &b, DIB_RGB_COLORS, (void **)&w->bits, 0, 0); SelectObject(w->dc, w->bitmap);
        w->width = width; w->height = height; c.rect = {0, 0, (double)width, (double)height}; if (!w->bits) { w->width = 0; return 0; }
        w->own.resize(w->surfaces.empty() ? 0 : (size_t)width * height);
    }
    int x0 = std::clamp((int)floor(c.rect.x), 0, width), y0 = std::clamp((int)floor(c.rect.y), 0, height), x1 = std::clamp((int)ceil(c.rect.x + c.rect.w), x0, width), y1 = std::clamp((int)ceil(c.rect.y + c.rect.h), y0, height);
    GdiFlush(); u32 *to = w->own.empty() ? w->bits : w->own.data(); for (int y = y0; y < y1; y++) memcpy(to + (size_t)y * width + x0, (u8 *)c.p + y * c.b + x0 * 4, (x1 - x0) * 4);
    RECT r = {x0, y0, x1, y1}; if (!w->own.empty()) compose(w, r);
    show_changes(w, r); return 1;
}
i64 surface(u32 op, win_call &c) {                      // on the caller's thread
    std::lock_guard g(windows_lock);
    if (op == WIN_SURFACE) {
        auto i = windows.find((HWND)c.window); if (i == windows.end()) return 0; Win *w = i->second; static u64 last = 0;
        if (w->surfaces.empty() && w->bits) { GdiFlush(); w->own.assign(w->bits, w->bits + (size_t)w->width * w->height); }
        Surface *f = surfaces[++last] = new Surface{w}; w->surfaces.push_back(f); return last;
    }
    auto i = surfaces.find(c.window); if (i == surfaces.end()) return 0; Surface *f = i->second; Win *w = f->window; RECT was = f->visible ? f->place : RECT{};
    auto pixels = [](win_rect r) { auto n = [](double v) { return (LONG)lround(std::clamp(v, -1e6, 1e6)); }; return RECT{n(r.x), n(r.y), n(r.x + r.w), n(r.y + r.h)}; };
    if (op == WIN_SURFACE_SET) {
        RECT place = pixels(c.rect), clip = c.p ? pixels(*(win_rect *)c.p) : place; bool visible = c.a & SURFACE_VISIBLE, opaque = c.a & SURFACE_OPAQUE;
        if (EqualRect(&place, &f->place) && EqualRect(&clip, &f->clip) && visible == f->visible && opaque == f->opaque) return 1;      // Darling says it before each frame
        f->place = place; f->clip = clip; f->visible = visible; f->opaque = opaque;
    }
    if (w && op != WIN_SURFACE_SET) { std::erase(w->surfaces, f); if (op == WIN_SURFACE_FRONT) w->surfaces.push_back(f); }
    if (op == WIN_SURFACE_FREE) surfaces.erase(i), f->visible = false;
    if (w && f->width) { RECT now = f->visible ? f->place : RECT{}; UnionRect(&now, &now, &was); GdiFlush(); compose(w, now); show_changes(w, now); }
    if (op == WIN_SURFACE_FREE) { if (w && w->surfaces.empty()) w->own.clear(); delete f; }
    return 1;
}
}

bool surface_size(u64 id, int &width, int &height) {
    std::lock_guard g(windows_lock); auto i = surfaces.find(id); if (i == surfaces.end()) return false;
    RECT &r = i->second->place; width = std::max(r.right - r.left, 1l); height = std::max(r.bottom - r.top, 1l); return true;
}
i64 surface_cost() { return cost; }
void surface_show(u64 id, int width, int height, const u32 *pixels, bool opaque, const std::vector<FilmHole> &holes) {
    u64 began = clock_ns(1); std::lock_guard g(windows_lock); auto i = surfaces.find(id); if (i == surfaces.end()) return;
    Surface *f = i->second; int from = 0, to = height; size_t row = (size_t)width * 4;            // the rows that changed, counted from the bottom
    bool same = holes.size() == f->films.size() && (holes.empty() || !memcmp(holes.data(), f->films.data(), holes.size() * sizeof(FilmHole))); if (!same) f->films = holes;
    if (same && f->width == width && f->height == height && (f->opaque || !opaque)) {
        while (from < to && !memcmp(&f->pixels[(size_t)from * width], pixels + (size_t)from * width, row)) from++;
        while (to > from && !memcmp(&f->pixels[(size_t)(to - 1) * width], pixels + (size_t)(to - 1) * width, row)) to--;
        if (from == to) return;
    }
    f->pixels.resize((size_t)width * height); f->width = width; f->height = height; f->opaque |= opaque; bool seen = f->window && f->visible; if (seen) GdiFlush();
    static const bool whole = GetEnvironmentVariableA("CIDER_WHOLE_PICTURES", 0, 0) != 0;        // for comparison
    int some = whole || f->place.right - f->place.left > width || f->place.bottom - f->place.top > height ? to - from : 48;      // rows at a time: they are still in the processor's cache when they go on into the window's picture. missing() looks at all of them
    for (int low = from, high; low < to; low = high) {
        high = std::min(to, low + some); memcpy(&f->pixels[(size_t)low * width], pixels + (size_t)low * width, (high - low) * row);
        if (seen) { RECT r = f->place; r.bottom = std::min(r.bottom, f->place.top + height - low); r.top += height - high; compose(f->window, r); }
    }
    if (seen) { RECT r = f->place; r.bottom = std::min(r.bottom, f->place.top + height - from); r.top += height - to; profile_frame(r.top, r.bottom); showing = began; show_changes(f->window, r); }
}

u64 window_call(u32 op, u64 arguments) {
    static int fd = -1; win_call &c = *(win_call *)arguments;
    if (op == WIN_START) {
        if (fd >= 0) return fd;
        fd = fd_put(signal_file = io_event(), true); HANDLE ready = CreateEventW(0, 0, 0, 0);
        CloseHandle(CreateThread(0, 0, windows_main, ready, 0, 0)); WaitForSingleObject(ready, INFINITE); CloseHandle(ready); return fd;
    }
    if (op == WIN_EVENTS) {
        std::lock_guard g(queue_lock); i64 n = 0; for (; n < c.a && !queue.empty(); n++) { ((win_event *)c.p)[n] = queue.front(); queue.pop_front(); }
        if (queue.empty()) { IoLock io; signal_file->count = 0; } return n;
    }
    if (op == WIN_ADDRESS) {
        std::lock_guard g(queue_lock); if (addresses.empty()) return 0; auto a = addresses.front(); i64 n = std::min((i64)a.size(), c.a);
        memcpy(c.p, a.data(), n * 2); addresses.pop_front(); return n;
    }
    if (op == WIN_PRESENT) return present(c);
    if (op == WIN_READ) return read_text(*(win_read *)c.p);      // on the thread that asks: the windows go on
    if (op == WIN_PASSKEYS || op == WIN_PASSKEY || op == WIN_PASSKEY_END) {      // for Safari itself, which has checked who asks; never for the programs that run pages
        static bool safari = exe_path.find(".app/Contents/MacOS/Safari") != std::string::npos; if (!safari) return 0; if (op == WIN_PASSKEYS) return passkeys_able(); if (op == WIN_PASSKEY_END) { passkey_cancel(c.a); return 1; }
        { std::lock_guard g(windows_lock); auto i = windows.find((HWND)c.window); if (i == windows.end() || !i->second->wanted) return PASSKEY_REFUSED; } return passkey((HWND)c.window, c.a, *(win_passkey *)c.p, background);
    }
    if (op == WIN_LOCK) {                               // Windows' own store for programs' secrets (DPAPI), tied to the user's Windows account
        auto &l = *(win_lock *)c.p; DATA_BLOB in{(DWORD)l.size, (BYTE *)l.in}, out{}; if (l.size < 0 || l.size > 1 << 20) return -1;
        if (!(c.a ? CryptProtectData(&in, L"Cider", 0, 0, 0, CRYPTPROTECT_UI_FORBIDDEN, &out) : CryptUnprotectData(&in, 0, 0, 0, 0, CRYPTPROTECT_UI_FORBIDDEN, &out))) return -1;
        i64 n = out.cbData <= l.room ? out.cbData : -1; if (n >= 0) memcpy(l.out, out.pbData, n); SecureZeroMemory(out.pbData, out.cbData); LocalFree(out.pbData); return n;
    }
    if (op == WIN_DROP) return drop_data(c.b, c.p, c.a);
    if (op == WIN_DROP_ANSWER) { drop_answer(c.a, c.b); return 1; }
    if (op == WIN_DRAG_OUT) return SendMessageW(control, M_CALL, op, (LPARAM)&c);
    if (op == WIN_DARK) return dark_look();
    if (op == WIN_DUE) return picture_due(c.rect.x);
    if (op == WIN_CLOCK) {
        DWM_TIMING_INFO i{}; i.cbSize = sizeof i; if (DwmGetCompositionTimingInfo(0, &i) || !i.qpcRefreshPeriod) return 0; LARGE_INTEGER f, q; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&q);
        ((double *)c.p)[0] = clock_ns(1) / 1e9 - (double)(q.QuadPart - (i64)i.qpcVBlank) / f.QuadPart; ((double *)c.p)[1] = i.rateRefresh.uiNumerator ? (double)i.rateRefresh.uiDenominator / i.rateRefresh.uiNumerator : (double)i.qpcRefreshPeriod / f.QuadPart; return 1;
    }
    if (op >= WIN_SURFACE) return surface(op, c);
    if (op == WIN_KEYS) return call(op, c);             // asked at each drawing of a menu; needs no window
    return SendMessageW(control, M_CALL, op, (LPARAM)&c);
}
std::string clip_html(const std::string &html) { return html_format(html); }
std::string clip_files(void *h) { return file_list((HDROP)h); }
std::string clip_html_part(const std::string &s) { return html_part(s); }
void drop_event(HWND h, int code, POINT screen, int allowed, int number) {
    auto i = windows.find(h); if (i == windows.end()) return; Win *w = i->second; POINT p = inside(w, screen); auto e = event(WE_DROP, w, code); e.count = number; e.buttons = allowed; e.rect = to_points(screen); e.wx = p.x / w->scale; e.wy = p.y / w->scale; post(e);
}
bool own_window_at(POINT p) {
    if (background) { for (auto &[h, w] : windows) if (RECT r; !(w->style & WS_MAC_CLICK_THROUGH) && IsWindowVisible(h) && GetWindowRect(h, &r) && PtInRect(&r, p)) return true; return false; }      // a test's windows lie behind others
    DWORD id = 0; if (HWND h = WindowFromPoint(p)) GetWindowThreadProcessId(h, &id); return id == GetCurrentProcessId();
}
void drag_moved(POINT p) { static POINT last{INT_MIN}; if (p.x == last.x && p.y == last.y) return; last = p; if (auto i = windows.find(dragged_from); i != windows.end()) mouse(i->second, p, -1, 0); }
void note_clicked(i64 id) { post(event(WE_NOTE, nullptr, (int)id)); }
