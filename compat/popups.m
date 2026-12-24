// Pop-up buttons: where their menu opens, which items can be chosen, and leaving it with Escape.
#import "sow.h"
@interface NSWindow (PopUpList)
- (NSInteger)runTrackingWithEvent:(NSEvent *)e;
@end

@interface NSView (PopUp)
- (NSArray *)visibleItemArray;
- (NSRect)rectForSelectedItem;
@end

// Of the menu that is open
static CGFloat flippedBy;
static BOOL cancelled;

static BOOL (*old_track)(NSPopUpButtonCell *, SEL, NSEvent *, NSRect, NSView *, BOOL);

static BOOL track(NSPopUpButtonCell *self, SEL s, NSEvent *e, NSRect f, NSView *v, BOOL untilUp) {
    // Darling puts the menu at the origin of the button's coordinates
    CGFloat was = flippedBy;
    flippedBy = v.isFlipped ? NSHeight(v.bounds) : 0;
    BOOL r = old_track(self, s, e, f, v, untilUp);
    flippedBy = was;
    return r;
}

// Darling's window counts the visible items, the button all of them.
static void (*old_selectItem)(NSWindow *, SEL, NSInteger);

static NSView *list(NSWindow *w) { return w.contentView.subviews.firstObject; }

static void selectItem(NSWindow *self, SEL s, NSInteger i) {
    NSArray *all = list(self).menu.itemArray;
    NSUInteger shown = i >= 0 && i < (NSInteger)all.count
                           ? [[list(self) visibleItemArray] indexOfObjectIdenticalTo:all[i]]
                           : NSNotFound;
    old_selectItem(self, s, shown == NSNotFound ? -1 : (NSInteger)shown);
}

static NSInteger (*old_run)(NSWindow *, SEL, NSEvent *);

static NSInteger run(NSWindow *self, SEL s, NSEvent *e) {
    NSMenu *menu = list(self).menu;
    // An item without an action of its own belongs to the button, so it can be chosen.
    if (menu.autoenablesItems) {
        for (NSMenuItem *i in menu.itemArray)
            if (!i.action && !i.separatorItem) i.enabled = YES;
    }
    if (flippedBy) {
        CGFloat row = NSHeight([list(self) rectForSelectedItem]);
        [self setFrameOrigin:NSMakePoint(NSMinX(self.frame),
                                         NSMinY(self.frame) - flippedBy + (row ? floor((flippedBy - row) / 2) : 0))];
    }
    NSArray *shown = [[[list(self) visibleItemArray] copy] autorelease];
    cancelled = NO;
    NSInteger i = old_run(self, s, e);
    return cancelled || i < 0 || i >= (NSInteger)shown.count ? NSNotFound : (NSInteger)[menu indexOfItem:shown[i]];
}

static void (*old_cancel)(NSView *, SEL, id);

static void cancel(NSView *self, SEL s, id sender) {
    cancelled = YES;
    old_cancel(self, s, sender);
}

// The button's size depends on its items and the chosen one, also when they change after it was laid out.
static void (*old_synced)(NSPopUpButtonCell *, SEL);

static void synced(NSPopUpButtonCell *self, SEL s) {
    old_synced(self, s);
    [self.controlView invalidateIntrinsicContentSize];
}

// The open list: a loop of its own in place of Darling's, which had no wheel, let a long list run off the screen,
// chose the item under a resting mouse against the keys, and closed only when a press beside it was over.
#define IVAR(type, o, name) \
    (*(type *)((char *)(o) + ivar_getOffset(class_getInstanceVariable(object_getClass(o), name))))

@interface NSApplication (PopUp)
- (NSTimeInterval)_lastActivationTime;
@end

@interface NSView (PopUpRows)
- (NSRect)rectForItemAtIndex:(NSInteger)i;
- (NSInteger)itemIndexForPoint:(NSPoint)p;
- (void)updateSelectedIndex:(NSInteger)i;
@end

// The list that is tracked; how much of it is above its window
static NSView *tracked;
static BOOL took;
static CGFloat hidden_;

static void scrollTo(NSView *v, CGFloat y) {
    CGFloat H = NSHeight(v.frame), h = NSHeight(v.window.frame);
    y = round(MAX(0, MIN(y, H - h)));
    if (y == hidden_ && NSMinY(v.frame) == h - H + y) return;
    hidden_ = y;
    [v setFrameOrigin:NSMakePoint(0, h - H + y)];
    [v setNeedsDisplay:YES];
}

static void choose(NSView *v, NSInteger i, BOOL show) {
    [v updateSelectedIndex:i];
    if (!show || i < 0) return;
    NSRect r = [v rectForItemAtIndex:i];
    CGFloat h = NSHeight(v.window.frame);
    if (NSMinY(r) < hidden_ + 16)
        scrollTo(v, NSMinY(r) - 16);
    else if (NSMaxY(r) > hidden_ + h - 16)
        scrollTo(v, NSMaxY(r) - h + 16);
}

// Tall lists get the screen's height, others are moved until they are on it.
static void fit(NSView *v) {
    NSWindow *w = v.window;
    NSRect f = w.frame, screen = NSInsetRect((w.screen ?: NSScreen.mainScreen).visibleFrame, 0, 6);
    CGFloat top = NSMaxY(f), H = NSHeight(f);
    hidden_ = 0;
    f.origin.x = MAX(NSMinX(screen), MIN(NSMinX(f), NSMaxX(screen) - NSWidth(f)));
    if (H <= NSHeight(screen)) {
        f.origin.y = MAX(NSMinY(screen), MIN(NSMinY(f), NSMaxY(screen) - H));
    } else {
        f.origin.y = NSMinY(screen);
        f.size.height = NSHeight(screen);
    }
    if (NSEqualRects(f, w.frame)) return;
    [w setFrame:f display:NO];
    [v setFrameSize:NSMakeSize(NSWidth(f), H)];
    [v setFrameOrigin:NSMakePoint(0, NSHeight(f) - H)];
    scrollTo(v, top - NSMaxY(f));
}

// The next item that can be chosen
static NSInteger beside(NSView *v, NSInteger i, NSInteger by) {
    NSArray *all = [v visibleItemArray];
    NSInteger n = all.count, k = i;
    for (k += by; k >= 0 && k < n; k += by)
        if ([all[k] isEnabled] && ![all[k] isSeparatorItem]) return k;
    return i;
}

static NSInteger key(NSView *v, NSEvent *e, NSInteger i, BOOL *over) {
    static NSMutableString *typed;
    static NSTimeInterval last;
    NSArray *all = [v visibleItemArray];
    NSInteger n = all.count;
    NSString *c = e.characters;
    unichar u = c.length ? [c characterAtIndex:0] : 0;
    CGFloat h = NSHeight(v.window.frame) - 32;
    NSInteger page = MAX(1, (NSInteger)(h / MAX(1, NSHeight([v rectForItemAtIndex:0]))));
    BOOL letters = typed.length && e.timestamp - last < 1;
    switch (u) {
    case 27:
        cancelled = YES;
        *over = YES;
        return i;
    case 13:
    case 3: *over = YES; return i;
    case 9:
    case 25:
        cancelled = YES;
        *over = YES;
        return i;
    case ' ':
        if (!letters) {
            *over = YES;
            return i;
        }
        break;
    case NSUpArrowFunctionKey: return beside(v, i < 0 ? n : i, -1) == n ? -1 : beside(v, i < 0 ? n : i, -1);
    case NSDownArrowFunctionKey: return beside(v, i, 1);
    case NSHomeFunctionKey: return beside(v, -1, 1);
    case NSEndFunctionKey: return beside(v, n, -1) == n ? -1 : beside(v, n, -1);
    case NSPageUpFunctionKey: {
        NSInteger k = MAX(0, i - page);
        return [all[k] isEnabled] && ![all[k] isSeparatorItem] ? k
               : beside(v, k, -1) == k                         ? beside(v, k, 1)
                                                               : beside(v, k, -1);
    }
    case NSPageDownFunctionKey: {
        NSInteger k = MIN(n - 1, MAX(i, 0) + page);
        return [all[k] isEnabled] && ![all[k] isSeparatorItem] ? k
               : beside(v, k, 1) == k                          ? beside(v, k, -1)
                                                               : beside(v, k, 1);
    }
    }
    if (u < 32 || (u >= 0xf700 && u < 0xf900) ||
        e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))
        return i;
    if (!typed) typed = [NSMutableString new];
    if (!letters) [typed setString:@""];
    [typed appendString:c];
    last = e.timestamp;
    // "sss": the next one with an S each time
    BOOL again = YES;
    for (NSUInteger k = 1; k < typed.length; k++)
        if ([typed characterAtIndex:k] != [typed characterAtIndex:0]) again = NO;
    for (int turn = 0; turn < 2; turn++) {
        NSString *want = turn ? [typed substringToIndex:1] : typed;
        if (turn && !again) break;
        for (NSInteger k = 0; k < n; k++) {
            NSInteger j = (MAX(i, 0) + (turn || typed.length == 1) + k) % n;
            NSMenuItem *m = all[j];
            if (!m.enabled || m.separatorItem) continue;
            NSString *t = [m.title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([t rangeOfString:want options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSAnchoredSearch]
                    .length)
                return j;
        }
    }
    return i;
}

static NSInteger follow(NSView *v, SEL s, NSEvent *start) {
    NSWindow *w = v.window;
    NSView *outer = tracked;
    CGFloat was = hidden_;
    tracked = v;
    fit(v);
    NSInteger *chosen = &IVAR(NSInteger, v, "_selectedIndex"), first = *chosen;
    if (first > 0 && !NSPointInRect(NSMakePoint(1, NSMidY([v rectForItemAtIndex:first])), v.visibleRect))
        choose(v, first, YES);
    NSPoint at = NSEvent.mouseLocation, before = at;
    BOOL held = [NSEvent pressedMouseButtons] & 1, fresh = held, moved = NO, over = NO;
    NSTimeInterval began = 0;
    double by = 0;
    BOOL own = NO;
    took = NO;
    while (!over && !cancelled) {
        // Near the ends of a list with more in it the pointer moves it.
        CGFloat h = NSHeight(w.frame), H = NSHeight(v.frame), y = NSMaxY(w.frame) - at.y;
        BOOL in = at.x >= NSMinX(w.frame) && at.x < NSMaxX(w.frame);
        int push = !moved || !in || H <= h                       ? 0
                   : y < 16 && y > -40 && hidden_ > 0            ? -1
                   : y > h - 16 && y < h + 40 && hidden_ < H - h ? 1
                                                                 : 0;
        NSEvent *e =
            [NSApp nextEventMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskMouseMoved |
                                         NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDown | NSEventMaskKeyDown |
                                         NSEventMaskScrollWheel | NSEventMaskAppKitDefined
                               untilDate:push ? [NSDate dateWithTimeIntervalSinceNow:.03] : [NSDate distantFuture]
                                  inMode:NSEventTrackingRunLoopMode
                                 dequeue:YES];
        if (cancelled || !w.isVisible) {
            cancelled = YES;
            break;
        }
        NSEventType t = e ? e.type : 0;
        at = NSEvent.mouseLocation;
        BOOL far = fabs(at.x - before.x) > 2 || fabs(at.y - before.y) > 2;
        if (far) {
            moved = YES;
            before = at;
        }
        if (e && !began) began = e.timestamp;
        if (!e) {
            scrollTo(v, hidden_ + push * 18);
        } else if (t == NSEventTypeScrollWheel) {
            by += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 54;
            if (fabs(by) >= 1) {
                scrollTo(v, hidden_ - by);
                by = 0;
            }
        } else if (t == NSEventTypeKeyDown) {
            NSInteger i = key(v, e, *chosen, &over);
            if (i != *chosen) choose(v, i, YES);
            continue;
        } else if (t == NSEventTypeAppKitDefined) {
            if (e.subtype == 2 /* deactivated */ && e.timestamp >= [NSApp _lastActivationTime]) cancelled = YES;
            continue;
        }
        BOOL inside = NSPointInRect(at, w.frame);
        if (t == NSEventTypeLeftMouseDown)
            own = YES;
        else if (t == NSEventTypeLeftMouseUp && !own)
            took = YES;
        if (far || !e || t == NSEventTypeScrollWheel) {
            NSInteger i =
                inside ? [v itemIndexForPoint:[v convertPoint:[w convertRectFromScreen:(NSRect){at, {0, 0}}].origin
                                                     fromView:nil]]
                       : -1;
            choose(v, i == NSNotFound ? -1 : i, NO);
        }
        if (t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown) {
            if (!inside) { // the press closes the list, and what is under it hears nothing of it
                cancelled = YES;
                [w orderOut:nil];
                if (t == NSEventTypeLeftMouseDown) {
                    [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp
                                       untilDate:[NSDate dateWithTimeIntervalSinceNow:2]
                                          inMode:NSEventTrackingRunLoopMode
                                         dequeue:YES];
                }
            } else {
                fresh = NO;
                held = YES;
            }
        } else if (t == NSEventTypeLeftMouseUp && held) {
            // The click that opened it: it stays
            held = NO;
            if (fresh && !moved && e.timestamp - began < .3) {
                fresh = NO;
                continue;
            }
            NSInteger i =
                inside ? [v itemIndexForPoint:[v convertPoint:[w convertRectFromScreen:(NSRect){at, {0, 0}}].origin
                                                     fromView:nil]]
                       : NSNotFound;
            fresh = NO;
            if (i == -1) continue; // a line or an item that can't be chosen
            if (i == NSNotFound) {
                cancelled = YES;
            } else {
                choose(v, i, NO);
                over = YES;
            }
        } else if (t == NSEventTypeLeftMouseUp) {
            fresh = NO;
        }
    }
    NSInteger r = *chosen;
    tracked = outer;
    hidden_ = was;
    return r < 0 ? NSNotFound : r;
}

// A list that is longer than its window says so at that end.
static void (*old_draw)(NSView *, SEL, NSRect);

static void draw(NSView *self, SEL s, NSRect r) {
    old_draw(self, s, r);
    if (self != tracked) return;
    CGFloat h = NSHeight(self.window.frame), H = NSHeight(self.frame), W = NSWidth(self.bounds);
    for (int end = 0; end < 2; end++) {
        if (end ? hidden_ < H - h : hidden_ > 0) {
            NSRect strip = NSMakeRect(0, end ? hidden_ + h - 16 : hidden_, W, 16);
            [[NSColor performSelector:@selector(menuBackgroundColor)] set];
            NSRectFill(strip);
            CGFloat y = NSMidY(strip) + (end ? 2 : -2), d = end ? -4 : 4;
            NSBezierPath *p = [NSBezierPath bezierPath];
            [p moveToPoint:NSMakePoint(W / 2 - 5, y + d)];
            [p lineToPoint:NSMakePoint(W / 2, y)];
            [p lineToPoint:NSMakePoint(W / 2 + 5, y + d)];
            p.lineWidth = 1.5;
            [[NSColor secondaryLabelColor] set];
            [p stroke];
        }
    }
}

// WebKit's drop-down lists (<select>): it hands a menu to a part of AppKit that Darling does not have, so none
// opened.
static NSPopUpButtonCell *owner;

static void quit(NSMenu *m) {
    if (tracked && (!m || tracked.menu == m)) {
        cancelled = YES;
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeAppKitDefined
                                            location:NSZeroPoint
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                             subtype:0
                                               data1:0
                                               data2:0]
                 atStart:YES];
    }
}

@interface SOWMenuImpl : NSObject
@end

@implementation SOWMenuImpl

- (void)popUpMenu:(NSMenu *)menu
          atLocation:(NSPoint)p
               width:(CGFloat)width
             forView:(NSView *)v
    withSelectedItem:(NSInteger)selected
            withFont:(NSFont *)font
           withFlags:(NSUInteger)flags
         withOptions:(NSDictionary *)o {
    NSWindow *w = v.window;
    if (!w || !menu.numberOfItems || tracked) return;
    NSPopUpButtonCell *cell = [[owner retain] autorelease];
    NSRect r = [w convertRectToScreen:[v convertRect:v.bounds toView:nil]];
    NSWindow *list_ = [[NSClassFromString(@"NSPopUpWindow") alloc] initWithFrame:r];
    [(id)list_ setMenu:menu];
    if (font) [(id)list_ setFont:font];
    [(id)list_ selectItemAtIndex:selected];
    CGFloat row = NSHeight([list(list_) rectForSelectedItem]);
    [list_ setFrameOrigin:NSMakePoint(NSMinX(r), NSMinY(r) + floor((NSHeight(r) - row) / 2))];
    CGFloat was = flippedBy;
    flippedBy = 0;
    NSInteger i = [list_ runTrackingWithEvent:NSApp.currentEvent];
    flippedBy = was;
    [list_ close];
    // The release of the press that opened the list went to the list. Without it the page would show the button
    // pressed.
    if (took) {
        [NSApp postEvent:[NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                            location:[v convertPoint:NSMakePoint(NSMidX(v.bounds), NSMidY(v.bounds))
                                                              toView:nil]
                                       modifierFlags:0
                                           timestamp:NSProcessInfo.processInfo.systemUptime
                                        windowNumber:w.windowNumber
                                             context:nil
                                         eventNumber:0
                                          clickCount:1
                                            pressure:0]
                 atStart:YES];
    }
    if (i != NSNotFound && cell.menu == menu) [cell selectItemAtIndex:i];
}

@end

@interface NSMenu (SOWImpl)
@end

@implementation NSMenu (SOWImpl)

- (id)_menuImpl {
    static SOWMenuImpl *i;
    if (!i) i = [SOWMenuImpl new];
    return i;
}

@end

@interface NSPopUpButtonCell (SOWAttach)
@end

@implementation NSPopUpButtonCell (SOWAttach)

- (void)attachPopUpWithFrame:(NSRect)f inView:(NSView *)v {
    owner = self;
}

- (void)dismissPopUp {
    if (owner == self) {
        quit(self.menu);
        owner = nil;
    }
}

@end

static void (*old_cancelTracking)(NSMenu *, SEL), (*old_cancelTrackingQuick)(NSMenu *, SEL);

static void cancelTracking(NSMenu *self, SEL s) {
    quit(self);
    old_cancelTracking(self, s);
}

static void cancelTrackingQuick(NSMenu *self, SEL s) {
    quit(self);
    old_cancelTrackingQuick(self, s);
}

// The chosen item is white on the accent colour.
static void (*old_itemText)(id, SEL, NSAttributedString *, NSRect, BOOL, BOOL);

static void itemText(id self, SEL s, NSAttributedString *t, NSRect r, BOOL enabled, BOOL selected) {
    if (selected && t.length) {
        t = [[t mutableCopy] autorelease];
        [(id)t addAttribute:NSForegroundColorAttributeName
                      value:[NSColor selectedMenuItemTextColor]
                      range:NSMakeRange(0, t.length)];
    }
    old_itemText(self, s, t, r, enabled, selected);
}

// WebKit opens a page's context menu for the clicks that this says 1 for (its NSMenuSPI.h). Darling's AppKit does not
// have it.
@interface NSMenu (TypeOfEvent)
@end

@implementation NSMenu (TypeOfEvent)

+ (NSInteger)menuTypeForEvent:(NSEvent *)e {
    NSEventType t = e.type;
    return t == NSRightMouseDown || t == NSRightMouseUp ||
           ((t == NSLeftMouseDown || t == NSLeftMouseUp) && e.modifierFlags & NSControlKeyMask);
}

@end

// Lines between items do not show at the start or the end, or two together: the items next to them are hidden (the
// toolbar's button for tab groups).
static NSArray *tidy(NSArray *all) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSMenuItem *i in all)
        if (!i.separatorItem || (r.count && ![r.lastObject isSeparatorItem])) [r addObject:i];
    if ([r.lastObject isSeparatorItem]) [r removeLastObject];
    return r;
}

static NSArray *(*old_popItems)(NSView *, SEL), *(*old_menuItems)(NSView *, SEL);

static NSArray *popItems(NSView *self, SEL s) { return tidy(old_popItems(self, s)); }

static NSArray *menuItems(NSView *self, SEL s) { return tidy(old_menuItems(self, s)); }

// AppKit asks a menu's delegate to fill it with a call of its own just before the menu opens. Darling does not know
// that call, so Safari's lists of other browsers (Develop > User Agent) and of its background pages stayed empty, and
// a submenu without items does not open.
@interface NSObject (FillsMenus)
- (void)updateMenu:(NSMenu *)m withEvent:(NSEvent *)e withFlags:(NSUInteger)f;
@end
static void (*old_updateMenu)(NSMenu *, SEL);

static void updateMenu(NSMenu *self, SEL s) {
    id d = self.delegate;
    if ([d respondsToSelector:@selector(updateMenu:withEvent:withFlags:)])
        [d updateMenu:self withEvent:[NSApp currentEvent] withFlags:0];
    old_updateMenu(self, s);
    // Nothing is on the clipboard
    for (NSMenuItem *i in self.itemArray) {
        if (i.action == sel_registerName("pasteAndNavigate:") && !i.title.length) {
            i.title = NSLocalizedString(@"Paste and Go", nil);
            i.enabled = NO;
        }
    }
    if (getenv("SOW_UI")) {
        for (NSMenuItem *i in self.itemArray) {
            fprintf(stderr, "[menu] “%s” %s%s%s %s\n", i.title.UTF8String, i.isSeparatorItem ? "line" : "",
                    i.hidden ? "hidden " : "", i.view ? object_getClassName(i.view) : "",
                    i.action ? sel_getName(i.action) : "-");
        }
    }
}

__attribute__((constructor)) static void install(void) {
    REPLACE("NSMenu", "_updateWithoutSubmenus", updateMenu);
    REPLACE("NSPopUpView", "visibleItemArray", popItems);
    REPLACE("NSMenuView", "visibleItemArray", menuItems);
    REPLACE("NSPopUpButtonCell", "trackMouse:inRect:ofView:untilMouseUp:", track);
    REPLACE("NSPopUpWindow", "selectItemAtIndex:", selectItem);
    REPLACE("NSPopUpWindow", "runTrackingWithEvent:", run);
    REPLACE("NSPopUpView", "cancel:", cancel);
    REPLACE("NSPopUpButtonCell", "synchronizeTitleAndSelectedItem", synced);
    REPLACE("NSPopUpView", "drawRect:", draw);
    method_setImplementation(
        class_getInstanceMethod(objc_getClass("NSPopUpView"), sel_registerName("runTrackingWithEvent:")), (IMP)follow);
    REPLACE("NSMenu", "cancelTracking", cancelTracking);
    REPLACE("NSMenu", "cancelTrackingWithoutAnimation", cancelTrackingQuick);
    REPLACE("NSGraphicsStyle", "drawAttributedMenuItemText:inRect:enabled:selected:", itemText);
}
