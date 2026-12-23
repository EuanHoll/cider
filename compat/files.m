// What Safari expects of files and Linux does differently, for saving downloads.
#import "sow.h"
#include <errno.h>
#include <limits.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)

// Darling makes Documents, Downloads and so on links into the Linux home folder. On a Mac they are real folders, and Safari refuses to
// save into something that isn't one.
static BOOL isHomeFolder(NSURL *u) {
    char to[PATH_MAX]; struct stat s; const char *p = u.isFileURL ? u.path.fileSystemRepresentation : NULL; ssize_t n = p ? readlink(p, to, sizeof to - 1) : -1;
    if (n < 0) return NO; to[n] = 0; return !strncmp(to, "/Volumes/SystemRoot/", 20) && !stat(p, &s) && S_ISDIR(s.st_mode);
}
// Linux can't change when a file was created. Safari marks unfinished downloads with a date in 1984, and only touches folders that have it.
#define CREATED "user.cider.created"
static id created(NSURL *u) { double t; return u.isFileURL && getxattr(u.path.fileSystemRepresentation, CREATED, &t, sizeof t, 0, 0) == sizeof t ? [NSDate dateWithTimeIntervalSince1970:t] : nil; }

static id better(NSURL *u, NSString *key, id v) {
    if ([key isEqual:NSURLIsDirectoryKey] && ![v boolValue] && isHomeFolder(u)) return @YES;
    return ([key isEqual:NSURLCreationDateKey] ? created(u) : nil) ?: v;
}
static NSDictionary *(*old_values)(NSURL *, SEL, NSArray *, NSError **);
static NSDictionary *values(NSURL *self, SEL s, NSArray *keys, NSError **e) {
    NSDictionary *v = old_values(self, s, keys, e); if (!v) return v; NSMutableDictionary *m = [[v mutableCopy] autorelease];
    for (NSString *k in @[NSURLIsDirectoryKey, NSURLCreationDateKey]) if (v[k]) m[k] = better(self, k, v[k]); return m;
}
static BOOL (*old_value)(NSURL *, SEL, id *, NSString *, NSError **);
static BOOL value(NSURL *self, SEL s, id *v, NSString *key, NSError **e) { BOOL ok = old_value(self, s, v, key, e); if (ok && v) *v = better(self, key, *v); return ok; }
static BOOL (*old_setValue)(NSURL *, SEL, id, NSString *, NSError **);
static BOOL setValue(NSURL *self, SEL s, id v, NSString *key, NSError **e) {
    if ([key isEqual:NSURLQuarantinePropertiesKey] && self.isFileURL) {      // the Mac's form: flags (from the web); when; by whom. cider.exe adds Windows' own mark
        const char *p = self.path.fileSystemRepresentation; if (!v || v == [NSNull null]) return !removexattr(p, "com.apple.quarantine", 0) || errno == ENOATTR;
        char t[80]; snprintf(t, sizeof t, "0081;%lx;Safari;", (long)time(NULL)); return !setxattr(p, "com.apple.quarantine", t, strlen(t), 0, 0);
    }
    if ([key isEqual:NSURLCreationDateKey] && [v isKindOfClass:[NSDate class]] && self.isFileURL) { double t = [v timeIntervalSince1970]; setxattr(self.path.fileSystemRepresentation, CREATED, &t, sizeof t, 0, 0); }
    return old_setValue(self, s, v, key, e);
}
__attribute__((constructor)) static void install(void) {
    REPLACE("NSURL", "resourceValuesForKeys:error:", values); REPLACE("NSURL", "getResourceValue:forKey:error:", value); REPLACE("NSURL", "setResourceValue:forKey:error:", setValue);
}
