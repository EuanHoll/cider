// What the parts of the files share: files.cpp (descriptors, opening, reading and writing), files_names.cpp (Mac names
// and links), files_windows.cpp (Windows' calls that take a name, and what they need not be asked), files_info.cpp
// (stat, folder lists), files_attributes.cpp (extended attributes) and files_calls.cpp (Linux' system calls).
#pragma once
#include "share.h"
#include <winioctl.h>

enum { ASK, THERE, NAMED, MISSING };

// stat() of Linux
struct LinuxStat {
    u64 dev, ino, nlink;
    u32 mode, uid, gid, pad;
    u64 rdev;
    i64 size, blksize, blocks;
    i64 atime, atime_ns, mtime, mtime_ns, ctime, ctime_ns;
    i64 unused[3];
};

// When a new site is opened, WebKit looks at every file of its cache and through the folders of every site that ever
// kept something: thousands of names one after the other, and a request for each would take most of a second. A
// folder's list has nearly all that is asked. So it is read when a second thing in it is asked for, or kept when
// WebKit reads it itself, and answers for a moment, until this process (nobody else writes there) makes, moves,
// removes or stamps something. What a list does not tell: how many links a file has, which matters for the blobs, and
// how large a file is that is being written.
struct Listed {
    bool read = false;
    u64 when = 0;
    std::unordered_map<std::wstring, FileInfo> files;
};

// files_names.cpp
extern std::string cwd;
std::string name_from_wide(const wchar_t *p, size_t n);
HANDLE open_reparse(const std::wstring &w);
bool make_link(const std::wstring &at, const std::string &target);
extern std::map<std::string, std::string> made_up_links;
int resolve(std::string path, bool follow, std::string &out);
int at_path(int dirfd, const char *p, std::string &abs);
bool is_socket(HANDLE h);

// files_windows.cpp
extern std::atomic<u32> folder_changes;
bool note_change(bool ok);
bool asked(i64 error);
HANDLE win_open(const std::wstring &w, DWORD access, DWORD how, DWORD flags);
KnownFile *known_file(const std::wstring &w);
DWORD win_attributes(const std::wstring &w);
bool win_set_attributes(const std::wstring &w, DWORD a);
bool win_move(const std::wstring &a, const std::wstring &b, bool replace);
bool win_hard_link(const std::wstring &at, const std::wstring &from);
extern std::atomic<u32> attribute_changes;
bool ask_info(const std::wstring &w, FileInfo &i);
bool seen_bare(const std::wstring &file);
int listable(const std::wstring &folder);
void list_add(Listed &l, FILE_ID_BOTH_DIR_INFO *e, u32 volume);
u32 volume_of(HANDLE h);
void list_keep(const std::wstring &folder, Listed &&l, u32 changes);
int from_list(const std::wstring &w, FileInfo &i);

// files_info.cpp
int stat_file(File &f, LinuxStat *s);
int stat_path(int dirfd, const char *p, int flags, LinuxStat *s);
void list_dir(File &f);

// files_attributes.cpp
i64 attribute_set(const std::wstring &file, const char *name, const void *p, u64 n, int flags);
i64 attribute_get(const std::wstring &file, const char *name, void *p, u64 n);
i64 attribute_list(const std::wstring &file, char *p, u64 n);
i64 attribute_remove(const std::wstring &file, const char *name);

// files.cpp
i64 fd_control(int fd, u64 what, u64 x);
i64 file_write(File &f, const void *buf, u64 n, i64 off);
