// pthreads, dispatch, signals.
#include <dispatch/dispatch.h>
#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <unistd.h>
static int bad;
#define CHECK(x)                                        \
    do {                                                \
        if (!(x)) {                                     \
            bad++;                                      \
            printf("FAIL line %d: %s\n", __LINE__, #x); \
        }                                               \
    } while (0)
static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t c = PTHREAD_COND_INITIALIZER;
static pthread_rwlock_t rw = PTHREAD_RWLOCK_INITIALIZER;
static long count;
static int turn;
static pthread_key_t key;
static __thread int tls = 5;
static atomic_int destroyed, caught;

static void gone(void *p) { destroyed++; }

static void *add(void *a) {
    tls += (int)(long)a;
    pthread_setspecific(key, a);
    for (int i = 0; i < 100000; i++) {
        pthread_mutex_lock(&m);
        count++;
        pthread_mutex_unlock(&m);
    }
    return (void *)(long)tls;
}

static void *pong(void *a) {
    for (int i = 0; i < 2000; i++) {
        pthread_mutex_lock(&m);
        while (turn != 1)
            pthread_cond_wait(&c, &m);
        turn = 0;
        pthread_cond_broadcast(&c);
        pthread_mutex_unlock(&m);
    }
    return 0;
}

static void *rwuser(void *a) {
    for (int i = 0; i < 20000; i++) {
        if (i % 8) {
            pthread_rwlock_rdlock(&rw);
            pthread_rwlock_unlock(&rw);
        } else {
            pthread_rwlock_wrlock(&rw);
            count++;
            pthread_rwlock_unlock(&rw);
        }
    }
    return 0;
}

static void on_usr(int s) { caught++; }

static void *sleeper(void *a) { return (void *)(long)(usleep(3000000) == -1 && errno == EINTR); }

static sigjmp_buf jump;
static char *volatile read_only;

static void on_segv(int s, siginfo_t *i, void *u) {
    if (i->si_addr == read_only) caught++;
    siglongjmp(jump, 1);
}

// Holds a value in every AVX register while signals keep arriving, whose handler wipes them all.
static atomic_int stop, wiped;

static void wipe(int s) {
    __asm__ volatile("vzeroall" ::: "xmm0");
    wiped++;
}

static void *holder(void *a) {
    unsigned char want[32] __attribute__((aligned(32))), out[16][32] __attribute__((aligned(32)));
    for (int i = 0; i < 32; i++)
        want[i] = i * 7 + 1;
    long wrong = 0;
#define R(n) "vmovdqa (%1), %%ymm" #n "\n"
#define W(n) "vmovdqa %%ymm" #n ", " #n "*32(%2)\n"
    while (!stop) {
        long n = 20000;
        __asm__ volatile(R(0) R(1) R(2) R(3) R(4) R(5) R(6) R(7) R(8) R(9) R(10) R(11) R(12) R(13) R(14)
                             R(15) "1: dec %0\n jnz 1b\n" W(0) W(1) W(2) W(3) W(4) W(5) W(6) W(7) W(8) W(9) W(10) W(11)
                                 W(12) W(13) W(14) W(15)
                         : "+r"(n)
                         : "r"(want), "r"(out)
                         : "memory", "cc", "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7", "xmm8",
                           "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15");
        for (int i = 0; i < 512; i++)
            wrong += out[i / 32][i % 32] != want[i % 32];
    }
    return (void *)wrong;
}

// Asks the kernel things while signals keep arriving: a handler must never run between a request and its answer.
// (One kind of signal for each thread: Darling lets two kinds interrupt each other without end, on Linux too.)
extern unsigned host_self_trap(void);

static void *asker(void *a) {
    long wrong = 0;
    unsigned host = host_self_trap();
    while (!stop)
        wrong += host_self_trap() != host;
    return (void *)wrong;
}

// Keeps values in the 128 bytes below rsp, as functions that call nobody do, while a page is touched for the first
// time; how many of them are gone.
int below(char *page);
__asm__(".globl _below\n_below: movq $-1, %rax\n .set i, 1\n .rept 16\n movq %rax, -8*i(%rsp)\n .set i, i+1\n .endr\n "
        "movb $1, (%rdi)\n xorl %eax, %eax\n .set i, 1\n .rept 16\n cmpq $-1, -8*i(%rsp)\n setne %cl\n movzbl %cl, "
        "%ecx\n addl %ecx, %eax\n .set i, i+1\n .endr\n ret\n");

int main(void) {
    setvbuf(stdout, 0, _IONBF, 0);
    pthread_t t[8];
    pthread_key_create(&key, gone);
    for (long i = 0; i < 8; i++)
        CHECK(pthread_create(&t[i], 0, add, (void *)(i + 1)) == 0);
    for (long i = 0; i < 8; i++) {
        void *r;
        CHECK(pthread_join(t[i], &r) == 0);
        CHECK((long)r == 6 + i);
    }
    CHECK(count == 800000);
    CHECK(tls == 5);
    CHECK(destroyed == 8);
    printf("mutex ok\n");
    pthread_create(&t[0], 0, pong, 0);
    for (int i = 0; i < 2000; i++) {
        pthread_mutex_lock(&m);
        turn = 1;
        pthread_cond_broadcast(&c);
        while (turn != 0)
            pthread_cond_wait(&c, &m);
        pthread_mutex_unlock(&m);
    }
    pthread_join(t[0], 0);
    printf("cond ok\n");
    struct timeval now;
    gettimeofday(&now, 0);
    struct timespec ts = {now.tv_sec, now.tv_usec * 1000 + 50000000};
    if (ts.tv_nsec >= 1000000000) {
        ts.tv_sec++;
        ts.tv_nsec -= 1000000000;
    }
    pthread_mutex_lock(&m);
    CHECK(pthread_cond_timedwait(&c, &m, &ts) == ETIMEDOUT);
    pthread_mutex_unlock(&m);
    count = 0;
    for (int i = 0; i < 4; i++)
        pthread_create(&t[i], 0, rwuser, 0);
    for (int i = 0; i < 4; i++)
        pthread_join(t[i], 0);
    CHECK(count == 10000);
    printf("rwlock ok\n");
    struct sigaction sa = {.sa_handler = on_usr};
    sigaction(SIGUSR1, &sa, 0);
    raise(SIGUSR1);
    CHECK(caught == 1);
    pthread_create(&t[0], 0, sleeper, 0);
    usleep(200000);
    pthread_kill(t[0], SIGUSR1);
    void *r;
    pthread_join(t[0], &r);
    CHECK(r);
    CHECK(caught == 2);
    struct sigaction sv = {.sa_sigaction = on_segv, .sa_flags = SA_SIGINFO};
    sigaction(SIGSEGV, &sv, 0);
    sigaction(SIGBUS, &sv, 0);
    read_only = mmap(0, 4096, PROT_READ, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (!sigsetjmp(jump, 1)) {
        *read_only = 1;
        CHECK(0);
    }
    CHECK(caught == 3);
    printf("signals ok\n");
    char *fresh = mmap(0, 64 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    int lost = 0;
    for (int i = 0; i < 64; i++) {
        raise(SIGUSR1);
        lost += below(fresh + (i << 20));
    }
    CHECK(lost == 0);
    printf("below the stack pointer: %d lost\n", lost);
    signal(SIGUSR2, wipe);
    pthread_create(&t[0], 0, holder, 0);
    for (int i = 0; i < 3000; i++) {
        pthread_kill(t[0], SIGUSR2);
        usleep(20);
    }
    stop = 1;
    pthread_join(t[0], &r);
    printf("registers after %d signals: %ld wrong\n", (int)wiped, (long)r);
    CHECK(!r && wiped > 100);
    stop = 0;
    for (int i = 0; i < 4; i++)
        pthread_create(&t[i], 0, asker, 0);
    for (int i = 0; i < 20000; i++)
        pthread_kill(t[i % 4], i % 2 ? SIGUSR1 : SIGUSR2);
    stop = 1;
    for (int i = 0; i < 4; i++) {
        pthread_join(t[i], &r);
        CHECK(!r);
    }
    printf("requests ok\n");
    __block atomic_int done = 0;
    dispatch_apply(1000, dispatch_get_global_queue(0, 0), ^(size_t i) { done++; });
    CHECK(done == 1000);
    printf("dispatch_apply ok\n");
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    dispatch_queue_t q = dispatch_queue_create("q", 0);
    __block int order = 0;
    for (int i = 0; i < 100; i++) {
        dispatch_async(q, ^{
            if (order == i) order++;
            if (i == 99) dispatch_semaphore_signal(s);
        });
    }
    CHECK(dispatch_semaphore_wait(s, dispatch_time(0, 5000000000ll)) == 0);
    CHECK(order == 100);
    printf("dispatch_async ok\n");
    dispatch_after(dispatch_time(0, 100000000), q, ^{ dispatch_semaphore_signal(s); });
    CHECK(dispatch_semaphore_wait(s, dispatch_time(0, 5000000000ll)) == 0);
    printf("dispatch_after ok\n");
    printf(bad ? "threads: %d failed\n" : "threads: ok\n", bad);
    return bad != 0;
}
