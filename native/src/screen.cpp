// Sharing a window or a screen: Windows' own list to choose from, and Windows' own pictures of what was chosen
// (Windows.Graphics.Capture), around which it draws a yellow border as long as that goes on. Nothing can be captured
// that the user has not picked in that list: there is no way to name a window or a screen from outside. For
// src/capture.cpp.
#include "host.h"
#include "screen.h"
#include "../media/media.h"
#include <d3d11.h>
#include <dwmapi.h>
#include <dxgi1_2.h>
#include <map>
#include <shobjidl_core.h>
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Graphics.Capture.h>
#include <winrt/Windows.Graphics.DirectX.h>
#include <winrt/Windows.Graphics.DirectX.Direct3D11.h>
#pragma comment(lib, "d3d11")
#pragma comment(lib, "dwmapi")
#pragma comment(lib, "runtimeobject")
using namespace winrt::Windows::Graphics::Capture;
using winrt::Windows::Graphics::DirectX::DirectXPixelFormat;
using winrt::Windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;

static std::mutex lock;

struct Picked {
    GraphicsCaptureItem item{nullptr};
    HWND window = 0;
};

static std::map<u32, Picked> picked;
static u32 count;
static std::atomic<u32> turn;

bool screen_can() {
    static bool b = [] {
        try {
            return GraphicsCaptureSession::IsSupported();
        } catch (...) {
            return false;
        }
    }();
    return b;
}

// The list belongs to the window in which the user has just said yes: the front one, if it is one of ours.
static HWND owner() {
    HWND h = GetForegroundWindow();
    DWORD pid = 0;
    GetWindowThreadProcessId(h, &pid);
    wchar_t name[MAX_PATH], own[MAX_PATH];
    DWORD n = MAX_PATH;
    HANDLE p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
    if (!p) return 0;
    BOOL ok = QueryFullProcessImageNameW(p, 0, name, &n);
    CloseHandle(p);
    GetModuleFileNameW(0, own, MAX_PATH);
    return ok && !_wcsicmp(name, own) ? h : 0;
}

// Windows does not say whether a window or a screen was picked, only its name and size. several: more than one looks
// like it.
struct Look {
    std::wstring title;
    winrt::Windows::Graphics::SizeInt32 size;
    HWND found = 0, same = 0;
    int titles = 0, sizes = 0;
};

static Look look(const GraphicsCaptureItem &item) {
    Look l{std::wstring(item.DisplayName()), item.Size()};
    if (l.title.empty()) return l;
    EnumWindows(
        [](HWND h, LPARAM p) -> BOOL {
            auto &l = *(Look *)p;
            wchar_t t[512];
            RECT r;
            if (!IsWindowVisible(h) || !GetWindowTextW(h, t, 512) || l.title != t) return TRUE;
            l.found = h;
            l.titles++;
            if (FAILED(DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &r, sizeof r))) GetWindowRect(h, &r);
            if (abs(r.right - r.left - l.size.Width) < 3 && abs(r.bottom - r.top - l.size.Height) < 3) {
                l.same = h;
                l.sizes++;
            }
            return TRUE;
        },
        (LPARAM)&l);
    return l;
}

static u32 keep(const GraphicsCaptureItem &item) {
    auto l = look(item);
    HWND h = l.titles == 1 ? l.found : l.sizes == 1 ? l.same : 0;
    std::lock_guard g(lock);
    if (picked.size() > 16) picked.erase(picked.begin());
    picked.emplace(++count, Picked{item, h});
    return count;
}

static DWORD WINAPI pick_thread(void *p) {
    auto &q = *(capture_pick *)p;
    u32 mine = turn;
    HWND own = 0;
    try {
        winrt::init_apartment(winrt::apartment_type::single_threaded);
        {
            GraphicsCapturePicker picker;
            HWND h = owner();
            if (!h) {
                h = own =
                    CreateWindowExW(WS_EX_TOOLWINDOW, L"STATIC", L"Cider", WS_POPUP, GetSystemMetrics(SM_CXSCREEN) / 2,
                                    GetSystemMetrics(SM_CYSCREEN) / 3, 1, 1, 0, 0, 0, 0);
            }
            winrt::check_hresult(picker.as<IInitializeWithWindow>()->Initialize(h));
            auto asked = picker.PickSingleItemAsync();
            while (asked.Status() == winrt::Windows::Foundation::AsyncStatus::Started) {
                if (turn != mine) {
                    asked.Cancel();
                    break;
                }
                MsgWaitForMultipleObjects(0, nullptr, FALSE, 50, QS_ALLINPUT);
                for (MSG m; PeekMessageW(&m, 0, 0, 0, PM_REMOVE);) {
                    TranslateMessage(&m);
                    DispatchMessageW(&m);
                }
            }
            if (asked.Status() == winrt::Windows::Foundation::AsyncStatus::Completed) {
                if (GraphicsCaptureItem item = asked.GetResults()) {
                    auto l = look(item);
                    q.kind = l.titles ? CAPTURE_WINDOW : CAPTURE_SCREEN;
                    q.width = item.Size().Width;
                    q.height = item.Size().Height;
                    q.number = keep(item);
                    WideCharToMultiByte(CP_UTF8, 0, l.title.c_str(), -1, q.name, sizeof q.name, 0, 0);
                    q.name[sizeof q.name - 1] = 0;
                }
            }
        }
        winrt::uninit_apartment();
    } catch (const winrt::hresult_error &e) {
        fprintf(stderr, "cider: Windows' list of windows and screens: %08x\n", (u32)e.code());
        q.number = 0;
    }
    if (own) DestroyWindow(own);
    return 0;
}

void screen_unpick() { turn++; }

void screen_pick(capture_pick &q) {
    q.number = 0;
    if (!screen_can()) return;
    turn++;
    if (HANDLE t = CreateThread(0, 0, pick_thread, &q, 0, 0)) {
        WaitForSingleObject(t, INFINITE);
        CloseHandle(t);
    }
}

void screen_watch(u32 number, double fps, const std::atomic<bool> &over, HANDLE wakeup,
                  const std::function<void(const u8 *, int, int, int)> &give) {
    GraphicsCaptureItem item{nullptr};
    HWND window;
    {
        std::lock_guard g(lock);
        auto i = picked.find(number);
        if (i == picked.end()) return;
        item = i->second.item;
        window = i->second.window;
    }
    // The event for that does not always come, so the window itself is looked at, too
    HANDLE news = CreateEventW(0, 0, 0, 0);
    std::atomic<bool> closed = false;
    try {
        winrt::com_ptr<ID3D11Device> d;
        winrt::com_ptr<ID3D11DeviceContext> c;
        IDirect3DDevice device{nullptr};
        for (auto type : {D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP}) {
            if (!d) {
                D3D11CreateDevice(nullptr, type, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0,
                                  D3D11_SDK_VERSION, d.put(), nullptr, c.put());
            }
        }
        if (d) {
            winrt::com_ptr<::IInspectable> i;
            winrt::check_hresult(CreateDirect3D11DeviceFromDXGIDevice(d.as<IDXGIDevice>().get(), i.put()));
            device = i.as<IDirect3DDevice>();
        }
        if (device) {
            auto size = item.Size();
            auto pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
                device, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, size);
            auto session = pool.CreateCaptureSession(item);
            auto arrived = pool.FrameArrived(winrt::auto_revoke, [&](auto &&, auto &&) { SetEvent(news); });
            auto gone = item.Closed(winrt::auto_revoke, [&](auto &&, auto &&) {
                closed = true;
                SetEvent(news);
            });
            session.StartCapture();
            winrt::com_ptr<ID3D11Texture2D> copy;
            D3D11_TEXTURE2D_DESC had{};
            ULONGLONG next = 0;
            HANDLE h[] = {news, wakeup};
            while (!over && !closed) {
                // Windows would give a picture for each one on the screen
                WaitForMultipleObjects(2, h, FALSE, 1000);
                if (over || closed || (window && !IsWindow(window))) break;
                ULONGLONG now = GetTickCount64();
                if (now < next) Sleep((DWORD)(next - now));
                Direct3D11CaptureFrame f{nullptr};
                while (auto g = pool.TryGetNextFrame())
                    f = g;
                if (!f) continue;
                next = GetTickCount64() + (ULONGLONG)(900 / fps);
                auto its = f.ContentSize();
                winrt::com_ptr<ID3D11Texture2D> t;
                winrt::check_hresult(f.Surface()
                                         .as<Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess>()
                                         ->GetInterface(__uuidof(ID3D11Texture2D), t.put_void()));
                D3D11_TEXTURE2D_DESC now_;
                t->GetDesc(&now_);
                int w = std::min((int)now_.Width, its.Width), H = std::min((int)now_.Height, its.Height);
                if (!copy || had.Width != now_.Width || had.Height != now_.Height) {
                    had = now_;
                    auto s = now_;
                    s.Usage = D3D11_USAGE_STAGING;
                    s.BindFlags = 0;
                    s.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
                    s.MiscFlags = 0;
                    copy = nullptr;
                    winrt::check_hresult(d->CreateTexture2D(&s, nullptr, copy.put()));
                }
                c->CopyResource(copy.get(), t.get());
                D3D11_MAPPED_SUBRESOURCE m;
                if (w >= 16 && H >= 16 && SUCCEEDED(c->Map(copy.get(), 0, D3D11_MAP_READ, 0, &m))) {
                    give((const u8 *)m.pData, (int)m.RowPitch, w, H);
                    c->Unmap(copy.get(), 0);
                }
                // The window has another size now
                if (its != size && its.Width > 0 && its.Height > 0) {
                    size = its;
                    f.Close();
                    pool.Recreate(device, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, size);
                }
            }
            arrived.revoke();
            gone.revoke();
            session.Close();
            pool.Close();
        }
    } catch (const winrt::hresult_error &e) {
        fprintf(stderr, "cider: pictures of a window or screen: %08x\n", (u32)e.code());
    }
    CloseHandle(news);
}
