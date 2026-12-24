// Two and more processes: posix_spawn with everything it can prepare, exec, wait, signals, descriptors, named Unix
// sockets, and between two programs: ports, out-of-line memory and shared memory. The program starts itself.
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <servers/bootstrap.h>
#include <semaphore.h>
#include <spawn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
extern int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t *, const char *);
extern int posix_spawnattr_setspecialport_np(posix_spawnattr_t *, mach_port_t, int);
extern char **environ;
static int bad;
#define CHECK(x)                                                          \
    do {                                                                  \
        if (!(x)) {                                                       \
            bad++;                                                        \
            printf("FAIL line %d: %s (errno %d)\n", __LINE__, #x, errno); \
        }                                                                 \
    } while (0)
#define OK(x)                                                                              \
    do {                                                                                   \
        kern_return_t k = (x);                                                             \
        if (k) {                                                                           \
            bad++;                                                                         \
            printf("FAIL line %d: %s = %x (%s)\n", __LINE__, #x, k, mach_error_string(k)); \
        }                                                                                  \
    } while (0)

typedef struct {
    mach_msg_header_t h;
    mach_msg_body_t b;
    mach_msg_port_descriptor_t port, memory;
    mach_msg_ool_descriptor_t text;
    int pid;
    mach_msg_trailer_t t;
    char room[64];
} Msg;

// Several of these tests may run at once
static char *me;
static char name[64], *sock = 0;

static char *at(char *s) {
    char *r;
    asprintf(&r, "%s%s", name, s);
    return r;
}

static struct sockaddr_un addr(void) {
    struct sockaddr_un a = {sizeof a, AF_UNIX};
    strcpy(a.sun_path, sock);
    return a;
}

static pid_t start(posix_spawn_file_actions_t *f, posix_spawnattr_t *at, char *role, char *arg) {
    char *v[] = {me, role, arg, 0};
    pid_t p = -1;
    int e = posix_spawn(&p, me, f, at, v, environ);
    if (e) {
        printf("spawn: %s\n", strerror(e));
        bad++;
    }
    return p;
}

static int end(pid_t p) {
    int s = -1;
    pid_t r = waitpid(p, &s, 0);
    if (r != p) {
        printf("waitpid(%d) = %d errno %d\n", p, r, errno);
        bad++;
    }
    return s;
}

static int pass_fd(int s, int fd) {
    char c = 'x', b[CMSG_SPACE(4)] = {};
    struct iovec i = {&c, 1};
    struct msghdr m = {0, 0, &i, 1, b, sizeof b};
    struct cmsghdr *h = CMSG_FIRSTHDR(&m);
    h->cmsg_len = CMSG_LEN(4);
    h->cmsg_level = SOL_SOCKET;
    h->cmsg_type = SCM_RIGHTS;
    memcpy(CMSG_DATA(h), &fd, 4);
    return sendmsg(s, &m, 0) == 1;
}

static int take_fd(int s) {
    char c, b[CMSG_SPACE(4)] = {};
    struct iovec i = {&c, 1};
    struct msghdr m = {0, 0, &i, 1, b, sizeof b};
    if (recvmsg(s, &m, 0) != 1) return -1;
    int fd = -1;
    struct cmsghdr *h = CMSG_FIRSTHDR(&m);
    if (h) memcpy(&fd, CMSG_DATA(h), 4);
    return fd;
}

static int child(char *role, char *arg) {
    if (!strcmp(role, "print")) {
        char d[1024], in[64] = {};
        read(0, in, 63);
        printf("%s|%s|%s|%s|%d\n", arg, getenv("SPAWN_TEST"), getcwd(d, 1024), in, getppid() == atoi(getenv("PARENT")));
        fflush(stdout);
        return 42;
    }
    if (!strcmp(role, "fds")) {
        int n = 0;
        for (int i = 0; i < 64; i++)
            if (fcntl(i, F_GETFD) >= 0) n |= 1 << i;
        return n;
    }
    if (!strcmp(role, "sleep")) {
        for (;;)
            pause();
    }
    if (!strcmp(role, "exit")) return atoi(arg);
    if (!strcmp(role, "exec")) {
        char *v[] = {me, "exit", arg, 0};
        execv(me, v);
        return 1;
    }
    if (!strcmp(role, "setexec")) {
        posix_spawnattr_t at_;
        posix_spawnattr_init(&at_);
        posix_spawnattr_setflags(&at_, POSIX_SPAWN_SETEXEC);
        char *v[] = {me, "exit", arg, 0};
        pid_t p;
        return posix_spawn(&p, me, 0, &at_, v, environ);
    }
    // Our bootstrap port is a port of the parent: say hello, with a port, text and shared memory
    if (!strcmp(role, "ports")) {
        mach_port_t mine, entry;
        mach_vm_address_t a = 0;
        memory_object_size_t size = 1 << 20;
        OK(mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &mine));
        OK(mach_vm_allocate(mach_task_self(), &a, size, VM_FLAGS_ANYWHERE));
        strcpy((char *)a, "from the child");
        OK(mach_make_memory_entry_64(mach_task_self(), &size, a,
                                     VM_PROT_READ | VM_PROT_WRITE | 0x400000 /* MAP_MEM_VM_SHARE */, &entry, 0));
        char *text = malloc(100000);
        memset(text, 'q', 100000);
        Msg m = {{MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0), offsetof(Msg, t), bootstrap_port,
                  0, 0, 7},
                 {3},
                 {mine, 0, 0, MACH_MSG_TYPE_MAKE_SEND, MACH_MSG_PORT_DESCRIPTOR},
                 {entry, 0, 0, MACH_MSG_TYPE_COPY_SEND, MACH_MSG_PORT_DESCRIPTOR},
                 {text},
                 getpid()};
        m.text.size = 100000;
        m.text.copy = MACH_MSG_VIRTUAL_COPY;
        m.text.type = MACH_MSG_OOL_DESCRIPTOR;
        OK(mach_msg(&m.h, MACH_SEND_MSG, offsetof(Msg, t), 0, 0, 0, 0));
        Msg r = {};
        OK(mach_msg(&r.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof r, mine, 10000, 0));
        CHECK(!strcmp((char *)a + 4096, "from the parent"));
        return bad;
    }
    if (!strcmp(role, "socket")) {
        struct sockaddr_un a = addr();
        int s = socket(AF_UNIX, SOCK_STREAM, 0);
        CHECK(!connect(s, (void *)&a, sizeof a));
        int f = take_fd(s);
        CHECK(f >= 0);
        CHECK(write(f, "through a passed pipe", 21) == 21);
        close(f);
        char b[64];
        CHECK(read(s, b, 64) == 3);
        CHECK(write(s, "bye", 3) == 3);
        return bad;
    }
    if (!strcmp(role, "shm")) {
        int f = shm_open(strrchr(name, '/'), O_RDWR, 0);
        CHECK(f >= 0);
        int *p = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
        CHECK(p != MAP_FAILED);
        CHECK(p[0] == 11);
        p[1] = 22;
        sem_t *q = sem_open(strrchr(name, '/'), 0);
        CHECK(q != SEM_FAILED);
        CHECK(!sem_post(q));
        return bad;
    }
    return 99;
}

static volatile int chld, reaped;

static void on_chld(int s) { chld++; }

static void reap(int s) {
    int e = errno;
    while (waitpid(-1, 0, WNOHANG) > 0)
        reaped++;
    errno = e;
}

int main(int argc, char **argv) {
    setvbuf(stdout, 0, _IONBF, 0);
    me = argv[0];
    if (argc == 1) {
        char num[40];
        sprintf(num, "%d-%llx", getpid(), mach_absolute_time());
        setenv("SPAWN_NAME", num, 1);
    }
    sprintf(name, "/private/tmp/spawn-%s", getenv("SPAWN_NAME"));
    sock = at(".sock");
    if (argc > 1) return child(argv[1], argv[2]);
    int s, p[2];
    char b[4096];
    struct stat st;
    char num[16];
    sprintf(num, "%d", getpid());
    setenv("PARENT", num, 1);
    setenv("SPAWN_TEST", "yes", 1);
    // descriptors, folder, environment
    int in = open(at(".txt"), O_RDWR | O_CREAT | O_TRUNC, 0644);
    write(in, "input", 5);
    close(in);
    mkdir(at(""), 0755);
    pipe(p);
    posix_spawn_file_actions_t f;
    posix_spawn_file_actions_init(&f);
    posix_spawn_file_actions_adddup2(&f, p[1], 1);
    posix_spawn_file_actions_addclose(&f, p[0]);
    posix_spawn_file_actions_addopen(&f, 0, at(".txt"), O_RDONLY, 0);
    posix_spawn_file_actions_addchdir_np(&f, at(""));
    pid_t c = start(&f, 0, "print", "hello");
    close(p[1]);
    int n = 0, r;
    while ((r = read(p[0], b + n, sizeof b - n - 1)) > 0)
        n += r;
    b[n] = 0;
    char want[200];
    sprintf(want, "hello|yes|%s|input|1\n", name);
    CHECK(!strcmp(b, want));
    if (bad) printf("got: %s\n", b);
    s = end(c);
    CHECK(WIFEXITED(s) && WEXITSTATUS(s) == 42);
    close(p[0]);
    posix_spawnattr_t at_;
    posix_spawnattr_init(&at_);
    posix_spawnattr_setflags(&at_, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_init(&f);
    posix_spawn_file_actions_adddup2(&f, 1, 5);
    s = end(start(&f, &at_, "fds", ""));
    CHECK(WEXITSTATUS(s) == 1 << 5);
    {
        pid_t x = -1;
        char *v[] = {"nothing", 0};
        CHECK(posix_spawn(&x, "/no/such/program", 0, 0, v, environ) == ENOENT);
        CHECK(waitpid(-1, 0, 0) == -1 && errno == ECHILD);
    }
    // wait, signals, kqueue
    signal(SIGCHLD, on_chld);
    s = end(start(0, 0, "exit", "3"));
    CHECK(WEXITSTATUS(s) == 3);
    for (int i = 0; i < 100 && !chld; i++)
        usleep(1000);
    CHECK(chld == 1);
    // a handler that collects the children finds each of them
    signal(SIGCHLD, reap);
    for (int i = 0; i < 10; i++)
        start(0, 0, "exit", "3");
    for (int i = 0; i < 5000 && reaped < 10; i++)
        usleep(1000);
    CHECK(reaped == 10);
    signal(SIGCHLD, SIG_DFL);
    c = start(0, 0, "sleep", "");
    CHECK(waitpid(c, &s, WNOHANG) == 0);
    int kq = kqueue();
    struct kevent e, o = {};
    EV_SET(&e, c, EVFILT_PROC, EV_ADD, NOTE_EXIT | NOTE_EXITSTATUS, 0, 0);
    CHECK(!kevent(kq, &e, 1, 0, 0, 0));
    usleep(20000);
    CHECK(!kill(c, SIGTERM));
    struct timespec ten = {10};
    CHECK(kevent(kq, 0, 0, &o, 1, &ten) == 1);
    CHECK(o.ident == c && o.fflags & NOTE_EXIT);
    s = end(c);
    CHECK(WIFSIGNALED(s) && WTERMSIG(s) == SIGTERM);
    CHECK(kill(c, 0) == -1 && errno == ESRCH);
    c = start(0, 0, "sleep", "");
    CHECK(!kill(c, SIGKILL));
    s = end(c);
    CHECK(WIFSIGNALED(s) && WTERMSIG(s) == SIGKILL);
    s = end(start(0, 0, "exec", "5"));
    CHECK(WEXITSTATUS(s) == 5);
    s = end(start(0, 0, "setexec", "6"));
    CHECK(WEXITSTATUS(s) == 6);
    // ports and memory
    mach_port_t port;
    OK(mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port));
    OK(mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND));
    posix_spawnattr_init(&at_);
    posix_spawnattr_setspecialport_np(&at_, port, TASK_BOOTSTRAP_PORT);
    c = start(0, &at_, "ports", "");
    Msg m = {};
    OK(mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, port, 10000, 0));
    CHECK(m.pid == c && m.text.size == 100000 && ((char *)m.text.address)[99999] == 'q');
    if (bad) {
        printf("got pid %d (%d), %d bytes at %p, ports %x %x\n", m.pid, c, m.text.size, m.text.address, m.port.name,
               m.memory.name);
    }
    mach_vm_address_t a = 0;
    OK(mach_vm_map(mach_task_self(), &a, 1 << 20, 0, VM_FLAGS_ANYWHERE, m.memory.name, 0, FALSE,
                   VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE));
    if (a) {
        CHECK(!strcmp((char *)a, "from the child"));
        strcpy((char *)a + 4096, "from the parent");
    }
    mach_port_t old;
    OK(mach_port_request_notification(mach_task_self(), m.port.name, MACH_NOTIFY_DEAD_NAME, 0, port,
                                      MACH_MSG_TYPE_MAKE_SEND_ONCE, &old));
    mach_msg_header_t h = {MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0), sizeof h, m.port.name, 0, 0, 8};
    OK(mach_msg(&h, MACH_SEND_MSG, sizeof h, 0, 0, 0, 0));
    // The child's port died with it
    s = end(c);
    CHECK(s == 0);
    OK(mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, port, 10000, 0));
    CHECK(m.h.msgh_id == MACH_NOTIFY_DEAD_NAME);
    // a Unix socket with a name, and a descriptor through it
    unlink(sock);
    struct sockaddr_un sa = addr();
    int l = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(!bind(l, (void *)&sa, sizeof sa));
    CHECK(!stat(sock, &st) && S_ISSOCK(st.st_mode));
    CHECK(!listen(l, 5));
    c = start(0, 0, "socket", "");
    int q = accept(l, 0, 0);
    CHECK(q >= 0);
    pipe(p);
    CHECK(pass_fd(q, p[1]));
    close(p[1]);
    n = 0;
    while ((r = read(p[0], b + n, 64)) > 0)
        n += r;
    CHECK(n == 21 && !memcmp(b, "through a passed pipe", 21));
    CHECK(write(q, "ack", 3) == 3);
    CHECK(read(q, b, 64) == 3 && !memcmp(b, "bye", 3));
    CHECK(read(q, b, 64) == 0);
    s = end(c);
    CHECK(s == 0);
    CHECK(!unlink(sock));
    q = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(connect(q, (void *)&sa, sizeof sa) == -1 && errno == ENOENT);
    // POSIX shared memory
    shm_unlink(strrchr(name, '/'));
    int shm = shm_open(strrchr(name, '/'), O_RDWR | O_CREAT, 0600);
    CHECK(shm >= 0 && !ftruncate(shm, 4096));
    int *v = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, shm, 0);
    CHECK(v != MAP_FAILED);
    if (v != MAP_FAILED) {
        v[0] = 11;
        sem_unlink(strrchr(name, '/'));
        sem_t *q = sem_open(strrchr(name, '/'), O_CREAT | O_EXCL, 0600, 0);
        CHECK(q != SEM_FAILED);
        CHECK(sem_trywait(q) == -1 && errno == EAGAIN);
        c = start(0, 0, "shm", "");
        CHECK(!sem_wait(q));
        CHECK(!sem_unlink(strrchr(name, '/')));
        CHECK(sem_open(strrchr(name, '/'), 0) == SEM_FAILED && errno == ENOENT);
        s = end(c);
        CHECK(s == 0 && v[1] == 22);
    }
    shm_unlink(strrchr(name, '/'));
    // a script
    int sc = open(at(".sh"), O_RDWR | O_CREAT | O_TRUNC, 0755);
    dprintf(sc, "#!%s exit\n", me);
    close(sc);
    {
        char *a[] = {"x", 0};
        pid_t x;
        CHECK(!posix_spawn(&x, at(".sh"), 0, 0, a, environ));
        s = end(x);
        CHECK(WEXITSTATUS(s) == 0);
    }
    for (int i = 0; i < 20; i++) {
        s = end(start(0, 0, "exit", "9"));
        CHECK(WEXITSTATUS(s) == 9);
    }
    unlink(at(".txt"));
    unlink(at(".sh"));
    rmdir(name);
    printf("spawn: %s\n", bad ? "FAILED" : "ok");
    return bad != 0;
}
