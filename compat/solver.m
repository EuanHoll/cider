// Puts the corrected constraint solver (scripts/build-layout.sh) in the place of the one in Darling's AppKit: its
// functions begin with a jump to ours.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <sys/mman.h>
// clang-format off
#define EACH(X) \
    X(FittingSize) \
    X(FrameChanged) \
    X(Generation) \
    X(InputsChanged) \
    X(InputsChangedInWindow) \
    X(IntrinsicSizeInvalidated) \
    X(IsPlacing) \
    X(LastGeneration) \
    X(PassNeeded) \
    X(PreferredSize) \
    X(SetLastGeneration) \
    X(SolveStatistics) \
    X(Subtree) \
    X(ViewAnswersAsRead)
// clang-format on
#define DECLARE(n) extern void DarlingLayout##n(void);
EACH(DECLARE)

__attribute__((constructor)) static void install(void) {
    Dl_info me, theirs;
    if (!dladdr((void *)install, &me) ||
        !dladdr((void *)class_getMethodImplementation([NSClipView class], @selector(documentRect)), &theirs))
        return;
    void *kit = dlopen(theirs.dli_fname, RTLD_LAZY | RTLD_NOLOAD);
    if (!kit) return;
#define ENTRY(n) {"DarlingLayout" #n, (void *)DarlingLayout##n},

    struct {
        const char *name;
        void *ours;
    } all[] = {EACH(ENTRY)};

    enum { N = sizeof all / sizeof *all };

    char *from[N];
    Dl_info i;
    for (int k = 0; k < N; k++) {
        if (!(from[k] = dlsym(kit, all[k].name)) || !dladdr(from[k], &i) || i.dli_fbase != theirs.dli_fbase ||
            !dladdr(all[k].ours, &i) || i.dli_fbase != me.dli_fbase) {
            // All or none: they share their state
            fprintf(stderr, "[gap] the layout solver stays Darling's: %s\n", all[k].name);
            return;
        }
    }
    for (int k = 0; k < N; k++) {
        uintptr_t a = (uintptr_t)from[k] & ~4095ul, e = ((uintptr_t)from[k] + 14 + 4095) & ~4095ul;
        if (mprotect((void *)a, e - a, PROT_READ | PROT_WRITE)) {
            perror("[gap] layout solver");
            if (k) abort();
            return;
        }
        static const unsigned char jump[6] = {0xff, 0x25};
        memcpy(from[k], jump, 6);
        memcpy(from[k] + 6, &all[k].ours, 8);
        mprotect((void *)a, e - a, PROT_READ | PROT_EXEC);
    }
}
