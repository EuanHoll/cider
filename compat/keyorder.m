// Keys stay in the order in which they were typed. A page sees a shortcut first and gives it back if it has no use
// for it; only then Safari acts on it, and its find bar takes the keyboard still later. Letters typed meanwhile went
// to the page too, came back one by one and got between newer
// ones: "hello" became "leohl". Here they wait until the shortcut has done its work.
#import "sow.h"
#import <objc/runtime.h>
#include <QuartzCore/CABase.h>

@interface NSObject (SOWPage)
- (void)_evaluateJavaScriptWithoutUserGesture:(NSString *)s completionHandler:(void (^)(id, NSError *))done;
@end

@interface NSApplication (SOWCurrent)
- (void)_setCurrentEvent:(NSEvent *)e;
@end

// sent: keys the page has not given back
static NSEvent *shortcut;
static NSMutableArray *held;
static NSTimer *look;
static NSHashTable *sent;

// back: the shortcut came back; asks: answers of the page to wait for
static BOOL back;
static int asks;
static double until;
static NSWindow *window;
static id page;

static BOOL isKey(NSEvent *e) { return e.type == NSKeyDown || e.type == NSKeyUp || e.type == NSFlagsChanged; }

static NSView *pageOf(NSEvent *e) {
    static Class c;
    if (!c) c = objc_getClass("WKWebView");
    id r = e.window.firstResponder;
    return c && [r isKindOfClass:c] ? r : nil;
}

// A page that uses the shortcut itself never gives it back. It answers this after the keys it was sent before.
static void ask(id p, NSEvent *e, BOOL after) {
    if (![p respondsToSelector:@selector(_evaluateJavaScriptWithoutUserGesture:completionHandler:)]) {
        asks = 0;
        return;
    }
    [p _evaluateJavaScriptWithoutUserGesture:@"0"
                           completionHandler:^(id r, NSError *x) {
                               if (shortcut != e || back != after) return;
                               if (--asks > 0) ask(p, e, after);
                           }];
}

static void finish(void) {
    [shortcut release];
    shortcut = nil;
    [window release];
    window = nil;
    [page release];
    page = nil;
}

static void pass(void) {
    if (shortcut) {
        BOOL find = [[shortcut.charactersIgnoringModifiers lowercaseString] isEqual:@"f"];
        if (CACurrentMediaTime() < until && (back ? window.firstResponder == page && (find || asks > 0) : asks > 0))
            return;
        if (!back) [sent addObject:shortcut];
        finish();
    }
    while (held.count && !shortcut) {
        NSEvent *e = [[held[0] retain] autorelease];
        [held removeObjectAtIndex:0];
        if ([NSApp respondsToSelector:@selector(_setCurrentEvent:)]) [NSApp _setCurrentEvent:e];
        objc_setAssociatedObject(e, &held, @YES, OBJC_ASSOCIATION_RETAIN);
        [NSApp sendEvent:e];
    }
    if (!shortcut && !held.count) {
        [look invalidate];
        look = nil;
    }
}

static void (*old_send)(NSApplication *, SEL, NSEvent *);

static void sendKeys(NSApplication *self, SEL s, NSEvent *e) {
    if (!isKey(e)) return old_send(self, s, e);
    // Given back: Safari acts on it, and the page on what Safari asks of it, like pasting
    if (e == shortcut) {
        old_send(self, s, e);
        if (e == shortcut) {
            back = YES;
            until = CACurrentMediaTime() + 0.6;
            asks = 2;
            ask(page, e, YES);
        }
        return;
    }
    BOOL returned = [sent containsObject:e], mine = objc_getAssociatedObject(e, &held) != nil;
    objc_setAssociatedObject(e, &held, nil, OBJC_ASSOCIATION_RETAIN);
    if (returned) {
        [sent removeObject:e];
    } else if (!mine && (shortcut || held.count)) {
        [held addObject:e];
        return;
    }
    NSView *p = e.type == NSKeyDown && !returned ? pageOf(e) : nil;
    if (p) {
        if (!sent) {
            sent = [[NSHashTable weakObjectsHashTable] retain];
            held = [NSMutableArray new];
        }
        if (e.modifierFlags & NSCommandKeyMask && !shortcut) {
            shortcut = [e retain];
            window = [e.window retain];
            page = [p retain];
            back = NO;
            asks = 6 + 2 * MIN((int)sent.allObjects.count, 8);
            until = CACurrentMediaTime() + 3;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (shortcut == e && !back) ask(p, e, NO);
            });
            if (!look) {
                look = [NSTimer timerWithTimeInterval:0.01 repeats:YES block:^(NSTimer *t) { pass(); }];
                [[NSRunLoop mainRunLoop] addTimer:look forMode:NSRunLoopCommonModes];
            }
        } else {
            [sent addObject:e];
        }
    }
    old_send(self, s, e);
}

__attribute__((constructor)) static void install(void) {
    if (getenv("SOW_SERVICE")) return;
    Method m = class_getInstanceMethod([NSApplication class], @selector(sendEvent:));
    if (m) old_send = (void *)method_setImplementation(m, (IMP)sendKeys);
}
