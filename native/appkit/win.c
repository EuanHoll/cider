// See win.h.
#include "win.h"
#include <elfcalls.h>
#include <pthread.h>
extern const struct elf_calls *_elfcalls;
static int64_t (*window_call)(uint32_t op, struct win_call *c);

static void find(void) {
    void *lib = _elfcalls ? _elfcalls->dlopen("cider-window") : 0;
    if (lib) window_call = _elfcalls->dlsym(lib, "window_call");
}

bool win_available(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, find);
    return window_call != 0;
}

int64_t win(int op, struct win_call c) { return win_available() ? window_call(op, &c) : 0; }
