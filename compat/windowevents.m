// Which window gets an event: keys go to the key window, and a window with a sheet gets no clicks.
#import "sow.h"
#import <objc/runtime.h>
#import <objc/message.h>

// A panel that opens under a resting pointer is not pointed at until the pointer moves. Without this, the row of
// Safari's suggestions that happens to be there is chosen while typing, and the next letter replaces the address.
static NSPoint gPointer;
static BOOL (*old_pointer)(id, SEL, id);
// While a button is held, tracking areas hear nothing (unless they ask for it), and moves go only to areas under the
// pointer. Darling told all of them about every move; WebKit takes such a move, which has no button, for the end of
// the pull, so pulling over text selected nothing.
static BOOL asking, pulling;
static NSPoint inWindow;
static NSTrackingAreaOptions (*old_options)(id, SEL);
static void (*old_inside)(id, SEL, BOOL);

static NSTrackingAreaOptions areaOptions(NSTrackingArea *self, SEL s) {
    NSTrackingAreaOptions o = old_options(self, s);
    if (!asking || ![NSThread isMainThread]) return o;
    if (pulling && !(o & NSTrackingEnabledDuringMouseDrag))
        return o & ~(NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingCursorUpdate);
    if (o & NSTrackingMouseMoved && (pulling || !NSPointInRect(inWindow, ((NSRect (*)(id, SEL))objc_msgSend_stret)(
                                                                             self, sel_registerName("_rectInWindow")))))
        o &= ~NSTrackingMouseMoved;
    return o;
}

static void areaInside(NSTrackingArea *self, SEL s, BOOL inside) {
    // Told when the button is up
    if (asking && pulling && [NSThread isMainThread] &&
        !(old_options(self, @selector(options)) & NSTrackingEnabledDuringMouseDrag))
        return;
    old_inside(self, s, inside);
}

// The moves that Darling makes for them say nothing about how far. WebKit reads a picture's text only when the
// pointer really moved, and pages ask too (movementX).
static CGFloat farX, farY;
static id (*old_mouse)(id, SEL, NSEventType, NSPoint, NSUInteger, NSTimeInterval, NSInteger, id, NSInteger, NSInteger,
                       float);

@interface NSObject (SOWTurns)
- (void)goBackInWindow:(id)x;
- (void)goForwardInWindow:(id)x;
- (void)reloadObeyingUnifiedField:(id)x;
@end

@interface NSEvent (SOWMoved)
- (void)_setDeltaX:(CGFloat)x deltaY:(CGFloat)y;
@end

static id mouse(id self, SEL s, NSEventType t, NSPoint p, NSUInteger keys, NSTimeInterval when, NSInteger window,
                id context, NSInteger n, NSInteger clicks, float pressure) {
    id e = old_mouse(self, s, t, p, keys, when, window, context, n, clicks, pressure);
    if (asking && t == NSEventTypeMouseMoved && [NSThread isMainThread]) [e _setDeltaX:farX deltaY:farY];
    return e;
}

static BOOL pointer(NSWindow *self, SEL s, id w) {
    NSPoint p = [NSEvent mouseLocation];
    static NSPoint last;
    static CGFloat restX, restY;
    static BOOL known;
    if (known) {
        restX += p.x - last.x;
        restY += last.y - p.y;
    }
    known = YES;
    last = p;
    // Whole points, as from the Mac; what is over counts for the next move
    farX = trunc(restX);
    farY = trunc(restY);
    restX -= farX;
    restY -= farY;
    if (NSEqualPoints(p, gPointer) && !self.isKeyWindow) return NO;
    gPointer = p;
    BOOL before = asking, held = pulling;
    asking = YES;
    pulling = [NSEvent pressedMouseButtons] != 0;
    inWindow = [self mouseLocationOutsideOfEventStream];
    BOOL set = old_pointer(self, s, w);
    asking = before;
    pulling = held;
    return set;
}

// While an edge is pulled each new size asked anew whether the window may have it at all, by a solution of all its
// constraints that took longer than the layout itself. The answer is yes as long as nobody makes it tiny, which
// Windows prevents (WM_GETMINMAXINFO). So it is asked ten times a second, and once more when the edge is let go.
static void (*old_fit)(NSWindow *, SEL), (*old_endSizing)(NSWindow *, SEL, id);

static void fit(NSWindow *self, SEL s) {
    static NSTimeInterval last;
    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    if (self.inLiveResize && now - last < .1) return [self updateConstraintsIfNeeded];
    last = now;
    old_fit(self, s);
}

extern double SOWPulled;

// And all is laid out with care (linear.h)
static void endSizing(NSWindow *self, SEL s, id window) {
    old_endSizing(self, s, window);
    SOWPulled = 0;
    (self.contentView.superview ?: self.contentView).needsLayout = YES;
    [self setViewsNeedDisplay:YES];
}

void SOWEndToolTip(void);
static void (*old_sendEvent)(NSApplication *, SEL, NSEvent *);

static void sendEvent(NSApplication *self, SEL s, NSEvent *e) {
    NSEventType t = e.type;
    NSWindow *w = e.window, *key = self.keyWindow;
    if (t == NSEventTypeKeyDown) gPointer = [NSEvent mouseLocation];
    if (t == NSEventTypeKeyDown || t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown ||
        t == NSEventTypeOtherMouseDown || t == NSEventTypeScrollWheel)
        SOWEndToolTip();
    // F11: full screen, as in Windows' browsers
    if ((t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) && e.keyCode == 103 &&
        [key isKindOfClass:objc_getClass("BrowserWindow")] && !key.attachedSheet) {
        if (t == NSEventTypeKeyDown && !e.isARepeat) [key toggleFullScreen:nil];
        return;
    }
    // A question on the window (may this page know where you are?) has the keyboard. Whoever types an address over it
    // must not say Allow with the Return after it, and "Open Location" waits, or its list lies there and takes
    // nothing.
    if (t == NSEventTypeKeyDown && (key.sheetParent || (key && key == self.modalWindow)) &&
        (key.firstResponder == key || [key.firstResponder isKindOfClass:[NSButton class]])) {
        static NSTimeInterval typed;
        NSString *c = e.charactersIgnoringModifiers;
        unichar k = c.length ? [c characterAtIndex:0] : 0;
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        BOOL command = (e.modifierFlags & NSEventModifierFlagCommand) != 0;
        if (command && (k == 'l' || k == 'L')) return;
        if (!command && k > ' ' && k < 0xf700 && k != 127) {
            typed = now;
        } else if ((k == '\r' || k == 3) && now - typed < 2) {
            typed = now;
            return;
        }
    }
    // The mouse's buttons for back and forward, and Alt with an arrow, which arrives as one of them (window.cpp). F5
    // loads the page again.
    if ([(t == NSEventTypeOtherMouseDown || t == NSEventTypeOtherMouseUp ? w : key)
            isKindOfClass:objc_getClass("BrowserWindow")] &&
        !w.attachedSheet) {
        BOOL turn = (t == NSEventTypeOtherMouseDown || t == NSEventTypeOtherMouseUp) &&
                    (e.buttonNumber == 3 || e.buttonNumber == 4),
             again = (t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) && e.keyCode == 96;
        if (turn && t == NSEventTypeOtherMouseDown) {
            [self sendAction:e.buttonNumber == 3 ? @selector(goBackInWindow:) : @selector(goForwardInWindow:)
                          to:nil
                        from:nil];
        }
        if (again && t == NSEventTypeKeyDown && !e.isARepeat)
            [self sendAction:@selector(reloadObeyingUnifiedField:) to:nil from:nil];
        if (turn || again) return;
    }
    // The window system keeps the keyboard on the window it was on when it was told of a new key window too early.
    if ((t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) && key && w != key && !self.modalWindow) {
        e = [NSEvent keyEventWithType:t
                               location:e.locationInWindow
                          modifierFlags:e.modifierFlags
                              timestamp:e.timestamp
                           windowNumber:key.windowNumber
                                context:nil
                             characters:e.characters
            charactersIgnoringModifiers:e.charactersIgnoringModifiers
                              isARepeat:e.isARepeat
                                keyCode:e.keyCode];
    }
    if ((t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown || t == NSEventTypeOtherMouseDown) &&
        w.attachedSheet) {
        [w.attachedSheet orderFront:nil];
        return [w.attachedSheet becomeKeyWindow];
    }
    old_sendEvent(self, s, e);
}

// Home and End in a page without a field: it hands the key back, and the window gets it. The page then goes to its
// start or end.
@interface NSObject (SOWEnds)
- (void)scrollToBeginningOfDocument:(id)x;
- (void)scrollToEndOfDocument:(id)x;
@end
static void (*old_keyDown)(id, SEL, NSEvent *);

static void keyDown(NSWindow *self, SEL s, NSEvent *e) {
    SEL go = e.keyCode == 115   ? @selector(scrollToBeginningOfDocument:)
             : e.keyCode == 119 ? @selector(scrollToEndOfDocument:)
                                : NULL;
    id v = self.firstResponder;
    if (go && [v isKindOfClass:objc_getClass("WKWebView")] && [v respondsToSelector:go])
        [v performSelector:go withObject:nil];
    else
        old_keyDown(self, s, e);
}

// A shortcut goes to the key window, then to the menu, and not to the window behind: otherwise a web page takes
// Select All from a field in front.
static BOOL press(NSApplication *self, NSEvent *e) {
    return [self.keyWindow performKeyEquivalent:e] || [self.mainMenu performKeyEquivalent:e];
}

static BOOL shortcut(NSApplication *self, SEL s, NSEvent *e) {
    if (!e.charactersIgnoringModifiers.length) return NO;
    if (press(self, e)) return YES;
    // Safari names some shortcuts by the character without Shift (Command-Shift-\\ for the overview of tabs), and the
    // key with Shift is another one.
    static NSString *const over = @"|{}:\"<>?~", *const under = @"\\[];',./`";
    NSRange r = [over rangeOfString:e.charactersIgnoringModifiers];
    if (r.length && e.modifierFlags & NSEventModifierFlagCommand && e.modifierFlags & NSEventModifierFlagShift) {
        NSString *c = [under substringWithRange:NSMakeRange(r.location, 1)];
        return [self.mainMenu performKeyEquivalent:[NSEvent keyEventWithType:e.type
                                                                          location:e.locationInWindow
                                                                     modifierFlags:e.modifierFlags
                                                                         timestamp:e.timestamp
                                                                      windowNumber:e.windowNumber
                                                                           context:nil
                                                                        characters:c
                                                       charactersIgnoringModifiers:c
                                                                         isARepeat:e.isARepeat
                                                                           keyCode:e.keyCode]];
    }
    // Command and the = key, without Shift, is also Command and + (Zoom In), as on macOS.
    if (![e.charactersIgnoringModifiers isEqual:@"="] || !(e.modifierFlags & NSEventModifierFlagCommand)) return NO;
    return press(self, [NSEvent keyEventWithType:e.type
                                              location:e.locationInWindow
                                         modifierFlags:e.modifierFlags
                                             timestamp:e.timestamp
                                          windowNumber:e.windowNumber
                                               context:nil
                                            characters:@"+"
                           charactersIgnoringModifiers:@"+"
                                             isARepeat:e.isARepeat
                                               keyCode:e.keyCode]);
}

// A shortcut nobody has a use for is no text. Darling typed its character, and the address field then had a list of
// suggestions for "|".
static void (*old_insert)(NSTextView *, SEL, id, NSRange), (*old_insertOld)(NSTextView *, SEL, id);

static BOOL unused(id text) {
    NSEvent *e = [NSApp currentEvent];
    return e.type == NSEventTypeKeyDown &&
           (e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption)) == NSEventModifierFlagCommand &&
           [text isKindOfClass:[NSString class]] && [text isEqual:e.characters];
}

static void insert(NSTextView *self, SEL s, id text, NSRange r) {
    if (!unused(text)) old_insert(self, s, text, r);
}

static void insertOld(NSTextView *self, SEL s, id text) {
    if (!unused(text)) old_insertOld(self, s, text);
}

// When a sheet that had the keyboard is gone, its window has it again.
static void (*old_endSheet)(NSApplication *, SEL, NSWindow *, NSInteger);

static void endSheet(NSApplication *self, SEL s, NSWindow *sheet, NSInteger code) {
    NSWindow *parent = [[sheet.sheetParent retain] autorelease];
    BOOL key = sheet.isKeyWindow || self.keyWindow == parent;
    old_endSheet(self, s, sheet, code);
    if (key && parent.isVisible && !parent.attachedSheet) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!parent.attachedSheet &&
                (!self.keyWindow || self.keyWindow == sheet || self.keyWindow == self.mainWindow))
                [parent makeKeyAndOrderFront:nil];
        });
    }
}

// A new sheet asks for the keyboard before the window system has put it on the screen, and that is not always
// granted.
static void (*old_beginSheet)(NSApplication *, SEL, NSWindow *, NSWindow *, id, SEL, void *);

static void beginSheet(NSApplication *self, SEL s, NSWindow *sheet, NSWindow *parent, id delegate, SEL ended,
                       void *context) {
    old_beginSheet(self, s, sheet, parent, delegate, ended, context);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{
        if (parent.attachedSheet == sheet && self.keyWindow == parent) [sheet becomeKeyWindow];
    });
}

// Bringing the front window to the front does nothing on macOS. An X window manager raises it a moment later, over a
// panel that the window has opened since: Safari's suggestions after Command-L.
static BOOL isInFront(NSWindow *w) {
    return w.isVisible && w.isKeyWindow && !w.isMiniaturized && NSApp.isActive &&
           [NSApp orderedWindows].firstObject == w;
}

static void (*old_makeKey)(id, SEL);

static void makeKey(NSWindow *self, SEL s) {
    if (!isInFront(self)) old_makeKey(self, s);
}

// Asks each window, front to back or in the program's order, until one answers.
static NSWindow *perform(NSApplication *self, SEL s, SEL what, BOOL inOrder) {
    for (NSWindow *w in inOrder ? self.orderedWindows : self.windows)
        if ([w respondsToSelector:what] && ((id (*)(id, SEL))objc_msgSend)(w, what)) return w;
    return nil;
}

// A closed document lets go of its window controllers; Darling left them a pointer to the freed document, which
// crashed Safari when it quit.
static void (*old_closeDocument)(NSDocument *, SEL);

static void closeDocument(NSDocument *self, SEL s) {
    NSArray *controllers = [[self.windowControllers copy] autorelease];
    [[self retain] autorelease];
    old_closeDocument(self, s);
    for (NSWindowController *c in controllers)
        if (c.document == self) c.document = nil;
}

// A window that only the program's own list still holds goes away. It leaves the list first: code that runs while it
// is destroyed asks for all windows, and must not get this one.
@interface NSApplication (SOWWindows)
- (void)_setKeyWindow:(NSWindow *)w;
- (void)_setMainWindow:(NSWindow *)w;
- (void)_updateOcclusionState;
@end

@interface NSView (SOWWindows)
- (void)_setWindow:(NSWindow *)w;
@end

// The views leave the window while it is whole. Darling moves them out when the program's part of the window is gone
// already, and a page that leaves a window still asks it: "Merge All Windows" ended Safari.
static void emptyWindow(NSWindow *w) {
    NSView *top = w.contentView;
    while (top.superview)
        top = top.superview;
    [top _setWindow:nil];
}

static void releaseWindows(NSApplication *self, SEL s) {
    NSMutableArray *all = nil;
    object_getInstanceVariable(self, "_windows", (void **)&all);
    for (NSInteger i = (NSInteger)all.count - 1; i >= 0; i--) {
        NSWindow *w = i < all.count ? all[i] : nil;
        if ([w retainCount] != 1) continue;
        if (w == self.keyWindow) [self _setKeyWindow:nil];
        if (w == self.mainWindow) [self _setMainWindow:nil];
        [w retain];
        [all removeObjectAtIndex:i];
        if ([w retainCount] == 1) emptyWindow(w);
        [w release];
        [self _updateOcclusionState];
    }
}

// A window that goes away passes the keyboard on. The window system only does that if it had really given it the
// keyboard.
static void (*old_order)(NSWindow *, SEL, NSWindowOrderingMode, NSInteger);

static void order(NSWindow *self, SEL s, NSWindowOrderingMode how, NSInteger other) {
    if (how == NSWindowAbove && !other && isInFront(self)) return;
    BOOL key = how == NSWindowOut && NSApp.keyWindow == self && !self.sheetParent;
    old_order(self, s, how, other);
    if (key) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSWindow *now = NSApp.keyWindow, *next = NSApp.mainWindow;
            if ((now && now != self) || self.isVisible || NSApp.modalWindow) return;
            if (!next.isVisible || next == self) {
                next = nil;
                for (NSWindow *w in NSApp.orderedWindows) {
                    if (w.isVisible && w.canBecomeKeyWindow) {
                        next = w;
                        break;
                    }
                }
            }
            // A browser window doesn't take it from another
            if (now == self) {
                [NSApp _setKeyWindow:nil];
                [self resignKeyWindow];
            }
            [next.attachedSheet ?: next becomeKeyWindow];
        });
    }
}

// Return presses the first button of an alert and Escape the one called Cancel, unless the app decides otherwise.
static NSButton *(*old_addButton)(NSAlert *, SEL, NSString *, NSInteger);

static NSButton *addButton(NSAlert *self, SEL s, NSString *title, NSInteger code) {
    NSButton *b = old_addButton(self, s, title, code);
    if ([title
            isEqual:NSLocalizedStringFromTableInBundle(@"Cancel", nil, [NSBundle bundleForClass:[NSAlert class]], nil)])
        b.keyEquivalent = @"\033";
    else if (self.buttons.count == 1)
        b.keyEquivalent = @"\r";
    return b;
}

// Periodic events come in every mode of the run loop on a Mac, in Darling only while the mouse is held.
@interface NSEvent (SOWPeriodic)
+ (void)_periodicEvent:(NSTimer *)t;
@end
static NSTimer *periodic;

static void addPeriodic(NSTimer *t) {
    periodic = [t retain];
    for (NSString *m in @[ NSRunLoopCommonModes, NSEventTrackingRunLoopMode, NSModalPanelRunLoopMode ])
        [[NSRunLoop currentRunLoop] addTimer:t forMode:m];
}

static void stopPeriodic(id self, SEL s) {
    [periodic invalidate];
    [periodic release];
    periodic = nil;
}

static void startPeriodic(id self, SEL s, NSTimeInterval delay, NSTimeInterval period) {
    if (periodic) [NSException raise:NSInternalInconsistencyException format:@"periodic events already enabled"];
    addPeriodic([[[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:delay]
                                          interval:period
                                            target:self
                                          selector:@selector(_periodicEvent:)
                                          userInfo:nil
                                           repeats:YES] autorelease]);
}

// Before a dialog in a tab shows, like the question whether a site may download, Safari swallows keys for 0.3
// seconds. It looks at the clock after each event and waits for the next one without a limit. Without the mouse
// moving there was none, so the dialog never came. Now there are some.
static void (*old_ignoreKeys)(id, SEL);

static void ignoreKeys(id self, SEL s) {
    BOOL ours = !periodic;
    if (ours) [NSEvent startPeriodicEventsAfterDelay:0.05 withPeriod:0.05];
    old_ignoreKeys(self, s);
    if (ours) [NSEvent stopPeriodicEvents];
}

// Darling's window looks for an event again when none came before the given time, for ever.
static NSEvent *nextEvent(NSWindow *self, SEL s, NSUInteger mask, NSDate *until, NSString *mode, BOOL take) {
    [[self performSelector:@selector(platformWindow)] performSelector:@selector(captureEvents)];
    NSEvent *e;
    do
        e = [NSApp nextEventMatchingMask:mask untilDate:until inMode:mode dequeue:take];
    while (e && !(mask & NSEventMaskFromType(e.type)));
    return e;
}

// Safari doesn't save the place and size of a browser window while it opens, and what allows it again on a Mac never
// came here.
@interface NSWindowController (SOWFrame)
- (void)setFrameAutosaveEnabled:(BOOL)b;
@end
static void (*old_showBrowser)(NSWindowController *, SEL, id);

static void showBrowser(NSWindowController *self, SEL s, id sender) {
    old_showBrowser(self, s, sender);
    dispatch_async(dispatch_get_main_queue(), ^{ [self setFrameAutosaveEnabled:YES]; });
}

// A page that opens a small window gives the size of the page in it, and WebKit adds what the window has around the
// page. The page has no size yet if the new window was never laid out: such a window became as big as the old one and
// the asked size together.
static id (*old_hidden)(id, SEL, long, id, id, BOOL, BOOL);

static id hidden(id self, SEL s, long mode, id profile, id configuration, BOOL noSidebar, BOOL small) {
    NSDocument *d = old_hidden(self, s, mode, profile, configuration, noSidebar, small);
    if (small) {
        for (NSWindowController *c in d.windowControllers)
            [c.window layoutIfNeeded];
    }
    return d;
}

// Safari's window gives its name with a sign for Safari's developers about the page's process behind it, seen in
// Windows' taskbar: "Example Domain [SH]".
static NSString *(*old_title)(id, SEL);

static NSString *title(NSWindow *self, SEL s) {
    NSString *t = old_title(self, s);
    return [t hasSuffix:@" [SH]"] ? [t substringToIndex:t.length - 5] : t;
}

// The free places of a toolbar move the window, and a double click there makes it as large as the screen or small
// again. Darling's toolbar only takes a press while the user changes what is in it.
static void (*old_pressBar)(id, SEL, NSEvent *);

static void pressBar(NSView *self, SEL s, NSEvent *e) {
    NSToolbar *bar = [self respondsToSelector:@selector(toolbar)] ? [(id)self toolbar] : nil;
    if ([bar customizationPaletteIsRunning]) {
        old_pressBar(self, s, e);
        return;
    }
    if (e.clickCount == 2)
        [self.window performZoom:nil];
    else
        [self.window performWindowDragWithEvent:e];
}

// A space between two items is a view of its own, and so is what a wide item leaves free around its content: the
// window goes with these too.
static void (*old_pressItem)(NSView *, SEL, NSEvent *);

static void pressItem(NSView *self, SEL s, NSEvent *e) {
    NSToolbarItem *i = nil;
    object_getInstanceVariable(self, "_toolbarItem", (void **)&i);
    NSString *n = i.itemIdentifier;
    NSView *bar = self.superview;
    while (bar && ![bar isKindOfClass:objc_getClass("NSToolbarView")])
        bar = bar.superview;
    BOOL space = [n isEqual:NSToolbarFlexibleSpaceItemIdentifier] || [n isEqual:NSToolbarSpaceItemIdentifier],
         beside = i.view && !NSPointInRect([i.view convertPoint:e.locationInWindow fromView:nil], i.view.bounds);
    if (bar && (space || beside || (!i.view && !i.action)))
        pressBar(bar, s, e);
    else
        old_pressItem(self, s, e);
}

__attribute__((constructor)) static void install(void) {
    Method made = class_getClassMethod(
        [NSEvent class], @selector
        (mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:));
    if (made && [NSClassFromString(@"NSEvent_mouse") instancesRespondToSelector:@selector(_setDeltaX:deltaY:)])
        old_mouse = (void *)method_setImplementation(made, (IMP)mouse);
    Method press = class_getInstanceMethod(objc_getClass("NSToolbarView"), @selector(mouseDown:));
    if (press) old_pressBar = (void *)method_setImplementation(press, (IMP)pressBar);

    Method item = class_getInstanceMethod(objc_getClass("NSToolbarItemView"), @selector(mouseDown:));
    if (item) old_pressItem = (void *)method_setImplementation(item, (IMP)pressItem);
    Class browser = objc_getClass("BrowserWindow");
    Method t = browser ? class_getInstanceMethod(browser, @selector(title)) : NULL;
    if (t) {
        old_title = (void *)method_getImplementation(t);
        class_replaceMethod(browser, @selector(title), (IMP)title, method_getTypeEncoding(t));
    }
    Method h = class_getInstanceMethod(
        objc_getClass("BrowserDocumentController"),
        sel_registerName(
            "createHiddenEmptyBrowserDocumentWithBrowsingMode:profileIdentifier:configuration:suppressSidebar:isPopupWindow:"));
    if (h) old_hidden = (void *)method_setImplementation(h, (IMP)hidden);
    Method b = class_getInstanceMethod(objc_getClass("BrowserWindowController"), @selector(showWindow:));
    if (b) old_showBrowser = (void *)method_setImplementation(b, (IMP)showBrowser);
    method_setImplementation(
        class_getInstanceMethod([NSApplication class], sel_registerName("_checkForReleasedWindows")),
        (IMP)releaseWindows);
    method_setImplementation(class_getInstanceMethod([NSApplication class], @selector(makeWindowsPerform:inOrder:)),
                             (IMP)perform);
    old_closeDocument = (void *)method_setImplementation(class_getInstanceMethod([NSDocument class], @selector(close)),
                                                         (IMP)closeDocument);
    Method f = class_getInstanceMethod([NSWindow class], sel_registerName("_fitContentSizeToConstraints")),
           n = class_getInstanceMethod([NSWindow class], sel_registerName("platformWindowDidEndSizing:"));
    if (f && n) {
        old_fit = (void *)method_setImplementation(f, (IMP)fit);
        old_endSizing = (void *)method_setImplementation(n, (IMP)endSizing);
    }
    Method m = class_getInstanceMethod([NSApplication class], @selector(sendEvent:));
    old_sendEvent = (void *)method_setImplementation(m, (IMP)sendEvent);
    if ((m = class_getInstanceMethod(objc_getClass("AlertDialogViewController"),
                                     sel_registerName("_ignoreKeyPressesIfNecessary"))))
        old_ignoreKeys = (void *)method_setImplementation(m, (IMP)ignoreKeys);
    method_setImplementation(class_getClassMethod([NSEvent class], @selector(startPeriodicEventsAfterDelay:
                                                                                                withPeriod:)),
                             (IMP)startPeriodic);
    method_setImplementation(class_getClassMethod([NSEvent class], @selector(stopPeriodicEvents)), (IMP)stopPeriodic);
    method_setImplementation(
        class_getInstanceMethod([NSWindow class], @selector(nextEventMatchingMask:untilDate:inMode:dequeue:)),
        (IMP)nextEvent);
    m = class_getInstanceMethod([NSWindow class], @selector(orderWindow:relativeTo:));
    old_order = (void *)method_setImplementation(m, (IMP)order);
    m = class_getInstanceMethod([NSApplication class], @selector(endSheet:returnCode:));
    old_endSheet = (void *)method_setImplementation(m, (IMP)endSheet);
    m = class_getInstanceMethod([NSApplication class], @selector(beginSheet:
                                                             modalForWindow:modalDelegate:didEndSelector:contextInfo:));
    old_beginSheet = (void *)method_setImplementation(m, (IMP)beginSheet);
    if ((m = class_getInstanceMethod([NSAlert class], sel_registerName("_addButtonWithTitle:returnCode:"))))
        old_addButton = (void *)method_setImplementation(m, (IMP)addButton);
    if ((m = class_getInstanceMethod([NSApplication class], sel_registerName("_performKeyEquivalent:"))))
        method_setImplementation(m, (IMP)shortcut);
    if ((m = class_getInstanceMethod([NSTextView class], @selector(insertText:replacementRange:))))
        old_insert = (void *)method_setImplementation(m, (IMP)insert);
    if ((m = class_getInstanceMethod([NSTextView class], @selector(insertText:))))
        old_insertOld = (void *)method_setImplementation(m, (IMP)insertOld);
    if ((m = class_getInstanceMethod([NSWindow class], @selector(keyDown:))))
        old_keyDown = (void *)method_setImplementation(m, (IMP)keyDown);
    if ((m = class_getInstanceMethod([NSWindow class], @selector(makeKeyWindow))))
        old_makeKey = (void *)method_setImplementation(m, (IMP)makeKey);
    if ((m = class_getInstanceMethod([NSWindow class], sel_registerName("platformWindowSetCursorEvent:"))))
        old_pointer = (void *)method_setImplementation(m, (IMP)pointer);
    if ((m = class_getInstanceMethod([NSTrackingArea class], @selector(options))))
        old_options = (void *)method_setImplementation(m, (IMP)areaOptions);
    if ((m = class_getInstanceMethod([NSTrackingArea class], sel_registerName("_setMouseInside:"))))
        old_inside = (void *)method_setImplementation(m, (IMP)areaInside);
}
