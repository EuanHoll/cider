// Windows' pictures of a shared window (src/screen.cpp), of a window of this program's own, of which one pixel is on
// the screen (Windows does not draw one that is outside) and which takes no focus. Nothing else is looked at, and the
// list to pick from is not shown. Built and run by tests/webrtc.py window.
#define _WIN32_WINNT 0x0A00
#include "../../src/screen.cpp"
static COLORREF colour = RGB(200, 40, 30);

// A layered window's picture is whole, also where it is outside the screen
static void paint(HWND h) {
    RECT r;
    GetWindowRect(h, &r);
    SIZE s{r.right - r.left, r.bottom - r.top};
    POINT none{};
    BITMAPINFO b{{sizeof(BITMAPINFOHEADER), s.cx, -s.cy, 1, 32}};
    void *bits;
    HDC d = CreateCompatibleDC(0);
    HBITMAP m = CreateDIBSection(d, &b, 0, &bits, 0, 0);
    HGDIOBJ was = SelectObject(d, m);
    static int turn;
    turn++;
    for (int i = 0; i < s.cx * s.cy; i++) {
        ((u32 *)bits)[i] =
            0xff000000 | GetRValue(colour) << 16 | GetGValue(colour) << 8 | (i < 100 ? turn & 255 : GetBValue(colour));
    }
    BLENDFUNCTION f{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
    UpdateLayeredWindow(h, 0, 0, &s, d, &none, 0, &f, ULW_ALPHA);
    SelectObject(d, was);
    DeleteObject(m);
    DeleteDC(d);
}

static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM a, LPARAM b) { return DefWindowProcW(h, m, a, b); }

int main() {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    printf("can %d\n", screen_can());
    if (!screen_can()) return 0;
    // The list takes a window of another program as its owner (Safari's belongs to another process than the one that
    // asks). It is not shown.
    std::thread([] {
        winrt::init_apartment(winrt::apartment_type::single_threaded);
        GraphicsCapturePicker p;
        HRESULT r = p.as<IInitializeWithWindow>()->Initialize(GetShellWindow());
        printf("owner in another process: %08lx\n", r);
    }).join();
    static std::atomic<HWND> window;
    static std::atomic<bool> over = false;
    static std::atomic<int> pictures = 0, width = 0, height = 0;
    static std::atomic<u32> middle = 0;
    static HANDLE ended = CreateEventW(0, 1, 0, 0), wakeup = CreateEventW(0, 0, 0, 0);
    std::thread([] {
        WNDCLASSW c{};
        c.lpfnWndProc = proc;
        c.hInstance = GetModuleHandleW(0);
        c.lpszClassName = L"cider-screen-test";
        RegisterClassW(&c);
        // Of the leftmost screen: nothing is left of it
        static POINT corner{INT_MAX, 0};
        EnumDisplayMonitors(
            0, 0,
            [](HMONITOR, HDC, RECT *r, LPARAM) -> BOOL {
                if (r->left < corner.x) corner = {r->left, r->top};
                return TRUE;
            },
            0);
        HWND h =
            CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_LAYERED, c.lpszClassName, L"Cider screen test",
                            WS_POPUP, corner.x - 639, corner.y - 399, 640, 400, 0, 0, c.hInstance, 0);
        ShowWindow(h, SW_SHOWNOACTIVATE);
        SetTimer(h, 1, 20, [](HWND h, UINT, UINT_PTR, DWORD) { paint(h); });
        window = h;
        for (MSG m; GetMessageW(&m, 0, 0, 0) > 0;)
            DispatchMessageW(&m);
    }).detach();
    while (!window)
        Sleep(10);
    Sleep(300);
    GraphicsCaptureItem item{nullptr};
    HRESULT r = winrt::get_activation_factory<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()->CreateForWindow(
        window, winrt::guid_of<GraphicsCaptureItem>(), winrt::put_abi(item));
    if (FAILED(r)) {
        printf("no item %08lx\n", r);
        return 1;
    }
    static u32 number = keep(item);
    printf("item %ls %dx%d, a window: %d\n", item.DisplayName().c_str(), item.Size().Width, item.Size().Height,
           look(item).titles);
    fflush(stdout);
    std::thread([] {
        screen_watch(number, 30, over, wakeup, [](const u8 *p, int stride, int w, int h) {
            width = w;
            height = h;
            middle = *(const u32 *)(p + (size_t)stride * (h / 2) + w / 2 * 4) & 0xffffff;
            pictures++;
        });
        SetEvent(ended);
    }).detach();
    auto say = [&](const char *what) {
        printf("%s: %d pictures, %dx%d, middle %06x\n", what, pictures.exchange(0), width.load(), height.load(),
               middle.load());
        fflush(stdout);
    };
    Sleep(2000);
    say("2 s");
    colour = RGB(16, 64, 208);
    RECT q;
    GetWindowRect(window, &q);
    SetWindowPos(window, 0, q.right - 800, q.bottom - 500, 800, 500, SWP_NOZORDER | SWP_NOACTIVATE);
    Sleep(1500);
    say("larger, blue");
    PostMessageW(window, WM_CLOSE, 0, 0);
    printf("closed: %s\n", WaitForSingleObject(ended, 5000) == WAIT_OBJECT_0 ? "ended" : "still waiting");
    return 0;
}
