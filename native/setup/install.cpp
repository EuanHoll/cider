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
static const wchar_t *ITEMS[] = {L"root", L"build", L"Safari.exe", L"Safari.ico", L"Licences", L"made-for.txt", L"installed.txt", L"Cider Setup.exe"};       // all that Cider puts into its folder
static const wchar_t *NEW = L"unfinished", *OLD = L"before";

bool exists(const std::wstring &p) { return GetFileAttributesW(p.c_str()) != INVALID_FILE_ATTRIBUTES; }
static std::wstring full(const std::wstring &p) { wchar_t b[32768]; DWORD n = GetFullPathNameW(p.c_str(), 32768, b, 0); return std::wstring(b, n); }
static std::wstring lng(const std::wstring &p) { return p.rfind(L"\\\\", 0) == 0 ? p : L"\\\\?\\" + full(p); }     // without the limit of 260 letters
static void folder(const std::wstring &p) { if (!CreateDirectoryW(p.c_str(), 0)) { DWORD e = GetLastError(), a = GetFileAttributesW(p.c_str()); if (a == INVALID_FILE_ATTRIBUTES || !(a & FILE_ATTRIBUTE_DIRECTORY) || a & FILE_ATTRIBUTE_REPARSE_POINT) windows_error(L"Making the folder " + p, e); } }
static void folders(const std::wstring &p) { size_t i = p.rfind(L'\\'); if (!exists(p) && i != p.npos && i > 2) folders(p.substr(0, i)); if (!exists(p)) folder(p); }
static void write(const std::wstring &p, View v) {
    HANDLE h = CreateFileW(p.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0); if (h == INVALID_HANDLE_VALUE) windows_error(L"Writing " + p);
    for (size_t at = 0; at < v.n;) { DWORD n; if (!WriteFile(h, v.p + at, (DWORD)std::min<size_t>(v.n - at, 1 << 24), &n, 0) || !n) { DWORD e = GetLastError(); CloseHandle(h); windows_error(L"Writing " + p, e); } at += n; }
    CloseHandle(h);
}
static void copy(const std::wstring &from, const std::wstring &to) { if (!CopyFileW(from.c_str(), to.c_str(), TRUE)) windows_error(L"Copying " + from); DeleteFileW((to + L":Zone.Identifier").c_str()); }
static void link(const std::wstring &p, const std::string &target) {     // as cider itself makes them (src/files.cpp); needs no special right
    HANDLE h = CreateFileW(p.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0); if (h == INVALID_HANDLE_VALUE) windows_error(L"Writing " + p);
    Bytes b(12 + target.size()); u32 tag = IO_REPARSE_TAG_LX_SYMLINK, two = 2; u16 n = (u16)(4 + target.size()); memcpy(&b[0], &tag, 4); memcpy(&b[4], &n, 2); memcpy(&b[8], &two, 4); memcpy(&b[12], target.data(), target.size());
    DWORD got; BOOL ok = DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, b.data(), (DWORD)b.size(), 0, 0, &got, 0); DWORD e = GetLastError(); CloseHandle(h); if (!ok) windows_error(L"Making the link " + p, e);
}
void delete_tree(const std::wstring &path) {            // never goes through a link; what is in use stays
    std::vector<std::wstring> dirs{path}; DWORD a = GetFileAttributesW(path.c_str()); if (a == INVALID_FILE_ATTRIBUTES) return; if (!(a & FILE_ATTRIBUTE_DIRECTORY) || a & FILE_ATTRIBUTE_REPARSE_POINT) { a & FILE_ATTRIBUTE_DIRECTORY ? RemoveDirectoryW(path.c_str()) : DeleteFileW(path.c_str()); return; }
    std::vector<std::wstring> files; for (size_t i = 0; i < dirs.size(); i++) {
        WIN32_FIND_DATAW f; HANDLE h = FindFirstFileExW((dirs[i] + L"\\*").c_str(), FindExInfoBasic, &f, FindExSearchNameMatch, 0, FIND_FIRST_EX_LARGE_FETCH); if (h == INVALID_HANDLE_VALUE) continue;
        do { std::wstring n = f.cFileName, p = dirs[i] + L"\\" + n; if (n == L"." || n == L"..") continue; bool dir = f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY; if (f.dwFileAttributes & FILE_ATTRIBUTE_READONLY) SetFileAttributesW(p.c_str(), FILE_ATTRIBUTE_NORMAL); if (dir && f.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) RemoveDirectoryW(p.c_str()); else if (dir) dirs.push_back(p); else files.push_back(p); } while (FindNextFileW(h, &f)); FindClose(h);
    }
    std::atomic<size_t> next{0}; std::vector<std::thread> t; for (int i = 0; i < 4; i++) t.emplace_back([&] { for (size_t k; (k = next++) < files.size();) DeleteFileW(files[k].c_str()); }); for (auto &x : t) x.join();
    for (size_t i = dirs.size(); i--;) RemoveDirectoryW(dirs[i].c_str());
}
bool running(const std::wstring &folder) {
    std::wstring f = full(folder) + L"\\"; bool found = false; HANDLE s = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0); PROCESSENTRY32W e{sizeof e};
    for (BOOL ok = Process32FirstW(s, &e); ok && !found; ok = Process32NextW(s, &e)) { if (e.th32ProcessID == GetCurrentProcessId()) continue; HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, e.th32ProcessID); if (!h) continue; wchar_t p[32768]; DWORD n = 32768; if (QueryFullProcessImageNameW(h, 0, p, &n) && !_wcsnicmp(p, f.c_str(), f.size())) found = true; CloseHandle(h); }
    CloseHandle(s); return found;
}

// ---- the user's Safari ----
static std::string attribute(const Xml &x, const char *n) { auto i = x.attributes.find(n); return i == x.attributes.end() ? "" : i->second; }
Safari::Safari(const std::wstring &path) : package(std::make_unique<Package>(package_in(open_file(path)))) {
    Bytes b = package->get("SafariPackage.pkg/PackageInfo"); if (b.empty()) throw Error{Error::Wrong, L"This is a package of Apple's, but not Safari Technology Preview."}; Xml x = parse_xml(b); id = attribute(x, "identifier"); static const std::string known = "com.apple.pkg.SafariTechPreview";
    if (id.compare(0, known.size(), known)) throw Error{Error::Wrong, L"This is a package of Apple's, but not Safari Technology Preview."}; release = id.substr(known.size()); if (release.size() > 20) release.resize(20);
    std::function<void(const Xml &)> walk = [&](const Xml &e) { if (e.name == "bundle" && attribute(e, "id") == "com.apple.SafariTechnologyPreview" && !attribute(e, "CFBundleVersion").empty()) version = attribute(e, "CFBundleVersion"); for (auto &c : e.children) walk(c); }; walk(x);
    if (version.size() > 60) version.resize(60); licence = package->get("Resources/English.lproj/License.rtf");
}
MadeFor made_for(const std::wstring &file) {
    MadeFor m; if (!exists(file)) return m; Bytes b = open_file(file)->bytes(0, (size_t)std::min<u64>(open_file(file)->size, 4096)); std::string t((char *)b.data(), b.size()), line; std::vector<std::string> l(1); for (char c : t) if (c == '\n') l.push_back(""); else if (c != '\r') l.back() += c; l.resize(4);
    static const std::string apple = "https://secure-appldnld.apple.com/"; std::string &u = l[3]; if (u.compare(0, apple.size(), apple) || !u.ends_with(".dmg") || u.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:") != u.npos) u.clear(); return {l[0], l[1], l[2], u};     // only an image on Apple's server is opened
}
std::string MadeFor::release() const { size_t i = package.find("Preview"); return i == package.npos ? "" : package.substr(i + 7); }

// ---- unpacking ----
std::wstring safe_path(const std::string &name, bool strict) {
    auto bad = [&]() { throw Error{Error::Damaged, L"The download has a file that would lie outside Cider's folder. Cider does not use it."}; };
    std::string n = name; while (n.rfind("./", 0) == 0) n.erase(0, 2); if (n.empty() || n == ".") return L""; if (n[0] == '/' || n.size() > 1024) bad(); std::wstring out;
    for (size_t i = 0; i <= n.size();) {
        size_t j = std::min(n.find('/', i), n.size()); std::string c = n.substr(i, j - i); i = j + 1; if (c.empty() && i > n.size()) break; if (c.empty() || c == "." || c == ".." || c.size() > 255) bad();
        std::wstring w = wide(c); if (strict) {          // names that Windows makes, but cannot open or delete in the usual way
            static const wchar_t *devices[] = {L"CON", L"PRN", L"AUX", L"NUL", L"COM", L"LPT"}; for (auto d : devices) if (!_wcsnicmp(w.c_str(), d, 3) && (w.size() == 3 || (w.size() == 4 && iswdigit(w[3])))) bad(); if (w.empty() || w.back() == L'.' || w.back() == L' ') bad(); }
        for (auto &x : w) if (x < 32 || wcschr(L"<>:\"|?*\\", x)) x = (wchar_t)(0xf000 + x);        // names that Windows forbids, as src/files.cpp and WSL do
        out += (out.empty() ? L"" : L"\\") + w;
    }
    return out;
}
bool safe_link(const std::string &path, const std::string &target) {      // stays in the folder `path` starts with
    if (target.empty() || target[0] == '/') return false; int depth = (int)std::count(path.begin(), path.end(), '/');
    for (size_t i = 0; i <= target.size();) { size_t j = std::min(target.find('/', i), target.size()); std::string c = target.substr(i, j - i); if (c == "..") { if (--depth < 0) return false; } else if (!c.empty() && c != ".") depth++; i = j + 1; } return true;
}
static View intel(View d) {                             // the x86-64 part of a universal program
    if (d.n < 8 || be32(d.p) != 0xcafebabe || be32(d.p + 4) > 7) return d; View best = d; bool found = false;
    for (u32 i = 0; i < be32(d.p + 4); i++) { const u8 *a = d.at(8 + 20ull * i, 20); if (be32(a) == 0x01000007 && (!found || (be32(a + 4) & 0xffffff) == 3)) { best = d.part(be32(a + 8), be32(a + 12)); found = true; } } return best;
}
static bool is_intel(View d) { return d.n >= 32 && le32(d.p) == 0xfeedfacf && le32(d.p + 4) == 0x01000007; }
static void unlock(u8 *p, size_t n) {                   // tools/unlock_data_const.py says why
    View d(p, n); if (n < 32 || le32(p) != 0xfeedfacf) return; u64 o = 32; for (u32 i = le32(p + 16); i; i--) { const u8 *c = d.at(o, 8); u32 size = le32(c + 4); if (size < 8) damaged("a program's list of parts"); if (le32(c) == 0x19 && size >= 72 && !memcmp(d.at(o, 72) + 8, "__DATA_CONST", 13)) p[o + 68] &= ~0x10; o += size; }
}
static Bytes service(View v, const std::string &name) { // tools/service_env.py says why
    Value p = parse_plist(v); if (p.kind != Value::Dict) damaged("a property list"); std::string f = std::string("/") + APP + "Contents/Frameworks"; Value &e = p.dict("XPCService").dict("EnvironmentVariables");
    e.set("DYLD_FRAMEWORK_PATH", f); e.set("DYLD_LIBRARY_PATH", f); e.set("DYLD_INSERT_LIBRARIES", "/usr/local/lib/libsafari_compat.dylib"); e.set("SOW_SERVICE", name); return write_plist(p);
}
struct Writers {                                        // small files are slow to make on Windows, so four at a time
    struct Job { std::wstring path; Bytes data; size_t from, n; }; std::mutex m; std::condition_variable c; std::vector<Job> jobs; size_t bytes = 0; bool end = false, failed = false; Error error{}; std::vector<std::thread> t;
    Writers() { for (int i = 0; i < 4; i++) t.emplace_back([this] { for (;;) { Job j; { std::unique_lock l(m); c.wait(l, [&] { return end || !jobs.empty(); }); if (jobs.empty()) return; j = std::move(jobs.back()); jobs.pop_back(); }
        try { if (!failed) write(j.path, View(j.data.data() + j.from, j.n)); } catch (Error &e) { std::lock_guard l(m); if (!failed) error = e; failed = true; } { std::lock_guard l(m); bytes -= j.data.size(); } c.notify_all(); } }); }
    void add(std::wstring path, Bytes data, size_t from, size_t n) { std::unique_lock l(m); c.wait(l, [&] { return bytes < 256 << 20 || failed; }); if (failed) throw error; bytes += data.size(); jobs.push_back({std::move(path), std::move(data), from, n}); c.notify_all(); }
    void finish() { { std::lock_guard l(m); end = true; } c.notify_all(); for (auto &x : t) if (x.joinable()) x.join(); }
    ~Writers() { { std::lock_guard l(m); failed = true; } finish(); }     // after an error or a cancel: what still waits is not written
};
void unpack_tree(Stream &s, Tree &t) {
    Writers w; std::wstring root = lng(t.root) + L"\\"; auto ours = [&](const Entry &e) { std::string n = e.name.rfind("./", 0) == 0 ? e.name.substr(2) : e.name; return n.compare(0, t.only.size(), t.only) == 0 ? n : std::string(); };
    if (!t.only.empty()) folders(root + safe_path(t.only));
    cpio(s, [&](const Entry &e) { return !ours(e).empty(); }, [&](Entry &e) {
        std::string n = ours(e); std::wstring p = safe_path(e.name, t.apple); if (p.empty() || n.empty()) return;
        if (e.dir()) { folder(root + p); return; }
        if (!e.link.empty()) { if (t.apple && !safe_link(n.substr(t.only.size()), e.link)) throw Error{Error::Damaged, L"The download has a link that leads out of Safari's folder. Cider does not use it."}; link(root + p, e.link); return; }
        if (!e.file()) { if (t.apple) damaged("something that is neither a file nor a folder"); return; }
        t.files++; if (!t.apple) { size_t size = e.data.size(); w.add(root + p, std::move(e.data), 0, size); return; }
        View v = intel(e.data); size_t from = v.p - e.data.data(), size = v.n; if (size) unlock(e.data.data() + from, size); std::string inner = n.substr(t.only.size());
        if (inner == "Contents/Info.plist") t.info = e.data; if (inner == "Contents/MacOS/Safari Technology Preview") t.runs = is_intel(View(e.data.data() + from, size));
        static const std::string plist = ".xpc/Contents/Info.plist"; if (n.ends_with(plist)) { std::string d = n.substr(0, n.size() - plist.size()); e.data = service(e.data, d.substr(d.rfind('/') + 1)); from = 0; size = e.data.size(); }
        w.add(root + p, std::move(e.data), from, size);
    });
    w.finish(); if (w.failed) throw w.error;
}

// ---- the icon: the largest picture in the Mac icon, in the sizes that Windows asks for ----
Bytes icon(const Bytes &b) {
    View v(b); if (b.size() < 8 || be32(b.data()) != 'icns') return {}; View best(b.data(), 0); for (u64 at = 8; at + 8 <= b.size();) { u32 n = be32(v.at(at + 4, 4)); if (n < 8) return {}; View d = v.part(at + 8, n - 8); if (d.n > 24 && !memcmp(d.p, "\x89PNG", 4) && be32(d.p + 16) <= 1024 && be32(d.p + 16) > (best.n ? be32(best.p + 16) : 0)) best = d; at += n; } if (!best.n) return {};
    ComPtr<IWICImagingFactory> f; ComPtr<IWICStream> s; ComPtr<IWICBitmapDecoder> d; ComPtr<IWICBitmapFrameDecode> frame; ComPtr<IWICFormatConverter> c;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f))) || FAILED(f->CreateStream(&s)) || FAILED(s->InitializeFromMemory((BYTE *)best.p, (DWORD)best.n)) || FAILED(f->CreateDecoderFromStream(s.Get(), 0, WICDecodeMetadataCacheOnDemand, &d)) || FAILED(d->GetFrame(0, &frame)) || FAILED(f->CreateFormatConverter(&c)) || FAILED(c->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, 0, 0, WICBitmapPaletteTypeCustom))) return {};
    auto u16_ = [](Bytes &o, u32 x) { o.push_back(x); o.push_back(x >> 8); }; auto u32_ = [&](Bytes &o, u32 x) { u16_(o, x); u16_(o, x >> 16); };
    static const u32 sizes[] = {16, 20, 24, 32, 40, 48, 64, 128, 256}; Bytes head, body; u16_(head, 0); u16_(head, 1); u16_(head, _countof(sizes));
    for (u32 n : sizes) {
        ComPtr<IWICBitmapScaler> z; ComPtr<IWICFormatConverter> q; Bytes px(n * n * 4); if (FAILED(f->CreateBitmapScaler(&z)) || FAILED(z->Initialize(c.Get(), n, n, WICBitmapInterpolationModeFant)) || FAILED(f->CreateFormatConverter(&q)) || FAILED(q->Initialize(z.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, 0, 0, WICBitmapPaletteTypeCustom)) || FAILED(q->CopyPixels(0, n * 4, (UINT)px.size(), px.data()))) return {};
        Bytes e; u32_(e, 40); u32_(e, n); u32_(e, 2 * n); u16_(e, 1); u16_(e, 32); for (int i = 0; i < 6; i++) u32_(e, 0); for (u32 y = n; y--;) e.insert(e.end(), &px[y * n * 4], &px[y * n * 4] + n * 4); e.resize(e.size() + (n + 31) / 32 * 4 * n);
        head.push_back((u8)n); head.push_back((u8)n); u16_(head, 0); u16_(head, 1); u16_(head, 32); u32_(head, (u32)e.size()); u32_(head, (u32)(6 + 16 * _countof(sizes) + body.size())); body.insert(body.end(), e.begin(), e.end());
    }
    head.insert(head.end(), body.begin(), body.end()); return head;
}

// ---- shortcuts, and the entry in Windows' list of apps ----
static std::wstring known(REFKNOWNFOLDERID id) { PWSTR p = 0; std::wstring s; if (SUCCEEDED(SHGetKnownFolderPath(id, 0, 0, &p))) s = p; CoTaskMemFree(p); return s; }
std::wstring own_folder() { wchar_t p[32768]; GetModuleFileNameW(0, p, 32768); std::wstring s = p; return s.substr(0, s.rfind(L'\\')); }
Places::Places(const std::wstring &f, const std::wstring &test) {
    std::wstring t = test.empty() ? L"" : full(test); if (!t.empty()) folders(t), folders(t + L"\\Desktop"), folders(t + L"\\Start");
    std::wstring local = known(FOLDERID_LocalAppData); target = !f.empty() ? full(f) : !t.empty() ? t + L"\\Cider" : local + L"\\Cider"; files = own_folder() + L"\\files";
    while (target.size() > 3 && target.back() == L'\\') target.pop_back(); desktop = t.empty() ? known(FOLDERID_Desktop) : t + L"\\Desktop"; start = t.empty() ? known(FOLDERID_Programs) : t + L"\\Start"; key = t.empty() ? L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Cider" : L"Software\\Cider setup test";
    ours = exists(at(L"installed.txt")); profile = exists(at(L"root\\Users"));
}
static std::wstring target_of(const std::wstring &lnk) { ComPtr<IShellLinkW> l; ComPtr<IPersistFile> f; wchar_t p[MAX_PATH] = L""; if (SUCCEEDED(CoCreateInstance(CLSID_ShellLink, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&l))) && SUCCEEDED(l.As(&f)) && SUCCEEDED(f->Load(lnk.c_str(), STGM_READ))) l->GetPath(p, MAX_PATH, 0, SLGP_RAWPATH); return p; }
static std::wstring shortcut_in(const std::wstring &folder, const std::wstring &exe, bool ours) {      // ours: the one that is there; otherwise a free name
    for (const wchar_t *n : {L"\\Safari.lnk", L"\\Safari (Cider).lnk"}) { std::wstring p = folder + n; bool there = exists(p), same = there && !_wcsicmp(target_of(p).c_str(), exe.c_str()); if (same || (!there && !ours)) return p; } return L"";
}
static void shortcut(const std::wstring &folder, const Places &p) {
    std::wstring exe = p.at(L"Safari.exe"), at = shortcut_in(folder, exe, false); if (at.empty()) return; ComPtr<IShellLinkW> l; ComPtr<IPersistFile> f;
    HRESULT r = CoCreateInstance(CLSID_ShellLink, 0, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&l)); if (SUCCEEDED(r)) { l->SetPath(exe.c_str()); l->SetWorkingDirectory(p.target.c_str()); l->SetIconLocation(p.at(L"Safari.ico").c_str(), 0); l->SetDescription(L"Safari Technology Preview, run by Cider"); r = l.As(&f); } if (SUCCEEDED(r)) r = f->Save(at.c_str(), TRUE); if (FAILED(r)) windows_error(L"Making the shortcut", r); SHChangeNotify(SHCNE_CREATE, SHCNF_PATHW, at.c_str(), 0);
}
static void unlist(const Places &p) { for (auto &d : {p.desktop, p.start}) if (std::wstring s = shortcut_in(d, p.at(L"Safari.exe"), true); !s.empty()) { DeleteFileW(s.c_str()); SHChangeNotify(SHCNE_DELETE, SHCNF_PATHW, s.c_str(), 0); } RegDeleteTreeW(HKEY_CURRENT_USER, p.key.c_str()); }
static void list(const Places &p, const Safari &s) {
    shortcut(p.desktop, p); shortcut(p.start, p); HKEY k; if (RegCreateKeyExW(HKEY_CURRENT_USER, p.key.c_str(), 0, 0, 0, KEY_WRITE, 0, &k, 0)) return; auto text = [&](const wchar_t *n, const std::wstring &v) { RegSetValueExW(k, n, 0, REG_SZ, (BYTE *)v.c_str(), (DWORD)(v.size() + 1) * 2); }; auto num = [&](const wchar_t *n, DWORD v) { RegSetValueExW(k, n, 0, REG_DWORD, (BYTE *)&v, 4); };
    text(L"DisplayName", L"Cider (Safari on Windows)"); text(L"DisplayVersion", L"Safari Technology Preview " + wide(s.release)); text(L"DisplayIcon", p.at(L"Safari.ico")); text(L"InstallLocation", p.target); text(L"UninstallString", L"\"" + p.at(L"Cider Setup.exe") + L"\" --uninstall"); num(L"NoModify", 1); num(L"NoRepair", 1); num(L"EstimatedSize", 1200 * 1024); RegCloseKey(k);
}

struct Counting : Source { SourceP s; std::function<void(double)> f; Counting(SourceP s, std::function<void(double)> f) : s(s), f(f) { size = s->size; } void get(u64 at, u8 *to, size_t n) override { s->read(at, to, n); f((double)(at + n) / size); } };
void install(const Places &p, Safari &s, const Progress &progress) {
    struct Com { Com() { (void)CoInitializeEx(0, COINIT_MULTITHREADED); } ~Com() { CoUninitialize(); } } com; std::wstring pack = p.files + L"\\mac.cpio.xz", fresh = lng(p.at(NEW)), old = lng(p.at(OLD));
    for (const wchar_t *n : {L"mac.cpio.xz", L"cider.exe", L"ciderserver.exe", L"ciderfilm.exe", L"cider-llvm.dll", L"Safari.exe"}) if (!exists(p.files + L"\\" + n)) throw Error{Error::Other, std::wstring(L"The file ") + n + L" is missing next to this program. Unpack the whole Cider download first, then start Cider Setup from there."};
    if (!p.ours && !p.profile) for (auto n : ITEMS) if (exists(p.at(n))) throw Error{Error::Other, L"The folder " + p.target + L" already has something else in it. Cider leaves it alone. Choose another folder with --folder."};
    if (p.ours && running(p.target)) throw Error{Error::Other, L"Safari is still running. Quit it first, then try again."};
    bool made = !exists(p.target); folders(p.target); ULARGE_INTEGER avail; DWORD flags = 0; wchar_t volume[MAX_PATH] = L""; GetVolumePathNameW(p.target.c_str(), volume, MAX_PATH); GetVolumeInformationW(volume, 0, 0, 0, 0, &flags, 0, 0);
    try {
        if (!(flags & FILE_SUPPORTS_REPARSE_POINTS)) throw Error{Error::Other, L"Cider needs a disk with Windows' own file system, NTFS."}; if (GetDiskFreeSpaceExW(p.target.c_str(), &avail, 0, 0) && avail.QuadPart < 1700ull << 20) windows_error(L"", ERROR_DISK_FULL);
        delete_tree(fresh); folder(fresh); std::wstring root = p.at(NEW) + L"\\root"; folder(fresh + L"\\root");
        auto payload = s.package->open("SafariPackage.pkg/Payload", [&](double d) { progress(d * .04, L"Checking Apple's package\x2026"); });
        Tree mac{root, "", false}; auto a = unpack(std::make_shared<Counting>(open_file(pack), [&](double d) { progress(.04 + d * .58, L"Unpacking the Mac system libraries\x2026"); })); unpack_tree(*a, mac); if (mac.files < 1000) throw Error{Error::Other, L"The file mac.cpio.xz is damaged. Download Cider again."};
        auto i = s.package->items.at("SafariPackage.pkg/Payload"); auto src = pieces(s.package->file, {{0, s.package->heap + i.offset, i.size}}, i.size); payload = unpack(std::make_shared<Counting>(src, [&](double d) { progress(.62 + d * .34, L"Unpacking Safari\x2026"); }));
        Tree app{root, APP, true}; unpack_tree(*payload, app); if (!app.runs) throw Error{Error::Unsupported, L"This Safari has no version for Intel and AMD processors. Cider cannot run it."};
        progress(.96, L"Finishing\x2026"); folder(fresh + L"\\build"); folder(fresh + L"\\Licences"); for (const wchar_t *n : {L"cider.exe", L"ciderserver.exe", L"ciderfilm.exe", L"cider-llvm.dll"}) copy(p.files + L"\\" + n, fresh + L"\\build\\" + n); copy(p.files + L"\\Safari.exe", fresh + L"\\Safari.exe"); copy(p.files + L"\\made-for.txt", fresh + L"\\made-for.txt");
        wchar_t self[32768]; GetModuleFileNameW(0, self, 32768); copy(self, fresh + L"\\Cider Setup.exe");
        WIN32_FIND_DATAW f; std::wstring licences = own_folder() + L"\\Licences\\"; if (HANDLE h = FindFirstFileW((licences + L"*").c_str(), &f); h != INVALID_HANDLE_VALUE) { do if (!(f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) copy(licences + f.cFileName, fresh + L"\\Licences\\" + f.cFileName); while (FindNextFileW(h, &f)); FindClose(h); }
        Value info = parse_plist(app.info), *name = info.get("CFBundleIconFile"); std::string icns = name ? name->text : ""; if (!icns.ends_with(".icns")) icns += ".icns"; std::wstring picture = root + L"\\" + safe_path(APP + ("Contents/Resources/" + icns)); if (exists(lng(picture))) { auto file = open_file(lng(picture)); if (Bytes ico = icon(file->bytes(0, (size_t)std::min<u64>(file->size, 64 << 20))); !ico.empty()) write(fresh + L"\\Safari.ico", ico); }
        std::string note = "Cider\n" + s.id + "\n" + s.version + "\n"; write(fresh + L"\\installed.txt", View((const u8 *)note.data(), note.size())); check_cancel();
        // From here on it is only renaming, and undone if a step fails.
        std::vector<std::pair<std::wstring, std::wstring>> done; auto move = [&](const std::wstring &from, const std::wstring &to) { if (!exists(from)) return; if (!MoveFileExW(from.c_str(), to.c_str(), 0)) { DWORD e = GetLastError(); for (size_t k = done.size(); k--;) MoveFileExW(done[k].second.c_str(), done[k].first.c_str(), 0); windows_error(L"Putting the new files in place", e); } done.push_back({from, to}); };
        delete_tree(old); folder(old); std::wstring base = lng(p.target) + L"\\"; move(base + L"root\\Users", fresh + L"\\root\\Users"); for (auto n : ITEMS) { move(base + n, old + L"\\" + n); move(fresh + L"\\" + n, base + n); }
        delete_tree(old); delete_tree(fresh); list(p, s); progress(1, L"");
    } catch (...) { delete_tree(fresh); if (exists(p.at(L"installed.txt")) || !exists(old)) delete_tree(old); if (made) RemoveDirectoryW(p.target.c_str()); throw; }
}
void uninstall(const Places &p, bool keep, const Progress &progress) {
    struct Com { Com() { (void)CoInitializeEx(0, COINIT_MULTITHREADED); } ~Com() { CoUninitialize(); } } com; if (!p.ours) throw Error{Error::Other, L"Cider is not installed in " + p.target + L"."}; if (running(p.target)) throw Error{Error::Other, L"Safari is still running. Quit it first, then try again."};
    progress(.1, L"Removing Cider and Safari\x2026"); unlist(p); std::wstring base = lng(p.target) + L"\\", users = base + L"root\\Users", aside = base + L"Users";
    if (keep && exists(users) && !MoveFileExW(users.c_str(), aside.c_str(), 0)) windows_error(L"Putting the Safari profile aside");
    for (auto n : ITEMS) if (wcscmp(n, L"Cider Setup.exe")) delete_tree(base + n); delete_tree(lng(p.at(NEW))); delete_tree(lng(p.at(OLD)));
    if (keep && exists(aside)) { folder(base + L"root"); if (!MoveFileExW(aside.c_str(), users.c_str(), 0)) windows_error(L"Putting the Safari profile back"); }
    if (!keep && exists(base + L"root")) throw Error{Error::Other, L"Some files in " + p.target + L" are in use and stayed. Close the programs that use them and delete the folder."};
    std::wstring self = own_folder(); if (_wcsicmp(self.c_str(), p.target.c_str())) DeleteFileW((base + L"Cider Setup.exe").c_str()); RemoveDirectoryW(p.target.c_str()); progress(1, L"");
}
void remove_self(const std::wstring &target) {
    wchar_t exe[32768], cmd[MAX_PATH]; GetModuleFileNameW(0, exe, 32768); std::wstring e = exe; if (_wcsicmp(own_folder().c_str(), target.c_str())) return; SetEnvironmentVariableW(L"CIDER_EXE", exe); SetEnvironmentVariableW(L"CIDER_DIR", target.c_str());
    GetSystemDirectoryW(cmd, MAX_PATH); std::wstring line = std::wstring(L"\"") + cmd + L"\\cmd.exe\" /d /c \"for /l %i in (1,1,30) do @(ping -n 2 127.0.0.1 >nul & del /q \"%CIDER_EXE%\" 2>nul & if not exist \"%CIDER_EXE%\" (rmdir \"%CIDER_DIR%\" 2>nul & exit))\""; STARTUPINFOW s{sizeof s}; PROCESS_INFORMATION i;
    if (CreateProcessW((std::wstring(cmd) + L"\\cmd.exe").c_str(), line.data(), 0, 0, FALSE, CREATE_NO_WINDOW, 0, cmd, &s, &i)) { CloseHandle(i.hThread); CloseHandle(i.hProcess); }
}
