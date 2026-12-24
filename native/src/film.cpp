// Protected films (media/film.h). In WebKit's GPU process: starts ciderfilm.exe and passes messages to and from it.
// In Safari's own process: puts a film's surface into the window. That surface is Windows' own: this program can
// place it, not look into it. So the film is not a part of the window's picture; Windows composes it over the window,
// and over it once more the part of the window's picture that belongs there, with a hole where the film shows. A
// page's buttons stay in front.
#define _WIN32_WINNT 0x0A00
#include "host.h"
#include "window.h"
#include "share.h"
#include "../media/film.h"
#include "../media/media.h"
#include <condition_variable>
#include <d3d11_1.h>
#include <dcomp.h>
#include <dxgi1_3.h>
#include <thread>
#include <wrl/client.h>
#pragma comment(lib, "d3d11")
#pragma comment(lib, "dcomp")
#pragma comment(lib, "dxguid")
using Microsoft::WRL::ComPtr;

namespace {
// ---- the messages ----
std::mutex send_lock, queue_lock;
std::condition_variable arrived;
HANDLE to_film = 0;
bool tried = false;

struct Item {
    film_message m;
    std::vector<u8> data;
};

std::deque<Item> queue;
u32 asked = 0;
int answer = -1;

bool all(HANDLE h, void *p, DWORD size) {
    for (DWORD n = 0; size; size -= n, p = (u8 *)p + n)
        if (!ReadFile(h, p, size, &n, 0) || !n) return false;
    return true;
}

// With send_lock
bool start() {
    if (tried) return to_film != 0;
    tried = true;
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(0, exe, MAX_PATH);
    if (wchar_t *s = wcsrchr(exe, L'\\')) wcscpy(s + 1, L"ciderfilm.exe");
    if (!boxed && GetFileAttributesW(exe) == INVALID_FILE_ATTRIBUTES) return false;
    std::wstring in = L"\\\\.\\pipe\\cider-film-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
                      std::to_wstring(GetTickCount64()),
                 out = in + L"-back";
    auto pipe = [](const std::wstring &name, DWORD way) {
        return CreateNamedPipeW(name.c_str(), way | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_REJECT_REMOTE_CLIENTS, 1,
                                1 << 22, 1 << 22, 0, 0);
    };
    HANDLE a = pipe(in, PIPE_ACCESS_OUTBOUND), b = pipe(out, PIPE_ACCESS_INBOUND);
    std::wstring folder = to_windows("/Users/" + user_name() + "/Library/Application Support") + L"\\Cider PlayReady";
    std::wstring line = L"\"" + std::wstring(exe) + L"\" " + in + L" " + out + L" \"" + folder + L"\"";
    STARTUPINFOW s{sizeof s};
    PROCESS_INFORMATION p{};
    auto begin = [&] {
        // Shut in: this process starts nothing
        if (!boxed) return CreateProcessW(exe, line.data(), 0, 0, FALSE, CREATE_NO_WINDOW, 0, 0, &s, &p) != 0;
        wchar_t name[80] = {};
        wcsncpy(name, in.c_str(), 79);
        i64 h = server(H_FILM, {(u64)name});
        p.hProcess = h > 0 ? (HANDLE)h : 0;
        return h > 0;
    };
    if (a == INVALID_HANDLE_VALUE || b == INVALID_HANDLE_VALUE || !begin()) {
        CloseHandle(a);
        CloseHandle(b);
        return false;
    }
    // Its end of the pipes, or its end: whichever comes first
    std::thread([h = p.hProcess, in, out] {
        if (WaitForSingleObject(h, 15000) == WAIT_OBJECT_0) {
            for (auto &n : {in, out}) {
                HANDLE x = CreateFileW(n.c_str(), n == in ? GENERIC_READ : GENERIC_WRITE, 0, 0, OPEN_EXISTING, 0, 0);
                if (x != INVALID_HANDLE_VALUE) CloseHandle(x);
            }
        }
        CloseHandle(h);
    }).detach();
    if (p.hThread) CloseHandle(p.hThread);
    auto there = [](HANDLE h) { return ConnectNamedPipe(h, 0) || GetLastError() == ERROR_PIPE_CONNECTED; };
    if (!there(a) || !there(b)) {
        CloseHandle(a);
        CloseHandle(b);
        return false;
    }
    std::thread([b] {
        for (Item i; all(b, &i.m, sizeof i.m) && i.m.size <= 16 << 20;) {
            i.data.resize(i.m.size);
            if (i.m.size && !all(b, i.data.data(), i.m.size)) break;
            {
                std::lock_guard g(queue_lock);
                if (i.m.kind == FILM_ANSWER) {
                    if (i.m.id == asked) answer = i.m.number > 0;
                } else {
                    queue.push_back(std::move(i));
                }
            }
            arrived.notify_all();
            i = {};
        }
        CloseHandle(b);
        // The next film starts a new one
        {
            std::lock_guard g(send_lock);
            if (to_film) CloseHandle(to_film);
            to_film = 0;
            tried = false;
        }
        {
            std::lock_guard g(queue_lock);
            Item i{};
            i.m.kind = FILM_FAILED;
            i.m.id = ~0u;
            queue.push_back(i);
        }
        arrived.notify_all();
    }).detach();
    to_film = a;
    return true;
}
} // namespace

u64 film_call(u32 what, u64 argument) {
    if (what == MEDIA_FILM_ASK) {
        static std::mutex one;
        std::lock_guard g(one);
        auto &a = *(film_ask *)argument;
        film_message m{FILM_ASK, ++asked, a.soon, a.size};
        {
            std::lock_guard g(queue_lock);
            answer = -1;
        }
        film_send s{&m, a.data};
        if (!film_call(MEDIA_FILM_SEND, (u64)&s)) return 0;
        std::unique_lock g2(queue_lock);
        arrived.wait_for(g2, std::chrono::milliseconds(a.wait), [] { return answer >= 0; });
        return (u64)(i64)answer;
    }
    if (what == MEDIA_FILM_SEND) {
        auto &s = *(film_send *)argument;
        std::lock_guard g(send_lock);
        if (!start()) return 0;
        DWORD n;
        return WriteFile(to_film, s.message, sizeof(film_message), &n, 0) &&
               (!s.message->size || WriteFile(to_film, s.data, s.message->size, &n, 0));
    }
    auto &r = *(film_receive *)argument;
    std::unique_lock g(queue_lock);
    if (!arrived.wait_for(g, std::chrono::milliseconds(r.wait), [] { return !queue.empty(); })) return 0;
    r.message = queue.front().m;
    r.message.size = std::min<u32>(r.message.size, r.room);
    memcpy(r.data, queue.front().data.data(), r.message.size);
    queue.pop_front();
    // When -> how long ago
    if (r.message.kind == FILM_TIME) {
        LARGE_INTEGER t, f;
        QueryPerformanceCounter(&t);
        QueryPerformanceFrequency(&f);
        r.message.duration = std::max<i64>(0, (i64)((double)t.QuadPart / f.QuadPart * 1e7) - r.message.duration);
    }
    return 1;
}

// ---- the picture, on the thread of the windows ----
namespace {
ComPtr<ID3D11Device> device;
ComPtr<ID3D11DeviceContext> context;
ComPtr<IDCompositionDevice> composer;

bool ready() {
    static int state;
    if (state) return state == 1;
    state = 2;
    ComPtr<IDXGIDevice> d;
    if (FAILED(D3D11CreateDevice(0, D3D_DRIVER_TYPE_HARDWARE, 0, D3D11_CREATE_DEVICE_BGRA_SUPPORT, 0, 0,
                                 D3D11_SDK_VERSION, &device, 0, &context)) ||
        FAILED(device.As(&d)) || FAILED(DCompositionCreateDevice(d.Get(), IID_PPV_ARGS(&composer))))
        return false;
    state = 1;
    return true;
}

struct Shown {
    FilmHole hole{};
    ComPtr<IDCompositionVisual> film, over;
    ComPtr<IDCompositionSurface> front;
    u32 wide = 0, high = 0;
    int w = 0, h = 0;
    bool fresh = true;
};

struct View {
    ComPtr<IDCompositionTarget> target;
    ComPtr<IDCompositionVisual> root;
    std::vector<Shown> films;
    int top = 0;
};

std::map<HWND, View> views;

// r: the part of the surface; pixels: those of its first corner
HRESULT fill(IDCompositionSurface *s, const u32 *pixels, int row, RECT r) {
    RECT part = r;
    POINT to;
    ComPtr<ID3D11Texture2D> t;
    HRESULT e = s->BeginDraw(&part, IID_PPV_ARGS(&t), &to);
    if (FAILED(e)) return e;
    D3D11_BOX b = {(UINT)to.x, (UINT)to.y, 0, (UINT)(to.x + r.right - r.left), (UINT)(to.y + r.bottom - r.top), 1};
    context->UpdateSubresource(t.Get(), 0, &b, pixels, row * 4, 0);
    return s->EndDraw();
}

// The film's surface from ciderfilm
bool fetch(Shown &s) {
    static bool test = GetEnvironmentVariableW(L"CIDER_FILM_TEST", 0, 0) != 0;
    if (test) { // a plain green picture instead: tests look at where it is, and never at a film
        ComPtr<IDCompositionSurface> c;
        if (FAILED(composer->CreateSurface(64, 64, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_ALPHA_MODE_PREMULTIPLIED, &c)))
            return false;
        std::vector<u32> green(64 * 64, 0xff00a040);
        fill(c.Get(), green.data(), 64, {0, 0, 64, 64});
        s.film->SetContent(c.Get());
        s.wide = s.high = 64;
        return true;
    }
    wchar_t name[64];
    swprintf(name, 64, L"\\\\.\\pipe\\cider-film-%u", s.hole.process);
    u32 in[2] = {s.hole.film >> 8, GetCurrentProcessId()};

    struct {
        u64 handle;
        u32 w, h;
    } out{};

    DWORD n = 0;
    ComPtr<IUnknown> c;
    if (!CallNamedPipeW(name, in, sizeof in, &out, sizeof out, &n, 500) || n != sizeof out || !out.handle) return false;
    HRESULT e = composer->CreateSurfaceFromHandle((HANDLE)out.handle, &c);
    CloseHandle((HANDLE)out.handle);
    if (FAILED(e)) return false;
    s.film->SetContent(c.Get());
    s.wide = out.w;
    s.high = out.h;
    return true;
}
} // namespace

void film_paint(HWND h, const std::vector<FilmHole> &holes, const u32 *bits, int width, int height, RECT changed,
                int top) {
    auto i = views.find(h);
    if (holes.empty()) {
        if (i != views.end()) {
            views.erase(i);
            composer->Commit();
        }
        return;
    }
    if (!ready()) return;
    if (i == views.end()) {
        View v;
        if (FAILED(composer->CreateTargetForHwnd(h, FALSE, &v.target)) || FAILED(composer->CreateVisual(&v.root)) ||
            FAILED(v.target->SetRoot(v.root.Get())))
            return;
        i = views.emplace(h, std::move(v)).first;
    }
    View &v = i->second;
    bool commit = false;
    if (v.top != top) {
        v.root->SetOffsetY((float)(v.top = top));
        commit = true;
    }
    for (size_t k = v.films.size(); k--;) {
        if (std::none_of(holes.begin(), holes.end(), [&](auto &x) {
                return x.process == v.films[k].hole.process && x.film == v.films[k].hole.film;
            })) {
            v.root->RemoveVisual(v.films[k].film.Get());
            v.root->RemoveVisual(v.films[k].over.Get());
            v.films.erase(v.films.begin() + k);
            commit = true;
        }
    }
    for (auto &x : holes) {
        auto s = std::find_if(v.films.begin(), v.films.end(),
                              [&](auto &y) { return x.process == y.hole.process && x.film == y.hole.film; });
        if (s == v.films.end()) {
            Shown n;
            n.hole = x;
            n.hole.clip = {};
            if (FAILED(composer->CreateVisual(&n.film)) || FAILED(composer->CreateVisual(&n.over))) continue;
            if (!fetch(n)) {
                trace("      film %u of %u: no surface\n", x.film >> 8, x.process);
                continue;
            }
            // The film below
            v.root->AddVisual(n.over.Get(), TRUE, 0);
            v.root->AddVisual(n.film.Get(), FALSE, n.over.Get());
            v.films.push_back(n);
            s = v.films.end() - 1;
        }
        RECT c = x.clip, all = {0, 0, width, height};
        IntersectRect(&c, &c, &all);
        int w = c.right - c.left, t = c.bottom - c.top;
        if (w < 1 || t < 1) continue;
        if (s->fresh || !EqualRect(&x.place, &s->hole.place) || !EqualRect(&c, &s->hole.clip)) {
            float sx = (float)(x.place.right - x.place.left) / std::max(1u, s->wide),
                  sy = (float)(x.place.bottom - x.place.top) / std::max(1u, s->high);
            D2D_MATRIX_3X2_F m = {sx, 0, 0, sy, (float)x.place.left, (float)x.place.top};
            s->film->SetTransform(m);
            s->film->SetBitmapInterpolationMode(DCOMPOSITION_BITMAP_INTERPOLATION_MODE_LINEAR);
            s->film->SetClip(D2D_RECT_F{(c.left - x.place.left) / sx, (c.top - x.place.top) / sy,
                                        (c.right - x.place.left) / sx, (c.bottom - x.place.top) / sy});
            s->over->SetOffsetX((float)c.left);
            s->over->SetOffsetY((float)c.top);
            commit = true;
        }
        RECT part;
        bool draw = IntersectRect(&part, &c, &changed);
        if (!s->front || w != s->w || t != s->h) {
            s->front.Reset();
            if (FAILED(composer->CreateSurface(w, t, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_ALPHA_MODE_PREMULTIPLIED,
                                               &s->front)))
                continue;
            s->over->SetContent(s->front.Get());
            s->w = w;
            s->h = t;
            draw = true;
            part = c;
        } else if (c.left != s->hole.clip.left || c.top != s->hole.clip.top) {
            draw = true;
            part = c;
        }
        if (draw) {
            RECT to = part;
            OffsetRect(&to, -c.left, -c.top);
            fill(s->front.Get(), bits + (size_t)part.top * width + part.left, width, to);
            commit = true;
        }
        s->hole = x;
        s->hole.clip = c;
        s->fresh = false;
    }
    if (commit) composer->Commit();
}

void film_forget(HWND h) { views.erase(h); }
