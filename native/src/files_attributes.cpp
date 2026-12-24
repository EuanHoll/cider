// Extended attributes: each is an NTFS stream of its file.
#include "files_state.h"

// ---- extended attributes ----
static const wchar_t STREAM[] = L"cider."; // before their names, to tell them from the streams of Windows

static std::wstring stream_of(const std::wstring &file, const char *name) {
    std::wstring w = file + L":" + STREAM;
    char hex[4];
    for (const u8 *c = (const u8 *)name; *c; c++) {
        if (*c < 32 || *c > 126 || strchr("%:/\\*?\"<>|", *c)) {
            snprintf(hex, 4, "%%%02X", *c);
            for (char *h = hex; *h; h++)
                w += *h;
        } else {
            w += *c;
        }
    }
    return w;
}

static HANDLE stream_open(const std::wstring &w, DWORD access, DWORD how) {
    return win_open(w, access, how, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT);
}

// No file, or only no such attribute
static i64 stream_error(const std::wstring &file) {
    DWORD e = GetLastError();
    if (e != ERROR_FILE_NOT_FOUND) return -errno_of(e);
    return win_attributes(file) == INVALID_FILE_ATTRIBUTES ? -E_NOENT : -E_NODATA;
}

// The file's own time stays
static void stream_quietly(HANDLE h) {
    FILETIME keep = {0xffffffff, 0xffffffff};
    SetFileTime(h, 0, 0, &keep);
}

i64 attribute_set(const std::wstring &file, const char *name, const void *p, u64 n, int flags) {
    attribute_changes++;
    if (win_attributes(file) == INVALID_FILE_ATTRIBUTES) return -E_NOENT; // else Windows makes the file
    HANDLE h = stream_open(stream_of(file, name), GENERIC_WRITE | FILE_WRITE_ATTRIBUTES,
                           flags & 1   ? CREATE_NEW
                           : flags & 2 ? OPEN_EXISTING
                                       : OPEN_ALWAYS);
    if (h == INVALID_HANDLE_VALUE)
        return flags & 1 && GetLastError() == ERROR_FILE_EXISTS ? -E_EXIST : stream_error(file);
    stream_quietly(h);
    vm_touch(p, n);
    DWORD done;
    i64 r = WriteFile(h, p, (DWORD)n, &done, 0) && SetEndOfFile(h) ? 0 : -errno_of(GetLastError());
    CloseHandle(h);
    // The Mac's mark for "from the internet": Windows has its own, and warns before such a program is started
    if (!r && !strcmp(name, "user.com.apple.quarantine")) {
        if (h = stream_open(file + L":Zone.Identifier", GENERIC_WRITE | FILE_WRITE_ATTRIBUTES, CREATE_ALWAYS);
            h != INVALID_HANDLE_VALUE) {
            static const char zone[] = "[ZoneTransfer]\r\nZoneId=3\r\n";
            stream_quietly(h);
            WriteFile(h, zone, sizeof zone - 1, &done, 0);
            CloseHandle(h);
        }
    }
    return r;
}

i64 attribute_get(const std::wstring &file, const char *name, void *p, u64 n) {
    if (auto *k = known_file(file); k && k->bare) return -E_NODATA;
    if (seen_bare(file)) return -E_NODATA;
    HANDLE h = stream_open(stream_of(file, name), GENERIC_READ, OPEN_EXISTING);
    if (h == INVALID_HANDLE_VALUE) return stream_error(file);
    LARGE_INTEGER size{};
    GetFileSizeEx(h, &size);
    DWORD done = 0;
    i64 r = size.QuadPart;
    if (n && (u64)r > n)
        r = -E_RANGE;
    else if (n && (vm_touch(p, r), !ReadFile(h, p, (DWORD)r, &done, 0)))
        r = -errno_of(GetLastError());
    CloseHandle(h);
    return r;
}

i64 attribute_list(const std::wstring &file, char *p, u64 n) {
    if (auto *k = known_file(file); k && k->bare) return 0;
    HANDLE h =
        win_open(file, FILE_READ_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT);
    if (h == INVALID_HANDLE_VALUE) return -errno_of(GetLastError());
    std::string all;
    size_t skip = 1 + wcslen(STREAM);
    std::vector<u64> room(512);
    bool ok;
    while (!(ok = GetFileInformationByHandleEx(h, FileStreamInfo, room.data(), (DWORD)room.size() * 8)) &&
           GetLastError() == ERROR_MORE_DATA && room.size() < 1 << 20)
        room.resize(room.size() * 4);
    CloseHandle(h);
    for (auto *s = (FILE_STREAM_INFO *)room.data(); ok; s = (FILE_STREAM_INFO *)((u8 *)s + s->NextEntryOffset)) {
        std::wstring name(s->StreamName, s->StreamNameLength / 2);
        if (name.size() > skip && !name.compare(1, skip - 1, STREAM)) {
            for (size_t i = skip; i < name.size() && name[i] != ':'; i++) {
                if (name[i] == '%') {
                    all += (char)wcstoul(name.substr(i + 1, 2).c_str(), 0, 16);
                    i += 2;
                } else {
                    all += (char)name[i];
                }
            }
            all += '\0';
        }
        if (!s->NextEntryOffset) break;
    }
    if (n && all.size() > n) return -E_RANGE;
    if (n) memcpy(p, all.data(), all.size());
    return all.size();
}

i64 attribute_remove(const std::wstring &file, const char *name) {
    if (boxed) return win_remove(stream_of(file, name), false) ? 0 : stream_error(file);
    HANDLE h = stream_open(stream_of(file, name), DELETE | FILE_WRITE_ATTRIBUTES, OPEN_EXISTING);
    if (h == INVALID_HANDLE_VALUE) return stream_error(file);
    stream_quietly(h);
    FILE_DISPOSITION_INFO gone = {TRUE};
    i64 r = SetFileInformationByHandle(h, FileDispositionInfo, &gone, sizeof gone) ? 0 : -errno_of(GetLastError());
    CloseHandle(h);
    return r;
}
