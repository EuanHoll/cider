// Finished shaders of WebGL pages. Darling's Metal translates a shader anew each time (80 kinds of paint in
// tests/smooth/drawing.html: 4 to 6 seconds on several threads; from here 0.6). The results are kept on disk, as
// macOS does: named after the text of the shader, the words given with it and the translator's own file, so another
// version of it starts afresh. A damaged file does not pass its checksum and is made again.
#import "sow.h"
#include "webglstore.h"
#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <dlfcn.h>
#include <sys/stat.h>
typedef int (*Translate)(const char *, size_t, const void *, uint8_t **, size_t *, char **, char **);
static Translate translate;
static void (*give)(void *);
static __thread const char *with;
static char folder[900];
static struct stat made;

// Bytes in the folder; the ones longest unused go first
enum { MOST = 128 << 20 };

typedef struct {
    char mark[8];
    uint64_t code, text;
    unsigned char sum[32];
} Head;

void SOWShaderWords(const char *words) { with = words; }

static void sumup(const void *a, size_t n, const void *b, size_t m, unsigned char sum[32]) {
    CC_SHA256_CTX c;
    CC_SHA256_Init(&c);
    CC_SHA256_Update(&c, a, (CC_LONG)n);
    CC_SHA256_Update(&c, b, (CC_LONG)m);
    CC_SHA256_Final(sum, &c);
}

static void *copy(const void *p, size_t n) {
    void *r = malloc(n ?: 1);
    return r ? memcpy(r, p, n) : NULL;
}

static BOOL look(const char *path, uint8_t **code, size_t *size, char **text) {
    int f = open(path, O_RDONLY);
    if (f < 0) return NO;
    struct stat s;
    Head *h = NULL;
    BOOL good = NO;
    unsigned char sum[32];
    if (!fstat(f, &s) && s.st_size > (off_t)sizeof(Head) && s.st_size < 64 << 20 && (h = malloc(s.st_size)) &&
        read(f, h, s.st_size) == s.st_size && !memcmp(h->mark, "CIDERsh1", 8) && h->code < (uint64_t)s.st_size &&
        h->text < (uint64_t)s.st_size && sizeof(Head) + h->code + h->text == (uint64_t)s.st_size) {
        const uint8_t *p = (const uint8_t *)(h + 1);
        sumup(p, h->code, p + h->code, h->text, sum);
        if (!memcmp(sum, h->sum, 32) && (*code = copy(p, h->code))) {
            char *t = malloc(h->text + 1);
            memcpy(t, p + h->code, h->text);
            t[h->text] = 0;
            *text = t;
            *size = h->code;
            good = YES;
            if (time(NULL) - s.st_mtime > 86400) futimes(f, NULL);
        }
    }
    free(h);
    close(f);
    return good;
}

static void keep(const char *path, const uint8_t *code, size_t size, const char *text) {
    char part[1000];
    snprintf(part, sizeof part, "%s.%d.%p", path, getpid(), (void *)pthread_self());
    int f = open(part, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (f < 0) return;
    Head h = {"", size, strlen(text)};
    memcpy(h.mark, "CIDERsh1", 8);
    sumup(code, size, text, h.text, h.sum);
    BOOL good = write(f, &h, sizeof h) == sizeof h && write(f, code, size) == (ssize_t)size &&
                write(f, text, h.text) == (ssize_t)h.text;
    close(f);
    if (!good || rename(part, path)) unlink(part);
}

static int translated(const char *source, size_t n, const void *options, uint8_t **code, size_t *size, char **text,
                      char **why) {
    char path[1000] = "";
    const char *words = with;
    if (words && folder[0]) {
        CC_SHA256_CTX c;
        unsigned char d[32];
        long long own[2] = {made.st_size, made.st_mtime};
        CC_SHA256_Init(&c);
        CC_SHA256_Update(&c, own, sizeof own);
        CC_SHA256_Update(&c, words, (CC_LONG)strlen(words) + 1);
        CC_SHA256_Update(&c, source, (CC_LONG)n);
        CC_SHA256_Final(d, &c);
        int k = snprintf(path, sizeof path, "%s/", folder);
        for (int i = 0; i < 20; i++)
            k += snprintf(path + k, sizeof path - k, "%02x", d[i]);
        *why = NULL;
        if (look(path, code, size, text)) return 0;
    }
    uint8_t *a = NULL;
    char *b = NULL, *e = NULL;
    size_t s = 0;
    int r = translate(source, n, options, &a, &s, &b, &e);
    if (!r && path[0] && a && b) keep(path, a, s, b);
    // copies, so that one way of giving back does for both
    *code = a ? copy(a, s) : NULL;
    *size = s;
    *text = b ? strdup(b) : NULL;
    *why = e ? strdup(e) : NULL;
    give(a);
    give(b);
    give(e);
    return r;
}

static void tidy(void) {
    struct {
        char name[64];
        time_t at;
        off_t size;
    } *all = NULL;

    int n = 0, room = 0;
    long long sum = 0;
    DIR *d = opendir(folder);
    if (!d) return;
    char path[1000];
    for (struct dirent *e; (e = readdir(d));) {
        struct stat s;
        if (strlen(e->d_name) < 40 || strlen(e->d_name) > 63) continue;
        snprintf(path, sizeof path, "%s/%s", folder, e->d_name);
        if (stat(path, &s) || !S_ISREG(s.st_mode)) continue;
        if (n == room) all = realloc(all, (room = room * 2 + 64) * sizeof *all);
        strcpy(all[n].name, e->d_name);
        all[n].at = s.st_mtime;
        all[n++].size = s.st_size;
        sum += s.st_size;
    }
    closedir(d);
    if (sum > MOST) {
        qsort_b(all, n, sizeof *all, ^(const void *a, const void *b) {
            time_t x = ((typeof(all))a)->at, y = ((typeof(all))b)->at;
            return x < y ? -1 : x > y;
        });
        for (int i = 0; i < n && sum > MOST / 4 * 3; i++) {
            snprintf(path, sizeof path, "%s/%s", folder, all[i].name);
            unlink(path);
            sum -= all[i].size;
        }
    }
    free(all);
}

// For what Metal looks up in its translator
void *SOWShaderStore(void *handle, const char *name) {
    if (!folder[0] || strncmp(name, "mslc_", 5)) return NULL;
    void *real = dlsym(handle, name);
    if (!real) return NULL;
    if (!strcmp(name, "mslc_translate")) {
        void *g = dlsym(handle, "mslc_free");
        Dl_info from;
        if (!g || !dladdr(real, &from) || stat(from.dli_fname, &made)) {
            folder[0] = 0;
            return NULL;
        }
        translate = (Translate)real;
        give = g;
        return (void *)translated;
    }
    return !strcmp(name, "mslc_free") && translate ? (void *)free : NULL;
}

void SOWShaderFolder(NSString *path) {
    if (![[NSFileManager defaultManager] createDirectoryAtPath:path
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:NULL] ||
        strlen(path.fileSystemRepresentation) >= sizeof folder)
        return;
    strcpy(folder, path.fileSystemRepresentation);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{ tidy(); });
}
