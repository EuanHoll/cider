// Cider Setup.exe: puts Cider and the user's own copy of Safari on a PC, for this user only. By itself it opens a
// window. Options: a disk image (also dropped on the program), --folder <where to>, --uninstall, --test <folder that
// stands in for desktop, start menu and registry>.
#include "install.h"
#include <thread>
#include <commctrl.h>
#include <commdlg.h>
#include <dwmapi.h>
#include <richedit.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <wrl/client.h>
#pragma comment(lib, "comctl32")
#pragma comment(lib, "dwmapi")
#pragma comment(lib, "gdi32")
#pragma comment(lib, "ole32")
#pragma comment(lib, "shell32")

static const wchar_t *APPLE_PAGE = L"https://developer.apple.com/safari/resources/", *TITLE = L"Cider Setup";

// The controls; tests/setup.py uses these numbers
enum {
    PAGE_LINK = 100,
    CHOOSE,
    GO,
    CANCEL,
    AGAIN,
    START,
    CLOSE,
    REMOVE,
    KEEP,
    BAR,
    STEP,
    LICENCE,
    LINK,
    DESKTOP,
    STARTMENU,
    LINKS
};

enum { M_PROGRESS = WM_APP + 1, M_DONE, M_FAILED };

static HWND window;
static HFONT body_font, bold_font, title_font;
static HICON logo;
static Places *places;
static std::unique_ptr<Safari> safari;
static std::thread worker;
static bool background, closing, removed, removing;
static int left_, top_, dpi = 96;
static std::function<void()> page; // makes the present page again, for another scale
static std::vector<HWND> controls;

static int S(int v) { return MulDiv(v, dpi, 96); }

static constexpr int W = 580, H = 486, EDGE = 32, FOOT = 64;

static HWND add(const wchar_t *kind, const std::wstring &text, DWORD style, int id, int x, int y, int w, int h,
                HFONT f = nullptr, DWORD ex = 0) {
    HWND c = CreateWindowExW(ex, kind, text.c_str(), WS_CHILD | WS_VISIBLE | style, x, y, w, h, window,
                             (HMENU)(INT_PTR)id, 0, 0);
    SendMessageW(c, WM_SETFONT, (WPARAM)(f ? f : body_font), 0);
    controls.push_back(c);
    return c;
}

static void text(const std::wstring &t, HFONT f = nullptr, int id = -1, int gap = 14, int in = 0) {
    RECT r{0, 0, S(W - 2 * EDGE - in), 0};
    HDC dc = GetDC(window);
    SelectObject(dc, f ? f : body_font);
    DrawTextW(dc, t.c_str(), -1, &r, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    ReleaseDC(window, dc);
    add(L"STATIC", t, SS_NOPREFIX, id, S(EDGE + in), top_, S(W - 2 * EDGE - in), r.bottom + S(2), f);
    top_ += r.bottom + S(gap);
}

static MadeFor supported() {
    try {
        auto i = parts().files.find(L"files\\made-for.txt");
        return made_for(i == parts().files.end() ? nullptr : i->second);
    } catch (Error &) {
        return {};
    }
}

static std::wstring name_of(const MadeFor &m) {
    return L"Safari Technology Preview " + wide(m.release()) + L" for macOS 26";
}

// The image that this Cider was made for, on Apple's server
static void link(const MadeFor &m, int in = 0) {
    if (m.link.empty())
        return text(L"Download \x201c" + name_of(m) + L"\x201d from Apple\x2019s page.", nullptr, -1, 6);
    add(WC_LINK, L"<a>Download " + name_of(m) + L"</a> (from Apple)", WS_TABSTOP, LINK, S(EDGE + in), top_,
        S(W - 2 * EDGE - in), S(20));
    if (m.archive.empty()) {
        top_ += S(26);
        return;
    }
    top_ += S(21);
    add(WC_LINK,
        L"If Apple no longer has it: <a>the Internet Archive\x2019s copy</a>" +
            std::wstring(m.wayback.empty() ? L"" : L", or <a>a slower one</a>"),
        WS_TABSTOP, LINKS, S(EDGE + in), top_, S(W - 2 * EDGE - in), S(20));
    top_ += S(26);
}

// From right to left in the foot
static void button(const std::wstring &t, int id, bool main = false) {
    RECT r{};
    HDC dc = GetDC(window);
    SelectObject(dc, body_font);
    DrawTextW(dc, t.c_str(), -1, &r, DT_CALCRECT | DT_SINGLELINE);
    ReleaseDC(window, dc);
    int w = std::max<int>(S(96), r.right + S(32));
    left_ -= w;
    HWND b = add(L"BUTTON", t, WS_TABSTOP | (main ? BS_DEFPUSHBUTTON : BS_PUSHBUTTON), id, left_, S(H - FOOT + 16), w,
                 S(32));
    left_ -= S(10);
    if (main && !background) SetFocus(b);
}

static void begin(const std::wstring &title) {
    for (HWND c : controls)
        DestroyWindow(c);
    controls.clear();
    left_ = S(W - EDGE + 8);
    top_ = S(26);
    SendMessageW(add(L"STATIC", L"", SS_ICON | SS_REALSIZECONTROL, -1, S(EDGE), S(20), S(40), S(40)), STM_SETICON,
                 (WPARAM)logo, 0);
    text(title, title_font, -1, 14, 52);
    InvalidateRect(window, 0, TRUE);
}

static void show(std::function<void()> p) {
    page = std::move(p);
    page();
}

static void start_page();

static void error_page(const std::wstring &t) {
    show([t] {
        begin(L"That did not work");
        text(t);
        button(L"Close", CLOSE);
        button(L"Back", AGAIN, true);
    });
}

static void work_page(const wchar_t *title, bool cancel) {
    show([=] {
        begin(title);
        text(L" ", nullptr, STEP);
        HWND b = add(PROGRESS_CLASSW, L"", 0, BAR, S(EDGE), top_, S(W - 2 * EDGE), S(8));
        SendMessageW(b, PBM_SETRANGE32, 0, 1000);
        if (cancel) button(L"Cancel", CANCEL);
    });
}

static void work(const wchar_t *title, bool cancel, std::function<void(const Progress &)> f) {
    cancelled = false;
    work_page(title, cancel);
    if (worker.joinable()) worker.join();
    worker = std::thread([f] {
        try {
            ULONGLONG last = 0;
            const wchar_t *before = nullptr;
            f([&](double d, const wchar_t *step) {
                ULONGLONG now = GetTickCount64();
                if (now - last < 50 && step == before) return;
                last = now;
                before = step;
                PostMessageW(window, M_PROGRESS, (WPARAM)(d * 1000), (LPARAM)step);
            });
            PostMessageW(window, M_DONE, 0, 0);
        } catch (Error &e) {
            PostMessageW(window, M_FAILED, e.kind, (LPARAM) new std::wstring(e.text));
        } catch (std::bad_alloc &) {
            PostMessageW(window, M_FAILED, Error::Other,
                         (LPARAM) new std::wstring(L"There is not enough memory. Close some programs and try again."));
        }
    });
}

static std::function<void()> next; // what follows when the work is done

static void done_page() {
    show([] {
        begin(L"Safari is ready");
        bool d = places->on_desktop, s = places->in_start;
        text((d || s ? std::wstring(L"Start it with \x201cSafari\x201d ") +
                           (d && s ? L"on the desktop or in the Start menu"
                            : d    ? L"on the desktop"
                                   : L"in the Start menu")
                     : L"Start it with Safari.exe in " + places->target) +
             L". The first start takes a little longer.");
        text(L"Where things are", bold_font, -1, 6);
        text(L"\x2022  Menus: rest the pointer on the small handle in the middle of the window\x2019s top edge. The "
             L"Mac menus slide out: Safari, File, Edit, View and so on.",
             nullptr, -1, 6);
        text(L"\x2022  Settings: Ctrl + comma, or the menu Safari \x203a Settings\x2026 For example "
             L"\x201cGeneral\x201d for the home page and the downloads folder, \x201cSearch\x201d for the search "
             L"engine, \x201cTabs\x201d for how tabs look.",
             nullptr, -1, 6);
        text(L"\x2022  Keys: Ctrl takes the place of the Mac\x2019s Command key. Ctrl + T opens a tab, Ctrl + L goes "
             L"to the address, Ctrl + F searches in the page.",
             nullptr, -1, 6);
        text(L"\x2022  Move the window by the free places beside the address; a double click there enlarges it, "
             L"another one brings it back.");
        text(L"To remove it: Windows Settings, Apps, Cider.");
        button(L"Close", CLOSE);
        button(L"Start Safari", START, true);
    });
}

static void installed_page() {
    show([] {
        begin(L"Cider is installed");
        text(L"Safari is in " + places->target + L".");
        button(L"Remove\x2026", REMOVE);
        button(L"Start Safari", START, true);
    });
}

static void go() {
    next = done_page;
    work(L"Installing Safari", true, [](const Progress &p) { install(*places, *safari, p); });
}

static void licence_page() {
    show([] {
        begin(L"Apple\x2019s licence");
        text(L"Safari comes with these terms of Apple\x2019s. They allow it only on Apple hardware. Whether you go on "
             L"with it on this PC is your decision.",
             nullptr, -1, 10);
        static HMODULE rich = LoadLibraryW(L"Msftedit.dll");
        HWND e = add(MSFTEDIT_CLASS, L"", WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | WS_BORDER, LICENCE,
                     S(EDGE), top_, S(W - 2 * EDGE), S(H - FOOT - 72) - top_);
        top_ = S(H - FOOT - 62);
        auto choice = [](const wchar_t *t, int id, bool on) {
            HWND b = add(L"BUTTON", t, WS_TABSTOP | BS_AUTOCHECKBOX, id, S(EDGE), top_, S(W - 2 * EDGE), S(22));
            SendMessageW(b, BM_SETCHECK, on ? BST_CHECKED : BST_UNCHECKED, 0);
            top_ += S(26);
        };
        choice(L"Add Safari to the Start menu", STARTMENU, places->in_start);
        choice(L"Put a Safari shortcut on the desktop", DESKTOP, places->on_desktop);
        struct In {
            const Bytes &b;
            size_t at;
        } in{safari->licence, 0};
        EDITSTREAM s{(DWORD_PTR)&in, 0, [](DWORD_PTR c, BYTE *to, LONG n, LONG *got) -> DWORD {
                         auto &i = *(In *)c;
                         *got = (LONG)std::min<size_t>(n, i.b.size() - i.at);
                         memcpy(to, i.b.data() + i.at, *got);
                         i.at += *got;
                         return 0;
                     }};
        SendMessageW(e, EM_STREAMIN, SF_RTF, (LPARAM)&s);
        SendMessageW(e, EM_SETSEL, 0, 0);
        button(L"Cancel", AGAIN);
        button(L"Agree and install", GO, true);
    });
}

static void version_page(const MadeFor &m) {
    std::string major = safari->version.substr(0, 2), want = m.version.substr(0, 2);
    bool other_mac = safari->id == m.package && major != want;
    std::wstring known = name_of(m);
    show([=] {
        begin(L"Another version of Safari");
        text(other_mac ? L"This is the Safari Technology Preview for a different macOS version. Apple\x2019s page has "
                         L"two; Cider needs the one for macOS 26:"
                       : L"This is Safari Technology Preview " + wide(safari->release) + L" (" + wide(safari->version) +
                             L"). This Cider was made for " + known + L" (" + wide(m.version) + L"):");
        link(m);
        top_ += S(8);
        text(L"You can go on, but it may not start. A newer Cider may know this version.");
        button(L"Choose another", AGAIN, true);
        button(L"Go on anyway", GO);
    });
    next = licence_page;
}

static void check(const std::wstring &file) {
    next = [] {
        MadeFor m = supported();
        if (!m.version.empty() && (safari->version != m.version || safari->id != m.package))
            version_page(m);
        else
            licence_page();
    };
    work(L"Looking at your download", true, [file](const Progress &p) {
        p(0, L"Checking that it is unchanged and from Apple\x2026");
        safari.reset();
        safari = std::make_unique<Safari>(file);
        safari->check([&](double d) { p(d, L"Checking that it is unchanged and from Apple\x2026"); });
    });
}

static void choose() {
    Microsoft::WRL::ComPtr<IFileOpenDialog> d;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&d)))) return;
    COMDLG_FILTERSPEC f[] = {{L"Safari Technology Preview (*.dmg, *.warc.gz)", L"*.dmg;*.pkg;*.warc.gz;*.gz;*.warc"},
                             {L"All files", L"*.*"}};
    d->SetFileTypes(2, f);
    d->SetTitle(L"Choose the Safari that you downloaded");
    Microsoft::WRL::ComPtr<IShellItem> i;
    PWSTR p = 0;
    if (SUCCEEDED(d->Show(window)) && SUCCEEDED(d->GetResult(&i)) &&
        SUCCEEDED(i->GetDisplayName(SIGDN_FILESYSPATH, &p)))
        check(p);
    CoTaskMemFree(p);
}

static void start_page() {
    show([] {
        begin(L"Safari on Windows");
        text(L"Cider runs Apple\x2019s Safari Technology Preview on this PC. Safari itself is not part of Cider: you "
             L"need your own copy from Apple.");
        text(L"1.  Get the version that this Cider was made for:", nullptr, -1, 4);
        link(supported(), 21);
        text(L"2.  Choose the downloaded file here, or drop it on this window.");
        text(L"Apple\x2019s licence allows Safari Technology Preview only on Apple hardware. Whether you use it on "
             L"this PC is your decision.");
        text(L"Do not use it for passwords or banking. Web pages run in processes that are shut in, but that is young "
             L"work which nobody else has examined, and it is less tight than on a Mac.");
        text(L"Cider goes to " + places->target +
             L" and takes about 1.2 GB. It changes nothing else in Windows and needs no administrator.");
        button(L"Choose the download\x2026", CHOOSE, true);
        button(L"Open Apple\x2019s download page", PAGE_LINK);
    });
}

static void remove_page() {
    show([] {
        begin(L"Remove Cider and Safari?");
        text(L"This deletes " + places->target + L" and the shortcuts.");
        HWND k = add(L"BUTTON", L"Keep my Safari profile: bookmarks, settings, and the files that Safari downloaded",
                     WS_TABSTOP | BS_AUTOCHECKBOX | BS_MULTILINE | BS_TOP, KEEP, S(EDGE), top_, S(W - 2 * EDGE), S(40));
        SendMessageW(k, BM_SETCHECK, BST_CHECKED, 0);
        button(L"Cancel", CLOSE);
        button(L"Remove", REMOVE, true);
    });
}

static void remove_now() {
    bool keep = IsDlgButtonChecked(window, KEEP) == BST_CHECKED;
    removing = true;
    next = [keep] {
        show([keep] {
            begin(L"Cider was removed");
            text(keep ? L"Your Safari profile is still in " + places->target + L"\\root\\Users."
                      : L"Nothing of it is left.");
            button(L"Close", CLOSE, true);
        });
    };
    work(L"Removing", false, [keep](const Progress &p) { uninstall(*places, keep, p); });
}

static void fonts() {
    if (body_font) {
        DeleteObject(body_font);
        DeleteObject(bold_font);
        DeleteObject(title_font);
    }
    auto f = [](int size, int weight) {
        return CreateFontW(-S(size), 0, 0, 0, weight, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0,
                           weight > 400 ? L"Segoe UI Semibold" : L"Segoe UI");
    };
    body_font = f(14, 400);
    bold_font = f(14, 600);
    title_font = f(22, 600);
    if (logo) DestroyIcon(logo);
    logo = (HICON)LoadImageW(GetModuleHandleW(0), MAKEINTRESOURCEW(1), IMAGE_ICON, S(40), S(40), 0);
}

static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM w, LPARAM l) {
    switch (m) {
    case WM_COMMAND:
        // A button that is gone already
        if (HIWORD(w) || (LOWORD(w) != IDCANCEL && !GetDlgItem(h, LOWORD(w)))) return 0;
        switch (LOWORD(w)) {
        case PAGE_LINK: ShellExecuteW(h, L"open", APPLE_PAGE, 0, 0, SW_SHOWNORMAL); break;
        case CHOOSE: choose(); break;
        case CANCEL:
        case IDCANCEL:
            if (worker.joinable() && GetDlgItem(h, CANCEL)) {
                cancelled = true;
                EnableWindow(GetDlgItem(h, CANCEL), FALSE);
                SetDlgItemTextW(h, STEP, L"Cancelling\x2026");
            }
            break;
        case GO:
            if (next && !GetDlgItem(h, LICENCE)) {
                auto n = next;
                n();
            } else {
                go();
            }
            break;
        case AGAIN:
            if (places->ours && !parts().any())
                installed_page();
            else
                start_page();
            break;
        case REMOVE: GetDlgItem(h, KEEP) ? remove_now() : remove_page(); break;
        case CLOSE: DestroyWindow(h); break;
        case DESKTOP: places->on_desktop = IsDlgButtonChecked(h, DESKTOP) == BST_CHECKED; break;
        case STARTMENU: places->in_start = IsDlgButtonChecked(h, STARTMENU) == BST_CHECKED; break;
        case START:
            ShellExecuteW(h, L"open", places->at(L"Safari.exe").c_str(), 0, places->target.c_str(), SW_SHOWNORMAL);
            DestroyWindow(h);
            break;
        }
        return 0;
    case WM_DROPFILES: {
        wchar_t f[32768];
        UINT n = DragQueryFileW((HDROP)w, 0, f, 32768);
        DragFinish((HDROP)w);
        if (n && GetDlgItem(h, CHOOSE)) check(f);
        return 0;
    }
    case WM_NOTIFY:
        if (NMHDR *n = (NMHDR *)l; n->idFrom == LINKS && (n->code == NM_CLICK || n->code == NM_RETURN)) {
            MadeFor m = supported();
            const std::string &u = ((NMLINK *)l)->item.iLink ? m.wayback : m.archive;
            if (!u.empty()) ShellExecuteW(h, L"open", wide(u).c_str(), 0, 0, SW_SHOWNORMAL);
            return 0;
        }
        if (NMHDR *n = (NMHDR *)l; n->idFrom == LINK && (n->code == NM_CLICK || n->code == NM_RETURN)) {
            if (MadeFor m = supported(); !m.link.empty())
                ShellExecuteW(h, L"open", wide(m.link).c_str(), 0, 0, SW_SHOWNORMAL);
        }
        return 0;
    case M_PROGRESS:
        if (!cancelled) {
            SendDlgItemMessageW(h, BAR, PBM_SETPOS, w, 0);
            wchar_t t[200];
            GetDlgItemTextW(h, STEP, t, 200);
            if (l && wcscmp(t, (wchar_t *)l)) SetDlgItemTextW(h, STEP, (wchar_t *)l);
        }
        return 0;
    case M_DONE:
        if (worker.joinable()) worker.join();
        removed = removing;
        if (closing) {
            DestroyWindow(h);
        } else {
            auto n = next;
            n();
        }
        return 0;
    case M_FAILED: {
        std::unique_ptr<std::wstring> t((std::wstring *)l);
        if (worker.joinable()) worker.join();
        cancelled = false;
        if (closing)
            DestroyWindow(h);
        else if (w == Error::Cancelled)
            start_page();
        else
            error_page(*t);
        removing = false;
        return 0;
    }
    case WM_CTLCOLORSTATIC:
        SetBkColor((HDC)w, RGB(255, 255, 255));
        SetTextColor((HDC)w, RGB(32, 32, 32));
        return (LRESULT)GetStockObject(WHITE_BRUSH);
    case WM_CTLCOLORBTN: return (LRESULT)GetSysColorBrush(COLOR_BTNFACE);
    case WM_ERASEBKGND: {
        RECT r;
        GetClientRect(h, &r);
        FillRect((HDC)w, &r, (HBRUSH)GetStockObject(WHITE_BRUSH));
        r.top = S(H - FOOT);
        FillRect((HDC)w, &r, GetSysColorBrush(COLOR_BTNFACE));
        return 1;
    }
    case WM_DPICHANGED: {
        dpi = LOWORD(w);
        RECT *r = (RECT *)l;
        SetWindowPos(h, 0, r->left, r->top, r->right - r->left, r->bottom - r->top, SWP_NOZORDER | SWP_NOACTIVATE);
        fonts();
        bool keep = IsDlgButtonChecked(h, KEEP) == BST_CHECKED, had = GetDlgItem(h, KEEP);
        if (page) page();
        if (had) CheckDlgButton(h, KEEP, keep);
        return 0;
    }
    // Cleans up first
    case WM_CLOSE:
        if (worker.joinable()) {
            closing = cancelled = true;
            return 0;
        }
        DestroyWindow(h);
        return 0;
    case WM_DESTROY: PostQuitMessage(0); return 0;
    }
    return DefWindowProcW(h, m, w, l);
}

int WINAPI wWinMain(HINSTANCE self, HINSTANCE, PWSTR, int) {
    std::wstring file, folder, test;
    bool uninstalling = false;
    int argc;
    wchar_t **argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    for (int i = 1; i < argc; i++) {
        std::wstring a = argv[i];
        if (a == L"--uninstall")
            uninstalling = true;
        else if (a == L"--folder" && i + 1 < argc)
            folder = argv[++i];
        else if (a == L"--test" && i + 1 < argc)
            test = argv[++i];
        else
            file = a;
    }
    (void)CoInitializeEx(0, COINIT_APARTMENTTHREADED);
    background = GetEnvironmentVariableW(L"CIDER_BACKGROUND", 0, 0) != 0;
    INITCOMMONCONTROLSEX c{sizeof c, ICC_PROGRESS_CLASS | ICC_STANDARD_CLASSES | ICC_LINK_CLASS};
    InitCommonControlsEx(&c);
    std::unique_ptr<Places> p;
    try {
        if (folder.empty() && exists(own_folder() + L"\\installed.txt")) folder = own_folder();
        p = std::make_unique<Places>(folder, test);
    } catch (Error &e) {
        MessageBoxW(0, e.text.c_str(), TITLE, MB_ICONERROR);
        return 1;
    }
    places = p.get();
    try {
        parts();
    } catch (Error &e) {
        MessageBoxW(0, e.text.c_str(), TITLE, MB_ICONERROR);
        return 1;
    }
    WNDCLASSW k{};
    k.lpfnWndProc = proc;
    k.hInstance = self;
    k.lpszClassName = L"CiderSetup";
    k.hCursor = LoadCursorW(0, IDC_ARROW);
    k.hIcon = LoadIconW(self, MAKEINTRESOURCEW(1));
    RegisterClassW(&k);
    POINT at{};
    if (!background) GetCursorPos(&at);
    HMONITOR mon = MonitorFromPoint(at, MONITOR_DEFAULTTOPRIMARY);
    MONITORINFO mi{sizeof mi};
    GetMonitorInfoW(mon, &mi);
    DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
    window = CreateWindowExW(background ? WS_EX_NOACTIVATE : 0, k.lpszClassName, TITLE, style, mi.rcWork.left,
                             mi.rcWork.top, 100, 100, 0, 0, self, 0);
    dpi = GetDpiForWindow(window);
    RECT r{0, 0, S(W), S(H)};
    AdjustWindowRectExForDpi(&r, style, FALSE, 0, dpi);
    int w = r.right - r.left, h = r.bottom - r.top;
    SetWindowPos(window, background ? HWND_BOTTOM : 0, (mi.rcWork.left + mi.rcWork.right - w) / 2,
                 (mi.rcWork.top + mi.rcWork.bottom - h) / 2, w, h, SWP_NOACTIVATE | (background ? 0 : SWP_NOZORDER));
    fonts();
    DragAcceptFiles(window, TRUE);
    if (uninstalling) {
        remove_page();
    } else if (!file.empty()) {
        start_page();
        check(file);
    } else if (places->ours && !parts().any()) {
        installed_page();
    } else if (!parts().any()) {
        error_page(L"This download of Cider is not complete. Download it again.");
    } else {
        start_page();
    }
    ShowWindow(window, background ? SW_SHOWNOACTIVATE : SW_SHOWNORMAL);
    for (MSG m; GetMessageW(&m, 0, 0, 0) > 0;) {
        if (!IsDialogMessageW(window, &m)) {
            TranslateMessage(&m);
            DispatchMessageW(&m);
        }
    }
    if (worker.joinable()) worker.join();
    if (removed) remove_self(places->target);
    return 0;
}
