// Finds what keeps large memory: insert it as well (native/scripts/build-tests.sh ../tools/big.c makes
// /usr/local/lib/libbig.dylib in DPREFIX; DYLD_INSERT_LIBRARIES=...:that) and set BIG=smallest size in KB. Every 15 s
// it prints, by where they were made, how many such blocks exist; [big] in the log.
#include <execinfo.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#define N 4096
#define DEPTH 26

static struct {
    void *p;
    size_t n;
    void *at[DEPTH];
    int depth;
} made[N];

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static size_t least = (size_t)-1;
static pthread_key_t key;
#define inside (pthread_getspecific(key) != 0) // not __thread: that calls malloc()
#define enter(x) pthread_setspecific(key, (void *)(long)(x))

static void *note(void *p, size_t n) {
    if (least == (size_t)-1 || n < least || !p || inside) return p;
    enter(1);
    void *at[DEPTH];
    int d = backtrace(at, DEPTH);
    pthread_mutex_lock(&lock);
    for (int i = 0; i < N; i++) {
        if (!made[i].p) {
            made[i].p = p;
            made[i].n = n;
            made[i].depth = d;
            memcpy(made[i].at, at, sizeof at);
            break;
        }
    }
    pthread_mutex_unlock(&lock);
    enter(0);
    return p;
}

static void gone(void *p) {
    if (least == (size_t)-1 || inside || !p || (size_t)p & 0xfff) return; // large ones begin at a page
    pthread_mutex_lock(&lock);
    for (int i = 0; i < N; i++) {
        if (made[i].p == p) {
            made[i].p = 0;
            break;
        }
    }
    pthread_mutex_unlock(&lock);
}

static void *my_malloc(size_t n) { return note(malloc(n), n); }

static void *my_calloc(size_t a, size_t b) { return note(calloc(a, b), a * b); }

static void *my_valloc(size_t n) { return note(valloc(n), n); }

static int my_memalign(void **p, size_t a, size_t n) {
    int r = posix_memalign(p, a, n);
    if (!r) note(*p, n);
    return r;
}

static void *my_realloc(void *p, size_t n) {
    gone(p);
    return note(realloc(p, n), n);
}

static void my_free(void *p) {
    gone(p);
    free(p);
}

static void *my_mmap(void *a, size_t n, int prot, int flags, int fd, off_t o) {
    void *p = mmap(a, n, prot, flags, fd, o);
    return p == MAP_FAILED || fd >= 0 ? p : note(p, n);
}

static int my_munmap(void *p, size_t n) {
    gone(p);
    return munmap(p, n);
}

#define INTERPOSE(mine, theirs)           \
    __attribute__((used)) static struct { \
        const void *a, *b;                \
    } i_##theirs __attribute__((section("__DATA,__interpose"))) = {(const void *)mine, (const void *)theirs}
INTERPOSE(my_malloc, malloc);
INTERPOSE(my_calloc, calloc);
INTERPOSE(my_valloc, valloc);
INTERPOSE(my_memalign, posix_memalign);
INTERPOSE(my_realloc, realloc);
INTERPOSE(my_free, free);
INTERPOSE(my_mmap, mmap);
INTERPOSE(my_munmap, munmap);

static void *tell(void *_) {
    enter(1);
    static char seen[N];
    for (int round = 1;; round++) {
        sleep(15);
        memset(seen, 0, N);
        pthread_mutex_lock(&lock);
        size_t all = 0;
        int count = 0;
        for (int i = 0; i < N; i++)
            if (made[i].p) {
                all += made[i].n;
                count++;
            }
        fprintf(stderr, "[big] %d s: %d blocks, %zu MB\n", round * 15, count, all >> 20);
        for (int i = 0; i < N; i++) {
            if (!made[i].p || seen[i]) continue;
            int k = 0;
            size_t sum = 0;
            for (int j = i; j < N; j++) {
                if (made[j].p && !seen[j] && made[j].depth == made[i].depth &&
                    !memcmp(made[j].at + 1, made[i].at + 1,
                            sizeof(void *) * (made[i].depth > 9 ? 8 : made[i].depth - 1))) {
                    seen[j] = 1;
                    k++;
                    sum += made[j].n;
                }
            }
            if (k < 4) continue;
            fprintf(stderr, "[big]   %d blocks, %zu MB, made at\n", k, sum >> 20);
            char **s = backtrace_symbols(made[i].at, made[i].depth);
            for (int f = 1; s && f < made[i].depth; f++)
                fprintf(stderr, "[big]     %s\n", s[f]);
            free(s);
        }
        pthread_mutex_unlock(&lock);
    }
}

__attribute__((constructor)) static void begin(void) {
    const char *e = getenv("BIG");
    if (!e) return;
    void *at[2];
    backtrace(at, 2);
    pthread_key_create(&key, 0);
    least = (size_t)atol(e) << 10;
    pthread_t t;
    pthread_create(&t, 0, tell, 0);
}
