// Files for processes that are shut in: which they may see, read and write (`may`), and opening, making, moving and
// removing them on their behalf. What is looked at is always the open file, never only its name.
#include "sandbox.h"
#include <io.h>
#include <unordered_set>

// The names are what Windows says of an open handle: without links, short names, dots. Those in the root begin with
// \, others with \device\...; in lower case.
static std::wstring device_name(HANDLE h) {
    std::wstring w(1024, 0);
    DWORD n = GetFinalPathNameByHandleW(h, w.data(), (DWORD)w.size(), VOLUME_NAME_NT);
    if (n > w.size()) {
        w.resize(n);
        n = GetFinalPathNameByHandleW(h, w.data(), (DWORD)w.size(), VOLUME_NAME_NT);
    }
    w.resize(n < w.size() ? n : 0);
    return lower_case(w);
}

// The folder that is / for it, held open
Root &root_of(Proc &p) {
    static std::mutex m;
    static std::map<std::wstring, Root> all;
    std::lock_guard g(m);
    Root &r = all[p.root];
    if (!r.h) {
        r.as_given = p.root;
        r.h = CreateFileW(p.root.c_str(), FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE, 7, 0, OPEN_EXISTING,
                          FILE_FLAG_BACKUP_SEMANTICS, 0);
        r.real = device_name(r.h);
        r.table = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, Known::BYTES, 0);
        if (r.table) r.known = (Known *)MapViewOfFile(r.table, FILE_MAP_WRITE, 0, 0, 0);
        if (r.known) r.known->used = (sizeof(Known) + 7) / 8;
    }
    return r;
}

std::wstring canon(Proc &p, HANDLE h) {
    std::wstring w = device_name(h);
    Root &r = root_of(p);
    if (w.empty()) return w;
    if (!r.real.empty() && w.starts_with(r.real) && (w.size() == r.real.size() || w[r.real.size()] == L'\\'))
        return w.size() == r.real.size() ? L"\\" : w.substr(r.real.size());
    return L"*" + w; // elsewhere
}

static bool under(const std::wstring &w, const std::wstring &top) {
    return w.starts_with(top) && (w.size() == top.size() || w[top.size()] == L'\\' || top.back() == L'\\');
}

static const std::wstring &home() {
    static std::wstring h = lower_case(L"\\users\\" + utf8_to_wide(user_name()));
    return h;
}

static const std::wstring &fonts() {
    static std::wstring f = [] {
        wchar_t w[MAX_PATH];
        GetWindowsDirectoryW(w, MAX_PATH);
        HANDLE h = CreateFileW((std::wstring(w) + L"\\Fonts").c_str(), FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING,
                               FILE_FLAG_BACKUP_SEMANTICS, 0);
        auto n = L"*" + device_name(h);
        CloseHandle(h);
        return n;
    }();
    return f;
}

// Files that somebody has issued a token for, and the folders they are in. The network's process looks how large a
// chosen file is before it takes the token, as WebKit's rules let it: that much it may know. What it may not is read
// them.
static std::mutex offered_lock;
static std::unordered_set<std::wstring> offered;

void offer(std::wstring w) {
    std::lock_guard g(offered_lock);
    if (offered.size() < 1 << 20) {
        while (offered.insert(w).second) {
            size_t i = w.rfind(L'\\');
            if (i == w.npos || i < 2) break;
            w.resize(i);
        }
    }
}

// Where a test wants the sound counted (sound.cpp)
static std::wstring counts() {
    wchar_t v[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"CIDER_SOUND_STATS", v, MAX_PATH);
    std::wstring w(v, n < MAX_PATH ? n : 0);
    size_t i = w.rfind(L'\\');
    if (i == w.npos) return L"";
    HANDLE h =
        CreateFileW(w.substr(0, i).c_str(), FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
    if (h == INVALID_HANDLE_VALUE) return L"";
    auto d = device_name(h);
    CloseHandle(h);
    return d.empty() ? d : L"*" + d + L"\\" + lower_case(w.substr(i + 1)) + L"-";
}

u32 may(Proc &p, const std::wstring &w) {
    if (w.empty()) return 0;
    u32 r = 0;
    {
        std::lock_guard g(p.grants_lock);
        for (auto &x : p.grants) {
            if (under(w, x.second.path))
                r |= SEE | READ | (x.second.write ? WRITE : 0);
            else if (under(x.second.path, w))
                r |= SEE;
        }
    }
    // A drive ends in one
    if (p.box == BOX_NETWORK && !(r & SEE)) {
        std::lock_guard g(offered_lock);
        if (offered.contains(w.back() == L'\\' ? w.substr(0, w.size() - 1) : w)) r |= SEE;
    }
    if (w[0] == L'*' && p.box == BOX_GPU) {
        static const std::wstring s = counts();
        if (!s.empty() && w.starts_with(s)) return r | SEE | READ | WRITE;
    }
    if (w[0] == L'*') return r | (under(w, fonts()) ? SEE | READ : 0);
    // The system's own files, which are in every copy of Safari. Not in this list: other people's folders,
    // preferences, keychains, cookies, histories, caches
    static const std::vector<std::wstring> open = {
        L"\\system",
        L"\\usr",
        L"\\bin",
        L"\\sbin",
        L"\\applications\\safari technology preview.app",
        L"\\library\\fonts",
        L"\\library\\frameworks",
        L"\\library\\apple",
        L"\\library\\dictionaries",
        L"\\library\\colorsync",
        L"\\library\\audio",
        L"\\library\\preferences\\.globalpreferences.plist",
        L"\\library\\preferences\\logging",
        L"\\library\\managed preferences",
        L"\\private\\etc",
        L"\\private\\var\\tmp\\.posix-ipc\\shm%.apple.shm.notification_center",
        L"\\private\\var\\db\\timezone",
        L"\\private\\var\\db\\launchservices.db",
        L"\\private\\var\\db\\launchservices.db-journal",
        L"\\private\\var\\db\\launchservices.db-wal",
        /* which kind of file has which ending */ L"\\private\\var\\tmp\\fontconfig",
        L"\\private\\var\\db\\dyld",
        L"\\private\\var\\db\\mds\\system",
        home() + L"\\library\\fonts",
        home() + L"\\library\\preferences\\.globalpreferences.plist",
        home() + L"\\library\\dictionaries",
        home() + L"\\.cfusertextencoding"};
    for (auto &o : open) {
        if (under(w, o))
            return r | SEE | READ;
        else if (under(o, w))
            r |= SEE;
    }
    static const std::vector<std::wstring> seen = {L"\\tmp",
                                                   L"\\var",
                                                   L"\\etc",
                                                   L"\\library",
                                                   L"\\private",
                                                   L"\\volumes",
                                                   L"\\applications",
                                                   L"\\users",
                                                   L"\\",
                                                   L"\\proc",
                                                   L"\\dev",
                                                   L"\\private\\var\\root",
                                                   L"\\private\\var\\run",
                                                   L"\\private\\var\\tmp",
                                                   L"\\private\\tmp",
                                                   L"\\volumes\\systemroot"};
    for (auto &s : seen)
        if (w == s) r |= SEE;
    // Its folder for temporary files, and pictures that it shares
    if (p.box == BOX_GPU) {
        for (std::wstring o : {L"\\private\\tmp\\com.apple.webkit.gpu+", L"\\private\\tmp\\film-",
                               L"\\private\\var\\tmp\\.posix-ipc\\shmiosurface."})
            if (w.starts_with(o)) return r | SEE | READ | WRITE;
    }
    // Cookies are its business; its other folders WebKit gives it itself. Not the keychains
    if (p.box == BOX_NETWORK) {
        // *: anything that begins so. Files on their way, which it makes itself
        static const std::vector<std::wstring> own = {home() + L"\\library\\cookies",
                                                      home() + L"\\library\\httpstorages", L"\\private\\tmp\\blob*",
                                                      L"\\private\\tmp\\com.apple.webkit.networking+*"};
        for (auto &o : own) {
            if (under(w, o) || o.back() == L'*' && !w.compare(0, o.size() - 1, o, 0, o.size() - 1))
                return r | SEE | READ | WRITE;
            else if (under(o, w))
                r |= SEE;
        }
        if (w == L"\\volumes\\systemroot\\etc" || w == home() + L"\\library\\caches" ||
            w == home() + L"\\library\\safaritechnologypreview")
            r |= SEE;
    }
    return r;
}

// ---- opening for it ----
// Windows' answers (STATUS_...)
constexpr LONG INVALID_INFO_CLASS = 0xC0000003, INVALID_PARAMETER = 0xC000000D, NAME_NOT_FOUND = 0xC0000034,
               PATH_NOT_FOUND = 0xC000003A, REPARSE_POINT_ENCOUNTERED = 0xC000050B;

// Kinds of NtSetInformationFile(), and flags of the newer way to rename
constexpr int RENAME_INFORMATION = 10, LINK_INFORMATION = 11, RENAME_INFORMATION_EX = 65;

enum { RENAME_REPLACE = 1, RENAME_POSIX = 2, RENAME_IGNORE_READONLY = 0x40 };

// `name` below `at`; no link of Windows' own is followed on the way
LONG nt_open(HANDLE at, const std::wstring &name, DWORD access, DWORD how, DWORD options, HANDLE &h) {
    constexpr ULONG DONT_REPARSE = 0x1000;
    UNICODE_STRING u = {(USHORT)(name.size() * 2), (USHORT)(name.size() * 2), (wchar_t *)name.data()};
    OBJECT_ATTRIBUTES a = {sizeof a, at, &u, OBJ_CASE_INSENSITIVE | DONT_REPARSE};
    IO_STATUS_BLOCK io;
    return NtCreateFile(&h, access | SYNCHRONIZE | FILE_READ_ATTRIBUTES, &a, &io, 0, FILE_ATTRIBUTE_NORMAL, 7, how,
                        options | FILE_SYNCHRONOUS_IO_NONALERT, 0, 0);
}

// The Mac writes an accent as a character of its own, and its file system takes both ways for the same name. A
// process that may list the folder finds the file so (files_names.cpp); for these it is tried here.
LONG nt_open_either(HANDLE at, const std::wstring &name, DWORD access, DWORD options, HANDLE &h) {
    LONG s = nt_open(at, name, access, FILE_OPEN, options, h);
    if (s != NAME_NOT_FOUND && s != PATH_NOT_FOUND ||
        std::none_of(name.begin(), name.end(), [](wchar_t c) { return c >= 0x300; }))
        return s;
    std::wstring one(name.size() * 2, 0);
    int n = FoldStringW(MAP_PRECOMPOSED, name.data(), (int)name.size(), one.data(), (int)one.size());
    one.resize(std::max(n, 0));
    return n <= 0 || one == name ? s : nt_open(at, one, access, FILE_OPEN, options, h);
}

// Every part a name, and not the name of a device or something the parent folder means
static bool plain(const std::wstring &w, bool stream) {
    for (size_t i = 0; i <= w.size();) {
        size_t j = std::min(w.find(L'\\', i), w.size());
        auto c = w.substr(i, j - i);
        if (c.empty() || c == L"." || c == L"..") return false;
        for (wchar_t x : c)
            if (x < 32 || wcschr(L"/*?\"<>|", x) || x == L':' && !(stream && j == w.size())) return false;
        i = j + 1;
    }
    return true;
}

// A Windows path as files_names.cpp makes them, split into an open folder and what is below it. Only local drives: a name
// on another computer would send it the user's log-in.
bool locate(Proc &p, std::wstring w, Place &o, bool stream) {
    if (w.starts_with(L"\\\\?\\")) w.erase(0, 4);
    Root &r = root_of(p);
    std::wstring top = r.as_given.starts_with(L"\\\\?\\") ? r.as_given.substr(4) : r.as_given;
    if (!_wcsnicmp(w.c_str(), top.c_str(), top.size()) && (w.size() == top.size() || w[top.size()] == L'\\')) {
        o.at = r.h;
        o.rest = w.size() > top.size() + 1 ? w.substr(top.size() + 1) : L"";
    } else {
        if (w.size() < 3 || !iswalpha(w[0]) || w[1] != L':' || w[2] != L'\\' ||
            GetDriveTypeW(w.substr(0, 3).c_str()) == DRIVE_REMOTE)
            return false;
        // In a folder of Windows', whose way there may lead over a junction. What comes out is looked at in any case
        std::wstring folder = w.substr(0, std::max<size_t>(w.rfind(L'\\'), 2) + 1);
        if (!plain(folder.substr(3, folder.size() - std::min<size_t>(4, folder.size())), false) && folder.size() > 3)
            return false;
        o.at = CreateFileW((L"\\\\?\\" + folder).c_str(), FILE_TRAVERSE | FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS, 0);
        if (o.at == INVALID_HANDLE_VALUE) {
            o.at = 0;
            return false;
        }
        o.close = true;
        o.rest = w.substr(folder.size());
    }
    while (!o.rest.empty() && o.rest.back() == L'\\')
        o.rest.pop_back();
    return o.rest.empty() || plain(o.rest, stream);
}

struct Open {
    HANDLE h = 0;

    ~Open() {
        if (h) CloseHandle(h);
    }

    HANDLE give() { return std::exchange(h, nullptr); }
};

static DWORD refuse(Proc &p, const char *what, const std::wstring &w) {
    box_refused(p, what, wide_to_utf8(w));
    return ERROR_ACCESS_DENIED;
}

static DWORD error_of(LONG s) {
    return s == REPARSE_POINT_ENCOUNTERED ? ERROR_ACCESS_DENIED : RtlNtStatusToDosError(s);
}

// Opens what is there, and looks whether the process may have it so. Without effects on the file before that.
static DWORD open_there(Proc &p, const std::wstring &w, DWORD access, u32 need, Open &o, std::wstring *real = nullptr,
                        bool stream = false, DWORD options = FILE_OPEN_REPARSE_POINT) {
    Place at;
    if (!locate(p, w, at, stream)) return ERROR_PATH_NOT_FOUND;
    LONG s = nt_open_either(at.at, at.rest, access, options, o.h);
    if (s < 0) {
        o.h = 0;
        return error_of(s);
    }
    std::wstring c = canon(p, o.h);
    if (real) *real = c;
    if (stream) c = c.substr(0, c.find(L':'));
    if ((may(p, c) & need) != need) return refuse(p, need & WRITE ? "write" : need & READ ? "read" : "see", c);
    return 0;
}

// The folder that something is to be made in, and whether the process may make it there under that name.
static DWORD open_parent(Proc &p, const std::wstring &w, Open &folder, std::wstring &name, std::wstring &real) {
    Place at;
    if (!locate(p, w, at) || at.rest.empty()) return ERROR_PATH_NOT_FOUND;
    size_t i = at.rest.rfind(L'\\');
    std::wstring up = i == at.rest.npos ? L"" : at.rest.substr(0, i);
    name = i == at.rest.npos ? at.rest : at.rest.substr(i + 1);
    if (name.back() == L'.' || name.back() == L' ') return ERROR_INVALID_NAME;
    LONG s = nt_open(at.at, up, FILE_TRAVERSE | FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY, FILE_OPEN,
                     FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT, folder.h);
    if (s < 0) {
        folder.h = 0;
        s = nt_open(at.at, up, FILE_TRAVERSE, FILE_OPEN, FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT, folder.h);
        if (s < 0) {
            folder.h = 0;
            return error_of(s) == ERROR_FILE_NOT_FOUND ? ERROR_PATH_NOT_FOUND : error_of(s);
        }
    }
    real = canon(p, folder.h);
    if (real.empty()) return ERROR_ACCESS_DENIED;
    if (real.back() != L'\\') real += L'\\';
    real += lower_case(name);
    return may(p, real) & WRITE ? 0 : refuse(p, "make", real);
}

HANDLE hand_over(Proc &p, HANDLE h, DWORD access) {
    HANDLE o = 0;
    DuplicateHandle(GetCurrentProcess(), h, p.process, &o, access, FALSE, access ? 0 : DUPLICATE_SAME_ACCESS);
    return o;
}

static DWORD open_for(Proc &p, const std::wstring &w, DWORD access, DWORD how, DWORD flags, u64 *out) {
    size_t colon = w.find(L':', 7);
    bool stream = colon != w.npos;
    if (stream && w.compare(colon, 7, L":cider.") && w.compare(colon, w.npos, L":Zone.Identifier"))
        return ERROR_INVALID_NAME;
    if (access & ~(GENERIC_READ | GENERIC_WRITE | FILE_READ_ATTRIBUTES | FILE_LIST_DIRECTORY | SYNCHRONIZE |
                   (stream ? FILE_WRITE_ATTRIBUTES : 0)))
        return ERROR_ACCESS_DENIED;
    DWORD nt = (access & GENERIC_READ ? FILE_GENERIC_READ : 0) | (access & GENERIC_WRITE ? FILE_GENERIC_WRITE : 0) |
               (access & ~(GENERIC_READ | GENERIC_WRITE));
    bool writes = access & GENERIC_WRITE, makes = how == CREATE_NEW || how == OPEN_ALWAYS || how == CREATE_ALWAYS;
    DWORD options = flags & FILE_FLAG_OPEN_REPARSE_POINT ? FILE_OPEN_REPARSE_POINT : 0;
    u32 need = writes ? READ | WRITE : access == FILE_READ_ATTRIBUTES ? SEE : READ;
    Open o;
    std::wstring real;
    bool made = false;
    if (makes && !writes && how != OPEN_ALWAYS) return ERROR_ACCESS_DENIED;
    if (makes && !stream) {
        Open folder;
        std::wstring name;
        // What is there already needs no right to make it
        if (how != CREATE_NEW) {
            DWORD e = open_there(p, w, nt, need, o, &real, false, options);
            if (e && e != ERROR_FILE_NOT_FOUND) return e;
            if (e) o = {};
        }
        if (!o.h) {
            if (DWORD e = open_parent(p, w, folder, name, real)) return e;
            LONG s = nt_open(folder.h, name, nt, FILE_CREATE, FILE_NON_DIRECTORY_FILE, o.h);
            if (s < 0) {
                o.h = 0;
                return error_of(s) == ERROR_ALREADY_EXISTS ? ERROR_FILE_EXISTS : error_of(s);
            }
            made = true;
        }
    } else if (makes) { // a stream of a file that is there: the file is looked at, then the stream is made in it
        Open file;
        if (DWORD e = open_there(p, w.substr(0, colon), FILE_READ_ATTRIBUTES, READ | WRITE, file)) return e;
        LONG s = nt_open(file.h, w.substr(colon), nt, how == CREATE_NEW ? FILE_CREATE : FILE_OPEN_IF, 0, o.h);
        if (s < 0) {
            o.h = 0;
            return error_of(s) == ERROR_ALREADY_EXISTS ? ERROR_FILE_EXISTS : error_of(s);
        }
    } else if (DWORD e = open_there(p, w, nt, need, o, &real, stream, options)) {
        return e;
    }
    if (!made && (how == TRUNCATE_EXISTING || how == CREATE_ALWAYS)) {
        FILE_END_OF_FILE_INFO end = {};
        if (!writes || !SetFileInformationByHandle(o.h, FileEndOfFileInfo, &end, sizeof end))
            return ERROR_ACCESS_DENIED;
    }
    out[0] = (u64)hand_over(p, o.h);
    return out[0] ? 0 : GetLastError();
}

static DWORD remove_for(Proc &p, const std::wstring &w, bool folder) {
    bool stream = w.find(L':', 7) != w.npos;
    Open o;
    if (DWORD e = open_there(p, w, DELETE | FILE_WRITE_ATTRIBUTES, READ | WRITE, o, nullptr, stream)) return e;
    if (stream) {
        FILETIME keep = {0xffffffff, 0xffffffff};
        SetFileTime(o.h, 0, 0, &keep);
        FILE_DISPOSITION_INFO gone = {TRUE};
        return SetFileInformationByHandle(o.h, FileDispositionInfo, &gone, sizeof gone) ? 0 : GetLastError();
    }
    FILE_BASIC_INFO b;
    if (!GetFileInformationByHandleEx(o.h, FileBasicInfo, &b, sizeof b)) return GetLastError();
    if (!(b.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == folder) return folder ? ERROR_DIRECTORY : ERROR_ACCESS_DENIED;
    FILE_DISPOSITION_INFO_EX x = {FILE_DISPOSITION_FLAG_DELETE | FILE_DISPOSITION_FLAG_POSIX_SEMANTICS |
                                  FILE_DISPOSITION_FLAG_IGNORE_READONLY_ATTRIBUTE};
    if (SetFileInformationByHandle(o.h, FileDispositionInfoEx, &x, sizeof x)) return 0;
    if (DWORD e = GetLastError(); e == ERROR_DIR_NOT_EMPTY) return e;
    FILE_DISPOSITION_INFO gone = {TRUE};
    return SetFileInformationByHandle(o.h, FileDispositionInfo, &gone, sizeof gone) ? 0 : GetLastError();
}

static DWORD move_for(Proc &p, const std::wstring &from, const std::wstring &to, bool replace, bool &links) {
    Open o, folder, there;
    std::wstring name, real;
    if (DWORD e = open_there(p, from, DELETE | FILE_WRITE_ATTRIBUTES, READ | WRITE, o)) return e;
    if (DWORD e = open_parent(p, to, folder, name, real)) return e;
    // Also by its short name
    if (DWORD e = open_there(p, to, FILE_READ_ATTRIBUTES, READ | WRITE, there); !e) {
        if (!replace) return ERROR_ALREADY_EXISTS;
    } else if (e != ERROR_FILE_NOT_FOUND) {
        return e;
    }
    FILE_BASIC_INFO b = {};
    GetFileInformationByHandleEx(o.h, FileBasicInfo, &b, sizeof b);
    links = b.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY);

    struct Rename {
        ULONG flags;
        HANDLE at;
        ULONG n;
        wchar_t name[260];
    } r = {};

    if (name.size() > 255) return ERROR_FILENAME_EXCED_RANGE;
    r.flags = (replace ? RENAME_REPLACE : 0) | RENAME_POSIX | RENAME_IGNORE_READONLY;
    r.at = folder.h;
    r.n = (ULONG)name.size() * 2;
    memcpy(r.name, name.data(), r.n);
    IO_STATUS_BLOCK io;
    LONG s = NtSetInformationFile(o.h, &io, &r, sizeof r, RENAME_INFORMATION_EX);
    if (s == INVALID_INFO_CLASS || s == INVALID_PARAMETER) {
        r.flags = replace; // the older way
        s = NtSetInformationFile(o.h, &io, &r, sizeof r, RENAME_INFORMATION);
    }
    return s < 0 ? error_of(s) : 0;
}

// A second name for a file, only within the cache of the network's process: WebKit ties the big parts of what it
// keeps to their records so. Both ends it may write anyway.
static DWORD link_for(Proc &p, const std::wstring &at, const std::wstring &from) {
    Open o, folder;
    std::wstring name, real, was;
    if (p.box != BOX_NETWORK) return refuse(p, "link", at);
    if (DWORD e = open_there(p, from, FILE_WRITE_ATTRIBUTES, READ | WRITE, o, &was)) return e;
    if (DWORD e = open_parent(p, at, folder, name, real)) return e;
    size_t i = real.find(L"\\webkitcache\\");
    if (i == real.npos || was.compare(0, i + 13, real, 0, i + 13)) return refuse(p, "link", real);

    struct Link {
        ULONG flags;
        HANDLE at;
        ULONG n;
        wchar_t name[260];
    } r = {};

    if (name.size() > 255) return ERROR_FILENAME_EXCED_RANGE;
    r.at = folder.h;
    r.n = (ULONG)name.size() * 2;
    memcpy(r.name, name.data(), r.n);
    IO_STATUS_BLOCK io;
    LONG s = NtSetInformationFile(o.h, &io, &r, sizeof r, LINK_INFORMATION);
    return s < 0 ? error_of(s) : 0;
}

// No streams, so no extended attributes
static bool is_bare(HANDLE h, DWORD attributes) {
    // A folder has not even one
    u64 b[512];
    if (GetFileInformationByHandleEx(h, FileStreamInfo, b, sizeof b))
        return !((FILE_STREAM_INFO *)b)->NextEntryOffset && !(attributes & FILE_ATTRIBUTE_DIRECTORY);
    return GetLastError() == ERROR_HANDLE_EOF;
}

// Notes the answer about a file for all who are shut in, if it will be the same for them and stay so. (Which these
// are is part of what everybody may see: may())
static void note(Proc &p, const std::wstring &w, HANDLE h, DWORD error, const FileInfo &i) {
    Root &r = root_of(p);
    Place at;
    if (!r.known || error && error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND || !locate(p, w, at) ||
        at.at != r.h)
        return;
    std::wstring s = L"\\" + lower_case(at.rest);
    static const std::vector<std::wstring> stay = {L"\\system",
                                                   L"\\usr",
                                                   L"\\bin",
                                                   L"\\sbin",
                                                   L"\\applications\\safari technology preview.app",
                                                   L"\\library\\frameworks",
                                                   L"\\library\\apple",
                                                   L"\\library\\dictionaries",
                                                   L"\\library\\colorsync",
                                                   L"\\library\\audio"};
    bool whole = false, part = false;
    for (auto &x : stay) {
        if (under(s, x))
            whole = true;
        else if (!error && under(x, s))
            part = true;
    }
    if (!whole && !part) return;
    std::string target;
    if (!error && i.attributes & FILE_ATTRIBUTE_REPARSE_POINT && (!read_link(h, target) || target.size() > 60000))
        return;
    bool bare = !error && whole && is_bare(h, i.attributes);
    std::lock_guard g(r.lock);
    u32 n = Known::hash(w), size = (u32)((sizeof(KnownFile) + w.size() * 2 + target.size() + 7) / 8),
        to = r.known->used;
    if (r.known->find(w, n) || (u64)(to + size) * 8 > Known::BYTES) return;
    for (u32 k = 0; k < 32; k++) {
        if (auto &slot = r.known->slot[(n + k) % Known::SLOTS]; !slot) {
            auto *f = (KnownFile *)((u64 *)r.known + to);
            f->hash = n;
            f->error = error;
            f->chars = (u16)w.size();
            f->target = (u16)target.size();
            f->whole = whole;
            f->bare = bare;
            f->i = i;
            memcpy(f->name(), w.data(), w.size() * 2);
            memcpy(f->link(), target.data(), target.size());
            r.known->used = to + size;
            slot.store(to, std::memory_order_release);
            return;
        }
    }
}

// The second path of a request
static bool other_path(std::wstring &w) {
    if (w.find(L'\0') != w.npos || w.size() < 7) return false;
    if (!w.starts_with(L"\\\\?\\")) w = L"\\\\?\\" + w;
    return true;
}

i64 box_file(Proc &p, const u64 *a, u64 *out) {
    auto text = [&](u64 at, u64 n) {
        std::wstring t(std::min<u64>(n / 2, 32000), 0);
        if (!proc_copy(p, at, t.data(), t.size() * 2, false, false)) t.clear();
        return t;
    };
    u32 what = (u32)a[0];
    if (what == F_AGAIN) {
        HANDLE h = take_handle(p, a[3]);
        if (h && GetFileType(h) == FILE_TYPE_DISK)
            open_ahead(h);
        else if (h)
            CloseHandle(h);
        return 0;
    }
    std::wstring w = text(a[1], a[2]);
    if (w.size() < 3 || // "C:\"
        w.find(L'\0') != w.npos)
        return ERROR_INVALID_NAME;
    if (!w.starts_with(L"\\\\?\\")) {
        if (w.starts_with(L"\\\\")) return ERROR_BAD_PATHNAME;
        w = L"\\\\?\\" + w;
    }
    switch (what) {
    case F_OPEN: return open_for(p, w, (DWORD)a[3], (DWORD)a[4], (DWORD)a[5], out);
    case F_ATTRIBUTES:
    case F_INFO: {
        Open o;
        if (DWORD e = open_there(p, w, FILE_READ_ATTRIBUTES, SEE, o)) {
            note(p, w, 0, e, {});
            return e;
        }
        BY_HANDLE_FILE_INFORMATION i;
        if (!GetFileInformationByHandle(o.h, &i)) return GetLastError();
        out[0] = i.dwFileAttributes;
        FileInfo x = {(u64)i.nFileIndexHigh << 32 | i.nFileIndexLow,
                      0,
                      i.ftLastAccessTime,
                      i.ftLastWriteTime,
                      0,
                      0,
                      (u64)i.nFileSizeHigh << 32 | i.nFileSizeLow,
                      i.dwFileAttributes,
                      0,
                      i.nNumberOfLinks};
        x.volume = i.dwVolumeSerialNumber;
        note(p, w, o.h, 0, x);
        if (what == F_INFO) out[1] = is_bare(o.h, i.dwFileAttributes);
        return what == F_ATTRIBUTES || proc_copy(p, a[6], &x, sizeof x, true, false) ? 0 : ERROR_NOACCESS;
    }
    case F_SET_ATTRIBUTES: {
        Open o;
        if (DWORD e = open_there(p, w, FILE_WRITE_ATTRIBUTES, READ | WRITE, o)) return e;
        FILE_BASIC_INFO b = {};
        b.FileAttributes = (DWORD)a[3] & (FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_ARCHIVE) | FILE_ATTRIBUTE_NORMAL;
        return SetFileInformationByHandle(o.h, FileBasicInfo, &b, sizeof b) ? 0 : GetLastError();
    }
    case F_REMOVE: {
        DWORD e = remove_for(p, w, a[3] != 0);
        if (!e) links_changed();
        return e;
    }
    case F_MOVE: {
        std::wstring to = text(a[3], a[4]);
        if (!other_path(to)) return ERROR_INVALID_NAME;
        bool links = false;
        DWORD e = move_for(p, w, to, a[5] != 0, links);
        if (!e && links) links_changed();
        return e;
    }
    case F_FOLDER: {
        Open folder, o;
        std::wstring name, real;
        if (DWORD e = open_there(p, w, FILE_READ_ATTRIBUTES, SEE, o); e != ERROR_FILE_NOT_FOUND)
            return e ? e : ERROR_ALREADY_EXISTS;
        if (DWORD e = open_parent(p, w, folder, name, real)) return e;
        HANDLE h = 0;
        LONG s = nt_open(folder.h, name, FILE_LIST_DIRECTORY, FILE_CREATE, FILE_DIRECTORY_FILE, h);
        if (s < 0) return error_of(s);
        CloseHandle(h);
        return 0;
    }
    case F_TIMES: {
        Open o;
        if (DWORD e = open_there(p, w, FILE_WRITE_ATTRIBUTES, READ | WRITE, o)) return e;
        FILETIME t[2] = {{(DWORD)a[3], (DWORD)(a[3] >> 32)}, {(DWORD)a[4], (DWORD)(a[4] >> 32)}};
        return SetFileTime(o.h, 0, a[3] ? t : 0, a[4] ? t + 1 : 0) ? 0 : GetLastError();
    }
    case F_SPACE: {
        ULARGE_INTEGER avail, total, free;
        if (!GetDiskFreeSpaceExW(p.root.c_str(), &avail, &total, &free)) return GetLastError();
        out[0] = avail.QuadPart;
        out[1] = total.QuadPart;
        out[2] = free.QuadPart;
        return 0;
    }
    case F_HARD_LINK: {
        std::wstring from = text(a[3], a[4]);
        if (!other_path(from)) return ERROR_INVALID_NAME;
        return link_for(p, w, from);
    }
    // WebKit's profiles refuse links too: whoever follows one later has other rights
    case F_LINK: return refuse(p, "link", w);
    }
    return ERROR_INVALID_FUNCTION;
}

// The patched copy of a library's part, to be read and run, never written
i64 box_copy(Proc &p, const u64 *a) {
    HANDLE h = take_handle(p, a[0]);
    if (!h) return 0;
    File f;
    f.kind = File::Disk;
    f.h = h;
    if (GetFileType(h) != FILE_TYPE_DISK) return 0;
    std::wstring w = canon(p, h);
    for (auto &c : w)
        if (c == L'\\') c = L'/';
    f.path = wide_to_utf8(w);
    if (!a[2] || a[2] > 4ull << 30 || a[1] & (PAGE - 1) || a[2] & (PAGE - 1) || !(may(p, canon(p, h)) & READ)) return 0;
    HANDLE s = vm_copy_ahead(f, a[1], a[2], (int)a[3] & ~P_WRITE);
    if (!s) return 0;
    HANDLE o = hand_over(p, s, SECTION_MAP_READ | SECTION_MAP_EXECUTE | SECTION_QUERY);
    CloseHandle(s);
    return (i64)o;
}
