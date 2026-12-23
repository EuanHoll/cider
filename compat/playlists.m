// HLS playlists do not play yet (docs/media.md), but WebKit says "maybe" to them from a fixed list, without asking AVFoundation. Sites then pick HLS
// where MediaSource would play. So the playlist types in WebCore's table of strings get another last letter ('z' keeps the list sorted), in memory only.
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

void SOWHidePlaylists(void) {
    static const char *const types[] = { "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl" };
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i); size_t length = strlen(path); if (length < 8 || strcmp(path + length - 8, "/WebCore")) continue;
        unsigned long size = 0; char *text = (char *)getsectiondata((const struct mach_header_64 *)_dyld_get_image_header(i), "__TEXT", "__cstring", &size); int found = 0;
        for (int t = 0; text && t < 4; t++) for (char *p = text, *end = text + size; (p = memmem(p, end - p, types[t], strlen(types[t]) + 1)); p++) {
            if (p > text && p[-1]) continue;  // the end of a longer string
            char *last = p + strlen(types[t]) - 1, *page = (char *)((uintptr_t)last & -(uintptr_t)getpagesize());
            if (mprotect(page, getpagesize(), PROT_READ | PROT_WRITE | PROT_EXEC)) { perror("[media] playlists"); return; }
            *last = 'z'; mprotect(page, getpagesize(), PROT_READ | PROT_EXEC); found++;
        }
        if (found != 4) fprintf(stderr, "[media] %d of 4 playlist types found\n", found);
        return;
    }
}
