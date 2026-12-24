// Mach ports, messages, out-of-line memory, port sets, semaphores, VM calls: all served by the XNU code in cider.
#include <mach/mach.h>
#include <mach/mach_vm.h>
extern mach_port_t mach_reply_port(void);
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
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
    mach_msg_trailer_t t;
    char room[64];
} Msg;

typedef struct {
    mach_msg_header_t h;
    mach_msg_body_t b;
    mach_msg_port_descriptor_t port;
    mach_msg_ool_descriptor_t mem;
    mach_msg_trailer_t t;
    char room[64];
} Big;

static mach_port_t server, sem;

static void *echo(void *a) {
    for (;;) {
        Msg m;
        if (mach_msg(&m.h, MACH_RCV_MSG, 0, sizeof m, server, 0, 0)) return 0;
        int n = m.n;
        m.h.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(m.h.msgh_bits), 0);
        m.h.msgh_local_port = 0;
        m.n = n * 2;
        mach_msg(&m.h, MACH_SEND_MSG, sizeof(m.h) + 4, 0, 0, 0, 0);
        if (n < 0) return 0;
    }
}

static void *signaller(void *a) {
    for (int i = 0; i < 1000; i++)
        semaphore_signal(sem);
    return 0;
}

int main(void) {
    setvbuf(stdout, 0, _IONBF, 0);
    mach_port_t me = mach_task_self();
    pthread_t t;
    OK(mach_port_allocate(me, MACH_PORT_RIGHT_RECEIVE, &server));
    OK(mach_port_insert_right(me, server, server, MACH_MSG_TYPE_MAKE_SEND));
    pthread_create(&t, 0, echo, 0);
    mach_port_t reply = mach_reply_port();
    uint64_t t0 = mach_absolute_time();
    int rounds = 20000;
    for (int i = 1; i <= rounds; i++) {
        Msg m = {{MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE), 0, server, reply, 0, 1},
                 i == rounds ? -1 : i};
        kern_return_t k = mach_msg(&m.h, MACH_SEND_MSG | MACH_RCV_MSG, sizeof(m.h) + 4, sizeof m, reply, 5000, 0);
        if (k || m.n != (i == rounds ? -2 : 2 * i)) {
            CHECK(!"round trip");
            printf("%d %x %d\n", i, k, m.n);
            break;
        }
    }
    printf("message round trip: %.2f us\n", (mach_absolute_time() - t0) / 1000.0 / rounds);
    pthread_join(t, 0);
    // a message with a port and 1 MiB of memory
    vm_address_t mem = 0;
    OK(vm_allocate(me, &mem, 1 << 20, VM_FLAGS_ANYWHERE));
    memset((void *)mem, 7, 1 << 20);
    Big b = {{MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0), sizeof(Big) - 72, server, 0, 0, 2},
             {2},
             {reply, 0, 0, MACH_MSG_TYPE_MAKE_SEND, MACH_MSG_PORT_DESCRIPTOR},
             {(void *)mem, 0, MACH_MSG_VIRTUAL_COPY, 0, MACH_MSG_OOL_DESCRIPTOR, 1 << 20}};
    OK(mach_msg(&b.h, MACH_SEND_MSG, (char *)&b.t - (char *)&b, 0, 0, 0, 0));
    memset((void *)mem, 8, 1 << 20);
    Big r;
    mach_port_t set;
    OK(mach_port_allocate(me, MACH_PORT_RIGHT_PORT_SET, &set));
    OK(mach_port_move_member(me, server, set));
    OK(mach_msg(&r.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof r, set, 1000, 0));
    char *got = r.mem.address;
    CHECK(r.port.name == reply && r.mem.size == 1 << 20 && got != (char *)mem && got[0] == 7 &&
          got[(1 << 20) - 1] == 7);
    CHECK(mach_msg(&r.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof r, set, 20, 0) == MACH_RCV_TIMED_OUT);
    OK(semaphore_create(me, &sem, SYNC_POLICY_FIFO, 0));
    pthread_create(&t, 0, signaller, 0);
    for (int i = 0; i < 1000; i++)
        OK(semaphore_wait(sem));
    pthread_join(t, 0);
    mach_timespec_t w = {0, 30000000};
    CHECK(semaphore_timedwait(sem, w) == KERN_OPERATION_TIMED_OUT);
    // the same memory twice
    mach_vm_address_t two = 0;
    vm_prot_t cur, max;
    OK(mach_vm_remap(me, &two, 65536, 0, VM_FLAGS_ANYWHERE, me, mem, 0, &cur, &max, VM_INHERIT_SHARE));
    if (two) {
        *(int *)two = 1234;
        CHECK(*(int *)mem == 1234);
    }
    OK(vm_protect(me, mem, 4096, 0, VM_PROT_READ));
    mach_vm_address_t at = mem;
    mach_vm_size_t size;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj;
    OK(mach_vm_region(me, &at, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &n, &obj));
    CHECK(at == mem && info.protection == VM_PROT_READ);
    mach_task_basic_info_data_t ti;
    n = MACH_TASK_BASIC_INFO_COUNT;
    OK(task_info(me, MACH_TASK_BASIC_INFO, (task_info_t)&ti, &n));
    CHECK(ti.resident_size > 1000000);
    thread_act_array_t th;
    OK(task_threads(me, &th, &n));
    CHECK(n >= 1);
    OK(vm_deallocate(me, mem, 1 << 20));
    printf(bad ? "mach: %d failed\n" : "mach: ok\n", bad);
    return bad != 0;
}
