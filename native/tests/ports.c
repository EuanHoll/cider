// Mach ports as event sources: a dispatch source on a port, and a fault handled through an exception port (as
// JavaScriptCore does it).
#include <mach/mach.h>
#include <mach/exception_types.h>
#include <mach/ndr.h>
#include <dispatch/dispatch.h>
#include <sys/mman.h>
#include <stdio.h>
#include <unistd.h>
extern int fileport_makeport(int, mach_port_t *), fileport_makefd(mach_port_t);
#include <string.h>
static int bad;
#define CHECK(x)                                        \
    do {                                                \
        if (!(x)) {                                     \
            bad++;                                      \
            printf("FAIL line %d: %s\n", __LINE__, #x); \
        }                                               \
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
    int n;
    char room[64];
} Msg;

#pragma pack(push, 4) // the layout of mach_exc.defs' mach_exception_raise_state

typedef struct {
    mach_msg_header_t h;
    NDR_record_t ndr;
    int exception, codes;
    int64_t code[2];
    int flavor, count;
    x86_thread_state64_t s;
    char room[1200];
} Raise;

typedef struct {
    mach_msg_header_t h;
    NDR_record_t ndr;
    int result, flavor, count;
    x86_thread_state64_t s;
} Answer;

#pragma pack(pop)

static mach_port_t port(void) {
    mach_port_t p;
    OK(mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p));
    OK(mach_port_insert_right(mach_task_self(), p, p, MACH_MSG_TYPE_MAKE_SEND));
    return p;
}

static dispatch_source_t watch(mach_port_t p, dispatch_block_t b) {
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, p, 0, dispatch_get_global_queue(0, 0));
    dispatch_source_set_event_handler(s, b);
    dispatch_resume(s);
    return s;
}

static volatile int faults;
static char *page;

// The handler points rcx at good memory
static int touch(char *p) {
    int v;
    __asm__ volatile("movl (%1), %0" : "=a"(v) : "c"(p) : "memory");
    return v;
}

int main(void) {
    setvbuf(stdout, 0, _IONBF, 0);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int sum = 0;
    mach_port_t p = port();
    watch(p, ^{
        Msg m;
        while (!mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, p, 0, 0)) {
            sum += m.n;
            if (m.n == 100) dispatch_semaphore_signal(done);
        }
    });
    for (int i = 1; i <= 100; i++) {
        Msg m = {{MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0), 0, p}, i};
        OK(mach_msg(&m.h, MACH_SEND_MSG, sizeof(m.h) + 4, 0, 0, 0, 0));
    }
    CHECK(!dispatch_semaphore_wait(done, dispatch_time(0, 5000000000)));
    CHECK(sum == 5050);
    printf("dispatch source: %d\n", sum);

    mach_port_t e = port();
    static int good = 77;
    page = mmap(0, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    watch(e, ^{
        Raise r;
        kern_return_t k = mach_msg(&r.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof r, e, 0, 0);
        if (k) return;
        if (!faults++) {
            printf("exception message %d: type %d, code %lld, address right: %d\n", r.h.msgh_id, r.exception, r.code[0],
                   (char *)r.code[1] == page);
        }
        Answer a = {{MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(r.h.msgh_bits), 0), sizeof a, r.h.msgh_remote_port, 0, 0,
                     r.h.msgh_id + 100},
                    r.ndr,
                    0,
                    r.flavor,
                    r.count,
                    r.s};
        a.s.__rcx = (uint64_t)&good;
        OK(mach_msg(&a.h, MACH_SEND_MSG, sizeof a, 0, 0, 0, 0));
    });
    OK(thread_set_exception_ports(mach_thread_self(), EXC_MASK_BAD_ACCESS, e, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                  x86_THREAD_STATE64));
    for (int i = 0; i < 200; i++)
        CHECK(touch(page) == 77);
    CHECK(faults == 200);
    // A descriptor sent as a port
    int two[2], fd;
    char c = 0;
    mach_port_t fp;
    CHECK(!pipe(two));
    CHECK(!fileport_makeport(two[1], &fp));
    CHECK((fd = fileport_makefd(fp)) > two[1]);
    CHECK(write(fd, "x", 1) == 1 && read(two[0], &c, 1) == 1 && c == 'x');
    printf(bad ? "ports: %d failed\n" : "ports: ok\n", bad);
    return bad != 0;
}
