// Named fonts in web pages. WebKit asks CoreText for the faces of a family in lower case ("arial"), and wants them to
// have the family it asked for and not to be installed by the user. Darling finds them without regard to case, or a
// stand-in for a family that only macOS has, but then compared the names letter by letter and knows no user-installed
// fonts, so no page got its fonts.
#include "interpose.h"
#include <pthread.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
extern const CFStringRef kCTFontReferenceURLAttribute;

// Without what the search itself already did
static CFSetRef copyLess(CFSetRef must) {
    NSMutableSet *s = [(NSSet *)must mutableCopy];
    for (NSString *k in @[
             (id)kCTFontFamilyNameAttribute, (id)kCTFontNameAttribute, @"NSCTFontPostScriptNameAttribute",
             @"NSCTFontUserInstalledAttribute", @"NSCTFontEnabledAttribute", @"NSCTFontFallbackOptionAttribute"
         ])
        [s removeObject:k];
    return (CFSetRef)s;
}

static CFArrayRef my_faces(CTFontDescriptorRef d, CFSetRef must) {
    CFSetRef s = copyLess(must);
    CFArrayRef r = CTFontDescriptorCreateMatchingFontDescriptors(d, s);
    if (s) CFRelease(s);
    return r;
}

static CTFontDescriptorRef my_face(CTFontDescriptorRef d, CFSetRef must) {
    CFSetRef s = copyLess(must);
    CTFontDescriptorRef r = CTFontDescriptorCreateMatchingFontDescriptor(d, s);
    if (s) CFRelease(s);
    return r;
}

INTERPOSE(my_faces, CTFontDescriptorCreateMatchingFontDescriptors);
INTERPOSE(my_face, CTFontDescriptorCreateMatchingFontDescriptor);

// WebKit's page process tells the graphics process which font file a text needs, and ends if there is none
// (webkit.org/blog did).
static CFTypeRef my_attribute(CTFontRef f, CFStringRef what) {
    CFTypeRef v = CTFontCopyAttribute(f, what);
    if (v || !what || !CFEqual(what, kCTFontReferenceURLAttribute)) return v;
    NSString *name = [(id)CTFontCopyPostScriptName(f) autorelease], *family = [(id)CTFontCopyFamilyName(f) autorelease];
    for (NSString *n in @[ name ?: @"", family ?: @"", @"Helvetica" ]) {
        if (!v && n.length) {
            CTFontRef same = CTFontCreateWithName((CFStringRef)n, CTFontGetSize(f), NULL);
            if (!same) continue;
            v = CTFontCopyAttribute(same, what);
            CFRelease(same);
        }
    }
    if (getenv("SOW_LOG")) {
        fprintf(stderr, "[fonts] no file for %s (%s) %s; took %s\n", name.UTF8String, family.UTF8String,
                [[(id)CTFontCopyFontDescriptor(f) autorelease] description].UTF8String, [(id)v description].UTF8String);
    }
    return v;
}

INTERPOSE(my_attribute, CTFontCopyAttribute);

// The first button on a page needs the description of the system font. For that Darling's AppKit opened the files of
// all fonts, twice, in every page process: to list the families, and to see that no family has a face of that name.
// The families' names are in fontconfig's cache, and it can look for one name.
#include <dlfcn.h>
#include <objc/runtime.h>
extern NSArray *O2FontCopyInstalledFaces(NSString *family, NSString *name, NSString *style, NSString *full);
extern void *O2FontSharedFontConfig(void);

@interface NSObject (SOWFamilies)
+ (id)fontFamilyWithName:(NSString *)name;
@end

static CFArrayRef my_families(void) {
    struct Set {
        int count, room;
        void **fonts;
    };

    static void *(*pattern)(void), *(*objects)(void);
    static int (*add)(void *, const char *), (*get)(void *, const char *, int, const char **);
    static struct Set *(*list)(void *, void *, void *);
    static void (*drop)(void *), (*drop_objects)(void *), (*drop_set)(void *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = dlopen("/usr/lib/native/libfontconfig.dylib", RTLD_LAZY);
        pattern = dlsym(l, "FcPatternCreate");
        objects = dlsym(l, "FcObjectSetCreate");
        add = dlsym(l, "FcObjectSetAdd");
        get = dlsym(l, "FcPatternGetString");
        list = dlsym(l, "FcFontList");
        drop = dlsym(l, "FcPatternDestroy");
        drop_objects = dlsym(l, "FcObjectSetDestroy");
        drop_set = dlsym(l, "FcFontSetDestroy");
    });
    if (!pattern || !objects || !add || !get || !list || !drop || !drop_objects || !drop_set)
        return CTFontManagerCopyAvailableFontFamilyNames();
    @autoreleasepool {
        void *p = pattern(), *o = objects();
        add(o, "family");
        struct Set *s = list(O2FontSharedFontConfig(), p, o);
        NSMutableSet *names = [NSMutableSet set];
        const char *t;
        for (int i = 0; s && i < s->count; i++) {
            if (!get(s->fonts[i], "family", 0, &t)) {
                NSString *n = [NSString stringWithUTF8String:t];
                if (n) [names addObject:n];
            }
        }
        if (s) drop_set(s);
        drop_objects(o);
        drop(p);
        return (CFArrayRef)[[names.allObjects sortedArrayUsingSelector:@selector(localizedStandardCompare:)] copy];
    }
}

INTERPOSE(my_families, CTFontManagerCopyAvailableFontFamilyNames);

static id familyWithFace(Class c, SEL s, NSString *name) {
    static NSMutableDictionary *known;
    if (!name) return nil;
    @synchronized(c) {
        if (!known) known = [NSMutableDictionary new];
        id family = known[name];
        if (!family) {
            NSArray *faces = [O2FontCopyInstalledFaces(nil, name, nil, nil) autorelease];
            NSString *f = [faces.firstObject objectForKey:@"family"];
            known[name] = family = (f ? [c fontFamilyWithName:f] : nil) ?: (id)NSNull.null;
        }
        return family == NSNull.null ? nil : family;
    }
}

__attribute__((constructor)) static void families(void) {
    Method m = class_getClassMethod(objc_getClass("NSFontFamily"), sel_registerName("_familyListingTypefaceName:"));
    if (m) method_setImplementation(m, (IMP)familyWithFace);
}

// The system's font of a size and weight is asked for by every label, and was looked for among all fonts each time:
// 25 ms for a new tab. A font never changes, so it is kept.
static id (*old_system)(id, SEL, CGFloat, CGFloat);

static id systemFont(id self, SEL s, CGFloat size, CGFloat weight) {
    static NSMutableDictionary *kept;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    CGFloat which[2] = {size, weight};
    NSData *key = [NSData dataWithBytes:which length:sizeof which];
    pthread_mutex_lock(&lock);
    id f = [[kept[key] retain] autorelease];
    pthread_mutex_unlock(&lock);
    if (f || !(f = old_system(self, s, size, weight))) return f;
    pthread_mutex_lock(&lock);
    if (!kept) kept = [NSMutableDictionary new];
    if (kept.count > 200) [kept removeAllObjects];
    kept[key] = f;
    pthread_mutex_unlock(&lock);
    return f;
}

__attribute__((constructor)) static void keepSystemFonts(void) {
    Method m = class_getClassMethod(objc_getClass("NSFont"), @selector(systemFontOfSize:weight:));
    if (m) old_system = (void *)method_setImplementation(m, (IMP)systemFont);
}
