// Small differences between Darling's libSystem and macOS that Safari or WebKit rely on.
#include <CoreFoundation/CoreFoundation.h>
#include <mach-o/dyld.h>
#include <string.h>

#define INTERPOSE_SYM(new, old) __attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } i_##new = { (void *)new, (void *)old }

// A service has no application serial number in Darling, but WebKit's network process puts its own in a dictionary.
extern const void *_LSGetCurrentApplicationASN(void);
static const void *sow_currentASN(void) { return _LSGetCurrentApplicationASN() ?: (const void *)CFSTR("no ASN"); }
INTERPOSE_SYM(sow_currentASN, _LSGetCurrentApplicationASN);

// WebKit stops if libsandbox has no version. In Darling it is not a separate library that dyld can name.
static int32_t sow_runTimeVersion(const char *name) {
    int32_t v = NSVersionOfRunTimeLibrary(name); return v <= 0 && name && !strcmp(name, "sandbox") ? 0x10000 : v;
}
INTERPOSE_SYM(sow_runTimeVersion, NSVersionOfRunTimeLibrary);

// Safari's helpers mark files they create as quarantined, starting from their own (absent) quarantine state. Darling reports
// "not quarantined" for that, which they take for a failure and quit.
extern int _qtn_proc_init_with_self(void *);
static int sow_quarantineSelf(void *proc) { int e = _qtn_proc_init_with_self(proc); return e == -1 ? 0 : e; }
INTERPOSE_SYM(sow_quarantineSelf, _qtn_proc_init_with_self);

// JavaScriptCore stops a process's threads for a moment to clean its memory. On a Mac a thread that waits for a semaphore just goes on waiting; Darling's comes back with
// "aborted", and WebKit then takes the other side for gone: a page heard its microphone for less than a second.
#include <mach/mach.h>
#include <mach/semaphore.h>
static kern_return_t sow_semaphoreWait(semaphore_t s) { kern_return_t r; do r = semaphore_wait(s); while (r == KERN_ABORTED); return r; }
INTERPOSE_SYM(sow_semaphoreWait, semaphore_wait);
