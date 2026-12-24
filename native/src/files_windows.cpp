// What is done to files by their names. A process that is shut in (sandbox.cpp) may not; the server does it for it, if
// it may, and what it said about a file or a folder is kept here for a while.
#include "files_state.h"
#include <unordered_set>

// This process has made, moved or removed something
std::atomic<u32> folder_changes{0};

bool note_change(bool ok) {
    if (ok) folder_changes++;
    return ok;
}

bool asked(i64 error) {
    if (error) SetLastError((DWORD)error);
    return !error;
}

static bool listed_full(const std::wstring &w);

HANDLE win_open(const std::wstring &w, DWORD access, DWORD how, DWORD flags) {
    if (!boxed) return CreateFileW(w.c_str(), access, 7, 0, how, flags, 0);
    u64 o[4];
    if (FileInfo i; how == OPEN_EXISTING && from_list(w, i) == MISSING)
        return SetLastError(ERROR_FILE_NOT_FOUND), INVALID_HANDLE_VALUE;
    bool ok = asked(broker(F_OPEN, w, access, how, flags, 0, o));
    if (how != OPEN_EXISTING) folder_changes++;
    return ok ? (HANDLE)o[0] : INVALID_HANDLE_VALUE;
}

HANDLE file_open(const std::wstring &w, DWORD access, DWORD how) { return win_open(w, access, how, 0); }

// What the server told somebody before
Known *known_files;

KnownFile *known_file(const std::wstring &w) {
    if (!known_files) return nullptr;
    if (w.starts_with(L"\\\\?\\")) return known_files->find(w, Known::hash(w));
    std::wstring x = L"\\\\?\\" + w;
    return known_files->find(x, Known::hash(x));
}

// That something is a folder is asked again and again, on the way to each file in it; for a moment the last answers
// do, until this process moves or removes something.
static struct {
    std::mutex lock;
    std::unordered_map<std::wstring, DWORD> is;
    u32 changes = 0;
    u64 when = 0;
} folders;

static DWORD folder_known(const std::wstring &w, DWORD told = 0) {
    std::lock_guard g(folders.lock);
    u64 now = GetTickCount64();
    if (folders.changes != folder_changes || now - folders.when > 300) {
        folders.is.clear();
        folders.changes = folder_changes;
        folders.when = now;
    }
    if (told) {
        if (told & FILE_ATTRIBUTE_DIRECTORY && !(told & FILE_ATTRIBUTE_REPARSE_POINT)) folders.is[w] = told;
        return 0;
    }
    auto f = folders.is.find(w);
    return f == folders.is.end() ? 0 : f->second;
}

DWORD win_attributes(const std::wstring &w) {
    if (!boxed) return GetFileAttributesW(w.c_str());
    if (auto *k = known_file(w)) return k->error ? SetLastError(k->error), INVALID_FILE_ATTRIBUTES : k->i.attributes;
    if (DWORD a = folder_known(w)) return a;
    FileInfo i;
    if (int l = from_list(w, i))
        return l == MISSING ? SetLastError(ERROR_FILE_NOT_FOUND), INVALID_FILE_ATTRIBUTES : i.attributes;
    u64 o[4];
    if (!asked(broker(F_ATTRIBUTES, w, 0, 0, 0, 0, o))) return INVALID_FILE_ATTRIBUTES;
    folder_known(w, (DWORD)o[0]);
    return (DWORD)o[0];
}

bool win_set_attributes(const std::wstring &w, DWORD a) {
    return boxed ? note_change(asked(broker(F_SET_ATTRIBUTES, w, a, 0, 0, 0, 0))) : SetFileAttributesW(w.c_str(), a);
}

bool win_remove(const std::wstring &w, bool folder) {
    if (boxed && folder && listed_full(w)) return SetLastError(ERROR_DIR_NOT_EMPTY), false;
    return boxed    ? note_change(asked(broker(F_REMOVE, w, folder, 0, 0, 0, 0)))
           : folder ? RemoveDirectoryW(w.c_str())
                    : DeleteFileW(w.c_str());
}

bool win_move(const std::wstring &a, const std::wstring &b, bool replace) {
    return boxed ? note_change(asked(broker(F_MOVE, a, (u64)b.data(), b.size() * 2, replace, 0, 0)))
                 : MoveFileExW(a.c_str(), b.c_str(), replace ? MOVEFILE_REPLACE_EXISTING : 0);
}

bool win_folder(const std::wstring &w) {
    return boxed ? note_change(asked(broker(F_FOLDER, w, 0, 0, 0, 0, 0))) : CreateDirectoryW(w.c_str(), 0);
}

bool win_hard_link(const std::wstring &at, const std::wstring &from) {
    return boxed ? note_change(asked(broker(F_HARD_LINK, at, (u64)from.data(), from.size() * 2, 0, 0, 0)))
                 : CreateHardLinkW(at.c_str(), from.c_str(), 0);
}

// After the state of a file Darling asks for a Mac flag of it, which hardly any file has. The server says so with the
// state: a request less, or two.
struct Seen {
    std::wstring file;
    bool bare;
    u32 changes;
    u64 when;
};

static thread_local Seen just_seen;

std::atomic<u32> attribute_changes{0};
static void folder_bare(const std::wstring &w, u32 changes);

bool ask_info(const std::wstring &w, FileInfo &i) {
    u64 o[4] = {};
    u32 changes = attribute_changes;
    if (!asked(broker(F_INFO, w, 0, 0, 0, (u64)&i, o))) return false;
    folder_known(w, i.attributes);
    just_seen.bare = o[1];
    if (o[1] && i.attributes & FILE_ATTRIBUTE_DIRECTORY) folder_bare(w, changes);
    if (o[1]) {
        just_seen.file = w;
        just_seen.changes = changes;
        just_seen.when = clock_ns(1);
    }
    return true;
}

// ask_info() has just said that this file has no attributes
bool seen_bare(const std::wstring &file) {
    return boxed && just_seen.bare && clock_ns(1) - just_seen.when < 2000000 &&
           just_seen.changes == attribute_changes && just_seen.file == file;
}

// bare: folders without attributes, until this process gives something one; big: read once and never again, as each
// change would make it be read anew
static struct {
    std::mutex lock;
    u32 changes = 0, attributes = 0;
    std::unordered_map<std::wstring, Listed> of;
    std::unordered_set<std::wstring> bare, big;
} lists;

// 1: records of the cache, 2: what sites have stored
int listable(const std::wstring &folder) {
    if (box_kind != BOX_NETWORK) return 0;
    if (size_t in = folder.find(L"\\WebKitCache\\"); in != folder.npos)
        return folder.find(L"\\Records", in) != folder.npos;
    for (const wchar_t *t : {L"\\WebsiteData", L"\\WebKit\\CacheStorage", L"\\Databases\\___IndexedDB"})
        if (folder.find(t) != folder.npos) return 2;
    return 0;
}

// With the lock
static Listed *list_of(const std::wstring &folder) {
    u64 now = clock_ns(1);
    if (lists.changes != folder_changes || lists.of.size() > 8192) {
        lists.of.clear();
        lists.changes = folder_changes;
    }
    auto l = lists.of.find(folder);
    if (l == lists.of.end()) return nullptr;
    if (now - l->second.when > 500000000) {
        lists.of.erase(l);
        return nullptr;
    }
    return &l->second;
}

void list_add(Listed &l, FILE_ID_BOTH_DIR_INFO *e, u32 volume) {
    FileInfo x = {(u64)e->FileId.QuadPart,
                  0,
                  {(DWORD)e->LastAccessTime.LowPart, (DWORD)e->LastAccessTime.HighPart},
                  {(DWORD)e->LastWriteTime.LowPart, (DWORD)e->LastWriteTime.HighPart},
                  0,
                  0,
                  (u64)e->EndOfFile.QuadPart,
                  e->FileAttributes,
                  0,
                  1};
    x.volume = volume;
    l.files[std::wstring(e->FileName, e->FileNameLength / 2)] = x;
}

u32 volume_of(HANDLE h) {
    BY_HANDLE_FILE_INFORMATION f = {};
    GetFileInformationByHandle(h, &f);
    return f.dwVolumeSerialNumber;
}

// `changes`: from before it was read
void list_keep(const std::wstring &folder, Listed &&l, u32 changes) {
    std::lock_guard g(lists.lock);
    list_of(folder);
    if (changes == lists.changes) {
        l.read = true;
        lists.of[folder] = std::move(l);
    }
}

// . and ..
static bool listed_full(const std::wstring &w) {
    if (listable(w) != 2) return false;
    std::lock_guard g(lists.lock);
    auto *l = list_of(w);
    return l && l->read && l->files.size() > 2;
}

// With the lock
static bool bare_there() {
    if (lists.attributes != attribute_changes || lists.bare.size() > 65536) {
        lists.bare.clear();
        lists.attributes = attribute_changes;
    }
    return true;
}

static void folder_bare(const std::wstring &w, u32 changes) {
    if (listable(w) != 2) return;
    std::lock_guard g(lists.lock);
    if (bare_there() && changes == lists.attributes) lists.bare.insert(w);
}

int from_list(const std::wstring &w, FileInfo &i) {
    size_t cut = w.rfind(L'\\');
    if (box_kind != BOX_NETWORK || cut == w.npos || w.find(L':', 7) != w.npos) return ASK;
    std::wstring folder = w.substr(0, cut), name = w.substr(cut + 1);
    int kind = listable(folder);
    if (!kind) return ASK;
    // Only for who asks for a second one there, which is certain for this name
    std::lock_guard g(lists.lock);
    if (lists.big.contains(folder)) return ASK;
    Listed *l = list_of(folder);
    if (!l) {
        l = &lists.of[folder];
        l->when = clock_ns(1);
        if (kind != 2 || name != L"origin") return ASK;
    }
    if (!l->read) {
        u64 o[4];
        Listed n;
        n.when = clock_ns(1);
        if (broker(F_OPEN, folder, FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES, OPEN_EXISTING,
                   FILE_FLAG_BACKUP_SEMANTICS, 0, o))
            return ASK;
        HANDLE h = (HANDLE)o[0];
        u32 volume = volume_of(h);
        std::vector<u64> b(8192);
        FILE_INFO_BY_HANDLE_CLASS c = FileIdBothDirectoryRestartInfo;
        for (; GetFileInformationByHandleEx(h, c, b.data(), (DWORD)b.size() * 8); c = FileIdBothDirectoryInfo) {
            for (auto *e = (FILE_ID_BOTH_DIR_INFO *)b.data();;
                 e = (FILE_ID_BOTH_DIR_INFO *)((u8 *)e + e->NextEntryOffset)) {
                list_add(n, e, volume);
                if (!e->NextEntryOffset) break;
            }
        }
        bool all = GetLastError() == ERROR_NO_MORE_FILES;
        CloseHandle(h);
        if (!all || lists.changes != folder_changes) return ASK;
        if (kind == 2 && n.files.size() > 500) {
            if (lists.big.size() < 4096) lists.big.insert(folder);
            lists.of.erase(folder);
            return ASK;
        }
        n.read = true;
        *l = std::move(n);
    }
    auto f = l->files.find(name);
    if (f == l->files.end()) return MISSING;
    i = f->second;
    if (i.attributes & FILE_ATTRIBUTE_REPARSE_POINT) return ASK;
    // These two are written once
    if (i.attributes & FILE_ATTRIBUTE_DIRECTORY) {
        if (kind != 2) return ASK;
        if (!bare_there() || !lists.bare.contains(w)) return NAMED;
    } else if (kind == 2 ? name != L"origin" && name != L"salt" : name.ends_with(L"-blob")) {
        return NAMED;
    }
    // (WebKit gives them no attributes)
    just_seen.bare = true;
    just_seen.file = w;
    just_seen.changes = attribute_changes;
    just_seen.when = clock_ns(1);
    return THERE;
}
