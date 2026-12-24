// mailto: and tel: links. Safari first asks for the program that opens them and gives up without one; Windows has it,
// so name one here and hand the address to -[NSWorkspace openURL:], which passes it on (native/appkit/Explorer.m).
#include "interpose.h"
#import "sow.h"
#import <objc/runtime.h>
#import <CoreServices/CoreServices.h>

static BOOL outside(NSURL *u) {
    NSString *s = [[u scheme] lowercaseString];
    return [s isEqual:@"mailto"] || [s isEqual:@"tel"];
}

CFURLRef SOWProgramForLink(CFURLRef u) {
    return u && outside((NSURL *)u)
               ? CFURLCreateWithFileSystemPath(NULL, CFSTR("/System/Applications/Mail.app"), kCFURLPOSIXPathStyle, true)
               : NULL;
}

static BOOL give(NSURL *u) {
    if (!outside(u)) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [[NSWorkspace sharedWorkspace] openURL:u]; });
    return YES;
}

static OSStatus forURL(CFURLRef u, LSRolesMask r, FSRef *f, CFURLRef *out) {
    CFURLRef a = SOWProgramForLink(u);
    if (!a) return LSGetApplicationForURL(u, r, f, out);
    if (out)
        *out = a;
    else
        CFRelease(a);
    return 0;
}

static CFArrayRef allFor(CFURLRef u, LSRolesMask r) {
    CFURLRef a = SOWProgramForLink(u);
    return a ? (CFArrayRef)[[NSArray alloc] initWithObjects:[(id)a autorelease], nil]
             : LSCopyApplicationURLsForURL(u, r);
}

static OSStatus openSpec(const LSLaunchURLSpec *s, CFURLRef *out) {
    if (s && s->itemURLs && CFArrayGetCount(s->itemURLs) == 1 && give([(NSArray *)s->itemURLs objectAtIndex:0])) {
        if (out) *out = NULL;
        return 0;
    }
    return LSOpenFromURLSpec(s, out);
}

INTERPOSE(forURL, LSGetApplicationForURL);
INTERPOSE(allFor, LSCopyApplicationURLsForURL);
INTERPOSE(openSpec, LSOpenFromURLSpec);

static id (*old_for)(id, SEL, NSURL *);

static id programFor(id self, SEL s, NSURL *u) {
    CFURLRef a = SOWProgramForLink((CFURLRef)u);
    return a ? [(id)a autorelease] : old_for(self, s, u);
}

static void (*old_one)(id, SEL, NSURL *, id, void (^)(id, NSError *));

static void one(id self, SEL s, NSURL *u, id c, void (^done)(id, NSError *)) {
    if (!give(u)) return old_one(self, s, u, c, done);
    if (done) done(nil, nil);
}

static void (*old_many)(id, SEL, NSArray *, NSURL *, id, void (^)(id, NSError *));

static void many(id self, SEL s, NSArray *l, NSURL *a, id c, void (^done)(id, NSError *)) {
    if (l.count != 1 || !give(l[0])) return old_many(self, s, l, a, c, done);
    if (done) done(nil, nil);
}

static id (*old_syncOpen)(id, SEL, NSArray *, NSURL *, NSUInteger, id, NSError **);

static id syncOpen(id self, SEL s, NSArray *l, NSURL *a, NSUInteger o, id c, NSError **e) {
    return l.count == 1 && give(l[0]) ? [NSRunningApplication currentApplication]
                                      : old_syncOpen(self, s, l, a, o, c, e);
}

// An alert has the program's picture unless it is given another.
static id (*old_alert)(id, SEL);

static id alert(id self, SEL s) {
    self = old_alert(self, s);
    NSImage *i = [NSApp applicationIconImage];
    if (i) [self setIcon:i];
    return self;
}

// A question under the toolbar (location, pop-ups, camera) greys its buttons out for half a second. Here the timer
// that ends this did not start before the first click, which was lost.
static void (*old_question)(id, SEL, id, id);

static void question(id self, SEL s, id window, id done) {
    old_question(self, s, window, done);
    SEL t = sel_registerName("_restartEnableButtonsTimer");
    if ([self respondsToSelector:t]) dispatch_async(dispatch_get_main_queue(), ^{ [self performSelector:t]; });
}

__attribute__((constructor)) static void SOWInstallLinks(void) {
    Class c = objc_getClass("MacWorkspace") ?: objc_getClass("NSWorkspace");
    Method m;
#define H(c, s, f)                                                                          \
    do {                                                                                    \
        m = class_getInstanceMethod(c, sel_registerName(s));                                \
        if (m) {                                                                            \
            old_##f = (void *)method_getImplementation(m);                                  \
            class_replaceMethod(c, sel_registerName(s), (IMP)f, method_getTypeEncoding(m)); \
        }                                                                                   \
    } while (0)
    H(c, "openURL:configuration:completionHandler:", one);
    H(c, "openURLs:withApplicationAtURL:configuration:completionHandler:", many);
    H(c, "openURLs:withApplicationAtURL:options:configuration:error:", syncOpen);
#undef H
    m = class_getInstanceMethod(c, sel_registerName("URLForApplicationToOpenURL:"));
    if (m) {
        old_for = (void *)method_getImplementation(m);
        class_replaceMethod(c, method_getName(m), (IMP)programFor, "@@:@");
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        Method q = class_getInstanceMethod(objc_getClass("Alert"), @selector(beginSheetModalForWindow:
                                                                                    completionHandler:));
        if (q) {
            old_question = (void *)method_getImplementation(q);
            class_replaceMethod(objc_getClass("Alert"), method_getName(q), (IMP)question, method_getTypeEncoding(q));
        }
    });
    c = objc_getClass("NSAlert");
    m = class_getInstanceMethod(c, @selector(init));
    if (m) {
        old_alert = (void *)method_getImplementation(m);
        class_replaceMethod(c, @selector(init), (IMP)alert, "@@:");
    }
}
