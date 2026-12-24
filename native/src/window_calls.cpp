// What the Mac side asks of the windows' thread (window.h).
#include "window_state.h"
#include <objbase.h>
#include <shlobj.h>
#include <thread>

namespace ui {

// ---- the Mac side's calls, on the windows' thread ----
HCURSOR make_cursor(const win_call &c) {
    static const wchar_t *const shapes[] = {IDC_ARROW,    IDC_IBEAM,    IDC_IBEAM,    IDC_CROSS,       IDC_SIZEALL,
                                            IDC_HAND,     IDC_HAND,     IDC_CROSS,    IDC_CROSS,       IDC_SIZENS,
                                            IDC_SIZENS,   IDC_SIZEWE,   IDC_SIZEWE,   IDC_SIZEWE,      IDC_SIZENS,
                                            IDC_SIZENWSE, IDC_SIZENESW, IDC_SIZENWSE, IDC_SIZENESW,    IDC_SIZENWSE,
                                            IDC_SIZENESW, IDC_WAIT,     IDC_HELP,     IDC_APPSTARTING, IDC_NO};
    if (c.a >= 0) return LoadCursorW(0, shapes[c.a < 25 ? c.a : 0]);
    if (c.a == -1 || !c.p) return 0;
    int w = (int)c.b, h = (int)(c.b >> 32);
    HBITMAP color = CreateBitmap(w, h, 1, 32, c.p), mask = CreateBitmap(w, h, 1, 1, 0);
    ICONINFO i = {FALSE, (DWORD)c.rect.x, (DWORD)c.rect.y, mask, color};
    HCURSOR r = CreateIconIndirect(&i);
    DeleteObject(color);
    DeleteObject(mask);
    return r;
}

// CIDER_LOOK: dark, light, or a file: dark while it is there. Tests are light without it, so that their pictures stay
// the same
bool dark_look() {
    wchar_t s[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"CIDER_LOOK", s, MAX_PATH);
    if (n && n < MAX_PATH)
        return !lstrcmpiW(s, L"dark") || lstrcmpiW(s, L"light") && GetFileAttributesW(s) != INVALID_FILE_ATTRIBUTES;
    DWORD light = 1, size = sizeof light;
    if (background) return false;
    return !RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                         L"AppsUseLightTheme", RRF_RT_REG_DWORD, 0, &light, &size) &&
           !light;
}

int list_screens(win_screen *to, i64 room) {
    int n = 0;
    for (auto &m : monitors) {
        if (n < room) {
            win_screen &s = to[n++];
            s = {to_points(m, m.px),
                 to_points(m, m.work),
                 m.scale,
                 m.hz,
                 m.id,
                 (u32)(m.px.right - m.px.left),
                 (u32)(m.px.bottom - m.px.top),
                 {}};
            memcpy(s.name, m.name, sizeof s.name);
        }
    }
    return n;
}

// what: 0 only asks whether the pointer has left the program's windows
bool start_drag_out(win_drag *what) {
    if (dragged_from) return true;
    HWND from = GetCapture();
    if (background) from = focused;
    if (!(buttons & 1) || !windows.count(from) || own_window_at(pointer())) return false;
    if (!what) return true;
    if (!drag_take(*what)) return false;
    dragged_from = from;
    PostMessageW(control, M_DRAG, 0, 0);
    return true;
}

i64 create_window(win_rect frame, int style) {
    Win *w = new Win;
    w->frame = frame;
    w->scale = monitor_of(frame).scale;
    w->h = CreateWindowExW(style & WS_MAC_POPUP || background ? WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW : 0, L"cider", L"",
                           WS_POPUP, 0, 0, 1, 1, 0, 0, GetModuleHandleW(0), 0);
    if (!w->h) {
        delete w;
        return 0;
    }
    {
        std::lock_guard g(windows_lock);
        windows[w->h] = w;
    }
    w->setting = true;
    SetWindowLongPtrW(w->h, GWLP_USERDATA, (LONG_PTR)w);
    set_style(w, style);
    set_frame(w, frame);
    if (background) to_front(w->h);
    return (i64)w->h;
}

void set_cursor(const win_call &c) {
    HCURSOR old = cursor;
    bool own = c.a == -2;
    static bool owned;
    cursor = make_cursor(c);
    POINT p;
    GetCursorPos(&p);
    HWND over = WindowFromPoint(p);
    if (windows.count(over) && SendMessageW(over, WM_NCHITTEST, 0, MAKELPARAM(p.x, p.y)) == HTCLIENT) SetCursor(cursor);
    if (owned) DestroyCursor(old);
    owned = own;
}

// -> the pressed buttons
i64 read_pointer(double *at, bool move) {
    POINT p;
    if (move) {
        p = to_pixels(at[0], at[1]);
        return SetCursorPos(p.x, p.y);
    }
    p = pointer();
    win_rect r = to_points(p);
    at[0] = r.x;
    at[1] = r.y;
    return buttons;
}

// A bit for each Mac key that is down
void read_keys(u8 *bits) {
    memset(bits, 0, 32);
    if (background || !focused) return;
    for (int vk = 8; vk < 256; vk++) {
        if (GetAsyncKeyState(vk) & 0x8000) {
            u32 s = MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX);
            int k = mac_key(s & 0xff, s >> 8 == 0xe0);
            if (k >= 0) bits[k / 8] |= 1 << k % 8;
        }
    }
}

// From front to back
int list_windows(u64 *to, i64 room) {
    int n = 0;
    for (HWND h = GetTopWindow(0); h && n < room; h = GetWindow(h, GW_HWNDNEXT))
        if (windows.count(h) && IsWindowVisible(h)) to[n++] = (u64)h;
    return n;
}

// The text follows after the title's zero
void show_note(i64 id, const char *title) {
    HICON icon = 0;
    for (auto &[h, w] : windows) {
        if (w->icon) {
            icon = w->icon;
            break;
        }
    }
    note(id, icon, title, title + strlen(title) + 1, background);
}

// Explorer shows the file in its folder
bool reveal(const char *path) {
    std::wstring file = to_windows(path);
    if (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES) return false;
    if (background) {
        fprintf(stderr, "cider: would show %s\n", wide_to_utf8(file).c_str());
        return true;
    }
    std::thread([file] {
        if (FAILED(CoInitializeEx(0, COINIT_APARTMENTTHREADED))) return;
        if (auto l = ILCreateFromPathW(file.c_str())) {
            SHOpenFolderAndSelectItems(l, 0, 0, 0);
            ILFree(l);
        }
        CoUninitialize();
    }).detach();
    return true;
}

// What a Mac key types, bit 31: a dead key; modifiers: 1 shift, 2 caps lock, 4 option
i64 typed_by(int key, int modifiers) {
    BYTE state[256]{};
    state[VK_SHIFT] = modifiers & 1 ? 0x80 : 0;
    state[VK_CAPITAL] = modifiers & 2 ? 1 : 0;
    if (modifiers & 4) state[VK_CONTROL] = state[VK_MENU] = 0x80;
    HKL layout = GetKeyboardLayout(0);
    for (int s = 1; s < 0x159; s++) {
        if (mac_key(s & 0xff, s >> 8) == key) {
            int vk = MapVirtualKeyExW(s & 0xff | (s >> 8 ? 0xe000 : 0), MAPVK_VSC_TO_VK_EX, layout);
            wchar_t t[4]{};
            if (key >= 0x41 && key <= 0x5c && !(s >> 8)) {
                static const char pad[] = "789-456+1230.";
                return s >= 0x47 && s <= 0x53 ? pad[s - 0x47] : s == 0x37 ? '*' : 0;
            }
            int n = ToUnicodeEx(vk, s & 0xff, state, t, 4, 4, layout);
            return n ? t[0] | (n < 0 ? 0x80000000ll : 0) : 0;
        }
    }
    return 0;
}

// With the program that Windows has for it. On a thread of its own: that can take long
bool open_outside(const std::wstring &what) {
    if (background) {
        fprintf(stderr, "cider: would open %s\n", wide_to_utf8(what).c_str());
        return true;
    }
    std::thread([what] {
        bool com = SUCCEEDED(CoInitializeEx(0, COINIT_APARTMENTTHREADED));
        ShellExecuteW(0, L"open", what.c_str(), 0, 0, SW_SHOWNORMAL);
        if (com) CoUninitialize();
    }).detach();
    return true;
}

// Only these two: other kinds of addresses can start anything
bool write_to(const char *address) {
    if (_strnicmp(address, "mailto:", 7) && _strnicmp(address, "tel:", 4)) return false;
    return open_outside(utf8_to_wide(address));
}

bool open_pdf(const char *path) {
    std::wstring file = to_windows(path);
    if (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES || file.size() < 4 ||
        _wcsicmp(file.c_str() + file.size() - 4, L".pdf"))
        return false;
    return open_outside(file);
}

void destroy(Win *w) {
    HWND h = w->h;
    if (w->above) set_strip(w->above, nullptr);
    if (w->strip) set_strip(w, nullptr);
    {
        std::lock_guard g(windows_lock);
        windows.erase(h);
        for (Surface *f : w->surfaces)
            f->window = 0;
        if (w->dc) {
            DeleteDC(w->dc);
            DeleteObject(w->bitmap);
        }
    }
    if (focused == h) focused = 0;
    if (capture == h) capture = 0;
    SetWindowLongPtrW(h, GWLP_USERDATA, 0);
    film_forget(h);
    if (w->drops) drops_end(h);
    DestroyWindow(h);
    if (w->icon) DestroyIcon(w->icon);
    delete w;
}

void set_wanted(Win *w, bool shown) {
    HWND h = w->h;
    if (shown && !w->drops && !w->above && !(w->style & (WS_MAC_POPUP | WS_MAC_CLICK_THROUGH))) {
        w->drops = true;
        drops_start(h);
    }
    w->wanted = shown;
    if (!shown) {
        w->want_focus = false;
        KillTimer(h, 1);
        ShowWindow(h, SW_HIDE);
        if (background && focused == h) {
            focused = 0;
            for (HWND n = h; (n = GetWindow(n, GW_HWNDNEXT));) {
                if (auto i = windows.find(n);
                    i != windows.end() && IsWindowVisible(n) && !(i->second->style & WS_MAC_POPUP)) {
                    focus(i->second);
                    break;
                }
            }
        }
        return;
    }
    // Rather than an empty window, for a moment
    if (w->bits)
        show(w);
    else
        SetTimer(h, 1, 300, 0);
}

// In front of or behind another window, or all (0)
bool order(Win *w, HWND other, bool front) {
    HWND h = w->h;
    if (w->above) return true;
    HWND after = other && windows.count(other) ? other : 0;
    if (after && front) {
        after = GetWindow(after, GW_HWNDPREV);
        if (after == h) return true;
        if (!after) after = HWND_TOP;
    } else if (!after) {
        after = front ? HWND_TOP : HWND_BOTTOM;
    }
    if (background && after == HWND_TOP) {
        to_front(h, SWP_NOOWNERZORDER);
        return true;
    }
    return SetWindowPos(h, after, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
}

// The pressed button moves the window until it is released
bool start_move(Win *w) {
    HWND h = w->h;
    if (w->full) return true; // stays where it is, as on a Mac
    // It goes on when the pointer moves
    if (IsZoomed(h)) {
        w->pulled_out = true;
        w->pull_from = last_move;
        buttons = 0;
        SetCapture(h);
        return true;
    }
    if (!(GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON) & 0x8000)) return false;
    w->looping = true;
    buttons = 0;
    ReleaseCapture();
    PostMessageW(h, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0);
    return true;
}

void set_icon(Win *w, void *pixels, i64 side) {
    HWND h = w->h;
    win_call i{};
    i.p = pixels;
    i.a = -2;
    i.b = side | side << 32;
    HICON old = w->icon;
    w->icon = make_cursor(i);
    SendMessageW(h, WM_SETICON, ICON_BIG, (LPARAM)w->icon);
    SendMessageW(h, WM_SETICON, ICON_SMALL, (LPARAM)w->icon);
    if (old) DestroyIcon(old);
}

i64 call(int op, win_call &c) {
    switch (op) {
    case WIN_SCREENS: return list_screens((win_screen *)c.p, c.a);
    case WIN_DRAG_OUT: return start_drag_out((win_drag *)c.p);
    case WIN_CREATE: return create_window(c.rect, (int)c.a);
    case WIN_CURSOR: set_cursor(c); return 0;
    case WIN_POINTER: return read_pointer((double *)c.p, c.a);
    case WIN_KEYS: read_keys((u8 *)c.p); return 0;
    case WIN_STACK: return list_windows((u64 *)c.p, c.a);
    case WIN_BEEP: // tests stay silent
        if (!background) MessageBeep(MB_OK);
        return 0;
    case WIN_WRITE_TO: return write_to((char *)c.p);
    case WIN_PDF: return open_pdf((char *)c.p);
    case WIN_NOTE: show_note(c.a, (char *)c.p); return 1;
    case WIN_PLACE: return place((double *)c.p, c.a, background);
    case WIN_FILES: return files_dialog((HWND)c.window, *(win_files *)c.p, background);
    case WIN_FILES_ANSWER: return files_answer(c.a, (char *)c.p, c.b);
    case WIN_REVEAL: return reveal((char *)c.p);
    case WIN_COPY:
    case WIN_PASTE:
    case WIN_CLIPBOARD: return clipboard(op, c);
    case WIN_CHARACTER: return typed_by((int)c.a, (int)c.b);
    }
    auto i = windows.find((HWND)c.window);
    if (i == windows.end()) return 0;
    Win *w = i->second;
    HWND h = w->h;
    switch (op) {
    case WIN_DESTROY: destroy(w); return 1;
    case WIN_STYLE:
        if (c.a != w->style) set_style(w, (int)c.a);
        return 1;
    case WIN_FRAME:
        if (memcmp(&c.rect, &w->frame, sizeof c.rect)) set_frame(w, c.rect);
        return 1;
    case WIN_INFO:
        *(win_info *)c.p = {w->frame, w->scale, w->wanted, IsIconic(h), IsZoomed(h), w->full, focused == h};
        return 1;
    case WIN_SHOW: set_wanted(w, c.a); return 1;
    case WIN_ORDER: return order(w, (HWND)c.a, c.b);
    case WIN_FOCUS:
        if (IsWindowVisible(h))
            focus(w);
        else
            w->want_focus = true;
        return 1;
    case WIN_MINIMIZE:
        ShowWindow(h, c.a          ? background ? SW_SHOWMINNOACTIVE : SW_MINIMIZE
                      : background ? SW_SHOWNOACTIVATE
                                   : SW_RESTORE);
        return 1;
    case WIN_FULLSCREEN: set_full(w, c.a); return 1;
    case WIN_ZOOM:
        if (w->full || !(w->style & WS_MAC_RESIZE) || !IsWindowVisible(h)) return 0;
        w->quiet = GetForegroundWindow() != h;
        ShowWindow(h, !IsZoomed(h) ? SW_MAXIMIZE : w->quiet ? SW_SHOWNOACTIVATE : SW_RESTORE);
        w->quiet = false;
        return 1;
    case WIN_LIMITS: memcpy(w->limits, &c.rect, sizeof w->limits); return 1;
    case WIN_ALPHA:
        w->alpha = std::clamp(c.rect.x, 0.0, 1.0);
        set_style(w, w->style);
        return 1;
    case WIN_TITLE: return SetWindowTextW(h, std::wstring((wchar_t *)c.p, c.a).c_str());
    case WIN_OWNER:
        if (w->above) return 1;
        if (c.a != (i64)h) SetWindowLongPtrW(h, GWLP_HWNDPARENT, windows.count((HWND)c.a) ? c.a : 0);
        return 1;
    case WIN_STRIP: {
        auto s = windows.find((HWND)c.a);
        w->strip_height = c.rect.h;
        if (s != windows.end()) s->second->menus = c.rect.w;
        Win *n = s == windows.end() ? nullptr : s->second;
        if (n != w->strip) set_strip(w, n);
        return 1;
    }
    case WIN_BAR:
        w->bar = c.rect.h;
        memcpy(w->buttons, c.p, sizeof w->buttons);
        return 1;
    case WIN_DRAG: return start_move(w);
    case WIN_ICON: set_icon(w, c.p, c.a); return 1;
    }
    return 0;
}

// ---- dragging to and from other programs (drag.cpp) ----
void drag_out() {
    HWND from = dragged_from;
    int r = drag_run(background);
    auto i = windows.find(from);
    dragged_from = 0;
    Win *w = i == windows.end() ? nullptr : i->second;
    auto e = event(WE_DRAGGED, w, r);
    if (!w) {
        buttons = 0;
        post(e);
        return;
    }
    // Goes on as a drag of the program's own
    if (r == DRAG_BACK &&
        (background || GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON) & 0x8000)) {
        SetCapture(from);
        post(e);
        return;
    }
    post(e);
    if (r == DRAG_ESCAPED) {
        for (int down = 1; down >= 0; down--) {
            auto k = event(WE_KEY, w, 0x35);
            k.count = down;
            k.text[0] = k.plain[0] = 0x1b;
            post(k);
        }
    }
    if (buttons & 1) {
        buttons &= ~1;
        mouse(w, pointer(), 0, 0);
    }
}

} // namespace ui

void drop_event(HWND h, int code, POINT screen, int allowed, int number) {
    auto i = windows.find(h);
    if (i == windows.end()) return;
    Win *w = i->second;
    POINT p = inside(w, screen);
    auto e = event(WE_DROP, w, code);
    e.count = number;
    e.buttons = allowed;
    e.rect = to_points(screen);
    e.wx = p.x / w->scale;
    e.wy = p.y / w->scale;
    post(e);
}

bool own_window_at(POINT p) {
    // A test's windows lie behind others
    if (background) {
        for (auto &[h, w] : windows) {
            if (RECT r;
                !(w->style & WS_MAC_CLICK_THROUGH) && IsWindowVisible(h) && GetWindowRect(h, &r) && PtInRect(&r, p))
                return true;
        }
        return false;
    }
    DWORD id = 0;
    if (HWND h = WindowFromPoint(p)) GetWindowThreadProcessId(h, &id);
    return id == GetCurrentProcessId();
}

void drag_moved(POINT p) {
    static POINT last{INT_MIN};
    if (p.x == last.x && p.y == last.y) return;
    last = p;
    if (auto i = windows.find(dragged_from); i != windows.end()) mouse(i->second, p, -1, 0);
}
