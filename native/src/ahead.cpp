// The first program of an instance waits half a second for the Mac system's services (server.cpp, system_up).
// Meanwhile this does what the program will need: the copies of its libraries (vm.cpp, shared_copy), as many at a
// time as the processor likes, and OpenGL's start. Which ones is what the last start used, in
// /private/var/db/cider-ahead/<program>. A wrong list only costs some of that time.
#include "host.h"
#include <atomic>
#include <set>
#include <thread>

namespace {
struct Part {
    u64 off, len;
    int prot;
    std::string path;
    auto operator<=>(const Part &) const = default;
};

std::mutex lock;
std::vector<Part> seen;
std::atomic<bool> watching{false};

std::vector<Part> read_list(const std::wstring &w) {
    std::vector<Part> r;
    FILE *f = _wfsopen(w.c_str(), L"rb", _SH_DENYNO);
    if (!f) return r;
    char line[2048];
    while (fgets(line, sizeof line, f)) {
        Part p;
        int at = 0;
        if (sscanf_s(line, "%llx %llx %d %n", &p.off, &p.len, &p.prot, &at) == 3 && at) {
            p.path = line + at;
            while (!p.path.empty() && p.path.back() == '\n')
                p.path.pop_back();
            if (p.len < 1ull << 30) r.push_back(p);
        }
    }
    fclose(f);
    return r;
}

void write_list(const std::wstring &w, const std::vector<Part> &l) {
    std::wstring t = w + L".new";
    FILE *f = _wfsopen(t.c_str(), L"wb", _SH_DENYWR);
    if (!f) return;
    for (auto &p : l)
        fprintf(f, "%llx %llx %d %s\n", p.off, p.len, p.prot, p.path.c_str());
    bool ok = !ferror(f);
    fclose(f);
    if (!ok || !MoveFileExW(t.c_str(), w.c_str(), MOVEFILE_REPLACE_EXISTING)) DeleteFileW(t.c_str());
}

void copies(const std::wstring &where) {
    std::vector<Part> list = read_list(where);
    std::vector<HANDLE> have(list.size());
    std::atomic<size_t> next{0};
    std::vector<std::thread> t;
    for (unsigned n = std::clamp(std::thread::hardware_concurrency() / 2, 1u, 8u); n--;) {
        t.emplace_back([&] {
            for (size_t i; (i = next++) < list.size();) {
                Part &p = list[i];
                File f;
                f.kind = File::Disk;
                f.path = p.path;
                f.h = CreateFileW(to_windows(p.path).c_str(), GENERIC_READ,
                                  FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0, OPEN_EXISTING, 0, 0);
                if (f.h != INVALID_HANDLE_VALUE) have[i] = vm_copy_ahead(f, p.off, p.len, p.prot); // closed with f
            }
        });
    }
    for (auto &x : t)
        x.join();
    trace("ahead: %zu copies\n", list.size());
    // The program has its own by now
    Sleep(10000);
    for (HANDLE h : have)
        if (h) CloseHandle(h);
    std::vector<Part> now;
    {
        std::lock_guard g(lock);
        watching = false;
        now.swap(seen);
    }
    if (std::set<Part>(now.begin(), now.end()) != std::set<Part>(list.begin(), list.end())) write_list(where, now);
}
} // namespace

static void saw(const File &f, u64 off, u64 len, int prot) {
    if (!watching) return;
    std::lock_guard g(lock);
    if (watching) seen.push_back({off, len, prot, f.path});
}

void ahead(const std::string &program) {
    if (GetEnvironmentVariableA("CIDER_NOT_AHEAD", 0, 0)) return;
    watching = true;
    vm_copy_seen = saw;
    std::wstring folder = to_windows("/private/var/db/cider-ahead");
    CreateDirectoryW(folder.c_str(), 0);
    std::thread(copies, folder + L"\\" + utf8_to_wide(program.substr(program.rfind('/') + 1))).detach();
    // Its first window belongs to this thread and would end with it
    if (program.starts_with("/Applications/")) {
        std::thread([] {
            gl_ahead();
            Sleep(INFINITE);
        }).detach();
    }
}
