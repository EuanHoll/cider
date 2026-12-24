// fork(): the copy has the memory, descriptors, handlers and working folder, and then a life of its own.
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
static int bad;
static volatile int caught, stop;
#define CHECK(x)                                                          \
    do {                                                                  \
        if (!(x)) {                                                       \
            bad++;                                                        \
            printf("FAIL line %d: %s (errno %d)\n", __LINE__, #x, errno); \
        }                                                                 \
    } while (0)

static void on(int s) { caught = s; }

static void *thread(void *a) {
    *(int *)a = 5;
    return a;
}

static void *busy(void *a) {
    while (!stop) {
        free(malloc(rand() % 5000));
        getppid();
    }
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, 0, _IONBF, 0);
    if (argc > 1) return atoi(argv[1]);
    int s, p[2], sp[2];
    char b[100];
    CHECK(!pipe(p));
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, sp));
    int *shared = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0),
        *mine = mmap(0, 100 << 20, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    mine[1000] = 1;
    char *heap = strdup("heap");
    int f = open(argv[0], O_RDONLY);
    char *file = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE, f, 0);
    file[0] = 'x';
    signal(SIGUSR1, on);
    pid_t me = getpid(), c = fork();
    if (!c) {
        close(p[0]);
        close(sp[0]);
        CHECK(getpid() != me && getppid() == me);
        CHECK(mine[1000] == 1 && !strcmp(heap, "heap") && file[0] == 'x' && file[1] == (char)0xfa);
        mine[1000] = 2;
        strcpy(heap, "copy");
        shared[0] = 7;
        // The parent lets us go on
        mine[20 << 20] = 3;
        CHECK(read(sp[1], b, 100) == 2);
        pthread_t t;
        int v = 0;
        CHECK(!pthread_create(&t, 0, thread, &v));
        pthread_join(t, 0);
        CHECK(v == 5);
        CHECK(!raise(SIGUSR1) && caught == SIGUSR1);
        CHECK(lseek(f, 0, SEEK_CUR) == 0 && read(f, b, 4) == 4);
        mach_port_t port;
        CHECK(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port));
        usleep(1000);
        CHECK(malloc_zone_check(0));
        pid_t g = fork();
        if (!g) _exit(4);
        CHECK(waitpid(g, &s, 0) == g && WEXITSTATUS(s) == 4);
        write(p[1], "done", 4);
        _exit(bad ? 1 : 33);
    }
    CHECK(c > 0);
    close(p[1]);
    close(sp[1]);
    CHECK(write(sp[0], "go", 2) == 2);
    CHECK(read(p[0], b, 100) == 4);
    CHECK(read(p[0], b, 100) == 0);
    CHECK(waitpid(c, &s, 0) == c && WIFEXITED(s) && WEXITSTATUS(s) == 33);
    CHECK(mine[1000] == 1 && !strcmp(heap, "heap") && shared[0] == 7);
    CHECK(lseek(f, 0, SEEK_CUR) == 4);
    c = fork();
    if (!c) {
        char *v[] = {argv[0], "12", 0};
        execv(argv[0], v);
        _exit(1);
    }
    CHECK(waitpid(c, &s, 0) == c && WEXITSTATUS(s) == 12);
    c = vfork();
    if (!c) _exit(13);
    CHECK(waitpid(c, &s, 0) == c && WEXITSTATUS(s) == 13);
    pthread_t t[3];
    for (int i = 0; i < 3; i++)
        pthread_create(&t[i], 0, busy, 0);
    for (int i = 0; i < 20; i++) {
        c = fork();
        if (!c) {
            free(malloc(100000));
            _exit(malloc_zone_check(0) ? i : 99);
        }
        CHECK(waitpid(c, &s, 0) == c && WIFEXITED(s) && WEXITSTATUS(s) == i);
    }
    stop = 1;
    for (int i = 0; i < 3; i++)
        pthread_join(t[i], 0);
    // Needs /bin/sh
    FILE *o = popen("echo $((6*7))", "r");
    CHECK(o);
    if (o) {
        CHECK(fgets(b, 100, o) && !strcmp(b, "42\n"));
        CHECK(pclose(o) == 0);
    }
    printf("fork: %s\n", bad ? "FAILED" : "ok");
    return bad != 0;
}
