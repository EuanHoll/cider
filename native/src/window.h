// The one call between the Mac side's Windows backends (appkit/) and Win32 (window.cpp): window_call(operation, arguments).
// The Mac side gets it with dlsym(dlopen("cider-window"), "window_call") from Darling's loader functions (elf_calls).
// All lengths are points: 1/96 inch times the monitor's scale. Global positions start at the top left of the main monitor, y down.
#pragma once
#include <stdint.h>

struct win_rect { double x, y, w, h; };
struct win_call { uint64_t window; struct win_rect rect; int64_t a, b; void *p; };

enum {                      // what each takes from win_call -> its result
    WIN_START = 1,          // -> a descriptor that is readable while events wait
    WIN_EVENTS,             // p: win_event[a] -> how many
    WIN_SCREENS,            // p: win_screen[a] -> how many
    WIN_CREATE,             // rect, a: style -> the window
    WIN_DESTROY,
    WIN_STYLE,              // a: style
    WIN_FRAME,              // rect
    WIN_INFO,               // p: win_info
    WIN_SHOW,               // a: 1 or 0
    WIN_ORDER,              // a: another window or 0 for all; b: 1 in front of it, 0 behind
    WIN_FOCUS,
    WIN_MINIMIZE,           // a: 1 or 0
    WIN_FULLSCREEN,         // a: 1 or 0
    WIN_LIMITS,             // rect: smallest width and height (x, y), largest (w, h); 0: none
    WIN_ALPHA,              // rect.x: 0 to 1
    WIN_TITLE,              // p: UTF-16, a: its length
    WIN_OWNER,              // a: the window it belongs to and stays in front of
    WIN_BAR,                // rect.h: height of the Mac title bar (0: none), p: win_rect[3], the close, minimise and zoom button
    WIN_PRESENT,            // p: BGRA pixels, a: width | height << 32, b: bytes per row, rect: what changed, in pixels
    WIN_DRAG,               // the pressed mouse button moves the window until it is released -> 0: it is not pressed
    WIN_ICON,               // p: BGRA pixels, a: side
    WIN_CURSOR,             // a: CGSCursorShape, -1: none, -2: p: BGRA pixels, b: width | height << 32, rect.x, y: hot spot in pixels
    WIN_POINTER,            // p: double[2], where the mouse is; a = 1: moves it there -> pressed buttons
    WIN_KEYS,               // p: 32 bytes, a bit for each Mac key code that is down
    WIN_STACK,              // p: uint64_t[a], the shown windows from front to back -> how many
    WIN_BEEP,
    WIN_COPY,               // p: UTF-16, a: its length: the clipboard's new text
    WIN_PASTE,              // p: UTF-16, a: room -> the length of the clipboard's text
    WIN_CHARACTER,          // a: Mac key code, b: 1 shift, 2 caps lock, 4 option -> what the key types; bit 31: a dead key
    WIN_CLIPBOARD,          // -> a number that changes with the clipboard
    WIN_STRIP,              // a: a window without a title that becomes this window's menu strip, above what the Mac calls the window, or 0; rect.h: its height,
                            // rect.w: how far its menus reach, the rest moves the window
    WIN_SURFACE,            // -> a surface: a part of the window that OpenGL draws (src/gl.cpp), in front of the window's own picture
    WIN_SURFACE_SET,        // window: the surface, rect: its place, p: win_rect, the part that shows, all in the window's pixels; a: SURFACE_ flags
    WIN_SURFACE_FRONT,      // window: the surface, in front of the window's others
    WIN_SURFACE_FREE,       // window: the surface
};
enum {                      // style
    WS_MAC_TITLED = 1, WS_MAC_CLOSE = 2, WS_MAC_MINIMIZE = 4, WS_MAC_RESIZE = 8,
    WS_MAC_POPUP = 16,      // a menu or tooltip: never gets the focus, not in the taskbar
    WS_MAC_TOOL = 32,       // not in the taskbar
    WS_MAC_ALPHA = 64,      // the pixels' alpha shows what is behind
    WS_MAC_TOPMOST = 128, WS_MAC_CLICK_THROUGH = 256, WS_MAC_ROUND = 512, WS_MAC_SMALL_ROUND = 1024,
    WS_MAC_MENU = 2048,     // clicks elsewhere have to reach it
};
enum { SURFACE_VISIBLE = 1, SURFACE_OPAQUE = 2 };       // opaque: whatever the alpha of its pixels
struct win_screen { struct win_rect frame, work; double scale, hz; uint32_t id, width, height; uint16_t name[64]; };
struct win_info { struct win_rect frame; double scale; int32_t visible, minimized, maximized, fullscreen, focused; };

enum {                      // event kinds
    WE_FRAME = 1,           // rect: the new frame; code: its size changed
    WE_PAINT, WE_SCALE,     // dx: the old scale
    WE_FOCUS,               // code: 1 or 0
    WE_CLOSE, WE_MINIMIZED, // code: 1 or 0
    WE_FULLSCREEN,          // code: 1 or 0
    WE_SIZING, WE_MOVING,   // the user: code 1 starts, 0 is done
    WE_INACTIVE,            // another program's window has the focus
    WE_MOUSE,               // rect.x, y: where; wx, wy: in the window; code: button, -1 for a move; count: clicks, 0 for up
    WE_LEAVE, WE_WHEEL,     // dx, dy: lines, or points when code is 1
    WE_KEY,                 // code: Mac key code; count: 0 up, 1 down, 2 repeated; text and plain (without modifiers)
    WE_FLAGS,               // code: the modifier key
    WE_TEXT,                // text from an input method
    WE_SCREENS, WE_LAYOUT, WE_CLIPBOARD,     // the monitors, the keyboard layout or the clipboard changed
};
struct win_event {
    uint32_t kind; int32_t code, count; uint32_t flags;     // flags: CGEventFlags
    uint64_t window; struct win_rect rect; double wx, wy, dx, dy;
    uint32_t buttons, first;                                // pressed buttons; first: this click activated the window
    uint16_t text[16], plain[4];
};
#ifdef __cplusplus                                      // for gl.cpp, from any thread
bool surface_size(uint64_t surface, int &width, int &height);
void surface_show(uint64_t surface, int width, int height, const uint32_t *pixels, bool opaque);       // premultiplied BGRA, the lowest row first
#endif
