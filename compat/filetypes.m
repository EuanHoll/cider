// Which kind of data a file's name stands for, and the other way round. WebKit asks NSURLFileTypeMappings, which is
// empty in Darling: the pictures on the buttons of Safari's own film player (play, full screen, volume) had no kind
// and stayed away, a page did not learn the kind of a file it was given (File.type), and what a page saves under a
// name without an ending got none.
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <objc/runtime.h>

@interface NSObject (SOWFileTypes)
+ (id)typeWithFilenameExtension:(NSString *)e;
+ (id)typeWithMIMEType:(NSString *)m;
- (NSString *)preferredMIMEType;
- (NSString *)preferredFilenameExtension;
- (NSDictionary *)tags;
@end

// Those of the web whose answer must not depend on the system's list. The first ending of a kind is the usual one.
static NSString *const list[][2] = {
    {@"html", @"text/html"},
    {@"htm", @"text/html"},
    {@"xhtml", @"application/xhtml+xml"},
    {@"css", @"text/css"},
    {@"js", @"text/javascript"},
    {@"mjs", @"text/javascript"},
    {@"json", @"application/json"},
    {@"wasm", @"application/wasm"},
    {@"xml", @"application/xml"},
    {@"txt", @"text/plain"},
    {@"csv", @"text/csv"},
    {@"md", @"text/markdown"},
    {@"ics", @"text/calendar"},
    {@"vtt", @"text/vtt"},
    {@"rtf", @"text/rtf"},
    {@"pdf", @"application/pdf"},
    {@"svg", @"image/svg+xml"},
    {@"png", @"image/png"},
    {@"jpg", @"image/jpeg"},
    {@"jpeg", @"image/jpeg"},
    {@"gif", @"image/gif"},
    {@"webp", @"image/webp"},
    {@"avif", @"image/avif"},
    {@"heic", @"image/heic"},
    {@"bmp", @"image/bmp"},
    {@"tiff", @"image/tiff"},
    {@"tif", @"image/tiff"},
    {@"ico", @"image/vnd.microsoft.icon"},
    {@"jxl", @"image/jxl"},
    {@"mp4", @"video/mp4"},
    {@"m4v", @"video/x-m4v"},
    {@"mov", @"video/quicktime"},
    {@"webm", @"video/webm"},
    {@"mpg", @"video/mpeg"},
    {@"avi", @"video/avi"},
    {@"m3u8", @"application/vnd.apple.mpegurl"},
    {@"ts", @"video/mp2t"},
    {@"mp3", @"audio/mpeg"},
    {@"m4a", @"audio/x-m4a"},
    {@"aac", @"audio/aac"},
    {@"wav", @"audio/wav"},
    {@"ogg", @"audio/ogg"},
    {@"opus", @"audio/opus"},
    {@"flac", @"audio/flac"},
    {@"woff", @"font/woff"},
    {@"woff2", @"font/woff2"},
    {@"ttf", @"font/ttf"},
    {@"otf", @"font/otf"},
    {@"zip", @"application/zip"},
    {@"gz", @"application/gzip"},
    {@"tar", @"application/x-tar"},
    {@"7z", @"application/x-7z-compressed"},
    {@"doc", @"application/msword"},
    {@"docx", @"application/vnd.openxmlformats-officedocument.wordprocessingml.document"},
    {@"xls", @"application/vnd.ms-excel"},
    {@"xlsx", @"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"},
    {@"ppt", @"application/vnd.ms-powerpoint"},
    {@"pptx", @"application/vnd.openxmlformats-officedocument.presentationml.presentation"},
    {@"epub", @"application/epub+zip"},
    {@"torrent", @"application/x-bittorrent"},
};

static id known(NSString *what, int by) {
    for (size_t i = 0; i < sizeof list / sizeof *list; i++)
        if (![what caseInsensitiveCompare:list[i][by]]) return list[i][!by];
    return nil;
}

static id shared(id self, SEL s) {
    static id one;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ one = [[self alloc] init]; });
    return one;
}

static id kindOf(id self, SEL s, NSString *e) {
    return e.length ? known(e, 0) ?: [[objc_getClass("UTType") typeWithFilenameExtension:e] preferredMIMEType] : nil;
}

static id endingOf(id self, SEL s, NSString *m) {
    return m.length ? known(m, 1) ?: [[objc_getClass("UTType") typeWithMIMEType:m] preferredFilenameExtension] : nil;
}

static id endingsOf(id self, SEL s, NSString *m) {
    if (!m.length) return nil;
    NSMutableArray *r = [NSMutableArray array];
    for (size_t i = 0; i < sizeof list / sizeof *list; i++)
        if (![m caseInsensitiveCompare:list[i][1]]) [r addObject:list[i][0]];
    for (NSString *e in [[objc_getClass("UTType") typeWithMIMEType:m] tags][@"public.filename-extension"])
        if (![r containsObject:e]) [r addObject:e];
    return r.count ? r : nil;
}

__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("NSURLFileTypeMappings");
    if (!c) return;
    class_addMethod(object_getClass(c), sel_getUid("sharedMappings"), (IMP)shared, "@@:");
    class_addMethod(c, sel_getUid("MIMETypeForExtension:"), (IMP)kindOf, "@@:@");
    class_addMethod(c, sel_getUid("preferredExtensionForMIMEType:"), (IMP)endingOf, "@@:@");
    class_addMethod(c, sel_getUid("extensionsForMIMEType:"), (IMP)endingsOf, "@@:@");
}

// Which kind of thing a type is comes from LaunchServices' database, a few milliseconds each time, and every move of
// a drag asks dozens of times. The answers do not change.
extern Boolean UTTypeConformsTo(CFStringRef, CFStringRef);

static Boolean conforms(CFStringRef a, CFStringRef b) {
    if (!a || !b) return false;
    if (CFEqual(a, b)) return true;
    static NSMutableDictionary *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ known = [NSMutableDictionary new]; });
    NSString *key = [NSString stringWithFormat:@"%@\n%@", a, b];
    NSNumber *n;
    @synchronized(known) {
        n = [[known[key] retain] autorelease];
    }
    if (n) return n.boolValue;
    Boolean r = UTTypeConformsTo(a, b);
    @synchronized(known) {
        if (known.count > 5000) [known removeAllObjects];
        known[key] = @((BOOL)r);
    }
    return r;
}

INTERPOSE(conforms, UTTypeConformsTo);
