// What the windows show: Safari's pictures with the surfaces that OpenGL draws and the films in front.
#include "window_state.h"
#include <atomic>

namespace ui {

// The colour that most of these have, if any has
u32 most(const u32 *p, size_t step, int n) {
    u32 c = n > 0 ? *p : 0;
    for (int i = 0, k = 0; i < n; i++, p += step) {
        if (*p == c) {
            k++;
        } else if (!k) {
            c = *p;
            k = 1;
        } else {
            k--;
        }
    }
    return c;
}

void fill(HDC dc, RECT r, u32 c) {
    if (IsRectEmpty(&r)) return;
    HBRUSH b = CreateSolidBrush(RGB(c >> 16 & 255, c >> 8 & 255, c & 255));
    FillRect(dc, &r, b);
    DeleteObject(b);
}

// When the surface that is about to be painted came; how long that takes
std::atomic<u64> showing;
std::atomic<i64> cost = 1000000;

void paint(Win *w) {
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(w->h, &ps);
    RECT r;
    GetClientRect(w->h, &r);
    std::lock_guard g(windows_lock);
    SetViewportOrgEx(dc, 0, strip(w), 0);
    r.bottom -= strip(w);
    if (w->bits) {
        if (has_handle(w)) paint_handle(w, dc);
        BitBlt(dc, 0, 0, w->width, w->height, w->dc, 0, 0, SRCCOPY);
        GdiFlush();
        if (u64 t = showing.exchange(0)) cost = cost + (std::min<i64>(clock_ns(1) - t, 5000000) - cost) / 8;
        if (int s[6] = {(int)r.right, (int)r.bottom, w->width, w->height}; true) {
            for (Surface *f : w->surfaces)
                if (f->visible && f->width * f->height > s[4] * s[5]) {
                    s[4] = f->width;
                    s[5] = f->height;
                }
            profile_film((u64)w->h, w->bits, w->width, w->height, s);
        }
        // Not drawn at this size yet
        if (int bar = std::min((int)lround(w->bar * w->scale), w->height); r.right > w->width) {
            if (bar) StretchBlt(dc, w->width, 0, r.right - w->width, bar, w->dc, w->width - 1, 0, 1, bar, SRCCOPY);
            fill(dc, {w->width, bar, r.right, w->height},
                 most(w->bits + (size_t)bar * w->width + w->width - 1, w->width, w->height - bar));
        }
        if (r.bottom > w->height) {
            fill(dc, {0, w->height, r.right, r.bottom},
                 most(w->bits + (size_t)(w->height - 1) * w->width, 1, w->width));
        }
        std::vector<FilmHole> holes;
        for (Surface *f : w->surfaces) {
            if (f->visible) {
                for (FilmHole x : f->films) {
                    OffsetRect(&x.place, f->place.left, f->place.top);
                    OffsetRect(&x.clip, f->place.left, f->place.top);
                    IntersectRect(&x.clip, &x.clip, &f->clip);
                    holes.push_back(x);
                }
            }
        }
        RECT changed = ps.rcPaint;
        OffsetRect(&changed, 0, -strip(w));
        film_paint(w->h, holes, w->bits, w->width, w->height, changed, strip(w));
    }
    EndPaint(w->h, &ps);
}

void show_changes(Win *w, RECT r) {
    OffsetRect(&r, 0, strip(w));
    InvalidateRect(w->h, &r, FALSE);
    if (w->wanted && !IsWindowVisible(w->h)) PostMessageW(w->h, M_SHOW, 0, 0);
}

// Premultiplied; two channels at a time
u32 over(u32 below, u32 above) {
    u32 k = 255 - (above >> 24), rb = (below & 0xff00ff) * k + 0x800080, ag = (below >> 8 & 0xff00ff) * k + 0x800080;
    return above + ((rb + (rb >> 8 & 0xff00ff)) >> 8 & 0xff00ff) + ((ag + (ag >> 8 & 0xff00ff)) & 0xff00ff00);
}

// Where a surface has grown but not drawn yet, its edge goes on, as in paint
void missing(Win *w, Surface *f, RECT r) {
    int right = f->place.left + f->width, bottom = f->place.top + f->height, bar = lround(w->bar * w->scale);
    if (right >= f->place.right && bottom >= f->place.bottom || !IntersectRect(&r, &r, &f->clip) ||
        !IntersectRect(&r, &r, &f->place))
        return;
    // The lowest row first
    const u32 *last = f->pixels.data();
    auto put = [&](int y, int x, u32 c) {
        if (c >> 24 == 255) {
            std::fill(w->bits + (size_t)y * w->width + x, w->bits + (size_t)y * w->width + std::max<int>(r.right, x),
                      c);
        }
    };
    if (u32 c = most(last + f->width - 1, f->width, std::max(bottom - std::max<int>(f->place.top, bar), 0));
        right < r.right) {
        for (int y = r.top; y < std::min<int>(r.bottom, bottom); y++)
            put(y, std::max<int>(right, r.left), y < bar ? last[(size_t)(bottom - y) * f->width - 1] : c);
    }
    if (u32 c = most(last, 1, f->width); bottom < r.bottom) {
        for (int y = std::max<int>(bottom, r.top); y < r.bottom; y++)
            put(y, r.left, c);
    }
}

// The window's own picture and its surfaces, in this part of the window
void compose(Win *w, RECT r) {
    RECT all = {0, 0, w->width, w->height};
    if (!w->bits || !IntersectRect(&r, &r, &all)) return;
    auto part = [&](Surface *f, RECT &p) {
        RECT all = {f->place.left, f->place.top, std::min(f->place.right, f->place.left + f->width),
                    std::min(f->place.bottom, f->place.top + f->height)};
        return f->visible && f->width && IntersectRect(&p, &all, &f->clip) && IntersectRect(&p, &p, &r);
    };
    // Nothing below an opaque surface that fills this part needs drawing
    size_t first = 0;
    bool covered = false;
    for (size_t i = w->surfaces.size(); i-- && !covered;)
        if (RECT p; w->surfaces[i]->opaque && part(w->surfaces[i], p) && EqualRect(&p, &r)) {
            covered = true;
            first = i;
        }
    if (!covered) {
        for (int y = r.top; y < r.bottom; y++) {
            memcpy(w->bits + (size_t)y * w->width + r.left, &w->own[(size_t)y * w->width + r.left],
                   (r.right - r.left) * 4);
        }
    }
    for (size_t i = first; i < w->surfaces.size(); i++) {
        if (RECT p; part(w->surfaces[i], p)) {
            Surface *f = w->surfaces[i];
            for (int y = p.top; y < p.bottom; y++) {
                const u32 *from =
                    &f->pixels[(size_t)(f->height - 1 - (y - f->place.top)) * f->width + p.left - f->place.left];
                u32 *to = w->bits + (size_t)y * w->width + p.left;
                if (f->opaque) {
                    memcpy(to, from, (p.right - p.left) * 4);
                } else {
                    for (int n = p.right - p.left; n > 0;) {
                        if (n >= 4) { // mostly four pixels that hide what is below, or show all of it
                            __m128i four = _mm_loadu_si128((__m128i *)from), a = _mm_srli_epi32(four, 24);
                            bool full = _mm_movemask_epi8(_mm_cmpeq_epi32(a, _mm_set1_epi32(255))) == 0xffff;
                            if (full) _mm_storeu_si128((__m128i *)to, four);
                            if (full || _mm_movemask_epi8(_mm_cmpeq_epi32(a, _mm_setzero_si128())) == 0xffff) {
                                n -= 4;
                                from += 4;
                                to += 4;
                                continue;
                            }
                        }
                        for (int k = std::min(n, 4); k--; n--, from++, to++)
                            if (u32 a = *from >> 24) *to = a == 255 ? *from : over(*to, *from);
                    }
                }
            }
            for (auto &x : f->films) { // nothing below shows through a hole: the film does
                RECT q = x.clip;
                OffsetRect(&q, f->place.left, f->place.top);
                if (!f->opaque && IntersectRect(&q, &q, &p)) {
                    for (int y = q.top; y < q.bottom; y++) {
                        memcpy(w->bits + (size_t)y * w->width + q.left,
                               &f->pixels[(size_t)(f->height - 1 - (y - f->place.top)) * f->width + q.left -
                                          f->place.left],
                               (q.right - q.left) * 4);
                    }
                }
            }
            missing(w, f, r);
        }
    }
}

// On the caller's thread
i64 present(win_call &c) {
    std::lock_guard g(windows_lock);
    auto i = windows.find((HWND)c.window);
    if (i == windows.end()) return 0;
    Win *w = i->second;
    int width = (int)c.a, height = (int)(c.a >> 32);
    if (width < 1 || height < 1) return 0;
    if (width != w->width || height != w->height) {
        if (w->dc) {
            DeleteDC(w->dc);
            DeleteObject(w->bitmap);
        }
        BITMAPINFO b{{sizeof(BITMAPINFOHEADER), width, -height, 1, 32, BI_RGB}};
        w->dc = CreateCompatibleDC(0);
        w->bitmap = CreateDIBSection(w->dc, &b, DIB_RGB_COLORS, (void **)&w->bits, 0, 0);
        SelectObject(w->dc, w->bitmap);
        w->width = width;
        w->height = height;
        c.rect = {0, 0, (double)width, (double)height};
        if (!w->bits) {
            w->width = 0;
            return 0;
        }
        w->own.resize(w->surfaces.empty() ? 0 : (size_t)width * height);
    }
    int x0 = std::clamp((int)floor(c.rect.x), 0, width), y0 = std::clamp((int)floor(c.rect.y), 0, height),
        x1 = std::clamp((int)ceil(c.rect.x + c.rect.w), x0, width),
        y1 = std::clamp((int)ceil(c.rect.y + c.rect.h), y0, height);
    GdiFlush();
    u32 *to = w->own.empty() ? w->bits : w->own.data();
    for (int y = y0; y < y1; y++)
        memcpy(to + (size_t)y * width + x0, (u8 *)c.p + y * c.b + x0 * 4, (x1 - x0) * 4);
    RECT r = {x0, y0, x1, y1};
    if (!w->own.empty()) compose(w, r);
    if (w->asked_at && (width == w->asked.cx && height == w->asked.cy || w->apart)) {
        w->took = (w->took * 2 + clock_ns(1) - w->asked_at) / 3;
        w->apart = w->took > (w->apart ? QUICK * 7 / 10 : QUICK);
        w->asked_at = 0;
        SetEvent(pictured);
    }
    show_changes(w, r);
    return 1;
}

// On the caller's thread
i64 surface(u32 op, win_call &c) {
    std::lock_guard g(windows_lock);
    if (op == WIN_SURFACE) {
        auto i = windows.find((HWND)c.window);
        if (i == windows.end()) return 0;
        Win *w = i->second;
        static u64 last = 0;
        if (w->surfaces.empty() && w->bits) {
            GdiFlush();
            w->own.assign(w->bits, w->bits + (size_t)w->width * w->height);
        }
        Surface *f = surfaces[++last] = new Surface{w};
        w->surfaces.push_back(f);
        return last;
    }
    auto i = surfaces.find(c.window);
    if (i == surfaces.end()) return 0;
    Surface *f = i->second;
    Win *w = f->window;
    RECT was = f->visible ? f->place : RECT{};
    auto pixels = [](win_rect r) {
        auto n = [](double v) { return (LONG)lround(std::clamp(v, -1e6, 1e6)); };
        return RECT{n(r.x), n(r.y), n(r.x + r.w), n(r.y + r.h)};
    };
    if (op == WIN_SURFACE_SET) {
        RECT place = pixels(c.rect), clip = c.p ? pixels(*(win_rect *)c.p) : place;
        bool visible = c.a & SURFACE_VISIBLE, opaque = c.a & SURFACE_OPAQUE;
        // Darling says it before each frame
        if (EqualRect(&place, &f->place) && EqualRect(&clip, &f->clip) && visible == f->visible && opaque == f->opaque)
            return 1;
        f->place = place;
        f->clip = clip;
        f->visible = visible;
        f->opaque = opaque;
    }
    if (w && op != WIN_SURFACE_SET) {
        std::erase(w->surfaces, f);
        if (op == WIN_SURFACE_FRONT) w->surfaces.push_back(f);
    }
    if (op == WIN_SURFACE_FREE) {
        surfaces.erase(i);
        f->visible = false;
    }
    if (w && f->width) {
        RECT now = f->visible ? f->place : RECT{};
        UnionRect(&now, &now, &was);
        GdiFlush();
        compose(w, now);
        show_changes(w, now);
    }
    if (op == WIN_SURFACE_FREE) {
        if (w && w->surfaces.empty()) w->own.clear();
        delete f;
    }
    return 1;
}

} // namespace ui

bool surface_size(u64 id, int &width, int &height) {
    std::lock_guard g(windows_lock);
    auto i = surfaces.find(id);
    if (i == surfaces.end()) return false;
    RECT &r = i->second->place;
    width = std::max(r.right - r.left, 1l);
    height = std::max(r.bottom - r.top, 1l);
    return true;
}

i64 surface_cost() { return cost; }

void surface_show(u64 id, int width, int height, const u32 *pixels, bool opaque, const std::vector<FilmHole> &holes) {
    u64 began = clock_ns(1);
    std::lock_guard g(windows_lock);
    auto i = surfaces.find(id);
    if (i == surfaces.end()) return;
    // The rows that changed, counted from the bottom
    Surface *f = i->second;
    int from = 0, to = height;
    size_t row = (size_t)width * 4;
    bool same = holes.size() == f->films.size() &&
                (holes.empty() || !memcmp(holes.data(), f->films.data(), holes.size() * sizeof(FilmHole)));
    if (!same) f->films = holes;
    if (same && f->width == width && f->height == height && (f->opaque || !opaque)) {
        while (from < to && !memcmp(&f->pixels[(size_t)from * width], pixels + (size_t)from * width, row))
            from++;
        while (to > from && !memcmp(&f->pixels[(size_t)(to - 1) * width], pixels + (size_t)(to - 1) * width, row))
            to--;
        if (from == to) return;
    }
    f->pixels.resize((size_t)width * height);
    f->width = width;
    f->height = height;
    f->opaque |= opaque;
    bool seen = f->window && f->visible;
    if (seen) GdiFlush();
    static const bool whole = GetEnvironmentVariableA("CIDER_WHOLE_PICTURES", 0, 0) != 0; // for comparison
    // Rows at a time: they are still in the processor's cache when they go on into the window's picture. missing()
    // looks at all of them
    int some =
        whole || f->place.right - f->place.left > width || f->place.bottom - f->place.top > height ? to - from : 48;
    for (int low = from, high; low < to; low = high) {
        high = std::min(to, low + some);
        memcpy(&f->pixels[(size_t)low * width], pixels + (size_t)low * width, (high - low) * row);
        if (seen) {
            RECT r = f->place;
            r.bottom = std::min(r.bottom, f->place.top + height - low);
            r.top += height - high;
            compose(f->window, r);
        }
    }
    if (seen) {
        RECT r = f->place;
        r.bottom = std::min(r.bottom, f->place.top + height - from);
        r.top += height - to;
        profile_frame(r.top, r.bottom);
        showing = began;
        show_changes(f->window, r);
    }
}
