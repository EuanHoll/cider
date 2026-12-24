// Files: Linux file system calls on NTFS. The Mac root "/" is a Windows folder.
#include "share.h"
void (*where_from)(); void (*fault_report)(CONTEXT *, u64);
#include <winioctl.h>
#include <bcrypt.h>
#include <unordered_set>
#pragma comment(lib, "bcrypt.lib")

std::wstring root, outside_root;
static Lock fd_lock;
struct FdSlot { FileP f; bool cloexec = false; };
static std::vector<FdSlot> fds;
static std::string cwd = "/";
static int umask_ = 022;

enum { O_WRONLY_ = 1, O_RDWR_ = 2, O_CREAT_ = 0100, O_EXCL_ = 0200, O_TRUNC_ = 01000, O_APPEND_ = 02000, O_NONBLOCK_ = 04000,
       O_DIRECTORY_ = 0200000, O_NOFOLLOW_ = 0400000, O_CLOEXEC_ = 02000000, O_PATH_ = 010000000 };
constexpr int AT_FDCWD_ = -100;

// ---- what is done to files by their names. A process that is shut in (sandbox.cpp) may not; the server does it for it, if it may ----
extern bool boxed; i64 broker(u32 what, const std::wstring &w, u64 x, u64 y, u64 z, u64 buffer, u64 *out);     // = Windows error
static std::atomic<u32> folder_changes{0};           // this process has made, moved or removed something
static bool changed(bool ok) { if (ok) folder_changes++; return ok; }
static bool asked(i64 error) { if (error) SetLastError((DWORD)error); return !error; }
enum { ASK, THERE, NAMED, MISSING }; static int from_list(const std::wstring &w, FileInfo &i); static bool listed_full(const std::wstring &w);
static HANDLE win_open(const std::wstring &w, DWORD access, DWORD how, DWORD flags) {
    if (!boxed) return CreateFileW(w.c_str(), access, 7, 0, how, flags, 0); u64 o[4]; if (FileInfo i; how == OPEN_EXISTING && from_list(w, i) == MISSING) return SetLastError(ERROR_FILE_NOT_FOUND), INVALID_HANDLE_VALUE; bool ok = asked(broker(F_OPEN, w, access, how, flags, 0, o)); if (how != OPEN_EXISTING) folder_changes++; return ok ? (HANDLE)o[0] : INVALID_HANDLE_VALUE;
}
HANDLE file_open(const std::wstring &w, DWORD access, DWORD how) { return win_open(w, access, how, 0); }
Known *known_files; static KnownFile *known(const std::wstring &w) { if (!known_files) return nullptr; if (w.starts_with(L"\\\\?\\")) return known_files->find(w, Known::hash(w)); std::wstring x = L"\\\\?\\" + w; return known_files->find(x, Known::hash(x)); }      // what the server told somebody before
// That something is a folder is asked again and again, on the way to each file in it; for a moment the last answers do, until this process moves or removes something.
static struct { std::mutex lock; std::unordered_map<std::wstring, DWORD> is; u32 changes = 0; u64 when = 0; } folders;
static DWORD folder_known(const std::wstring &w, DWORD told = 0) {
    std::lock_guard g(folders.lock); u64 now = GetTickCount64(); if (folders.changes != folder_changes || now - folders.when > 300) folders.is.clear(), folders.changes = folder_changes, folders.when = now;
    if (told) { if (told & FILE_ATTRIBUTE_DIRECTORY && !(told & FILE_ATTRIBUTE_REPARSE_POINT)) folders.is[w] = told; return 0; } auto f = folders.is.find(w); return f == folders.is.end() ? 0 : f->second;
}
static DWORD win_attributes(const std::wstring &w) { if (!boxed) return GetFileAttributesW(w.c_str()); if (auto *k = known(w)) return k->error ? SetLastError(k->error), INVALID_FILE_ATTRIBUTES : k->i.attributes; if (DWORD a = folder_known(w)) return a; FileInfo i; if (int l = from_list(w, i)) return l == MISSING ? SetLastError(ERROR_FILE_NOT_FOUND), INVALID_FILE_ATTRIBUTES : i.attributes; u64 o[4]; if (!asked(broker(F_ATTRIBUTES, w, 0, 0, 0, 0, o))) return INVALID_FILE_ATTRIBUTES; folder_known(w, (DWORD)o[0]); return (DWORD)o[0]; }
static bool win_set_attributes(const std::wstring &w, DWORD a) { return boxed ? changed(asked(broker(F_SET_ATTRIBUTES, w, a, 0, 0, 0, 0))) : SetFileAttributesW(w.c_str(), a); }
bool win_remove(const std::wstring &w, bool folder) { if (boxed && folder && listed_full(w)) return SetLastError(ERROR_DIR_NOT_EMPTY), false; return boxed ? changed(asked(broker(F_REMOVE, w, folder, 0, 0, 0, 0))) : folder ? RemoveDirectoryW(w.c_str()) : DeleteFileW(w.c_str()); }
static bool win_move(const std::wstring &a, const std::wstring &b, bool replace) { return boxed ? changed(asked(broker(F_MOVE, a, (u64)b.data(), b.size() * 2, replace, 0, 0))) : MoveFileExW(a.c_str(), b.c_str(), replace ? MOVEFILE_REPLACE_EXISTING : 0); }
bool win_folder(const std::wstring &w) { return boxed ? changed(asked(broker(F_FOLDER, w, 0, 0, 0, 0, 0))) : CreateDirectoryW(w.c_str(), 0); }
static bool win_hard_link(const std::wstring &at, const std::wstring &from) { return boxed ? changed(asked(broker(F_HARD_LINK, at, (u64)from.data(), from.size() * 2, 0, 0, 0))) : CreateHardLinkW(at.c_str(), from.c_str(), 0); }

// Windows' virus scanner looks through a file when it is opened for the first time after a change: about a second for 1 MB of
// HTML, while the page that needs it from the cache waits. So we open what went into the cache once, soon after, in the background.
void open_ahead(HANDLE h) {
    static Lock lock; static std::deque<HANDLE> todo; static CONDITION_VARIABLE more = CONDITION_VARIABLE_INIT;
    AcquireSRWLockExclusive(&lock); todo.push_back(h); ReleaseSRWLockExclusive(&lock); WakeConditionVariable(&more);
    static HANDLE thread = CreateThread(0, 1 << 16, [](void *) -> DWORD {
        for (;;) {
            AcquireSRWLockExclusive(&lock); while (todo.empty()) SleepConditionVariableSRW(&more, &lock, INFINITE, 0); HANDLE h = todo.front(); todo.pop_front(); ReleaseSRWLockExclusive(&lock);
            Sleep(200); SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_BEGIN); HANDLE again = ReOpenFile(h, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0); if (again != INVALID_HANDLE_VALUE) CloseHandle(again); CloseHandle(h); SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_END);     // never with the lock: closing a file waits for it
        } }, 0, STACK_SIZE_PARAM_IS_A_RESERVATION, 0);
}

File::~File() {
    LARGE_INTEGER bytes; if (kind == Disk && flags & 3 && h != INVALID_HANDLE_VALUE && !borrowed && path.find("/WebKitCache/") != path.npos && GetFileSizeEx(h, &bytes) && bytes.QuadPart > 65536) { if (boxed) broker(F_AGAIN, L"", (u64)h, 0, 0, 0, 0); else { open_ahead(h); h = INVALID_HANDLE_VALUE; } }
    if (h != INVALID_HANDLE_VALUE && !borrowed) CloseHandle(h);
    io_forget(*this); if (on_close) on_close();
    if (section) CloseHandle(section);
}

std::string wide_to_utf8(const std::wstring &w) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), 0, 0, 0, 0);
    std::string s(n, 0); WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), s.data(), n, 0, 0);
    return s;
}
std::wstring utf8_to_wide(const std::string &s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), 0, 0);
    std::wstring w(n, 0); MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
    return w;
}

int errno_of(DWORD e) {
    switch (e) {
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: case ERROR_INVALID_NAME: case ERROR_BAD_PATHNAME: return E_NOENT;
    case ERROR_ACCESS_DENIED: case ERROR_SHARING_VIOLATION: case ERROR_LOCK_VIOLATION: case ERROR_WRITE_PROTECT: return E_ACCES;
    case ERROR_FILE_EXISTS: case ERROR_ALREADY_EXISTS: return E_EXIST;
    case ERROR_DIR_NOT_EMPTY: return E_NOTEMPTY;
    case ERROR_DIRECTORY: return E_NOTDIR;
    case ERROR_NOT_SAME_DEVICE: return E_XDEV;
    case ERROR_BROKEN_PIPE: case ERROR_NO_DATA: return E_PIPE;
    case ERROR_NOT_ENOUGH_MEMORY: case ERROR_COMMITMENT_LIMIT: return E_NOMEM;
    case ERROR_INVALID_HANDLE: return E_BADF;
    case ERROR_NOACCESS: return E_FAULT;
    case ERROR_NOT_SUPPORTED: return E_OPNOTSUPP;
    }
    return E_IO;
}

// ---- descriptors ----
FileP fd_get(int fd) {
    std::lock_guard g(fd_lock);
    return fd >= 0 && fd < (int)fds.size() ? fds[fd].f : nullptr;
}
int fd_put(FileP f, bool cloexec, int at_least) {
    std::lock_guard g(fd_lock);
    size_t i = at_least;
    while (i < fds.size() && fds[i].f) i++;
    if (i >= fds.size()) fds.resize(i + 1);
    fds[i] = {f, cloexec};
    return (int)i;
}
int fd_close(int fd) {
    FileP f;                                            // destroyed after the lock is gone
    std::lock_guard g(fd_lock);
    if (fd < 0 || fd >= (int)fds.size() || !fds[fd].f) return -E_BADF;
    f.swap(fds[fd].f);
    return 0;
}

void fd_place(int fd, FileP f, bool cloexec) {
    fd_close(fd); std::lock_guard g(fd_lock); if ((int)fds.size() <= fd) fds.resize(fd + 1); fds[fd] = {f, cloexec};
}
void fd_each(const std::function<void(int, FileP, bool)> &fn) { std::lock_guard g(fd_lock); for (size_t i = 0; i < fds.size(); i++) if (fds[i].f) fn((int)i, fds[i].f, fds[i].cloexec); }

// ---- paths ----
// NTFS forbids some characters that Mac names may have; like WSL and Cygwin, keep them as U+F000 + c.
static std::wstring component_to_wide(const std::string &s) {
    std::wstring w = utf8_to_wide(s);
    for (auto &c : w) if (c < 32 || wcschr(L"<>:\"|?*\\", c)) c = (wchar_t)(0xf000 + c);
    return w;
}
static std::string name_from_wide(const wchar_t *p, size_t n) {
    std::wstring w(p, n);
    for (auto &c : w) if (c > 0xf000 && c < 0xf080) c = (wchar_t)(c - 0xf000);
    return wide_to_utf8(w);
}
extern u32 box_kind;
std::string user_name() {                        // the Mac account: the Windows name in plain letters
    wchar_t w[257]; DWORD n = 257; std::string s; if (box_kind ? GetEnvironmentVariableW(L"CIDER_USER", w, 257) : GetUserNameW(w, &n)) for (wchar_t *p = w; *p; p++) if (iswascii(*p) && iswalnum(*p)) s += (char)towlower(*p);
    return s.empty() || isdigit((u8)s[0]) || s == "root" ? "user" : s;
}
std::wstring to_windows(const std::string &mac) {
    static const std::string win = "/Volumes/win", fonts = "/Volumes/WindowsFonts";
    static const std::wstring font_folder = [] { wchar_t w[MAX_PATH]; GetWindowsDirectoryW(w, MAX_PATH); return std::wstring(w) + L"\\Fonts"; }();
    auto under = [&](const std::string &top) { return mac.compare(0, top.size(), top) == 0 && (mac.size() == top.size() || mac[top.size()] == '/'); };
    // Safari.exe says where Windows' own Downloads folder is; tests have the one in the root
    static const std::string saved = "/Users/" + user_name() + "/Downloads"; static const std::wstring saved_folder = [] { wchar_t w[MAX_PATH]; DWORD n = GetEnvironmentVariableW(L"CIDER_DOWNLOADS", w, MAX_PATH); return std::wstring(w, n < MAX_PATH ? n : 0); }();
    bool outside = !outside_root.empty() && under(win), font = under(fonts), save = !saved_folder.empty() && under(saved);
    bool drive = mac.size() >= 10 && !mac.compare(0, 9, "/Volumes/") && isalpha((u8)mac[9]) && (mac.size() == 10 || mac[10] == '/');       // /Volumes/C: Windows' drives
    std::wstring w = outside ? outside_root : font ? font_folder : save ? saved_folder : drive ? std::wstring(1, mac[9]) + L":" : root;
    for (size_t i = outside ? win.size() : font ? fonts.size() : save ? saved.size() : drive ? 10 : 0; i < mac.size();) {
        size_t j = mac.find('/', i); if (j == std::string::npos) j = mac.size();
        if (j > i) w += L"\\" + component_to_wide(mac.substr(i, j - i));
        i = j + 1;
    }
    return drive && w.size() == 2 ? w + L"\\" : w;
}
std::string from_windows(std::wstring w) {
    auto under = [&](const std::wstring &top) { return !top.empty() && !_wcsnicmp(w.c_str(), top.c_str(), top.size()) && (w.size() == top.size() || w[top.size()] == L'\\'); };
    static const std::string saved = "/Users/" + user_name() + "/Downloads"; static const std::wstring saved_folder = to_windows(saved);
    std::string mac; size_t i; if (under(saved_folder)) mac = saved, i = saved_folder.size(); else if (under(root)) i = root.size(); else if (w.size() > 1 && iswalpha(w[0]) && w[1] == L':') mac = std::string("/Volumes/") + (char)towupper(w[0]), i = 2; else return "";
    for (size_t j; i < w.size(); i = j) { j = std::min(w.find(L'\\', i + 1), w.size()); if (j > i + 1) mac += "/" + name_from_wide(&w[i + 1], j - i - 1); }
    return mac.empty() ? "/" : mac;
}

static HANDLE open_reparse(const std::wstring &w) {
    return win_open(w, FILE_READ_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT);
}
// Symlinks are the reparse points WSL makes (they need no special right); the target is plain UTF-8.
bool read_link(HANDLE h, std::string &target) {
    union { REPARSE_GUID_DATA_BUFFER align; u8 b[MAXIMUM_REPARSE_DATA_BUFFER_SIZE]; } u; DWORD n;
    if (!DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, 0, 0, &u, sizeof u, &n, 0) || n < 8) return false;
    u32 tag = *(u32 *)u.b; u16 len = *(u16 *)(u.b + 4);
    if (tag == IO_REPARSE_TAG_LX_SYMLINK) { target.assign((char *)u.b + 12, len - 4); return true; }
    if (tag == IO_REPARSE_TAG_SYMLINK) {
        u16 *w = (u16 *)(u.b + 8);                      // SubstituteNameOffset/Length, PrintNameOffset/Length, Flags
        target = wide_to_utf8(std::wstring((wchar_t *)(u.b + 20 + w[2]), w[3] / 2));
        for (auto &c : target) if (c == '\\') c = '/';
        return true;
    }
    return false;
}
static bool make_link(const std::wstring &at, const std::string &target) {
    if (boxed) { asked(broker(F_LINK, at, 0, 0, 0, 0, 0)); return false; }
    HANDLE h = CreateFileW(at.c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0);
    if (h == INVALID_HANDLE_VALUE) return false;
    std::vector<u8> b(12 + target.size());
    *(u32 *)&b[0] = IO_REPARSE_TAG_LX_SYMLINK; *(u16 *)&b[4] = (u16)(4 + target.size()); *(u32 *)&b[8] = 2;
    memcpy(&b[12], target.data(), target.size());
    DWORD n; bool ok = DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, b.data(), (DWORD)b.size(), 0, 0, &n, 0);
    CloseHandle(h);
    if (!ok) DeleteFileW(at.c_str());
    return ok;
}

// Known links and folders, so that a path is not looked up component by component every time.
// Whoever moves a folder, or makes, moves or removes a link, counts up a number that all processes see. What Windows' own
// programs change is seen after a second.
static Lock cache_lock;
static u64 link_cache_time; static LONG link_cache_version;
static std::unordered_map<std::string, std::string> link_cache;     // path -> target, "" = exists and is no link
static std::map<std::string, std::string> made_up_links; // links that exist only for the program
static volatile LONG *links_version() {
    static volatile LONG own; static volatile LONG *v = [] { HANDLE s = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, 4096, L"Local\\cider-links"); void *p = s ? MapViewOfFile(s, box_kind ? FILE_MAP_READ : FILE_MAP_WRITE, 0, 0, 0) : nullptr; if (box_kind) CloseHandle(s); return p ? (volatile LONG *)p : &own; }();
    return v;
}
static void cache_forget() { if (!box_kind) InterlockedIncrement(links_version()); }      // else the server did it
void links_changed() { cache_forget(); }
void files_ready() { to_windows("/"); links_version(); }    // what is asked of Windows once, before this process may ask nothing any more
// Is there something at this path (whose folder has no links in it), and where does it point if it is a link?
static bool look(const std::string &full, std::string &target, bool *file = nullptr) {
    {
        std::lock_guard g(cache_lock); u64 now = clock_ns(1); LONG version = *links_version();
        if (version != link_cache_version || now - link_cache_time > 1000000000) link_cache.clear(), link_cache_time = now, link_cache_version = version;
        if (auto it = link_cache.find(full); it != link_cache.end()) { target = it->second; return true; }
    }
    LONG version = *links_version(); std::wstring w = to_windows(full); DWORD attr = win_attributes(w); if (attr == INVALID_FILE_ATTRIBUTES) return false;
    if (KnownFile *k = boxed && attr & FILE_ATTRIBUTE_REPARSE_POINT ? known(w) : nullptr) target.assign(k->link(), k->target); else if (attr & FILE_ATTRIBUTE_REPARSE_POINT) { HANDLE h = open_reparse(w); if (h != INVALID_HANDLE_VALUE) { read_link(h, target); CloseHandle(h); } }
    else if (file && !(attr & FILE_ATTRIBUTE_DIRECTORY)) *file = true;
    std::lock_guard g(cache_lock); if (version == link_cache_version) link_cache[full] = target;
    return true;
}

// Resolves the symlinks in an absolute path. The last component stays as it is without `follow`.
static int resolve(std::string path, bool follow, std::string &out) {
    out = "";
    int links = 0;
    for (size_t i = 0; i < path.size();) {
        size_t j = path.find('/', i); if (j == std::string::npos) j = path.size();
        std::string c = path.substr(i, j - i);
        size_t next = j + 1;
        if (c.empty() || c == ".") { i = next; continue; }
        if (c == "..") { size_t k = out.rfind('/'); out.resize(k == std::string::npos ? 0 : k); i = next; continue; }
        if (c.size() > 255) return E_NAMETOOLONG;
        bool last = path.find_first_not_of('/', j) == std::string::npos;
        std::string full = out + "/" + c, target;
        if (last && !follow) { out = full; break; }
        if (auto m = made_up_links.find(full); m != made_up_links.end()) target = m->second;
        else { bool file = false; if (!look(full, target, &file) && !last) return E_NOENT; if (file && !last) return E_NOTDIR; }
        if (!target.empty()) {
            if (++links > 40) return E_LOOP;
            std::string rest = j < path.size() ? path.substr(j) : "";
            path = target + rest; i = 0;
            if (target[0] == '/') out = "";
            continue;
        }
        out = full; i = next;
    }
    if (out.empty()) out = "/";
    return 0;
}
// Sandbox extensions: (1, Mac path, may be written, process or 0, 32 letters) | (2, letters) | (3, number)
i64 box_call(u32 what, const u64 *a) {
    if (what == 1) { std::string path; if (resolve((char *)a[0], true, path)) return -E_NOENT; std::wstring w = to_windows(path); return server(H_TOKEN, {T_ISSUE, (u64)w.data(), w.size() * 2, a[1], a[2], a[3]}); }
    return what == 2 ? server(H_TOKEN, {T_CONSUME, a[0]}) : what == 3 ? server(H_TOKEN, {T_RELEASE, a[0]}) : -E_INVAL;
}
static int at_path(int dirfd, const char *p, std::string &abs) {
    if (p) trace("      path %s\n", p);
    if (!p) return E_FAULT;
    if (*p == '/') { abs = p; return 0; }
    if (dirfd == AT_FDCWD_) abs = cwd + "/" + p;
    else { FileP f = fd_get(dirfd); if (!f) return E_BADF; abs = f->path + "/" + p; }
    return 0;
}

// vchroot_expand() of Darling's libsystem_kernel and dyld: the path without links. Theirs looks at every folder of every path
// that any call gets, with several calls to Windows each. What it says about names that are not there stays: they are appended.
// For the rare kinds of paths the answer is "do it yourself".
struct Expand { char path[4096]; u32 follow; int dir; };
int path_expand(void *args) {
    constexpr int YOURSELF = 0x7fffffff; auto &x = *(Expand *)args; const char *p = x.path;
    for (const char *s : {"/proc", "/dev", "/.nofollow"}) if (!strncmp(p, s, strlen(s))) return YOURSELF;
    if (!*p) return -E_NOENT;
    std::string path, out; if (int e = at_path(x.dir, p, path)) return YOURSELF; if (*p != '/' && path.starts_with("/proc")) return YOURSELF;
    bool there = true; int links = 0;
    for (size_t i = 0; i < path.size();) {
        size_t j = path.find('/', i); if (j == std::string::npos) j = path.size();
        size_t n = j - i, next = j + 1; const char *c = &path[i];
        if (!n || n == 1 && *c == '.') { i = next; continue; }
        if (n == 2 && c[0] == '.' && c[1] == '.') { size_t k = out.rfind('/'); out.resize(k == std::string::npos ? 0 : k); i = next; continue; }
        bool ascii = std::all_of(c, c + n, [](char x) { return x > 0; }); if (n == 10 && out.size() == 8 && !_stricmp(out.c_str(), "/Volumes") && !_strnicmp(c, "SystemRoot", 10)) return YOURSELF;
        out += '/'; out.append(c, n); if (out.size() > 4090) return -E_NOENT;
        bool follow = x.follow & 1 || path.find_first_not_of('/', j) != path.npos; std::string target;
        if (there && (follow || !ascii)) {
            there = look(out, target); if (!there && !ascii) return YOURSELF;           // perhaps written with other code points
            if (follow && !target.empty()) {
                if (++links > 40) return -E_LOOP;
                std::string rest = j < path.size() ? path.substr(j) : ""; out.resize(target[0] == '/' ? 0 : out.rfind('/')); if (target.starts_with("/proc") || target.starts_with("/dev")) return YOURSELF;
                path = target + rest; i = 0; continue;
            }
        }
        i = next;
    }
    if (out.empty()) out = "/";
    memcpy(x.path, out.c_str(), out.size() + 1); return 0;
}

std::string cwd_get() { return cwd; }
int cwd_set(const std::string &p) {
    DWORD at = win_attributes(to_windows(p)); if (at == INVALID_FILE_ATTRIBUTES) return E_NOENT; if (!(at & FILE_ATTRIBUTE_DIRECTORY)) return E_NOTDIR;
    cwd = p; return 0;
}
int umask_set(int m) { int was = umask_; if (m >= 0) umask_ = m; return was; }

// A Unix socket's name is a file with a mark that Windows and WSL use for the same purpose.
constexpr DWORD TAG_SOCKET = 0x80000023;
static bool is_socket(HANDLE h) { alignas(8) u8 b[1024]; DWORD n; return DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, 0, 0, b, sizeof b, &n, 0) && *(DWORD *)b == TAG_SOCKET; }
u64 socket_file(const std::string &given, bool create, int &err) {
    std::string path; if ((err = resolve(given[0] == '/' ? given : cwd + "/" + given, true, path))) return 0;
    std::wstring w = to_windows(path); BY_HANDLE_FILE_INFORMATION i; HANDLE h;
    if (create) {
        h = CreateFileW(w.c_str(), GENERIC_WRITE, 7, 0, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, 0); DWORD tag[2] = {TAG_SOCKET, 0}, n;
        if (h == INVALID_HANDLE_VALUE) { err = errno_of(GetLastError()); return 0; }
        if (!DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, tag, sizeof tag, 0, 0, &n, 0)) { err = errno_of(GetLastError()); CloseHandle(h); DeleteFileW(w.c_str()); return 0; }
    } else if ((h = open_reparse(w)) == INVALID_HANDLE_VALUE) { err = errno_of(GetLastError()); return 0; }
    else if (!is_socket(h)) { CloseHandle(h); err = 111; return 0; }          // ECONNREFUSED
    GetFileInformationByHandle(h, &i); CloseHandle(h); return (u64)i.nFileIndexHigh << 32 | i.nFileIndexLow;
}

// ---- opening ----
static FileP pseudo(File::Kind k, const std::string &path, int flags) { auto f = std::make_shared<File>(); f->kind = k; f->path = path; f->flags = flags; return f; }

FileP open_mac(const std::string &given, int flags, int mode, int &err) {
    err = 0;
    if (given == "/dev/null") return pseudo(File::Null, given, flags);
    if (given == "/dev/zero") return pseudo(File::Zero, given, flags);
    if (given == "/dev/random" || given == "/dev/urandom") return pseudo(File::Random, given, flags);
    if (given.rfind("/proc/self/fd/", 0) == 0 || given.rfind("/dev/fd/", 0) == 0) {
        FileP f = fd_get(atoi(given.c_str() + given.rfind('/') + 1));
        if (!f) { err = E_NOENT; return nullptr; }
        if (f->kind != File::Disk && f->kind != File::Dir) return f;
        return open_mac(f->path, flags, mode, err);
    }
    if (given.compare(0, 5, "/proc") == 0 && (given.size() == 5 || given[5] == '/')) { FileP f = proc_open(given); if (!f) err = E_NOENT; return f; }
    std::string path;
    if ((err = resolve(given, !(flags & O_NOFOLLOW_) && !((flags & O_CREAT_) && (flags & O_EXCL_)), path))) return nullptr;
    if (path.ends_with("/etc/resolv.conf")) return text_file(path, inet_resolv_conf());
    std::wstring w = to_windows(path);
    DWORD attr = win_attributes(w);
    bool exists = attr != INVALID_FILE_ATTRIBUTES, dir = exists && (attr & FILE_ATTRIBUTE_DIRECTORY);
    if (exists && (flags & O_CREAT_) && (flags & O_EXCL_)) { err = E_EXIST; return nullptr; }
    if (exists && (attr & FILE_ATTRIBUTE_REPARSE_POINT) && !(flags & O_PATH_)) { std::string t; HANDLE h = open_reparse(w); bool link = read_link(h, t); CloseHandle(h); if (link) { err = E_LOOP; return nullptr; } }
    if ((flags & O_DIRECTORY_) && exists && !dir) { err = E_NOTDIR; return nullptr; }
    int acc = flags & 3;
    if (dir && acc && !(flags & O_PATH_)) { err = E_ISDIR; return nullptr; }
    DWORD want = flags & O_PATH_ ? FILE_READ_ATTRIBUTES : dir ? FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE :
                 acc == O_WRONLY_ ? GENERIC_WRITE | FILE_READ_ATTRIBUTES : acc == O_RDWR_ ? GENERIC_READ | GENERIC_WRITE : GENERIC_READ;
    DWORD how = flags & O_CREAT_ ? (flags & O_EXCL_ ? CREATE_NEW : flags & O_TRUNC_ ? CREATE_ALWAYS : OPEN_ALWAYS) : flags & O_TRUNC_ && acc ? TRUNCATE_EXISTING : OPEN_EXISTING;
    if (how == CREATE_ALWAYS && exists) how = TRUNCATE_EXISTING;
    HANDLE h = win_open(w, want, how, FILE_FLAG_BACKUP_SEMANTICS | (flags & O_PATH_ ? FILE_FLAG_OPEN_REPARSE_POINT : 0));
    if (h == INVALID_HANDLE_VALUE) { err = errno_of(GetLastError()); return nullptr; }
    auto f = pseudo(dir ? File::Dir : File::Disk, path, flags);
    f->h = h;
    return f;
}

// ---- reading and writing ----
static const char *tty_name = "/dev/console";

FileP memory_object(u64 size) {                         // what memfd_create() and ftruncate() make
    static std::atomic<u32> next; auto f = std::make_shared<File>(); f->kind = File::Mem; f->path = "/memfd:shared"; f->flags = 2; f->id = (u64)my_pid << 32 | 0x80000000 | ++next; f->size = size;
    f->section = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, (DWORD)(size >> 32), (DWORD)size, 0); return f->section ? f : nullptr;
}
FileP memory_file(const char *name) { auto f = std::make_shared<File>(); f->kind = File::Mem; f->path = std::string("/memfd:") + name; f->flags = 2; static std::atomic<u32> next; f->id = (u64)my_pid << 32 | ++next; return f; }      // empty as yet
i64 file_read(File &f, void *buf, u64 n, i64 off) {
    if (n > 0x7ffff000) n = 0x7ffff000;
    DWORD got = 0;
    switch (f.kind) {
    case File::Null: return 0;
    case File::Zero: memset(buf, 0, n); return n;
    case File::Random: BCryptGenRandom(0, (PUCHAR)buf, (ULONG)n, BCRYPT_USE_SYSTEM_PREFERRED_RNG); return n;
    case File::Dir: return -E_ISDIR;
    case File::Event: case File::Timer: case File::Signal: case File::Socket: return io_read(f, buf, n);
    case File::Inet: return inet_read(f, buf, n);
    case File::Mem: {
        std::lock_guard g(f.lock);
        u64 at = off < 0 ? f.count : off;
        if (at >= f.size) return 0;
        n = std::min(n, f.size - at);
        void *v = MapViewOfFile(f.section, FILE_MAP_READ, (DWORD)(at >> 32), (DWORD)at & ~0xffffu, (at & 0xffff) + n); if (!v) return -E_NOMEM;
        memcpy(buf, (char *)v + (at & 0xffff), n); UnmapViewOfFile(v);
        if (off < 0) f.count += n;
        return n;
    }
    case File::Disk: case File::Stream: {
        vm_touch(buf, n);
        OVERLAPPED o = {}; o.Offset = (DWORD)off; o.OffsetHigh = (DWORD)(off >> 32);
        LARGE_INTEGER keep, zero = {};
        bool seek = off >= 0 && f.kind == File::Disk;
        if (seek) SetFilePointerEx(f.h, zero, &keep, FILE_CURRENT);     // a positioned read also moves the handle's position
        BOOL ok = ReadFile(f.h, buf, (DWORD)n, &got, seek ? &o : 0);
        DWORD e = GetLastError();
        if (seek) SetFilePointerEx(f.h, keep, 0, FILE_BEGIN);
        if (!ok) return e == ERROR_HANDLE_EOF || e == ERROR_BROKEN_PIPE ? 0 : -errno_of(e);
        return got;
    }
    }
    return -E_INVAL;
}

static i64 file_write(File &f, const void *buf, u64 n, i64 off) {
    if (n > 0x7ffff000) n = 0x7ffff000;
    DWORD put = 0;
    switch (f.kind) {
    case File::Null: case File::Zero: case File::Random: return n;
    case File::Event: case File::Socket: return io_write(f, buf, n);
    case File::Inet: return inet_write(f, buf, n);
    case File::Mem: {
        std::lock_guard g(f.lock);
        u64 at = off < 0 ? f.count : off;
        if (at + n > f.size) return -E_INVAL;
        void *v = MapViewOfFile(f.section, FILE_MAP_WRITE, (DWORD)(at >> 32), (DWORD)at & ~0xffffu, (at & 0xffff) + n); if (!v) return -E_NOMEM;
        memcpy((char *)v + (at & 0xffff), buf, n); UnmapViewOfFile(v);
        if (off < 0) f.count += n;
        return n;
    }
    case File::Disk: case File::Stream: {
        vm_touch(buf, n);
        OVERLAPPED o = {}; o.Offset = (DWORD)off; o.OffsetHigh = (DWORD)(off >> 32);
        if (off < 0 && (f.flags & O_APPEND_)) { o.Offset = o.OffsetHigh = 0xffffffff; }
        LARGE_INTEGER keep, zero = {};
        bool seek = f.kind == File::Disk && off >= 0, app = f.kind == File::Disk && off < 0 && (f.flags & O_APPEND_);
        if (seek) SetFilePointerEx(f.h, zero, &keep, FILE_CURRENT);
        BOOL ok = WriteFile(f.h, buf, (DWORD)n, &put, seek || app ? &o : 0);
        DWORD e = GetLastError();
        if (seek) SetFilePointerEx(f.h, keep, 0, FILE_BEGIN);
        return ok ? (i64)put : -errno_of(e);
    }
    }
    return -E_BADF;
}

// ---- stat ----
struct LinuxStat { u64 dev, ino, nlink; u32 mode, uid, gid, pad; u64 rdev; i64 size, blksize, blocks; i64 atime, atime_ns, mtime, mtime_ns, ctime, ctime_ns; i64 unused[3]; };
static_assert(sizeof(LinuxStat) == 144);

static void unix_time(FILETIME ft, i64 &s, i64 &ns) {
    i64 t = ((i64)ft.dwHighDateTime << 32 | ft.dwLowDateTime) - 116444736000000000; if (t < 0) t = 0;
    s = t / 10000000; ns = t % 10000000 * 100;
}
static int stat_handle(HANDLE h, LinuxStat *s) {
    BY_HANDLE_FILE_INFORMATION i;
    if (!GetFileInformationByHandle(h, &i)) return errno_of(GetLastError());
    memset(s, 0, sizeof *s);
    s->dev = i.dwVolumeSerialNumber; s->ino = (u64)i.nFileIndexHigh << 32 | i.nFileIndexLow; s->nlink = i.nNumberOfLinks;
    s->size = (i64)i.nFileSizeHigh << 32 | i.nFileSizeLow;
    std::string t;
    if ((i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && read_link(h, t)) { s->mode = 0120777; s->size = t.size(); }
    else if ((i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && is_socket(h)) s->mode = 0140755;
    else if (i.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) { s->mode = 040755; s->nlink = 2; s->size = 4096; }
    else s->mode = 0100000 | (i.dwFileAttributes & FILE_ATTRIBUTE_READONLY ? 0555 : 0755);
    s->uid = 501; s->gid = 20; s->blksize = 4096; s->blocks = (s->size + 511) / 512;
    unix_time(i.ftLastAccessTime, s->atime, s->atime_ns);
    unix_time(i.ftLastWriteTime, s->mtime, s->mtime_ns);
    s->ctime = s->mtime; s->ctime_ns = s->mtime_ns;
    return 0;
}
// After the state of a file Darling asks for a Mac flag of it, which hardly any file has. The server says so with the state: a request less, or two.
static thread_local struct { std::wstring file; bool bare; u32 changes; u64 when; } just_seen; static std::atomic<u32> attribute_changes{0};
static void folder_bare(const std::wstring &w, u32 changes);
static bool ask_info(const std::wstring &w, FileInfo &i) { u64 o[4] = {}; u32 changes = attribute_changes; if (!asked(broker(F_INFO, w, 0, 0, 0, (u64)&i, o))) return false; folder_known(w, i.attributes); just_seen.bare = o[1]; if (o[1] && i.attributes & FILE_ATTRIBUTE_DIRECTORY) folder_bare(w, changes); if (o[1]) just_seen.file = w, just_seen.changes = changes, just_seen.when = clock_ns(1); return true; }
// When a new site is opened, WebKit looks at every file of its cache and through the folders of every site that ever kept something: thousands of names one after the other, and a request for each would take
// most of a second. A folder's list has nearly all that is asked. So it is read when a second thing in it is asked for, or kept when WebKit reads it itself, and answers for a moment, until this process
// (nobody else writes there) makes, moves, removes or stamps something. What a list does not tell: how many links a file has, which matters for the blobs, and how large a file is that is being written.
struct Listed { bool read = false; u64 when = 0; std::unordered_map<std::wstring, FileInfo> files; };
static struct { std::mutex lock; u32 changes = 0, attributes = 0; std::unordered_map<std::wstring, Listed> of; std::unordered_set<std::wstring> bare, big; } lists;      // bare: folders without attributes, until this process gives something one; big: read once and never again, as each change would make it be read anew
static int listable(const std::wstring &folder) {       // 1: records of the cache, 2: what sites have stored
    if (box_kind != BOX_NETWORK) return 0; if (size_t in = folder.find(L"\\WebKitCache\\"); in != folder.npos) return folder.find(L"\\Records", in) != folder.npos;
    for (const wchar_t *t : {L"\\WebsiteData", L"\\WebKit\\CacheStorage", L"\\Databases\\___IndexedDB"}) if (folder.find(t) != folder.npos) return 2; return 0;
}
static Listed *list_of(const std::wstring &folder) {     // with the lock
    u64 now = clock_ns(1); if (lists.changes != folder_changes || lists.of.size() > 8192) lists.of.clear(), lists.changes = folder_changes;
    auto l = lists.of.find(folder); if (l == lists.of.end()) return nullptr; if (now - l->second.when > 500000000) { lists.of.erase(l); return nullptr; } return &l->second;
}
static void list_add(Listed &l, FILE_ID_BOTH_DIR_INFO *e, u32 volume) {
    FileInfo x = {(u64)e->FileId.QuadPart, 0, {(DWORD)e->LastAccessTime.LowPart, (DWORD)e->LastAccessTime.HighPart}, {(DWORD)e->LastWriteTime.LowPart, (DWORD)e->LastWriteTime.HighPart}, 0, 0, (u64)e->EndOfFile.QuadPart, e->FileAttributes, 0, 1}; x.volume = volume; l.files[std::wstring(e->FileName, e->FileNameLength / 2)] = x;
}
static u32 volume_of(HANDLE h) { BY_HANDLE_FILE_INFORMATION f = {}; GetFileInformationByHandle(h, &f); return f.dwVolumeSerialNumber; }
static void list_keep(const std::wstring &folder, Listed &&l, u32 changes) { std::lock_guard g(lists.lock); list_of(folder); if (changes == lists.changes) l.read = true, lists.of[folder] = std::move(l); }     // `changes`: from before it was read
static bool listed_full(const std::wstring &w) { if (listable(w) != 2) return false; std::lock_guard g(lists.lock); auto *l = list_of(w); return l && l->read && l->files.size() > 2; }      // . and ..
static bool bare_there() {                              // with the lock
    if (lists.attributes != attribute_changes || lists.bare.size() > 65536) lists.bare.clear(), lists.attributes = attribute_changes; return true; }
static void folder_bare(const std::wstring &w, u32 changes) { if (listable(w) != 2) return; std::lock_guard g(lists.lock); if (bare_there() && changes == lists.attributes) lists.bare.insert(w); }
static int from_list(const std::wstring &w, FileInfo &i) {
    size_t cut = w.rfind(L'\\'); if (box_kind != BOX_NETWORK || cut == w.npos || w.find(L':', 7) != w.npos) return ASK; std::wstring folder = w.substr(0, cut), name = w.substr(cut + 1); int kind = listable(folder); if (!kind) return ASK;
    std::lock_guard g(lists.lock); if (lists.big.contains(folder)) return ASK; Listed *l = list_of(folder); if (!l) { l = &lists.of[folder]; l->when = clock_ns(1); if (kind != 2 || name != L"origin") return ASK; }      // only for who asks for a second one there, which is certain for this name
    if (!l->read) {
        u64 o[4]; Listed n; n.when = clock_ns(1); if (broker(F_OPEN, folder, FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0, o)) return ASK; HANDLE h = (HANDLE)o[0]; u32 volume = volume_of(h);
        std::vector<u64> b(8192); FILE_INFO_BY_HANDLE_CLASS c = FileIdBothDirectoryRestartInfo;
        for (; GetFileInformationByHandleEx(h, c, b.data(), (DWORD)b.size() * 8); c = FileIdBothDirectoryInfo) for (auto *e = (FILE_ID_BOTH_DIR_INFO *)b.data();; e = (FILE_ID_BOTH_DIR_INFO *)((u8 *)e + e->NextEntryOffset)) { list_add(n, e, volume); if (!e->NextEntryOffset) break; }
        bool all = GetLastError() == ERROR_NO_MORE_FILES; CloseHandle(h); if (!all || lists.changes != folder_changes) return ASK; if (kind == 2 && n.files.size() > 500) { if (lists.big.size() < 4096) lists.big.insert(folder); lists.of.erase(folder); return ASK; } n.read = true; *l = std::move(n);
    }
    auto f = l->files.find(name); if (f == l->files.end()) return MISSING; i = f->second; if (i.attributes & FILE_ATTRIBUTE_REPARSE_POINT) return ASK;
    if (i.attributes & FILE_ATTRIBUTE_DIRECTORY) { if (kind != 2) return ASK; if (!bare_there() || !lists.bare.contains(w)) return NAMED; } else if (kind == 2 ? name != L"origin" && name != L"salt" : name.ends_with(L"-blob")) return NAMED;     // these two are written once
    just_seen.bare = true; just_seen.file = w; just_seen.changes = attribute_changes; just_seen.when = clock_ns(1); return THERE;      // (WebKit gives them no attributes)
}
// The same with one call to Windows instead of four; false for links and where Windows is too old for it.
static bool stat_name(const std::wstring &w, LinuxStat *s, int &error) {
    FileInfo i;
    static auto get = (BOOL (WINAPI *)(const wchar_t *, int, void *, u32))GetProcAddress(GetModuleHandleW(L"kernelbase.dll"), "GetFileInformationByName");
    if (!get && !boxed) return false;
    int listed = boxed ? from_list(w, i) : ASK; if (listed == MISSING) { error = E_NOENT; return true; }
    if (KnownFile *k = boxed ? known(w) : nullptr; k && k->whole) { if (k->error) { error = E_NOENT; return true; } i = k->i; }
    else if (!(boxed ? listed == THERE || ask_info(w, i) : get(w.c_str(), 3, &i, sizeof i))) { DWORD e = GetLastError(); if (e != ERROR_FILE_NOT_FOUND && e != ERROR_PATH_NOT_FOUND) return false; error = E_NOENT; return true; }
    if (i.attributes & FILE_ATTRIBUTE_REPARSE_POINT) return false;
    bool dir = i.attributes & FILE_ATTRIBUTE_DIRECTORY; memset(s, 0, sizeof *s); s->dev = (u32)i.volume; s->ino = i.id; s->nlink = dir ? 2 : i.links; s->size = dir ? 4096 : i.size;
    s->mode = dir ? 040755 : 0100000 | (i.attributes & FILE_ATTRIBUTE_READONLY ? 0555 : 0755); s->uid = 501; s->gid = 20; s->blksize = 4096; s->blocks = (s->size + 511) / 512;
    unix_time(i.read, s->atime, s->atime_ns); unix_time(i.written, s->mtime, s->mtime_ns); s->ctime = s->mtime; s->ctime_ns = s->mtime_ns; error = 0; return true;
}
static int stat_file(File &f, LinuxStat *s) {
    if (f.kind == File::Disk || f.kind == File::Dir && f.h != INVALID_HANDLE_VALUE) return stat_handle(f.h, s);
    memset(s, 0, sizeof *s);
    s->dev = 5; s->ino = (u64)&f >> 4; s->nlink = 1; s->uid = 501; s->gid = 20; s->blksize = 4096;
    s->mode = 020666; s->rdev = 0x103;
    if (f.kind == File::Dir) s->mode = 040555, s->rdev = 0;
    if (f.kind == File::Mem) { s->mode = 0100600; s->size = f.size; if (f.id) s->ino = f.id; }
    if (f.kind == File::Event || f.kind == File::Epoll) s->mode = 0600;
    if (f.kind == File::Rpc || f.kind == File::Socket || f.kind == File::Inet) s->mode = 0140777;
    if (f.kind == File::Stream) {
        DWORD t = GetFileType(f.h);
        if (t == FILE_TYPE_DISK) return stat_handle(f.h, s);
        s->mode = t == FILE_TYPE_CHAR ? 020620 : 010600;
    }
    return 0;
}
static int stat_path(int dirfd, const char *p, int flags, LinuxStat *s) {
    if (p && !*p && (flags & 0x1000)) { FileP f = fd_get(dirfd); return f ? stat_file(*f, s) : E_BADF; }
    std::string abs, path; int e;
    if ((e = at_path(dirfd, p, abs))) return e;
    if (abs.rfind("/dev/", 0) == 0 || abs.rfind("/proc/", 0) == 0) { FileP f = open_mac(abs, O_PATH_, 0, e); return f ? stat_file(*f, s) : e; }
    if ((e = resolve(abs, !(flags & 0x100), path))) return e;
    if (path.ends_with("/etc/resolv.conf")) { FileP f = open_mac(path, 0, 0, e); return f ? stat_file(*f, s) : e; }
    std::wstring w = to_windows(path); if (stat_name(w, s, e)) return e;
    HANDLE h = open_reparse(w);
    if (h == INVALID_HANDLE_VALUE) return errno_of(GetLastError());
    e = stat_handle(h, s); CloseHandle(h);
    return e;
}

static void list_dir(File &f) {
    alignas(8) u8 buf[65536];
    f.entries.clear(); f.entry = 0; std::wstring w = boxed ? to_windows(f.path) : L""; bool keep = boxed && listable(w) == 2; Listed l; u32 changes = folder_changes, volume = keep ? volume_of(f.h) : 0; l.when = clock_ns(1);
    FILE_INFO_BY_HANDLE_CLASS c = FileIdBothDirectoryRestartInfo;
    while (GetFileInformationByHandleEx(f.h, c, buf, sizeof buf)) {
        c = FileIdBothDirectoryInfo;
        for (auto *e = (FILE_ID_BOTH_DIR_INFO *)buf;; e = (FILE_ID_BOTH_DIR_INFO *)((u8 *)e + e->NextEntryOffset)) {
            bool link = (e->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && (e->EaSize == IO_REPARSE_TAG_LX_SYMLINK || e->EaSize == IO_REPARSE_TAG_SYMLINK);
            f.entries.push_back({name_from_wide(e->FileName, e->FileNameLength / 2), {(u64)e->FileId.QuadPart, (u8)(link ? 10 : e->FileAttributes & FILE_ATTRIBUTE_DIRECTORY ? 4 : 8)}}); if (keep) list_add(l, e, volume);
            if (!e->NextEntryOffset) break;
        }
    }
    if (keep && GetLastError() == ERROR_NO_MORE_FILES) list_keep(w, std::move(l), changes);
}

struct IoVec { void *p; u64 n; };

FileP std_file(DWORD which) {
    auto f = pseudo(File::Stream, tty_name, which == STD_INPUT_HANDLE ? 0 : 1);
    f->h = GetStdHandle(which); f->borrowed = true;
    if (!f->h || f->h == INVALID_HANDLE_VALUE) f = pseudo(File::Null, "/dev/null", 2);
    return f;
}
void files_init(bool top) {
    SetConsoleOutputCP(CP_UTF8);
    // macOS finds the time zone through this link. Windows' own ICU knows the usual name of its time zone.
    if (HMODULE icu = LoadLibraryExW(L"icu.dll", 0, LOAD_LIBRARY_SEARCH_SYSTEM32)) {
        wchar_t zone[128]; int error = 0; auto get = (int (*)(wchar_t *, int, int *))GetProcAddress(icu, "ucal_getDefaultTimeZone");
        int n = get ? get(zone, 128, &error) : 0; if (n > 0 && error <= 0) made_up_links["/private/etc/localtime"] = "/usr/share/zoneinfo/" + wide_to_utf8(std::wstring(zone, n));
    }
    if (top) for (DWORD h : {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE}) fd_put(std_file(h), false);
}

static i64 remove_path(const std::string &path, bool dir) {
    std::wstring w = to_windows(path);
    DWORD attr = win_attributes(w);
    if (attr == INVALID_FILE_ATTRIBUTES) return -E_NOENT;
    bool is_dir = (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
    if (dir && !is_dir) return -E_NOTDIR;
    if (!dir && is_dir) return -E_PERM;
    if (attr & FILE_ATTRIBUTE_READONLY) win_set_attributes(w, attr & ~FILE_ATTRIBUTE_READONLY);
    if (!win_remove(w, dir)) return -errno_of(GetLastError());
    if (attr & FILE_ATTRIBUTE_REPARSE_POINT) cache_forget();
    return 0;
}

// ---- extended attributes ----
static const wchar_t STREAM[] = L"cider.";                   // before their names, to tell them from the streams of Windows
static std::wstring stream_of(const std::wstring &file, const char *name) {
    std::wstring w = file + L":" + STREAM; char hex[4];
    for (const u8 *c = (const u8 *)name; *c; c++) if (*c < 32 || *c > 126 || strchr("%:/\\*?\"<>|", *c)) { snprintf(hex, 4, "%%%02X", *c); for (char *h = hex; *h; h++) w += *h; } else w += *c;
    return w;
}
static HANDLE stream_open(const std::wstring &w, DWORD access, DWORD how) { return win_open(w, access, how, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT); }
static i64 stream_error(const std::wstring &file) {          // no file, or only no such attribute
    DWORD e = GetLastError(); if (e != ERROR_FILE_NOT_FOUND) return -errno_of(e);
    return win_attributes(file) == INVALID_FILE_ATTRIBUTES ? -E_NOENT : -E_NODATA;
}
static void stream_quietly(HANDLE h) { FILETIME keep = {0xffffffff, 0xffffffff}; SetFileTime(h, 0, 0, &keep); }     // the file's own time stays
static i64 attribute_set(const std::wstring &file, const char *name, const void *p, u64 n, int flags) {
    attribute_changes++;
    if (win_attributes(file) == INVALID_FILE_ATTRIBUTES) return -E_NOENT;     // else Windows makes the file
    HANDLE h = stream_open(stream_of(file, name), GENERIC_WRITE | FILE_WRITE_ATTRIBUTES, flags & 1 ? CREATE_NEW : flags & 2 ? OPEN_EXISTING : OPEN_ALWAYS);
    if (h == INVALID_HANDLE_VALUE) return flags & 1 && GetLastError() == ERROR_FILE_EXISTS ? -E_EXIST : stream_error(file);
    stream_quietly(h); vm_touch(p, n); DWORD done; i64 r = WriteFile(h, p, (DWORD)n, &done, 0) && SetEndOfFile(h) ? 0 : -errno_of(GetLastError()); CloseHandle(h);
    if (!r && !strcmp(name, "user.com.apple.quarantine"))        // the Mac's mark for "from the internet": Windows has its own, and warns before such a program is started
        if (h = stream_open(file + L":Zone.Identifier", GENERIC_WRITE | FILE_WRITE_ATTRIBUTES, CREATE_ALWAYS); h != INVALID_HANDLE_VALUE) { static const char zone[] = "[ZoneTransfer]\r\nZoneId=3\r\n"; stream_quietly(h); WriteFile(h, zone, sizeof zone - 1, &done, 0); CloseHandle(h); }
    return r;
}
static i64 attribute_get(const std::wstring &file, const char *name, void *p, u64 n) {
    if (auto *k = known(file); k && k->bare) return -E_NODATA; if (boxed && just_seen.bare && clock_ns(1) - just_seen.when < 2000000 && just_seen.changes == attribute_changes && just_seen.file == file) return -E_NODATA;
    HANDLE h = stream_open(stream_of(file, name), GENERIC_READ, OPEN_EXISTING); if (h == INVALID_HANDLE_VALUE) return stream_error(file);
    LARGE_INTEGER size{}; GetFileSizeEx(h, &size); DWORD done = 0; i64 r = size.QuadPart;
    if (n && (u64)r > n) r = -E_RANGE; else if (n && (vm_touch(p, r), !ReadFile(h, p, (DWORD)r, &done, 0))) r = -errno_of(GetLastError());
    CloseHandle(h); return r;
}
static i64 attribute_list(const std::wstring &file, char *p, u64 n) {
    if (auto *k = known(file); k && k->bare) return 0;
    HANDLE h = win_open(file, FILE_READ_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT); if (h == INVALID_HANDLE_VALUE) return -errno_of(GetLastError());
    std::string all; size_t skip = 1 + wcslen(STREAM); std::vector<u64> room(512); bool ok;
    while (!(ok = GetFileInformationByHandleEx(h, FileStreamInfo, room.data(), (DWORD)room.size() * 8)) && GetLastError() == ERROR_MORE_DATA && room.size() < 1 << 20) room.resize(room.size() * 4);
    CloseHandle(h);
    for (auto *s = (FILE_STREAM_INFO *)room.data(); ok; s = (FILE_STREAM_INFO *)((u8 *)s + s->NextEntryOffset)) {
        std::wstring name(s->StreamName, s->StreamNameLength / 2);
        if (name.size() > skip && !name.compare(1, skip - 1, STREAM)) { for (size_t i = skip; i < name.size() && name[i] != ':'; i++) if (name[i] == '%') { all += (char)wcstoul(name.substr(i + 1, 2).c_str(), 0, 16); i += 2; } else all += (char)name[i]; all += '\0'; }
        if (!s->NextEntryOffset) break;
    }
    if (n && all.size() > n) return -E_RANGE;
    if (n) memcpy(p, all.data(), all.size());
    return all.size();
}
static i64 attribute_remove(const std::wstring &file, const char *name) {
    if (boxed) return win_remove(stream_of(file, name), false) ? 0 : stream_error(file);
    HANDLE h = stream_open(stream_of(file, name), DELETE | FILE_WRITE_ATTRIBUTES, OPEN_EXISTING); if (h == INVALID_HANDLE_VALUE) return stream_error(file);
    stream_quietly(h); FILE_DISPOSITION_INFO gone = {TRUE}; i64 r = SetFileInformationByHandle(h, FileDispositionInfo, &gone, sizeof gone) ? 0 : -errno_of(GetLastError()); CloseHandle(h); return r;
}

bool files_syscall(Thread *, u32 nr, const u64 *a, i64 &ret) {
    // The calls whose first argument is a descriptor
    auto on_fd = [&](auto fn) { FileP f = fd_get((int)a[0]); ret = f ? fn(*f) : -E_BADF; return true; };
    auto on_path = [&](int dirfd, u64 p, bool follow, auto fn) {
        std::string abs, path; int e = at_path(dirfd, (const char *)p, abs);
        if (!e) e = resolve(abs, follow, path);
        ret = e ? -e : fn(path); return true;
    };
    auto open_at = [&](int dirfd, u64 p, int flags, int mode) {
        std::string abs; int e = at_path(dirfd, (const char *)p, abs);
        FileP f; if (!e) f = open_mac(abs, flags, mode, e);
        ret = f ? fd_put(f, flags & O_CLOEXEC_) : -e; return true;
    };
    auto vec = [&](bool write, i64 off) {
        return on_fd([&](File &f) -> i64 {
            i64 total = 0;
            for (u64 i = 0; i < a[2]; i++) {
                IoVec v = ((IoVec *)a[1])[i]; if (!v.n) continue;
                i64 n = write ? file_write(f, v.p, v.n, off < 0 ? off : off + total) : file_read(f, v.p, v.n, off < 0 ? off : off + total);
                if (n < 0) return total ? total : n;
                total += n; if ((u64)n < v.n) break;
            }
            return total;
        });
    };
    switch (nr) {
    case 0: return on_fd([&](File &f) { return file_read(f, (void *)a[1], a[2], -1); });
    case 1: return on_fd([&](File &f) { return file_write(f, (void *)a[1], a[2], -1); });
    case 17: return on_fd([&](File &f) { return file_read(f, (void *)a[1], a[2], a[3]); });
    case 18: return on_fd([&](File &f) { return file_write(f, (void *)a[1], a[2], a[3]); });
    case 19: return vec(false, -1);
    case 20: return vec(true, -1);
    case 295: return vec(false, a[3]);
    case 296: return vec(true, a[3]);
    case 2: return open_at(AT_FDCWD_, a[0], (int)a[1], (int)a[2]);
    case 257: return open_at((int)a[0], a[1], (int)a[2], (int)a[3]);
    case 437: { u64 *how = (u64 *)a[2]; return open_at((int)a[0], a[1], (int)how[0], (int)how[1]); }   // openat2
    case 3: ret = fd_close((int)a[0]); return true;
    case 4: ret = -stat_path(AT_FDCWD_, (char *)a[0], 0, (LinuxStat *)a[1]); return true;
    case 6: ret = -stat_path(AT_FDCWD_, (char *)a[0], 0x100, (LinuxStat *)a[1]); return true;
    case 332: {                                         // statx
        LinuxStat s; ret = -stat_path((int)a[0], (char *)a[1], (int)a[2], &s); if (ret) return true;
        u8 *o = (u8 *)a[4]; memset(o, 0, 256);
        *(u32 *)o = 0xfff; *(u32 *)(o + 4) = (u32)s.blksize; *(u32 *)(o + 16) = (u32)s.nlink; *(u32 *)(o + 20) = s.uid; *(u32 *)(o + 24) = s.gid; *(u16 *)(o + 28) = (u16)s.mode;
        *(u64 *)(o + 32) = s.ino; *(i64 *)(o + 40) = s.size; *(i64 *)(o + 48) = s.blocks;
        i64 times[4][2] = {{s.atime, s.atime_ns}, {s.ctime, s.ctime_ns}, {s.ctime, s.ctime_ns}, {s.mtime, s.mtime_ns}};     // access, birth, change, modification
        for (int i = 0; i < 4; i++) { *(i64 *)(o + 64 + i * 16) = times[i][0]; *(u32 *)(o + 72 + i * 16) = (u32)times[i][1]; }
        *(u32 *)(o + 136) = (u32)(s.dev >> 8); *(u32 *)(o + 140) = (u32)(s.dev & 255); return true;
    }
    case 262: ret = -stat_path((int)a[0], (char *)a[1], (int)a[3], (LinuxStat *)a[2]); return true;
    case 5: return on_fd([&](File &f) { return -stat_file(f, (LinuxStat *)a[1]); });
    case 8: return on_fd([&](File &f) -> i64 {          // lseek
        if (f.kind == File::Dir) { if (a[1] == 0 && a[2] == 0) { f.entries.clear(); f.entry = 0; return 0; } if (a[2] == 1) return f.entry; f.entry = std::min<size_t>(a[1], f.entries.size()); return f.entry; }
        if (f.kind == File::Mem) { f.count = a[2] == 0 ? a[1] : a[2] == 1 ? f.count + a[1] : f.size + a[1]; return f.count; }
        if (f.kind != File::Disk) return f.kind == File::Null ? 0 : -E_SPIPE;
        if (a[2] > 2) return -E_INVAL;
        LARGE_INTEGER d, r; d.QuadPart = a[1];
        return SetFilePointerEx(f.h, d, &r, (DWORD)a[2]) ? r.QuadPart : -E_INVAL;
    });
    case 21: case 269: case 439: {                      // access, faccessat, faccessat2
        LinuxStat s; int e = nr == 21 ? stat_path(AT_FDCWD_, (char *)a[0], 0, &s) : stat_path((int)a[0], (char *)a[1], nr == 439 ? (int)a[3] : 0, &s);
        ret = -e; return true;
    }
    case 32: { FileP f = fd_get((int)a[0]); ret = f ? fd_put(f, false) : -E_BADF; return true; }
    case 33: case 292: {                                // dup2, dup3
        FileP f = fd_get((int)a[0]);
        if (!f) { ret = -E_BADF; return true; }
        if (a[0] != a[1]) fd_place((int)a[1], f, nr == 292 && (a[2] & O_CLOEXEC_));
        ret = a[1]; return true;
    }
    case 72: {                                          // fcntl
        int fd = (int)a[0]; FileP f = fd_get(fd);
        if (!f) { ret = -E_BADF; return true; }
        switch (a[1]) {
        case 0: ret = fd_put(f, false, (int)a[2]); break;
        case 1030: ret = fd_put(f, true, (int)a[2]); break;
        case 1: { std::lock_guard g(fd_lock); ret = fds[fd].cloexec; break; }
        case 2: { std::lock_guard g(fd_lock); fds[fd].cloexec = a[2] & 1; ret = 0; break; }
        case 3: ret = f->flags & ~O_CLOEXEC_; break;
        case 4: f->flags = (f->flags & ~(O_APPEND_ | O_NONBLOCK_)) | ((int)a[2] & (O_APPEND_ | O_NONBLOCK_)); ret = 0; break;
        case 5: case 36: *(u16 *)a[2] = 2; ret = 0; break;              // F_GETLK: nobody else holds a lock
        case 6: case 7: case 37: case 38: ret = 0; break;               // record locks between processes: later
        default: ret = -E_INVAL;
        }
        return true;
    }
    case 73: ret = 0; return true;                      // flock: later, with several processes
    case 74: case 75: return on_fd([&](File &f) -> i64 { if (f.kind == File::Disk) FlushFileBuffers(f.h); return 0; });
    case 76: case 77: {                                 // truncate, ftruncate
        FileP f; int e = 0;
        if (nr == 77) { f = fd_get((int)a[0]); e = E_BADF; }
        else { std::string abs; if (!(e = at_path(AT_FDCWD_, (char *)a[0], abs))) f = open_mac(abs, 2, 0, e); }
        if (!f) { ret = -e; return true; }
        if (f->kind == File::Mem) {
            HANDLE s = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, (DWORD)(page_up(a[1]) >> 32), (DWORD)page_up(a[1]), 0);
            if (!s) { ret = -E_NOMEM; return true; }
            if (f->section) {
                void *x = MapViewOfFile(f->section, FILE_MAP_READ, 0, 0, 0), *y = MapViewOfFile(s, FILE_MAP_WRITE, 0, 0, 0);
                if (x && y) memcpy(y, x, std::min(f->size, a[1]));
                if (x) UnmapViewOfFile(x); if (y) UnmapViewOfFile(y);
                CloseHandle(f->section);
            }
            f->section = s; f->size = a[1]; ret = 0; return true;
        }
        FILE_END_OF_FILE_INFO i; i.EndOfFile.QuadPart = a[1];
        ret = SetFileInformationByHandle(f->h, FileEndOfFileInfo, &i, sizeof i) ? 0 : -errno_of(GetLastError());
        return true;
    }
    case 217: return on_fd([&](File &f) -> i64 {        // getdents64
        if (f.kind != File::Dir) return -E_NOTDIR;
        if (f.entries.empty()) list_dir(f);
        u8 *p = (u8 *)a[1], *end = p + a[2];
        for (; f.entry < f.entries.size(); f.entry++) {
            auto &e = f.entries[f.entry];
            size_t len = (19 + e.first.size() + 1 + 7) & ~7ull;
            if (p + len > end) break;
            *(u64 *)p = e.second.first ? e.second.first : 1; *(u64 *)(p + 8) = f.entry + 1; *(u16 *)(p + 16) = (u16)len; p[18] = e.second.second;
            memcpy(p + 19, e.first.c_str(), e.first.size() + 1);
            p += len;
        }
        i64 n = p - (u8 *)a[1];
        return n || f.entry >= f.entries.size() ? n : -E_INVAL;
    });
    case 79: { if (a[1] < cwd.size() + 1) { ret = -E_RANGE; return true; } memcpy((void *)a[0], cwd.c_str(), cwd.size() + 1); ret = cwd.size() + 1; return true; }
    case 80: return on_path(AT_FDCWD_, a[0], true, [&](const std::string &p) -> i64 {
        return -cwd_set(p); });
    case 81: return on_fd([&](File &f) -> i64 { if (f.kind != File::Dir) return -E_NOTDIR; cwd = f.path; return 0; });
    case 82: case 264: case 316: {                      // rename, renameat, renameat2
        bool at = nr != 82; std::string x, y, from, to;
        int e = at_path(at ? (int)a[0] : AT_FDCWD_, (char *)a[at ? 1 : 0], x); if (!e) e = resolve(x, false, from);
        if (!e) e = at_path(at ? (int)a[2] : AT_FDCWD_, (char *)a[at ? 3 : 1], y); if (!e) e = resolve(y, false, to);
        if (e) { ret = -e; return true; }
        bool excl = nr == 316 && (a[4] & 1);
        std::wstring a = to_windows(from), b = to_windows(to); DWORD plain = 0; for (auto *w : {&a, &b}) if (DWORD x = win_attributes(*w); x != INVALID_FILE_ATTRIBUTES) plain |= x;
        ret = win_move(a, b, !excl) ? 0 : -errno_of(GetLastError());
        if (plain & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) cache_forget(); return true;
    }
    case 83: case 258: return on_path(nr == 83 ? AT_FDCWD_ : (int)a[0], a[nr == 83 ? 0 : 1], false, [&](const std::string &p) -> i64 {
        if (p.starts_with("/Users/")) for (u8 c : p) if (c < 32 || c > 126) { fprintf(stderr, "cider: process %d %s makes the folder %s\n", my_pid, exe_path.c_str(), p.c_str()); if (where_from) where_from(); break; }
        return win_folder(to_windows(p)) ? 0 : -errno_of(GetLastError()); });
    case 84: return on_path(AT_FDCWD_, a[0], false, [&](const std::string &p) { return remove_path(p, true); });
    case 87: return on_path(AT_FDCWD_, a[0], false, [&](const std::string &p) { return remove_path(p, false); });
    case 263: return on_path((int)a[0], a[1], false, [&](const std::string &p) { return remove_path(p, a[2] & 0x200); });
    case 86: case 265: {                                // link, linkat
        bool at = nr == 265; std::string x, y, from, to;
        int e = at_path(at ? (int)a[0] : AT_FDCWD_, (char *)a[at ? 1 : 0], x); if (!e) e = resolve(x, at && (a[4] & 0x400), from);
        if (!e) e = at_path(at ? (int)a[2] : AT_FDCWD_, (char *)a[at ? 3 : 1], y); if (!e) e = resolve(y, false, to);
        ret = e ? -e : win_hard_link(to_windows(to), to_windows(from)) ? 0 : -errno_of(GetLastError()); return true;
    }
    case 88: case 266: { const char *target = (char *)a[0]; return on_path(nr == 88 ? AT_FDCWD_ : (int)a[1], a[nr == 88 ? 1 : 2], false, [&](const std::string &p) -> i64 {
        i64 r = make_link(to_windows(p), target) ? 0 : -errno_of(GetLastError()); cache_forget(); return r; }); }
    case 89: case 267: {                                // readlink, readlinkat
        int at = nr == 89 ? 0 : 1; std::string abs, path, t;
        if (at && !*(char *)a[1]) { FileP f = fd_get((int)a[0]); if (!f || !read_link(f->h, t)) { ret = -E_INVAL; return true; } }
        else {
            int e = at_path(at ? (int)a[0] : AT_FDCWD_, (char *)a[at], abs);
            if (abs == "/proc/self/exe") t = exe_path;
            else if (abs == "/proc/self/cwd") t = cwd;
            else if (abs.rfind("/proc/", 0) == 0 && abs.ends_with("/exe")) { t = proc_exe(atoi(abs.c_str() + 6)); if (t.empty()) { ret = -E_NOENT; return true; } }
            else if (abs.rfind("/proc/self/fd/", 0) == 0) { FileP f = fd_get(atoi(abs.c_str() + 14)); if (!f) { ret = -E_NOENT; return true; } t = f->path; }
            else {
                if (!e) e = resolve(abs, false, path);
                if (auto m = made_up_links.find(path); !e && m != made_up_links.end()) { ret = std::min<u64>(m->second.size(), a[at + 2]); memcpy((void *)a[at + 1], m->second.data(), ret); return true; }
                HANDLE h = e ? INVALID_HANDLE_VALUE : open_reparse(to_windows(path));
                if (!e && h == INVALID_HANDLE_VALUE) e = errno_of(GetLastError());
                if (!e && !read_link(h, t)) e = E_INVAL;
                if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
                if (e) { ret = -e; return true; }
            }
        }
        ret = std::min<u64>(t.size(), a[at + 2]); memcpy((void *)a[at + 1], t.data(), ret); return true;
    }
    case 90: case 268: return on_path(nr == 90 ? AT_FDCWD_ : (int)a[0], a[nr == 90 ? 0 : 1], true, [&](const std::string &p) -> i64 {     // chmod: only "read only" exists here
        std::wstring w = to_windows(p); DWORD at = win_attributes(w); if (at == INVALID_FILE_ATTRIBUTES) return -E_NOENT;
        if (!(at & FILE_ATTRIBUTE_DIRECTORY)) win_set_attributes(w, a[nr == 90 ? 1 : 2] & 0200 ? at & ~FILE_ATTRIBUTE_READONLY : at | FILE_ATTRIBUTE_READONLY);
        return 0; });
    case 91: case 93: return on_fd([](File &) -> i64 { return 0; });     // fchmod, fchown
    case 92: case 94: ret = 0; return true;
    case 260: ret = 0; return true;
    case 95: ret = umask_; umask_ = (int)a[0]; return true;
    case 280: {                                         // utimensat
        FileP f; int e = 0; std::string abs, path;
        auto set = [&](HANDLE h) -> i64 {
            FILETIME now, t[2]; GetSystemTimeAsFileTime(&now); t[0] = t[1] = now; i64 *ts = (i64 *)a[2]; FILETIME *p[2] = {t, t + 1};
            if (ts) for (int i = 0; i < 2; i++) {
                if (ts[i * 2 + 1] == 0x3ffffffe) p[i] = 0;              // UTIME_OMIT
                else if (ts[i * 2 + 1] != 0x3fffffff) { i64 v = ts[i * 2] * 10000000 + ts[i * 2 + 1] / 100 + 116444736000000000; t[i] = {(DWORD)v, (DWORD)(v >> 32)}; }
            }
            if (boxed) return changed(asked(broker(F_TIMES, to_windows(path), p[0] ? *(u64 *)p[0] : 0, p[1] ? *(u64 *)p[1] : 0, 0, 0, 0))) ? 0 : -errno_of(GetLastError());
            return SetFileTime(h, 0, p[0], p[1]) ? 0 : -errno_of(GetLastError());
        };
        if (!a[1]) { f = fd_get((int)a[0]); if (!f) { ret = -E_BADF; return true; } path = f->path; }
        else if ((e = at_path((int)a[0], (char *)a[1], abs)) || (e = resolve(abs, !(a[3] & 0x100), path))) { ret = -e; return true; }
        if (boxed) { ret = set(0); return true; }
        HANDLE h = CreateFileW(to_windows(path).c_str(), FILE_WRITE_ATTRIBUTES, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, 0);
        if (h == INVALID_HANDLE_VALUE) { ret = -errno_of(GetLastError()); return true; }
        ret = set(h); CloseHandle(h); return true;
    }
    case 137: case 138: {                               // statfs, fstatfs
        u64 *s = (u64 *)a[1]; ULARGE_INTEGER avail, total, free;
        if (boxed) { static std::mutex lock; static u64 o[4] = {}, when; std::lock_guard g(lock); if (!when || clock_ns(1) - when > 1000000000) broker(F_SPACE, root, 0, 0, 0, 0, o), when = clock_ns(1); avail.QuadPart = o[0]; total.QuadPart = o[1]; free.QuadPart = o[2]; } else GetDiskFreeSpaceExW(root.c_str(), &avail, &total, &free);
        memset(s, 0, 120); s[0] = 0xEF53; s[1] = 4096; s[2] = total.QuadPart / 4096; s[3] = free.QuadPart / 4096; s[4] = avail.QuadPart / 4096;
        s[5] = 1u << 30; s[6] = 1u << 29; s[7] = 1; s[8] = 255; s[9] = 4096;
        ret = 0; return true;
    }
    case 285: return on_fd([&](File &f) -> i64 { return f.kind == File::Disk ? 0 : -E_INVAL; });     // fallocate
    case 221: ret = 0; return true;                     // fadvise64
    // Extended attributes are NTFS streams of the file. The order is set, get, list, remove; each by path, by path without following a link, by descriptor.
    case 188: case 189: case 190: case 191: case 192: case 193: case 194: case 195: case 196: case 197: case 198: case 199: {
        int what = (int)(nr - 188) / 3, how = (int)(nr - 188) % 3; const char *name = (char *)a[1];
        auto act = [&](const std::string &p) -> i64 {
            return what == 0 ? attribute_set(to_windows(p), name, (void *)a[2], a[3], (int)a[4]) : what == 1 ? attribute_get(to_windows(p), name, (void *)a[2], a[3]) :
                   what == 2 ? attribute_list(to_windows(p), (char *)a[1], a[2]) : attribute_remove(to_windows(p), name); };
        if (how == 2) return on_fd([&](File &f) -> i64 { return f.kind == File::Disk || f.kind == File::Dir ? act(f.path) : what == 2 ? 0 : what ? -E_NODATA : -E_OPNOTSUPP; });
        return on_path(AT_FDCWD_, a[0], how == 0, act);
    }
    case 319: {                                         // memfd_create
        ret = fd_put(memory_file((char *)a[0]), a[1] & 1); return true;
    }
    case 16: return on_fd([&](File &f) -> i64 {         // ioctl
        if (a[1] == 0x5421) { f.flags = *(int *)a[2] ? f.flags | O_NONBLOCK_ : f.flags & ~O_NONBLOCK_; return 0; }     // FIONBIO
        DWORD m; bool tty = f.kind == File::Stream && GetConsoleMode(f.h, &m);
        if (!tty) return -E_NOTTY;
        if (a[1] == 0x5413) {                           // TIOCGWINSZ
            CONSOLE_SCREEN_BUFFER_INFO i; if (!GetConsoleScreenBufferInfo(f.h, &i)) return -E_NOTTY;
            u16 *w = (u16 *)a[2]; w[0] = i.srWindow.Bottom - i.srWindow.Top + 1; w[1] = i.srWindow.Right - i.srWindow.Left + 1; w[2] = w[3] = 0; return 0;
        }
        if (a[1] == 0x5401) { memset((void *)a[2], 0, 36); u32 *t = (u32 *)a[2]; t[0] = 0x500; t[1] = 5; t[2] = 0xbf; t[3] = 0x8a3b; return 0; }   // TCGETS
        return a[1] >= 0x5402 && a[1] <= 0x5404 ? 0 : -E_NOTTY;
    });
    }
    return false;
}
