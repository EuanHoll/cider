// Things that every process does while it starts, and that take longer here than on a Mac.
#include "interpose.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// libxpc looks for a folder XPCServices beside each library that is loaded, over 300 in Safari. Nearly none has one,
// and finding that out took realpath a question about each part of the path.
static char *real(const char *path, char *resolved) {
    if (path && access(path, F_OK) && errno == ENOENT) {
        if (resolved) strlcpy(resolved, path, 1024);
        return NULL;
    }
    return realpath(path, resolved);
}

INTERPOSE(real, realpath);
