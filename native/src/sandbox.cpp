// What Safari's helpers may do that handle content from the web: the pages' (WebContent), the network's and the
// graphics one's. On a Mac they run in a sandbox, by WebKit's profiles
// (Source/WebKit/WebProcess/com.apple.WebProcess.sb.in and its likes). Here Windows shuts them in, as Chromium does
// it: a token with no rights at all, no child processes, no window system; and this server does for them what they
// still need, after looking whether they may. Who asks is known from the process, and what program that is from
// whoever started it: never from the process.
//
// A process starts with a second, less restricted token on its main thread, or Windows could not load its libraries.
// It connects to us, gets ready, and asks to be sealed (T_SEAL): from then on, before any Mac code has run, there is
// only the token without rights.
#include "sandbox.h"
#include <sddl.h>
#include <aclapi.h>
#include <bcrypt.h>
#pragma comment(lib, "advapi32.lib")

// What was refused
static bool say() {
    static bool on = GetEnvironmentVariableA("CIDER_SANDBOX_LOG", 0, 0) != 0;
    return on;
}

static const char *kind_name(u32 b) {
    return b == BOX_PAGE ? "page" : b == BOX_NETWORK ? "network" : b == BOX_GPU ? "graphics" : "-";
}

void box_refused(Proc &p, const char *what, const std::string &which) {
    if (!say()) return;
    static std::mutex m;
    static std::map<std::string, int> seen;
    std::string t = std::string(kind_name(p.box)) + " " + what + " " + which;
    {
        std::lock_guard g(m);
        if (seen[t + std::to_string(p.pid)]++) return;
    }
    fprintf(stderr, "ciderserver: [sandbox] %d %s\n", p.pid, t.c_str());
}

// CIDER_SANDBOX=0: nobody is shut in; or a list of those who are: page,network,graphics
u32 box_of(const std::string &program) {
    static u32 on = [] {
        char v[64];
        DWORD n = GetEnvironmentVariableA("CIDER_SANDBOX", v, sizeof v);
        if (!n || n >= sizeof v) return 1u << BOX_PAGE | 1u << BOX_NETWORK;
        u32 r = 0;
        for (u32 b : {BOX_PAGE, BOX_NETWORK, BOX_GPU})
            if (strstr(v, kind_name(b))) r |= 1u << b;
        return r;
    }();
    std::string name = program.substr(program.rfind('/') + 1);
    u32 b = name.starts_with("com.apple.WebKit.WebContent")   ? BOX_PAGE
            : name.starts_with("com.apple.WebKit.Networking") ? BOX_NETWORK
            : name.starts_with("com.apple.WebKit.GPU")        ? BOX_GPU
                                                              : BOX_NONE;
    return on >> b & 1 ? b : BOX_NONE;
}

// ---- starting one ----
struct Sids {
    std::vector<std::vector<u8>> own;
    std::vector<SID_AND_ATTRIBUTES> list;

    void add(PSID s) {
        u8 *p = (u8 *)s;
        own.emplace_back(p, p + GetLengthSid(s));
    }

    void add(WELL_KNOWN_SID_TYPE t) {
        u8 b[SECURITY_MAX_SID_SIZE];
        DWORD n = sizeof b;
        if (CreateWellKnownSid(t, 0, b, &n)) add((PSID)b);
    }

    SID_AND_ATTRIBUTES *get() {
        list.clear();
        for (auto &s : own)
            list.push_back({s.data(), 0});
        return list.data();
    }
};

template <class T> static std::vector<u8> token_info(HANDLE t, T what) {
    DWORD n = 0;
    GetTokenInformation(t, what, 0, 0, &n);
    std::vector<u8> b(n);
    GetTokenInformation(t, what, b.data(), n, &n);
    return b;
}

static HANDLE own_token() {
    HANDLE t = 0;
    OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &t);
    return t;
}

// The token that the process has for good. page: every group and the user only count where something is forbidden to
// them, and nothing is allowed that is not also allowed to "nobody": it opens no file, key, device, pipe, process or
// named object.
static HANDLE final_token(u32 box) {
    HANDLE t = own_token(), r = 0;
    auto g = token_info(t, TokenGroups), u = token_info(t, TokenUser), v = token_info(t, TokenPrivileges);
    Sids off, only;
    std::vector<LUID_AND_ATTRIBUTES> rights;
    auto *groups = (TOKEN_GROUPS *)g.data();
    auto *priv = (TOKEN_PRIVILEGES *)v.data();
    for (DWORD i = 0; i < groups->GroupCount; i++) {
        DWORD a = groups->Groups[i].Attributes;
        if (a & (SE_GROUP_INTEGRITY | SE_GROUP_LOGON_ID)) continue;
        off.add(groups->Groups[i].Sid);
    }
    off.add(((TOKEN_USER *)u.data())->User.Sid);
    only.add(WinNullSid);
    for (DWORD i = 0; i < priv->PrivilegeCount; i++)
        rights.push_back(priv->Privileges[i]);
    if (!CreateRestrictedToken(t, 0, (DWORD)off.own.size(), off.get(), (DWORD)rights.size(), rights.data(),
                               (DWORD)only.own.size(), only.get(), &r))
        fprintf(stderr, "ciderserver: no token for a %s process (error %lu)\n", kind_name(box), GetLastError());
    CloseHandle(t);
    return r;
}

// graphics: what is open to every user of the computer, and nothing that is only the user's own: Windows' drivers
// open files and devices while they work, so nobody's rights would not do. (Not in the list: "Restricted", as
// Chromium has it. The user's part of the registry is open to that.) The log-on's own SID opens the desktop, and what
// the process makes itself.
static HANDLE graphics_token() {
    HANDLE t = own_token(), r = 0;
    auto g = token_info(t, TokenGroups), v = token_info(t, TokenPrivileges);
    Sids off, only;
    std::vector<LUID_AND_ATTRIBUTES> rights;
    PSID logon = nullptr;
    LUID walk;
    LookupPrivilegeValueW(0, L"SeChangeNotifyPrivilege", &walk);
    auto *groups = (TOKEN_GROUPS *)g.data();
    auto *priv = (TOKEN_PRIVILEGES *)v.data();
    for (DWORD i = 0; i < groups->GroupCount; i++) {
        auto &x = groups->Groups[i];
        if (x.Attributes & SE_GROUP_INTEGRITY) continue;
        if ((x.Attributes & SE_GROUP_LOGON_ID) == SE_GROUP_LOGON_ID) {
            logon = x.Sid;
            continue;
        }
        if (!IsWellKnownSid(x.Sid, WinWorldSid) && !IsWellKnownSid(x.Sid, WinBuiltinUsersSid) &&
            !IsWellKnownSid(x.Sid, WinInteractiveSid))
            off.add(x.Sid);
    }
    only.add(WinWorldSid);
    only.add(WinBuiltinUsersSid);
    if (logon) only.add(logon);
    for (DWORD i = 0; i < priv->PrivilegeCount; i++)
        if (memcmp(&priv->Privileges[i].Luid, &walk, sizeof walk)) rights.push_back(priv->Privileges[i]);
    if (!CreateRestrictedToken(t, 0, (DWORD)off.own.size(), off.get(), (DWORD)rights.size(), rights.data(),
                               (DWORD)only.own.size(), only.get(), &r)) {
        fprintf(stderr, "ciderserver: no token for a graphics process (error %lu)\n", GetLastError());
        CloseHandle(t);
        return 0;
    }
    // What it makes it has to be able to open again itself: Windows gives the log-on only the right to read there
    auto d = token_info(r, TokenDefaultDacl);
    EXPLICIT_ACCESSW e = {GENERIC_ALL,
                          GRANT_ACCESS,
                          NO_INHERITANCE,
                          {nullptr, NO_MULTIPLE_TRUSTEE, TRUSTEE_IS_SID, TRUSTEE_IS_UNKNOWN, (LPWSTR)logon}};
    TOKEN_DEFAULT_DACL mine = {};
    if (logon && !SetEntriesInAclW(1, &e, ((TOKEN_DEFAULT_DACL *)d.data())->DefaultDacl, &mine.DefaultDacl)) {
        SetTokenInformation(r, TokenDefaultDacl, &mine, sizeof mine);
        LocalFree(mine.DefaultDacl);
    }
    CloseHandle(t);
    return r;
}

// What Safari keeps of the user lies in the root, and that may be on a drive where Windows lets every user of the
// computer read, as it does on all but the first: then the graphics process could as well. So these folders are the
// user's alone. Done once: it stays with them, and what is made there later gets the same.
void close_folders(const std::wstring &root) {
    auto me = token_info(own_token(), TokenUser);
    LPWSTR text = nullptr;
    if (!ConvertSidToStringSidW(((TOKEN_USER *)me.data())->User.Sid, &text)) return;
    PSECURITY_DESCRIPTOR d = nullptr;
    ConvertStringSecurityDescriptorToSecurityDescriptorW(
        (L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;" + std::wstring(text) + L")").c_str(), SDDL_REVISION_1, &d,
        0);
    LocalFree(text);
    if (!d) return;
    BOOL there, by_default;
    PACL list = nullptr;
    GetSecurityDescriptorDacl(d, &there, &list, &by_default);
    for (const wchar_t *f : {L"\\Users", L"\\private\\var", L"\\private\\tmp", L"\\Library\\Keychains"}) {
        std::wstring w = root + f;
        PSECURITY_DESCRIPTOR had = nullptr;
        SECURITY_DESCRIPTOR_CONTROL c = 0;
        DWORD v = 0;
        if (GetNamedSecurityInfoW(w.c_str(), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, 0, 0, 0, 0, &had)) continue;
        GetSecurityDescriptorControl(had, &c, &v);
        LocalFree(had);
        if (c & SE_DACL_PROTECTED) continue;
        if (DWORD e =
                SetNamedSecurityInfoW(w.data(), SE_FILE_OBJECT,
                                      DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, 0, 0, list, 0))
            fprintf(stderr, "ciderserver: other users can read %s (error %lu)\n", wide_to_utf8(w).c_str(), e);
    }
    LocalFree(d);
}

// A desktop for it alone, which nobody ever sees: it needs a window for OpenGL, and from there it finds no other
// program's windows and gets no picture of the screen.
static wchar_t *graphics_desktop() {
    static wchar_t name[60];
    static HDESK desk = [] {
        SECURITY_ATTRIBUTES a = {sizeof a};
        ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:(A;;GA;;;WD)S:(ML;;NW;;;LW)", SDDL_REVISION_1,
                                                             &a.lpSecurityDescriptor, 0);
        swprintf(name, 60, L"cider-graphics-%lu", GetCurrentProcessId());
        HDESK d = CreateDesktopW(name, 0, 0, 0, GENERIC_ALL, &a);
        LocalFree(a.lpSecurityDescriptor);
        if (!d) fprintf(stderr, "ciderserver: no desktop for the graphics process (error %lu)\n", GetLastError());
        return d;
    }();
    return desk ? name : nullptr;
}

// For the main thread until it is sealed: all the rights of the user, but a restricted token by its form, or the
// process above could not use it.
static HANDLE first_token() {
    HANDLE t = own_token(), r = 0, i = 0;
    auto g = token_info(t, TokenGroups), u = token_info(t, TokenUser);
    auto *groups = (TOKEN_GROUPS *)g.data();
    Sids only;
    only.add(((TOKEN_USER *)u.data())->User.Sid);
    only.add(WinRestrictedCodeSid);
    for (DWORD k = 0; k < groups->GroupCount; k++)
        if (!(groups->Groups[k].Attributes & SE_GROUP_INTEGRITY)) only.add(groups->Groups[k].Sid);
    if (CreateRestrictedToken(t, 0, 0, 0, 0, 0, (DWORD)only.own.size(), only.get(), &r))
        DuplicateTokenEx(r, TOKEN_IMPERSONATE | TOKEN_QUERY, 0, SecurityImpersonation, TokenImpersonation, &i);
    if (!i) fprintf(stderr, "ciderserver: no first token (error %lu)\n", GetLastError());
    if (r) CloseHandle(r);
    CloseHandle(t);
    return i;
}

// Its Windows environment: what Windows' own libraries want, and our own switches. The user's may hold passwords and
// keys.
static std::wstring environment() {
    std::wstring r;
    wchar_t *all = GetEnvironmentStringsW();
    for (wchar_t *p = all; *p; p += wcslen(p) + 1) {
        std::wstring e = p;
        for (const wchar_t *n : {L"CIDER_", L"SystemRoot=", L"SystemDrive=", L"NUMBER_OF_PROCESSORS=", L"windir="}) {
            if (!_wcsnicmp(e.c_str(), n, wcslen(n))) {
                r += e + L'\0';
                break;
            }
        }
    }
    // It may not ask Windows whose it is
    FreeEnvironmentStringsW(all);
    r += L"CIDER_USER=" + utf8_to_wide(user_name()) + L'\0';
    r += L'\0';
    return r;
}

bool box_start(Proc &c, const wchar_t *exe, HANDLE job, PROCESS_INFORMATION &pi) {
    static HANDLE first = first_token();
    static HANDLE all[4] = {0, final_token(BOX_PAGE), final_token(BOX_NETWORK), 0};
    if (c.box == BOX_GPU && !all[BOX_GPU]) all[BOX_GPU] = graphics_token();
    HANDLE last = all[c.box];
    if (!first || !last) return false;
    HANDLE own = CreateJobObjectW(0, 0);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit = {};
    limit.BasicLimitInformation.LimitFlags =
        JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
    limit.BasicLimitInformation.ActiveProcessLimit = 1;
    if (!own || !SetInformationJobObject(own, JobObjectExtendedLimitInformation, &limit, sizeof limit)) return false;
    JOBOBJECT_BASIC_UI_RESTRICTIONS ui = {JOB_OBJECT_UILIMIT_DESKTOP | JOB_OBJECT_UILIMIT_DISPLAYSETTINGS |
                                          JOB_OBJECT_UILIMIT_EXITWINDOWS | JOB_OBJECT_UILIMIT_GLOBALATOMS |
                                          JOB_OBJECT_UILIMIT_HANDLES | JOB_OBJECT_UILIMIT_READCLIPBOARD |
                                          JOB_OBJECT_UILIMIT_WRITECLIPBOARD | JOB_OBJECT_UILIMIT_SYSTEMPARAMETERS};
    if (c.box == BOX_GPU && !SetInformationJobObject(own, JobObjectBasicUIRestrictions, &ui, sizeof ui)) return false;
    // To the log it may only add
    HANDLE jobs[] = {job, own}, err = 0;
    if (HANDLE own_err = GetStdHandle(STD_ERROR_HANDLE)) {
        bool log = GetFileType(own_err) == FILE_TYPE_DISK;
        DuplicateHandle(GetCurrentProcess(), own_err, GetCurrentProcess(), &err,
                        log ? FILE_APPEND_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE : 0, TRUE,
                        log ? 0 : DUPLICATE_SAME_ACCESS);
    }
    DWORD children = PROCESS_CREATION_CHILD_PROCESS_RESTRICTED;
    u64 policy = PROCESS_CREATION_MITIGATION_POLICY_WIN32K_SYSTEM_CALL_DISABLE_ALWAYS_ON |
                 PROCESS_CREATION_MITIGATION_POLICY_EXTENSION_POINT_DISABLE_ALWAYS_ON |
                 // not: no code of its own, which JavaScript's compiler and dyld make
                 PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_NO_REMOTE_ALWAYS_ON |
                 PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_NO_LOW_LABEL_ALWAYS_ON |
                 PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_PREFER_SYSTEM32_ALWAYS_ON;
    // OpenGL needs a window, and the driver its part of win32k
    if (c.box == BOX_GPU) policy &= ~PROCESS_CREATION_MITIGATION_POLICY_WIN32K_SYSTEM_CALL_DISABLE_ALWAYS_ON;
    STARTUPINFOEXW si = {sizeof si};
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(0, 4, 0, &size);
    std::vector<u8> list(size);
    si.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)list.data();
    InitializeProcThreadAttributeList(si.lpAttributeList, 4, 0, &size);
    auto set = [&](DWORD_PTR what, void *p, SIZE_T n) {
        return UpdateProcThreadAttribute(si.lpAttributeList, 0, what, p, n, 0, 0) != 0;
    };
    bool ok = set(PROC_THREAD_ATTRIBUTE_JOB_LIST, jobs, sizeof jobs) &&
              set(PROC_THREAD_ATTRIBUTE_CHILD_PROCESS_POLICY, &children, sizeof children) &&
              set(PROC_THREAD_ATTRIBUTE_MITIGATION_POLICY, &policy, sizeof policy);
    // Of our handles it gets this one only
    if (err) {
        ok = ok && set(PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &err, sizeof err);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdError = err;
    }
    if (c.box == BOX_GPU && !(si.StartupInfo.lpDesktop = graphics_desktop())) return false;
    static std::wstring env = environment();
    wchar_t folder[MAX_PATH];
    GetSystemDirectoryW(folder, MAX_PATH);
    wchar_t line[] = L"cider --started";
    ok = ok && CreateProcessAsUserW(last, exe, line, 0, 0, err != 0,
                                    EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | DETACHED_PROCESS |
                                        CREATE_UNICODE_ENVIRONMENT,
                                    env.data(), folder, &si.StartupInfo, &pi);
    DWORD e = GetLastError();
    if (err) CloseHandle(err);
    CloseHandle(own);
    if (!ok) {
        fprintf(stderr, "ciderserver: cannot start a %s process shut in (error %lu)\n", kind_name(c.box), e);
        SetLastError(e);
        return false;
    }
    // Windows loads libraries with several threads, but only the main one has the first token
    PROCESS_BASIC_INFORMATION b = {};
    u64 params = 0;
    DWORD one = 1;
    NtQueryInformationProcess(pi.hProcess, ProcessBasicInformation, &b, sizeof b, 0);
    ok = ReadProcessMemory(pi.hProcess, (u8 *)b.PebBaseAddress + 0x20, &params, 8, 0) &&
         WriteProcessMemory(pi.hProcess, (void *)(params + 0x40c), &one, 4, 0) && SetThreadToken(&pi.hThread, first);
    if (!ok) {
        fprintf(stderr, "ciderserver: cannot prepare a %s process (error %lu)\n", kind_name(c.box), GetLastError());
        TerminateProcess(pi.hProcess, 1);
        CloseHandle(pi.hProcess);
        CloseHandle(pi.hThread);
    }
    return ok;
}

// It is ready: now the lowest integrity, which keeps it from sending or writing to anything of the user's even where
// that is open to all
static i64 seal(Proc &p) {
    HANDLE t = 0;
    u8 low[SECURITY_MAX_SID_SIZE];
    DWORD n = sizeof low;
    CreateWellKnownSid(p.box == BOX_GPU ? WinLowLabelSid : WinUntrustedLabelSid, 0, low, &n);
    TOKEN_MANDATORY_LABEL l = {{low, SE_GROUP_INTEGRITY}};
    bool ok = OpenProcessToken(p.process, TOKEN_ADJUST_DEFAULT | TOKEN_QUERY, &t) &&
              SetTokenInformation(t, TokenIntegrityLevel, &l, sizeof l);
    DWORD e = GetLastError();
    if (t) CloseHandle(t);
    mach_seal(p);
    if (!ok)
        fprintf(stderr, "ciderserver: cannot seal a %s process (error %lu)\n", kind_name(p.box), e);
    else
        p.sealed = true;
    return ok ? 0 : -E_PERM;
}

// ---- where a file is ----
std::wstring lower_case(std::wstring w) {
    for (auto &c : w)
        c = towlower(c);
    return w;
}

// ---- the network ----
// A process without rights cannot open Windows' network driver, but it can use sockets that somebody else opened. It
// gets those of the two usual kinds, and what a program can know of the network.
std::string inet_report(u32 what);
i64 inet_socket_for(HANDLE process, int family, int type, int protocol, std::string &info);

i64 box_net(Proc &p, const u64 *a) {
    std::string s;
    i64 r = 0;
    if (a[0] == N_SOCKET)
        r = inet_socket_for(p.process, (int)a[1], (int)a[2], (int)a[3], s);
    else
        s = inet_report((u32)a[0]);
    if (r < 0) return r;
    if (s.size() > a[5] || !proc_copy(p, a[4], s.data(), s.size(), true, false)) return -E_FAULT;
    return s.size();
}

// ---- protected films ----
// The graphics process may start no program; ciderfilm.exe (film.cpp) starts here, for pipes that carry the asking
// process' number.
i64 box_film(Proc &p, const u64 *a, HANDLE job) {
    wchar_t in[80] = {};
    if (!proc_copy(p, a[0], in, sizeof in - 2, false, false)) return -E_FAULT;
    std::wstring name = in, begin = L"\\\\.\\pipe\\cider-film-" + std::to_wstring(GetProcessId(p.process)) + L"-";
    if (p.film || !name.starts_with(begin) || name.size() == begin.size() ||
        name.find_first_not_of(L"0123456789", begin.size()) != name.npos)
        return -E_INVAL;
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(0, exe, MAX_PATH);
    wcscpy(wcsrchr(exe, L'\\') + 1, L"ciderfilm.exe");
    std::wstring folder =
        p.root + L"\\Users\\" + utf8_to_wide(user_name()) + L"\\Library\\Application Support\\Cider PlayReady";
    // One is enough
    std::wstring line = L"\"" + std::wstring(exe) + L"\" " + name + L" " + name + L"-back \"" + folder + L"\"";
    STARTUPINFOW s{sizeof s};
    PROCESS_INFORMATION pi{};
    if (!CreateProcessW(exe, line.data(), 0, 0, FALSE, CREATE_NO_WINDOW | CREATE_SUSPENDED, 0, 0, &s, &pi))
        return -E_ACCES;
    p.film = true;
    AssignProcessToJobObject(job, pi.hProcess);
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
    HANDLE o = hand_over(p, pi.hProcess, SYNCHRONIZE);
    CloseHandle(pi.hProcess);
    return (i64)o;
}

// ---- sandbox extensions ----
// How WebKit opens a hole for one file, as on the Mac: a process that may use it gets a text for it, and sends that
// to one that may not yet. The text is chance, and what it stands for is known only here. compat/sandbox.m puts it on
// the end of Darling's own.
struct Token {
    std::wstring path;
    bool write;
    int target;
};

static std::mutex tokens_lock;
static std::map<std::string, Token> tokens;
static i64 next_grant = 1;

i64 box_token(Proc &p, const u64 *a, u64 *out) {
    switch (a[0]) {
    case T_SEAL:
        if (!p.box || p.sealed) return -E_PERM;
        if (Root &r = root_of(p); r.known) out[0] = (u64)hand_over(p, r.table, SECTION_MAP_READ);
        return seal(p);
    case T_ISSUE: { // (Windows path, bytes, write, process it is for or 0) -> 32 letters at a[5]
        std::wstring w(std::min<u64>(a[2] / 2, 32000), 0);
        if (!proc_copy(p, a[1], w.data(), w.size() * 2, false, false) || w.size() < 3) return -E_FAULT;
        if (!w.starts_with(L"\\\\")) w = L"\\\\?\\" + w;
        std::wstring real;
        Place at;
        if (!locate(p, w, at)) return -E_NOENT;
        HANDLE h = 0;
        if (nt_open_either(at.at, at.rest, FILE_READ_ATTRIBUTES, FILE_OPEN_REPARSE_POINT, h) >= 0) {
            real = canon(p, h);
            CloseHandle(h);
        } else { // a file that is still to be made: by its folder
            size_t i = at.rest.rfind(L'\\');
            std::wstring up = i == at.rest.npos ? L"" : at.rest.substr(0, i),
                         name = i == at.rest.npos ? at.rest : at.rest.substr(i + 1);
            if (name.empty() || nt_open(at.at, up, FILE_READ_ATTRIBUTES, FILE_OPEN,
                                        FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT, h) < 0)
                return -E_NOENT;
            real = canon(p, h);
            CloseHandle(h);
            if (real.empty()) return -E_NOENT;
            if (real.back() != L'\\') real += L'\\';
            real += lower_case(name);
        }
        // No more than it has itself
        if (real.empty() || real == L"\\") return -E_PERM;
        bool write = a[3] != 0;
        u32 need = READ | (write ? WRITE : 0);
        if (p.sealed && (may(p, real) & need) != need) {
            box_refused(p, "token", wide_to_utf8(real));
            return -E_PERM;
        }
        u8 r[16];
        if (BCryptGenRandom(0, r, 16, BCRYPT_USE_SYSTEM_PREFERRED_RNG)) return -E_AGAIN;
        char t[33];
        for (int i = 0; i < 16; i++)
            snprintf(t + i * 2, 3, "%02x", r[i]);
        {
            std::lock_guard g(tokens_lock);
            if (tokens.size() > 1 << 20) return -E_NOMEM;
            tokens[t] = {real, write, (int)a[4]};
        }
        offer(real);
        return proc_copy(p, a[5], t, 32, true, false) ? 0 : -E_FAULT;
    }
    case T_CONSUME: {
        std::string t(32, 0);
        if (!proc_copy(p, a[1], t.data(), 32, false, false)) return -E_FAULT;
        Token x;
        if (!p.box) return 0;
        {
            std::lock_guard g(tokens_lock);
            auto i = tokens.find(t);
            if (i == tokens.end() || i->second.target && i->second.target != p.pid) return -E_INVAL;
            x = i->second;
        }
        std::lock_guard g(p.grants_lock);
        i64 n;
        {
            std::lock_guard g2(tokens_lock);
            n = next_grant++;
        }
        p.grants[n] = {x.path, x.write};
        if (say() && p.box) {
            fprintf(stderr, "ciderserver: [sandbox] %s may %s %s\n", kind_name(p.box), x.write ? "write" : "read",
                    wide_to_utf8(x.path).c_str());
        }
        return n;
    }
    case T_RELEASE: {
        std::lock_guard g(p.grants_lock);
        return p.grants.erase((i64)a[1]) ? 0 : -E_INVAL;
    }
    }
    return -E_INVAL;
}

std::string box_path(Proc &p, HANDLE h) {
    std::wstring w = canon(p, h);
    for (auto &c : w)
        if (c == L'\\') c = L'/';
    return wide_to_utf8(w);
}

// ---- what it may ask launchd ----
// Its calls have the numbers 400 to 439 (launchd's job.defs); of them only a service's own check-in and the look-up
// of services is let through, for these. The others start, stop and define programs. `body`: the bytes after the
// message's header, in the kernel's own memory already. A name that is refused becomes one that nobody has, which
// every caller knows how to take.
bool box_message(Proc &p, bool to_launchd, u8 *body, size_t n, int id) {
    // 402: a service asks for the port that launchd keeps for it, and gets only its own. (launchd also takes XPC
    // messages, to start and stop services)
    if (!to_launchd && (id < 400 || id > 439) || id == 402) return true;
    // 403 puts a port under a name. The graphics process does so with each film that it shows: Safari finds the layer
    // by its number, which is chance (Darling's CAContext.m). After the one port there come eight bytes that say how
    // numbers are written, then the name
    if (id == 403 && p.box == BOX_GPU && n >= 28 + 128 && *(u32 *)body == 1) {
        std::string s((char *)body + 28, strnlen((char *)body + 28, 128)), begin = "org.darlinghq.QuartzCore.context.";
        if (s.size() == begin.size() + 8 && s.starts_with(begin) &&
            s.find_first_not_of("0123456789abcdef", begin.size()) == s.npos)
            return true;
        box_refused(p, "name", s);
        return false;
    }
    if (id != 404 || n < 8 + 128) {
        box_refused(p, "launchd call", std::to_string(id));
        return false;
    }
    static const std::vector<std::string> all = {"com.apple.system.notification_center", "com.apple.system.logger",
                                                 "com.apple.logd", "com.apple.FontObjectsServer", "com.apple.fonts"},
                                          // The Mac's profile also lets it ask for keys; here it needs none
        layers = {"safari-on-windows.layers"},
                                          network = {"com.apple.SystemConfiguration.configd",
                                                     "com.apple.SystemConfiguration.DNSConfiguration",
                                                     "com.apple.dnssd.service",
                                                     "com.apple.trustd",
                                                     "com.apple.trustd.agent",
                                                     "com.apple.WebPrivacy.Service"};
    char *name = (char *)body + 8;
    std::string s(name, strnlen(name, 128));
    auto in = [&](const std::vector<std::string> &l) { return std::find(l.begin(), l.end(), s) != l.end(); };
    // layers: Safari is told of a new one, videolayers.m
    if (in(all) || p.box != BOX_PAGE && in(network) || p.box == BOX_GPU && in(layers)) return true;
    box_refused(p, "service", s);
    memset(name, 0, 128);
    strcpy(name, "cider.not.allowed");
    return true;
}
