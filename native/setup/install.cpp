// See install.h.
#include "install.h"
#include <algorithm>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <shlobj.h>
#include <tlhelp32.h>
#include <wincodec.h>
#include <winioctl.h>
#include <wrl/client.h>
#pragma comment(lib, "windowscodecs")
#pragma comment(lib, "shell32")
#pragma comment(lib, "ole32")
#pragma comment(lib, "advapi32")
#pragma comment(lib, "user32")
using Microsoft::WRL::ComPtr;
constexpr u32 IO_REPARSE_TAG_LX_SYMLINK = 0xa000001d;

static const char *APP = "Applications/Safari Technology Preview.app/";

// All that Cider puts into its folder
static const wchar_t *ITEMS[] = {L"root",     L"build",        L"Safari.exe",    L"Safari.ico",
                                 L"Licences", L"made-for.txt", L"installed.txt", L"Cider Setup.exe"};
static const wchar_t *NEW = L"unfinished", *OLD = L"before";

bool exists(const std::wstring &p) { return GetFileAttributesW(p.c_str()) != INVALID_FILE_ATTRIBUTES; }

static std::wstring full(const std::wstring &p) {
    wchar_t b[32768];
    DWORD n = GetFullPathNameW(p.c_str(), 32768, b, 0);
    return std::wstring(b, n);
}

// Without the limit of 260 letters
static std::wstring lng(const std::wstring &p) { return p.rfind(L"\\\\", 0) == 0 ? p : L"\\\\?\\" + full(p); }

static void folder(const std::wstring &p) {
    if (!CreateDirectoryW(p.c_str(), 0)) {
        DWORD e = GetLastError(), a = GetFileAttributesW(p.c_str());
        if (a == INVALID_FILE_ATTRIBUTES || !(a & FILE_ATTRIBUTE_DIRECTORY) || a & FILE_ATTRIBUTE_REPARSE_POINT)
            windows_error(L"Making the folder " + p, e);
    }
}

static void folders(const std::wstring &p) {
    size_t i = p.rfind(L'\\');
    if (!exists(p) && i != p.npos && i > 2) folders(p.substr(0, i));
    if (!exists(p)) folder(p);
}

static void write(const std::wstring &p, View v) {
    HANDLE h = CreateFileW(p.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0);
    if (h == INVALID_HANDLE_VALUE) windows_error(L"Writing " + p);
    for (size_t at = 0; at < v.n;) {
        DWORD n;
        if (!WriteFile(h, v.p + at, (DWORD)std::min<size_t>(v.n - at, 1 << 24), &n, 0) || !n) {
            DWORD e = GetLastError();
            CloseHandle(h);
            windows_error(L"Writing " + p, e);
        }
        at += n;
    }
    CloseHandle(h);
}

static void copy(const std::wstring &from, const std::wstring &to) {
    if (!CopyFileW(from.c_str(), to.c_str(), TRUE)) windows_error(L"Copying " + from);
    DeleteFileW((to + L":Zone.Identifier").c_str());
}

static void copy(Source &from, const std::wstring &to) {
    HANDLE h = CreateFileW(to.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, 0, 0);
    if (h == INVALID_HANDLE_VALUE) windows_error(L"Writing " + to);
    std::unique_ptr<void, decltype(&CloseHandle)> close(h, CloseHandle);
    for (u64 at = 0; at < from.size;) {
        Bytes b = from.bytes(at, (size_t)std::min<u64>(from.size - at, 4 << 20));
        DWORD n;
        if (!WriteFile(h, b.data(), (DWORD)b.size(), &n, 0) || n != b.size()) windows_error(L"Writing " + to);
        at += n;
    }
}

// As cider itself makes them (src/files.cpp); needs no special right
static void link(const std::wstring &p, const std::string &target) {
    HANDLE h = CreateFileW(p.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0);
    if (h == INVALID_HANDLE_VALUE) windows_error(L"Writing " + p);
    Bytes b(12 + target.size());
    u32 tag = IO_REPARSE_TAG_LX_SYMLINK, two = 2;
    u16 n = (u16)(4 + target.size());
    memcpy(&b[0], &tag, 4);
    memcpy(&b[4], &n, 2);
    memcpy(&b[8], &two, 4);
    memcpy(&b[12], target.data(), target.size());
    DWORD got;
    BOOL ok = DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, b.data(), (DWORD)b.size(), 0, 0, &got, 0);
    DWORD e = GetLastError();
    CloseHandle(h);
    if (!ok) windows_error(L"Making the link " + p, e);
}

// Never goes through a link; what is in use stays
void delete_tree(const std::wstring &path) {
    std::vector<std::wstring> dirs{path};
    DWORD a = GetFileAttributesW(path.c_str());
    if (a == INVALID_FILE_ATTRIBUTES) return;
    if (!(a & FILE_ATTRIBUTE_DIRECTORY) || a & FILE_ATTRIBUTE_REPARSE_POINT) {
        a &FILE_ATTRIBUTE_DIRECTORY ? RemoveDirectoryW(path.c_str()) : DeleteFileW(path.c_str());
        return;
    }
    std::vector<std::wstring> files;
    for (size_t i = 0; i < dirs.size(); i++) {
        WIN32_FIND_DATAW f;
        HANDLE h = FindFirstFileExW((dirs[i] + L"\\*").c_str(), FindExInfoBasic, &f, FindExSearchNameMatch, 0,
                                    FIND_FIRST_EX_LARGE_FETCH);
        if (h == INVALID_HANDLE_VALUE) continue;
        do {
            std::wstring n = f.cFileName, p = dirs[i] + L"\\" + n;
            if (n == L"." || n == L"..") continue;
            bool dir = f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY;
            if (f.dwFileAttributes & FILE_ATTRIBUTE_READONLY) SetFileAttributesW(p.c_str(), FILE_ATTRIBUTE_NORMAL);
            if (dir && f.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
                RemoveDirectoryW(p.c_str());
            else if (dir)
                dirs.push_back(p);
            else
                files.push_back(p);
        } while (FindNextFileW(h, &f));
        FindClose(h);
    }
    std::atomic<size_t> next{0};
    std::vector<std::thread> t;
    for (int i = 0; i < 4; i++) {
        t.emplace_back([&] {
            for (size_t k; (k = next++) < files.size();)
                DeleteFileW(files[k].c_str());
        });
    }
    for (auto &x : t)
        x.join();
    for (size_t i = dirs.size(); i--;)
        RemoveDirectoryW(dirs[i].c_str());
}

bool running(const std::wstring &folder) {
    std::wstring f = full(folder) + L"\\";
    bool found = false;
    HANDLE s = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    PROCESSENTRY32W e{sizeof e};
    for (BOOL ok = Process32FirstW(s, &e); ok && !found; ok = Process32NextW(s, &e)) {
        if (e.th32ProcessID == GetCurrentProcessId()) continue;
        HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, e.th32ProcessID);
        if (!h) continue;
        wchar_t p[32768];
        DWORD n = 32768;
        if (QueryFullProcessImageNameW(h, 0, p, &n) && !_wcsnicmp(p, f.c_str(), f.size())) found = true;
        CloseHandle(h);
    }
    CloseHandle(s);
    return found;
}

// ---- the user's Safari ----
static std::string attribute(const Xml &x, const char *n) {
    auto i = x.attributes.find(n);
    return i == x.attributes.end() ? "" : i->second;
}

Safari::Safari(const std::wstring &path) : package(std::make_unique<Package>(package_in(open_file(path)))) {
    folder = "SafariPackage.pkg/";
    Bytes b = package->get(folder + "PackageInfo");
    if (b.empty()) {
        folder.clear();
        b = package->get("PackageInfo");
    }
    if (b.empty()) throw Error{Error::Wrong, L"This is a package of Apple's, but not Safari Technology Preview."};
    Xml x = parse_xml(b);
    id = attribute(x, "identifier");
    static const std::string known = "com.apple.pkg.SafariTechPreview";
    if (id.compare(0, known.size(), known))
        throw Error{Error::Wrong, L"This is a package of Apple's, but not Safari Technology Preview."};
    release = id.substr(known.size());
    if (release.size() > 20) release.resize(20);
    std::function<void(const Xml &)> walk = [&](const Xml &e) {
        if (e.name == "bundle" && attribute(e, "id") == "com.apple.SafariTechnologyPreview" &&
            !attribute(e, "CFBundleVersion").empty())
            version = attribute(e, "CFBundleVersion");
        for (auto &c : e.children)
            walk(c);
    };
    walk(x);
    if (version.size() > 60) version.resize(60);
    licence = package->get("Resources/English.lproj/License.rtf");
}

struct Counting : Source {
    SourceP s;
    std::function<void(double)> f;

    Counting(SourceP s, std::function<void(double)> f) : s(s), f(f) { size = s->size; }

    void get(u64 at, u8 *to, size_t n) override {
        s->read(at, to, n);
        f((double)(at + n) / size);
    }
};

void Safari::check(const std::function<void(double)> &progress) {
    StreamP s = payload([&](double d) { progress(licence.empty() ? d * .3 : d); });
    if (!licence.empty()) return;
    static const std::string end = "/SafariPreReleaseSeedSoftwareSLA.rtf";

    struct Found {};

    auto &i = package->items.at(folder + "Payload");
    s = unpack(std::make_shared<Counting>(pieces(package->file, {{0, package->heap + i.offset, i.size}}, i.size),
                                          [&](double d) { progress(.3 + d * .7); }));
    try {
        cpio(
            *s, [&](const Entry &e) { return e.file() && e.size < 1 << 20 && e.name.ends_with(end); },
            [&](Entry &e) {
                if (!e.name.ends_with(end)) return;
                licence = std::move(e.data);
                throw Found{};
            });
    } catch (Found &) {
        return;
    }
    std::string none =
        "{\\rtf1 Apple's licence is not in this package. Read it on Apple's page: www.apple.com/legal/sla}";
    licence.assign(none.begin(), none.end());
}

MadeFor made_for(SourceP file) {
    MadeFor m;
    if (!file) return m;
    Bytes b = file->bytes(0, (size_t)std::min<u64>(file->size, 4096));
    std::string t((char *)b.data(), b.size()), line;
    std::vector<std::string> l(1);
    for (char c : t) {
        if (c == '\n')
            l.push_back("");
        else if (c != '\r')
            l.back() += c;
    }
    l.resize(6);
    // No other sites are opened
    auto only = [](std::string u, const std::string &site) {
        return u.compare(0, site.size(), site) ||
                       u.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:") !=
                           u.npos
                   ? ""
                   : u;
    };
    return {l[0],
            l[1],
            l[2],
            only(l[3], "https://secure-appldnld.apple.com/"),
            only(l[4], "https://archive.org/download/"),
            only(l[5], "https://web.archive.org/web/")};
}

std::string MadeFor::release() const {
    size_t i = package.find("Preview");
    return i == package.npos ? "" : package.substr(i + 7);
}

// ---- unpacking ----
std::wstring safe_path(const std::string &name, bool strict) {
    auto bad = [&]() {
        throw Error{Error::Damaged,
                    L"The download has a file that would lie outside Cider's folder. Cider does not use it."};
    };
    std::string n = name;
    while (n.rfind("./", 0) == 0)
        n.erase(0, 2);
    if (n.empty() || n == ".") return L"";
    if (n[0] == '/' || n.size() > 1024) bad();
    std::wstring out;
    for (size_t i = 0; i <= n.size();) {
        size_t j = std::min(n.find('/', i), n.size());
        std::string c = n.substr(i, j - i);
        i = j + 1;
        if (c.empty() && i > n.size()) break;
        if (c.empty() || c == "." || c == ".." || c.size() > 255) bad();
        // Names that Windows makes, but cannot open or delete in the usual way
        std::wstring w = wide(c);
        if (strict) {
            static const wchar_t *devices[] = {L"CON", L"PRN", L"AUX", L"NUL", L"COM", L"LPT"};
            for (auto d : devices)
                if (!_wcsnicmp(w.c_str(), d, 3) && (w.size() == 3 || (w.size() == 4 && iswdigit(w[3])))) bad();
            if (w.empty() || w.back() == L'.' || w.back() == L' ') bad();
        }
        // Names that Windows forbids, as src/files.cpp and WSL do
        for (auto &x : w)
            if (x < 32 || wcschr(L"<>:\"|?*\\", x)) x = (wchar_t)(0xf000 + x);
        out += (out.empty() ? L"" : L"\\") + w;
    }
    return out;
}

// Stays in the folder `path` starts with
bool safe_link(const std::string &path, const std::string &target) {
    if (target.empty() || target[0] == '/') return false;
    int depth = (int)std::count(path.begin(), path.end(), '/');
    for (size_t i = 0; i <= target.size();) {
        size_t j = std::min(target.find('/', i), target.size());
        std::string c = target.substr(i, j - i);
        if (c == "..") {
            if (--depth < 0) return false;
        } else if (!c.empty() && c != ".") {
            depth++;
        }
        i = j + 1;
    }
    return true;
}

// The x86-64 part of a universal program
static View intel(View d) {
    if (d.n < 8 || be32(d.p) != 0xcafebabe || be32(d.p + 4) > 7) return d;
    View best = d;
    bool found = false;
    for (u32 i = 0; i < be32(d.p + 4); i++) {
        const u8 *a = d.at(8 + 20ull * i, 20);
        if (be32(a) == 0x01000007 && (!found || (be32(a + 4) & 0xffffff) == 3)) {
            best = d.part(be32(a + 8), be32(a + 12));
            found = true;
        }
    }
    return best;
}

static bool is_intel(View d) { return d.n >= 32 && le32(d.p) == 0xfeedfacf && le32(d.p + 4) == 0x01000007; }

// tools/unlock_data_const.py says why
static void unlock(u8 *p, size_t n) {
    View d(p, n);
    if (n < 32 || le32(p) != 0xfeedfacf) return;
    u64 o = 32;
    for (u32 i = le32(p + 16); i; i--) {
        const u8 *c = d.at(o, 8);
        u32 size = le32(c + 4);
        if (size < 8) damaged("a program's list of parts");
        if (le32(c) == 0x19 && size >= 72 && !memcmp(d.at(o, 72) + 8, "__DATA_CONST", 13)) p[o + 68] &= ~0x10;
        o += size;
    }
}

// tools/service_env.py says why
static Bytes service(View v, const std::string &name) {
    Value p = parse_plist(v);
    if (p.kind != Value::Dict) damaged("a property list");
    std::string f = std::string("/") + APP + "Contents/Frameworks";
    Value &e = p.dict("XPCService").dict("EnvironmentVariables");
    e.set("DYLD_FRAMEWORK_PATH", f);
    e.set("DYLD_LIBRARY_PATH", f);
    e.set("DYLD_INSERT_LIBRARIES", "/usr/local/lib/libsafari_compat.dylib");
    e.set("SOW_SERVICE", name);
    return write_plist(p);
}

struct Writers { // small files are slow to make on Windows, so four at a time

    struct Job {
        std::wstring path;
        Bytes data;
        size_t from, n;
    };

    std::mutex m;
    std::condition_variable c;
    std::vector<Job> jobs;
    size_t bytes = 0;
    bool end = false, failed = false;
    Error error{};
    std::vector<std::thread> t;

    Writers() {
        for (int i = 0; i < 4; i++) {
            t.emplace_back([this] {
                for (;;) {
                    Job j;
                    {
                        std::unique_lock l(m);
                        c.wait(l, [&] { return end || !jobs.empty(); });
                        if (jobs.empty()) return;
                        j = std::move(jobs.back());
                        jobs.pop_back();
                    }
                    try {
                        if (!failed) write(j.path, View(j.data.data() + j.from, j.n));
                    } catch (Error &e) {
                        std::lock_guard l(m);
                        if (!failed) error = e;
                        failed = true;
                    }
                    {
                        std::lock_guard l(m);
                        bytes -= j.data.size();
                    }
                    c.notify_all();
                }
            });
        }
    }

    void add(std::wstring path, Bytes data, size_t from, size_t n) {
        std::unique_lock l(m);
        c.wait(l, [&] { return bytes < 256 << 20 || failed; });
        if (failed) throw error;
        bytes += data.size();
        jobs.push_back({std::move(path), std::move(data), from, n});
        c.notify_all();
    }

    void finish() {
        {
            std::lock_guard l(m);
            end = true;
        }
        c.notify_all();
        for (auto &x : t)
            if (x.joinable()) x.join();
    }

    // After an error or a cancel: what still waits is not written
    ~Writers() {
        {
            std::lock_guard l(m);
            failed = true;
        }
        finish();
    }
};

void unpack_tree(Stream &s, Tree &t) {
    Writers w;
    std::wstring root = lng(t.root) + L"\\";
    auto ours = [&](const Entry &e) {
        std::string n = e.name.rfind("./", 0) == 0 ? e.name.substr(2) : e.name;
        return n.compare(0, t.only.size(), t.only) == 0 ? n : std::string();
    };
    if (!t.only.empty()) folders(root + safe_path(t.only));
    cpio(
        s, [&](const Entry &e) { return !ours(e).empty(); },
        [&](Entry &e) {
            std::string n = ours(e);
            std::wstring p = safe_path(e.name, t.apple);
            if (p.empty() || n.empty()) return;
            if (e.dir()) {
                folder(root + p);
                return;
            }
            if (!e.link.empty()) {
                if (t.apple && !safe_link(n.substr(t.only.size()), e.link)) {
                    throw Error{Error::Damaged,
                                L"The download has a link that leads out of Safari's folder. Cider does not use it."};
                }
                link(root + p, e.link);
                return;
            }
            if (!e.file()) {
                if (t.apple) damaged("something that is neither a file nor a folder");
                return;
            }
            t.files++;
            if (!t.apple) {
                size_t size = e.data.size();
                w.add(root + p, std::move(e.data), 0, size);
                return;
            }
            View v = intel(e.data);
            size_t from = v.p - e.data.data(), size = v.n;
            if (size) unlock(e.data.data() + from, size);
            std::string inner = n.substr(t.only.size());
            if (inner == "Contents/Info.plist") t.info = e.data;
            if (inner == "Contents/MacOS/Safari Technology Preview")
                t.runs = is_intel(View(e.data.data() + from, size));
            static const std::string plist = ".xpc/Contents/Info.plist";
            if (n.ends_with(plist)) {
                std::string d = n.substr(0, n.size() - plist.size());
                e.data = service(e.data, d.substr(d.rfind('/') + 1));
                from = 0;
                size = e.data.size();
            }
            w.add(root + p, std::move(e.data), from, size);
        });
    w.finish();
    if (w.failed) throw w.error;
}

// ---- the icon: the largest picture in the Mac icon, in the sizes that Windows asks for, without most of the empty
// edge that a Mac's have ----
Bytes icon(const Bytes &b) {
    View v(b);
    if (b.size() < 8 || be32(b.data()) != 'icns') return {};
    View best(b.data(), 0);
    for (u64 at = 8; at + 8 <= b.size();) {
        u32 n = be32(v.at(at + 4, 4));
        if (n < 8) return {};
        View d = v.part(at + 8, n - 8);
        if (d.n > 24 && !memcmp(d.p, "\x89PNG", 4) && be32(d.p + 16) <= 1024 &&
            be32(d.p + 16) > (best.n ? be32(best.p + 16) : 0))
            best = d;
        at += n;
    }
    if (!best.n) return {};
    ComPtr<IWICImagingFactory> f;
    ComPtr<IWICStream> s;
    ComPtr<IWICBitmapDecoder> d;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICFormatConverter> c;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f))) ||
        FAILED(f->CreateStream(&s)) || FAILED(s->InitializeFromMemory((BYTE *)best.p, (DWORD)best.n)) ||
        FAILED(f->CreateDecoderFromStream(s.Get(), 0, WICDecodeMetadataCacheOnDemand, &d)) ||
        FAILED(d->GetFrame(0, &frame)) || FAILED(f->CreateFormatConverter(&c)) ||
        FAILED(c->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, 0, 0,
                             WICBitmapPaletteTypeCustom)))
        return {};
    UINT wide_ = 0, high = 0;
    c->GetSize(&wide_, &high);
    int off = (int)(std::min(wide_, high) * .07);
    ComPtr<IWICBitmapClipper> cut;
    WICRect inner{off, off, (INT)wide_ - 2 * off, (INT)high - 2 * off};
    if (FAILED(f->CreateBitmapClipper(&cut)) || FAILED(cut->Initialize(c.Get(), &inner))) return {};
    auto u16_ = [](Bytes &o, u32 x) {
        o.push_back(x);
        o.push_back(x >> 8);
    };
    auto u32_ = [&](Bytes &o, u32 x) {
        u16_(o, x);
        u16_(o, x >> 16);
    };
    static const u32 sizes[] = {16, 20, 24, 32, 40, 48, 64, 128, 256};
    Bytes head, body;
    u16_(head, 0);
    u16_(head, 1);
    u16_(head, _countof(sizes));
    for (u32 n : sizes) {
        ComPtr<IWICBitmapScaler> z;
        ComPtr<IWICFormatConverter> q;
        Bytes px(n * n * 4);
        if (FAILED(f->CreateBitmapScaler(&z)) ||
            FAILED(z->Initialize(cut.Get(), n, n, WICBitmapInterpolationModeFant)) ||
            FAILED(f->CreateFormatConverter(&q)) ||
            FAILED(q->Initialize(z.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, 0, 0,
                                 WICBitmapPaletteTypeCustom)) ||
            FAILED(q->CopyPixels(0, n * 4, (UINT)px.size(), px.data())))
            return {};
        Bytes e;
        u32_(e, 40);
        u32_(e, n);
        u32_(e, 2 * n);
        u16_(e, 1);
        u16_(e, 32);
        for (int i = 0; i < 6; i++)
            u32_(e, 0);
        for (u32 y = n; y--;)
            e.insert(e.end(), &px[y * n * 4], &px[y * n * 4] + n * 4);
        e.resize(e.size() + (n + 31) / 32 * 4 * n);
        head.push_back((u8)n);
        head.push_back((u8)n);
        u16_(head, 0);
        u16_(head, 1);
        u16_(head, 32);
        u32_(head, (u32)e.size());
        u32_(head, (u32)(6 + 16 * _countof(sizes) + body.size()));
        body.insert(body.end(), e.begin(), e.end());
    }
    head.insert(head.end(), body.begin(), body.end());
    return head;
}

// Safari.exe comes with Cider's logo. The icon of Safari is Apple's and in no package of ours, so the user's
// Safari.exe gets it here, from the user's own copy.
bool dress(const std::wstring &exe, const Bytes &ico) {
    if (ico.size() < 6) return false;
    u32 n = ico[4] | ico[5] << 8;
    if (ico.size() < 6 + 16 * n) return false;
    Bytes group(ico.begin(), ico.begin() + 6);
    HANDLE u = BeginUpdateResourceW(exe.c_str(), FALSE);
    if (!u) return false;
    bool ok = true;
    const WORD language = MAKELANGID(LANG_ENGLISH, SUBLANG_ENGLISH_US);
    for (u32 i = 0; i < n; i++) {
        const u8 *e = &ico[6 + 16 * i];
        u32 size, at;
        memcpy(&size, e + 8, 4);
        memcpy(&at, e + 12, 4);
        if ((u64)at + size > ico.size()) {
            ok = false;
            break;
        }
        ok = ok && UpdateResourceW(u, RT_ICON, MAKEINTRESOURCEW(i + 1), language, (void *)&ico[at], size);
        group.insert(group.end(), e, e + 12);
        group.push_back((u8)(i + 1));
        group.push_back(0);
    }
    ok = ok && UpdateResourceW(u, RT_GROUP_ICON, MAKEINTRESOURCEW(1), language, group.data(), (DWORD)group.size());
    ok = EndUpdateResourceW(u, !ok) && ok;
    SHChangeNotify(SHCNE_UPDATEITEM, SHCNF_PATHW, exe.c_str(), 0);
    return ok;
}

// ---- shortcuts, and the entry in Windows' list of apps ----
static std::wstring known(REFKNOWNFOLDERID id) {
    PWSTR p = 0;
    std::wstring s;
    if (SUCCEEDED(SHGetKnownFolderPath(id, 0, 0, &p))) s = p;
    CoTaskMemFree(p);
    return s;
}

Parts::Parts(const std::wstring &exe) {
    SourceP all = program = open_file(exe);
    std::wstring folder = exe.substr(0, exe.rfind(L'\\') + 1);
    // An installed one must not hold its Licences open: it deletes them
    for (std::wstring d : {L"files\\", L"Licences\\"}) {
        if (d[0] == L'L' && files.empty()) break;
        WIN32_FIND_DATAW f;
        HANDLE h = FindFirstFileW((folder + d + L"*").c_str(), &f);
        if (h == INVALID_HANDLE_VALUE) continue;
        do
            if (!(f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY))
                files[d + f.cFileName] = open_file(folder + d + f.cFileName);
        while (FindNextFileW(h, &f));
        FindClose(h);
    }
    // From here on as one-file.py wrote it: parts, their list, its length
    if (any() || all->size < 24) return;
    Bytes end = all->bytes(all->size - 24, 24);
    if (memcmp(&end[8], "CIDER PACKAGE 1\n", 16)) return;
    files.clear();
    u64 n = le64(&end[0]), at = all->size - 24;
    if (n > 1 << 20 || n > at) damaged("Cider's list of parts");
    Bytes list = all->bytes(at -= n, (size_t)n);

    struct Part {
        std::wstring name;
        u64 size;
    };

    std::vector<Part> v;
    for (size_t i = 0; i < list.size();) {
        size_t j = std::find(list.begin() + i, list.end(), '\n') - list.begin();
        std::string l((char *)&list[i], j - i);
        i = j + 1;
        char *name;
        u64 size = _strtoui64(l.c_str(), &name, 10);
        if (*name != ' ' || size > at) damaged("Cider's list of parts");
        at -= size;
        v.push_back({safe_path(name + 1), size});
    }
    program = pieces(all, {{0, 0, at}}, at);
    for (auto &i : v) {
        files[i.name] = pieces(all, {{0, at, i.size}}, i.size);
        at += i.size;
    }
}

Parts &parts() {
    static Parts p([] {
        wchar_t s[32768];
        GetModuleFileNameW(0, s, 32768);
        return std::wstring(s);
    }());
    return p;
}

std::wstring own_folder() {
    wchar_t p[32768];
    GetModuleFileNameW(0, p, 32768);
    std::wstring s = p;
    return s.substr(0, s.rfind(L'\\'));
}

static std::wstring shortcut_in(const std::wstring &folder, const std::wstring &exe, bool ours);

Places::Places(const std::wstring &f, const std::wstring &test) {
    std::wstring t = test.empty() ? L"" : full(test);
    if (!t.empty()) {
        folders(t);
        folders(t + L"\\Desktop");
        folders(t + L"\\Start");
    }
    std::wstring local = known(FOLDERID_LocalAppData);
    target = !f.empty() ? full(f) : !t.empty() ? t + L"\\Cider" : local + L"\\Cider";
    while (target.size() > 3 && target.back() == L'\\')
        target.pop_back();
    desktop = t.empty() ? known(FOLDERID_Desktop) : t + L"\\Desktop";
    start = t.empty() ? known(FOLDERID_Programs) : t + L"\\Start";
    key = t.empty() ? L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Cider" : L"Software\\Cider setup test";
    // again: as the user has it now
    ours = exists(at(L"installed.txt"));
    profile = exists(at(L"root\\Users"));
    if (ours) {
        on_desktop = !shortcut_in(desktop, at(L"Safari.exe"), true).empty();
        in_start = !shortcut_in(start, at(L"Safari.exe"), true).empty();
    }
}

static std::wstring target_of(const std::wstring &lnk) {
    ComPtr<IShellLinkW> l;
    ComPtr<IPersistFile> f;
    wchar_t p[MAX_PATH] = L"";
    if (SUCCEEDED(CoCreateInstance(CLSID_ShellLink, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&l))) &&
        SUCCEEDED(l.As(&f)) && SUCCEEDED(f->Load(lnk.c_str(), STGM_READ)))
        l->GetPath(p, MAX_PATH, 0, SLGP_RAWPATH);
    return p;
}

// ours: the one that is there; otherwise a free name
static std::wstring shortcut_in(const std::wstring &folder, const std::wstring &exe, bool ours) {
    for (const wchar_t *n : {L"\\Safari.lnk", L"\\Safari (Cider).lnk"}) {
        std::wstring p = folder + n;
        bool there = exists(p), same = there && !_wcsicmp(target_of(p).c_str(), exe.c_str());
        if (same || (!there && !ours)) return p;
    }
    return L"";
}

static void shortcut(const std::wstring &folder, const Places &p) {
    std::wstring exe = p.at(L"Safari.exe"), at = shortcut_in(folder, exe, false);
    if (at.empty()) return;
    ComPtr<IShellLinkW> l;
    ComPtr<IPersistFile> f;
    HRESULT r = CoCreateInstance(CLSID_ShellLink, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&l));
    if (SUCCEEDED(r)) {
        l->SetPath(exe.c_str());
        l->SetWorkingDirectory(p.target.c_str());
        l->SetIconLocation(p.at(L"Safari.ico").c_str(), 0);
        l->SetDescription(L"Safari Technology Preview, run by Cider");
        r = l.As(&f);
    }
    if (SUCCEEDED(r)) r = f->Save(at.c_str(), TRUE);
    if (FAILED(r)) windows_error(L"Making the shortcut", r);
    SHChangeNotify(SHCNE_CREATE, SHCNF_PATHW, at.c_str(), 0);
}

static void no_shortcut(const std::wstring &folder, const Places &p) {
    if (std::wstring s = shortcut_in(folder, p.at(L"Safari.exe"), true); !s.empty()) {
        DeleteFileW(s.c_str());
        SHChangeNotify(SHCNE_DELETE, SHCNF_PATHW, s.c_str(), 0);
    }
}

static void unlist(const Places &p) {
    no_shortcut(p.desktop, p);
    no_shortcut(p.start, p);
    RegDeleteTreeW(HKEY_CURRENT_USER, p.key.c_str());
}

static void list(const Places &p, const Safari &s) {
    (p.on_desktop ? shortcut : no_shortcut)(p.desktop, p);
    (p.in_start ? shortcut : no_shortcut)(p.start, p);
    HKEY k;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, p.key.c_str(), 0, 0, 0, KEY_WRITE, 0, &k, 0)) return;
    auto text = [&](const wchar_t *n, const std::wstring &v) {
        RegSetValueExW(k, n, 0, REG_SZ, (BYTE *)v.c_str(), (DWORD)(v.size() + 1) * 2);
    };
    auto num = [&](const wchar_t *n, DWORD v) { RegSetValueExW(k, n, 0, REG_DWORD, (BYTE *)&v, 4); };
    text(L"DisplayName", L"Cider (Safari on Windows)");
    text(L"DisplayVersion", L"Safari Technology Preview " + wide(s.release));
    text(L"DisplayIcon", p.at(L"Safari.ico"));
    text(L"InstallLocation", p.target);
    text(L"UninstallString", L"\"" + p.at(L"Cider Setup.exe") + L"\" --uninstall");
    num(L"NoModify", 1);
    num(L"NoRepair", 1);
    num(L"EstimatedSize", 1200 * 1024);
    RegCloseKey(k);
}

struct Com {
    Com() { (void)CoInitializeEx(0, COINIT_MULTITHREADED); }

    ~Com() { CoUninitialize(); }
};

// What the download must have, and the folder must not
static void check(const Places &p) {
    for (const wchar_t *n :
         {L"mac.cpio.xz", L"cider.exe", L"ciderserver.exe", L"ciderfilm.exe", L"cider-llvm.dll", L"Safari.exe"}) {
        if (!parts().files.count(std::wstring(L"files\\") + n)) {
            throw Error{Error::Other, std::wstring(L"This download of Cider is not complete: ") + n +
                                          L" is missing. Download it again."};
        }
    }
    if (!p.ours && !p.profile) {
        for (auto n : ITEMS) {
            if (exists(p.at(n))) {
                throw Error{Error::Other, L"The folder " + p.target +
                                              L" already has something else in it. Cider leaves it alone. Choose "
                                              L"another folder with --folder."};
            }
        }
    }
    if (p.ours && running(p.target))
        throw Error{Error::Other, L"Safari is still running. Quit it first, then try again."};
}

static void check_disk(const std::wstring &target) {
    ULARGE_INTEGER avail;
    DWORD flags = 0;
    wchar_t volume[MAX_PATH] = L"";
    GetVolumePathNameW(target.c_str(), volume, MAX_PATH);
    GetVolumeInformationW(volume, 0, 0, 0, 0, &flags, 0, 0);
    if (!(flags & FILE_SUPPORTS_REPARSE_POINTS))
        throw Error{Error::Other, L"Cider needs a disk with Windows' own file system, NTFS."};
    if (GetDiskFreeSpaceExW(target.c_str(), &avail, 0, 0) && avail.QuadPart < 1700ull << 20)
        windows_error(L"", ERROR_DISK_FULL);
}

// Darling's files and Safari, in the folder `root`
static Tree unpack_all(const std::wstring &root, Safari &s, const Progress &progress) {
    folder(lng(root));
    auto payload = s.payload([&](double d) { progress(d * .04, L"Checking Apple's package\x2026"); });
    Tree mac{root, "", false};
    auto a = unpack(std::make_shared<Counting>(parts().files.at(L"files\\mac.cpio.xz"), [&](double d) {
        progress(.04 + d * .58, L"Unpacking the Mac system libraries\x2026");
    }));
    unpack_tree(*a, mac);
    if (mac.files < 1000) throw Error{Error::Other, L"The file mac.cpio.xz is damaged. Download Cider again."};
    auto i = s.package->items.at(s.folder + "Payload");
    auto src = pieces(s.package->file, {{0, s.package->heap + i.offset, i.size}}, i.size);
    payload =
        unpack(std::make_shared<Counting>(src, [&](double d) { progress(.62 + d * .34, L"Unpacking Safari\x2026"); }));
    Tree app{root, APP, true};
    unpack_tree(*payload, app);
    if (!app.runs) {
        throw Error{Error::Unsupported,
                    L"This Safari has no version for Intel and AMD processors. Cider cannot run it."};
    }
    return app;
}

static void copy_own_files(const std::wstring &to) {
    auto &ours = parts().files;
    folder(to + L"\\build");
    folder(to + L"\\Licences");
    for (const wchar_t *n : {L"cider.exe", L"ciderserver.exe", L"ciderfilm.exe", L"cider-llvm.dll"})
        copy(*ours.at(std::wstring(L"files\\") + n), to + L"\\build\\" + n);
    copy(*ours.at(L"files\\Safari.exe"), to + L"\\Safari.exe");
    if (ours.count(L"files\\made-for.txt")) copy(*ours.at(L"files\\made-for.txt"), to + L"\\made-for.txt");
    copy(*parts().program, to + L"\\Cider Setup.exe");
    for (auto &i : ours)
        if (i.first.rfind(L"Licences\\", 0) == 0) copy(*i.second, to + L"\\" + i.first);
}

// Safari's icon for the shortcut and Safari.exe; without it Cider's logo stays
static void take_icon(const Tree &app, const std::wstring &root, const std::wstring &fresh) {
    Value info = parse_plist(app.info), *name = info.get("CFBundleIconFile");
    std::string icns = name ? name->text : "";
    if (!icns.ends_with(".icns")) icns += ".icns";
    std::wstring picture = root + L"\\" + safe_path(APP + ("Contents/Resources/" + icns));
    if (exists(lng(picture))) {
        auto file = open_file(lng(picture));
        if (Bytes ico = icon(file->bytes(0, (size_t)std::min<u64>(file->size, 64 << 20))); !ico.empty()) {
            write(fresh + L"\\Safari.ico", ico);
            dress(fresh + L"\\Safari.exe", ico);
        }
    }
}

// Puts the new files in the place of the old ones. This is only renaming, and undone if a step fails.
static void swap_in(const Places &p, const std::wstring &fresh, const std::wstring &old) {
    std::vector<std::pair<std::wstring, std::wstring>> done;
    auto move = [&](const std::wstring &from, const std::wstring &to) {
        if (!exists(from)) return;
        if (!MoveFileExW(from.c_str(), to.c_str(), 0)) {
            DWORD e = GetLastError();
            for (size_t k = done.size(); k--;)
                MoveFileExW(done[k].second.c_str(), done[k].first.c_str(), 0);
            windows_error(L"Putting the new files in place", e);
        }
        done.push_back({from, to});
    };
    delete_tree(old);
    folder(old);
    std::wstring base = lng(p.target) + L"\\";
    move(base + L"root\\Users", fresh + L"\\root\\Users");
    for (auto n : ITEMS) {
        move(base + n, old + L"\\" + n);
        move(fresh + L"\\" + n, base + n);
    }
    delete_tree(old);
    delete_tree(fresh);
}

void install(const Places &p, Safari &s, const Progress &progress) {
    Com com;
    check(p);
    std::wstring fresh = lng(p.at(NEW)), old = lng(p.at(OLD)), root = p.at(NEW) + L"\\root";
    bool made = !exists(p.target);
    folders(p.target);
    try {
        check_disk(p.target);
        delete_tree(fresh);
        folder(fresh);
        Tree app = unpack_all(root, s, progress);
        progress(.96, L"Finishing\x2026");
        copy_own_files(fresh);
        take_icon(app, root, fresh);
        std::string note = "Cider\n" + s.id + "\n" + s.version + "\n";
        write(fresh + L"\\installed.txt", View((const u8 *)note.data(), note.size()));
        check_cancel();
        swap_in(p, fresh, old);
        list(p, s);
        progress(1, L"");
    } catch (...) {
        delete_tree(fresh);
        if (exists(p.at(L"installed.txt")) || !exists(old)) delete_tree(old);
        if (made) RemoveDirectoryW(p.target.c_str());
        throw;
    }
}

void uninstall(const Places &p, bool keep, const Progress &progress) {
    Com com;
    if (!p.ours) throw Error{Error::Other, L"Cider is not installed in " + p.target + L"."};
    if (running(p.target)) throw Error{Error::Other, L"Safari is still running. Quit it first, then try again."};
    progress(.1, L"Removing Cider and Safari\x2026");
    unlist(p);
    std::wstring base = lng(p.target) + L"\\", users = base + L"root\\Users", aside = base + L"Users";
    if (keep && exists(users) && !MoveFileExW(users.c_str(), aside.c_str(), 0))
        windows_error(L"Putting the Safari profile aside");
    for (auto n : ITEMS)
        if (wcscmp(n, L"Cider Setup.exe")) delete_tree(base + n);
    delete_tree(lng(p.at(NEW)));
    delete_tree(lng(p.at(OLD)));
    if (keep && exists(aside)) {
        folder(base + L"root");
        if (!MoveFileExW(aside.c_str(), users.c_str(), 0)) windows_error(L"Putting the Safari profile back");
    }
    if (!keep && exists(base + L"root")) {
        throw Error{Error::Other,
                    L"Some files in " + p.target +
                        L" are in use and stayed. Close the programs that use them and delete the folder."};
    }
    std::wstring self = own_folder();
    if (_wcsicmp(self.c_str(), p.target.c_str())) DeleteFileW((base + L"Cider Setup.exe").c_str());
    RemoveDirectoryW(p.target.c_str());
    progress(1, L"");
}

void remove_self(const std::wstring &target) {
    wchar_t exe[32768], cmd[MAX_PATH];
    GetModuleFileNameW(0, exe, 32768);
    std::wstring e = exe;
    if (_wcsicmp(own_folder().c_str(), target.c_str())) return;
    SetEnvironmentVariableW(L"CIDER_EXE", exe);
    SetEnvironmentVariableW(L"CIDER_DIR", target.c_str());
    GetSystemDirectoryW(cmd, MAX_PATH);
    std::wstring line = std::wstring(L"\"") + cmd +
                        L"\\cmd.exe\" /d /c \"for /l %i in (1,1,30) do @(ping -n 2 127.0.0.1 >nul & del /q "
                        L"\"%CIDER_EXE%\" 2>nul & if not exist \"%CIDER_EXE%\" (rmdir \"%CIDER_DIR%\" 2>nul & exit))\"";
    STARTUPINFOW s{sizeof s};
    PROCESS_INFORMATION i;
    if (CreateProcessW((std::wstring(cmd) + L"\\cmd.exe").c_str(), line.data(), 0, 0, FALSE, CREATE_NO_WINDOW, 0, cmd,
                       &s, &i)) {
        CloseHandle(i.hThread);
        CloseHandle(i.hProcess);
    }
}
