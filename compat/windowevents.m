// Which window gets an event: keys go to the key window, and a window with a sheet gets no clicks.
#import "sow.h"
#import <objc/runtime.h>
#import <objc/message.h>

// A panel that opens under a resting pointer is not pointed at until the pointer moves. Without this, the row of Safari's suggestions that
// happens to be there is chosen while typing, and the next letter replaces the address.
static NSPoint gPointer;
static BOOL (*old_pointer)(id, SEL, id);
static BOOL pointer(NSWindow *self, SEL s, id w) {
    NSPoint p = [NSEvent mouseLocation];
    if (NSEqualPoints(p, gPointer) && !self.isKeyWindow) return NO;
    gPointer = p;
    return old_pointer(self, s, w);
}

static void (*old_sendEvent)(NSApplication *, SEL, NSEvent *);
static void sendEvent(NSApplication *self, SEL s, NSEvent *e) {
    NSEventType t = e.type; NSWindow *w = e.window, *key = self.keyWindow;
    if (t == NSEventTypeKeyDown) gPointer = [NSEvent mouseLocation];
    // The window system keeps the keyboard on the window it was on when it was told of a new key window too early.
    if ((t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) && key && w != key && !self.modalWindow)
        e = [NSEvent keyEventWithType:t location:e.locationInWindow modifierFlags:e.modifierFlags timestamp:e.timestamp windowNumber:key.windowNumber context:nil
            characters:e.characters charactersIgnoringModifiers:e.charactersIgnoringModifiers isARepeat:e.isARepeat keyCode:e.keyCode];
    if ((t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown || t == NSEventTypeOtherMouseDown) && w.attachedSheet) { [w.attachedSheet orderFront:nil]; return [w.attachedSheet becomeKeyWindow]; }
    old_sendEvent(self, s, e);
}
// A shortcut goes to the key window, then to the menu, and not to the window behind: otherwise a web page takes Select All from a field in front.
static BOOL press(NSApplication *self, NSEvent *e) { return [self.keyWindow performKeyEquivalent:e] || [self.mainMenu performKeyEquivalent:e]; }
static BOOL shortcut(NSApplication *self, SEL s, NSEvent *e) {
    if (!e.charactersIgnoringModifiers.length) return NO;
    if (press(self, e)) return YES;
    // Command and the = key, without Shift, is also Command and + (Zoom In), as on macOS.
    if (![e.charactersIgnoringModifiers isEqual:@"="] || !(e.modifierFlags & NSEventModifierFlagCommand)) return NO;
    return press(self, [NSEvent keyEventWithType:e.type location:e.locationInWindow modifierFlags:e.modifierFlags timestamp:e.timestamp windowNumber:e.windowNumber context:nil characters:@"+" charactersIgnoringModifiers:@"+" isARepeat:e.isARepeat keyCode:e.keyCode]);
}
// When a sheet that had the keyboard is gone, its window has it again.
static void (*old_endSheet)(NSApplication *, SEL, NSWindow *, NSInteger);
static void endSheet(NSApplication *self, SEL s, NSWindow *sheet, NSInteger code) {
    NSWindow *parent = [[sheet.sheetParent retain] autorelease]; BOOL key = sheet.isKeyWindow || self.keyWindow == parent;
    old_endSheet(self, s, sheet, code);
    if (key && parent.isVisible && !parent.attachedSheet) dispatch_async(dispatch_get_main_queue(), ^{ if (!parent.attachedSheet && (!self.keyWindow || self.keyWindow == sheet || self.keyWindow == self.mainWindow)) [parent makeKeyAndOrderFront:nil]; });
}
// A new sheet asks for the keyboard before the window system has put it on the screen, and that is not always granted.
static void (*old_beginSheet)(NSApplication *, SEL, NSWindow *, NSWindow *, id, SEL, void *);
static void beginSheet(NSApplication *self, SEL s, NSWindow *sheet, NSWindow *parent, id delegate, SEL ended, void *context) {
    old_beginSheet(self, s, sheet, parent, delegate, ended, context);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{ if (parent.attachedSheet == sheet && self.keyWindow == parent) [sheet becomeKeyWindow]; });
}
// Bringing the front window to the front does nothing on macOS. An X window manager raises it a moment later, over a panel that the
// window has opened since: Safari's suggestions after Command-L.
static BOOL isInFront(NSWindow *w) { return w.isVisible && w.isKeyWindow && !w.isMiniaturized && NSApp.isActive && [NSApp orderedWindows].firstObject == w; }
static void (*old_makeKey)(id, SEL);
static void makeKey(NSWindow *self, SEL s) { if (!isInFront(self)) old_makeKey(self, s); }
// Asks each window, front to back or in the program's order, until one answers.
static NSWindow *perform(NSApplication *self, SEL s, SEL what, BOOL inOrder) {
    for (NSWindow *w in inOrder ? self.orderedWindows : self.windows) if ([w respondsToSelector:what] && ((id (*)(id, SEL))objc_msgSend)(w, what)) return w;
    return nil;
}

// A closed document lets go of its window controllers; Darling left them a pointer to the freed document, which crashed Safari when it quit.
static void (*old_closeDocument)(NSDocument *, SEL);
static void closeDocument(NSDocument *self, SEL s) {
    NSArray *controllers = [[self.windowControllers copy] autorelease]; [[self retain] autorelease]; old_closeDocument(self, s);
    for (NSWindowController *c in controllers) if (c.document == self) c.document = nil;
}

// A window that only the program's own list still holds goes away. It leaves the list first: code that runs while it is destroyed asks for all
// windows, and must not get this one.
@interface NSApplication (SOWWindows)
- (void)_setKeyWindow:(NSWindow *)w;
- (void)_setMainWindow:(NSWindow *)w;
- (void)_updateOcclusionState;
@end
static void releaseWindows(NSApplication *self, SEL s) {
    NSMutableArray *all = nil; object_getInstanceVariable(self, "_windows", (void **)&all);
    for (NSInteger i = (NSInteger)all.count - 1; i >= 0; i--) {
        NSWindow *w = i < all.count ? all[i] : nil; if ([w retainCount] != 1) continue;
        if (w == self.keyWindow) [self _setKeyWindow:nil];
        if (w == self.mainWindow) [self _setMainWindow:nil];
        [w retain]; [all removeObjectAtIndex:i]; [w release]; [self _updateOcclusionState];
    }
}

// A window that goes away passes the keyboard on. The window system only does that if it had really given it the keyboard.
static void (*old_order)(NSWindow *, SEL, NSWindowOrderingMode, NSInteger);
static void order(NSWindow *self, SEL s, NSWindowOrderingMode how, NSInteger other) {
    if (how == NSWindowAbove && !other && isInFront(self)) return;
    BOOL key = how == NSWindowOut && NSApp.keyWindow == self && !self.sheetParent; old_order(self, s, how, other);
    if (key) dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *now = NSApp.keyWindow, *next = NSApp.mainWindow; if ((now && now != self) || self.isVisible || NSApp.modalWindow) return;
        if (!next.isVisible || next == self) { next = nil; for (NSWindow *w in NSApp.orderedWindows) if (w.isVisible && w.canBecomeKeyWindow) { next = w; break; } }
        if (now == self) { [NSApp _setKeyWindow:nil]; [self resignKeyWindow]; }  // a browser window doesn't take it from another
        [next.attachedSheet ?: next becomeKeyWindow];
    });
}
// Return presses the first button of an alert and Escape the one called Cancel, unless the app decides otherwise.
static NSButton *(*old_addButton)(NSAlert *, SEL, NSString *, NSInteger);
static NSButton *addButton(NSAlert *self, SEL s, NSString *title, NSInteger code) {
    NSButton *b = old_addButton(self, s, title, code);
    if ([title isEqual:NSLocalizedStringFromTableInBundle(@"Cancel", nil, [NSBundle bundleForClass:[NSAlert class]], nil)]) b.keyEquivalent = @"\033"; else if (self.buttons.count == 1) b.keyEquivalent = @"\r";
    return b;
}
// Periodic events come in every mode of the run loop on a Mac, in Darling only while the mouse is held.
@interface NSEvent (SOWPeriodic) + (void)_periodicEvent:(NSTimer *)t; @end
static NSTimer *periodic;
static void addPeriodic(NSTimer *t) { periodic = [t retain]; for (NSString *m in @[NSRunLoopCommonModes, NSEventTrackingRunLoopMode, NSModalPanelRunLoopMode]) [[NSRunLoop currentRunLoop] addTimer:t forMode:m]; }
static void stopPeriodic(id self, SEL s) { [periodic invalidate]; [periodic release]; periodic = nil; }
static void startPeriodic(id self, SEL s, NSTimeInterval delay, NSTimeInterval period) {
    if (periodic) [NSException raise:NSInternalInconsistencyException format:@"periodic events already enabled"];
    addPeriodic([[[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:delay] interval:period target:self selector:@selector(_periodicEvent:) userInfo:nil repeats:YES] autorelease]);
}
// Before a dialog in a tab shows, like the question whether a site may download, Safari swallows keys for 0.3 seconds. It looks at the clock after
// each event and waits for the next one without a limit. Without the mouse moving there was none, so the dialog never came. Now there are some.
static void (*old_ignoreKeys)(id, SEL);
static void ignoreKeys(id self, SEL s) { BOOL ours = !periodic; if (ours) [NSEvent startPeriodicEventsAfterDelay:0.05 withPeriod:0.05]; old_ignoreKeys(self, s); if (ours) [NSEvent stopPeriodicEvents]; }
// Darling's window looks for an event again when none came before the given time, for ever.
static NSEvent *nextEvent(NSWindow *self, SEL s, NSUInteger mask, NSDate *until, NSString *mode, BOOL take) {
    [[self performSelector:@selector(platformWindow)] performSelector:@selector(captureEvents)]; NSEvent *e;
    do e = [NSApp nextEventMatchingMask:mask untilDate:until inMode:mode dequeue:take]; while (e && !(mask & NSEventMaskFromType(e.type)));
    return e;
}
// Safari doesn't save the place and size of a browser window while it opens, and what allows it again on a Mac never came here.
@interface NSWindowController (SOWFrame) - (void)setFrameAutosaveEnabled:(BOOL)b; @end
static void (*old_showBrowser)(NSWindowController *, SEL, id);
static void showBrowser(NSWindowController *self, SEL s, id sender) { old_showBrowser(self, s, sender); dispatch_async(dispatch_get_main_queue(), ^{ [self setFrameAutosaveEnabled:YES]; }); }
// A page that opens a small window gives the size of the page in it, and WebKit adds what the window has around the page. The page has no size
// yet if the new window was never laid out: such a window became as big as the old one and the asked size together.
static id (*old_hidden)(id, SEL, long, id, id, BOOL, BOOL);
static id hidden(id self, SEL s, long mode, id profile, id configuration, BOOL noSidebar, BOOL small) {
    NSDocument *d = old_hidden(self, s, mode, profile, configuration, noSidebar, small);
    if (small) for (NSWindowController *c in d.windowControllers) [c.window layoutIfNeeded];
    return d;
}
__attribute__((constructor)) static void install(void) {
    Method h = class_getInstanceMethod(objc_getClass("BrowserDocumentController"), sel_registerName("createHiddenEmptyBrowserDocumentWithBrowsingMode:profileIdentifier:configuration:suppressSidebar:isPopupWindow:"));
    if (h) old_hidden = (void *)method_setImplementation(h, (IMP)hidden);
    Method b = class_getInstanceMethod(objc_getClass("BrowserWindowController"), @selector(showWindow:)); if (b) old_showBrowser = (void *)method_setImplementation(b, (IMP)showBrowser);
    method_setImplementation(class_getInstanceMethod([NSApplication class], sel_registerName("_checkForReleasedWindows")), (IMP)releaseWindows);
    method_setImplementation(class_getInstanceMethod([NSApplication class], @selector(makeWindowsPerform:inOrder:)), (IMP)perform);
    old_closeDocument = (void *)method_setImplementation(class_getInstanceMethod([NSDocument class], @selector(close)), (IMP)closeDocument);
    Method m = class_getInstanceMethod([NSApplication class], @selector(sendEvent:)); old_sendEvent = (void *)method_setImplementation(m, (IMP)sendEvent);
    if ((m = class_getInstanceMethod(objc_getClass("AlertDialogViewController"), sel_registerName("_ignoreKeyPressesIfNecessary")))) old_ignoreKeys = (void *)method_setImplementation(m, (IMP)ignoreKeys);
    method_setImplementation(class_getClassMethod([NSEvent class], @selector(startPeriodicEventsAfterDelay:withPeriod:)), (IMP)startPeriodic);
    method_setImplementation(class_getClassMethod([NSEvent class], @selector(stopPeriodicEvents)), (IMP)stopPeriodic);
    method_setImplementation(class_getInstanceMethod([NSWindow class], @selector(nextEventMatchingMask:untilDate:inMode:dequeue:)), (IMP)nextEvent);
    m = class_getInstanceMethod([NSWindow class], @selector(orderWindow:relativeTo:)); old_order = (void *)method_setImplementation(m, (IMP)order);
    m = class_getInstanceMethod([NSApplication class], @selector(endSheet:returnCode:)); old_endSheet = (void *)method_setImplementation(m, (IMP)endSheet);
    m = class_getInstanceMethod([NSApplication class], @selector(beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:)); old_beginSheet = (void *)method_setImplementation(m, (IMP)beginSheet);
    if ((m = class_getInstanceMethod([NSAlert class], sel_registerName("_addButtonWithTitle:returnCode:")))) old_addButton = (void *)method_setImplementation(m, (IMP)addButton);
    if ((m = class_getInstanceMethod([NSApplication class], sel_registerName("_performKeyEquivalent:")))) method_setImplementation(m, (IMP)shortcut);
    if ((m = class_getInstanceMethod([NSWindow class], @selector(makeKeyWindow)))) old_makeKey = (void *)method_setImplementation(m, (IMP)makeKey);
    if ((m = class_getInstanceMethod([NSWindow class], sel_registerName("platformWindowSetCursorEvent:")))) old_pointer = (void *)method_setImplementation(m, (IMP)pointer);
}
