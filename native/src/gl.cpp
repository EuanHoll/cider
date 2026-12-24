// OpenGL for the Mac side: Darling's libraries call libGL.dylib and libEGL.dylib (gl/), whose functions end up in gl_call.
// GL functions go straight to the graphics driver's OpenGL (WGL). EGL's surfaces are WGL's off-screen buffers; showing one reads
// its pixels and gives them to its place in a window (window.cpp), where they are blended with what the program drew there.
#include "host.h"
#include "window.h"
#include "../gl/gl.h"
#include <gl/gl.h>
#include <dwmapi.h>
#include <condition_variable>
#include <thread>
#pragma comment(lib, "opengl32")

extern "C" u64 call_slots(u64, const u64 *, u64);

namespace {
struct Drawable { HANDLE buffer = 0; HDC dc = 0; int width = 0, height = 0, room_x = 0, room_y = 0; u64 window = 0; bool opaque = false, freed = false; int users = 0; std::vector<FilmHole> films; };
thread_local Drawable *current; thread_local int interval; thread_local u64 due; std::atomic<i64> latest = INT64_MIN;     // when this thread's next picture belongs on the screen, 0: at once
Lock gl_lock; HDC first_dc; HGLRC first; Drawable *tiny; int format;

typedef ptrdiff_t GLsizeiptr, GLintptr; typedef struct fence *GLsync;
#define WGL(result, name, ...) result(WINAPI *name)(__VA_ARGS__)
WGL(BOOL, choose_format, HDC, const int *, const FLOAT *, UINT, int *, UINT *);
WGL(HGLRC, create_context, HDC, HGLRC, const int *);
WGL(HANDLE, create_buffer, HDC, int, int, int, const int *);
WGL(HDC, buffer_dc, HANDLE);
WGL(int, release_dc, HANDLE, HDC);
WGL(BOOL, destroy_buffer, HANDLE);
WGL(void, bind_framebuffer, GLenum, GLuint);
WGL(void, bind_buffer, GLenum, GLuint);
WGL(void, make_buffers, GLsizei, GLuint *);
WGL(void, delete_buffers, GLsizei, const GLuint *);
WGL(void, buffer_storage, GLenum, GLsizeiptr, const void *, GLbitfield);
WGL(void *, map_buffer, GLenum, GLintptr, GLsizeiptr, GLbitfield);
WGL(GLsync, make_fence, GLenum, GLbitfield);
WGL(GLenum, wait_fence, GLsync, GLbitfield, u64);
WGL(void, delete_fence, GLsync);

template <class T> bool get(T &f, const char *name) { return f = (T)wglGetProcAddress(name); }

bool allocate(Drawable *d, int w, int h) {               // some room to grow, as resizing would need a new one each time
    int x = d->window ? (w + 255) / 256 * 256 : w, y = d->window ? (h + 255) / 256 * 256 : h, none[] = {0};
    HANDLE b = create_buffer(first_dc, format, x, y, none); if (!b) return false;
    d->buffer = b; d->dc = buffer_dc(b); d->room_x = x; d->room_y = y; return d->dc != 0;
}
void release(HANDLE b, HDC dc) { if (b) { release_dc(b, dc); destroy_buffer(b); } }

void use(Drawable *d) {                                // by this thread; one that is in use elsewhere goes when that is over
    std::lock_guard g(gl_lock); Drawable *old = current; current = d; if (d) d->users++;
    if (old && !--old->users && old->freed) { release(old->buffer, old->dc); delete old; }
}
void drop(Drawable *d) { std::lock_guard g(gl_lock); d->freed = true; if (!d->users) { release(d->buffer, d->dc); delete d; } }

bool start() {
    std::lock_guard g(gl_lock); static int state = 0; if (state) return state > 0; state = -1;
    // A picture of ours takes the card a millisecond, but behind the work of a renderer or a game it would wait for up to fifty: like the desktop, ask to go first.
    typedef LONG(WINAPI * Priority)(HANDLE, int); if (auto f = (Priority)GetProcAddress(GetModuleHandleW(L"gdi32"), "D3DKMTSetProcessSchedulingPriorityClass")) { LONG r = f(GetCurrentProcess(), 4); if (r) r = f(GetCurrentProcess(), 3); trace("      OpenGL: place in the card's queue: %lx\n", r); }   // high, above normal
    HWND h = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 1, 1, HWND_MESSAGE, 0, GetModuleHandleW(0), 0); first_dc = GetDC(h);
    PIXELFORMATDESCRIPTOR p = {sizeof p, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER, PFD_TYPE_RGBA, 32}; p.cAlphaBits = 8; p.cDepthBits = 24; p.cStencilBits = 8;
    if (!SetPixelFormat(first_dc, ChoosePixelFormat(first_dc, &p), &p) || !(first = wglCreateContext(first_dc)) || !wglMakeCurrent(first_dc, first)) return false;
    int wanted[] = {0x202d, 1, 0x2010, 1, 0x2011, 1, 0x2013, 0x202b, 0x2014, 24, 0x201b, 8, 0x2022, 24, 0x2023, 8, 0};     // pbuffer, OpenGL, two buffers, RGBA 8888, depth, stencil
    UINT found = 0;
    bool ok = get(choose_format, "wglChoosePixelFormatARB") && get(create_context, "wglCreateContextAttribsARB") && get(create_buffer, "wglCreatePbufferARB") && get(buffer_dc, "wglGetPbufferDCARB")
        && get(release_dc, "wglReleasePbufferDCARB") && get(destroy_buffer, "wglDestroyPbufferARB") && get(bind_framebuffer, "glBindFramebuffer") && get(bind_buffer, "glBindBuffer")
        && choose_format(first_dc, wanted, 0, 1, &format, &found) && found;
    trace("      OpenGL: %s, %s\n", (char *)glGetString(GL_RENDERER), ok ? (char *)glGetString(GL_VERSION) : "too old");
    if (ok) tiny = new Drawable, ok = allocate(tiny, 1, 1);
    wglMakeCurrent(0, 0); if (ok) state = 1; return ok;
}
// Darling waits for the graphics card before it shows a picture. The Reader does that, and a busy card would hold up the program's main thread.
void WINAPI finish() { if (current && current->window) glFlush(); else glFinish(); }
// Pictures for the graphics card. Given a pointer, NVIDIA's driver rearranges the pixels on the processor, at 1.5 GB a second: a wall of films took a third of a processor
// of the main thread, five milliseconds of each picture's time. So larger ones are copied into memory that the card fetches them from by itself, eight times as fast.
struct Parcel { GLuint buffer; u8 *at; size_t room; GLsync sent; };
struct Parcels { std::vector<Parcel> all; size_t room = 0; bool able = true; };
std::map<HGLRC, Parcels> parcels;                       // gl_lock for the map; each belongs to the thread that has the context
typedef void(WINAPI *Part)(GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *); typedef void(WINAPI *Whole)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *);
Parcel *pack(GLsizei w, GLsizei h, GLenum format, GLenum type, const void *pixels) {        // null: as it is. Else the buffer is bound
    static bool never = !(get(make_buffers, "glGenBuffers") && get(delete_buffers, "glDeleteBuffers") && get(buffer_storage, "glBufferStorage") && get(map_buffer, "glMapBufferRange") && get(make_fence, "glFenceSync") && get(wait_fence, "glClientWaitSync")
        && get(delete_fence, "glDeleteSync")) || GetEnvironmentVariableW(L"CIDER_PLAIN_UPLOADS", 0, 0);
    if (never || !pixels || w < 1 || h < 1 || (size_t)w * h < 16384 || format != 0x80e1 && format != GL_RGBA || type != GL_UNSIGNED_BYTE && type != 0x8367) return nullptr;       // GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV
    GLint bound, length, rows, skip; glGetIntegerv(0x88ef, &bound); if (bound) return nullptr;       // GL_PIXEL_UNPACK_BUFFER_BINDING: already such memory
    glGetIntegerv(GL_UNPACK_ROW_LENGTH, &length); glGetIntegerv(GL_UNPACK_SKIP_ROWS, &rows); glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skip); size_t row = (length ? length : w) * 4ull, size = ((size_t)h - 1) * row + w * 4ull; if (rows || skip || size > w * 5ull * h) return nullptr;
    HGLRC c = wglGetCurrentContext(); Parcels *m; { std::lock_guard g(gl_lock); m = &parcels[c]; } if (!m->able) return nullptr;
    Parcel *p = nullptr; for (Parcel &x : m->all) if (x.room >= size && (!p || x.room < p->room) && x.room <= size * 4 + 0x100000 && (!x.sent || wait_fence(x.sent, 0, 0) != 0x911b)) p = &x;        // GL_TIMEOUT_EXPIRED
    if (!p) {
        size_t room = (size + 0x3ffff) & ~(size_t)0x3ffff; if (room > 64 << 20) return nullptr;
        for (size_t i = 0; m->room + room > 128 << 20 && i < m->all.size();) { Parcel &x = m->all[i]; if (x.sent && wait_fence(x.sent, 0, 0) == 0x911b) { i++; continue; } if (x.sent) delete_fence(x.sent); delete_buffers(1, &x.buffer); m->room -= x.room; m->all.erase(m->all.begin() + i); }
        if (m->room + room > 128 << 20) return nullptr;
        Parcel x{0, 0, room, 0}; make_buffers(1, &x.buffer); bind_buffer(0x88ec, x.buffer); buffer_storage(0x88ec, room, 0, 0xc2); x.at = (u8 *)map_buffer(0x88ec, 0, room, 0xc2);     // GL_PIXEL_UNPACK_BUFFER; GL_MAP_WRITE_, PERSISTENT_, COHERENT_BIT
        if (!x.at) { bind_buffer(0x88ec, 0); delete_buffers(1, &x.buffer); m->able = false; return nullptr; }
        m->all.push_back(x); m->room += room; p = &m->all.back();
    }
    if (p->sent) delete_fence(p->sent), p->sent = 0; memcpy(p->at, pixels, size); bind_buffer(0x88ec, p->buffer); return p;
}
void packed(Parcel *p) { p->sent = make_fence(0x9117, 0); bind_buffer(0x88ec, 0); }
Part part; Whole whole;
void WINAPI upload_part(GLenum target, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *pixels) {
    Parcel *p = pack(w, h, format, type, pixels); part(target, level, x, y, w, h, format, type, p ? nullptr : pixels); if (p) packed(p);
}
void WINAPI upload(GLenum target, GLint level, GLint inside, GLsizei w, GLsizei h, GLint border, GLenum format, GLenum type, const void *pixels) {
    Parcel *p = pack(w, h, format, type, pixels); whole(target, level, inside, w, h, border, format, type, p ? nullptr : pixels); if (p) packed(p);
}
u64 find(const char *name) {
    if (!start()) return 0;
    if (!strcmp(name, "glFinish")) return (u64)finish;
    if (!strcmp(name, "glTexSubImage2D")) { part = (Part)GetProcAddress(GetModuleHandleW(L"opengl32"), name); return (u64)upload_part; }
    if (!strcmp(name, "glTexImage2D")) { whole = (Whole)GetProcAddress(GetModuleHandleW(L"opengl32"), name); return (u64)upload; }
    std::unique_lock g(gl_lock, std::defer_lock); bool lent = !wglGetCurrentContext(); if (lent) { g.lock(); wglMakeCurrent(first_dc, first); }    // WGL only answers with a context
    u64 f = (u64)wglGetProcAddress(name); if (f + 1 <= 4) f = (u64)GetProcAddress(GetModuleHandleW(L"opengl32"), name);        // OpenGL 1.1 comes from the library itself
    if (lent) wglMakeCurrent(0, 0); return f;
}
void fit() {                                            // the window's part may have a new size
    Drawable *d = current; int w, h; if (!d || !d->window || !surface_size(d->window, w, h)) return;
    if (w > d->room_x || h > d->room_y) {
        Drawable old = *d; if (!allocate(d, std::max(w, d->room_x), std::max(h, d->room_y))) { *d = old; return; }
        wglMakeCurrent(d->dc, wglGetCurrentContext()); release(old.buffer, old.dc);
    }
    d->width = w; d->height = h;
}
// Showing a picture: the graphics card copies it to memory, and a thread of its own waits for that and puts it in the window, so that
// the program's main thread needn't. One per context, so that pictures stay in order.
struct Reader {
    struct Slot { GLuint buffer = 0; u32 *pixels = 0; size_t room = 0; GLsync ready = 0; u64 window = 0; int width = 0, height = 0; bool opaque = false; u64 due = 0; std::vector<FilmHole> films; } slots[3];
    HGLRC context = 0; u64 in = 0, out = 0; bool over = false; std::mutex lock; std::condition_variable changed;
    void run() {
        wglMakeCurrent(tiny->dc, context); SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST); std::unique_lock g(lock);
        HANDLE timer = CreateWaitableTimerExW(0, 0, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
        for (;;) {
            changed.wait(g, [&] { return in != out || over; }); if (in == out) break;
            Slot &s = slots[out % 3]; g.unlock();
            // NVIDIA's driver waits for a fence by asking again and again, a quarter of a processor while something moves. So it is asked, and this sleeps in between.
            for (int n = 0; wait_fence(s.ready, n ? 0 : 1, timer ? 0 : 1000000000) == 0x911b; n++) if (timer) { LARGE_INTEGER t; t.QuadPart = n < 40 ? -4000 : -10000; if (SetWaitableTimer(timer, &t, 0, 0, 0, FALSE)) WaitForSingleObject(timer, 50); }       // GL_SYNC_FLUSH_COMMANDS_BIT, GL_TIMEOUT_EXPIRED
            delete_fence(s.ready); i64 early = s.due - surface_cost() - clock_ns(1); if (s.due) for (i64 l = latest; -early > l && !latest.compare_exchange_weak(l, -early);) {}              // a picture that is ready sooner than others waits, so that all stay equally long
            if (s.due && early > 0 && early < 50000000) { LARGE_INTEGER t; t.QuadPart = -early / 100; if (SetWaitableTimer(timer, &t, 0, 0, 0, FALSE)) WaitForSingleObject(timer, 50); }
            surface_show(s.window, s.width, s.height, s.pixels, s.opaque, s.films);
            g.lock(); out++; changed.notify_all();
        }
        g.unlock(); for (Slot &s : slots) if (s.buffer) delete_buffers(1, &s.buffer);
        CloseHandle(timer); wglMakeCurrent(0, 0); wglDeleteContext(context); delete this;
    }
    Slot *next(size_t size) {                           // bound, with room for this many bytes
        { std::unique_lock g(lock); changed.wait(g, [&] { return in - out < 3; }); }
        Slot &s = slots[in % 3]; if (s.room >= size) { bind_buffer(0x88eb, s.buffer); return &s; }      // GL_PIXEL_PACK_BUFFER
        if (s.buffer) delete_buffers(1, &s.buffer);
        s.room = (size + 0xfffff) & ~(size_t)0xfffff; make_buffers(1, &s.buffer); bind_buffer(0x88eb, s.buffer); buffer_storage(0x88eb, s.room, 0, 0xc1);       // GL_MAP_READ_, PERSISTENT_, COHERENT_BIT
        if (!(s.pixels = (u32 *)map_buffer(0x88eb, 0, s.room, 0xc1))) { bind_buffer(0x88eb, 0); s.room = 0; return 0; }
        return &s;
    }
    void show(Slot *s, const Drawable *d) {
        s->ready = make_fence(0x9117, 0); glFlush(); s->window = d->window; s->width = d->width; s->height = d->height; s->opaque = d->opaque; s->films = d->films; s->due = due; due = 0;    // GL_SYNC_GPU_COMMANDS_COMPLETE
        std::lock_guard g(lock); in++; changed.notify_all();
    }
};
// NVIDIA's driver keeps 1.2 MB of every thread that ever used it, also when that has ended: a menu or popover, with a window or four of its own, left 5 MB each time. So a thread
// whose context is gone waits for the next.
void read(Reader *r) {
    static std::mutex lock; static std::condition_variable more; static std::vector<Reader *> waiting; static size_t idle = 0;
    std::lock_guard g(lock); waiting.push_back(r); if (idle >= waiting.size()) { more.notify_one(); return; }
    std::thread([] { for (;;) { Reader *r; { std::unique_lock g(lock); idle++; more.wait(g, [] { return !waiting.empty(); }); idle--; r = waiting.back(); waiting.pop_back(); } r->run(); } }).detach();
}
std::map<HGLRC, Reader *> readers;                      // null: the driver is too old for it
Reader *reader() {                                      // of the current context
    HGLRC c = wglGetCurrentContext(); std::lock_guard g(gl_lock); auto i = readers.find(c); if (i != readers.end()) return i->second;
    static bool able = get(make_buffers, "glGenBuffers") && get(delete_buffers, "glDeleteBuffers") && get(buffer_storage, "glBufferStorage") && get(map_buffer, "glMapBufferRange")
        && get(make_fence, "glFenceSync") && get(wait_fence, "glClientWaitSync") && get(delete_fence, "glDeleteSync");
    int none[] = {0}; HGLRC own = able ? create_context(tiny->dc, c, none) : 0; Reader *r = 0;
    if (own) { r = new Reader; r->context = own; read(r); }
    return readers[c] = r;
}
void forget(HGLRC c) {
    std::lock_guard g(gl_lock); auto i = readers.find(c); if (i == readers.end()) return;
    if (Reader *r = i->second) { std::lock_guard g(r->lock); r->over = true; r->changed.notify_all(); }
    readers.erase(i);
}
void unpack(HGLRC c) {                                   // a context that is about to go; others may share what it has
    std::vector<Parcel> all; { std::lock_guard g(gl_lock); auto i = parcels.find(c); if (i == parcels.end()) return; all = std::move(i->second.all); parcels.erase(i); } if (all.empty()) return;
    HDC dc = wglGetCurrentDC(); HGLRC had = wglGetCurrentContext(); if (had != c && !wglMakeCurrent(tiny->dc, c)) return;
    for (Parcel &x : all) { if (x.sent) delete_fence(x.sent); delete_buffers(1, &x.buffer); } if (had != c) wglMakeCurrent(dc, had);
}
bool swap(Drawable *d) {
    if (!d || !d->window) return true;
    if (d != current) return false;
    static thread_local std::vector<u32> pixels; size_t count = (size_t)d->width * d->height; Reader *r = reader(); Reader::Slot *slot = 0;
    static const GLenum names[] = {GL_PACK_ALIGNMENT, GL_PACK_ROW_LENGTH, GL_PACK_SKIP_ROWS, GL_PACK_SKIP_PIXELS, GL_PACK_SWAP_BYTES}; GLint old[5], frame, buffer, from;
    for (int i = 0; i < 5; i++) { glGetIntegerv(names[i], &old[i]); glPixelStorei(names[i], i ? 0 : 4); }
    glGetIntegerv(0x8caa, &frame); glGetIntegerv(0x88ed, &buffer); if (frame) bind_framebuffer(0x8ca8, 0); if (buffer) bind_buffer(0x88eb, 0);        // GL_READ_FRAMEBUFFER, GL_PIXEL_PACK_BUFFER
    glGetIntegerv(GL_READ_BUFFER, &from); glReadBuffer(GL_BACK);
    if (r) slot = r->next(count * 4);
    if (!slot) pixels.resize(count);
    glReadPixels(0, 0, d->width, d->height, 0x80e1, 0x8367, slot ? 0 : pixels.data());       // GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV
    glReadBuffer(from); if (frame) bind_framebuffer(0x8ca8, frame); if (buffer || slot) bind_buffer(0x88eb, buffer);
    for (int i = 0; i < 5; i++) glPixelStorei(names[i], old[i]);
    for (auto &f : d->films) for (RECT *x : {&f.place, &f.clip}) *x = {x->left, d->height - x->bottom, x->right, d->height - x->top};       // from the top
    if (slot) r->show(slot, d); else surface_show(d->window, d->width, d->height, pixels.data(), d->opaque, d->films);
    d->films.clear();
    // No wait for the next refresh: Darling's layers have a timer for that, and this is the thread that also takes the keyboard's events.
    return true;
}
HGLRC new_context(HGLRC share, const int *wanted) {
    int a[16], n = 0; for (; wanted && *wanted != 0x3038 && n < 14; wanted += 2) {
        int name = *wanted == 0x3098 ? 0x2091 : *wanted == 0x30fb ? 0x2092 : *wanted == 0x30fd ? 0x9126 : *wanted == 0x30fc ? 0x2094 : 0;          // EGL's names for version, profile and flags -> WGL's
        if (name) a[n++] = name, a[n++] = wanted[1];
    }
    a[n] = 0; std::lock_guard g(gl_lock); HGLRC c = create_context(tiny->dc, share, a); if (!c) trace("      no OpenGL context: %lx\n", GetLastError()); return c;
}
}

u64 picture_due(double seconds) { due = (u64)(seconds * 1e9); i64 l = due ? latest.exchange(INT64_MIN) : INT64_MIN; return l == INT64_MIN ? 0 : std::max<i64>(1000000000 + l, 1); }
void gl_ahead() { start(); }
u64 gl_call(u64 what, const u64 *a, u64 n) {
    if (what >= EGL_LAST) return call_slots(what, a, n);
    Drawable *d = (Drawable *)a[0];
    switch (what) {
    case GL_FIND: return find((char *)a[0]);
    case GL_SET_VIEWPORT: fit(); glViewport((int)a[0], (int)a[1], (int)a[2], (int)a[3]); return 0;
    case EGL_START: return start();
    case EGL_CONTEXT: return start() ? (u64)new_context((HGLRC)a[0], (int *)a[1]) : 0;
    case EGL_CONTEXT_FREE: unpack((HGLRC)a[0]); forget((HGLRC)a[0]); return wglDeleteContext((HGLRC)a[0]);
    case EGL_DRAWABLE: {
        if (!start()) return 0;
        d = new Drawable; d->window = a[0]; d->opaque = a[3]; d->width = std::max((int)a[1], 1); d->height = std::max((int)a[2], 1); if (d->window) surface_size(d->window, d->width, d->height);
        std::lock_guard g(gl_lock); if (allocate(d, d->width, d->height)) return (u64)d; delete d; return 0;
    }
    case EGL_DRAWABLE_FREE: drop(d); return 1;
    case EGL_CURRENT: {
        HGLRC c = (HGLRC)a[1]; if (!c) { BOOL r = wglMakeCurrent(0, 0); use(0); return r; }
        if (!wglMakeCurrent(d ? d->dc : tiny->dc, c)) return 0;
        use(d); fit(); return 1;
    }
    case EGL_SIZE: return a[1] ? d->height : d->width;
    case EGL_SWAP: return swap(d);
    case EGL_FILM: {
        if (!current || !current->window || n < 10) return 0; auto box = [&](int i) { return RECT{(LONG)a[i], (LONG)a[i + 1], (LONG)(a[i] + a[i + 2]), (LONG)(a[i + 1] + a[i + 3])}; };
        std::erase_if(current->films, [&](auto &f) { return f.process == a[0] && f.film == a[1]; }); current->films.push_back({(u32)a[0], (u32)a[1], box(2), box(6)}); return 1;
    }
    case EGL_INTERVAL: interval = (int)a[0]; return 1;
    }
    return 0;
}
