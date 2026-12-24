// WebKit's own marks for each step of a page's picture, in all its programs (kdebug_trace, the numbers are in its open Source/WTF/wtf/SystemTracing.h): which step waits for which.
// Kept only while /usr/local/lib/steps-log is there when a program starts, in /private/tmp/steps-<process>.log: number, time, thread, first value. native/tests/steps.py reads them.
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <sys/mman.h>
#include <unistd.h>

extern int kdebug_trace(uint32_t, uint64_t, uint64_t, uint64_t, uint64_t);
struct step { uint32_t code, thread; uint64_t time, value; };
#define ROOM 400000
static struct step *steps; static volatile int32_t used;
static int trace(uint32_t code, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    if (!steps) return 0; int32_t i = __sync_fetch_and_add(&used, 1); if (i >= ROOM) return 0;
    steps[i] = (struct step) { code >> 2 & 0x3fff, pthread_mach_thread_np(pthread_self()), mach_absolute_time(), a }; return 0;
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } i_trace = { (void *)trace, (void *)kdebug_trace };
__attribute__((constructor)) static void start(void) {
    if (access("/usr/local/lib/steps-log", F_OK)) return; char p[64]; snprintf(p, sizeof p, "/private/tmp/steps-%d.log", getpid()); int f = open(p, O_RDWR | O_CREAT | O_TRUNC, 0644); if (f < 0) return;
    if (!ftruncate(f, ROOM * sizeof *steps)) { void *m = mmap(NULL, ROOM * sizeof *steps, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0); if (m != MAP_FAILED) steps = m; } close(f);
}
