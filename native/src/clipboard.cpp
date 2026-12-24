// Windows' clipboard for the Mac side: text, HTML, pictures and files.
#include "window_state.h"
#include <shlobj.h>
#include <wincodec.h>
#pragma comment(lib, "windowscodecs")

namespace ui {

// A test's clipboard
std::string own[CLIP_KINDS];
i64 changes = 1;

// A test on the user's desktop leaves the user's clipboard alone and has one of its own
bool private_clipboard() {
    static int is = -1;
    if (is < 0) {
        USEROBJECTFLAGS f{};
        is = background && (!GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS, &f, sizeof f, 0) ||
                            f.dwFlags & WSF_VISIBLE);
    }
    return is;
}

// Pictures: Windows' own codecs (WIC) turn a Mac picture file into PNG and a bitmap, and a bitmap into PNG.
template <class T> struct Com {
    T *p = nullptr;

    ~Com() {
        if (p) p->Release();
    }

    T **operator&() { return &p; }

    T *operator->() { return p; }

    operator T *() { return p; }
};

IWICImagingFactory *codecs() {
    static IWICImagingFactory *f;
    if (!f) {
        CoInitializeEx(0, COINIT_APARTMENTTHREADED);
        CoCreateInstance(CLSID_WICImagingFactory, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f));
    }
    return f;
}

std::string to_png(IWICBitmapSource *picture) {
    Com<IStream> out;
    Com<IWICBitmapEncoder> e;
    Com<IWICBitmapFrameEncode> f;
    HGLOBAL g;
    std::string r;
    if (FAILED(CreateStreamOnHGlobal(0, TRUE, &out))) return r;
    if (FAILED(codecs()->CreateEncoder(GUID_ContainerFormatPng, 0, &e)) ||
        FAILED(e->Initialize(out, WICBitmapEncoderNoCache)) || FAILED(e->CreateNewFrame(&f, 0)) ||
        FAILED(f->Initialize(0)) || FAILED(f->WriteSource(picture, 0)) || FAILED(f->Commit()) || FAILED(e->Commit()) ||
        FAILED(GetHGlobalFromStream(out, &g)))
        return r;
    STATSTG s;
    out->Stat(&s, STATFLAG_NONAME);
    r.assign((char *)GlobalLock(g), s.cbSize.QuadPart);
    GlobalUnlock(g);
    return r;
}

// dib: for CF_DIB, on white, as programs that read that one do not know transparency
bool read_picture(const std::string &file, std::string &png, std::string &dib) {
    Com<IWICStream> in;
    Com<IWICBitmapDecoder> d;
    Com<IWICBitmapFrameDecode> f;
    Com<IWICFormatConverter> c;
    UINT w, h;
    if (!codecs() || FAILED(codecs()->CreateStream(&in)) ||
        FAILED(in->InitializeFromMemory((BYTE *)file.data(), (DWORD)file.size())) ||
        FAILED(codecs()->CreateDecoderFromStream(in, 0, WICDecodeMetadataCacheOnDemand, &d)) ||
        FAILED(d->GetFrame(0, &f)) || FAILED(codecs()->CreateFormatConverter(&c)) ||
        FAILED(c->Initialize(f, GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, 0, 0,
                             WICBitmapPaletteTypeCustom)) ||
        FAILED(c->GetSize(&w, &h)) || (u64)w * h > 1 << 28)
        return false;
    png = file.compare(0, 4, "\x89PNG") ? to_png(f) : file;
    size_t row = (size_t)w * 4;
    std::string from(row * h, 0);
    if (FAILED(c->CopyPixels(0, (UINT)row, (UINT)from.size(), (BYTE *)from.data()))) return false;
    BITMAPINFOHEADER head{sizeof head, (LONG)w, (LONG)h, 1, 32, BI_RGB};
    dib.assign((char *)&head, sizeof head);
    dib.resize(sizeof head + from.size());
    for (UINT y = 0; y < h; y++) {
        u32 *a = (u32 *)&from[(h - 1 - y) * row], *b = (u32 *)&dib[sizeof head + y * row];
        for (UINT x = 0; x < w; x++)
            b[x] = (a[x] & 0xffffff) + 0x10101 * (255 - (a[x] >> 24));
    }
    return !png.empty();
}

} // namespace ui

// Windows' "HTML Format" has the places of the copied part in front, counted in bytes.
std::string clip_html(const std::string &html) {
    static const char head[] =
        "Version:0.9\r\nStartHTML:%010zu\r\nEndHTML:%010zu\r\nStartFragment:%010zu\r\nEndFragment:%010zu\r\n",
                      before[] = "<html><body><!--StartFragment-->", after[] = "<!--EndFragment--></body></html>";
    char h[256];
    size_t n = snprintf(h, sizeof h, head, (size_t)0, (size_t)0, (size_t)0, (size_t)0), a = n + sizeof before - 1,
           b = a + html.size();
    snprintf(h, sizeof h, head, n, b + sizeof after - 1, a, b);
    return h + (before + html) + after;
}

std::string clip_html_part(const std::string &s) {
    auto number = [&](const char *name) {
        size_t i = s.find(name);
        return i == s.npos ? s.npos : (size_t)strtoull(s.c_str() + i + strlen(name), 0, 10);
    };
    size_t a = number("StartFragment:"), b = number("EndFragment:");
    return a < b && b <= s.size() ? "<meta charset=\"utf-8\">" + s.substr(a, b - a) : "";
}

// Of Explorer's: Mac paths, each with a zero at its end
std::string clip_files(void *hdrop) {
    HDROP h = (HDROP)hdrop;
    std::string r;
    UINT n = DragQueryFileW(h, 0xffffffff, 0, 0);
    for (UINT i = 0; i < n; i++) {
        std::wstring w(DragQueryFileW(h, i, 0, 0) + 1, 0);
        w.resize(DragQueryFileW(h, i, w.data(), (UINT)w.size()));
        if (std::string s = from_windows(w); !s.empty()) r += s + '\0';
    }
    return r;
}

namespace ui {

// Another program may have it for a while; what was copied would be lost
bool open_clipboard() {
    for (int i = 0; i < 200; i++) {
        if (OpenClipboard(control)) return true;
        Sleep(5);
    }
    return false;
}

// "f" and a Windows path or "t" and text on each line after the first
void copy_test(const std::wstring &s) {
    for (auto &o : own)
        o.clear();
    for (size_t a = s.find(L'\n'), b; a != s.npos; a = b) {
        b = s.find(L'\n', a + 1);
        std::wstring v = s.substr(a + 2, b == s.npos ? b : b - a - 2);
        if (s[a + 1] == L'f')
            own[CLIP_FILES] += from_windows(v) + '\0';
        else if (s[a + 1] == L't')
            own[CLIP_TEXT].assign((char *)v.data(), v.size() * 2);
    }
    changes++;
}

// WIN_CLIPBOARD, WIN_COPY and WIN_PASTE
i64 clipboard(int op, win_call &c) {
    static const UINT html = RegisterClipboardFormatW(L"HTML Format"), png = RegisterClipboardFormatW(L"PNG");
    bool apart = private_clipboard();
    auto give = [&](const std::string &s) {
        if (c.p) memcpy(c.p, s.data(), std::min((i64)s.size(), c.a));
        return (i64)s.size();
    };
    if (op == WIN_CLIPBOARD && apart) {
        int kinds = 0;
        for (int i = 0; i < CLIP_KINDS; i++)
            kinds |= !own[i].empty() << i;
        return c.a ? kinds : changes;
    }
    if (op == WIN_CLIPBOARD) {
        return c.a ? !!IsClipboardFormatAvailable(CF_UNICODETEXT) << CLIP_TEXT |
                         !!IsClipboardFormatAvailable(html) << CLIP_HTML |
                         (IsClipboardFormatAvailable(png) || IsClipboardFormatAvailable(CF_BITMAP)) << CLIP_PICTURE |
                         !!IsClipboardFormatAvailable(CF_HDROP) << CLIP_FILES
                   : GetClipboardSequenceNumber();
    }
    if (op == WIN_COPY) {
        std::string s[CLIP_KINDS], dib;
        for (int i = 0; i < CLIP_KINDS; i++)
            if (auto &p = ((win_clip *)c.p)[i]; p.size) s[i].assign((char *)p.data, p.size);
        if (!s[CLIP_PICTURE].empty() && !read_picture(std::string(s[CLIP_PICTURE]), s[CLIP_PICTURE], dib))
            s[CLIP_PICTURE].clear();
        if (apart) {
            std::move(s, s + CLIP_KINDS, own);
            return ++changes;
        }
        if (!open_clipboard()) return 0;
        auto put = [](UINT format, const std::string &s) {
            HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, s.size() + 2);
            memcpy(GlobalLock(g), s.data(), s.size());
            GlobalUnlock(g);
            if (!SetClipboardData(format, g)) GlobalFree(g);
        };
        EmptyClipboard();
        if (!s[CLIP_TEXT].empty()) put(CF_UNICODETEXT, s[CLIP_TEXT]);
        if (!s[CLIP_HTML].empty()) put(html, clip_html(s[CLIP_HTML]));
        if (!s[CLIP_PICTURE].empty()) {
            put(png, s[CLIP_PICTURE]);
            put(CF_DIB, dib);
        }
        CloseClipboard();
        return 1;
    }
    if (c.b < 0 || c.b >= CLIP_KINDS) return 0;
    if (apart) return give(own[c.b]);
    // The size is asked for first
    static std::string last[CLIP_KINDS];
    static DWORD read[CLIP_KINDS];
    DWORD now = GetClipboardSequenceNumber();
    if (read[c.b] == now) return give(last[c.b]);
    if (!open_clipboard()) return 0;
    std::string &r = last[c.b];
    r.clear();
    auto get = [&](UINT format) {
        if (HANDLE g = GetClipboardData(format)) {
            if (void *p = GlobalLock(g)) {
                r.assign((char *)p, GlobalSize(g));
                GlobalUnlock(g);
            }
        }
    };
    if (c.b == CLIP_TEXT) {
        get(CF_UNICODETEXT);
        r.resize(wcsnlen((wchar_t *)r.data(), r.size() / 2) * 2);
    } else if (c.b == CLIP_HTML) {
        get(html);
        r = clip_html_part(r);
    } else if (c.b == CLIP_FILES) {
        if (HDROP h = (HDROP)GetClipboardData(CF_HDROP)) r = clip_files(h);
    } else if (get(png); r.empty() && codecs()) {
        if (HBITMAP b = (HBITMAP)GetClipboardData(CF_BITMAP)) {
            if (Com<IWICBitmap> p; SUCCEEDED(codecs()->CreateBitmapFromHBITMAP(b, 0, WICBitmapIgnoreAlpha, &p)))
                r = to_png(p);
        }
    }
    CloseClipboard();
    read[c.b] = now;
    return give(r);
}

} // namespace ui
