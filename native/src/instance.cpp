// An instance is a Mac system that is up: launchd and its services, which programs started later join. `cider
// --instance main program` starts it if it is not up. Here is what its folder needs before launchd can run; the
// accounts are those that Darling's launcher writes (src/startup/darling.c, GPLv3).
#include "share.h"

static void write_new(const std::string &path, const std::string &text, DWORD how = CREATE_NEW) {
    // There already
    HANDLE h = CreateFileW(to_windows(path).c_str(), GENERIC_WRITE, 0, 0, how, 0, 0);
    if (h == INVALID_HANDLE_VALUE) return;
    DWORD n;
    WriteFile(h, text.data(), (DWORD)text.size(), &n, 0);
    CloseHandle(h);
}

// The language and region of Windows, for all accounts; what is chosen in an account goes before it. Without them
// dates read "2026 M12 23".
static void write_region() {
    wchar_t region[LOCALE_NAME_MAX_LENGTH] = L"en-US", langs[512] = L"";
    GetUserDefaultLocaleName(region, LOCALE_NAME_MAX_LENGTH);
    ULONG count = 0, size = 512;
    std::string list;
    if (GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, langs, &size)) {
        for (wchar_t *l = langs; *l; l += wcslen(l) + 1)
            list += "<string>" + wide_to_utf8(l) + "</string>";
    }
    std::string id = wide_to_utf8(region);
    if (size_t sort = id.find('_'); sort != id.npos) id.resize(sort);
    if (size_t dash = id.rfind('-'); dash != id.npos && id.size() - dash <= 4) { // en-US, but zh-Hans alone stays
        // "English (Europe)" has no money; the country does
        id[dash] = '_';
        wchar_t land[9];
        if (isdigit((u8)id[dash + 1]) && GetUserDefaultGeoName(land, 9) == 3)
            id = id.substr(0, dash + 1) + wide_to_utf8(land);
    }
    write_new(
        "/Library/Preferences/.GlobalPreferences.plist",
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict><key>AppleLocale</key><string>" + id +
            "</string><key>AppleLanguages</key><array>" + (list.empty() ? "<string>en-US</string>" : list) +
            "</array></dict></plist>\n",
        CREATE_ALWAYS);
}

// Every start needs these services. launchd starts them only once somebody asks for them, and Safari's start then
// waits for each, one after the other.
static void start_with_system(const std::string &job) {
    std::string path = "/System/Library/" + job + ".plist", t(1 << 16, 0);
    HANDLE h = CreateFileW(to_windows(path).c_str(), GENERIC_READ, FILE_SHARE_READ, 0, OPEN_EXISTING, 0, 0);
    if (h == INVALID_HANDLE_VALUE) return;
    DWORD n = 0;
    bool ok = ReadFile(h, t.data(), (DWORD)t.size(), &n, 0);
    CloseHandle(h);
    if (!ok || n == t.size()) return;
    t.resize(n);
    size_t end = t.rfind("</dict>");
    if (end == t.npos || t.find("<plist") == t.npos || t.find("<key>RunAtLoad</key>") != t.npos) return;
    t.insert(end, "<key>RunAtLoad</key><true/>");
    write_new(path, t, CREATE_ALWAYS);
}

std::vector<std::string> instance_env() {
    std::string u = user_name();
    return {"HOME=/Users/" + u,
            "USER=" + u,
            "LOGNAME=" + u,
            "SHELL=/bin/bash",
            "TMPDIR=/private/var/tmp",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG=en_US.UTF-8"};
}

void instance_prepare() {
    std::string u = user_name(), home = "/Users/" + u;
    for (std::string d : std::vector<std::string>{
             "/Library", "/Library/Preferences", "/private/tmp", "/private/var/tmp", "/private/var/run",
             "/private/var/log", "/private/var/folders", "/Users", home, home + "/Library",
             home + "/Library/Preferences", home + "/Library/Caches", home + "/Library/Logs",
             home + "/Library/Application Support", home + "/Desktop", home + "/Documents", home + "/Downloads"})
        CreateDirectoryW(to_windows(d).c_str(), 0);
    write_new("/private/etc/passwd", "root:*:0:0:System Administrator:/var/root:/bin/sh\n" + u + ":*:501:20:" + u +
                                         ":" + home + ":/bin/bash\n");
    write_new("/private/etc/master.passwd", "root:*:0:0::0:0:System Administrator:/var/root:/bin/sh\n" + u +
                                                ":*:501:20::0:0:" + u + ":" + home + ":/bin/bash\n");
    std::string g;

    struct {
        const char *name;
        int id;
        bool root, user;
    } groups[] = {{"nobody", -2},
                  {"nogroup", -1},
                  {"wheel", 0, true},
                  {"daemon", 1, true},
                  {"kmem", 2, true},
                  {"sys", 3, true},
                  {"tty", 4, true},
                  {"operator", 5, true},
                  {"mail", 6},
                  {"bin", 7},
                  {"procview", 8, true},
                  {"procmod", 9, true},
                  {"owner", 10},
                  {"everyone", 12, false, true},
                  {"group", 16},
                  {"staff", 20, true, true},
                  {"localaccounts", 61, false, true},
                  {"admin", 80, true, true}};

    for (auto &x : groups) {
        g += std::string(x.name) + ":*:" + std::to_string(x.id) + ":" + (x.root ? "root" : "") +
             (x.root && x.user ? "," : "") + (x.user ? u : "") + "\n";
    }
    write_new("/private/etc/group", g);
    write_region();
    for (auto job : {"LaunchDaemons/com.apple.pboard", "LaunchDaemons/com.apple.distnoted.xpc.agent",
                     "LaunchAgents/com.apple.secd"})
        start_with_system(job);
}
