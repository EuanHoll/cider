// The mouse and the keyboard: Windows' messages as the Mac's events.
#include "window_state.h"

namespace ui {

// ---- the mouse ----
void mouse(Win *w, POINT screen, int button, int count) {
    POINT p = inside(w, screen);
    auto e = event(WE_MOUSE, w, button);
    e.count = count;
    e.rect = to_points(screen);
    e.wx = p.x / w->scale;
    e.wy = p.y / w->scale;
    if (button >= 0 && count) {
        e.first = w->activating;
        w->activating = false;
    }
    post(e);
}

void mouse_button(Win *w, POINT at, int button, bool down) {
    if (down) {
        DWORD now = GetMessageTime();
        bool again = button == click_button && now - click_time <= GetDoubleClickTime() &&
                     abs(at.x - click_at.x) <= GetSystemMetrics(SM_CXDOUBLECLK) &&
                     abs(at.y - click_at.y) <= GetSystemMetrics(SM_CYDOUBLECLK);
        clicks = again ? clicks + 1 : 1;
        click_button = button;
        click_time = now;
        click_at = at;
        if (!buttons) SetCapture(w->h);
        buttons |= 1 << button;
    } else {
        if (!(buttons & 1 << button)) return;
        buttons &= ~(1 << button);
        if (!buttons && GetCapture() == w->h) ReleaseCapture();
    }
    mouse(w, at, button, down ? clicks : 0);
}

// A press the Mac side cannot see ends its open menus
void click_outside(Win *except) {
    for (auto &[h, w] : windows) {
        if (w != except && (w->style & WS_MAC_MENU) && IsWindowVisible(h)) {
            POINT p;
            GetCursorPos(&p);
            auto e = [&](int n) { mouse(w, p, 0, n); };
            e(1);
            e(0);
            return;
        }
    }
}

LRESULT hit_test(Win *w, POINT screen, LRESULT def) {
    // What is no menu belongs to its window
    if (w->above) {
        POINT c = inside(w, screen);
        return c.x < w->menus * w->scale && c.x > 8 && c.y > 3 ? HTCLIENT : HTTRANSPARENT;
    }
    if (def != HTCLIENT || !(w->style & WS_MAC_TITLED) || w->full) return def;
    POINT c = inside(w, screen);
    double x = c.x / w->scale, y = c.y / w->scale;
    RECT r;
    GetClientRect(w->h, &r);
    double width = r.right / w->scale;
    auto in = [&](win_rect &b) { return b.w > 0 && x >= b.x && x < b.x + b.w && y >= b.y && y < b.y + b.h; };
    if (in(w->buttons[2]) && (w->style & WS_MAC_RESIZE)) return HTMAXBUTTON; // Windows shows its snap layouts there
    if (in(w->buttons[0]) || in(w->buttons[1])) return HTCLIENT;
    if (has_handle(w) && on_handle(w, c)) return HTCAPTION;
    if ((w->style & WS_MAC_RESIZE) && !IsZoomed(w->h) && y + strip(w) / w->scale < 4)
        return x < 8 ? HTTOPLEFT : x > width - 8 ? HTTOPRIGHT : HTTOP;
    return y < w->bar ? HTCAPTION : HTCLIENT;
}

// ---- the keyboard ----
// Windows' Ctrl is the Mac's Command, Alt is Option and the Windows key is Control, so shortcuts are where Windows'
// users expect them. Ctrl+Tab stays Control+Tab.
const u8 mac_keys[0x59] = {0xff, 0x35, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1a, 0x1c, 0x19, 0x1d, 0x1b, 0x18, 0x33,
                           0x30, 0x0c, 0x0d, 0x0e, 0x0f, 0x11, 0x10, 0x20, 0x22, 0x1f, 0x23, 0x21, 0x1e, 0x24, 0x37,
                           0x00, 0x01, 0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x29, 0x27, 0x32, 0x38, 0x2a, 0x06,
                           0x07, 0x08, 0x09, 0x0b, 0x2d, 0x2e, 0x2b, 0x2f, 0x2c, 0x3c, 0x43, 0x3a, 0x31, 0x39, 0x7a,
                           0x78, 0x63, 0x76, 0x60,

                           // By scan code
                           0x61, 0x62, 0x64, 0x65, 0x6d, 0x47, 0x6b, 0x59, 0x5b, 0x5c, 0x4e, 0x56, 0x57, 0x58, 0x45,
                           0x53, 0x54, 0x55, 0x52, 0x41, 0xff, 0xff, 0x0a, 0x67, 0x6f};

int mac_key(u32 scan, bool extended) {
    if (!extended) return scan < sizeof mac_keys && mac_keys[scan] != 0xff ? mac_keys[scan] : -1;
    switch (scan) {
    case 0x1c: return 0x4c;
    case 0x1d: return 0x36;
    case 0x35: return 0x4b;
    case 0x37: return 0x69;
    case 0x38: return 0x3d;
    case 0x45: return 0x47;
    case 0x47: return 0x73;
    case 0x48: return 0x7e;
    case 0x49: return 0x74;
    case 0x4b: return 0x7b;
    case 0x4d: return 0x7c;
    case 0x4f: return 0x77;
    case 0x50: return 0x7d;
    case 0x51: return 0x79;
    case 0x52: return 0x72;
    case 0x53: return 0x75;
    case 0x5b: return 0x3b;
    case 0x5c: return 0x3e;
    case 0x5d: return 0x6e;
    }
    return -1;
}

u32 modifier_bit(int key) {
    switch (key) {
    case 0x38: return 2;
    case 0x3c: return 4;
    case 0x37: return 8;
    case 0x36: return 0x10;
    case 0x3a: return 0x20;
    case 0x3d: return 0x40;
    case 0x3b: return 1;
    case 0x3e: return 0x2000;
    }
    return 0;
}

// The real keys, after events that this thread did not see
void read_modifiers(Win *w) {
    // A test's own messages count
    INPUT_MESSAGE_SOURCE s{};
    if (background || !GetCurrentInputMessageSource(&s) || s.deviceType == IMDT_UNAVAILABLE) return;
    auto down = [](int vk) { return (GetKeyState(vk) & 0x8000) != 0; };
    u32 now = down(VK_LSHIFT) * 2 | down(VK_RSHIFT) * 4 | down(VK_LMENU) * 0x20 | down(VK_RMENU) * 0x40 |
              down(VK_LWIN) * 1 | down(VK_RWIN) * 0x2000 | (down(VK_LCONTROL) && !down(VK_RMENU)) * 8 |
              down(VK_RCONTROL) * 0x10;
    if (now != held) {
        held = now;
        post(event(WE_FLAGS, w, 0xffff));
    }
}

u16 function_character(int key) {
    static const std::map<int, u16> c = {{0x7e, 0xf700}, {0x7d, 0xf701}, {0x7b, 0xf702}, {0x7c, 0xf703}, {0x7a, 0xf704},
                                         {0x78, 0xf705}, {0x63, 0xf706}, {0x76, 0xf707}, {0x60, 0xf708}, {0x61, 0xf709},
                                         {0x62, 0xf70a}, {0x64, 0xf70b}, {0x65, 0xf70c}, {0x6d, 0xf70d}, {0x67, 0xf70e},
                                         {0x6f, 0xf70f}, {0x69, 0xf710}, {0x6b, 0xf711}, {0x72, 0xf746}, {0x75, 0xf728},
                                         {0x73, 0xf729}, {0x77, 0xf72b}, {0x74, 0xf72c}, {0x79, 0xf72d}, {0x33, 0x7f},
                                         {0x35, 0x1b},   {0x24, 0x0d},   {0x4c, 3},      {0x30, 9}};
    auto i = c.find(key);
    return i == c.end() ? 0 : i->second;
}

// false: Windows' business
bool key(Win *w, MSG &m) {
    u32 scan = m.lParam >> 16 & 0xff;
    bool extended = m.lParam >> 24 & 1, down = m.message == WM_KEYDOWN || m.message == WM_SYSKEYDOWN,
         again = down && m.lParam >> 30 & 1;
    int vk = (int)m.wParam;
    if (vk == VK_PROCESSKEY || vk == VK_PACKET) return false;
    if (!scan) {
        u32 s = MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX);
        scan = s & 0xff;
        extended = s >> 8 == 0xe0;
    }
    int code = mac_key(scan, extended);
    if (code < 0) return false;
    if (vk == VK_CONTROL && !extended) { // AltGr arrives as Ctrl and Alt: that Ctrl is not a Command
        MSG next;
        if (PeekMessageW(&next, 0, WM_KEYFIRST, WM_KEYLAST, PM_NOREMOVE) && next.wParam == VK_MENU &&
            next.lParam >> 24 & 1 && next.time == m.time)
            return true;
        if (!down && !(held & 8)) return true;
    }
    if (u32 bit = modifier_bit(code)) {
        u32 old = held;
        held = down ? held | bit : held & ~bit;
        if (old != held) post(event(WE_FLAGS, w, code));
        return vk != VK_MENU || down;
    }
    if (code == 0x39) {
        if (down && !again) post(event(WE_FLAGS, w, code));
        return true;
    }
    read_modifiers(w);
    // Alt+F4, Alt+Space
    if (vk == VK_F4 && (held & 0x60) || vk == VK_SPACE && (held & 0x60) && !(held & 0x18)) return false;
    auto e = event(WE_KEY, w, code);
    e.count = down ? 1 + again : 0;
    e.rect = {};
    POINT p;
    GetCursorPos(&p);
    if (!background) e.rect = to_points(p);
    if (vk == VK_TAB && (held & 0x18)) e.flags = e.flags & ~0x100018 | 0x40001;
    // Windows' keys for words, for the ends of a text and for the tabs: on a Mac Option goes by words, Command by
    // lines, and Command up and down goes to the ends.
    if (held & 0x18 && !(held & 0x60)) {
        switch (vk) {
        case VK_BACK:
            if (held & 6) break;
            [[fallthrough]];
        case VK_LEFT:
        case VK_RIGHT:
        case VK_DELETE: e.flags = e.flags & ~0x100018 | 0x80020; break;
        case VK_HOME: e.code = code = 0x7e; break;
        case VK_END: e.code = code = 0x7d; break;
        case VK_PRIOR:
        case VK_NEXT:
            e.code = code = 0x30;
            e.flags = e.flags & ~0x120018 & ~6 | 0x40001 | (vk == VK_PRIOR ? 0x20002 : 0);
            break;
        }
    }
    // back and forward, like the mouse's own buttons for it
    if ((vk == VK_LEFT || vk == VK_RIGHT) && held & 0x60 && !(held & 0x1e)) {
        if (down && !again) {
            for (int n = 1; n >= 0; n--)
                mouse(w, pointer(), vk == VK_LEFT ? 3 : 4, n);
        }
        return true;
    }
    if (u16 c = function_character(code)) {
        e.text[0] = e.plain[0] = code == 0x30 && (held & 6 || vk == VK_PRIOR) ? 0x19 : c;
    } else {
        bool altgr = held & 0x40;
        BYTE state[256]{};
        HKL layout = GetKeyboardLayout(0);
        wchar_t text[16]{};
        if (held & 6) state[VK_SHIFT] = 0x80;
        ToUnicodeEx(vk, scan, state, (wchar_t *)e.plain, 4, 4, layout); // 4: leaves dead keys alone
        state[VK_CAPITAL] = GetKeyState(VK_CAPITAL) & 1;
        state[VK_NUMLOCK] = 1;
        if (altgr) state[VK_CONTROL] = state[VK_MENU] = 0x80;
        if (!down) {
            memcpy(e.text, e.plain, sizeof e.plain);
        } else {
            int n = ToUnicodeEx(vk, scan, state, text, 16, 0, layout);
            if (n < 0) return true;
            memcpy(e.text, text, std::min(n, 15) * 2);
        } // < 0: a dead key, part of the next one
    }
    post(e);
    return true;
}

// The pressed buttons count as released
void capture_lost(Win *w) {
    for (int b = 0; b < 5; b++) {
        if (buttons & 1 << b) {
            buttons &= ~(1 << b);
            POINT p;
            GetCursorPos(&p);
            mouse(w, p, b, 0);
        }
    }
}

void mouse_moved(Win *w, POINT screen, bool pressed) {
    HWND h = w->h;
    if (w->pulled_out) {
        if (!pressed) {
            w->pulled_out = false;
            ReleaseCapture();
        } else if (abs(screen.x - w->pull_from.x) > GetSystemMetrics(SM_CXDRAG) ||
                   abs(screen.y - w->pull_from.y) > GetSystemMetrics(SM_CYDRAG)) {
            pull_out(w, screen);
        }
        return;
    }
    if (!w->tracking) {
        TRACKMOUSEEVENT t = {sizeof t, TME_LEAVE, h, 0};
        w->tracking = background || TrackMouseEvent(&t);
    }
    if (h == last_window && !memcmp(&last_move, &screen, sizeof screen)) return;
    last_window = h;
    last_move = screen;
    watch_strip(w);
    read_modifiers(w);
    mouse(w, screen, -1, 0);
}

// at: on the screen; d: in Windows' parts of a notch
void wheel(Win *w, POINT at, int d, bool upright) {
    read_modifiers(w);
    bool whole = d % WHEEL_DELTA == 0;
    UINT lines = 3;
    SystemParametersInfoW(upright ? SPI_GETWHEELSCROLLLINES : SPI_GETWHEELSCROLLCHARS, 0, &lines, 0);
    if (lines > 20) lines = 20;
    double v = (double)d / WHEEL_DELTA * lines * (whole ? 1 : 16);
    POINT p = inside(w, at);
    auto e = event(WE_WHEEL, w, !whole);
    e.rect = to_points(at);
    e.wx = p.x / w->scale;
    e.wy = p.y / w->scale;
    // Windows' right is the Mac's negative
    if (upright)
        e.dy = v;
    else
        e.dx = -v;
    post(e);
}

// c: UTF-16; the halves of one character come one after the other
void typed(Win *w, u16 c) {
    static u16 high;
    auto e = event(WE_TEXT, w);
    if (IS_HIGH_SURROGATE(c)) {
        high = c;
        return;
    }
    if (IS_LOW_SURROGATE(c)) {
        e.text[0] = high;
        e.text[1] = c;
    } else {
        e.text[0] = c;
    }
    post(e);
}

// where: Windows' name for the part of the window -> whether that is all
bool mouse_on_frame(Win *w, UINT m, WPARAM where, POINT at) {
    // the Mac side's own zoom button, which Windows only knows for the snap layouts
    if (where == HTMAXBUTTON) {
        if (m != WM_NCMOUSEMOVE) {
            mouse_button(w, at, 0, m != WM_NCLBUTTONUP);
            return true;
        }
        TRACKMOUSEEVENT t = {sizeof t, TME_LEAVE | TME_NONCLIENT, w->h, 0};
        TrackMouseEvent(&t);
        if (memcmp(&last_move, &at, sizeof at)) {
            last_move = at;
            mouse(w, at, -1, 0);
        }
        return false;
    }
    if (m == WM_NCMOUSEMOVE) {
        if (w->tracking) {
            w->tracking = false;
            post(event(WE_LEAVE, w));
        }
    } else if (m != WM_NCLBUTTONUP) {
        click_outside(w);
    }
    return false;
}

} // namespace ui
