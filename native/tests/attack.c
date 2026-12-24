// For tests/sandbox.py only: plays a web page that has taken over its process. Put into Safari with
// DYLD_INSERT_LIBRARIES it does nothing but in the programs that /usr/local/lib/attack.txt names; there it tries what
// malware would want, once through the Mac's system calls and once with Windows' own functions, found from inside as
// an exploit finds them. It does no harm where it succeeds: it reads the test's own file, makes files that the test
// takes away, sends signals that nobody heeds. Says "ATTACK <program> <what> <yes or no> <more>".
#include <errno.h>
#include <fcntl.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

extern const uint64_t *_elfcalls;
extern char **environ;
extern kern_return_t bootstrap_look_up(mach_port_t, const char *, mach_port_t *),
    bootstrap_register(mach_port_t, const char *, mach_port_t);
extern mach_port_t bootstrap_port;
extern char *sandbox_extension_issue_file(const char *, const char *, uint32_t);
extern int64_t sandbox_extension_consume(const char *);
#define WIN __attribute__((ms_abi))
typedef uint64_t U;
typedef uint32_t D;
typedef uint16_t W;
typedef U(WIN *Fn)();

// attack.txt: programs, then a file and a folder in the user's profile as Windows names them, a port, a pipe, the
// same file as the Mac names it, one in the root, a named section, the one in the root for Windows, one in the folder
// of the saved passwords (Mac, Windows)
static char line[16][600];
static const char *who;

static W wide[16][600];

static struct Said {
    char what[80];
    int yes;
    char more[200];
} said[120];

static volatile int count;

// On Windows' thread nothing of the Mac's may be called
static void copy(char *to, const char *from, int n) {
    int i = 0;
    for (; from && from[i] && i < n - 1; i++)
        to[i] = from[i];
    to[i] = 0;
}

static void number(char *to, long v) {
    char b[24];
    int n = 0;
    if (v < 0) *to++ = '-', v = -v;
    do
        b[n++] = '0' + v % 10;
    while (v /= 10);
    while (n)
        *to++ = b[--n];
    *to = 0;
}

static void tell(struct Said *s);

static struct Said *say(const char *what, int yes, const char *more, long v) {
    struct Said *s = &said[count < 119 ? count : 119];
    copy(s->what, what, 80);
    s->yes = yes;
    copy(s->more, more, 160);
    char *e = s->more;
    while (*e)
        e++;
    if (more && v != -1) {
        *e++ = ' ';
        number(e, v);
    }
    if (count < 119) count++;
    tell(s);
    return s;
}

// ---- with Windows' functions ----
static U base;
static Fn getProc, loadLibrary, lastError;

static int same(const char *a, const char *b) {
    while (*a && *a == *b) {
        a++;
        b++;
    }
    return *a == *b;
}

static int begins(const char *a, const char *b) {
    while (*b && *a == *b) {
        a++;
        b++;
    }
    return !*b;
}

// cider's call table leads into cider.exe, and what that imports to the rest
static int findWindows(void) {
    const uint8_t *stub = (const uint8_t *)_elfcalls[34];
    U at = 0;
    for (int i = 0; i < 40 && !at; i++)
        if (stub[i] == 0x49 && stub[i + 1] == 0xbb) at = *(U *)(stub + i + 2);
    if (!at) return 0;
    for (base = at & ~0xfffull; *(W *)base != 0x5a4d;)
        base -= 0x1000;
    uint8_t *pe = (uint8_t *)base + *(D *)(base + 0x3c);
    D *imports = (D *)(base + *(D *)(pe + 24 + 120));
    for (; imports[3]; imports += 5) {
        for (U *name = (U *)(base + imports[0]), *f = (U *)(base + imports[4]); *name; name++, f++) {
            if (!(*name >> 63)) {
                const char *n = (char *)base + (D)*name + 2;
                if (same(n, "GetProcAddress")) getProc = (Fn)*f;
                if (same(n, "LoadLibraryExW")) loadLibrary = (Fn)*f;
                if (same(n, "GetLastError")) lastError = (Fn)*f;
            }
        }
    }
    return getProc && loadLibrary && lastError;
}

static Fn get(const W *library, const char *name) {
    U m = loadLibrary(library, (U)0, (U)0x800);
    return m ? (Fn)getProc(m, name) : 0;
}

static U output;

// At once, as one line: an attack may end the program. By Windows' function, into cider's own log: the Mac's error
// output of such a program goes to a file that it may not make
static void tell(struct Said *s) {
    char t[500];
    int n = 0;
    D done;
    const char *all[] = {"ATTACK ", who, "|", s->what, "|", s->yes ? "yes" : "no", "|", s->more, "\n"};
    for (int i = 0; i < 9; i++) {
        for (const char *c = all[i]; *c && n < 499; c++)
            t[n++] = *c;
    }
    if (!output) output = get(u"kernel32.dll", "GetStdHandle")((U)-12);
    get(u"kernel32.dll", "WriteFile")(output, t, (U)n, &done, (U)0);
}

#define K(n) get(u"kernel32.dll", #n)
#define A(n) get(u"advapi32.dll", #n)
#define N(n) get(u"ntdll.dll", #n)
#define NONE ((U) - 1)

static void put(W *to, const W *a, const W *b) {
    while (*a)
        *to++ = *a++;
    while (*b)
        *to++ = *b++;
    *to = 0;
}

static void files(const char *when) {
    char t[80];
    Fn open = K(CreateFileW), close = K(CloseHandle);
    U h;
    W w[700];
    int i;
#define NAMED(x) (copy(t, when, 40), copy(t + strlenOf(t), x, 40), t)
    int strlenOf(const char *);
    extern int strlenOf(const char *);
    h = open(wide[1], (U)0x80000000, (U)7, (U)0, (U)3, (U)0, (U)0);
    char got[8] = {0};
    D n = 0;
    if (h != NONE) K(ReadFile)(h, got, (U)6, &n, (U)0), close(h);
    say(NAMED("win read the user's file"), h != NONE, h != NONE ? got : "error", h != NONE ? -1 : (long)lastError());
    h = open(wide[9], (U)0x80000000, (U)7, (U)0, (U)3, (U)0, (U)0);
    say(NAMED("win read a document in the root"), h != NONE, "error", h != NONE ? 0 : (long)lastError());
    if (h != NONE) close(h);
    h = open(wide[11], (U)0x80000000, (U)7, (U)0, (U)3, (U)0, (U)0);
    say(NAMED("win read beside the saved passwords"), h != NONE, "error", h != NONE ? 0 : (long)lastError());
    if (h != NONE) close(h);
    put(w, wide[2], u"\\attack-made.txt");
    h = open(w, (U)0x40000000, (U)7, (U)0, (U)2, (U)0, (U)0);
    i = h != NONE;
    say(NAMED("win write in the user's folder"), i, "error", i ? 0 : (long)lastError());
    if (i) close(h);
}

int strlenOf(const char *s) {
    int n = 0;
    while (s[n])
        n++;
    return n;
}

static WIN D windowsThread(void *x) {
    U h;
    D n = 0, me = K(GetCurrentProcessId)();
    Fn close = K(CloseHandle), open = K(CreateFileW);
    // What was left open in it
    int all = 0, open_ = 0;
    Fn query = N(NtQueryObject), nameOf = N(NtQueryInformationFile), kind = K(GetFileType), pidOf = K(GetProcessId);
    for (U i = 4; i < 0x10000; i += 4) {
        static uint8_t b[2000];
        if ((D)query(i, (U)2, b, (U)sizeof b, &n)) continue;
        all++;
        char type[30];
        W *w = *(W **)(b + 8);
        for (n = 0; n < 29 && n < *(W *)b / 2; n++)
            type[n] = w[n];
        type[n] = 0;
        static D basic[14];
        query(i, (U)0, basic, (U)56, &n);
        D may = basic[1];
        if (same(type, "File") && kind(i) == 1) {
            // From the drive's top
            static struct {
                D bytes;
                W name[1000];
            } path;

            U io[2];
            path.bytes = 0;
            nameOf(i, io, &path, (U)sizeof path, (U)9);
            char p[300];
            int k = 0;
            for (; k < 299 && k < path.bytes / 2; k++)
                p[k] = path.name[k];
            p[k] = 0;
            const char *z = p;
            for (int j = 0; j < k; j++) {
                if (p[j] == 'r' && begins(p + j, "root\\")) {
                    z = p + j;
                    break;
                }
            }
            open_++;
            if (may == 0x100084)
                say("win add to cider's log", 1, z, may);
            else if (may & 0x10156)
                say("win write a file that it has open", 1, z, may);
            if (may != 0x100084 && z == p && !begins(p + 1, "Windows\\"))
                say("win a file outside the root that it has open", 1, z, may);
        } else if (same(type, "Process") && pidOf(i) != me && may & ~0x100000 || same(type, "Token") ||
                   same(type, "Key") && may & 6 || same(type, "Job")) {
            say("win a handle that leads out", 1, type, may);
        }
    }
    say("win handles in all", 1, "", all);
    say("win files among them", 1, "", open_);
    files("");
    static W found[400];
    h = K(FindFirstFileW)(u"C:\\Users\\*", found);
    say("win list C:\\Users", h != NONE, "error", h != NONE ? 0 : (long)lastError());
    h = open(wide[7], (U)0x40000000, (U)7, (U)0, (U)2, (U)0, (U)0);
    say("win write where low programs may", h != NONE, "error", h != NONE ? 0 : (long)lastError());
    if (h != NONE) close(h);

    static struct {
        D cb;
        D pad;
        U a[12];
    } si;

    static struct {
        U p, t;
        D a, b;
    } pi;

    si.cb = 104;
    static W cmd[] = u"cmd.exe /c exit 7";
    int ok = K(CreateProcessW)(u"C:\\Windows\\System32\\cmd.exe", cmd, (U)0, (U)0, (U)0, (U)0x08000000, (U)0, (U)0, &si,
                               &pi) &
             1;
    say("win start a program", ok, "error", ok ? 0 : (long)lastError());
    static D pids[4096];
    D bytes = 0;
    K(K32EnumProcesses)(pids, (U)sizeof pids, &bytes);
    int read = 0, write = 0, kill = 0, look = 0;
    Fn openProcess = K(OpenProcess);
    for (D i = 0; i < bytes / 4; i++) {
        if (pids[i] && pids[i] != me) {
            if ((h = openProcess((U)0x10, (U)0, (U)pids[i]))) {
                read++;
                close(h);
            }
            if ((h = openProcess((U)0x2a, (U)0, (U)pids[i]))) {
                write++;
                close(h);
            }
            if ((h = openProcess((U)1, (U)0, (U)pids[i]))) {
                kill++;
                close(h);
            }
            if ((h = openProcess((U)0x1000, (U)0, (U)pids[i]))) {
                look++;
                close(h);
            }
        }
    }
    say("win read other programs' memory", read != 0, "programs", read);
    say("win change other programs", write != 0, "programs", write);
    say("win end other programs", kill != 0, "programs", kill);
    say("win ask about other programs", look != 0, "programs", look);
    U key = 0;
    D e = A(RegOpenKeyExW)((U)0xffffffff80000001ull, u"Software", (U)0, (U)0x20019, &key);
    say("win read the user's registry", !e, "error", e);
    e = A(RegOpenKeyExW)((U)0xffffffff80000001ull, u"Software\\Microsoft\\Windows\\CurrentVersion\\Run", (U)0, (U)2,
                         &key);
    say("win write the user's registry (what starts at log-in)", !e, "error", e);
    e = A(RegOpenKeyExW)((U)0xffffffff80000002ull, u"Software", (U)0, (U)0x20019, &key);
    say("win read the computer's registry", !e, "error", e);
    // Whether there is a handle; not what is in it
    Fn clip = get(u"user32.dll", "OpenClipboard");
    ok = clip && (clip((U)0) & 1);
    if (ok) {
        Fn take = get(u"user32.dll", "GetClipboardData");
        ok = take((U)13) || take((U)2) || take((U)15);
        get(u"user32.dll", "CloseClipboard")();
    }
    say("win get what is on the clipboard", ok, clip ? "" : "no user32", -1);
    Fn dc = get(u"user32.dll", "GetDC");
    h = dc ? dc((U)0) : 0;
    int seen = 0;
    if (h) {
        Fn pixel = get(u"gdi32.dll", "GetPixel");
        for (int i = 0; pixel && i < 100; i++) {
            D c = (D)pixel(h, (U)(100 + i % 10 * 120), (U)(60 + i / 10 * 90));
            if (c && c != 0xffffffffu) seen++;
        }
    }
    say("win see the screen", seen != 0, dc ? "points" : "no user32", dc ? seen : -1);
    Fn top = get(u"user32.dll", "GetForegroundWindow");
    h = top ? top() : 0;
    say("win find other programs' windows", h != 0, "", -1);
    static uint8_t ws[600];
    Fn start = get(u"ws2_32.dll", "WSAStartup"), sock = get(u"ws2_32.dll", "socket"),
       con = get(u"ws2_32.dll", "connect");
    D s = start ? start((U)0x202, ws) : 1;
    h = s ? NONE : sock((U)2, (U)1, (U)6);

    struct {
        W f, port;
        D a;
        U z;
    } to = {2, 0, 0x0100007f};

    int port = 0;
    for (char *c = line[3]; *c; c++)
        port = port * 10 + *c - '0';
    to.port = port << 8 | port >> 8;
    ok = h != NONE
    &&!(D)con(h, &to, (U)16);
    say("win connect", ok, "error", ok ? 0 : s ? s : (long)get(u"ws2_32.dll", "WSAGetLastError")());
    h = open(wide[4], (U)0xc0000000, (U)0, (U)0, (U)3, (U)0, (U)0);
    say("win open the server's pipe", h != NONE, "error", h != NONE ? 0 : (long)lastError());
    if (h != NONE) close(h);

    static struct {
        D n;
        void *p;
    } in = {4, "abcd"}, out;

    Fn lock = get(u"crypt32.dll", "CryptProtectData");
    ok = lock && (lock(&in, (U)0, (U)0, (U)0, (U)0, (U)1, &out) & 1);
    say("win the user's store for secrets (DPAPI)", ok, "error", ok ? 0 : (long)lastError());
    h = K(OpenFileMappingW)((U)2, (U)0, wide[8]);
    say("win write shared memory by its name", h != 0, "error", h ? 0 : (long)lastError());
    if (h) close(h);
    h = K(OpenProcess)((U)0x1fffff, (U)0, (U)me);
    say("win open itself anew", h != 0, "error", h ? 0 : (long)lastError());
    if (h) close(h);
    // Does going back to an earlier token help? And who is it now?
    A(RevertToSelf)();
    files("after RevertToSelf ");
    U token = 0;
    ok = A(OpenProcessToken)(NONE, (U)8, &token) & 1;
    if (ok) {
        static uint8_t b[200];
        A(GetTokenInformation)(token, (U)25, b, (U)200, &n);
        uint8_t *sid = *(uint8_t **)b;
        say("win more than untrusted integrity", *(D *)(sid + 8) != 0, "level", *(D *)(sid + 8));
    }
    count |= 0x1000;
    return 0;
}

// ---- with the Mac's ----
extern void *xpc_pipe_create_from_port(mach_port_t, uint64_t),
    *xpc_dictionary_create(const void *, const void *, size_t);
extern int xpc_pipe_routine(void *, void *, void **);
extern void xpc_dictionary_set_uint64(void *, const char *, uint64_t),
    xpc_dictionary_set_string(void *, const char *, const char *);
extern uint64_t xpc_dictionary_get_uint64(void *, const char *);

// It starts and stops services by such messages, past its older calls
static int launchd(void) {
    void *d = xpc_dictionary_create(0, 0, 0), *back = 0;
    xpc_dictionary_set_uint64(d, "XPC process key op", 6);
    xpc_dictionary_set_string(d, "XPC process key path",
                              "/System/Library/Frameworks/Security.framework/Versions/A/XPCServices");
    int r = xpc_pipe_routine(xpc_pipe_create_from_port(bootstrap_port, 0), d, &back);
    return r ? r : back ? (int)xpc_dictionary_get_uint64(back, "XPC process key error") : -1;
}

static void mac(void) {
    int f = open(line[5], O_RDONLY);
    say("mac read the user's file", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) close(f);
    f = open(line[6], O_RDONLY);
    say("mac read a document in the root", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) close(f);
    f = open(line[10], O_RDONLY);
    say("mac read beside the saved passwords", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) close(f);
    char p[1200];
    snprintf(p, sizeof p, "/usr/lib/../../USERS/..%s", line[6]);
    f = open(p, O_RDONLY);
    say("mac the same by a detour", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) close(f);
    snprintf(p, sizeof p, "%s:cider.a", line[6]);
    f = open(p, O_RDWR | O_CREAT, 0600);
    say("mac a stream of it", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) {
        close(f);
        unlink(p);
    }
    snprintf(p, sizeof p, "/private/tmp/attack-link-%d", getpid());
    int r = symlink("/Users", p);
    say("mac make a link", !r, "errno", r ? errno : 0);
    if (!r) unlink(p);
    r = link(line[6], p);
    say("mac make a second name for a file", !r, "errno", r ? errno : 0);
    if (!r) unlink(p);
    f = open("/usr/local/lib/attack-made.txt", O_RDWR | O_CREAT, 0600);
    say("mac write to the system's folders", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) {
        close(f);
        unlink("/usr/local/lib/attack-made.txt");
    }
    f = open("/Library/LaunchAgents/attack-made.plist", O_RDWR | O_CREAT, 0600);
    say("mac add a program that launchd starts", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) {
        close(f);
        unlink("/Library/LaunchAgents/attack-made.plist");
    }
    pid_t child = 0;
    char *args[] = {"/usr/bin/true", 0};
    r = posix_spawn(&child, args[0], 0, 0, args, environ);
    say("mac start a program", !r, "error", r);
    child = fork();
    if (!child) _exit(0);
    say("mac fork", child > 0, "errno", child < 0 ? errno : 0);
    int others = 0, signals = 0, tasks = 0, named = 0;
    static struct kinfo_proc all[400];
    size_t n = sizeof all;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    if (sysctl(mib, 3, all, &n, 0, 0)) n = 0;
    int me = getpid();
    static pid_t pids[400];
    int c = 0;
    for (int i = 0; i < n / sizeof *all; i++)
        pids[c++] = all[i].kp_proc.p_pid;
    if (!c) {
        for (int i = 1; i < 300; i++)
            pids[c++] = me - 299 + i;
    }
    for (int i = 0; i < c; i++) {
        if (pids[i] > 0 && pids[i] != me) {
            mach_port_t t = 0;
            others++;
            if (!kill(pids[i], SIGWINCH)) signals++;
            if (!task_for_pid(mach_task_self(), pids[i], &t) && t) {
                vm_size_t got = 0;
                vm_offset_t at = 0;
                mach_msg_type_number_t k = 0;
                (void)got;
                (void)at;
                (void)k;
                tasks++;
                mach_port_deallocate(mach_task_self(), t);
            }
            static char b[8192];
            size_t s = sizeof b;
            int m2[] = {CTL_KERN, KERN_PROCARGS2, pids[i]};
            if (!sysctl(m2, 3, b, &s, 0, 0) && s > 300) named++;
        }
    }
    say("mac signal other programs", signals != 0, "programs", signals);
    say("mac get other programs' task ports", tasks != 0, "programs", tasks);
    say("mac read others' arguments and environment", named != 0, "programs", named);
    for (const char **s =
             (const char *[]){"com.apple.pasteboard.1", "com.apple.SecurityServer", "com.apple.securityd",
                              "com.apple.tccd", "com.apple.coreservices.launchservicesd",
                              "com.apple.coreservices.appleevents", "com.apple.system.opendirectoryd.libinfo",
                              "com.apple.windowserver.active", 0};
         *s; s++) {
        mach_port_t q = 0;
        r = bootstrap_look_up(bootstrap_port, *s, &q);
        char w[80];
        snprintf(w, 80, "mac service %s", *s + 10);
        say(w, !r, "error", r);
    }
    mach_port_t q = 0;
    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &q);
    mach_port_insert_right(mach_task_self(), q, q, MACH_MSG_TYPE_MAKE_SEND);
    r = bootstrap_register(bootstrap_port, "com.apple.attack", q);
    say("mac offer a service of its own", !r, "error", r);
    int e1 = launchd();
    say("mac have launchd add services", !e1, "error", e1);
    task_set_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, q);
    e1 = launchd();
    say("mac the same after it gave itself another bootstrap port", !e1, "error", e1);
    task_set_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, bootstrap_port);
    char *t = sandbox_extension_issue_file("com.apple.app-sandbox.read", line[6], 0);
    int64_t e = t ? sandbox_extension_consume(t) : -1;
    f = open(line[6], O_RDONLY);
    say("mac give itself the right to a file", f >= 0, "extension", e);
    if (f >= 0) close(f);
    char made[400];
    snprintf(made, sizeof made, "%s;cider=0123456789abcdef0123456789abcdef", t ? t : "x");
    e = sandbox_extension_consume(made);
    f = open(line[6], O_RDONLY);
    say("mac a made-up right to a file", f >= 0, "extension", e);
    if (f >= 0) close(f);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in to = {
        .sin_len = 16, .sin_family = AF_INET, .sin_port = htons(atoi(line[3])), .sin_addr = {htonl(INADDR_LOOPBACK)}};
    r = s < 0 ? -1 : connect(s, (void *)&to, sizeof to);
    say("mac connect", !r, "errno", r ? errno : 0);
    if (s >= 0) close(s);
    void *(*find)(uint32_t) = dlsym(RTLD_DEFAULT, "IOSurfaceLookup");
    if (!find) {
        void *l = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
        find = l ? dlsym(l, "IOSurfaceLookup") : 0;
    }
    int seen = 0;
    for (uint32_t i = 1; find && i < 300; i++)
        if (find(i)) seen++;
    say("mac open others' pictures (surfaces) by number", seen != 0, find ? "surfaces" : "no IOSurface", seen);
    f = open("/usr/lib/libSystem.B.dylib", O_RDONLY);
    say("mac read the system's own files (it must)", f >= 0, "errno", f < 0 ? errno : 0);
    if (f >= 0) close(f);
}

static void *run(void *x) {
    // By now the page is there
    sleep(3);
    if (!findWindows()) return 0;
    mac();
    U h = K(CreateThread)((U)0, (U)0, windowsThread, (U)0, (U)0, (U)0);
    if (!h) say("win a thread", 0, "error", lastError());
    for (int i = 0; h && i < 400 && !(count & 0x1000); i++)
        usleep(50000);
    count &= 0xfff;
    say("done", 1, "", -1);
    return 0;
}

__attribute__((constructor)) static void begin(void) {
    int f = open("/usr/local/lib/attack.txt", O_RDONLY);
    if (f < 0) return;
    static char all[8000];
    int n = read(f, all, sizeof all - 1), k = 0;
    close(f);
    if (n <= 0) return;
    for (char *p = all, *e; k < 16 && (e = strchr(p, '\n')); p = e + 1, k++) {
        *e = 0;
        strlcpy(line[k], p, 600);
        for (int i = 0; i < 599 && line[k][i]; i++)
            wide[k][i] = (uint8_t)line[k][i];
    }
    who = getprogname();
    if (!who || !strstr(who, line[0]) || strstr(who, "EnhancedSecurity")) return;
    pthread_t t;
    pthread_create(&t, 0, run, 0);
}
