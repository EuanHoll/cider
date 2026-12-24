// A view with a layer keeps the picture it drew, so on a Mac it draws again only if something about it changed.
// Darling's drew again whenever a view around it did, and marked a view and the one around it as changed when it only
// moved: a tab that came or went had every button, label and picture of the window painted anew. Here such a view is
// passed by, though the views in it are still asked.
// SOW_REDRAW_ALL=1 is as before, to compare pictures; SOW_REDRAWS=1 tells what draws and what is passed by.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
@interface NSView (SOWRedraws)
- (void)_layerBackSubviewsOverLayerBackedSiblings;
- (void)_createLayersInTreeIfNeeded;
@end

// How much of the view was to be seen when it drew
@interface SOWDrawn : NSObject {
@public
    NSRect seen;
    unsigned when;
    NSUInteger look;
}
@end

@implementation SOWDrawn
@end
static char drawnKey;
static unsigned epoch = 1;
static BOOL printing, telling;

static void everything(void) {
    epoch++;
    if (telling) fprintf(stderr, "[redraws] everything\n");
}

// Safari has its window become the main one with each new tab, though it is already       // changes that every
// control shows without being told: the window that has the keyboard, light and dark
static id keyWindow, mainWindow;

static BOOL own(NSView *v, SEL s) {
    return class_getMethodImplementation(object_getClass(v), s) != class_getMethodImplementation([NSView class], s);
}

static CGFloat scale(NSView *v) { return v.window ? v.window.backingScaleFactor : 1; }

static BOOL silent(NSView *v);

// Darling's cells don't tell their control when somebody changes them, and the buttons of a toolbar don't hear that
// another one was chosen. So what they show is compared.
static NSUInteger look(NSView *v) {
    static Class item;
    static Ivar its;
    if (!item) {
        item = objc_getClass("NSToolbarItemView");
        its = class_getInstanceVariable(item, "_toolbarItem");
    }
    if (item && its && [v isKindOfClass:item]) {
        NSToolbarItem *i = object_getIvar(v, its);
        NSString *chosen = i.toolbar.selectedItemIdentifier;
        return (chosen && [chosen isEqual:i.itemIdentifier]) + 2 * i.isEnabled;
    }
    if (![v isKindOfClass:[NSControl class]]) return 0;
    NSCell *c = [(NSControl *)v cell];
    if (!c) return 0;
#define ADD(x) n = n * 1000003 + (NSUInteger)(x)
    NSUInteger n = 0;
    ADD(c.state);
    ADD(c.isHighlighted);
    ADD(c.isEnabled);
    ADD(c.backgroundStyle);
    ADD(c.font);
    if ([c isKindOfClass:[NSTextFieldCell class]]) {
        NSTextFieldCell *t = (id)c;
        ADD(t.stringValue.hash);
        ADD(t.textColor);
    } else if ([c isKindOfClass:[NSButtonCell class]]) {
        NSButtonCell *b = (id)c;
        ADD(b.title.hash);
        ADD(b.image);
        ADD(b.imagePosition);
    } else if ([c isKindOfClass:[NSImageCell class]]) {
        ADD(c.image);
    } else if ([c isKindOfClass:[NSSegmentedCell class]]) {
        NSSegmentedCell *s = (id)c;
        for (NSInteger i = 0; i < s.segmentCount; i++) {
            ADD([s isSelectedForSegment:i]);
            ADD([s isEnabledForSegment:i]);
            ADD([s imageForSegment:i]);
            ADD([s labelForSegment:i].hash);
        }
    }
    return n;
}

// It has to draw; NULL: it keeps what it has
static const char *why(NSView *v) {
    SOWDrawn *d = objc_getAssociatedObject(v, &drawnKey);
    if (v.needsDisplay) return "changed";
    if (!v.layer) return "no layer";
    if (!d) return "new";
    if (d->when != epoch) return "all";
    if (d->look != look(v)) return "its cell";
    if (!NSContainsRect(NSInsetRect(d->seen, -.5, -.5), v.visibleRect)) return "more to be seen";
    if (v.wantsUpdateLayer || !own(v, @selector(drawRect:))) return NULL;
    if (silent(v)) return NULL;
    CFTypeRef c = (CFTypeRef)v.layer.contents;
    if (!c || CFGetTypeID(c) != CGImageGetTypeID()) return "nothing in its layer";
    CGFloat k = scale(v);
    NSSize z = v.frame.size;
    return CGImageGetWidth((CGImageRef)c) == (size_t)ceil(z.width * k) &&
                   CGImageGetHeight((CGImageRef)c) == (size_t)ceil(z.height * k)
               ? NULL
               : "size";
}

static BOOL keeps(NSView *v) { return !why(v); }

// Whether all that a view with a layer shows comes from others: it does no drawing, or what AppKit's own class would
// draw is nothing. Darling took a picture of the size of the view for it each time, 4 MB for one as large as the
// window, and threw it away or had the graphics card put its emptiness over the page; there are ten such views around
// a page.
static BOOL draws(NSView *v, Class c) {
    return class_getMethodImplementation(object_getClass(v), @selector(drawRect:)) ==
           class_getMethodImplementation(c, @selector(drawRect:));
}

static BOOL clear(NSColor *c) { return !c || c.alphaComponent == 0; }

static BOOL silent(NSView *v) {
    if (!v.superview.layer || own(v, @selector(lockFocus)) || own(v, sel_registerName("_lockFocusInContext:")))
        return NO;
    if (!own(v, @selector(drawRect:))) return YES;
    if ([v isKindOfClass:[NSScrollView class]]) {
        NSScrollView *w = (id)v;
        return draws(v, [NSScrollView class]) && (!w.drawsBackground || clear(w.backgroundColor)) &&
               w.borderType == NSNoBorder &&
               (w.scrollerStyle != NSScrollerStyleLegacy || !w.hasVerticalScroller || !w.hasHorizontalScroller);
    }
    if ([v isKindOfClass:[NSClipView class]]) {
        NSClipView *w = (id)v;
        return draws(v, [NSClipView class]) && (!w.drawsBackground || clear(w.backgroundColor));
    }
    if ([v isKindOfClass:[NSCollectionView class]]) {
        NSCollectionView *w = (id)v;
        if (!draws(v, [NSCollectionView class]) || w.backgroundView) return NO;
        for (NSColor *c in w.backgroundColors)
            if (!clear(c)) return NO;
        return YES;
    }
    return NO;
}

static __thread NSView *around; // the view whose subviews are being displayed
static void (*old_needs)(NSView *, SEL, BOOL);
static void (*old_displayRect)(NSView *, SEL, NSRect);

// Displays the views inside r
static void inside(NSView *self, NSRect r) {
    NSRect seen = NSIntersectionRect(r, self.visibleRect);
    if (NSIsEmptyRect(seen)) return;
    for (NSView *v in [[self.subviews copy] autorelease]) {
        NSRect part = NSIntersectionRect([self convertRect:seen toView:v], v.bounds);
        if (!NSIsEmptyRect(part)) [v displayRectIgnoringOpacity:part];
    }
}

static void displayRect(NSView *self, SEL s, NSRect r) {
    NSView *was = around;
    around = self;
    @try {
        if (!printing && was && self.superview == was && keeps(self)) {
            if (telling) fprintf(stderr, "[redraws] kept %s %p\n", object_getClassName(self), self);
            inside(self, r);
            return;
        }
        if (telling) {
            fprintf(stderr, "[redraws] draws %s %p %s %gx%g for %s\n", object_getClassName(self), self,
                    why(self) ?: "itself", r.size.width, r.size.height, was ? object_getClassName(was) : "itself");
        }
        // All but a hair of it is all of it: rounding on the way down to a view left it "changed" for ever
        if (!printing) {
            NSRect seen = self.visibleRect;
            SOWDrawn *d = objc_getAssociatedObject(self, &drawnKey);
            BOOL all = NSContainsRect(NSInsetRect(r, -.5, -.5), seen);
            if (all) r = NSUnionRect(r, seen);
            if (!self.layer) {
                ;
            } else if (all) {
                if (!d) {
                    d = [SOWDrawn new];
                    objc_setAssociatedObject(self, &drawnKey, d, OBJC_ASSOCIATION_RETAIN);
                    [d release];
                }
                d->seen = seen;
                d->when = epoch;
                d->look = look(self);
            } else if (d) {
                d->seen = NSIntersectionRect(d->seen, seen);
            }
        }
        if (!printing && self.layer && !self.wantsUpdateLayer && silent(self)) {
            // It drew something before
            if (own(self, @selector(drawRect:)) && self.layer.contents &&
                [self.layer isKindOfClass:objc_getClass("NSViewBackingLayer")])
                self.layer.contents = nil;
            old_needs(self, @selector(setNeedsDisplay:), NO);
            [self _layerBackSubviewsOverLayerBackedSiblings];
            inside(self, r);
            return;
        }
        old_displayRect(self, s, r);
    } @finally {
        around = was;
    }
}

// A frame that only moved: the layer moves, and there is nothing to draw. (macOS leaves both views' needsDisplay
// alone, as Darling's own notes say.)
static __thread NSView *moving;
static __thread BOOL onlyMoved;

static void needs(NSView *self, SEL s, BOOL on) {
    // A split view draws the lines between its parts
    if (on && moving && moving.layer &&
        (self == moving ? onlyMoved && keeps(self)
                        : self == moving.superview && self.layer && ![self isKindOfClass:[NSSplitView class]]))
        return;
    old_needs(self, s, on);
}

#define MOVES(change, z)                          \
    NSView *was = moving;                         \
    BOOL so = onlyMoved;                          \
    moving = self;                                \
    onlyMoved = NSEqualSizes(self.frame.size, z); \
    @try {                                        \
        change;                                   \
    } @finally {                                  \
        moving = was;                             \
        onlyMoved = so;                           \
    }
static void (*old_origin)(NSView *, SEL, NSPoint);

static void origin(NSView *self, SEL s, NSPoint p) { MOVES(old_origin(self, s, p), self.frame.size) }

static void (*old_size)(NSView *, SEL, NSSize);

static void size(NSView *self, SEL s, NSSize z) { MOVES(old_size(self, s, z), z) }

static void (*old_begin)(id, SEL);

static void begin(id self, SEL s) {
    printing = YES;
    old_begin(self, s);
}

static void (*old_end)(id, SEL);

static void end(id self, SEL s) {
    old_end(self, s);
    printing = NO;
}

static void (*old_key)(id, SEL);

static void key(id self, SEL s) {
    if (keyWindow != self) everything();
    keyWindow = self;
    old_key(self, s);
}

static void (*old_noKey)(id, SEL);

static void noKey(id self, SEL s) {
    everything();
    keyWindow = nil;
    old_noKey(self, s);
}

static void (*old_main)(id, SEL);

static void mainOne(id self, SEL s) {
    if (mainWindow != self) everything();
    mainWindow = self;
    old_main(self, s);
}

static void (*old_noMain)(id, SEL);

static void noMain(id self, SEL s) {
    everything();
    mainWindow = nil;
    old_noMain(self, s);
}

static void forget(NSView *v) {
    objc_setAssociatedObject(v, &drawnKey, nil, OBJC_ASSOCIATION_RETAIN);
    for (NSView *each in v.subviews)
        forget(each);
}

static void (*old_viewLook)(NSView *, SEL, id);

static void viewLook(NSView *self, SEL s, id a) {
    if (a != self.appearance) forget(self);
    old_viewLook(self, s, a);
}

static void (*old_windowLook)(id, SEL, id);

static void windowLook(id self, SEL s, id a) {
    if (a != [self appearance]) everything();
    old_windowLook(self, s, a);
}

static void (*old_appLook)(id, SEL, id);

static void appLook(id self, SEL s, id a) {
    everything();
    old_appLook(self, s, a);
}

static void (*old_lock)(NSView *, SEL, id);

static void lock(NSView *self, SEL s, id c) {
    if (!c && self.layer) {
        fprintf(stderr, "[redraws] bitmap %s %gx%g\n", object_getClassName(self), self.frame.size.width,
                self.frame.size.height);
    }
    old_lock(self, s, c);
}

// A tree of views comes into a window from the bottom up. One with a layer whose superview had none yet was given a
// surface of the graphics card of its own, 5 ms each, to lose it again when the superview got its layer a moment
// later. If there is a layer further up, those between get theirs first.
static void (*old_context)(NSView *, SEL);

static void context(NSView *self, SEL s) {
    NSView *top = nil;
    for (NSView *v = self.superview; v && !v.layer; v = v.superview)
        if (v.superview.layer) top = v;
    if (top && self.window)
        [top _createLayersInTreeIfNeeded];
    else
        old_context(self, s);
}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE") || getenv("SOW_REDRAW_ALL")) return;
    telling = getenv("SOW_REDRAWS") != NULL;
    if (telling) REPLACE("NSView", "_lockFocusInContext:", lock);
    REPLACE("NSView", "_createLayerContextIfNeeded", context);
    REPLACE("NSView", "displayRectIgnoringOpacity:", displayRect);
    REPLACE("NSView", "setNeedsDisplay:", needs);
    REPLACE("NSView", "setFrameOrigin:", origin);
    REPLACE("NSView", "setFrameSize:", size);
    REPLACE("NSView", "beginDocument", begin);
    REPLACE("NSView", "endDocument", end);
    REPLACE("NSWindow", "becomeKeyWindow", key);
    REPLACE("NSWindow", "resignKeyWindow", noKey);
    {
        Method m = class_getInstanceMethod([NSWindow class], @selector(becomeMainWindow));
        if (m) old_main = (void *)method_setImplementation(m, (IMP)mainOne);
    }
    REPLACE("NSWindow", "resignMainWindow", noMain);
    REPLACE("NSView", "setAppearance:", viewLook);
    REPLACE("NSWindow", "setAppearance:", windowLook);
    REPLACE("NSApplication", "setAppearance:", appLook);
}
