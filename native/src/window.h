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
    WIN_ZOOM,               // Windows' maximise, or back to the size before -> 0: not this window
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
    WIN_COPY,               // p: win_clip[CLIP_KINDS]: the clipboard's new contents
    WIN_PASTE,              // b: a CLIP_ kind, p: where to, a: room -> the size of the clipboard's contents of that kind
    WIN_CHARACTER,          // a: Mac key code, b: 1 shift, 2 caps lock, 4 option -> what the key types; bit 31: a dead key
    WIN_CLIPBOARD,          // -> a number that changes with the clipboard; a = 1: a bit for each CLIP_ kind that it has
    WIN_STRIP,              // a: a window without a title that becomes this window's menu strip, above what the Mac calls the window, or 0; rect.h: its height,
                            // rect.w: how far its menus reach, the rest moves the window
    WIN_ADDRESS,            // p: UTF-16, a: room: the next address from WE_OPEN -> its length, 0: none
    WIN_REVEAL,             // p: a file's Mac path, UTF-8: Windows' Explorer shows it in its folder
    WIN_WRITE_TO,           // p: a mailto: or tel: address, UTF-8: opens the program that Windows has for it
    WIN_PDF,                // p: a .pdf file's Mac path, UTF-8: opens it in the program that Windows has for them
    WIN_NOTE,               // p: "title\0text", UTF-8, a: a number: Windows shows a notification; WE_NOTE when it is clicked
    WIN_PLACE,              // p: where to: latitude, longitude, metres (doubles), a: 1 to look again -> 0: still looking, 1: found, 2: Windows does not say
    WIN_READ,               // p: win_read: the text in a picture -> how many bytes of out are used, -1: Windows cannot read; takes a while
    WIN_FILES,              // window: it belongs to, p: win_files: opens Windows' dialog for choosing files -> its number
    WIN_FILES_ANSWER,       // a: the number, p: where to, b: room -> -1: still open, 0: cancelled, else a length: "the choice's number\0path\0path\0", UTF-8
    WIN_SURFACE,            // (from here on: src/gl.cpp) -> a surface: a part of the window that OpenGL draws (src/gl.cpp), in front of the window's own picture
    WIN_SURFACE_SET,        // window: the surface, rect: its place, p: win_rect, the part that shows, all in the window's pixels; a: SURFACE_ flags
    WIN_SURFACE_FRONT,      // window: the surface, in front of the window's others
    WIN_SURFACE_FREE,       // window: the surface
    WIN_CLOCK,              // p: double[2]: when the screen was refreshed last, in seconds of mach_absolute_time, and the time between refreshes -> 0: unknown
    WIN_DUE,                // rect.x: when the next picture that this thread draws belongs in the window (in the same time)
                            // -> a second plus how much later than that the latest picture since the last call was ready, in nanoseconds, 0: there was none
    WIN_LOCK,               // p: win_lock, a: 1: locks bytes so that only this Windows user can read them, 0: opens them again -> how many bytes of out are used, -1: no
    WIN_PASSKEY,            // window: it belongs to, p: win_passkey, a: a number of the caller's own: Windows' dialog for passkeys, until the user is done -> a PASSKEY_ answer
    WIN_PASSKEY_END,        // a: that number: takes the dialog away, from any thread
    WIN_PASSKEYS,           // shows nothing -> 0: this Windows has none, else its version of them * 2, + 1 when Windows Hello is set up
    WIN_DARK,               // -> 1: Windows' apps are to be dark, 0: light (CIDER_LOOK=dark or light decides for tests)
    WIN_DROP,               // b: a CLIP_ or DROP_ kind, p: where to, a: room -> the size of that kind of what is dragged over a window (WE_DROP)
    WIN_DROP_ANSWER,        // a: the number of a WE_DROP, b: what would be done: 1 copy, 2 move, 4 link, 0 nothing
    WIN_DRAG_OUT,           // p: win_drag or 0: Windows goes on with a drag whose pointer has left the program's windows; WE_DRAGGED ends it -> 0: it has not left them, or no button is down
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
enum { CLIP_TEXT, CLIP_HTML, CLIP_PICTURE, CLIP_FILES, CLIP_KINDS };  // UTF-16; UTF-8; a picture file: from the Mac PNG or TIFF, from Windows PNG; Mac paths, each with a zero at its end (only from Windows)
enum { DROP_FILES = CLIP_FILES, DROP_URL = CLIP_KINDS, DROP_KINDS };   // UTF-16
enum { DROP_ENTER = 1, DROP_MOVE, DROP_LEAVE, DROP_DROPPED };
enum { DRAG_BACK = -1, DRAG_ESCAPED = -2 };             // over the program's windows again; given up with Escape
enum { FILES_SAVE = 1, FILES_MANY = 2, FILES_FOLDERS = 4 };
struct win_files { int64_t flags, choice; const uint16_t *title, *button, *name, *types, *choices; const char *folder; };   // zero-ended or NULL; types: "jpg;png"; choices: a list below, one on each line
enum { READ_LINE, READ_WRAPPED, READ_WORD };            // a line, one that continues the sentence of the line above, a word of the line before it
struct win_lock { const void *in; int64_t size; void *out; int64_t room; };
struct win_read { const void *pixels; int64_t width, height, row; void *out; int64_t room; };     // premultiplied BGRA, the highest row first; out: win_read_items
struct win_read_item { float corners[8]; int32_t kind, length; };     // x, y from the top left one clockwise, 0 to 1 in the picture; then the text, UTF-16, filled up to 8 bytes
// Passkeys (src/passkeys.cpp). The numbers without a name here are those of Windows' webauthn.h.
enum { PASSKEY_REFUSED, PASSKEY_DONE, PASSKEY_NO, PASSKEY_EXISTS, PASSKEY_CONSTRAINT, PASSKEY_UNSUPPORTED, PASSKEY_FAILED };       // refused: not Safari, or not a window of its own; no: cancelled, too late, or none found; exists: one of ids
enum { PASSKEY_CREATE = 1, PASSKEY_PRIVATE = 2, PASSKEY_PRF = 4, PASSKEY_RESIDENT = 8, PASSKEY_PREFER_RESIDENT = 16, PASSKEY_ENTERPRISE = 32 };
enum { PASSKEY_HAS_PRF = 1, PASSKEY_HAS_BLOB = 2, PASSKEY_OLD_NAME = 4 };      // has blob: can keep one, or it was read or written; old name: the appid was used
struct win_bytes { const void *data; int64_t size; };
struct win_passkey_id { struct win_bytes id, salt[2]; int64_t transports; };   // salt: for this one, instead of the question's
struct win_passkey {
    int64_t flags, attachment, verification, attestation, blob, timeout;       // blob: whether one must be possible, or what to do with it
    const uint16_t *site, *name, *display, *appid; struct win_bytes user, client, blob_data, salt[2];      // zero-ended; client: the JSON that Windows signs the hash of
    const struct win_passkey_id *ids; int64_t id_count; const int32_t *algorithms; int64_t algorithm_count;
    void *out; int64_t room;                            // the answer's bytes lie here
    struct { int64_t flags, used, transports; struct win_bytes id, data, signature, user, blob, secret[2]; } answer;      // data: the attestation object, or the authenticator's data
};
struct win_drag { const uint16_t *text, *url, *name; struct win_bytes html, picture; const char *files; int64_t file_bytes; };       // zero-ended or 0; name: of the picture's file, or of the page; picture: a picture file; files: as DROP_FILES
struct win_clip { const void *data; int64_t size; };    // size: in bytes, 0: not this kind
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
    WE_NOTE,                // code: the number of a notification (WIN_NOTE) that was clicked
    WE_OPEN,                // another program hands over an address (WIN_ADDRESS)
    WE_LOOK,                // Windows went dark or light (WIN_DARK)
    WE_DROP,                // something of another program is dragged over the window; code: DROP_, wx, wy: where, buttons: what may be done with it (as in WIN_DROP_ANSWER), count: a number for the answer
    WE_DRAGGED,             // the end of WIN_DRAG_OUT; code: what the other program did (as in WIN_DROP_ANSWER), or a DRAG_ number
};
struct win_event {
    uint32_t kind; int32_t code, count; uint32_t flags;     // flags: CGEventFlags
    uint64_t window; struct win_rect rect; double wx, wy, dx, dy;
    uint32_t buttons, first;                                // pressed buttons; first: this click activated the window
    uint16_t text[16], plain[4];
};
enum { WM_COPYDATA_ADDRESS = 0x72646461, WM_COPYDATA_DROP = 0x706f7264 };              // dwData of the WM_COPYDATA that hands one over, in UTF-16, to any of the windows
#ifdef __cplusplus                                      // for gl.cpp, from any thread
bool surface_size(uint64_t surface, int &width, int &height);
int64_t surface_cost();                                 // how many nanoseconds surface_show and the painting after it take
#include <vector>
struct FilmHole { uint32_t process, film; RECT place, clip; };       // where a protected film shows through (film.cpp): ciderfilm's process, the film's id << 8 | its surface's number; the film's place and the part of it that shows
void surface_show(uint64_t surface, int width, int height, const uint32_t *pixels, bool opaque, const std::vector<FilmHole> &holes);       // premultiplied BGRA, the lowest row first; holes: from the top left
void film_paint(HWND h, const std::vector<FilmHole> &holes, const uint32_t *bits, int width, int height, RECT changed, int top);       // in the picture's pixels; it starts at this height of the window
void film_forget(HWND h);
// drag.cpp, and what it needs of window.cpp
void drops_start(HWND h); void drops_end(HWND h); int64_t drop_data(int64_t kind, void *to, int64_t room); void drop_answer(int64_t question, int64_t what); int64_t drop_test(HWND h, const std::wstring &what);
bool drag_take(const win_drag &g); int drag_run(bool test);
void drop_event(HWND h, int code, POINT screen, int allowed, int number); bool own_window_at(POINT screen); void drag_moved(POINT screen);
std::string clip_files(void *hdrop); std::string clip_html(const std::string &html); std::string clip_html_part(const std::string &s);
#endif
