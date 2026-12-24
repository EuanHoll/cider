// Linux' system calls for files.
#include "files_state.h"

static i64 remove_path(const std::string &path, bool dir) {
    std::wstring w = to_windows(path);
    DWORD attr = win_attributes(w);
    if (attr == INVALID_FILE_ATTRIBUTES) return -E_NOENT;
    bool is_dir = (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
    if (dir && !is_dir) return -E_NOTDIR;
    if (!dir && is_dir) return -E_PERM;
    if (attr & FILE_ATTRIBUTE_READONLY) win_set_attributes(w, attr & ~FILE_ATTRIBUTE_READONLY);
    if (!win_remove(w, dir)) return -errno_of(GetLastError());
    if (attr & FILE_ATTRIBUTE_REPARSE_POINT) links_changed();
    return 0;
}

// The calls that take a path take it with a folder: a descriptor, or AT_FDCWD_ for the working folder.
static int path_at(int dirfd, u64 name, bool follow, std::string &path) {
    std::string abs;
    int e = at_path(dirfd, (const char *)name, abs);
    return e ? e : resolve(abs, follow, path);
}

static i64 open_at(int dirfd, u64 name, int flags, int mode) {
    std::string abs;
    int e = at_path(dirfd, (const char *)name, abs);
    FileP f;
    if (!e) f = open_mac(abs, flags, mode, e);
    return f ? fd_put(f, flags & O_CLOEXEC_) : -e;
}

struct IoVec {
    void *p;
    u64 n;
};

// readv() and its relatives; offset < 0: at the file's position
static i64 transfer(File &f, const IoVec *parts, u64 count, bool write, i64 offset) {
    i64 total = 0;
    for (u64 i = 0; i < count; i++) {
        IoVec v = parts[i];
        if (!v.n) continue;
        i64 at = offset < 0 ? offset : offset + total;
        i64 n = write ? file_write(f, v.p, v.n, at) : file_read(f, v.p, v.n, at);
        if (n < 0) return total ? total : n;
        total += n;
        if ((u64)n < v.n) break;
    }
    return total;
}

static i64 statx(int dirfd, const char *name, int flags, u8 *o) {
    LinuxStat s;
    if (int e = stat_path(dirfd, name, flags, &s)) return -e;
    memset(o, 0, 256);
    *(u32 *)o = 0xfff;
    *(u32 *)(o + 4) = (u32)s.blksize;
    *(u32 *)(o + 16) = (u32)s.nlink;
    *(u32 *)(o + 20) = s.uid;
    *(u32 *)(o + 24) = s.gid;
    *(u16 *)(o + 28) = (u16)s.mode;
    *(u64 *)(o + 32) = s.ino;
    *(i64 *)(o + 40) = s.size;
    *(i64 *)(o + 48) = s.blocks;
    // access, birth, change, modification
    i64 times[4][2] = {{s.atime, s.atime_ns}, {s.ctime, s.ctime_ns}, {s.ctime, s.ctime_ns}, {s.mtime, s.mtime_ns}};
    for (int i = 0; i < 4; i++) {
        *(i64 *)(o + 64 + i * 16) = times[i][0];
        *(u32 *)(o + 72 + i * 16) = (u32)times[i][1];
    }
    *(u32 *)(o + 136) = (u32)(s.dev >> 8);
    *(u32 *)(o + 140) = (u32)(s.dev & 255);
    return 0;
}

static i64 seek(File &f, i64 offset, u64 from) {
    enum { SET, CURRENT, END };

    if (f.kind == File::Dir) {
        if (offset == 0 && from == SET) {
            f.entries.clear();
            f.entry = 0;
            return 0;
        }
        if (from == CURRENT) return f.entry;
        f.entry = std::min<size_t>(offset, f.entries.size());
        return f.entry;
    }
    if (f.kind == File::Mem) {
        f.count = from == SET ? offset : from == CURRENT ? f.count + offset : f.size + offset;
        return f.count;
    }
    if (f.kind != File::Disk) return f.kind == File::Null ? 0 : -E_SPIPE;
    if (from > END) return -E_INVAL;
    LARGE_INTEGER d, r;
    d.QuadPart = offset;
    return SetFilePointerEx(f.h, d, &r, (DWORD)from) ? r.QuadPart : -E_INVAL;
}

static i64 resize(File &f, u64 size) {
    if (f.kind == File::Mem) {
        u64 room = page_up(size);
        HANDLE s =
            CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_EXECUTE_READWRITE, (DWORD)(room >> 32), (DWORD)room, 0);
        if (!s) return -E_NOMEM;
        if (f.section) {
            void *x = MapViewOfFile(f.section, FILE_MAP_READ, 0, 0, 0), *y = MapViewOfFile(s, FILE_MAP_WRITE, 0, 0, 0);
            if (x && y) memcpy(y, x, std::min(f.size, size));
            if (x) UnmapViewOfFile(x);
            if (y) UnmapViewOfFile(y);
            CloseHandle(f.section);
        }
        f.section = s;
        f.size = size;
        return 0;
    }
    FILE_END_OF_FILE_INFO i;
    i.EndOfFile.QuadPart = size;
    return SetFileInformationByHandle(f.h, FileEndOfFileInfo, &i, sizeof i) ? 0 : -errno_of(GetLastError());
}

static i64 truncate(const char *name, u64 size) {
    std::string abs;
    FileP f;
    int e = at_path(AT_FDCWD_, name, abs);
    if (!e) f = open_mac(abs, O_RDWR_, 0, e);
    return f ? resize(*f, size) : -e;
}

// getdents64(): as many of a folder's entries as fit
static i64 read_entries(File &f, u8 *to, u64 room) {
    if (f.kind != File::Dir) return -E_NOTDIR;
    if (f.entries.empty()) list_dir(f);
    u8 *p = to, *end = p + room;
    for (; f.entry < f.entries.size(); f.entry++) {
        auto &e = f.entries[f.entry];
        size_t len = (19 + e.first.size() + 1 + 7) & ~7ull;
        if (p + len > end) break;
        *(u64 *)p = e.second.first ? e.second.first : 1;
        *(u64 *)(p + 8) = f.entry + 1;
        *(u16 *)(p + 16) = (u16)len;
        p[18] = e.second.second;
        memcpy(p + 19, e.first.c_str(), e.first.size() + 1);
        p += len;
    }
    i64 n = p - to;
    return n || f.entry >= f.entries.size() ? n : -E_INVAL;
}

static i64 rename_at(int from_fd, u64 from_name, int to_fd, u64 to_name, bool exclusive) {
    std::string from, to;
    int e = path_at(from_fd, from_name, false, from);
    if (!e) e = path_at(to_fd, to_name, false, to);
    if (e) return -e;
    std::wstring a = to_windows(from), b = to_windows(to);
    DWORD seen = 0;
    for (auto *w : {&a, &b})
        if (DWORD x = win_attributes(*w); x != INVALID_FILE_ATTRIBUTES) seen |= x;
    i64 r = win_move(a, b, !exclusive) ? 0 : -errno_of(GetLastError());
    if (seen & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) links_changed();
    return r;
}

static i64 link_at(int from_fd, u64 from_name, int to_fd, u64 to_name, bool follow) {
    std::string from, to;
    int e = path_at(from_fd, from_name, follow, from);
    if (!e) e = path_at(to_fd, to_name, false, to);
    return e ? -e : win_hard_link(to_windows(to), to_windows(from)) ? 0 : -errno_of(GetLastError());
}

static i64 symlink_at(const char *target, int dirfd, u64 name) {
    std::string path;
    if (int e = path_at(dirfd, name, false, path)) return -e;
    i64 r = make_link(to_windows(path), target) ? 0 : -errno_of(GetLastError());
    links_changed();
    return r;
}

static i64 make_folder(int dirfd, u64 name) {
    std::string path;
    if (int e = path_at(dirfd, name, false, path)) return -e;
    // A name with strange characters comes from a mistake: a report of who made it helps to find that
    if (path.starts_with("/Users/") && std::any_of(path.begin(), path.end(), [](u8 c) { return c < 32 || c > 126; })) {
        fprintf(stderr, "cider: process %d %s makes the folder %s\n", my_pid, exe_path.c_str(), path.c_str());
        if (where_from) where_from();
    }
    return win_folder(to_windows(path)) ? 0 : -errno_of(GetLastError());
}

static i64 remove_at(int dirfd, u64 name, bool folder) {
    std::string path;
    int e = path_at(dirfd, name, false, path);
    return e ? -e : remove_path(path, folder);
}

// Where a link in /proc points to; 0: that is none of them
static int proc_link(const std::string &path, std::string &target) {
    if (path == "/proc/self/exe") {
        target = exe_path;
    } else if (path == "/proc/self/cwd") {
        target = cwd;
    } else if (path.rfind("/proc/", 0) == 0 && path.ends_with("/exe")) {
        target = proc_exe(atoi(path.c_str() + 6));
        if (target.empty()) return -E_NOENT;
    } else if (path.rfind("/proc/self/fd/", 0) == 0) {
        FileP f = fd_get(atoi(path.c_str() + 14));
        if (!f) return -E_NOENT;
        target = f->path;
    } else {
        return 0;
    }
    return 1;
}

static i64 readlink_at(int dirfd, const char *name, void *to, u64 room) {
    std::string abs, path, target;
    int e = at_path(dirfd, name, abs);
    int proc = proc_link(abs, target);
    if (proc < 0) return proc;
    if (!proc) {
        if (!e) e = resolve(abs, false, path);
        if (auto m = made_up_links.find(path); !e && m != made_up_links.end()) {
            target = m->second;
        } else {
            HANDLE h = e ? INVALID_HANDLE_VALUE : open_reparse(to_windows(path));
            if (!e && h == INVALID_HANDLE_VALUE) e = errno_of(GetLastError());
            if (!e && !read_link(h, target)) e = E_INVAL;
            if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
            if (e) return -e;
        }
    }
    i64 n = std::min<u64>(target.size(), room);
    memcpy(to, target.data(), n);
    return n;
}

// readlinkat() without a name: the link that the descriptor is
static i64 readlink_open(int fd, void *to, u64 room) {
    std::string target;
    FileP f = fd_get(fd);
    if (!f || !read_link(f->h, target)) return -E_INVAL;
    i64 n = std::min<u64>(target.size(), room);
    memcpy(to, target.data(), n);
    return n;
}

// Only "read only" exists here
static i64 chmod_at(int dirfd, u64 name, u64 mode) {
    std::string path;
    if (int e = path_at(dirfd, name, true, path)) return -e;
    std::wstring w = to_windows(path);
    DWORD at = win_attributes(w);
    if (at == INVALID_FILE_ATTRIBUTES) return -E_NOENT;
    if (!(at & FILE_ATTRIBUTE_DIRECTORY))
        win_set_attributes(w, mode & 0200 ? at & ~FILE_ATTRIBUTE_READONLY : at | FILE_ATTRIBUTE_READONLY);
    return 0;
}

// utimensat(): without a name, of the descriptor itself; without times, now
static i64 set_times(int dirfd, u64 name, const i64 *times, bool follow) {
    constexpr i64 NOW = 0x3fffffff, OMIT = 0x3ffffffe; // instead of nanoseconds
    std::string path;
    FileP f;
    if (!name) {
        f = fd_get(dirfd);
        if (!f) return -E_BADF;
        path = f->path;
    } else if (int e = path_at(dirfd, name, follow, path)) {
        return -e;
    }
    HANDLE h = 0;
    if (!boxed) {
        h = CreateFileW(to_windows(path).c_str(), FILE_WRITE_ATTRIBUTES, 7, 0, OPEN_EXISTING,
                        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, 0);
        if (h == INVALID_HANDLE_VALUE) return -errno_of(GetLastError());
    }
    FILETIME now, t[2], *p[2] = {t, t + 1}; // read, written
    GetSystemTimeAsFileTime(&now);
    t[0] = t[1] = now;
    for (int i = 0; times && i < 2; i++) {
        if (times[i * 2 + 1] == OMIT) {
            p[i] = 0;
        } else if (times[i * 2 + 1] != NOW) {
            i64 v = times[i * 2] * 10000000 + times[i * 2 + 1] / 100 + UNIX_EPOCH;
            t[i] = {(DWORD)v, (DWORD)(v >> 32)};
        }
    }
    if (boxed) {
        u64 read = p[0] ? *(u64 *)p[0] : 0, written = p[1] ? *(u64 *)p[1] : 0;
        return note_change(asked(broker(F_TIMES, to_windows(path), read, written, 0, 0, 0)))
                   ? 0
                   : -errno_of(GetLastError());
    }
    i64 r = SetFileTime(h, 0, p[0], p[1]) ? 0 : -errno_of(GetLastError());
    CloseHandle(h);
    return r;
}

// statfs(): the same for every file
static i64 disk_space(u64 *s) {
    ULARGE_INTEGER avail, total, free;
    if (boxed) {
        static std::mutex lock;
        static u64 o[4] = {}, when;
        std::lock_guard g(lock);
        if (!when || clock_ns(1) - when > 1000000000) {
            broker(F_SPACE, root, 0, 0, 0, 0, o);
            when = clock_ns(1);
        }
        avail.QuadPart = o[0];
        total.QuadPart = o[1];
        free.QuadPart = o[2];
    } else {
        GetDiskFreeSpaceExW(root.c_str(), &avail, &total, &free);
    }
    memset(s, 0, 120);
    s[0] = 0xEF53; // ext4
    s[1] = 4096;
    s[2] = total.QuadPart / 4096;
    s[3] = free.QuadPart / 4096;
    s[4] = avail.QuadPart / 4096;
    s[5] = 1u << 30; // files, and how many more there may be
    s[6] = 1u << 29;
    s[7] = 1;
    s[8] = 255; // letters in a name
    s[9] = 4096;
    return 0;
}

// Extended attributes are NTFS streams of the file. Linux' twelve calls: set, get, list, remove; each by path, by path
// without following a link, by descriptor.
static i64 attribute_call(u32 nr, const u64 *a) {
    enum { SET, GET, LIST, REMOVE };

    enum { FOLLOW, LINK, OPEN };

    int what = (nr - NR_setxattr) / 3, how = (nr - NR_setxattr) % 3;
    std::string path;
    if (how == OPEN) {
        FileP f = fd_get((int)a[0]);
        if (!f) return -E_BADF;
        if (f->kind != File::Disk && f->kind != File::Dir)
            return what == LIST ? 0 : what == SET ? -E_OPNOTSUPP : -E_NODATA;
        path = f->path;
    } else if (int e = path_at(AT_FDCWD_, a[0], how == FOLLOW, path)) {
        return -e;
    }
    std::wstring file = to_windows(path);
    const char *name = (char *)a[1];
    switch (what) {
    case SET: return attribute_set(file, name, (void *)a[2], a[3], (int)a[4]);
    case GET: return attribute_get(file, name, (void *)a[2], a[3]);
    case LIST: return attribute_list(file, (char *)a[1], a[2]);
    default: return attribute_remove(file, name);
    }
}

static i64 file_ioctl(File &f, u64 what, u64 to) {
    if (what == IOCTL_NONBLOCK) {
        f.flags = *(int *)to ? f.flags | O_NONBLOCK_ : f.flags & ~O_NONBLOCK_;
        return 0;
    }
    DWORD m;
    bool terminal = f.kind == File::Stream && GetConsoleMode(f.h, &m);
    if (!terminal) return -E_NOTTY;
    if (what == IOCTL_WINDOW_SIZE) {
        CONSOLE_SCREEN_BUFFER_INFO i;
        if (!GetConsoleScreenBufferInfo(f.h, &i)) return -E_NOTTY;
        u16 *w = (u16 *)to;
        w[0] = i.srWindow.Bottom - i.srWindow.Top + 1;
        w[1] = i.srWindow.Right - i.srWindow.Left + 1;
        w[2] = w[3] = 0;
        return 0;
    }
    if (what == IOCTL_TERMINAL_GET) {
        memset((void *)to, 0, 36);
        u32 *t = (u32 *)to; // as an ordinary terminal has them: input, output, control and local flags
        t[0] = 0x500;
        t[1] = 5;
        t[2] = 0xbf;
        t[3] = 0x8a3b;
        return 0;
    }
    return what >= IOCTL_TERMINAL_SET && what <= IOCTL_TERMINAL_SET_FLUSH ? 0 : -E_NOTTY;
}

bool files_syscall(Thread *, u32 nr, const u64 *a, i64 &ret) {
    // The calls whose first argument is a descriptor
    auto on_fd = [&](auto fn) {
        FileP f = fd_get((int)a[0]);
        ret = f ? fn(*f) : -E_BADF;
        return true;
    };
    switch (nr) {
    case NR_read: return on_fd([&](File &f) { return file_read(f, (void *)a[1], a[2], -1); });
    case NR_write: return on_fd([&](File &f) { return file_write(f, (void *)a[1], a[2], -1); });
    case NR_pread64: return on_fd([&](File &f) { return file_read(f, (void *)a[1], a[2], a[3]); });
    case NR_pwrite64: return on_fd([&](File &f) { return file_write(f, (void *)a[1], a[2], a[3]); });
    case NR_readv: return on_fd([&](File &f) { return transfer(f, (IoVec *)a[1], a[2], false, -1); });
    case NR_writev: return on_fd([&](File &f) { return transfer(f, (IoVec *)a[1], a[2], true, -1); });
    case NR_preadv: return on_fd([&](File &f) { return transfer(f, (IoVec *)a[1], a[2], false, a[3]); });
    case NR_pwritev: return on_fd([&](File &f) { return transfer(f, (IoVec *)a[1], a[2], true, a[3]); });
    case NR_open: ret = open_at(AT_FDCWD_, a[0], (int)a[1], (int)a[2]); return true;
    case NR_openat: ret = open_at((int)a[0], a[1], (int)a[2], (int)a[3]); return true;
    case NR_openat2: {
        u64 *how = (u64 *)a[2]; // {flags, mode, ...}
        ret = open_at((int)a[0], a[1], (int)how[0], (int)how[1]);
        return true;
    }
    case NR_close: ret = fd_close((int)a[0]); return true;
    case NR_stat: ret = -stat_path(AT_FDCWD_, (char *)a[0], 0, (LinuxStat *)a[1]); return true;
    case NR_lstat: ret = -stat_path(AT_FDCWD_, (char *)a[0], AT_SYMLINK_NOFOLLOW_, (LinuxStat *)a[1]); return true;
    case NR_statx: ret = statx((int)a[0], (char *)a[1], (int)a[2], (u8 *)a[4]); return true;
    case NR_newfstatat: ret = -stat_path((int)a[0], (char *)a[1], (int)a[3], (LinuxStat *)a[2]); return true;
    case NR_fstat: return on_fd([&](File &f) { return -stat_file(f, (LinuxStat *)a[1]); });
    case NR_lseek: return on_fd([&](File &f) { return seek(f, a[1], a[2]); });
    case NR_access:
    case NR_faccessat:
    case NR_faccessat2: {
        LinuxStat s;
        ret = nr == NR_access ? -stat_path(AT_FDCWD_, (char *)a[0], 0, &s)
                              : -stat_path((int)a[0], (char *)a[1], nr == NR_faccessat2 ? (int)a[3] : 0, &s);
        return true;
    }
    case NR_dup: {
        FileP f = fd_get((int)a[0]);
        ret = f ? fd_put(f, false) : -E_BADF;
        return true;
    }
    case NR_dup2:
    case NR_dup3: {
        FileP f = fd_get((int)a[0]);
        if (!f) {
            ret = -E_BADF;
            return true;
        }
        if (a[0] != a[1]) fd_place((int)a[1], f, nr == NR_dup3 && (a[2] & O_CLOEXEC_));
        ret = a[1];
        return true;
    }
    case NR_fcntl: ret = fd_control((int)a[0], a[1], a[2]); return true;
    case NR_flock: ret = 0; return true; // locks between processes are not kept
    case NR_fsync:
    case NR_fdatasync:
        return on_fd([&](File &f) -> i64 {
            if (f.kind == File::Disk) FlushFileBuffers(f.h);
            return 0;
        });
    case NR_truncate: ret = truncate((char *)a[0], a[1]); return true;
    case NR_ftruncate: return on_fd([&](File &f) { return resize(f, a[1]); });
    case NR_getdents64: return on_fd([&](File &f) { return read_entries(f, (u8 *)a[1], a[2]); });
    case NR_getcwd: {
        if (a[1] < cwd.size() + 1) {
            ret = -E_RANGE;
            return true;
        }
        memcpy((void *)a[0], cwd.c_str(), cwd.size() + 1);
        ret = cwd.size() + 1;
        return true;
    }
    case NR_chdir: {
        std::string path;
        int e = path_at(AT_FDCWD_, a[0], true, path);
        ret = e ? -e : -cwd_set(path);
        return true;
    }
    case NR_fchdir:
        return on_fd([&](File &f) -> i64 {
            if (f.kind != File::Dir) return -E_NOTDIR;
            cwd = f.path;
            return 0;
        });
    case NR_rename: ret = rename_at(AT_FDCWD_, a[0], AT_FDCWD_, a[1], false); return true;
    case NR_renameat: ret = rename_at((int)a[0], a[1], (int)a[2], a[3], false); return true;
    case NR_renameat2: ret = rename_at((int)a[0], a[1], (int)a[2], a[3], a[4] & 1); return true;
    case NR_mkdir: ret = make_folder(AT_FDCWD_, a[0]); return true;
    case NR_mkdirat: ret = make_folder((int)a[0], a[1]); return true;
    case NR_rmdir: ret = remove_at(AT_FDCWD_, a[0], true); return true;
    case NR_unlink: ret = remove_at(AT_FDCWD_, a[0], false); return true;
    case NR_unlinkat: ret = remove_at((int)a[0], a[1], a[2] & AT_REMOVEDIR_); return true;
    case NR_link: ret = link_at(AT_FDCWD_, a[0], AT_FDCWD_, a[1], false); return true;
    case NR_linkat: ret = link_at((int)a[0], a[1], (int)a[2], a[3], a[4] & AT_SYMLINK_FOLLOW_); return true;
    case NR_symlink: ret = symlink_at((char *)a[0], AT_FDCWD_, a[1]); return true;
    case NR_symlinkat: ret = symlink_at((char *)a[0], (int)a[1], a[2]); return true;
    case NR_readlink: ret = readlink_at(AT_FDCWD_, (char *)a[0], (void *)a[1], a[2]); return true;
    case NR_readlinkat:
        ret = *(char *)a[1] ? readlink_at((int)a[0], (char *)a[1], (void *)a[2], a[3])
                            : readlink_open((int)a[0], (void *)a[2], a[3]);
        return true;
    case NR_chmod: ret = chmod_at(AT_FDCWD_, a[0], a[1]); return true;
    case NR_fchmodat: ret = chmod_at((int)a[0], a[1], a[2]); return true;
    case NR_fchmod:
    case NR_fchown: return on_fd([](File &) -> i64 { return 0; });
    case NR_chown:
    case NR_lchown:
    case NR_fchownat: ret = 0; return true;
    case NR_umask: ret = umask_set((int)a[0]); return true;
    case NR_utimensat: ret = set_times((int)a[0], a[1], (i64 *)a[2], !(a[3] & AT_SYMLINK_NOFOLLOW_)); return true;
    case NR_statfs:
    case NR_fstatfs: ret = disk_space((u64 *)a[1]); return true;
    case NR_fallocate: return on_fd([&](File &f) -> i64 { return f.kind == File::Disk ? 0 : -E_INVAL; });
    case NR_fadvise64: ret = 0; return true;
    case NR_setxattr:
    case NR_lsetxattr:
    case NR_fsetxattr:
    case NR_getxattr:
    case NR_lgetxattr:
    case NR_fgetxattr:
    case NR_listxattr:
    case NR_llistxattr:
    case NR_flistxattr:
    case NR_removexattr:
    case NR_lremovexattr:
    case NR_fremovexattr: ret = attribute_call(nr, a); return true;
    case NR_memfd_create: ret = fd_put(memory_file((char *)a[0]), a[1] & 1); return true;
    case NR_ioctl: return on_fd([&](File &f) { return file_ioctl(f, a[1], a[2]); });
    }
    return false;
}
