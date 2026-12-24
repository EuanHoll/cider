// Where windows are and how large: borders, styles, order, focus, the menu strip above a window, full screen, and
// pulling at an edge.
#include "window_state.h"
#include <dwmapi.h>

namespace ui {

// ---- frames ----
// A titled window keeps Windows' own frame at its sides and bottom: it is invisible and there for resizing, outside
// of what the Mac calls the window. Only the title bar goes: the client area starts at the very top, and the Mac side
// draws there.

// How far the window reaches beyond its client area (all positive)
RECT borders(Win *w) {
    RECT r{};
    LONG s = GetWindowLongW(w->h, GWL_STYLE);
    if (!(s & WS_CAPTION) || w->full) return r;
    AdjustWindowRectExForDpi(&r, s, 0, 0, (UINT)lround(w->scale * 96));
    return {-r.left, IsZoomed(w->h) ? -r.left : 0, r.right, r.bottom};
}

// In pixels
int strip_height(const Win *w) { return w->strip ? lround(w->strip_height * w->scale) : 0; }

// How much of it shows, and so how far down the Mac's window is drawn
int strip(const Win *w) { return strips_hide ? w->out : w->full ? 0 : strip_height(w); }

// How far it reaches beyond what the Mac calls the window
RECT around(Win *w) {
    RECT r = borders(w);
    if (!strips_hide) r.top += strip(w);
    return r;
}

// Without its strip
RECT client_on_screen(Win *w) {
    RECT r;
    GetClientRect(w->h, &r);
    MapWindowPoints(w->h, 0, (POINT *)&r, 2);
    if (!strips_hide) r.top = std::min(r.top + strip(w), r.bottom - 1);
    return r;
}

POINT inside(Win *w, POINT screen) {
    ScreenToClient(w->h, &screen);
    screen.y -= strip(w);
    return screen;
}

void read_frame(Win *w);

// It follows its window
void place_strip(Win *w) {
    Win *s = w->strip;
    if (!s) return;
    if (int high = strip_height(w); high && (strips_hide || !w->full)) {
        RECT r;
        GetClientRect(w->h, &r);
        if (s->scale != w->scale) {
            auto e = event(WE_SCALE, s);
            e.dx = s->scale;
            s->scale = w->scale;
            post(e);
        }
        SetWindowPos(s->h, 0, 0, strip(w) - high, r.right, high,
                     SWP_NOZORDER | SWP_NOACTIVATE | (s->wanted ? SWP_SHOWWINDOW : 0));
        read_frame(s);
    } else {
        ShowWindow(s->h, SW_HIDE);
    }
}

// After Windows moved or resized it
void read_frame(Win *w) {
    if (IsIconic(w->h)) return;
    // The Mac side's fractions stay
    RECT r = client_on_screen(w);
    if (EqualRect(&r, &w->px)) return;
    win_rect f = to_points(monitor(MonitorFromWindow(w->h, MONITOR_DEFAULTTONEAREST)), r);
    f.w = (r.right - r.left) / w->scale;
    f.h = (r.bottom - r.top) / w->scale;
    bool size = r.right - r.left != w->px.right - w->px.left || r.bottom - r.top != w->px.bottom - w->px.top;
    if (!size) {
        f.w = w->frame.w;
        f.h = w->frame.h;
    }
    w->px = r;
    w->frame = f;
    if (!w->setting) post(event(WE_FRAME, w, size));
    place_strip(w);
}

// All of a monitor but the taskbar's part
bool fills(win_rect f) {
    auto &m = monitor_of(f);
    win_rect work = to_points(m, m.work);
    auto near_ = [](double a, double b) { return fabs(a - b) < 1; };
    return near_(f.x, work.x) && near_(f.y, work.y) && near_(f.w, work.w) && near_(f.h, work.h);
}

void set_frame(Win *w, win_rect f) {
    if (w->above) return;
    auto &m = monitor_of(f);
    w->setting = true;
    w->frame = f;
    bool fill = fills(f);
    if (!w->full && !IsZoomed(w->h) == fill && IsWindowVisible(w->h) && (w->style & WS_MAC_RESIZE)) {
        // The Mac's zoomed frame is Windows' maximised window: snapping, restoring and the taskbar then work as for
        // other programs.
        w->quiet = GetForegroundWindow() != w->h;
        ShowWindow(w->h, fill ? SW_MAXIMIZE : SW_SHOWNOACTIVATE);
        w->quiet = false;
    }
    // Twice if that changes the scale, and so the borders
    if (!fill || !IsZoomed(w->h)) {
        for (int i = 0; i < 2; i++) {
            POINT p = {m.px.left + lround((f.x - m.x) * m.scale), m.px.top + lround((f.y - m.y) * m.scale)};
            RECT r = {p.x, p.y, p.x + std::max(1l, lround(f.w * m.scale)), p.y + std::max(1l, lround(f.h * m.scale))},
                 b = around(w);
            double was = w->scale;
            // The strip stays on the screen
            if (int over = m.work.top - (r.top - b.top); w->strip && !strips_hide && over > 0) OffsetRect(&r, 0, over);
            w->px = r;
            SetWindowPos(w->h, 0, r.left - b.left, r.top - b.top, r.right - r.left + b.left + b.right,
                         r.bottom - r.top + b.top + b.bottom, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
            if (w->scale == was) break;
        }
    }
    w->setting = false;
    read_frame(w);
}

void set_style(Win *w, int s) {
    if (w->above) {
        w->style = s;
        return;
    }
    // The client area moves until its frame is set again
    win_rect frame = w->frame;
    bool setting = w->setting;
    w->setting = true;
    w->style = s;
    LONG st = WS_CLIPCHILDREN | WS_CLIPSIBLINGS, ex = 0;
    if ((s & WS_MAC_TITLED) && !w->full) {
        st |= WS_CAPTION | WS_SYSMENU | (s & WS_MAC_MINIMIZE ? WS_MINIMIZEBOX : 0) |
              (s & WS_MAC_RESIZE ? WS_THICKFRAME | WS_MAXIMIZEBOX : 0);
    } else {
        st |= WS_POPUP;
    }
    if (s & WS_MAC_POPUP || background) ex |= WS_EX_NOACTIVATE;
    if (s & (WS_MAC_POPUP | WS_MAC_TOOL))
        ex |= WS_EX_TOOLWINDOW;
    else
        ex |= WS_EX_APPWINDOW;
    if (s & WS_MAC_CLICK_THROUGH) ex |= WS_EX_TRANSPARENT | WS_EX_LAYERED;
    if (w->alpha < 1) ex |= WS_EX_LAYERED;
    LONG now = GetWindowLongW(w->h, GWL_STYLE), now_ex = GetWindowLongW(w->h, GWL_EXSTYLE);
    st |= now & (WS_VISIBLE | WS_MINIMIZE | WS_MAXIMIZE);
    ex |= now_ex & WS_EX_TOPMOST;
    if (st != now) SetWindowLongW(w->h, GWL_STYLE, st);
    if ((ex ^ now_ex) & ~WS_EX_WINDOWEDGE) SetWindowLongW(w->h, GWL_EXSTYLE, ex);
    if (ex & WS_EX_LAYERED) SetLayeredWindowAttributes(w->h, 0, (BYTE)lround(w->alpha * 255), LWA_ALPHA);
    bool top = s & WS_MAC_TOPMOST && !background;
    if (top != !!(now_ex & WS_EX_TOPMOST))
        SetWindowPos(w->h, top ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    // Rounded windows also get Windows' shadow
    int round = w->full                              ? DWMWCP_DONOTROUND
                : s & (WS_MAC_TITLED | WS_MAC_ROUND) ? DWMWCP_ROUND
                : s & WS_MAC_SMALL_ROUND             ? DWMWCP_ROUNDSMALL
                                                     : DWMWCP_DONOTROUND;
    DwmSetWindowAttribute(w->h, DWMWA_WINDOW_CORNER_PREFERENCE, &round, sizeof round);
    // Keeps the frame's line and shadow at the top
    MARGINS edge = {0, 0, s & WS_MAC_TITLED && !w->full ? 1 : 0, 0};
    DwmExtendFrameIntoClientArea(w->h, &edge);
    HRGN none = CreateRectRgn(0, 0, -1, -1);
    DWM_BLURBEHIND blur = {DWM_BB_ENABLE | DWM_BB_BLURREGION, !!(s & WS_MAC_ALPHA), none, 0};
    // Blurs nothing, but makes Windows respect the pixels' alpha
    DwmEnableBlurBehindWindow(w->h, &blur);
    DeleteObject(none);
    if (st != now) {
        SetWindowPos(w->h, 0, 0, 0, 0, 0, SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
        if (!w->full && !IsZoomed(w->h)) set_frame(w, frame);
    }
    w->setting = setting;
}

// Tests stay behind the user's windows, but among each other their windows are in the order that the user would see.
HWND front_of_ours(HWND but) {
    for (HWND n = GetTopWindow(0); n; n = GetWindow(n, GW_HWNDNEXT)) {
        if (auto i = windows.find(n);
            n != but && i != windows.end() && IsWindowVisible(n) && !(i->second->style & WS_MAC_TOPMOST))
            return n;
    }
    return 0;
}

void to_front(HWND h, UINT more) {
    const UINT f = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | more;
    if (HWND top = front_of_ours(h); !top)
        SetWindowPos(h, HWND_BOTTOM, 0, 0, 0, 0, f);
    else if (HWND above = GetWindow(top, GW_HWNDPREV); above != h)
        SetWindowPos(h, above ? above : HWND_TOP, 0, 0, 0, 0, f);
}

void focus(Win *w) {
    if (background) {
        to_front(w->h);
        if (focused == w->h) return;
        HWND old = focused;
        focused = w->h;
        if (windows.count(old)) post(event(WE_FOCUS, windows[old], 0));
        post(event(WE_FOCUS, w, 1));
        return;
    }
    if (IsIconic(w->h)) ShowWindow(w->h, SW_RESTORE);
    static bool had;
    if (SetForegroundWindow(w->h) || GetForegroundWindow() == w->h) had = true;
    SetFocus(w->h);
    // The first window, and Windows keeps the keyboard where it is: the window is at least seen, not under another
    // program's
    if (!had) {
        had = true;
        for (HWND z : {HWND_TOPMOST, HWND_NOTOPMOST})
            SetWindowPos(w->h, z, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
}

// Once there is something to see
void show(Win *w) {
    KillTimer(w->h, 1);
    if (!w->wanted) return;
    if (!IsWindowVisible(w->h)) {
        // It was maximised when the program ended: so again, with a smaller size to go back to
        if (win_rect f = w->frame;
            !w->full && w->style & WS_MAC_RESIZE && w->style & WS_MAC_TITLED && !w->above && fills(f)) {
            win_rect less = {0, 0, std::min(1200.0, f.w * .8), std::min(900.0, f.h * .8)};
            less.x = f.x + (f.w - less.w) / 2;
            less.y = f.y + (f.h - less.h) / 2;
            w->setting = true;
            set_frame(w, less);
            w->setting = true;
            w->quiet = true;
            ShowWindow(w->h, SW_MAXIMIZE);
            w->quiet = false;
            w->setting = false;
            read_frame(w);
        } else {
            ShowWindow(w->h, SW_SHOWNA);
        }
        if (background && (w->style & WS_MAC_TOPMOST || !front_of_ours(w->h))) to_front(w->h);
    }
    if (w->want_focus) {
        w->want_focus = false;
        focus(w);
    }
}

// A hidden strip leaves a small handle in the middle of the window's top. Resting there pulls it out, which moves the
// window's picture down, as a Mac does in full screen. The rest of the top is for moving the window.
POINT pointer() {
    POINT p = last_move;
    if (!background) GetCursorPos(&p);
    return p;
}

RECT handle(Win *w) {
    RECT r;
    GetClientRect(w->h, &r);
    LONG c = r.right / 2, half = lround(60 * w->scale);
    return {c - half, 0, c + half, lround(8 * w->scale)};
}

bool has_handle(Win *w) { return strips_hide && w->strip && !w->out; }

bool on_handle(Win *w, POINT p) {
    RECT r = handle(w);
    return p.x >= r.left && p.x < r.right && p.y >= -2 && p.y < r.bottom;
}

bool at_strip(Win *w) {
    POINT p = pointer();
    ScreenToClient(w->h, &p);
    if (!w->pulled) return on_handle(w, p);
    RECT r;
    GetClientRect(w->h, &r);
    return p.x >= 0 && p.x < r.right && p.y >= -2 && p.y < strip_height(w) + lround(8 * w->scale);
}

// Onto the window's own picture, darker under the pointer
void paint_handle(Win *w, HDC dc) {
    RECT r = handle(w);
    int W = r.right - r.left, H = r.bottom;
    if (r.left < 0 || r.right > w->width || H > w->height) return;
    std::vector<u32> px(W * H);
    double k = w->scale, half = (w->hot ? 26 : 18) * k, radius = 1.75 * k, y0 = 3.75 * k;
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            u32 c = w->bits[(size_t)y * w->width + r.left + x];
            double d = hypot(std::max(0.0, fabs(x + .5 - W / 2.0) - half), y + .5 - y0) - radius,
                   a = std::clamp(.5 - d, 0.0, 1.0) * (w->hot ? .6 : .3);
            u32 ink = (c >> 8 & 255) > 110 ? 0 : 255, o = 0;
            for (int i = 0; i < 24; i += 8)
                o |= (u32)lround((c >> i & 255) * (1 - a) + ink * a) << i;
            px[y * W + x] = o;
        }
    }
    BITMAPINFOHEADER head = {sizeof head, W, -H, 1, 32};
    SetDIBitsToDevice(dc, r.left, 0, W, H, 0, 0, 0, H, px.data(), (BITMAPINFO *)&head, DIB_RGB_COLORS);
    ExcludeClipRect(dc, r.left, 0, r.right, H);
}

bool menu_open() {
    for (auto &[h, w] : windows)
        if ((w->style & WS_MAC_MENU) && IsWindowVisible(h)) return true;
    return false;
}

void watch_strip(Win *w, bool left) {
    bool hot = !left && has_handle(w) && !buttons && !w->looping && at_strip(w);
    if (hot == w->hot) return;
    w->hot = hot;
    RECT r = handle(w);
    InvalidateRect(w->h, &r, FALSE);
    if (hot) SetTimer(w->h, 3, 200, 0);
}

void move_strip(Win *w, UINT_PTR timer) {
    if (timer == 3) { // was it a rest or a passage? later: is the pointer still there?
        bool stay = w->strip && !w->looping && (at_strip(w) || w->pulled && (buttons || menu_open()));
        if (stay == w->pulled) {
            if (!stay) KillTimer(w->h, 3);
            return;
        }
        w->pulled = stay;
        w->hot = false;
        SetTimer(w->h, 2, 10, 0);
        if (stay)
            SetTimer(w->h, 3, 300, 0);
        else
            KillTimer(w->h, 3);
        return;
    }
    int high = strip_height(w), step = std::max(1, high / 6), to = w->pulled ? high : 0;
    w->out = w->out < to ? std::min(to, w->out + step) : std::max(to, w->out - step);
    if (w->out == to) KillTimer(w->h, 2);
    place_strip(w);
    RedrawWindow(w->h, 0, 0, RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN);
}

void set_strip(Win *w, Win *s) {
    w->out = 0;
    w->pulled = false;
    if (Win *old = w->strip; old && old != s) {
        w->strip = old->above = nullptr;
        ShowWindow(old->h, SW_HIDE);
        SetParent(old->h, 0);
    }
    if (s && !s->above) {
        SetWindowLongW(s->h, GWL_STYLE, WS_CHILD | WS_CLIPSIBLINGS);
        SetWindowLongW(s->h, GWL_EXSTYLE, 0);
        SetParent(s->h, w->h);
        s->above = w;
    }
    w->strip = s;
    if (!IsZoomed(w->h) && !w->full) set_frame(w, w->frame);
    w->px = {};
    read_frame(w);
    InvalidateRect(w->h, 0, FALSE);
}

void set_full(Win *w, bool on) {
    if (w->full == on) return;
    if (on) {
        w->before.length = sizeof w->before;
        GetWindowPlacement(w->h, &w->before);
    }
    w->full = on;
    set_style(w, w->style);
    if (on) {
        RECT r = monitor(MonitorFromWindow(w->h, MONITOR_DEFAULTTONEAREST)).px;
        SetWindowPos(w->h, 0, r.left, r.top, r.right - r.left, r.bottom - r.top,
                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    } else {
        SetWindowPlacement(w->h, &w->before);
    }
    read_frame(w);
    post(event(WE_FULLSCREEN, w, on));
}

// A maximised window that is pulled by its bar gets its size back under the pointer, at the same part of its width,
// and goes on from there.
void pull_out(Win *w, POINT at) {
    w->pulled_out = false;
    ReleaseCapture();
    RECT z, n;
    GetWindowRect(w->h, &z);
    WINDOWPLACEMENT p{sizeof p};
    GetWindowPlacement(w->h, &p);
    n = p.rcNormalPosition;
    LONG wide = n.right - n.left, high = n.bottom - n.top;
    LONG left = at.x - (LONG)((i64)(at.x - z.left) * wide / std::max(1l, z.right - z.left)),
         top = at.y - std::min(at.y - client_on_screen(w).top, high - 1);
    p.showCmd = SW_SHOWNOACTIVATE;
    p.rcNormalPosition = {left, top, left + wide, top + high};
    w->quiet = GetForegroundWindow() != w->h;
    SetWindowPlacement(w->h, &p);
    w->quiet = false;
    // The placement does not count the taskbar's part
    SetWindowPos(w->h, 0, left, top, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    w->looping = true;
    PostMessageW(w->h, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0);
}

// ---- messages ----
// While the user pulls an edge, the window and its picture change at once, as on a Mac: Safari is told of the new
// size first, and the window gets it when its picture is there (step_together). That is good for as long as Safari
// needs no more than two or three refreshes for one. Where it takes longer (apart: until it is clearly quick again,
// so that the two ways do not take turns) the window follows the mouse at each refresh, whatever Safari does: until
// its next picture comes the last one stays at the top left, and what is new beside it gets the colour that most of
// its edge has. A step comes right after a refresh, so that Windows never shows the new size without its picture.

// close: only if there are fewer milliseconds until then
void wait_for_refresh(int close) {
    DWM_TIMING_INFO i{};
    i.cbSize = sizeof i;
    if (DwmGetCompositionTimingInfo(0, &i) || !i.qpcRefreshPeriod) return;
    LARGE_INTEGER f, q, t;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&q);
    i64 since = (q.QuadPart - (i64)i.qpcVBlank) % (i64)i.qpcRefreshPeriod;
    if (since < 0) since += i.qpcRefreshPeriod;
    if (close && ((i64)i.qpcRefreshPeriod - since) * 1000 > close * f.QuadPart) return;
    static HANDLE timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    t.QuadPart = -(((i64)i.qpcRefreshPeriod - since) * 10000000 / f.QuadPart + 2000);
    SetWaitableTimer(timer, &t, 0, 0, 0, FALSE);
    // The Mac side's calls are answered meanwhile
    while (MsgWaitForMultipleObjectsEx(1, &timer, 50, QS_SENDMESSAGE, 0) == WAIT_OBJECT_0 + 1) {
        MSG m;
        PeekMessageW(&m, 0, 0, 0, PM_NOREMOVE | PM_QS_SENDMESSAGE);
    }
}

HANDLE pictured = CreateEventW(0, 0, 0, 0);

// Windows is about to give the window this place
void step_together(Win *w, const WINDOWPOS &p) {
    w->together = false;
    if (p.flags & SWP_NOSIZE || IsIconic(w->h) || w->setting || !w->bits) return;
    RECT b = borders(w), r = {p.x + b.left, p.y + b.top, p.x + p.cx - b.right, p.y + p.cy - b.bottom};
    if (!strips_hide) r.top += strip(w);
    SIZE n = {r.right - r.left, r.bottom - r.top};
    if (n.cx < 1 || n.cy < 1 || n.cx == w->px.right - w->px.left && n.cy == w->px.bottom - w->px.top) return;
    bool quick;
    {
        std::lock_guard g(windows_lock);
        quick = !w->apart;
        if (quick || !w->asked_at) {
            w->asked = n;
            w->asked_at = clock_ns(1);
        }
    }
    if (!quick) return;
    bool late = true;
    ResetEvent(pictured);
    w->together = w->grown = true;
    w->px = r;
    w->frame = to_points(monitor(MonitorFromRect(&r, MONITOR_DEFAULTTONEAREST)), r);
    w->frame.w = n.cx / w->scale;
    w->frame.h = n.cy / w->scale;
    post(event(WE_FRAME, w, 1));
    for (u64 end = clock_ns(1) + QUICK, now; (now = clock_ns(1)) < end;) {
        DWORD got = MsgWaitForMultipleObjectsEx(1, &pictured, (DWORD)((end - now) / 1000000 + 1), QS_SENDMESSAGE, 0);
        if (got != WAIT_OBJECT_0 + 1) {
            late = got != WAIT_OBJECT_0;
            break;
        }
        MSG m;
        PeekMessageW(&m, 0, 0, 0, PM_NOREMOVE | PM_QS_SENDMESSAGE);
    }
    if (std::lock_guard g(windows_lock); late) {
        w->took = (w->took * 2 + QUICK * 2) / 3;
        if (w->took > QUICK) w->apart = true;
        return;
    }
    wait_for_refresh(4);
}

} // namespace ui
