// The part of Linux's /proc that Darling's libsystem_kernel reads, made up on each open.
#include "share.h"
#include <psapi.h>
#pragma comment(lib, "psapi.lib")

FileP text_file(const std::string &path, const std::string &text) {
    FileP f = memory_object(std::max<size_t>(text.size(), 1));
    if (!f) return f;
    f->path = path;
    f->size = text.size();
    f->flags = 0;
    if (void *v = MapViewOfFile(f->section, FILE_MAP_WRITE, 0, 0, 0)) {
        memcpy(v, text.data(), text.size());
        UnmapViewOfFile(v);
    }
    return f;
}

static FileP folder(const std::string &path, const std::vector<std::string> &names) {
    auto f = std::make_shared<File>();
    f->kind = File::Dir;
    f->path = path;
    for (auto &n : names)
        f->entries.push_back({n, {std::hash<std::string>()(path + n) | 1, 4}});
    return f;
}

static std::string line(const char *fmt, ...) {
    char b[1024];
    va_list v;
    va_start(v, fmt);
    int n = vsnprintf(b, sizeof b, fmt, v);
    va_end(v);
    return std::string(b, std::min(std::max(n, 0), 1023));
}

static std::string cpu_info() {
    int r[12];
    for (int i = 0; i < 3; i++)
        __cpuid(r + i * 4, 0x80000002 + i);
    char name[49] = {};
    memcpy(name, r, 48);
    int v[4];
    __cpuid(v, 0);
    char vendor[13] = {};
    memcpy(vendor, &v[1], 4);
    memcpy(vendor + 4, &v[3], 4);
    memcpy(vendor + 8, &v[2], 4);
    __cpuid(v, 1);
    int family = v[0] >> 8 & 15, model = v[0] >> 4 & 15;
    if (family == 15) family += v[0] >> 20 & 255;
    if (family >= 6) model |= v[0] >> 12 & 0xf0;
    DWORD n = 0;
    GetLogicalProcessorInformation(0, &n);
    std::vector<SYSTEM_LOGICAL_PROCESSOR_INFORMATION> l(n / sizeof(SYSTEM_LOGICAL_PROCESSOR_INFORMATION));
    GetLogicalProcessorInformation(l.data(), &n);
    int cores = 0, all = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
    for (auto &x : l)
        cores += x.Relationship == RelationProcessorCore;
    std::string s;
    for (int i = 0; i < all; i++) {
        s += line("processor\t: %d\nvendor_id\t: %s\ncpu family\t: %d\nmodel\t\t: %d\nmodel name\t: %s\nstepping\t: "
                  "%d\nphysical id\t: 0\nsiblings\t: %d\ncore id\t\t: %d\ncpu cores\t: %d\n\n",
                  i, vendor, family, model, name, v[0] & 15, all, i * cores / all, cores);
    }
    return s;
}

static std::string of_process(int pid, const std::string &what, bool &known) {
    std::string b(sizeof(ProcInfo) + 65536, 0);
    auto &p = *(ProcInfo *)b.data();
    i64 n = server(H_PROC, {(u64)pid, (u64)b.data(), b.size()});
    known = n >= 0;
    if (!known) return "";
    std::string path = p.path, name = path.substr(path.rfind('/') + 1).substr(0, 15),
                args(b.data() + sizeof p, n - sizeof p);
    if (what == "comm") return name + "\n";
    if (what == "cmdline") return args;
    if (what == "exe") return path;
    if (what == "statm") return line("%llu %llu 0 0 0 0 0\n", p.size / PAGE, p.resident / PAGE);
    if (what == "stat") {
        return line("%d (%s) %c %d %d %d 0 -1 0 0 0 0 0 %llu %llu 0 0 20 0 %d 0 %llu %llu %llu 18446744073709551615 0 "
                    "0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n",
                    p.pid, name.c_str(), p.ended ? 'Z' : 'S', p.parent, p.group, p.session, p.user / 10000000,
                    p.sys / 10000000, p.threads, (p.start - std::min(p.start, realtime_offset)) / 10000000, p.size,
                    p.resident / PAGE);
    }
    if (what == "status") {
        return line("Name:\t%s\nState:\t%s\nTgid:\t%d\nPid:\t%d\nPPid:\t%d\nUid:\t501\t501\t501\t501\nGid:"
                    "\t20\t20\t20\t20\nVmSize:\t%llu kB\nVmRSS:\t%llu kB\nThreads:\t%d\n",
                    name.c_str(), p.ended ? "Z (zombie)" : "S (sleeping)", p.pid, p.pid, p.parent, p.size / 1024,
                    p.resident / 1024, p.threads);
    }
    if (what == "mounts") return "/dev/disk1s1 / ext4 rw 0 0\n";
    known = what.empty();
    return "";
}

// `path` starts with /proc. Null: there is no such file.
FileP proc_open(const std::string &path) {
    std::string p = path.substr(5);
    while (!p.empty() && p.back() == '/')
        p.pop_back();
    if (!p.empty()) p.erase(0, 1);
    if (p.empty()) {
        std::vector<int> l(4096);
        i64 n = server(H_PROC, {0, (u64)l.data(), l.size() * 4});
        std::vector<std::string> names = {"self"};
        for (i64 i = 0; i < n; i++)
            names.push_back(std::to_string(l[i]));
        return folder(path, names);
    }
    MEMORYSTATUSEX m = {sizeof m};
    GlobalMemoryStatusEx(&m);
    if (p.rfind("net/", 0) == 0) {
        bool known;
        std::string t = inet_proc(p.substr(4), known);
        return known ? text_file(path, t) : nullptr;
    }
    if (p == "mounts") p = "self/mounts";
    if (p == "cpuinfo") return text_file(path, cpu_info());
    if (p == "stat")
        return text_file(path, line("cpu  0 0 0 0 0 0 0 0 0 0\nbtime %llu\n", realtime_offset / 1000000000));
    if (p == "uptime") return text_file(path, line("%llu.00 0.00\n", clock_ns(1) / 1000000000));
    if (p == "loadavg") return text_file(path, "0.10 0.10 0.10 1/100 100\n");
    if (p == "meminfo") {
        PERFORMANCE_INFORMATION i = {sizeof i};
        GetPerformanceInfo(&i, sizeof i);
        return text_file(
            path, line("MemTotal: %llu kB\nMemFree: %llu kB\nMemAvailable: %llu kB\nBuffers: 0 kB\nCached: %llu "
                       "kB\nSReclaimable: 0 kB\nShmem: 0 kB\nSwapTotal: %llu kB\nSwapFree: %llu kB\n",
                       m.ullTotalPhys / 1024, m.ullAvailPhys / 1024, m.ullAvailPhys / 1024, (u64)i.SystemCache * 4,
                       (m.ullTotalPageFile - m.ullTotalPhys) / 1024, (m.ullTotalPageFile - m.ullTotalPhys) / 1024));
    }
    if (p == "sys/kernel/pid_max") return text_file(path, "99999\n");
    if (p == "sys/kernel/threads-max") return text_file(path, "8192\n");
    if (p == "sys/fs/file-nr") return text_file(path, "1000 0 100000\n");
    if (p == "sys/kernel/random/boot_id") {
        return text_file(
            path, line("%08llx-0000-4000-8000-%012llx\n", realtime_offset >> 32, realtime_offset & 0xffffffffffff));
    }
    int pid = 0;
    size_t i = 0;
    if (p.compare(0, 4, "self") == 0) {
        pid = my_pid;
        i = 4;
    } else {
        while (i < p.size() && isdigit((u8)p[i]))
            pid = pid * 10 + p[i++] - '0';
    }
    if (!pid || i < p.size() && p[i] != '/') return nullptr;
    std::string what = i < p.size() ? p.substr(i + 1) : "";
    bool known;
    std::string text = of_process(pid, what, known);
    if (!known) return nullptr;
    return what.empty() ? folder(path, {"stat", "status", "cmdline", "comm", "exe", "mounts"}) : text_file(path, text);
}

std::string proc_exe(int pid) {
    bool known;
    return of_process(pid, "exe", known);
}
