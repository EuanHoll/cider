// stat() and the lists of folders.
#include "files_state.h"

static void unix_time(FILETIME ft, i64 &s, i64 &ns) {
    i64 t = ((i64)ft.dwHighDateTime << 32 | ft.dwLowDateTime) - UNIX_EPOCH;
    if (t < 0) t = 0;
    s = t / 10000000;
    ns = t % 10000000 * 100;
}

static int stat_handle(HANDLE h, LinuxStat *s) {
    BY_HANDLE_FILE_INFORMATION i;
    if (!GetFileInformationByHandle(h, &i)) return errno_of(GetLastError());
    memset(s, 0, sizeof *s);
    s->dev = i.dwVolumeSerialNumber;
    s->ino = (u64)i.nFileIndexHigh << 32 | i.nFileIndexLow;
    s->nlink = i.nNumberOfLinks;
    s->size = (i64)i.nFileSizeHigh << 32 | i.nFileSizeLow;
    std::string t;
    if ((i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && read_link(h, t)) {
        s->mode = 0120777;
        s->size = t.size();
    } else if ((i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && is_socket(h)) {
        s->mode = 0140755;
    } else if (i.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
        s->mode = 040755;
        s->nlink = 2;
        s->size = 4096;
    } else {
        s->mode = 0100000 | (i.dwFileAttributes & FILE_ATTRIBUTE_READONLY ? 0555 : 0755);
    }
    s->uid = 501;
    s->gid = 20;
    s->blksize = 4096;
    s->blocks = (s->size + 511) / 512;
    unix_time(i.ftLastAccessTime, s->atime, s->atime_ns);
    unix_time(i.ftLastWriteTime, s->mtime, s->mtime_ns);
    s->ctime = s->mtime;
    s->ctime_ns = s->mtime_ns;
    return 0;
}

// The same with one call to Windows instead of four; false for links and where Windows is too old for it.
static bool stat_name(const std::wstring &w, LinuxStat *s, int &error) {
    FileInfo i;
    static auto get = (BOOL(WINAPI *)(const wchar_t *, int, void *, u32))GetProcAddress(
        GetModuleHandleW(L"kernelbase.dll"), "GetFileInformationByName");
    if (!get && !boxed) return false;
    int listed = boxed ? from_list(w, i) : ASK;
    if (listed == MISSING) {
        error = E_NOENT;
        return true;
    }
    if (KnownFile *k = boxed ? known_file(w) : nullptr; k && k->whole) {
        if (k->error) {
            error = E_NOENT;
            return true;
        }
        i = k->i;
    } else if (!(boxed ? listed == THERE || ask_info(w, i) : get(w.c_str(), 3, &i, sizeof i))) {
        DWORD e = GetLastError();
        if (e != ERROR_FILE_NOT_FOUND && e != ERROR_PATH_NOT_FOUND) return false;
        error = E_NOENT;
        return true;
    }
    if (i.attributes & FILE_ATTRIBUTE_REPARSE_POINT) return false;
    bool dir = i.attributes & FILE_ATTRIBUTE_DIRECTORY;
    memset(s, 0, sizeof *s);
    s->dev = (u32)i.volume;
    s->ino = i.id;
    s->nlink = dir ? 2 : i.links;
    s->size = dir ? 4096 : i.size;
    s->mode = dir ? 040755 : 0100000 | (i.attributes & FILE_ATTRIBUTE_READONLY ? 0555 : 0755);
    s->uid = 501;
    s->gid = 20;
    s->blksize = 4096;
    s->blocks = (s->size + 511) / 512;
    unix_time(i.read, s->atime, s->atime_ns);
    unix_time(i.written, s->mtime, s->mtime_ns);
    s->ctime = s->mtime;
    s->ctime_ns = s->mtime_ns;
    error = 0;
    return true;
}

int stat_file(File &f, LinuxStat *s) {
    if (f.kind == File::Disk || f.kind == File::Dir && f.h != INVALID_HANDLE_VALUE) return stat_handle(f.h, s);
    memset(s, 0, sizeof *s);
    s->dev = 5;
    s->ino = (u64)&f >> 4;
    s->nlink = 1;
    s->uid = 501;
    s->gid = 20;
    s->blksize = 4096;
    s->mode = 020666;
    s->rdev = 0x103;
    if (f.kind == File::Dir) {
        s->mode = 040555;
        s->rdev = 0;
    }
    if (f.kind == File::Mem) {
        s->mode = 0100600;
        s->size = f.size;
        if (f.id) s->ino = f.id;
    }
    if (f.kind == File::Event || f.kind == File::Epoll) s->mode = 0600;
    if (f.kind == File::Rpc || f.kind == File::Socket || f.kind == File::Inet) s->mode = 0140777;
    if (f.kind == File::Stream) {
        DWORD t = GetFileType(f.h);
        if (t == FILE_TYPE_DISK) return stat_handle(f.h, s);
        s->mode = t == FILE_TYPE_CHAR ? 020620 : 010600;
    }
    return 0;
}

int stat_path(int dirfd, const char *p, int flags, LinuxStat *s) {
    if (p && !*p && (flags & AT_EMPTY_PATH_)) {
        FileP f = fd_get(dirfd);
        return f ? stat_file(*f, s) : E_BADF;
    }
    std::string abs, path;
    int e;
    if ((e = at_path(dirfd, p, abs))) return e;
    if (abs.rfind("/dev/", 0) == 0 || abs.rfind("/proc/", 0) == 0) {
        FileP f = open_mac(abs, O_PATH_, 0, e);
        return f ? stat_file(*f, s) : e;
    }
    if ((e = resolve(abs, !(flags & AT_SYMLINK_NOFOLLOW_), path))) return e;
    if (path.ends_with("/etc/resolv.conf")) {
        FileP f = open_mac(path, 0, 0, e);
        return f ? stat_file(*f, s) : e;
    }
    std::wstring w = to_windows(path);
    if (stat_name(w, s, e)) return e;
    HANDLE h = open_reparse(w);
    if (h == INVALID_HANDLE_VALUE) return errno_of(GetLastError());
    e = stat_handle(h, s);
    CloseHandle(h);
    return e;
}

void list_dir(File &f) {
    alignas(8) u8 buf[65536];
    f.entries.clear();
    f.entry = 0;
    std::wstring w = boxed ? to_windows(f.path) : L"";
    bool keep = boxed && listable(w) == 2;
    Listed l;
    u32 changes = folder_changes, volume = keep ? volume_of(f.h) : 0;
    l.when = clock_ns(1);
    FILE_INFO_BY_HANDLE_CLASS c = FileIdBothDirectoryRestartInfo;
    while (GetFileInformationByHandleEx(f.h, c, buf, sizeof buf)) {
        c = FileIdBothDirectoryInfo;
        for (auto *e = (FILE_ID_BOTH_DIR_INFO *)buf;; e = (FILE_ID_BOTH_DIR_INFO *)((u8 *)e + e->NextEntryOffset)) {
            bool link = (e->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
                        (e->EaSize == IO_REPARSE_TAG_LX_SYMLINK || e->EaSize == IO_REPARSE_TAG_SYMLINK);
            f.entries.push_back({name_from_wide(e->FileName, e->FileNameLength / 2),
                                 {(u64)e->FileId.QuadPart, (u8)(link                                           ? 10
                                                                : e->FileAttributes & FILE_ATTRIBUTE_DIRECTORY ? 4
                                                                                                               : 8)}});
            if (keep) list_add(l, e, volume);
            if (!e->NextEntryOffset) break;
        }
    }
    if (keep && GetLastError() == ERROR_NO_MORE_FILES) list_keep(w, std::move(l), changes);
}
