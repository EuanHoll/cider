// When a runtime symbol lookup fails, fall back to the generated stubs in libsafari_soft.dylib (see tools/softframeworks.py).
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdlib.h>
#include "webglstore.h"

extern const void *SOWFindMedia(const char *), *SOWFindEncoding(const char *);
// WebKit wraps the picture of every layer that is not a tile of the page with this (whatever scrolls, moves or fades). Darling's layers take the surface itself.
static const void *surfaceContents(const void *surface) { return surface ? CFRetain(surface) : NULL; }
static void *SOWdlsym(void *handle, const char *name) {
    if (name && !strncmp(name, "vk_cgImageRemoveBackground", 26)) return NULL;      // Copy Subject: without it WebKit says at once that there is none; an empty one never answered
    if (name && !strncmp(name, "mslc_", 5)) { void *kept = SOWShaderStore(handle, name); if (kept) return kept; }     // the translator of shaders
    void *r = name ? (void *)SOWFindMedia(name) : NULL; if (!r && name) r = (void *)SOWFindEncoding(name); if (!r) r = dlsym(handle, name);
    if (!r && name && !strcmp(name, "CAIOSurfaceCreate")) return (void *)surfaceContents;
    if (r || !name) return r;
    static void *soft; static dispatch_once_t once;
    dispatch_once(&once, ^{ soft = dlopen("/usr/local/lib/libsafari_soft.dylib", RTLD_LAZY); });
    if (soft && handle != soft) r = dlsym(soft, name);
    if (getenv("SOW_CALLS")) fprintf(stderr, "[call] dlsym(%s) %s\n", name, r ? "stubbed" : "FAILED");
    return r;
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iDlsym = { (void *)SOWdlsym, (void *)dlsym };
