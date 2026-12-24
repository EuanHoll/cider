// Test aids for pages, with SOW_UI=1: "js CODE" (uitest.m) runs a line in the front page and logs what comes out;
// what pages write to their console goes to the log. SOW_SCRIPT=FILE (a Mac path) runs in every page before its own
// scripts.
#import "sow.h"
#include <objc/runtime.h>

@interface NSObject (SOWPageTest)
- (void)_evaluateJavaScriptWithoutUserGesture:(NSString *)s completionHandler:(void (^)(id, NSError *))done;
- (void)_setLogsPageMessagesToSystemConsoleEnabled:(BOOL)on;
- (id)preferences;
- (id)configuration;
- (id)userContentController;
- (void)addUserScript:(id)s;
- (id)initWithSource:(NSString *)s injectionTime:(NSInteger)t forMainFrameOnly:(BOOL)m;
@end

static NSView *front(NSView *v) {
    if (v.isHiddenOrHasHiddenAncestor) return nil;
    if ([v isKindOfClass:objc_getClass("WKWebView")]) return v;
    for (NSView *s in v.subviews) {
        NSView *r = front(s);
        if (r) return r;
    }
    return nil;
}

NSString *SOWPageScript(NSString *code) {
    for (NSWindow *w in NSApp.orderedWindows) {
        NSView *v = w.visible ? front(w.contentView) : nil;
        if (!v) continue;
        [v _evaluateJavaScriptWithoutUserGesture:code
                               completionHandler:^(id r, NSError *e) {
                                   fprintf(stderr, "[js] %s\n", (e ? e.description : [r description] ?: @"nothing").UTF8String);
                               }];
        return @"ok";
    }
    return @"no page";
}

static id (*old_init)(id, SEL, NSRect, id);

static id init(id self, SEL s, NSRect r, id configuration) {
    id p = [configuration preferences];
    if ([p respondsToSelector:@selector(_setLogsPageMessagesToSystemConsoleEnabled:)])
        [p _setLogsPageMessagesToSystemConsoleEnabled:YES];
    const char *c = getenv("SOW_SCRIPT");
    if (c) {
        id u = [[objc_getClass("WKUserScript") alloc]
              initWithSource:[NSString stringWithContentsOfFile:@(c) encoding:NSUTF8StringEncoding error:NULL] ?: @""
               injectionTime:0
            forMainFrameOnly:NO];
        [[configuration userContentController] addUserScript:u];
        [u release];
    }
    return old_init(self, s, r, configuration);
}

__attribute__((constructor)) static void start(void) {
    if (!getenv("SOW_UI")) return;
    Method m = class_getInstanceMethod(objc_getClass("WKWebView"), @selector(initWithFrame:configuration:));
    if (m) old_init = (void *)method_setImplementation(m, (IMP)init);
}
