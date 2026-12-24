// More than one monitor. Darling never says that a window came to another screen: WebKit went on with the first one's
// size and refresh rate, so pages that go by the screen (Netflix) were laid out for the wrong one. And Safari opens
// its first window on the main screen, where a Mac starts; on Windows a program comes back where it was.
#import "sow.h"

static const char Screen;
static NSString *const LastScreen = @"CiderLastScreen";
static BOOL opened;

static void look(NSWindow *w) {
    NSScreen *now = w.screen;
    NSNumber *n = now.deviceDescription[@"NSScreenNumber"], *was = objc_getAssociatedObject(w, &Screen);
    if (!n || !w.isVisible) return;
    BOOL browser = [w isKindOfClass:objc_getClass("BrowserWindow")];
    if (![n isEqual:was]) {
        objc_setAssociatedObject(w, &Screen, n, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeScreenNotification object:w];
    }
    if (!browser) return;
    opened = YES;
    NSString *frame = NSStringFromRect(now.frame);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    // The file is for Safari.exe's note
    if (w.isKeyWindow && ![frame isEqual:[d stringForKey:LastScreen]]) {
        [d setObject:frame forKey:LastScreen];
        [frame writeToFile:@"/private/var/db/cider-screen" atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    }
}

// The screen with the window in use. Before there is one: where the last was. Safari looks up the place it kept for
// that screen.
static NSScreen *(*old_main)(id, SEL);

static NSScreen *mainScreen(id self, SEL s) {
    if (!opened) {
        NSString *last = [[NSUserDefaults standardUserDefaults] stringForKey:LastScreen];
        for (NSScreen *x in last ? [NSScreen screens] : nil)
            if ([NSStringFromRect(x.frame) isEqual:last]) return x;
    }
    return old_main(self, s);
}

__attribute__((constructor)) static void SOWInstallScreens(void) {
    if (!objc_getClass("BrowserWindow")) return;
    for (NSString *n in
         @[ NSWindowDidMoveNotification, NSWindowDidResizeNotification, NSWindowDidBecomeKeyNotification ]) {
        [[NSNotificationCenter defaultCenter] addObserverForName:n
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification *x) { look(x.object); }];
    }
    Method m = class_getClassMethod(objc_getClass("NSScreen"), @selector(mainScreen));
    if (m) old_main = (void *)method_setImplementation(m, (IMP)mainScreen);
}
