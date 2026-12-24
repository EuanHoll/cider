// Files: descriptors, opening, reading and writing. The other parts are named in files_state.h.
#include "files_state.h"
#include <bcrypt.h>
#pragma comment(lib, "bcrypt.lib")

std::wstring root, outside_root;
static Lock fd_lock;

struct FdSlot {
    FileP f;
    bool cloexec = false;
};

static std::vector<FdSlot> fds;

// Windows' virus scanner looks through a file when it is opened for the first time after a change: about a second for
// 1 MB of HTML, while the page that needs it from the cache waits. So we open what went into the cache once, soon
// after, in the background.
void open_ahead(HANDLE h) {
    static Lock lock;
    static std::deque<HANDLE> todo;
    static CONDITION_VARIABLE more = CONDITION_VARIABLE_INIT;
    AcquireSRWLockExclusive(&lock);
    todo.push_back(h);
    ReleaseSRWLockExclusive(&lock);
    WakeConditionVariable(&more);
    static HANDLE thread = CreateThread(
        0, 1 << 16,
        [](void *) -> DWORD {
            for (;;) {
                AcquireSRWLockExclusive(&lock);
                while (todo.empty())
                    SleepConditionVariableSRW(&more, &lock, INFINITE, 0);
                HANDLE h = todo.front();
                todo.pop_front();
                ReleaseSRWLockExclusive(&lock);
                // Never with the lock: closing a file waits for it
                Sleep(200);
                SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_BEGIN);
                HANDLE again = ReOpenFile(h, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0);
                if (again != INVALID_HANDLE_VALUE) CloseHandle(again);
                CloseHandle(h);
                SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_END);
            }
        },
        0, STACK_SIZE_PARAM_IS_A_RESERVATION, 0);
}

File::~File() {
    LARGE_INTEGER bytes;
    if (kind == Disk && flags & 3 && h != INVALID_HANDLE_VALUE && !borrowed &&
        path.find("/WebKitCache/") != path.npos && GetFileSizeEx(h, &bytes) && bytes.QuadPart > 65536) {
        if (boxed) {
            broker(F_AGAIN, L"", (u64)h, 0, 0, 0, 0);
        } else {
            open_ahead(h);
            h = INVALID_HANDLE_VALUE;
        }
    }
    if (h != INVALID_HANDLE_VALUE && !borrowed) CloseHandle(h);
    io_forget(*this);
    if (on_close) on_close();
    if (section) CloseHandle(section);
}

int errno_of(DWORD e) {
    switch (e) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_INVALID_NAME:
    case ERROR_BAD_PATHNAME: return E_NOENT;
    case ERROR_ACCESS_DENIED:
    case ERROR_SHARING_VIOLATION:
    case ERROR_LOCK_VIOLATION:
    case ERROR_WRITE_PROTECT: return E_ACCES;
    case ERROR_FILE_EXISTS:
    case ERROR_ALREADY_EXISTS: return E_EXIST;
    case ERROR_DIR_NOT_EMPTY: return E_NOTEMPTY;
    case ERROR_DIRECTORY: return E_NOTDIR;
    case ERROR_NOT_SAME_DEVICE: return E_XDEV;
    case ERROR_BROKEN_PIPE:
    case ERROR_NO_DATA: return E_PIPE;
    case ERROR_NOT_ENOUGH_MEMORY:
    case ERROR_COMMITMENT_LIMIT: return E_NOMEM;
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
    while (i < fds.size() && fds[i].f)
        i++;
    if (i >= fds.size()) fds.resize(i + 1);
    fds[i] = {f, cloexec};
    return (int)i;
}

int fd_close(int fd) {
    FileP f; // destroyed after the lock is gone
    std::lock_guard g(fd_lock);
    if (fd < 0 || fd >= (int)fds.size() || !fds[fd].f) return -E_BADF;
    f.swap(fds[fd].f);
    return 0;
}

void fd_place(int fd, FileP f, bool cloexec) {
    fd_close(fd);
    std::lock_guard g(fd_lock);
    if ((int)fds.size() <= fd) fds.resize(fd + 1);
    fds[fd] = {f, cloexec};
}

void fd_each(const std::function<void(int, FileP, bool)> &fn) {
    std::lock_guard g(fd_lock);
    for (size_t i = 0; i < fds.size(); i++)
        if (fds[i].f) fn((int)i, fds[i].f, fds[i].cloexec);
}

// fcntl()
i64 fd_control(int fd, u64 what, u64 x) {
    FileP f = fd_get(fd);
    if (!f) return -E_BADF;
    switch (what) {
    case F_DUPFD: return fd_put(f, false, (int)x);
    case F_DUPFD_CLOEXEC: return fd_put(f, true, (int)x);
    case F_GETFD: {
        std::lock_guard g(fd_lock);
        return fds[fd].cloexec;
    }
    case F_SETFD: {
        std::lock_guard g(fd_lock);
        fds[fd].cloexec = x & 1;
        return 0;
    }
    case F_GETFL: return f->flags & ~O_CLOEXEC_;
    case F_SETFL: f->flags = (f->flags & ~(O_APPEND_ | O_NONBLOCK_)) | ((int)x & (O_APPEND_ | O_NONBLOCK_)); return 0;
    // Nobody else holds a lock
    case F_GETLK:
    case F_OFD_GETLK: *(u16 *)x = 2; return 0;
    // Record locks between processes: later
    case F_SETLK:
    case F_SETLKW:
    case F_OFD_SETLK:
    case F_OFD_SETLKW: return 0;
    }
    return -E_INVAL;
}

// ---- opening ----
static FileP pseudo(File::Kind k, const std::string &path, int flags) {
    auto f = std::make_shared<File>();
    f->kind = k;
    f->path = path;
    f->flags = flags;
    return f;
}

FileP open_mac(const std::string &given, int flags, int mode, int &err) {
    err = 0;
    if (given == "/dev/null") return pseudo(File::Null, given, flags);
    if (given == "/dev/zero") return pseudo(File::Zero, given, flags);
    if (given == "/dev/random" || given == "/dev/urandom") return pseudo(File::Random, given, flags);
    if (given.rfind("/proc/self/fd/", 0) == 0 || given.rfind("/dev/fd/", 0) == 0) {
        FileP f = fd_get(atoi(given.c_str() + given.rfind('/') + 1));
        if (!f) {
            err = E_NOENT;
            return nullptr;
        }
        if (f->kind != File::Disk && f->kind != File::Dir) return f;
        return open_mac(f->path, flags, mode, err);
    }
    if (given.compare(0, 5, "/proc") == 0 && (given.size() == 5 || given[5] == '/')) {
        FileP f = proc_open(given);
        if (!f) err = E_NOENT;
        return f;
    }
    std::string path;
    if ((err = resolve(given, !(flags & O_NOFOLLOW_) && !((flags & O_CREAT_) && (flags & O_EXCL_)), path)))
        return nullptr;
    if (path.ends_with("/etc/resolv.conf")) return text_file(path, inet_resolv_conf());
    std::wstring w = to_windows(path);
    DWORD attr = win_attributes(w);
    bool exists = attr != INVALID_FILE_ATTRIBUTES, dir = exists && (attr & FILE_ATTRIBUTE_DIRECTORY);
    if (exists && (flags & O_CREAT_) && (flags & O_EXCL_)) {
        err = E_EXIST;
        return nullptr;
    }
    if (exists && (attr & FILE_ATTRIBUTE_REPARSE_POINT) && !(flags & O_PATH_)) {
        std::string t;
        HANDLE h = open_reparse(w);
        bool link = read_link(h, t);
        CloseHandle(h);
        if (link) {
            err = E_LOOP;
            return nullptr;
        }
    }
    if ((flags & O_DIRECTORY_) && exists && !dir) {
        err = E_NOTDIR;
        return nullptr;
    }
    int acc = flags & 3;
    if (dir && acc && !(flags & O_PATH_)) {
        err = E_ISDIR;
        return nullptr;
    }
    DWORD want = flags & O_PATH_    ? FILE_READ_ATTRIBUTES
                 : dir              ? FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE
                 : acc == O_WRONLY_ ? GENERIC_WRITE | FILE_READ_ATTRIBUTES
                 : acc == O_RDWR_   ? GENERIC_READ | GENERIC_WRITE
                                    : GENERIC_READ;
    DWORD how = flags & O_CREAT_          ? (flags & O_EXCL_    ? CREATE_NEW
                                             : flags & O_TRUNC_ ? CREATE_ALWAYS
                                                                : OPEN_ALWAYS)
                : flags & O_TRUNC_ && acc ? TRUNCATE_EXISTING
                                          : OPEN_EXISTING;
    if (how == CREATE_ALWAYS && exists) how = TRUNCATE_EXISTING;
    HANDLE h =
        win_open(w, want, how, FILE_FLAG_BACKUP_SEMANTICS | (flags & O_PATH_ ? FILE_FLAG_OPEN_REPARSE_POINT : 0));
    if (h == INVALID_HANDLE_VALUE) {
        err = errno_of(GetLastError());
        return nullptr;
    }
    auto f = pseudo(dir ? File::Dir : File::Disk, path, flags);
    f->h = h;
    return f;
}

// ---- reading and writing ----
static const char *tty_name = "/dev/console";

// What memfd_create() and ftruncate() make
FileP memory_object(u64 size) {
    static std::atomic<u32> next;
    auto f = std::make_shared<File>();
    f->kind = File::Mem;
    f->path = "/memfd:shared";
    f->flags = 2;
    f->id = (u64)my_pid << 32 | 0x80000000 | ++next;
    f->size = size;
    f->section =
        CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, (DWORD)(size >> 32), (DWORD)size, 0);
    return f->section ? f : nullptr;
}

// empty as yet
FileP memory_file(const char *name) {
    auto f = std::make_shared<File>();
    f->kind = File::Mem;
    f->path = std::string("/memfd:") + name;
    f->flags = 2;
    static std::atomic<u32> next;
    f->id = (u64)my_pid << 32 | ++next;
    return f;
}

i64 file_read(File &f, void *buf, u64 n, i64 off) {
    if (n > 0x7ffff000) n = 0x7ffff000;
    DWORD got = 0;
    switch (f.kind) {
    case File::Null: return 0;
    case File::Zero: memset(buf, 0, n); return n;
    case File::Random: BCryptGenRandom(0, (PUCHAR)buf, (ULONG)n, BCRYPT_USE_SYSTEM_PREFERRED_RNG); return n;
    case File::Dir: return -E_ISDIR;
    case File::Event:
    case File::Timer:
    case File::Signal:
    case File::Socket: return io_read(f, buf, n);
    case File::Inet: return inet_read(f, buf, n);
    case File::Mem: {
        std::lock_guard g(f.lock);
        u64 at = off < 0 ? f.count : off;
        if (at >= f.size) return 0;
        n = std::min(n, f.size - at);
        void *v = MapViewOfFile(f.section, FILE_MAP_READ, (DWORD)(at >> 32), (DWORD)at & ~0xffffu, (at & 0xffff) + n);
        if (!v) return -E_NOMEM;
        memcpy(buf, (char *)v + (at & 0xffff), n);
        UnmapViewOfFile(v);
        if (off < 0) f.count += n;
        return n;
    }
    case File::Disk:
    case File::Stream: {
        vm_touch(buf, n);
        OVERLAPPED o = {};
        o.Offset = (DWORD)off;
        o.OffsetHigh = (DWORD)(off >> 32);
        LARGE_INTEGER keep, zero = {};
        bool seek = off >= 0 && f.kind == File::Disk;
        // A positioned read also moves the handle's position
        if (seek) SetFilePointerEx(f.h, zero, &keep, FILE_CURRENT);
        BOOL ok = ReadFile(f.h, buf, (DWORD)n, &got, seek ? &o : 0);
        DWORD e = GetLastError();
        if (seek) SetFilePointerEx(f.h, keep, 0, FILE_BEGIN);
        if (!ok) return e == ERROR_HANDLE_EOF || e == ERROR_BROKEN_PIPE ? 0 : -errno_of(e);
        return got;
    }
    }
    return -E_INVAL;
}

i64 file_write(File &f, const void *buf, u64 n, i64 off) {
    if (n > 0x7ffff000) n = 0x7ffff000;
    DWORD put = 0;
    switch (f.kind) {
    case File::Null:
    case File::Zero:
    case File::Random: return n;
    case File::Event:
    case File::Socket: return io_write(f, buf, n);
    case File::Inet: return inet_write(f, buf, n);
    case File::Mem: {
        std::lock_guard g(f.lock);
        u64 at = off < 0 ? f.count : off;
        if (at + n > f.size) return -E_INVAL;
        void *v = MapViewOfFile(f.section, FILE_MAP_WRITE, (DWORD)(at >> 32), (DWORD)at & ~0xffffu, (at & 0xffff) + n);
        if (!v) return -E_NOMEM;
        memcpy((char *)v + (at & 0xffff), buf, n);
        UnmapViewOfFile(v);
        if (off < 0) f.count += n;
        return n;
    }
    case File::Disk:
    case File::Stream: {
        vm_touch(buf, n);
        OVERLAPPED o = {};
        o.Offset = (DWORD)off;
        o.OffsetHigh = (DWORD)(off >> 32);
        if (off < 0 && (f.flags & O_APPEND_)) {
            o.Offset = o.OffsetHigh = 0xffffffff;
        }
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

static_assert(sizeof(LinuxStat) == 144);

FileP std_file(DWORD which) {
    auto f = pseudo(File::Stream, tty_name, which == STD_INPUT_HANDLE ? 0 : 1);
    f->h = GetStdHandle(which);
    f->borrowed = true;
    if (!f->h || f->h == INVALID_HANDLE_VALUE) f = pseudo(File::Null, "/dev/null", 2);
    return f;
}

void files_init(bool top) {
    SetConsoleOutputCP(CP_UTF8);
    // macOS finds the time zone through this link. Windows' own ICU knows the usual name of its time zone.
    if (HMODULE icu = LoadLibraryExW(L"icu.dll", 0, LOAD_LIBRARY_SEARCH_SYSTEM32)) {
        wchar_t zone[128];
        int error = 0;
        auto get = (int (*)(wchar_t *, int, int *))GetProcAddress(icu, "ucal_getDefaultTimeZone");
        int n = get ? get(zone, 128, &error) : 0;
        if (n > 0 && error <= 0)
            made_up_links["/private/etc/localtime"] = "/usr/share/zoneinfo/" + wide_to_utf8(std::wstring(zone, n));
    }
    if (top) {
        for (DWORD h : {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE})
            fd_put(std_file(h), false);
    }
}
