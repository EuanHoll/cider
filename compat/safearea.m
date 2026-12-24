// The safe area: what a window's bar covers of its content view, and the layout guide of a view's safe area (macOS
// 11).
#import "sow.h"
#import <AppKit/NSLayoutGuide.h>
#import <AppKit/NSLayoutAnchor.h>

@interface NSView (Insets)
- (NSEdgeInsets)safeAreaInsets;
@end

// The sidebar has a title of its own below the window's bar.
static char kExtra;

void SOWExtraTop(NSView *v, CGFloat h) {
    objc_setAssociatedObject(v, &kExtra, h > 0 ? @(h) : nil, OBJC_ASSOCIATION_RETAIN);
    [v setNeedsLayout:YES];
}

static NSEdgeInsets (*old_inherited)(NSView *, SEL), windowInset(NSView *, SEL);

static NSEdgeInsets inherited(NSView *self, SEL s) {
    NSEdgeInsets i = windowInset(self, s);
    NSNumber *n = objc_getAssociatedObject(self, &kExtra);
    if (n) i.top += n.doubleValue;
    return i;
}

static NSEdgeInsets windowInset(NSView *self, SEL s) {
    NSWindow *w = self.window;
    NSView *frame = self.superview;
    if (!frame || frame.superview || !w || !(w.styleMask & NSWindowStyleMaskFullSizeContentView) ||
        ![w.contentView isDescendantOf:self])
        return old_inherited(self, s);
    return NSEdgeInsetsMake(MAX(0, NSMaxY(self.frame) - NSMaxY(w.contentLayoutRect)), 0, 0, 0);
}

static char kGuide, kSides, kScrolled;
static NSHashTable *guided; // the views whose guide was asked for

static void sides(NSView *v, CGFloat c[4]) {
    NSEdgeInsets i = v.safeAreaInsets;
    c[0] = i.left;
    c[1] = -i.right;
    c[2] = i.top;
    c[3] = -i.bottom;
}

static void (*old_addGuide)(NSView *, SEL, NSLayoutGuide *);

// One from a nib file is only a name so far: "History" hung beside its buttons instead of at the left
static void addGuide(NSView *self, SEL s, NSLayoutGuide *g) {
    old_addGuide(self, s, g);
    if (getenv("SOW_LOG")) NSLog(@"guide %@ of %@", g.identifier, self);
    if ([g.identifier isEqual:@"NSViewSafeAreaLayoutGuide"] && !objc_getAssociatedObject(self, &kGuide)) {
        objc_setAssociatedObject(self, &kGuide, g, OBJC_ASSOCIATION_RETAIN);
        [self safeAreaLayoutGuide];
    }
}

@implementation NSView (SafeAreaGuide)

- (NSLayoutGuide *)safeAreaLayoutGuide {
    NSLayoutGuide *g = objc_getAssociatedObject(self, &kGuide);
    if (g && objc_getAssociatedObject(self, &kSides)) return g;
    if (!g) {
        g = [[NSLayoutGuide new] autorelease];
        objc_setAssociatedObject(self, &kGuide, g, OBJC_ASSOCIATION_RETAIN);
        g.identifier = @"NSViewSafeAreaLayoutGuide";
        [self addLayoutGuide:g];
    }
    CGFloat c[4];
    sides(self, c);
    NSArray *k = @[
        [g.leftAnchor constraintEqualToAnchor:self.leftAnchor constant:c[0]],
        [g.rightAnchor constraintEqualToAnchor:self.rightAnchor constant:c[1]],
        [g.topAnchor constraintEqualToAnchor:self.topAnchor constant:c[2]],
        [g.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:c[3]]
    ];
    [NSLayoutConstraint activateConstraints:k];
    objc_setAssociatedObject(self, &kSides, k, OBJC_ASSOCIATION_RETAIN);
    if (!guided) guided = [[NSHashTable weakObjectsHashTable] retain];
    [guided addObject:self];
    return g;
}

@end

// Scroll views that keep clear of the bar
static NSHashTable *adjusted;
static void inset(NSScrollView *);

static void (*old_layoutWindow)(NSWindow *, SEL);

static void layoutWindow(NSWindow *self, SEL s) {
    old_layoutWindow(self, s);
    BOOL changed = NO;
    for (NSView *v in guided.allObjects) {
        if (v.window == self) {
            NSArray *k = objc_getAssociatedObject(v, &kSides);
            CGFloat c[4];
            sides(v, c);
            for (int i = 0; i < 4; i++) {
                if ([k[i] constant] != c[i]) {
                    [k[i] setConstant:c[i]];
                    changed = YES;
                }
            }
        }
    }
    if (changed) old_layoutWindow(self, s);
    for (NSScrollView *v in adjusted.allObjects)
        if (v.window == self) inset(v);
}

// A scroll view below the bar starts its content where the bar ends, and lets it go on underneath.
static void (*old_tileScroll)(NSScrollView *, SEL);

static void inset(NSScrollView *v) {
    // One inside another goes under the bar with it
    if (!v.automaticallyAdjustsContentInsets || !v.window || v.enclosingScrollView) return;
    if (!adjusted) adjusted = [[NSHashTable weakObjectsHashTable] retain];
    [adjusted addObject:v];
    NSEdgeInsets now = v.contentInsets, want = v.safeAreaInsets;
    NSClipView *c = v.contentView;
    CGFloat y = NSMinY(c.bounds);
    if (!NSEdgeInsetsEqual(now, want)) {
        v.contentInsets = want;
        if ([c.documentView isKindOfClass:[NSTableView class]])
            [c.documentView setFrameSize:NSMakeSize(NSWidth([c.documentView frame]), NSHeight(c.bounds))];
    }
    // Until somebody scrolls it, it stays at the top.
    if (!c.documentView || !c.isFlipped || y == -want.top ||
        (y != -now.top && (y > 0 || objc_getAssociatedObject(v, &kScrolled))))
        return;
    [c scrollToPoint:NSMakePoint(NSMinX(c.bounds), -want.top)];
    [v reflectScrolledClipView:c];
}

// A table fills the space there is, and that ends at the bar: as high as all of the scroll view, a list of three rows
// could be scrolled.
static void (*old_tableSize)(NSTableView *, SEL, NSSize);

static void tableSize(NSTableView *self, SEL s, NSSize z) {
    NSClipView *c = (id)self.superview;
    NSScrollView *v = self.enclosingScrollView;
    if (v && c == v.contentView && z.height == NSHeight(c.bounds)) {
        NSEdgeInsets i = v.contentInsets;
        NSInteger n = self.numberOfRows;
        z.height = MAX(n > 0 ? NSMaxY([self rectOfRow:n - 1]) : 0, z.height - i.top - i.bottom);
    }
    old_tableSize(self, s, z);
}

static void tileScroll(NSScrollView *self, SEL s) {
    // A scroller and the list next to it can make each other come and go forever
    static int deep;
    if (deep > 6) return;
    deep++;
    old_tileScroll(self, s);
    deep--;
    // Before the window has a size, a scroller left the contents -15 points wide. No constraint can be met with that,
    // and the whole window stayed empty.
    for (NSView *v in self.subviews) {
        NSRect f = v.frame;
        if (f.size.width < 0 || f.size.height < 0) {
            f.size.width = MAX(0, f.size.width);
            f.size.height = MAX(0, f.size.height);
            v.frame = f;
        }
    }
    inset(self);
}

static void (*old_wheel)(NSScrollView *, SEL, NSEvent *);

static void wheel(NSScrollView *self, SEL s, NSEvent *e) {
    objc_setAssociatedObject(self, &kScrolled, @YES, OBJC_ASSOCIATION_RETAIN);
    old_wheel(self, s, e);
}

static void (*old_setDocument)(NSScrollView *, SEL, NSView *);

static void setDocument(NSScrollView *self, SEL s, NSView *v) {
    old_setDocument(self, s, v);
    inset(self);
}

static void insetAll(NSView *v) {
    if ([v isKindOfClass:[NSScrollView class]]) inset((id)v);
    for (NSView *c in v.subviews)
        insetAll(c);
}

// For the look: what covers the content has changed.
void SOWSafeAreaChanged(NSWindow *w) { insetAll(w.contentView); }

// A clip view is the way up that its document is, so a new document can turn it over. Darling kept the coordinates it
// had worked out before: the Privacy Report hung at the bottom of its window with its first lines upside down. A step
// there and back has them worked out again (NSView's own, so that nothing scrolls).
static void (*old_clipDocument)(NSClipView *, SEL, NSView *);

static void clipDocument(NSClipView *self, SEL s, NSView *v) {
    BOOL was = self.isFlipped;
    old_clipDocument(self, s, v);
    if (self.isFlipped == was) return;
    static void (*put)(NSView *, SEL, NSRect);
    if (!put) put = (void *)class_getMethodImplementation([NSView class], @selector(setBounds:));
    NSRect b = self.bounds;
    put(self, @selector(setBounds:), NSOffsetRect(b, 0, 1));
    put(self, @selector(setBounds:), b);
}

// On a Mac the sidebar floats, and Safari keeps the page 8 points clear of it. Here it ends at the page, and the 8
// points were a white strip.
static void (*old_beside)(id, SEL, BOOL);

static void beside(id self, SEL s, BOOL collapsed) { old_beside(self, s, YES); }

__attribute__((constructor)) static void install(void) {
    REPLACE("BrowserWindowContentSplitViewController",
            "_updateAdditionalSafeAreaInsetsForMainContentWithSidebarCollapsed:", beside);
    REPLACE("NSView", "_safeAreaInsetsFromSuperview", inherited);
    REPLACE("NSView", "addLayoutGuide:", addGuide);
    REPLACE("NSClipView", "setDocumentView:", clipDocument);
    REPLACE("NSScrollView", "tile", tileScroll);
    REPLACE("NSScrollView", "scrollWheel:", wheel);
    REPLACE("NSScrollView", "setDocumentView:", setDocument);
    REPLACE("NSWindow", "layoutIfNeeded", layoutWindow);
    Method m = class_getInstanceMethod([NSTableView class], @selector(setFrameSize:));
    old_tableSize = (void *)method_getImplementation(m);
    class_replaceMethod([NSTableView class], @selector(setFrameSize:), (IMP)tableSize, method_getTypeEncoding(m));
}
