// XPC services have no terminal: send what they print to /tmp/service-<name>-<pid>.log in the Darling prefix, note why
// they exit, and let a crash leave a core dump there (launch-test.sh reads it).
#include <execinfo.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <unistd.h>

#define INTERPOSE_SYM(new, old) __attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } i_##new = { (void *)new, (void *)old }
static void logExit(const char *how, int status) {
    if (!getenv("SOW_SERVICE")) return;
    void *frames[12]; int n = backtrace(frames, 12); fprintf(stderr, "[service] %s(%d)\n", how, status); backtrace_symbols_fd(frames, n, 2);
}
static void sow_exit(int s) { logExit("exit", s); exit(s); }
static void sow__exit(int s) { logExit("_exit", s); _exit(s); }
INTERPOSE_SYM(sow_exit, exit);
INTERPOSE_SYM(sow__exit, _exit);

__attribute__((constructor(101))) static void SOWServiceLog(void) {
    // macOS starts services with HOME set, Darling does not; Safari's services quit without it. This is the shell's home.
    if (!getenv("HOME")) setenv("HOME", access("/Users/root", F_OK) ? "/var/root" : "/Users/root", 1);
    const char *name = getenv("SOW_SERVICE"); if (!name) return;
    char path[512]; snprintf(path, sizeof path, "/private/tmp/service-%s-%d.log", name, getpid());
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644); if (fd < 0) return;
    dup2(fd, 1); dup2(fd, 2); close(fd); setvbuf(stdout, NULL, _IOLBF, 0); fprintf(stderr, "[service] %s started\n", name);
    struct rlimit core = { RLIM_INFINITY, RLIM_INFINITY }; setrlimit(RLIMIT_CORE, &core); chdir("/private/tmp");
}
