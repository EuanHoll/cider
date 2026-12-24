// Sandbox extensions: how one Mac process opens a file to another that is shut in. Darling has the calls, but its
// texts can be made up by anybody and open nothing. What Windows' side of Cider needs to know
// (native/src/sandbox.cpp) comes along on the end of the text: 32 letters that only ciderserver can make.
#include "interpose.h"
#import <AppKit/AppKit.h>
#include <dispatch/dispatch.h>
#include <mach/message.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern char *sandbox_extension_issue_file(const char *, const char *, uint32_t);
extern char *sandbox_extension_issue_file_to_process(const char *, const char *, uint32_t, audit_token_t);
extern char *sandbox_extension_issue_file_to_self(const char *, const char *, uint32_t);
extern int64_t sandbox_extension_consume(const char *);
extern int sandbox_extension_release(int64_t);

// The first members of Darling's
struct elf_calls {
    void *(*dlopen)(const char *);
    int (*dlclose)(void *);
    void *(*dlsym)(void *, const char *);
};
extern const struct elf_calls *_elfcalls __attribute__((weak_import));

// box_call() in src/files_names.cpp
enum { BOX_ISSUE = 1, BOX_CONSUME, BOX_RELEASE };

static int64_t box(uint32_t what, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    static int64_t (*call)(uint32_t, uint64_t, uint64_t, uint64_t, uint64_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = &_elfcalls && _elfcalls ? _elfcalls->dlopen("cider-box") : NULL;
        if (l) call = _elfcalls->dlsym(l, "box_call");
    });
    return call ? call(what, a, b, c, d) : -1;
}

static const char MARK[] = ";cider=";
static const int64_t OURS = 1ll << 40;

// For a file that is dropped on a page WebKit gives the page the whole disk to read ("/"). The folder of the file is
// enough, for the file and what lies beside it.
static const char *narrow(const char *path) {
    if (!path || strcmp(path, "/")) return path;
    NSArray *files = [[NSPasteboard pasteboardWithName:NSPasteboardNameDrag] propertyListForType:NSFilenamesPboardType];
    return [files isKindOfClass:NSArray.class] && files.count == 1 && [files[0] isKindOfClass:NSString.class]
               ? [files[0] stringByDeletingLastPathComponent].fileSystemRepresentation
               : path;
}

static char *with(char *text, const char *class, const char *path, int pid) {
    path = narrow(path);
    char more[33] = {};
    if (!text || box(BOX_ISSUE, (uint64_t)path, class && strstr(class, "write") != NULL, pid, (uint64_t)more))
        return text;
    char *r = malloc(strlen(text) + sizeof MARK + 32);
    strcat(strcat(strcpy(r, text), MARK), more);
    free(text);
    return r;
}

static char *issue(const char *class, const char *path, uint32_t flags) {
    return with(sandbox_extension_issue_file(class, path, flags), class, path, 0);
}

static char *issueTo(const char *class, const char *path, uint32_t flags, audit_token_t t) {
    return with(sandbox_extension_issue_file_to_process(class, path, flags, t), class, path, t.val[5]);
}

static char *issueSelf(const char *class, const char *path, uint32_t flags) {
    return with(sandbox_extension_issue_file_to_self(class, path, flags), class, path, 0);
}

static int64_t consume(const char *text) {
    const char *more = text ? strstr(text, MARK) : NULL;
    if (!more) return sandbox_extension_consume(text);
    // 0: this process is not shut in
    if (strlen(more) == sizeof MARK - 1 + 32) {
        int64_t n = box(BOX_CONSUME, (uint64_t)(more + sizeof MARK - 1), 0, 0, 0);
        if (n > 0) return OURS | n;
    }
    char *plain = strndup(text, more - text);
    int64_t r = sandbox_extension_consume(plain);
    free(plain);
    return r;
}

static int release(int64_t n) {
    return n > 0 && n & OURS ? box(BOX_RELEASE, n & ~OURS, 0, 0, 0) ? -1 : 0 : sandbox_extension_release(n);
}

INTERPOSE(issue, sandbox_extension_issue_file);
INTERPOSE(issueTo, sandbox_extension_issue_file_to_process);
INTERPOSE(issueSelf, sandbox_extension_issue_file_to_self);
INTERPOSE(consume, sandbox_extension_consume);
INTERPOSE(release, sandbox_extension_release);

// The name of a process' own folder for temporary files. Darling keeps only the address of the text, which WebKit
// frees right after the call; what was there later became the folder's name, by chance one that a process that is
// shut in may not make.
extern int _set_user_dir_suffix(const char *);

static int suffix(const char *s) { return _set_user_dir_suffix(s ? strdup(s) : NULL); }

INTERPOSE(suffix, _set_user_dir_suffix);
