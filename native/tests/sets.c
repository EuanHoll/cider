// A port set watched with kevent(), as launchd watches its services: no message may be missed, however close it
// follows the last one.
#include <mach/mach.h>
#include <sys/event.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

enum { PORTS = 4 };

typedef struct {
    mach_msg_header_t h;
    int n;
    char room[64];
} Msg;

static mach_port_t ports[PORTS];
static _Atomic int got = -1;
static int rounds = 20000;

static void *sender(void *u) {
    unsigned seed = 1;
    for (int i = 0; i < rounds; i++) {
        while (atomic_load(&got) != i - 1)
            ;
        // 0 to about 20 us, the time the watcher needs to wait again
        for (volatile int w = rand_r(&seed) % 40000; w > 0; w--)
            ;
        Msg m = {{MACH_MSGH_BITS(MACH_MSG_TYPE_MAKE_SEND, 0), 0, ports[i % PORTS]}, i};
        if (mach_msg(&m.h, MACH_SEND_MSG, sizeof(m.h) + 4, 0, 0, 0, 0)) printf("FAIL send\n");
    }
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, 0, _IONBF, 0);
    if (argc > 1) rounds = atoi(argv[1]);
    mach_port_t self = mach_task_self(), set;
    mach_port_allocate(self, MACH_PORT_RIGHT_PORT_SET, &set);
    for (int i = 0; i < PORTS; i++) {
        mach_port_allocate(self, MACH_PORT_RIGHT_RECEIVE, &ports[i]);
        mach_port_move_member(self, ports[i], set);
    }
    int q = kqueue(), bad = 0;
    struct kevent e;
    EV_SET(&e, set, EVFILT_MACHPORT, EV_ADD, 0, 0, 0);
    if (kevent(q, &e, 1, 0, 0, 0)) {
        printf("FAIL kevent\n");
        return 1;
    }
    pthread_t t;
    pthread_create(&t, 0, sender, 0);
    for (int i = 0; i < rounds; i++) {
        struct timespec wait = {3, 0};
        int n = kevent(q, 0, 0, &e, 1, &wait);
        Msg m;
        if (n != 1) {
            printf("FAIL message %d: nobody was told (%d)\n", i, n);
            if (++bad == 3) return 1;
        }
        // Told once too often is fine
        if (mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, set, 0, 0)) {
            i--;
            continue;
        }
        if (m.n != i) {
            printf("FAIL got %d instead of %d\n", m.n, i);
            return 1;
        }
        atomic_store(&got, i);
    }
    printf(bad ? "sets: failed\n" : "sets: ok\n");
    return bad != 0;
}
