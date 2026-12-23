// Loads libsafari_media.dylib (media/*.m, docs/media.md) when a process first opens a media framework, and asks it for each symbol looked up.
#include <dlfcn.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <string.h>

static const void *(*lookUp)(const char *);
void SOWHidePlaylists(void);
void SOWMediaOpened(const char *path) {
    if (!path || !(strstr(path, "/AVFoundation") || strstr(path, "/CoreMedia") || strstr(path, "/VideoToolbox"))) return;
    static dispatch_once_t once; dispatch_once(&once, ^{ SOWHidePlaylists();
        void *l = dlopen("/usr/local/lib/libsafari_media.dylib", RTLD_NOW); if (l) lookUp = dlsym(l, "SOWMediaSymbol"); else fprintf(stderr, "[media] %s\n", dlerror());
    });
}
const void *SOWFindMedia(const char *name) { return lookUp && (!strncmp(name, "CM", 2) || !strncmp(name, "kCM", 3) || !strncmp(name, "VT", 2) || !strncmp(name, "AV", 2) || !strncmp(name, "MR", 2) || !strncmp(name, "Audio", 5)) ? lookUp(name) : 0; }
