// An instance is a Mac system that is up: launchd and its services, which programs started later join. `cider
// --instance main program` starts it if it is not up. Here is what its folder needs before launchd can run; the
// accounts are those that Darling's launcher writes (src/startup/darling.c, GPLv3).
#include "share.h"

static std::string user_name() {                        // the Mac account: the Windows name in plain letters
    wchar_t w[257]; DWORD n = 257; std::string s; if (GetUserNameW(w, &n)) for (wchar_t *p = w; *p; p++) if (iswascii(*p) && iswalnum(*p)) s += (char)towlower(*p);
    return s.empty() || isdigit((u8)s[0]) || s == "root" ? "user" : s;
}
static void write_new(const std::string &path, const std::string &text) {
    HANDLE h = CreateFileW(to_windows(path).c_str(), GENERIC_WRITE, 0, 0, CREATE_NEW, 0, 0); if (h == INVALID_HANDLE_VALUE) return;      // there already
    DWORD n; WriteFile(h, text.data(), (DWORD)text.size(), &n, 0); CloseHandle(h);
}
std::vector<std::string> instance_env() {
    std::string u = user_name();
    return {"HOME=/Users/" + u, "USER=" + u, "LOGNAME=" + u, "SHELL=/bin/bash", "TMPDIR=/private/var/tmp", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8"};
}
void instance_prepare() {
    std::string u = user_name(), home = "/Users/" + u;
    for (std::string d : std::vector<std::string>{"/private/tmp", "/private/var/tmp", "/private/var/run", "/private/var/log", "/private/var/folders", "/Users", home, home + "/Library", home + "/Library/Preferences", home + "/Library/Caches", home + "/Library/Logs", home + "/Library/Application Support", home + "/Desktop", home + "/Documents", home + "/Downloads"})
        CreateDirectoryW(to_windows(d).c_str(), 0);
    write_new("/private/etc/passwd", "root:*:0:0:System Administrator:/var/root:/bin/sh\n" + u + ":*:501:20:" + u + ":" + home + ":/bin/bash\n");
    write_new("/private/etc/master.passwd", "root:*:0:0::0:0:System Administrator:/var/root:/bin/sh\n" + u + ":*:501:20::0:0:" + u + ":" + home + ":/bin/bash\n");
    std::string g; struct { const char *name; int id; bool root, user; } groups[] = {{"nobody", -2}, {"nogroup", -1}, {"wheel", 0, true}, {"daemon", 1, true}, {"kmem", 2, true}, {"sys", 3, true}, {"tty", 4, true}, {"operator", 5, true}, {"mail", 6}, {"bin", 7}, {"procview", 8, true}, {"procmod", 9, true}, {"owner", 10}, {"everyone", 12, false, true}, {"group", 16}, {"staff", 20, true, true}, {"localaccounts", 61, false, true}, {"admin", 80, true, true}};
    for (auto &x : groups) g += std::string(x.name) + ":*:" + std::to_string(x.id) + ":" + (x.root ? "root" : "") + (x.root && x.user ? "," : "") + (x.user ? u : "") + "\n";
    write_new("/private/etc/group", g);
}
