// Dragging between Safari and Windows' programs (OLE). In: a window tells the Mac side what is over it (WE_DROP),
// which reads it (WIN_DROP) and says what it would do (WIN_DROP_ANSWER). Out: Safari's own drag goes on in its
// windows; where the pointer leaves them, Windows takes over with a copy of what is dragged (WIN_DRAG_OUT), and gives
// it back when the pointer returns. All of it is on the windows' thread, but for reading and answering.
#include "host.h"
#include "window.h"
#include <shlobj.h>
#include <shellapi.h>
#include <condition_variable>

// The drag that is over a window; the number of the last question and of the last one that was answered
static std::mutex lock;
static std::string over[DROP_KINDS];
static int asked, answered, answer;

static UINT url_format, html_format_, png_format, names_format, contents_format;
static bool dragging; // one of Safari's own is outside

static void formats() {
    if (url_format) return;
    url_format = RegisterClipboardFormatW(L"UniformResourceLocatorW");
    html_format_ = RegisterClipboardFormatW(L"HTML Format");
    png_format = RegisterClipboardFormatW(L"PNG");
    names_format = RegisterClipboardFormatW(L"FileGroupDescriptorW");
    contents_format = RegisterClipboardFormatW(L"FileContents");
}

static bool has(IDataObject *d, UINT f, LONG index = -1, DWORD medium = TYMED_HGLOBAL) {
    FORMATETC e{(CLIPFORMAT)f, 0, DVASPECT_CONTENT, index, medium};
    return d->QueryGetData(&e) == S_OK;
}

static std::string get(IDataObject *d, UINT f, LONG index = -1) {
    FORMATETC e{(CLIPFORMAT)f, 0, DVASPECT_CONTENT, index, TYMED_HGLOBAL | (index >= 0 ? TYMED_ISTREAM : 0u)};
    STGMEDIUM m{};
    std::string r;
    if (FAILED(d->GetData(&e, &m))) return r;
    if (m.tymed == TYMED_HGLOBAL) {
        if (void *p = GlobalLock(m.hGlobal)) {
            r.assign((char *)p, GlobalSize(m.hGlobal));
            GlobalUnlock(m.hGlobal);
        }
    } else if (m.tymed == TYMED_ISTREAM) {
        char b[65536];
        ULONG n;
        while (SUCCEEDED(m.pstm->Read(b, sizeof b, &n)) && n && r.size() < 1u << 30)
            r.append(b, n);
    }
    ReleaseStgMedium(&m);
    return r;
}

static std::wstring wide(const std::string &s) {
    std::wstring w((wchar_t *)s.data(), s.size() / 2);
    w.resize(wcsnlen(w.c_str(), w.size()));
    return w;
}

static std::string bytes(const std::wstring &w) { return std::string((char *)w.data(), w.size() * 2); }

// One that Windows takes, and no way into another folder
static std::wstring file_name(std::wstring n) {
    for (auto &c : n)
        if (c < 32 || wcschr(L"\\/:*?\"<>|", c)) c = L'-';
    if (n.size() > 120) {
        size_t dot = n.rfind(L'.');
        std::wstring end = dot != n.npos && n.size() - dot < 8 ? n.substr(dot) : L"";
        n = n.substr(0, 120 - end.size()) + end;
    }
    while (!n.empty() && (n.back() == L'.' || n.back() == L' '))
        n.pop_back();
    return n.empty() ? L"file" : n;
}

// ---- in ----
// Files that another program only makes when they are dropped (a picture from a browser, an attachment from Outlook)
// get a place in the user's folder for temporary files.
static std::vector<std::wstring> promised;

static std::wstring drop_folder() {
    wchar_t t[MAX_PATH + 1];
    static bool first = true;
    GetTempPathW(MAX_PATH, t);
    std::wstring f = std::wstring(t) + L"Cider drops\\";
    CreateDirectoryW(f.c_str(), 0);
    // Those of yesterday
    if (first) {
        WIN32_FIND_DATAW d;
        HANDLE h = FindFirstFileW((f + L"*").c_str(), &d);
        FILETIME now;
        GetSystemTimeAsFileTime(&now);
        auto n = [](FILETIME t) { return (u64)t.dwHighDateTime << 32 | t.dwLowDateTime; };
        if (h != INVALID_HANDLE_VALUE) {
            do
                if (!(d.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) && n(now) - n(d.ftLastWriteTime) > 864000000000ull)
                    DeleteFileW((f + d.cFileName).c_str());
            while (FindNextFileW(h, &d));
            FindClose(h);
        }
        first = false;
    }
    return f;
}

static void read(IDataObject *d) {
    std::string o[DROP_KINDS];
    promised.clear();
    FORMATETC e{CF_HDROP, 0, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM m{};
    if (SUCCEEDED(d->GetData(&e, &m))) {
        o[DROP_FILES] = clip_files(m.hGlobal);
        ReleaseStgMedium(&m);
    }
    std::wstring url = wide(get(d, url_format)), text = has(d, CF_UNICODETEXT) ? wide(get(d, CF_UNICODETEXT)) : L"";
    if (std::string g = o[DROP_FILES].empty() ? get(d, names_format) : ""; g.size() >= sizeof(FILEGROUPDESCRIPTORW)) {
        auto *f = (FILEGROUPDESCRIPTORW *)g.data();
        std::wstring folder;
        if (f->cItems <= 64 && g.size() >= sizeof(UINT) + f->cItems * sizeof(FILEDESCRIPTORW)) {
            for (UINT i = 0; i < f->cItems; i++) {
                std::wstring n(f->fgd[i].cFileName, wcsnlen(f->fgd[i].cFileName, MAX_PATH));
                if (!url.empty() && n.size() > 4 && !lstrcmpiW(n.c_str() + n.size() - 4, L".url") ||
                    f->fgd[i].dwFlags & FD_ATTRIBUTES && f->fgd[i].dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
                    promised.push_back(L"");
                    continue;
                }
                if (folder.empty()) folder = drop_folder();
                promised.push_back(folder + file_name(n));
                o[DROP_FILES] += from_windows(promised.back()) + '\0';
            }
        }
    }
    o[CLIP_TEXT] = bytes(text);
    o[DROP_URL] = bytes(url);
    if (has(d, html_format_)) o[CLIP_HTML] = clip_html_part(get(d, html_format_));
    if (o[DROP_FILES].empty() && has(d, png_format)) o[CLIP_PICTURE] = get(d, png_format);
    std::lock_guard g(lock);
    std::move(o, o + DROP_KINDS, over);
}

static void keep_promises(IDataObject *d) {
    for (size_t i = 0; i < promised.size(); i++) {
        if (!promised[i].empty()) {
            std::string s = get(d, contents_format, (LONG)i);
            HANDLE f = CreateFileW(promised[i].c_str(), GENERIC_WRITE, 0, 0, CREATE_ALWAYS, 0, 0);
            if (f == INVALID_HANDLE_VALUE) continue;
            for (size_t at = 0; at < s.size();) {
                DWORD n;
                if (!WriteFile(f, s.data() + at, (DWORD)std::min<size_t>(s.size() - at, 1 << 20), &n, 0)) break;
                at += n;
            }
            CloseHandle(f);
        }
    }
}

i64 drop_data(i64 kind, void *to, i64 room) {
    std::lock_guard g(lock);
    if (kind < 0 || kind >= DROP_KINDS) return 0;
    auto &s = over[kind];
    if (to) memcpy(to, s.data(), std::min((i64)s.size(), room));
    return (i64)s.size();
}

void drop_answer(i64 question, i64 what) {
    std::lock_guard g(lock);
    if (question > answered) {
        answered = (int)question;
        answer = (int)what;
    }
}

struct Target : IDropTarget {
    HWND h;
    ULONG count = 1;
    IDataObject *data = nullptr;
    DWORD allowed = 0;
    u64 since = 0;

    Target(HWND h) : h(h) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID i, void **o) override {
        if (i != IID_IUnknown && i != IID_IDropTarget) {
            *o = 0;
            return E_NOINTERFACE;
        }
        *o = this;
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override { return ++count; }

    ULONG STDMETHODCALLTYPE Release() override {
        ULONG n = --count;
        if (!n) delete this;
        return n;
    }

    // Never a move: a page that takes a file does not make its owner lose it.
    DWORD effect(DWORD offered) {
        std::lock_guard g(lock);
        return answer & offered & DROPEFFECT_COPY   ? DROPEFFECT_COPY
               : answer & offered & DROPEFFECT_LINK ? DROPEFFECT_LINK
               : answer ? offered & DROPEFFECT_COPY ? DROPEFFECT_COPY : offered & DROPEFFECT_LINK
                        : DROPEFFECT_NONE;
    }

    int ask(int code, POINTL p) {
        int n;
        {
            std::lock_guard g(lock);
            n = ++asked;
            if (code == DROP_ENTER) answer = 0;
        }
        drop_event(h, code, {p.x, p.y}, (int)allowed, n);
        return n;
    }

    void wait(int n) { // the Mac side may be waiting for this thread meanwhile
        for (int i = 0; i < 60; i++) {
            {
                std::lock_guard g(lock);
                if (answered >= n) return;
            }
            MsgWaitForMultipleObjectsEx(0, 0, 10, QS_SENDMESSAGE, 0);
            MSG m;
            PeekMessageW(&m, 0, 0, 0, PM_NOREMOVE | PM_QS_SENDMESSAGE);
        }
    }

    HRESULT STDMETHODCALLTYPE DragEnter(IDataObject *d, DWORD, POINTL p, DWORD *e) override {
        if (dragging) {
            *e = 0;
            return S_OK;
        }
        formats();
        allowed = *e;
        if (data) data->Release();
        (data = d)->AddRef();
        since = GetTickCount64();
        read(d);
        wait(ask(DROP_ENTER, p));
        *e = effect(*e);
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL p, DWORD *e) override {
        if (!data) {
            *e = 0;
            return S_OK;
        }
        {
            std::lock_guard g(lock);
            if (answered < asked) {
                p.x = INT_MIN;
            }
        }
        if (p.x != INT_MIN) ask(DROP_MOVE, p);
        *e = effect(*e);
        return S_OK;
    }

    void end() {
        if (data) data->Release();
        data = nullptr;
    }

    HRESULT STDMETHODCALLTYPE DragLeave() override {
        if (data) ask(DROP_LEAVE, {0, 0});
        end();
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE Drop(IDataObject *d, DWORD, POINTL p, DWORD *e) override {
        // A page needs a moment for its first answer
        if (!data) {
            *e = 0;
            return S_OK;
        }
        DWORD offered = *e;
        do {
            wait(ask(DROP_MOVE, p));
            *e = effect(offered);
        } while (!*e && GetTickCount64() - since < 1000 && (Sleep(15), 1));
        if (*e) keep_promises(d);
        ask(*e ? DROP_DROPPED : DROP_LEAVE, p);
        end();
        return S_OK;
    }
};

static std::map<HWND, Target *> targets;

void drops_start(HWND h) {
    static HRESULT ole = OleInitialize(0);
    if (FAILED(ole)) return;
    auto *t = new Target(h);
    targets[h] = t;
    RegisterDragDrop(h, t);
}

void drops_end(HWND h) {
    auto i = targets.find(h);
    if (i == targets.end()) return;
    RevokeDragDrop(h);
    i->second->Release();
    targets.erase(i);
}

// ---- out ----
static void put(IDataObject *d, UINT f, const void *p, size_t n, LONG index = -1) {
    STGMEDIUM m{TYMED_HGLOBAL};
    m.hGlobal = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, n + 2);
    if (!m.hGlobal) return;
    memcpy(GlobalLock(m.hGlobal), p, n);
    GlobalUnlock(m.hGlobal);
    if (index >= 0) GlobalReAlloc(m.hGlobal, n, GMEM_MOVEABLE);
    FORMATETC e{(CLIPFORMAT)f, 0, DVASPECT_CONTENT, index, TYMED_HGLOBAL};
    if (FAILED(d->SetData(&e, &m, TRUE))) GlobalFree(m.hGlobal);
}

static IDataObject *data_object(const win_drag &g) {
    IDataObject *d = nullptr;
    formats();
    if (FAILED(SHCreateDataObject(0, 0, 0, 0, IID_PPV_ARGS(&d)))) return nullptr;
    auto text = [](const uint16_t *s) { return std::wstring(s ? (const wchar_t *)s : L""); };
    std::wstring t = text(g.text), url = text(g.url), name = text(g.name);
    for (auto &c : url)
        if (c < 32) c = L' ';
    if (g.files && g.file_bytes) {
        std::wstring all;
        for (const char *p = g.files; p < g.files + g.file_bytes; p += strlen(p) + 1)
            all += to_windows(p) + L'\0';
        DROPFILES f{sizeof f};
        f.fWide = TRUE;
        std::string s((char *)&f, sizeof f);
        s += bytes(all) + std::string(2, 0);
        put(d, CF_HDROP, s.data(), s.size());
    } else if (g.picture.size ||
               !url.empty()) { // Windows' desktop and folders make a file of it: the picture, or a shortcut to the page
        std::string s = g.picture.size ? std::string((char *)g.picture.data, g.picture.size)
                                       : "[InternetShortcut]\r\nURL=" + wide_to_utf8(url) + "\r\n";
        if (!g.picture.size) name = (name.empty() ? L"Page" : name) + L".url";
        FILEGROUPDESCRIPTORW f{1};
        f.fgd[0].dwFlags = FD_FILESIZE | FD_UNICODE;
        f.fgd[0].nFileSizeLow = (DWORD)s.size();
        lstrcpynW(f.fgd[0].cFileName, file_name(name).c_str(), MAX_PATH);
        put(d, names_format, &f, sizeof f);
        put(d, contents_format, s.data(), s.size(), 0);
    }
    if (!url.empty()) {
        put(d, url_format, url.data(), url.size() * 2);
        if (t.empty()) t = url;
    }
    if (g.html.size) {
        std::string h = clip_html(std::string((char *)g.html.data, g.html.size));
        put(d, html_format_, h.data(), h.size());
    }
    if (!t.empty()) put(d, CF_UNICODETEXT, t.data(), t.size() * 2);
    return d;
}

struct Source : IDropSource {
    ULONG count = 1;
    bool back = false;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID i, void **o) override {
        if (i != IID_IUnknown && i != IID_IDropSource) {
            *o = 0;
            return E_NOINTERFACE;
        }
        *o = this;
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override { return ++count; }

    ULONG STDMETHODCALLTYPE Release() override {
        ULONG n = --count;
        if (!n) delete this;
        return n;
    }

    HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL escape, DWORD keys) override {
        if (escape) return DRAGDROP_S_CANCEL;
        if (!(keys & MK_LBUTTON)) return DRAGDROP_S_DROP;
        POINT p;
        GetCursorPos(&p);
        if (own_window_at(p)) {
            back = true;
            return DRAGDROP_S_CANCEL;
        }
        drag_moved(p);
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD) override { return DRAGDROP_S_USEDEFAULTCURSORS; }
};

static IDataObject *waiting;

bool drag_take(const win_drag &g) {
    if (waiting || dragging) return false;
    waiting = data_object(g);
    return waiting;
}

// -> what the other program did with it, DRAG_BACK or DRAG_ESCAPED
int drag_run(bool test) {
    IDataObject *d = waiting;
    waiting = nullptr;
    if (!d) return DRAG_BACK;
    static HRESULT ole = OleInitialize(0);
    (void)ole;
    int r;
    if (test) { // says what another program would get
        auto say = [&](const char *n, const std::string &s) {
            if (!s.empty()) fprintf(stderr, "cider: dragged out: %s: %s\n", n, s.substr(0, 400).c_str());
        };
        std::string s[DROP_KINDS];
        {
            std::lock_guard g(lock);
            std::copy(over, over + DROP_KINDS, s);
        }
        read(d);
        keep_promises(d);
        say("text", wide_to_utf8(wide(over[CLIP_TEXT])));
        say("address", wide_to_utf8(wide(over[DROP_URL])));
        say("html", over[CLIP_HTML]);
        for (auto &p : promised) {
            if (!p.empty()) {
                WIN32_FILE_ATTRIBUTE_DATA a{};
                GetFileAttributesExW(p.c_str(), GetFileExInfoStandard, &a);
                say("file", wide_to_utf8(p) + ", " + std::to_string(a.nFileSizeLow) + " bytes");
            }
        }
        if (std::string g = get(d, names_format); !g.empty())
            say("name", wide_to_utf8(((FILEGROUPDESCRIPTORW *)g.data())->fgd[0].cFileName));
        std::string f = over[DROP_FILES];
        for (auto &c : f)
            if (!c) c = '|';
        say("files", f);
        fflush(stderr);
        std::lock_guard g(lock);
        std::copy(s, s + DROP_KINDS, over);
        r = DROPEFFECT_COPY;
    } else {
        auto *s = new Source;
        DWORD effect = 0;
        dragging = true;
        HRESULT hr = DoDragDrop(d, s, DROPEFFECT_COPY | DROPEFFECT_LINK, &effect);
        dragging = false;
        r = s->back ? DRAG_BACK : hr == DRAGDROP_S_DROP ? (int)effect : DRAG_ESCAPED;
        s->Release();
    }
    d->Release();
    return r;
}

// A test's drag into a window: "e" enters, "o" moves, "d" drops, "l" leaves; then x,y in pixels, and for "e" lines of
// a letter (t, u, h, f, p: text, address, html, file, a promised file) and what it is.
i64 drop_test(HWND h, const std::wstring &s) {
    auto i = targets.find(h);
    if (i == targets.end()) return -1;
    Target *t = i->second;
    int x = 0, y = 0;
    swscanf(s.c_str() + 1, L"%d,%d", &x, &y);
    POINT p{x, y};
    ClientToScreen(h, &p);
    POINTL at{p.x, p.y};
    DWORD e = DROPEFFECT_COPY | DROPEFFECT_MOVE | DROPEFFECT_LINK;
    static IDataObject *d;
    if (s[0] == L'e') {
        std::wstring text, url, name;
        std::string html, files, picture;
        for (size_t a = s.find(L'\n'); a != s.npos;) {
            size_t b = s.find(L'\n', a + 1);
            std::wstring v = s.substr(a + 2, b == s.npos ? b : b - a - 2);
            switch (s[a + 1]) {
            case L't': text = v; break;
            case L'u': url = v; break;
            case L'h': html = wide_to_utf8(v); break;
            case L'f': files += from_windows(v) + '\0'; break;
            case L'p': name = v; picture = "a promised file";
            }
            a = b;
        }
        win_drag g{};
        g.text = text.empty() ? 0 : (uint16_t *)text.c_str();
        g.url = url.empty() ? 0 : (uint16_t *)url.c_str();
        g.name = (uint16_t *)name.c_str();
        g.html = {html.data(), (i64)html.size()};
        g.picture = {picture.data(), (i64)picture.size()};
        g.files = files.data();
        g.file_bytes = (i64)files.size();
        if (d) d->Release();
        d = data_object(g);
        t->DragEnter(d, MK_LBUTTON, at, &e);
    } else if (s[0] == L'o') {
        t->DragOver(MK_LBUTTON, at, &e);
    } else if (s[0] == L'd') {
        t->Drop(d, 0, at, &e);
    } else {
        t->DragLeave();
        e = 0;
    }
    return e;
}
