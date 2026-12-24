// What the parts of the windows share: window.cpp (messages), window_calls.cpp (what the Mac side asks for),
// window_frames.cpp (places and sizes), window_screens.cpp, window_input.cpp (mouse and keyboard), window_picture.cpp
// (what the windows show) and clipboard.cpp. All but window_call, present and the surfaces runs on the windows' thread.
#pragma once
#define _WIN32_WINNT 0x0A00
#define UNICODE
#include "host.h"
#include "window.h"
#include <math.h>
#include <shellapi.h>
#include <windowsx.h>

namespace ui {

// pixels: what OpenGL drew last, upside down; films: holes in it
struct Surface {
    struct Win *window;
    RECT place{}, clip{};
    bool visible = false, opaque = false;
    int width = 0, height = 0;
    std::vector<u32> pixels;
    std::vector<FilmHole> films;
};

struct Win {
    // Maximised, and its bar is held
    bool pulled_out = false;
    POINT pull_from{};

    // From back to front; own: the window's picture without them, when there are any
    std::vector<Surface *> surfaces;
    std::vector<u32> own;

    // px: the client area on the screen, which `frame` stands for
    HWND h;
    int style = 0;
    win_rect frame{};
    double scale = 1;
    RECT px{};
    double limits[4]{}, alpha = 1, bar = 0;
    win_rect buttons[3]{};

    // What the window shows
    HDC dc = 0;
    HBITMAP bitmap = 0;
    u32 *bits = nullptr;
    int width = 0, height = 0;

    bool wanted = false, want_focus = false, setting = false, quiet = false, minimized = false, full = false,
         sizing = false, moving = false, looping = false, tracking = false, activating = false, drops = false;

    // The menu strip at the top of this window; above: this is the strip of that window
    Win *strip = nullptr, *above = nullptr;
    double strip_height = 0, menus = 0;

    // How far a hidden strip is out, in pixels; the pointer keeps it out
    int out = 0;
    bool pulled = false, hot = false;

    WINDOWPLACEMENT before{};
    HICON icon = 0;

    // While an edge is pulled: a size that the Mac side was told and has not drawn yet, since when, how long it takes
    // for one (ns); see step_together
    SIZE asked{};
    u64 asked_at = 0, took = 20000000;
    bool together = false, grown = false, apart = false;
};

struct Monitor {
    HMONITOR h;
    RECT px, work;
    double x, y, scale, hz;
    u32 id;
    wchar_t name[64];
};

enum { M_CALL = WM_APP, M_SHOW, M_DRAG };

// window_screens.cpp
void read_monitors();
const Monitor &monitor(HMONITOR h);
win_rect to_points(const Monitor &m, RECT r);
win_rect to_points(POINT p);
const Monitor &monitor_of(win_rect r);
POINT to_pixels(double x, double y);

// window_frames.cpp
RECT borders(Win *w);
int strip(const Win *w);
RECT around(Win *w);
POINT inside(Win *w, POINT screen);
void place_strip(Win *w);
void read_frame(Win *w);
void set_frame(Win *w, win_rect f);
void set_style(Win *w, int s);
void to_front(HWND h, UINT more = 0);
void focus(Win *w);
void show(Win *w);
POINT pointer();
bool has_handle(Win *w);
bool on_handle(Win *w, POINT p);
void paint_handle(Win *w, HDC dc);
void watch_strip(Win *w, bool left = false);
void move_strip(Win *w, UINT_PTR timer);
void set_strip(Win *w, Win *s);
void set_full(Win *w, bool on);
void pull_out(Win *w, POINT at);
void wait_for_refresh(int close = 0);
extern HANDLE pictured;         // set when a picture of the new size is there
constexpr u64 QUICK = 40000000; // ns: a step at an edge waits so long for it
void step_together(Win *w, const WINDOWPOS &p);

// window_input.cpp
void mouse(Win *w, POINT screen, int button, int count);
void mouse_button(Win *w, POINT at, int button, bool down);
void click_outside(Win *except);
LRESULT hit_test(Win *w, POINT screen, LRESULT def);
int mac_key(u32 scan, bool extended);
void read_modifiers(Win *w);
bool key(Win *w, MSG &m);
void capture_lost(Win *w);
void mouse_moved(Win *w, POINT screen, bool pressed);
void wheel(Win *w, POINT at, int d, bool upright);
void typed(Win *w, u16 c);
bool mouse_on_frame(Win *w, UINT m, WPARAM where, POINT at);

// window_picture.cpp
void paint(Win *w);
i64 present(win_call &c);
i64 surface(u32 op, win_call &c);

// clipboard.cpp
bool private_clipboard();
void copy_test(const std::wstring &s);
i64 clipboard(int op, win_call &c);

// window_calls.cpp
bool dark_look();
i64 call(int op, win_call &c);
void drag_out();

// window.cpp
extern Lock windows_lock, queue_lock;
extern std::map<HWND, Win *> windows;
extern std::map<u64, Surface *> surfaces;
extern std::vector<Monitor> monitors;
extern HWND control;
extern bool background, strips_hide;
extern HCURSOR cursor;
extern HWND focused, capture;
extern POINT last_move;
extern HWND last_window;
extern u32 held;
extern u32 buttons;
extern int clicks, click_button;
extern DWORD click_time;
extern POINT click_at;
extern HWND dragged_from;
void post(win_event e);
win_event event(u32 kind, Win *w = nullptr, int code = 0);

} // namespace ui

using namespace ui;
