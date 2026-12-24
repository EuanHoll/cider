// What Safari's helpers may do that handle content from the web: the pages' (WebContent), the network's and the graphics one's. On a Mac they
// run in a sandbox, by WebKit's profiles (Source/WebKit/WebProcess/com.apple.WebProcess.sb.in and its likes). Here Windows shuts them in, as
// Chromium does it: a token with no rights at all, no child processes, no window system; and this server does for them what they still need,
// after looking whether they may. Who asks is known from the process, and what program that is from whoever started it: never from the process.
//
// A process starts with a second, less restricted token on its main thread, or Windows could not load its libraries. It connects to us, gets
// ready, and asks to be sealed (T_SEAL): from then on, before any Mac code has run, there is only the token without rights.
#include "server.h"
#include <unordered_set>
#include <winternl.h>
#include <sddl.h>
#include <aclapi.h>
#undef small
#include <bcrypt.h>
#include <io.h>
#pragma comment(lib, "advapi32.lib")

extern "C" LONG __stdcall NtSetInformationFile(HANDLE, IO_STATUS_BLOCK *, void *, ULONG, ULONG);
std::string user_name();

static bool say() { static bool on = GetEnvironmentVariableA("CIDER_SANDBOX_LOG", 0, 0) != 0; return on; }      // what was refused
static const char *kind_name(u32 b) { return b == BOX_PAGE ? "page" : b == BOX_NETWORK ? "network" : b == BOX_GPU ? "graphics" : "-"; }
void box_refused(Proc &p, const char *what, const std::string &which) {
    if (!say()) return; static std::mutex m; static std::map<std::string, int> seen; std::string t = std::string(kind_name(p.box)) + " " + what + " " + which;
    { std::lock_guard g(m); if (seen[t + std::to_string(p.pid)]++) return; } fprintf(stderr, "ciderserver: [sandbox] %d %s\n", p.pid, t.c_str());
}

// CIDER_SANDBOX=0: nobody is shut in; or a list of those who are: page,network,graphics
u32 box_of(const std::string &program) {
    static u32 on = [] { char v[64]; DWORD n = GetEnvironmentVariableA("CIDER_SANDBOX", v, sizeof v); if (!n || n >= sizeof v) return 1u << BOX_PAGE | 1u << BOX_NETWORK; u32 r = 0; for (u32 b : {BOX_PAGE, BOX_NETWORK, BOX_GPU}) if (strstr(v, kind_name(b))) r |= 1u << b; return r; }();
    std::string name = program.substr(program.rfind('/') + 1); u32 b = name.starts_with("com.apple.WebKit.WebContent") ? BOX_PAGE : name.starts_with("com.apple.WebKit.Networking") ? BOX_NETWORK : name.starts_with("com.apple.WebKit.GPU") ? BOX_GPU : BOX_NONE;
    return on >> b & 1 ? b : BOX_NONE;
}

// ---- starting one ----
struct Sids { std::vector<std::vector<u8>> own; std::vector<SID_AND_ATTRIBUTES> list; void add(PSID s) { u8 *p = (u8 *)s; own.emplace_back(p, p + GetLengthSid(s)); }
    void add(WELL_KNOWN_SID_TYPE t) { u8 b[SECURITY_MAX_SID_SIZE]; DWORD n = sizeof b; if (CreateWellKnownSid(t, 0, b, &n)) add((PSID)b); }
    SID_AND_ATTRIBUTES *get() { list.clear(); for (auto &s : own) list.push_back({s.data(), 0}); return list.data(); } };
template <class T> static std::vector<u8> token_info(HANDLE t, T what) { DWORD n = 0; GetTokenInformation(t, what, 0, 0, &n); std::vector<u8> b(n); GetTokenInformation(t, what, b.data(), n, &n); return b; }
static HANDLE own_token() { HANDLE t = 0; OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &t); return t; }
// The token that the process has for good. page: every group and the user only count where something is forbidden to them, and nothing is allowed that is not
// also allowed to "nobody": it opens no file, key, device, pipe, process or named object.
static HANDLE final_token(u32 box) {
    HANDLE t = own_token(), r = 0; auto g = token_info(t, TokenGroups), u = token_info(t, TokenUser), v = token_info(t, TokenPrivileges); Sids off, only; std::vector<LUID_AND_ATTRIBUTES> rights;
    auto *groups = (TOKEN_GROUPS *)g.data(); auto *priv = (TOKEN_PRIVILEGES *)v.data();
    for (DWORD i = 0; i < groups->GroupCount; i++) { DWORD a = groups->Groups[i].Attributes; if (a & (SE_GROUP_INTEGRITY | SE_GROUP_LOGON_ID)) continue; off.add(groups->Groups[i].Sid); }
    off.add(((TOKEN_USER *)u.data())->User.Sid); only.add(WinNullSid);
    for (DWORD i = 0; i < priv->PrivilegeCount; i++) rights.push_back(priv->Privileges[i]);
    if (!CreateRestrictedToken(t, 0, (DWORD)off.own.size(), off.get(), (DWORD)rights.size(), rights.data(), (DWORD)only.own.size(), only.get(), &r)) fprintf(stderr, "ciderserver: no token for a %s process (error %lu)\n", kind_name(box), GetLastError());
    CloseHandle(t); return r;
}
// graphics: what is open to every user of the computer, and nothing that is only the user's own: Windows' drivers open files and devices while they work, so nobody's rights would not do.
// (Not in the list: "Restricted", as Chromium has it. The user's part of the registry is open to that.) The log-on's own SID opens the desktop, and what the process makes itself.
static HANDLE graphics_token() {
    HANDLE t = own_token(), r = 0; auto g = token_info(t, TokenGroups), v = token_info(t, TokenPrivileges); Sids off, only; std::vector<LUID_AND_ATTRIBUTES> rights; PSID logon = nullptr; LUID walk; LookupPrivilegeValueW(0, L"SeChangeNotifyPrivilege", &walk);
    auto *groups = (TOKEN_GROUPS *)g.data(); auto *priv = (TOKEN_PRIVILEGES *)v.data();
    for (DWORD i = 0; i < groups->GroupCount; i++) { auto &x = groups->Groups[i]; if (x.Attributes & SE_GROUP_INTEGRITY) continue; if ((x.Attributes & SE_GROUP_LOGON_ID) == SE_GROUP_LOGON_ID) { logon = x.Sid; continue; } if (!IsWellKnownSid(x.Sid, WinWorldSid) && !IsWellKnownSid(x.Sid, WinBuiltinUsersSid) && !IsWellKnownSid(x.Sid, WinInteractiveSid)) off.add(x.Sid); }
    only.add(WinWorldSid); only.add(WinBuiltinUsersSid); if (logon) only.add(logon);
    for (DWORD i = 0; i < priv->PrivilegeCount; i++) if (memcmp(&priv->Privileges[i].Luid, &walk, sizeof walk)) rights.push_back(priv->Privileges[i]);
    if (!CreateRestrictedToken(t, 0, (DWORD)off.own.size(), off.get(), (DWORD)rights.size(), rights.data(), (DWORD)only.own.size(), only.get(), &r)) { fprintf(stderr, "ciderserver: no token for a graphics process (error %lu)\n", GetLastError()); CloseHandle(t); return 0; }
    // What it makes it has to be able to open again itself: Windows gives the log-on only the right to read there
    auto d = token_info(r, TokenDefaultDacl); EXPLICIT_ACCESSW e = {GENERIC_ALL, GRANT_ACCESS, NO_INHERITANCE, {nullptr, NO_MULTIPLE_TRUSTEE, TRUSTEE_IS_SID, TRUSTEE_IS_UNKNOWN, (LPWSTR)logon}};
    TOKEN_DEFAULT_DACL mine = {}; if (logon && !SetEntriesInAclW(1, &e, ((TOKEN_DEFAULT_DACL *)d.data())->DefaultDacl, &mine.DefaultDacl)) { SetTokenInformation(r, TokenDefaultDacl, &mine, sizeof mine); LocalFree(mine.DefaultDacl); }
    CloseHandle(t); return r;
}
// What Safari keeps of the user lies in the root, and that may be on a drive where Windows lets every user of the computer read, as it does on all but the first: then the graphics process could as well.
// So these folders are the user's alone. Done once: it stays with them, and what is made there later gets the same.
void close_folders(const std::wstring &root) {
    auto me = token_info(own_token(), TokenUser); LPWSTR text = nullptr; if (!ConvertSidToStringSidW(((TOKEN_USER *)me.data())->User.Sid, &text)) return;
    PSECURITY_DESCRIPTOR d = nullptr; ConvertStringSecurityDescriptorToSecurityDescriptorW((L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;" + std::wstring(text) + L")").c_str(), SDDL_REVISION_1, &d, 0); LocalFree(text); if (!d) return; BOOL there, by_default; PACL list = nullptr; GetSecurityDescriptorDacl(d, &there, &list, &by_default);
    for (const wchar_t *f : {L"\\Users", L"\\private\\var", L"\\private\\tmp", L"\\Library\\Keychains"}) {
        std::wstring w = root + f; PSECURITY_DESCRIPTOR had = nullptr; SECURITY_DESCRIPTOR_CONTROL c = 0; DWORD v = 0; if (GetNamedSecurityInfoW(w.c_str(), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, 0, 0, 0, 0, &had)) continue;
        GetSecurityDescriptorControl(had, &c, &v); LocalFree(had); if (c & SE_DACL_PROTECTED) continue;
        if (DWORD e = SetNamedSecurityInfoW(w.data(), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, 0, 0, list, 0)) fprintf(stderr, "ciderserver: other users can read %s (error %lu)\n", wide_to_utf8(w).c_str(), e);
    }
    LocalFree(d);
}
// A desktop for it alone, which nobody ever sees: it needs a window for OpenGL, and from there it finds no other program's windows and gets no picture of the screen.
static wchar_t *graphics_desktop() {
    static wchar_t name[60]; static HDESK desk = [] {
        SECURITY_ATTRIBUTES a = {sizeof a}; ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:(A;;GA;;;WD)S:(ML;;NW;;;LW)", SDDL_REVISION_1, &a.lpSecurityDescriptor, 0); swprintf(name, 60, L"cider-graphics-%lu", GetCurrentProcessId());
        HDESK d = CreateDesktopW(name, 0, 0, 0, GENERIC_ALL, &a); LocalFree(a.lpSecurityDescriptor); if (!d) fprintf(stderr, "ciderserver: no desktop for the graphics process (error %lu)\n", GetLastError()); return d; }();
    return desk ? name : nullptr;
}
// For the main thread until it is sealed: all the rights of the user, but a restricted token by its form, or the process above could not use it.
static HANDLE first_token() {
    HANDLE t = own_token(), r = 0, i = 0; auto g = token_info(t, TokenGroups), u = token_info(t, TokenUser); auto *groups = (TOKEN_GROUPS *)g.data(); Sids only; only.add(((TOKEN_USER *)u.data())->User.Sid); only.add(WinRestrictedCodeSid);
    for (DWORD k = 0; k < groups->GroupCount; k++) if (!(groups->Groups[k].Attributes & SE_GROUP_INTEGRITY)) only.add(groups->Groups[k].Sid);
    if (CreateRestrictedToken(t, 0, 0, 0, 0, 0, (DWORD)only.own.size(), only.get(), &r)) DuplicateTokenEx(r, TOKEN_IMPERSONATE | TOKEN_QUERY, 0, SecurityImpersonation, TokenImpersonation, &i);
    if (!i) fprintf(stderr, "ciderserver: no first token (error %lu)\n", GetLastError()); if (r) CloseHandle(r); CloseHandle(t); return i;
}
// Its Windows environment: what Windows' own libraries want, and our own switches. The user's may hold passwords and keys.
static std::wstring environment() {
    std::wstring r; wchar_t *all = GetEnvironmentStringsW();
    for (wchar_t *p = all; *p; p += wcslen(p) + 1) { std::wstring e = p; for (const wchar_t *n : {L"CIDER_", L"SystemRoot=", L"SystemDrive=", L"NUMBER_OF_PROCESSORS=", L"windir="}) if (!_wcsnicmp(e.c_str(), n, wcslen(n))) { r += e + L'\0'; break; } }
    FreeEnvironmentStringsW(all); r += L"CIDER_USER=" + utf8_to_wide(user_name()) + L'\0'; r += L'\0'; return r;       // it may not ask Windows whose it is
}
bool box_start(Proc &c, const wchar_t *exe, HANDLE job, PROCESS_INFORMATION &pi) {
    static HANDLE first = first_token(); static HANDLE all[4] = {0, final_token(BOX_PAGE), final_token(BOX_NETWORK), 0}; if (c.box == BOX_GPU && !all[BOX_GPU]) all[BOX_GPU] = graphics_token(); HANDLE last = all[c.box];
    if (!first || !last) return false;
    HANDLE own = CreateJobObjectW(0, 0); JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit = {}; limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION; limit.BasicLimitInformation.ActiveProcessLimit = 1;
    if (!own || !SetInformationJobObject(own, JobObjectExtendedLimitInformation, &limit, sizeof limit)) return false;
    JOBOBJECT_BASIC_UI_RESTRICTIONS ui = {JOB_OBJECT_UILIMIT_DESKTOP | JOB_OBJECT_UILIMIT_DISPLAYSETTINGS | JOB_OBJECT_UILIMIT_EXITWINDOWS | JOB_OBJECT_UILIMIT_GLOBALATOMS | JOB_OBJECT_UILIMIT_HANDLES | JOB_OBJECT_UILIMIT_READCLIPBOARD | JOB_OBJECT_UILIMIT_WRITECLIPBOARD | JOB_OBJECT_UILIMIT_SYSTEMPARAMETERS};
    if (c.box == BOX_GPU && !SetInformationJobObject(own, JobObjectBasicUIRestrictions, &ui, sizeof ui)) return false;
    HANDLE jobs[] = {job, own}, err = 0; if (HANDLE own_err = GetStdHandle(STD_ERROR_HANDLE)) { bool log = GetFileType(own_err) == FILE_TYPE_DISK; DuplicateHandle(GetCurrentProcess(), own_err, GetCurrentProcess(), &err, log ? FILE_APPEND_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE : 0, TRUE, log ? 0 : DUPLICATE_SAME_ACCESS); }      // to the log it may only add
    DWORD children = PROCESS_CREATION_CHILD_PROCESS_RESTRICTED; u64 policy = PROCESS_CREATION_MITIGATION_POLICY_WIN32K_SYSTEM_CALL_DISABLE_ALWAYS_ON | PROCESS_CREATION_MITIGATION_POLICY_EXTENSION_POINT_DISABLE_ALWAYS_ON |
        PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_NO_REMOTE_ALWAYS_ON | PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_NO_LOW_LABEL_ALWAYS_ON | PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_PREFER_SYSTEM32_ALWAYS_ON;     // not: no code of its own, which JavaScript's compiler and dyld make
    if (c.box == BOX_GPU) policy &= ~PROCESS_CREATION_MITIGATION_POLICY_WIN32K_SYSTEM_CALL_DISABLE_ALWAYS_ON;      // OpenGL needs a window, and the driver its part of win32k
    STARTUPINFOEXW si = {sizeof si}; SIZE_T size = 0; InitializeProcThreadAttributeList(0, 4, 0, &size); std::vector<u8> list(size); si.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)list.data(); InitializeProcThreadAttributeList(si.lpAttributeList, 4, 0, &size);
    auto set = [&](DWORD_PTR what, void *p, SIZE_T n) { return UpdateProcThreadAttribute(si.lpAttributeList, 0, what, p, n, 0, 0) != 0; };
    bool ok = set(PROC_THREAD_ATTRIBUTE_JOB_LIST, jobs, sizeof jobs) && set(PROC_THREAD_ATTRIBUTE_CHILD_PROCESS_POLICY, &children, sizeof children) && set(PROC_THREAD_ATTRIBUTE_MITIGATION_POLICY, &policy, sizeof policy);
    if (err) { ok = ok && set(PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &err, sizeof err); si.StartupInfo.dwFlags = STARTF_USESTDHANDLES; si.StartupInfo.hStdError = err; }      // of our handles it gets this one only
    if (c.box == BOX_GPU && !(si.StartupInfo.lpDesktop = graphics_desktop())) return false;
    static std::wstring env = environment(); wchar_t folder[MAX_PATH]; GetSystemDirectoryW(folder, MAX_PATH); wchar_t line[] = L"cider --started";
    ok = ok && CreateProcessAsUserW(last, exe, line, 0, 0, err != 0, EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | DETACHED_PROCESS | CREATE_UNICODE_ENVIRONMENT, env.data(), folder, &si.StartupInfo, &pi); DWORD e = GetLastError();
    if (err) CloseHandle(err); CloseHandle(own); if (!ok) { fprintf(stderr, "ciderserver: cannot start a %s process shut in (error %lu)\n", kind_name(c.box), e); SetLastError(e); return false; }
    // Windows loads libraries with several threads, but only the main one has the first token
    PROCESS_BASIC_INFORMATION b = {}; u64 params = 0; DWORD one = 1; NtQueryInformationProcess(pi.hProcess, ProcessBasicInformation, &b, sizeof b, 0);
    ok = ReadProcessMemory(pi.hProcess, (u8 *)b.PebBaseAddress + 0x20, &params, 8, 0) && WriteProcessMemory(pi.hProcess, (void *)(params + 0x40c), &one, 4, 0) && SetThreadToken(&pi.hThread, first);
    if (!ok) { fprintf(stderr, "ciderserver: cannot prepare a %s process (error %lu)\n", kind_name(c.box), GetLastError()); TerminateProcess(pi.hProcess, 1); CloseHandle(pi.hProcess); CloseHandle(pi.hThread); }
    return ok;
}
static i64 seal(Proc &p) {                              // it is ready: now the lowest integrity, which keeps it from sending or writing to anything of the user's even where that is open to all
    HANDLE t = 0; u8 low[SECURITY_MAX_SID_SIZE]; DWORD n = sizeof low; CreateWellKnownSid(p.box == BOX_GPU ? WinLowLabelSid : WinUntrustedLabelSid, 0, low, &n); TOKEN_MANDATORY_LABEL l = {{low, SE_GROUP_INTEGRITY}};
    bool ok = OpenProcessToken(p.process, TOKEN_ADJUST_DEFAULT | TOKEN_QUERY, &t) && SetTokenInformation(t, TokenIntegrityLevel, &l, sizeof l); DWORD e = GetLastError(); if (t) CloseHandle(t);
    mach_seal(p); if (!ok) fprintf(stderr, "ciderserver: cannot seal a %s process (error %lu)\n", kind_name(p.box), e); else p.sealed = true; return ok ? 0 : -E_PERM;
}

// ---- where a file is ----
// The names are what Windows says of an open handle: without links, short names, dots. Those in the root begin with \, others with \device\...; small letters.
static std::wstring small(std::wstring w) { for (auto &c : w) c = towlower(c); return w; }
static std::wstring device_name(HANDLE h) { std::wstring w(1024, 0); DWORD n = GetFinalPathNameByHandleW(h, w.data(), (DWORD)w.size(), VOLUME_NAME_NT); if (n > w.size()) { w.resize(n); n = GetFinalPathNameByHandleW(h, w.data(), (DWORD)w.size(), VOLUME_NAME_NT); } w.resize(n < w.size() ? n : 0); return small(w); }
struct Root { HANDLE h = 0; std::wstring as_given, real; HANDLE table = 0; Known *known = nullptr; std::mutex lock; };
static Root &root_of(Proc &p) {                         // the folder that is / for it, held open
    static std::mutex m; static std::map<std::wstring, Root> all; std::lock_guard g(m); Root &r = all[p.root];
    if (!r.h) { r.as_given = p.root; r.h = CreateFileW(p.root.c_str(), FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0); r.real = device_name(r.h); r.table = CreateFileMappingW(INVALID_HANDLE_VALUE, 0, PAGE_READWRITE, 0, Known::BYTES, 0); if (r.table) r.known = (Known *)MapViewOfFile(r.table, FILE_MAP_WRITE, 0, 0, 0); if (r.known) r.known->used = (sizeof(Known) + 7) / 8; }
    return r;
}
static std::wstring canon(Proc &p, HANDLE h) {
    std::wstring w = device_name(h); Root &r = root_of(p); if (w.empty()) return w;
    if (!r.real.empty() && w.starts_with(r.real) && (w.size() == r.real.size() || w[r.real.size()] == L'\\')) return w.size() == r.real.size() ? L"\\" : w.substr(r.real.size());
    return L"*" + w;                                    // elsewhere
}
static bool under(const std::wstring &w, const std::wstring &top) { return w.starts_with(top) && (w.size() == top.size() || w[top.size()] == L'\\' || top.back() == L'\\'); }

enum : u32 { SEE = 1, READ = 2, WRITE = 4 };            // see: that it is there, how large and how old
static const std::wstring &home() { static std::wstring h = small(L"\\users\\" + utf8_to_wide(user_name())); return h; }
static const std::wstring &fonts() { static std::wstring f = [] { wchar_t w[MAX_PATH]; GetWindowsDirectoryW(w, MAX_PATH); HANDLE h = CreateFileW((std::wstring(w) + L"\\Fonts").c_str(), FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0); auto n = L"*" + device_name(h); CloseHandle(h); return n; }(); return f; }
// Files that somebody has issued a token for, and the folders they are in. The network's process looks how large a chosen file is before it takes the token, as
// WebKit's rules let it: that much it may know. What it may not is read them.
static std::mutex offered_lock; static std::unordered_set<std::wstring> offered;
static void offer(std::wstring w) { std::lock_guard g(offered_lock); if (offered.size() < 1 << 20) while (offered.insert(w).second) { size_t i = w.rfind(L'\\'); if (i == w.npos || i < 2) break; w.resize(i); } }
static std::wstring counts() {                           // where a test wants the sound counted (sound.cpp)
    wchar_t v[MAX_PATH]; DWORD n = GetEnvironmentVariableW(L"CIDER_SOUND_STATS", v, MAX_PATH); std::wstring w(v, n < MAX_PATH ? n : 0); size_t i = w.rfind(L'\\'); if (i == w.npos) return L"";
    HANDLE h = CreateFileW(w.substr(0, i).c_str(), FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0); if (h == INVALID_HANDLE_VALUE) return L""; auto d = device_name(h); CloseHandle(h); return d.empty() ? d : L"*" + d + L"\\" + small(w.substr(i + 1)) + L"-";
}
static u32 may(Proc &p, const std::wstring &w) {
    if (w.empty()) return 0; u32 r = 0;
    { std::lock_guard g(p.grants_lock); for (auto &x : p.grants) { if (under(w, x.second.path)) r |= SEE | READ | (x.second.write ? WRITE : 0); else if (under(x.second.path, w)) r |= SEE; } }
    if (p.box == BOX_NETWORK && !(r & SEE)) { std::lock_guard g(offered_lock); if (offered.contains(w.back() == L'\\' ? w.substr(0, w.size() - 1) : w)) r |= SEE; }      // a drive ends in one
    if (w[0] == L'*' && p.box == BOX_GPU) { static const std::wstring s = counts(); if (!s.empty() && w.starts_with(s)) return r | SEE | READ | WRITE; }
    if (w[0] == L'*') return r | (under(w, fonts()) ? SEE | READ : 0);
    // The system's own files, which are in every copy of Safari. Not in this list: other people's folders, preferences, keychains, cookies, histories, caches
    static const std::vector<std::wstring> open = {L"\\system", L"\\usr", L"\\bin", L"\\sbin", L"\\applications\\safari technology preview.app", L"\\library\\fonts", L"\\library\\frameworks", L"\\library\\apple", L"\\library\\dictionaries", L"\\library\\colorsync", L"\\library\\audio",
        L"\\library\\preferences\\.globalpreferences.plist", L"\\library\\preferences\\logging", L"\\library\\managed preferences", L"\\private\\etc", L"\\private\\var\\tmp\\.posix-ipc\\shm%.apple.shm.notification_center", L"\\private\\var\\db\\timezone", L"\\private\\var\\db\\launchservices.db", L"\\private\\var\\db\\launchservices.db-journal", L"\\private\\var\\db\\launchservices.db-wal", /* which kind of file has which ending */ L"\\private\\var\\tmp\\fontconfig", L"\\private\\var\\db\\dyld", L"\\private\\var\\db\\mds\\system", home() + L"\\library\\fonts", home() + L"\\library\\preferences\\.globalpreferences.plist", home() + L"\\library\\dictionaries", home() + L"\\.cfusertextencoding"};
    for (auto &o : open) if (under(w, o)) return r | SEE | READ; else if (under(o, w)) r |= SEE;
    static const std::vector<std::wstring> seen = {L"\\tmp", L"\\var", L"\\etc", L"\\library", L"\\private", L"\\volumes", L"\\applications", L"\\users", L"\\", L"\\proc", L"\\dev", L"\\private\\var\\root", L"\\private\\var\\run", L"\\private\\var\\tmp", L"\\private\\tmp", L"\\volumes\\systemroot"};
    for (auto &s : seen) if (w == s) r |= SEE;
    if (p.box == BOX_GPU) for (std::wstring o : {L"\\private\\tmp\\com.apple.webkit.gpu+", L"\\private\\tmp\\film-", L"\\private\\var\\tmp\\.posix-ipc\\shmiosurface."}) if (w.starts_with(o)) return r | SEE | READ | WRITE;      // its folder for temporary files, and pictures that it shares
    if (p.box == BOX_NETWORK) {                         // cookies are its business; its other folders WebKit gives it itself. Not the keychains
        static const std::vector<std::wstring> own = {home() + L"\\library\\cookies", home() + L"\\library\\httpstorages", L"\\private\\tmp\\blob*", L"\\private\\tmp\\com.apple.webkit.networking+*"};      // *: anything that begins so. Files on their way, which it makes itself
        for (auto &o : own) if (under(w, o) || o.back() == L'*' && !w.compare(0, o.size() - 1, o, 0, o.size() - 1)) return r | SEE | READ | WRITE; else if (under(o, w)) r |= SEE;
        if (w == L"\\volumes\\systemroot\\etc" || w == home() + L"\\library\\caches" || w == home() + L"\\library\\safaritechnologypreview") r |= SEE;
    }
    return r;
}

// ---- opening for it ----
static LONG nt_open(HANDLE at, const std::wstring &name, DWORD access, DWORD how, DWORD options, HANDLE &h) {     // `name` below `at`; no link of Windows' own is followed on the way
    UNICODE_STRING u = {(USHORT)(name.size() * 2), (USHORT)(name.size() * 2), (wchar_t *)name.data()}; OBJECT_ATTRIBUTES a = {sizeof a, at, &u, OBJ_CASE_INSENSITIVE | 0x1000}; IO_STATUS_BLOCK io;     // OBJ_DONT_REPARSE
    return NtCreateFile(&h, access | SYNCHRONIZE | FILE_READ_ATTRIBUTES, &a, &io, 0, FILE_ATTRIBUTE_NORMAL, 7, how, options | FILE_SYNCHRONOUS_IO_NONALERT, 0, 0);
}
// The Mac writes an accent as a character of its own, and its file system takes both ways for the same name. A process that may list the folder finds the file so (files.cpp); for these it is tried here.
static LONG nt_open_either(HANDLE at, const std::wstring &name, DWORD access, DWORD options, HANDLE &h) {
    LONG s = nt_open(at, name, access, FILE_OPEN, options, h); if (s != (LONG)0xC0000034 && s != (LONG)0xC000003A || std::none_of(name.begin(), name.end(), [](wchar_t c) { return c >= 0x300; })) return s;
    std::wstring one(name.size() * 2, 0); int n = FoldStringW(MAP_PRECOMPOSED, name.data(), (int)name.size(), one.data(), (int)one.size()); one.resize(std::max(n, 0)); return n <= 0 || one == name ? s : nt_open(at, one, access, FILE_OPEN, options, h);
}
static bool plain(const std::wstring &w, bool stream) {     // every part a name, and not the name of a device or something the parent folder means
    for (size_t i = 0; i <= w.size();) { size_t j = std::min(w.find(L'\\', i), w.size()); auto c = w.substr(i, j - i); if (c.empty() || c == L"." || c == L"..") return false; for (wchar_t x : c) if (x < 32 || wcschr(L"/*?\"<>|", x) || x == L':' && !(stream && j == w.size())) return false; i = j + 1; }
    return true;
}
struct Place { HANDLE at = 0; std::wstring rest; bool close = false; ~Place() { if (close) CloseHandle(at); } };
// A Windows path as files.cpp makes them, split into an open folder and what is below it. Only local drives: a name on another computer would send it the user's log-in.
static bool locate(Proc &p, std::wstring w, Place &o, bool stream = false) {
    if (w.starts_with(L"\\\\?\\")) w.erase(0, 4); Root &r = root_of(p); std::wstring top = r.as_given.starts_with(L"\\\\?\\") ? r.as_given.substr(4) : r.as_given;
    if (!_wcsnicmp(w.c_str(), top.c_str(), top.size()) && (w.size() == top.size() || w[top.size()] == L'\\')) { o.at = r.h; o.rest = w.size() > top.size() + 1 ? w.substr(top.size() + 1) : L""; }
    else {
        if (w.size() < 3 || !iswalpha(w[0]) || w[1] != L':' || w[2] != L'\\' || GetDriveTypeW(w.substr(0, 3).c_str()) == DRIVE_REMOTE) return false;
        // In a folder of Windows', whose way there may lead over a junction. What comes out is looked at in any case
        std::wstring folder = w.substr(0, std::max<size_t>(w.rfind(L'\\'), 2) + 1); if (!plain(folder.substr(3, folder.size() - std::min<size_t>(4, folder.size())), false) && folder.size() > 3) return false;
        o.at = CreateFileW((L"\\\\?\\" + folder).c_str(), FILE_TRAVERSE | FILE_READ_ATTRIBUTES, 7, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0); if (o.at == INVALID_HANDLE_VALUE) { o.at = 0; return false; }
        o.close = true; o.rest = w.substr(folder.size());
    }
    while (!o.rest.empty() && o.rest.back() == L'\\') o.rest.pop_back(); return o.rest.empty() || plain(o.rest, stream);
}
struct Open { HANDLE h = 0; ~Open() { if (h) CloseHandle(h); } HANDLE give() { return std::exchange(h, nullptr); } };
static DWORD refuse(Proc &p, const char *what, const std::wstring &w) { box_refused(p, what, wide_to_utf8(w)); return ERROR_ACCESS_DENIED; }
static DWORD error_of(LONG s) { return s == (LONG)0xC000050B ? ERROR_ACCESS_DENIED : RtlNtStatusToDosError(s); }      // STATUS_REPARSE_POINT_ENCOUNTERED

// Opens what is there, and looks whether the process may have it so. Without effects on the file before that.
static DWORD open_there(Proc &p, const std::wstring &w, DWORD access, u32 need, Open &o, std::wstring *real = nullptr, bool stream = false, DWORD options = FILE_OPEN_REPARSE_POINT) {
    Place at; if (!locate(p, w, at, stream)) return ERROR_PATH_NOT_FOUND;
    LONG s = nt_open_either(at.at, at.rest, access, options, o.h); if (s < 0) { o.h = 0; return error_of(s); }
    std::wstring c = canon(p, o.h); if (real) *real = c; if (stream) c = c.substr(0, c.find(L':')); if ((may(p, c) & need) != need) return refuse(p, need & WRITE ? "write" : need & READ ? "read" : "see", c); return 0;
}
// The folder that something is to be made in, and whether the process may make it there under that name.
static DWORD open_parent(Proc &p, const std::wstring &w, Open &folder, std::wstring &name, std::wstring &real) {
    Place at; if (!locate(p, w, at) || at.rest.empty()) return ERROR_PATH_NOT_FOUND;
    size_t i = at.rest.rfind(L'\\'); std::wstring up = i == at.rest.npos ? L"" : at.rest.substr(0, i); name = i == at.rest.npos ? at.rest : at.rest.substr(i + 1); if (name.back() == L'.' || name.back() == L' ') return ERROR_INVALID_NAME;
    LONG s = nt_open(at.at, up, FILE_TRAVERSE | FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY, FILE_OPEN, FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT, folder.h); if (s < 0) { folder.h = 0; s = nt_open(at.at, up, FILE_TRAVERSE, FILE_OPEN, FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT, folder.h); if (s < 0) { folder.h = 0; return error_of(s) == ERROR_FILE_NOT_FOUND ? ERROR_PATH_NOT_FOUND : error_of(s); } }
    real = canon(p, folder.h); if (real.empty()) return ERROR_ACCESS_DENIED; if (real.back() != L'\\') real += L'\\'; real += small(name); return may(p, real) & WRITE ? 0 : refuse(p, "make", real);
}
static HANDLE hand_over(Proc &p, HANDLE h, DWORD access = 0) { HANDLE o = 0; DuplicateHandle(GetCurrentProcess(), h, p.process, &o, access, FALSE, access ? 0 : DUPLICATE_SAME_ACCESS); return o; }

static DWORD open_for(Proc &p, const std::wstring &w, DWORD access, DWORD how, DWORD flags, u64 *out) {
    size_t colon = w.find(L':', 7); bool stream = colon != w.npos; if (stream && w.compare(colon, 7, L":cider.") && w.compare(colon, w.npos, L":Zone.Identifier")) return ERROR_INVALID_NAME;
    if (access & ~(GENERIC_READ | GENERIC_WRITE | FILE_READ_ATTRIBUTES | FILE_LIST_DIRECTORY | SYNCHRONIZE | (stream ? FILE_WRITE_ATTRIBUTES : 0))) return ERROR_ACCESS_DENIED;
    DWORD nt = (access & GENERIC_READ ? FILE_GENERIC_READ : 0) | (access & GENERIC_WRITE ? FILE_GENERIC_WRITE : 0) | (access & ~(GENERIC_READ | GENERIC_WRITE)); bool writes = access & GENERIC_WRITE, makes = how == CREATE_NEW || how == OPEN_ALWAYS || how == CREATE_ALWAYS;
    DWORD options = flags & FILE_FLAG_OPEN_REPARSE_POINT ? FILE_OPEN_REPARSE_POINT : 0; u32 need = writes ? READ | WRITE : access == FILE_READ_ATTRIBUTES ? SEE : READ; Open o; std::wstring real; bool made = false;
    if (makes && !writes) { if (how != OPEN_ALWAYS) return ERROR_ACCESS_DENIED; }
    if (makes && !stream) {
        Open folder; std::wstring name; IO_STATUS_BLOCK io;
        // What is there already needs no right to make it
        if (how != CREATE_NEW) { DWORD e = open_there(p, w, nt, need, o, &real, false, options); if (e && e != ERROR_FILE_NOT_FOUND) return e; if (e) o = {}; }
        if (!o.h) { if (DWORD e = open_parent(p, w, folder, name, real)) return e; LONG s = nt_open(folder.h, name, nt, FILE_CREATE, FILE_NON_DIRECTORY_FILE, o.h); (void)io; if (s < 0) { o.h = 0; return error_of(s) == ERROR_ALREADY_EXISTS ? ERROR_FILE_EXISTS : error_of(s); } made = true; }
    } else if (makes) {                                 // a stream of a file that is there: the file is looked at, then the stream is made in it
        Open file; if (DWORD e = open_there(p, w.substr(0, colon), FILE_READ_ATTRIBUTES, READ | WRITE, file)) return e;
        LONG s = nt_open(file.h, w.substr(colon), nt, how == CREATE_NEW ? FILE_CREATE : FILE_OPEN_IF, 0, o.h); if (s < 0) { o.h = 0; return error_of(s) == ERROR_ALREADY_EXISTS ? ERROR_FILE_EXISTS : error_of(s); }
    } else if (DWORD e = open_there(p, w, nt, need, o, &real, stream, options)) return e;
    if (!made && (how == TRUNCATE_EXISTING || how == CREATE_ALWAYS)) { FILE_END_OF_FILE_INFO end = {}; if (!writes || !SetFileInformationByHandle(o.h, FileEndOfFileInfo, &end, sizeof end)) return ERROR_ACCESS_DENIED; }
    out[0] = (u64)hand_over(p, o.h); return out[0] ? 0 : GetLastError();
}
static DWORD remove_for(Proc &p, const std::wstring &w, bool folder) {
    bool stream = w.find(L':', 7) != w.npos; Open o; if (DWORD e = open_there(p, w, DELETE | FILE_WRITE_ATTRIBUTES, READ | WRITE, o, nullptr, stream)) return e;
    if (stream) { FILETIME keep = {0xffffffff, 0xffffffff}; SetFileTime(o.h, 0, 0, &keep); FILE_DISPOSITION_INFO gone = {TRUE}; return SetFileInformationByHandle(o.h, FileDispositionInfo, &gone, sizeof gone) ? 0 : GetLastError(); }
    FILE_BASIC_INFO b; if (!GetFileInformationByHandleEx(o.h, FileBasicInfo, &b, sizeof b)) return GetLastError(); if (!(b.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == folder) return folder ? ERROR_DIRECTORY : ERROR_ACCESS_DENIED;
    FILE_DISPOSITION_INFO_EX x = {FILE_DISPOSITION_FLAG_DELETE | FILE_DISPOSITION_FLAG_POSIX_SEMANTICS | FILE_DISPOSITION_FLAG_IGNORE_READONLY_ATTRIBUTE}; if (SetFileInformationByHandle(o.h, FileDispositionInfoEx, &x, sizeof x)) return 0;
    if (DWORD e = GetLastError(); e == ERROR_DIR_NOT_EMPTY) return e; FILE_DISPOSITION_INFO gone = {TRUE}; return SetFileInformationByHandle(o.h, FileDispositionInfo, &gone, sizeof gone) ? 0 : GetLastError();
}
static DWORD move_for(Proc &p, const std::wstring &from, const std::wstring &to, bool replace, bool &links) {
    Open o, folder, there; std::wstring name, real; if (DWORD e = open_there(p, from, DELETE | FILE_WRITE_ATTRIBUTES, READ | WRITE, o)) return e; if (DWORD e = open_parent(p, to, folder, name, real)) return e;
    if (DWORD e = open_there(p, to, FILE_READ_ATTRIBUTES, READ | WRITE, there); !e) { if (!replace) return ERROR_ALREADY_EXISTS; } else if (e != ERROR_FILE_NOT_FOUND) return e;      // also by its short name
    FILE_BASIC_INFO b = {}; GetFileInformationByHandleEx(o.h, FileBasicInfo, &b, sizeof b); links = b.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY);
    struct Rename { ULONG flags; HANDLE at; ULONG n; wchar_t name[260]; } r = {}; if (name.size() > 255) return ERROR_FILENAME_EXCED_RANGE; r.flags = (replace ? 1 : 0) | 2 | 0x40; r.at = folder.h; r.n = (ULONG)name.size() * 2; memcpy(r.name, name.data(), r.n); IO_STATUS_BLOCK io;
    LONG s = NtSetInformationFile(o.h, &io, &r, sizeof r, 65); if (s == (LONG)0xC0000003 || s == (LONG)0xC000000D) { r.flags = replace; s = NtSetInformationFile(o.h, &io, &r, sizeof r, 10); } return s < 0 ? error_of(s) : 0;       // FileRenameInformationEx, else the old one
}
// A second name for a file, only within the cache of the network's process: WebKit ties the big parts of what it keeps to their records so. Both ends it may write anyway.
static DWORD link_for(Proc &p, const std::wstring &at, const std::wstring &from) {
    Open o, folder; std::wstring name, real, was; if (p.box != BOX_NETWORK) return refuse(p, "link", at); if (DWORD e = open_there(p, from, FILE_WRITE_ATTRIBUTES, READ | WRITE, o, &was)) return e; if (DWORD e = open_parent(p, at, folder, name, real)) return e;
    size_t i = real.find(L"\\webkitcache\\"); if (i == real.npos || was.compare(0, i + 13, real, 0, i + 13)) return refuse(p, "link", real);
    struct Link { ULONG flags; HANDLE at; ULONG n; wchar_t name[260]; } r = {}; if (name.size() > 255) return ERROR_FILENAME_EXCED_RANGE; r.at = folder.h; r.n = (ULONG)name.size() * 2; memcpy(r.name, name.data(), r.n); IO_STATUS_BLOCK io; LONG s = NtSetInformationFile(o.h, &io, &r, sizeof r, 11); return s < 0 ? error_of(s) : 0;       // FileLinkInformation
}
static bool is_bare(HANDLE h, DWORD attributes) {       // no streams, so no extended attributes
    u64 b[512]; if (GetFileInformationByHandleEx(h, FileStreamInfo, b, sizeof b)) return !((FILE_STREAM_INFO *)b)->NextEntryOffset && !(attributes & FILE_ATTRIBUTE_DIRECTORY); return GetLastError() == ERROR_HANDLE_EOF;      // a folder has not even one
}
// Notes the answer about a file for all who are shut in, if it will be the same for them and stay so. (Which these are is part of what everybody may see: may())
static void note(Proc &p, const std::wstring &w, HANDLE h, DWORD error, const FileInfo &i) {
    Root &r = root_of(p); Place at; if (!r.known || error && error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND || !locate(p, w, at) || at.at != r.h) return; std::wstring s = L"\\" + small(at.rest);
    static const std::vector<std::wstring> stay = {L"\\system", L"\\usr", L"\\bin", L"\\sbin", L"\\applications\\safari technology preview.app", L"\\library\\frameworks", L"\\library\\apple", L"\\library\\dictionaries", L"\\library\\colorsync", L"\\library\\audio"};
    bool whole = false, part = false; for (auto &x : stay) if (under(s, x)) whole = true; else if (!error && under(x, s)) part = true; if (!whole && !part) return;
    std::string target; if (!error && i.attributes & FILE_ATTRIBUTE_REPARSE_POINT && (!read_link(h, target) || target.size() > 60000)) return;
    bool bare = !error && whole && is_bare(h, i.attributes);
    std::lock_guard g(r.lock); u32 n = Known::hash(w), size = (u32)((sizeof(KnownFile) + w.size() * 2 + target.size() + 7) / 8), to = r.known->used; if (r.known->find(w, n) || (u64)(to + size) * 8 > Known::BYTES) return;
    for (u32 k = 0; k < 32; k++) if (auto &slot = r.known->slot[(n + k) % Known::SLOTS]; !slot) {
        auto *f = (KnownFile *)((u64 *)r.known + to); f->hash = n; f->error = error; f->chars = (u16)w.size(); f->target = (u16)target.size(); f->whole = whole; f->bare = bare; f->i = i; memcpy(f->name(), w.data(), w.size() * 2); memcpy(f->link(), target.data(), target.size());
        r.known->used = to + size; slot.store(to, std::memory_order_release); return;
    }
}
void links_changed();
i64 box_file(Proc &p, const u64 *a, u64 *out) {
    auto text = [&](u64 at, u64 n) { std::wstring t(std::min<u64>(n / 2, 32000), 0); if (!proc_copy(p, at, t.data(), t.size() * 2, false, false)) t.clear(); return t; };
    u32 what = (u32)a[0]; if (what == F_AGAIN) { HANDLE h = take_handle(p, a[3]); if (h && GetFileType(h) == FILE_TYPE_DISK) open_ahead(h); else if (h) CloseHandle(h); return 0; }
    std::wstring w = text(a[1], a[2]); if (w.size() < 3 || w.find(L'\0') != w.npos) return ERROR_INVALID_NAME;      // C:\ is a path
    if (!w.starts_with(L"\\\\?\\")) { if (w.starts_with(L"\\\\")) return ERROR_BAD_PATHNAME; w = L"\\\\?\\" + w; }
    switch (what) {
    case F_OPEN: return open_for(p, w, (DWORD)a[3], (DWORD)a[4], (DWORD)a[5], out);
    case F_ATTRIBUTES: case F_INFO: {
        Open o; if (DWORD e = open_there(p, w, FILE_READ_ATTRIBUTES, SEE, o)) { note(p, w, 0, e, {}); return e; } BY_HANDLE_FILE_INFORMATION i; if (!GetFileInformationByHandle(o.h, &i)) return GetLastError(); out[0] = i.dwFileAttributes;
        FileInfo x = {(u64)i.nFileIndexHigh << 32 | i.nFileIndexLow, 0, i.ftLastAccessTime, i.ftLastWriteTime, 0, 0, (u64)i.nFileSizeHigh << 32 | i.nFileSizeLow, i.dwFileAttributes, 0, i.nNumberOfLinks}; x.volume = i.dwVolumeSerialNumber; note(p, w, o.h, 0, x); if (what == F_INFO) out[1] = is_bare(o.h, i.dwFileAttributes); return what == F_ATTRIBUTES || proc_copy(p, a[6], &x, sizeof x, true, false) ? 0 : ERROR_NOACCESS;
    }
    case F_SET_ATTRIBUTES: { Open o; if (DWORD e = open_there(p, w, FILE_WRITE_ATTRIBUTES, READ | WRITE, o)) return e; FILE_BASIC_INFO b = {}; b.FileAttributes = (DWORD)a[3] & (FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_ARCHIVE) | FILE_ATTRIBUTE_NORMAL; return SetFileInformationByHandle(o.h, FileBasicInfo, &b, sizeof b) ? 0 : GetLastError(); }
    case F_REMOVE: { DWORD e = remove_for(p, w, a[3] != 0); if (!e) links_changed(); return e; }
    case F_MOVE: { std::wstring to = text(a[3], a[4]); if (to.find(L'\0') != to.npos || to.size() < 7) return ERROR_INVALID_NAME; if (!to.starts_with(L"\\\\?\\")) to = L"\\\\?\\" + to; bool links = false; DWORD e = move_for(p, w, to, a[5] != 0, links); if (!e && links) links_changed(); return e; }
    case F_FOLDER: { Open folder, o; std::wstring name, real; if (DWORD e = open_there(p, w, FILE_READ_ATTRIBUTES, SEE, o); e != ERROR_FILE_NOT_FOUND) return e ? e : ERROR_ALREADY_EXISTS; if (DWORD e = open_parent(p, w, folder, name, real)) return e; HANDLE h = 0; LONG s = nt_open(folder.h, name, FILE_LIST_DIRECTORY, FILE_CREATE, FILE_DIRECTORY_FILE, h); if (s < 0) return error_of(s); CloseHandle(h); return 0; }
    case F_TIMES: { Open o; if (DWORD e = open_there(p, w, FILE_WRITE_ATTRIBUTES, READ | WRITE, o)) return e; FILETIME t[2] = {{(DWORD)a[3], (DWORD)(a[3] >> 32)}, {(DWORD)a[4], (DWORD)(a[4] >> 32)}}; return SetFileTime(o.h, 0, a[3] ? t : 0, a[4] ? t + 1 : 0) ? 0 : GetLastError(); }
    case F_SPACE: { ULARGE_INTEGER avail, total, free; if (!GetDiskFreeSpaceExW(p.root.c_str(), &avail, &total, &free)) return GetLastError(); out[0] = avail.QuadPart; out[1] = total.QuadPart; out[2] = free.QuadPart; return 0; }
    case F_HARD_LINK: { std::wstring from = text(a[3], a[4]); if (from.find(L'\0') != from.npos || from.size() < 7) return ERROR_INVALID_NAME; if (!from.starts_with(L"\\\\?\\")) from = L"\\\\?\\" + from; return link_for(p, w, from); }
    case F_LINK: return refuse(p, "link", w);       // WebKit's profiles refuse links too: whoever follows one later has other rights
    }
    return ERROR_INVALID_FUNCTION;
}
i64 box_copy(Proc &p, const u64 *a) {                   // the patched copy of a library's part, to be read and run, never written
    HANDLE h = take_handle(p, a[0]); if (!h) return 0; File f; f.kind = File::Disk; f.h = h; if (GetFileType(h) != FILE_TYPE_DISK) return 0;
    std::wstring w = canon(p, h); for (auto &c : w) if (c == L'\\') c = L'/'; f.path = wide_to_utf8(w); if (!a[2] || a[2] > 4ull << 30 || a[1] & (PAGE - 1) || a[2] & (PAGE - 1) || !(may(p, canon(p, h)) & READ)) return 0;
    HANDLE s = vm_copy_ahead(f, a[1], a[2], (int)a[3] & ~P_WRITE); if (!s) return 0; HANDLE o = hand_over(p, s, SECTION_MAP_READ | SECTION_MAP_EXECUTE | SECTION_QUERY); CloseHandle(s); return (i64)o;
}

// ---- the network ----
// A process without rights cannot open Windows' network driver, but it can use sockets that somebody else opened. It gets those of the two usual kinds, and what a program can know of the network.
std::string inet_report(u32 what); i64 inet_socket_for(HANDLE process, int family, int type, int protocol, std::string &info);
i64 box_net(Proc &p, const u64 *a) {
    std::string s; i64 r = 0; if (a[0] == N_SOCKET) r = inet_socket_for(p.process, (int)a[1], (int)a[2], (int)a[3], s); else s = inet_report((u32)a[0]);
    if (r < 0) return r; if (s.size() > a[5] || !proc_copy(p, a[4], s.data(), s.size(), true, false)) return -E_FAULT; return s.size();
}

// ---- protected films ----
// The graphics process may start no program; ciderfilm.exe (film.cpp) starts here, for pipes that carry the asking process' number.
i64 box_film(Proc &p, const u64 *a, HANDLE job) {
    wchar_t in[80] = {}; if (!proc_copy(p, a[0], in, sizeof in - 2, false, false)) return -E_FAULT; std::wstring name = in, begin = L"\\\\.\\pipe\\cider-film-" + std::to_wstring(GetProcessId(p.process)) + L"-";
    if (p.film || !name.starts_with(begin) || name.size() == begin.size() || name.find_first_not_of(L"0123456789", begin.size()) != name.npos) return -E_INVAL;
    wchar_t exe[MAX_PATH]; GetModuleFileNameW(0, exe, MAX_PATH); wcscpy(wcsrchr(exe, L'\\') + 1, L"ciderfilm.exe"); std::wstring folder = p.root + L"\\Users\\" + utf8_to_wide(user_name()) + L"\\Library\\Application Support\\Cider PlayReady";
    std::wstring line = L"\"" + std::wstring(exe) + L"\" " + name + L" " + name + L"-back \"" + folder + L"\""; STARTUPINFOW s{sizeof s}; PROCESS_INFORMATION pi{}; if (!CreateProcessW(exe, line.data(), 0, 0, FALSE, CREATE_NO_WINDOW | CREATE_SUSPENDED, 0, 0, &s, &pi)) return -E_ACCES; p.film = true;      // one is enough
    AssignProcessToJobObject(job, pi.hProcess); ResumeThread(pi.hThread); CloseHandle(pi.hThread); HANDLE o = hand_over(p, pi.hProcess, SYNCHRONIZE); CloseHandle(pi.hProcess); return (i64)o;
}

// ---- sandbox extensions ----
// How WebKit opens a hole for one file, as on the Mac: a process that may use it gets a text for it, and sends that to one that may not yet. The text is
// chance, and what it stands for is known only here. compat/sandbox.m puts it on the end of Darling's own.
struct Token { std::wstring path; bool write; int target; };
static std::mutex tokens_lock; static std::map<std::string, Token> tokens; static i64 next_grant = 1;
i64 box_token(Proc &p, const u64 *a, u64 *out) {
    switch (a[0]) {
    case T_SEAL: if (!p.box || p.sealed) return -E_PERM; if (Root &r = root_of(p); r.known) out[0] = (u64)hand_over(p, r.table, SECTION_MAP_READ); return seal(p);
    case T_ISSUE: {                                     // (Windows path, bytes, write, process it is for or 0) -> 32 letters at a[5]
        std::wstring w(std::min<u64>(a[2] / 2, 32000), 0); if (!proc_copy(p, a[1], w.data(), w.size() * 2, false, false) || w.size() < 3) return -E_FAULT; if (!w.starts_with(L"\\\\")) w = L"\\\\?\\" + w; std::wstring real;
        Place at; if (!locate(p, w, at)) return -E_NOENT; HANDLE h = 0;
        if (nt_open_either(at.at, at.rest, FILE_READ_ATTRIBUTES, FILE_OPEN_REPARSE_POINT, h) >= 0) { real = canon(p, h); CloseHandle(h); }
        else {                                          // a file that is still to be made: by its folder
            size_t i = at.rest.rfind(L'\\'); std::wstring up = i == at.rest.npos ? L"" : at.rest.substr(0, i), name = i == at.rest.npos ? at.rest : at.rest.substr(i + 1);
            if (name.empty() || nt_open(at.at, up, FILE_READ_ATTRIBUTES, FILE_OPEN, FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT, h) < 0) return -E_NOENT; real = canon(p, h); CloseHandle(h); if (real.empty()) return -E_NOENT; if (real.back() != L'\\') real += L'\\'; real += small(name);
        }
        if (real.empty() || real == L"\\") return -E_PERM; bool write = a[3] != 0; u32 need = READ | (write ? WRITE : 0); if (p.sealed && (may(p, real) & need) != need) { box_refused(p, "token", wide_to_utf8(real)); return -E_PERM; }      // no more than it has itself
        u8 r[16]; if (BCryptGenRandom(0, r, 16, BCRYPT_USE_SYSTEM_PREFERRED_RNG)) return -E_AGAIN; char t[33]; for (int i = 0; i < 16; i++) snprintf(t + i * 2, 3, "%02x", r[i]);
        { std::lock_guard g(tokens_lock); if (tokens.size() > 1 << 20) return -E_NOMEM; tokens[t] = {real, write, (int)a[4]}; } offer(real); return proc_copy(p, a[5], t, 32, true, false) ? 0 : -E_FAULT;
    }
    case T_CONSUME: {
        std::string t(32, 0); if (!proc_copy(p, a[1], t.data(), 32, false, false)) return -E_FAULT; Token x; if (!p.box) return 0; { std::lock_guard g(tokens_lock); auto i = tokens.find(t); if (i == tokens.end() || i->second.target && i->second.target != p.pid) return -E_INVAL; x = i->second; }
        std::lock_guard g(p.grants_lock); i64 n; { std::lock_guard g2(tokens_lock); n = next_grant++; } p.grants[n] = {x.path, x.write}; if (say() && p.box) fprintf(stderr, "ciderserver: [sandbox] %s may %s %s\n", kind_name(p.box), x.write ? "write" : "read", wide_to_utf8(x.path).c_str()); return n;
    }
    case T_RELEASE: { std::lock_guard g(p.grants_lock); return p.grants.erase((i64)a[1]) ? 0 : -E_INVAL; }
    }
    return -E_INVAL;
}
std::string box_path(Proc &p, HANDLE h) { std::wstring w = canon(p, h); for (auto &c : w) if (c == L'\\') c = L'/'; return wide_to_utf8(w); }

// ---- what it may ask launchd ----
// Its calls have the numbers 400 to 439 (launchd's job.defs); of them only a service's own check-in and the look-up of services is let through, for these. The others start, stop and define
// programs. `body`: the bytes after the message's header, in the kernel's own memory already. A name that is refused becomes one that nobody has, which every caller knows how to take.
bool box_message(Proc &p, bool to_launchd, u8 *body, size_t n, int id) {
    if (!to_launchd && (id < 400 || id > 439) || id == 402) return true;      // 402: a service asks for the port that launchd keeps for it, and gets only its own. (launchd also takes XPC messages, to start and stop services)
    // 403 puts a port under a name. The graphics process does so with each film that it shows: Safari finds the layer by its number, which is chance (Darling's CAContext.m). After the one port there
    // come eight bytes that say how numbers are written, then the name
    if (id == 403 && p.box == BOX_GPU && n >= 28 + 128 && *(u32 *)body == 1) {
        std::string s((char *)body + 28, strnlen((char *)body + 28, 128)), begin = "org.darlinghq.QuartzCore.context."; if (s.size() == begin.size() + 8 && s.starts_with(begin) && s.find_first_not_of("0123456789abcdef", begin.size()) == s.npos) return true;
        box_refused(p, "name", s); return false;
    }
    if (id != 404 || n < 8 + 128) { box_refused(p, "launchd call", std::to_string(id)); return false; }
    static const std::vector<std::string> all = {"com.apple.system.notification_center", "com.apple.system.logger", "com.apple.logd", "com.apple.FontObjectsServer", "com.apple.fonts"},
        layers = {"safari-on-windows.layers"}, network = {"com.apple.SystemConfiguration.configd", "com.apple.SystemConfiguration.DNSConfiguration", "com.apple.dnssd.service", "com.apple.trustd", "com.apple.trustd.agent", "com.apple.WebPrivacy.Service"};      // the Mac's profile also lets it ask for keys; here it needs none
    char *name = (char *)body + 8; std::string s(name, strnlen(name, 128)); auto in = [&](const std::vector<std::string> &l) { return std::find(l.begin(), l.end(), s) != l.end(); };
    if (in(all) || p.box != BOX_PAGE && in(network) || p.box == BOX_GPU && in(layers)) return true;      // layers: Safari is told of a new one, videolayers.m
    box_refused(p, "service", s); memset(name, 0, 128); strcpy(name, "cider.not.allowed"); return true;
}
