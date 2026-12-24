// Names: Mac paths as Windows' and back, links, the working folder. The Mac root "/" is a Windows folder.
#include "files_state.h"

std::string cwd = "/"; // the working folder
int umask_ = 022;

std::string wide_to_utf8(const std::wstring &w) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), 0, 0, 0, 0);
    std::string s(n, 0);
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), s.data(), n, 0, 0);
    return s;
}

std::wstring utf8_to_wide(const std::string &s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), 0, 0);
    std::wstring w(n, 0);
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
    return w;
}

// ---- paths ----
// NTFS forbids some characters that Mac names may have; like WSL and Cygwin, keep them as U+F000 + c.
static std::wstring component_to_wide(const std::string &s) {
    std::wstring w = utf8_to_wide(s);
    for (auto &c : w)
        if (c < 32 || wcschr(L"<>:\"|?*\\", c)) c = (wchar_t)(0xf000 + c);
    return w;
}

std::string name_from_wide(const wchar_t *p, size_t n) {
    std::wstring w(p, n);
    for (auto &c : w)
        if (c > 0xf000 && c < 0xf080) c = (wchar_t)(c - 0xf000);
    return wide_to_utf8(w);
}

// The Mac account: the Windows name in plain letters
std::string user_name() {
    wchar_t w[257];
    DWORD n = 257;
    std::string s;
    if (box_kind ? GetEnvironmentVariableW(L"CIDER_USER", w, 257) : GetUserNameW(w, &n)) {
        for (wchar_t *p = w; *p; p++)
            if (iswascii(*p) && iswalnum(*p)) s += (char)towlower(*p);
    }
    return s.empty() || isdigit((u8)s[0]) || s == "root" ? "user" : s;
}

std::wstring to_windows(const std::string &mac) {
    static const std::string win = "/Volumes/win", fonts = "/Volumes/WindowsFonts";
    static const std::wstring font_folder = [] {
        wchar_t w[MAX_PATH];
        GetWindowsDirectoryW(w, MAX_PATH);
        return std::wstring(w) + L"\\Fonts";
    }();
    auto under = [&](const std::string &top) {
        return mac.compare(0, top.size(), top) == 0 && (mac.size() == top.size() || mac[top.size()] == '/');
    };
    // Safari.exe says where Windows' own Downloads folder is; tests have the one in the root
    static const std::string saved = "/Users/" + user_name() + "/Downloads";
    static const std::wstring saved_folder = [] {
        wchar_t w[MAX_PATH];
        DWORD n = GetEnvironmentVariableW(L"CIDER_DOWNLOADS", w, MAX_PATH);
        return std::wstring(w, n < MAX_PATH ? n : 0);
    }();
    bool outside = !outside_root.empty() && under(win), font = under(fonts),
         save = !saved_folder.empty() && under(saved);
    // /Volumes/C: Windows' drives
    bool drive = mac.size() >= 10 && !mac.compare(0, 9, "/Volumes/") && isalpha((u8)mac[9]) &&
                 (mac.size() == 10 || mac[10] == '/');
    std::wstring w = outside ? outside_root
                     : font  ? font_folder
                     : save  ? saved_folder
                     : drive ? std::wstring(1, mac[9]) + L":"
                             : root;
    for (size_t i = outside ? win.size()
                    : font  ? fonts.size()
                    : save  ? saved.size()
                    : drive ? 10
                            : 0;
         i < mac.size();) {
        size_t j = mac.find('/', i);
        if (j == std::string::npos) j = mac.size();
        if (j > i) w += L"\\" + component_to_wide(mac.substr(i, j - i));
        i = j + 1;
    }
    return drive && w.size() == 2 ? w + L"\\" : w;
}

std::string from_windows(std::wstring w) {
    auto under = [&](const std::wstring &top) {
        return !top.empty() && !_wcsnicmp(w.c_str(), top.c_str(), top.size()) &&
               (w.size() == top.size() || w[top.size()] == L'\\');
    };
    static const std::string saved = "/Users/" + user_name() + "/Downloads";
    static const std::wstring saved_folder = to_windows(saved);
    std::string mac;
    size_t i;
    if (under(saved_folder)) {
        mac = saved;
        i = saved_folder.size();
    } else if (under(root)) {
        i = root.size();
    } else if (w.size() > 1 && iswalpha(w[0]) && w[1] == L':') {
        mac = std::string("/Volumes/") + (char)towupper(w[0]);
        i = 2;
    } else {
        return "";
    }
    for (size_t j; i < w.size(); i = j) {
        j = std::min(w.find(L'\\', i + 1), w.size());
        if (j > i + 1) mac += "/" + name_from_wide(&w[i + 1], j - i - 1);
    }
    return mac.empty() ? "/" : mac;
}

HANDLE open_reparse(const std::wstring &w) {
    return win_open(w, FILE_READ_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT);
}

// Symlinks are the reparse points WSL makes (they need no special right); the target is plain UTF-8.
bool read_link(HANDLE h, std::string &target) {
    union {
        REPARSE_GUID_DATA_BUFFER align;
        u8 b[MAXIMUM_REPARSE_DATA_BUFFER_SIZE];
    } u;

    DWORD n;
    if (!DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, 0, 0, &u, sizeof u, &n, 0) || n < 8) return false;
    u32 tag = *(u32 *)u.b;
    u16 len = *(u16 *)(u.b + 4);
    if (tag == IO_REPARSE_TAG_LX_SYMLINK) {
        target.assign((char *)u.b + 12, len - 4);
        return true;
    }
    if (tag == IO_REPARSE_TAG_SYMLINK) {
        u16 *w = (u16 *)(u.b + 8); // SubstituteNameOffset/Length, PrintNameOffset/Length, Flags
        target = wide_to_utf8(std::wstring((wchar_t *)(u.b + 20 + w[2]), w[3] / 2));
        for (auto &c : target)
            if (c == '\\') c = '/';
        return true;
    }
    return false;
}

bool make_link(const std::wstring &at, const std::string &target) {
    if (boxed) {
        asked(broker(F_LINK, at, 0, 0, 0, 0, 0));
        return false;
    }
    HANDLE h = CreateFileW(at.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0);
    if (h == INVALID_HANDLE_VALUE) return false;
    std::vector<u8> b(12 + target.size());
    *(u32 *)&b[0] = IO_REPARSE_TAG_LX_SYMLINK;
    *(u16 *)&b[4] = (u16)(4 + target.size());
    *(u32 *)&b[8] = 2;
    memcpy(&b[12], target.data(), target.size());
    DWORD n;
    bool ok = DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, b.data(), (DWORD)b.size(), 0, 0, &n, 0);
    CloseHandle(h);
    if (!ok) DeleteFileW(at.c_str());
    return ok;
}

// Known links and folders, so that a path is not looked up component by component every time.
// Whoever moves a folder, or makes, moves or removes a link, counts up a number that all processes see. What Windows'
// own programs change is seen after a second.
Lock cache_lock;
u64 link_cache_time;
LONG link_cache_version;
std::unordered_map<std::string, std::string> link_cache; // path -> target, "" = exists and is no link
std::map<std::string, std::string> made_up_links;        // links that exist only for the program

static volatile LONG *links_version() {
    static volatile LONG own;
    static volatile LONG *v = [] {
        HANDLE s = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, 4096, L"Local\\cider-links");
        void *p = s ? MapViewOfFile(s, box_kind ? FILE_MAP_READ : FILE_MAP_WRITE, 0, 0, 0) : nullptr;
        if (box_kind) CloseHandle(s);
        return p ? (volatile LONG *)p : &own;
    }();
    return v;
}

// Else the server did it
void links_changed() {
    if (!box_kind) InterlockedIncrement(links_version());
}

// What is asked of Windows once, before this process may ask nothing any more
void files_ready() {
    to_windows("/");
    links_version();
}

// Is there something at this path (whose folder has no links in it), and where does it point if it is a link?
static bool look_up(const std::string &full, std::string &target, bool *file = nullptr) {
    {
        std::lock_guard g(cache_lock);
        u64 now = clock_ns(1);
        LONG version = *links_version();
        if (version != link_cache_version || now - link_cache_time > 1000000000) {
            link_cache.clear();
            link_cache_time = now;
            link_cache_version = version;
        }
        if (auto it = link_cache.find(full); it != link_cache.end()) {
            target = it->second;
            return true;
        }
    }
    LONG version = *links_version();
    std::wstring w = to_windows(full);
    DWORD attr = win_attributes(w);
    if (attr == INVALID_FILE_ATTRIBUTES) return false;
    if (KnownFile *k = boxed && attr & FILE_ATTRIBUTE_REPARSE_POINT ? known_file(w) : nullptr) {
        target.assign(k->link(), k->target);
    } else if (attr & FILE_ATTRIBUTE_REPARSE_POINT) {
        HANDLE h = open_reparse(w);
        if (h != INVALID_HANDLE_VALUE) {
            read_link(h, target);
            CloseHandle(h);
        }
    } else if (file && !(attr & FILE_ATTRIBUTE_DIRECTORY)) {
        *file = true;
    }
    std::lock_guard g(cache_lock);
    if (version == link_cache_version) link_cache[full] = target;
    return true;
}

// Resolves the symlinks in an absolute path. The last component stays as it is without `follow`.
int resolve(std::string path, bool follow, std::string &out) {
    out = "";
    int links = 0;
    for (size_t i = 0; i < path.size();) {
        size_t j = path.find('/', i);
        if (j == std::string::npos) j = path.size();
        std::string c = path.substr(i, j - i);
        size_t next = j + 1;
        if (c.empty() || c == ".") {
            i = next;
            continue;
        }
        if (c == "..") {
            size_t k = out.rfind('/');
            out.resize(k == std::string::npos ? 0 : k);
            i = next;
            continue;
        }
        if (c.size() > 255) return E_NAMETOOLONG;
        bool last = path.find_first_not_of('/', j) == std::string::npos;
        std::string full = out + "/" + c, target;
        if (last && !follow) {
            out = full;
            break;
        }
        if (auto m = made_up_links.find(full); m != made_up_links.end()) {
            target = m->second;
        } else {
            bool file = false;
            if (!look_up(full, target, &file) && !last) return E_NOENT;
            if (file && !last) return E_NOTDIR;
        }
        if (!target.empty()) {
            if (++links > 40) return E_LOOP;
            std::string rest = j < path.size() ? path.substr(j) : "";
            path = target + rest;
            i = 0;
            if (target[0] == '/') out = "";
            continue;
        }
        out = full;
        i = next;
    }
    if (out.empty()) out = "/";
    return 0;
}

// Sandbox extensions: (1, Mac path, may be written, process or 0, 32 letters) | (2, letters) | (3, number)
i64 box_call(u32 what, const u64 *a) {
    if (what == 1) {
        std::string path;
        if (resolve((char *)a[0], true, path)) return -E_NOENT;
        std::wstring w = to_windows(path);
        return server(H_TOKEN, {T_ISSUE, (u64)w.data(), w.size() * 2, a[1], a[2], a[3]});
    }
    return what == 2 ? server(H_TOKEN, {T_CONSUME, a[0]}) : what == 3 ? server(H_TOKEN, {T_RELEASE, a[0]}) : -E_INVAL;
}

int at_path(int dirfd, const char *p, std::string &abs) {
    if (p) trace("      path %s\n", p);
    if (!p) return E_FAULT;
    if (*p == '/') {
        abs = p;
        return 0;
    }
    if (dirfd == AT_FDCWD_) {
        abs = cwd + "/" + p;
    } else {
        FileP f = fd_get(dirfd);
        if (!f) return E_BADF;
        abs = f->path + "/" + p;
    }
    return 0;
}

// vchroot_expand() of Darling's libsystem_kernel and dyld: the path without links. Theirs looks at every folder of
// every path that any call gets, with several calls to Windows each. What it says about names that are not there
// stays: they are appended. For the rare kinds of paths the answer is "do it yourself".
struct Expand {
    char path[4096];
    u32 follow;
    int dir;
};

int path_expand(void *args) {
    constexpr int YOURSELF = 0x7fffffff;
    auto &x = *(Expand *)args;
    const char *p = x.path;
    for (const char *s : {"/proc", "/dev", "/.nofollow"})
        if (!strncmp(p, s, strlen(s))) return YOURSELF;
    if (!*p) return -E_NOENT;
    std::string path, out;
    if (int e = at_path(x.dir, p, path)) return YOURSELF;
    if (*p != '/' && path.starts_with("/proc")) return YOURSELF;
    bool there = true;
    int links = 0;
    for (size_t i = 0; i < path.size();) {
        size_t j = path.find('/', i);
        if (j == std::string::npos) j = path.size();
        size_t n = j - i, next = j + 1;
        const char *c = &path[i];
        if (!n || n == 1 && *c == '.') {
            i = next;
            continue;
        }
        if (n == 2 && c[0] == '.' && c[1] == '.') {
            size_t k = out.rfind('/');
            out.resize(k == std::string::npos ? 0 : k);
            i = next;
            continue;
        }
        bool ascii = std::all_of(c, c + n, [](char x) { return x > 0; });
        if (n == 10 && out.size() == 8 && !_stricmp(out.c_str(), "/Volumes") && !_strnicmp(c, "SystemRoot", 10))
            return YOURSELF;
        out += '/';
        out.append(c, n);
        if (out.size() > 4090) return -E_NOENT;
        bool follow = x.follow & 1 || path.find_first_not_of('/', j) != path.npos;
        std::string target;
        if (there && (follow || !ascii)) {
            // Perhaps written with other code points
            there = look_up(out, target);
            if (!there && !ascii) return YOURSELF;
            if (follow && !target.empty()) {
                if (++links > 40) return -E_LOOP;
                std::string rest = j < path.size() ? path.substr(j) : "";
                out.resize(target[0] == '/' ? 0 : out.rfind('/'));
                if (target.starts_with("/proc") || target.starts_with("/dev")) return YOURSELF;
                path = target + rest;
                i = 0;
                continue;
            }
        }
        i = next;
    }
    if (out.empty()) out = "/";
    memcpy(x.path, out.c_str(), out.size() + 1);
    return 0;
}

std::string cwd_get() { return cwd; }

int cwd_set(const std::string &p) {
    DWORD at = win_attributes(to_windows(p));
    if (at == INVALID_FILE_ATTRIBUTES) return E_NOENT;
    if (!(at & FILE_ATTRIBUTE_DIRECTORY)) return E_NOTDIR;
    cwd = p;
    return 0;
}

int umask_set(int m) {
    int was = umask_;
    if (m >= 0) umask_ = m;
    return was;
}

// A Unix socket's name is a file with a mark that Windows and WSL use for the same purpose.
constexpr DWORD TAG_SOCKET = 0x80000023;

bool is_socket(HANDLE h) {
    alignas(8) u8 b[1024];
    DWORD n;
    return DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, 0, 0, b, sizeof b, &n, 0) && *(DWORD *)b == TAG_SOCKET;
}

u64 socket_file(const std::string &given, bool create, int &err) {
    std::string path;
    if ((err = resolve(given[0] == '/' ? given : cwd + "/" + given, true, path))) return 0;
    std::wstring w = to_windows(path);
    BY_HANDLE_FILE_INFORMATION i;
    HANDLE h;
    if (create) {
        h = CreateFileW(w.c_str(), GENERIC_WRITE, 7, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0);
        DWORD tag[2] = {TAG_SOCKET, 0}, n;
        if (h == INVALID_HANDLE_VALUE) {
            err = errno_of(GetLastError());
            return 0;
        }
        if (!DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, tag, sizeof tag, 0, 0, &n, 0)) {
            err = errno_of(GetLastError());
            CloseHandle(h);
            DeleteFileW(w.c_str());
            return 0;
        }
    } else if ((h = open_reparse(w)) == INVALID_HANDLE_VALUE) {
        err = errno_of(GetLastError());
        return 0;
    } else if (!is_socket(h)) {
        CloseHandle(h);
        err = E_CONNREFUSED;
        return 0;
    }
    GetFileInformationByHandle(h, &i);
    CloseHandle(h);
    return (u64)i.nFileIndexHigh << 32 | i.nFileIndexLow;
}
