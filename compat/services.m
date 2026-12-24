// Each process tells launchd about the XPC services in the frameworks it has loaded, and launchd reads and takes apart the Info.plist of every one of them, each time anew. WebKit's web
// processes load the frameworks with the most of them and start none: that is the browser's work. With forty tabs opened and closed launchd did nothing else for many seconds, while
// Safari stood still until it got its answer about another service. So a web process doesn't tell.
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>
typedef void (*Added)(const struct mach_header *, intptr_t);
static void listen(Added f) {                           // libxpc notes the frameworks here; this runs before anything in this library has been set up
    char path[1024]; uint32_t n = sizeof path; Dl_info i;
    if (!_NSGetExecutablePath(path, &n) && strstr(path, "/com.apple.WebKit.WebContent") && dladdr((void *)f, &i) && i.dli_fname && strstr(i.dli_fname, "/libxpc.")) return;
    _dyld_register_func_for_add_image(f);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *a, *b; } SOWListen = { (const void *)listen, (const void *)_dyld_register_func_for_add_image };
