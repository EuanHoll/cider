// When a runtime symbol lookup fails, fall back to the generated stubs in libsafari_soft.dylib (see tools/softframeworks.py).
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdlib.h>

static void *SOWdlsym(void *handle, const char *name) {
    void *r = dlsym(handle, name);
    if (r || !name) return r;
    static void *soft; static dispatch_once_t once;
    dispatch_once(&once, ^{ soft = dlopen("/usr/local/lib/libsafari_soft.dylib", RTLD_LAZY); });
    if (soft && handle != soft) r = dlsym(soft, name);
    if (getenv("SOW_CALLS")) fprintf(stderr, "[call] dlsym(%s) %s\n", name, r ? "stubbed" : "FAILED");
    return r;
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iDlsym = { (void *)SOWdlsym, (void *)dlsym };
