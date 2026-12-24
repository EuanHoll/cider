// Views as on macOS: scroll bars, frames that are no numbers, masks, clipping, and drawing what comes into sight.
#import "fixes.h"

// A scroll bar took its direction from its first frame. One made before its scroll view had a size stood upright for
// good, with a dot for a knob.
static BOOL (*old_upright)(NSScroller *, SEL);

static BOOL upright(NSScroller *self, SEL s) {
    NSScrollView *v = (id)self.superview;
    if ([v isKindOfClass:[NSScrollView class]] && v.horizontalScroller == self) return NO;
    return old_upright(self, s);
}

// A web page's scroll bar is a layer whose top is at 0; its picture was drawn upside down there.
static void (*old_drawScroller)(id, SEL, CALayer *, CGContextRef);

static void drawScroller(id self, SEL s, CALayer *l, CGContextRef c) {
    CGContextSaveGState(c);
    if ([l contentsAreFlipped]) {
        CGContextTranslateCTM(c, 0, CGRectGetMinY(l.bounds) + CGRectGetMaxY(l.bounds));
        CGContextScaleCTM(c, 1, -1);
    }
    old_drawScroller(self, s, l, c);
    CGContextRestoreGState(c);
}

// And its knob kept its last place or length when the page scrolled or grew just after the bar had been drawn: a new
// value asked for no new picture.
static void (*old_knobAt)(id, SEL, double), (*old_knobLong)(id, SEL, double);

static void knobAt(NSScroller *self, SEL s, double v) {
    BOOL same = self.doubleValue == v;
    old_knobAt(self, s, v);
    if (!same) [self setNeedsDisplay:YES];
}

static void knobLong(NSScroller *self, SEL s, double v) {
    BOOL same = self.knobProportion == v;
    old_knobLong(self, s, v);
    if (!same) [self setNeedsDisplay:YES];
}

// Views with a layer that drew only a part of themselves, as no more could be seen; see visible() below.
static NSHashTable *cuts;

// asked for once in a turn, when a frame changed: nothing else asks a view that is not to be drawn what shows of it
static void moreRoom(void) {
    static BOOL asked;
    if (asked || !cuts.count || ![NSThread isMainThread]) return;
    asked = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        asked = NO;
        for (NSView *v in cuts.allObjects)
            if (v.window) [v visibleRect];
    });
}

// One frame that is not a number would stop the layout of the whole window.
static CGFloat number(CGFloat v, CGFloat was) { return isfinite(v) ? v : isfinite(was) ? was : 0; }

static void (*old_setFrameOrigin)(NSView *, SEL, NSPoint), (*old_setFrameSize)(NSView *, SEL, NSSize),
    (*old_setFrame)(NSView *, SEL, NSRect);

static void complain(NSView *self, NSRect r) {
    static int n;
    if (n++ < 5) {
        NSLog(@"frame %@ for %@ %@", NSStringFromRect(r), self,
              getenv("SOW_THROWS") ? [NSThread callStackSymbols] : @"");
    }
}

static void setFrameOrigin(NSView *self, SEL s, NSPoint p) {
    if (!isfinite(p.x) || !isfinite(p.y)) {
        complain(self, (NSRect){p, NSZeroSize});
        p = NSMakePoint(number(p.x, NSMinX(self.frame)), number(p.y, NSMinY(self.frame)));
    }
    old_setFrameOrigin(self, s, p);
    moreRoom();
}

static void setFrameSize(NSView *self, SEL s, NSSize z) {
    if (!isfinite(z.width) || !isfinite(z.height)) {
        complain(self, (NSRect){NSZeroPoint, z});
        z = NSMakeSize(number(z.width, NSWidth(self.frame)), number(z.height, NSHeight(self.frame)));
    }
    old_setFrameSize(self, s, z);
    moreRoom();
}

static void setFrame(NSView *self, SEL s, NSRect r) {
    if (!isfinite(r.origin.x + r.origin.y + r.size.width + r.size.height)) {
        NSRect f = self.frame;
        complain(self, r);
        r = NSMakeRect(number(r.origin.x, f.origin.x), number(r.origin.y, f.origin.y),
                       number(r.size.width, f.size.width), number(r.size.height, f.size.height));
    }
    old_setFrame(self, s, r);
}

// The mask of a layer grows with it like a sublayer, if it says so (autoresizingMask). Without that the soft right
// edge Safari gives a long address stayed where it was when the page came, and in a larger window half the field was
// empty.
// As for sublayers
static void share(CGFloat *at, CGFloat *size, CGFloat more, BOOL before, BOOL sizable, BOOL after) {
    int n = before + after;
    CGFloat own = sizable ? n ? more / 3 : more : 0;
    if (before) *at += (more - own) / n;
    *size += own;
}

static void (*old_resizeSublayers)(CALayer *, SEL, CGSize);

static void resizeSublayers(CALayer *self, SEL s, CGSize was) {
    old_resizeSublayers(self, s, was);
    CALayer *mask = self.mask;
    CAAutoresizingMask m = mask.autoresizingMask;
    if (!m) return;
    CGSize z = self.bounds.size;
    CGRect f = mask.frame, g = f;
    share(&g.origin.x, &g.size.width, z.width - was.width, !!(m & kCALayerMinXMargin), !!(m & kCALayerWidthSizable),
          !!(m & kCALayerMaxXMargin));
    share(&g.origin.y, &g.size.height, z.height - was.height, !!(m & kCALayerMinYMargin), !!(m & kCALayerHeightSizable),
          !!(m & kCALayerMaxYMargin));
    g = CGRectIntegral(CGRectStandardize(g));
    if (!CGRectEqualToRect(f, g)) mask.frame = g;
}

// Since macOS 14 a view can show outside its superview, unless that clips. Here for views with a layer; others are
// drawn through their superview. And a view that wasn't visible when it should have been drawn is drawn once it is,
// instead of never. A view with a layer keeps what it drew. If that was only the part to be seen then, it is drawn
// again when more of it shows: a long address stayed as wide as the address field was when the page came. What
// scrolls is drawn again by its scroll view.
static char undrawn, cut;

static void again(NSView *self) {
    static char asked;
    if (objc_getAssociatedObject(self, &asked)) return;
    objc_setAssociatedObject(self, &asked, @YES, OBJC_ASSOCIATION_RETAIN);
    [self retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(self, &asked, nil, OBJC_ASSOCIATION_RETAIN);
        [self setNeedsDisplay:YES];
        [self release];
    });
}

static NSRect (*old_visible)(NSView *, SEL);

static NSRect visible(NSView *self, SEL s) {
    NSView *v = self.superview;
    NSRect r = NSZeroRect;
    if (!self.layer || !v) {
        r = old_visible(self, s);
    } else if (!self.isHiddenOrHasHiddenAncestor) {
        while (v.superview && v.layer && !v.clipsToBounds && !v.layer.masksToBounds &&
               ![v isKindOfClass:[NSClipView class]])
            v = v.superview;
        r = NSIntersectionRect([self convertRect:v.visibleRect fromView:v], self.bounds);
        NSValue *had = objc_getAssociatedObject(self, &cut);
        if (had && !NSIsEmptyRect(r) && !NSContainsRect(NSInsetRect(had.rectValue, -.5, -.5), r)) again(self);
    }
    if (!NSIsEmptyRect(r) && objc_getAssociatedObject(self, &undrawn)) {
        objc_setAssociatedObject(self, &undrawn, nil, OBJC_ASSOCIATION_RETAIN);
        again(self);
    }
    return r;
}

// A view that clips what is in it does so in its layer too; Darling only took a note. The address ran over the
// buttons and out of its field in a small window.
static void (*old_setClips)(NSView *, SEL, BOOL);

static void setClips(NSView *self, SEL s, BOOL on) {
    old_setClips(self, s, on);
    self.layer.masksToBounds = on;
}

static CALayer *(*old_backing)(NSView *, SEL);

static CALayer *backing(NSView *self, SEL s) {
    CALayer *l = old_backing(self, s);
    if (self.clipsToBounds) l.masksToBounds = YES;
    return l;
}

static void (*old_displayDirty)(NSView *, SEL);

static void displayDirty(NSView *self, SEL s) {
    if (self.needsDisplay && !NSIsEmptyRect(self.bounds) && NSIsEmptyRect(self.visibleRect))
        objc_setAssociatedObject(self, &undrawn, @YES, OBJC_ASSOCIATION_RETAIN);
    old_displayDirty(self, s);
}

static void (*old_displayRect)(NSView *, SEL, NSRect);

static void displayRect(NSView *self, SEL s, NSRect r) {
    if (self.layer) {
        NSRect seen = self.visibleRect;
        NSValue *had = objc_getAssociatedObject(self, &cut);
        BOOL part = !NSIsEmptyRect(seen) && !NSContainsRect(NSInsetRect(seen, -.5, -.5), self.bounds);
        if (part && (!had || NSContainsRect(r, seen)) && !self.enclosingScrollView) {
            if (!cuts) cuts = [[NSHashTable weakObjectsHashTable] retain];
            [cuts addObject:self];
            objc_setAssociatedObject(self, &cut, [NSValue valueWithRect:seen], OBJC_ASSOCIATION_RETAIN);
        } else if (had && !part && NSContainsRect(r, self.bounds)) {
            objc_setAssociatedObject(self, &cut, nil, OBJC_ASSOCIATION_RETAIN);
            [cuts removeObject:self];
        }
    }
    old_displayRect(self, s, r);
}

void SOWInstallViews(void) {
    REPLACE("NSScrollerImp", "drawLayer:inContext:", drawScroller);
    REPLACE("NSScrollerImp", "setDoubleValue:", knobAt);
    REPLACE("NSScrollerImp", "setKnobProportion:", knobLong);
    REPLACE("NSScroller", "isVertical", upright);
    REPLACE("NSView", "setFrameOrigin:", setFrameOrigin);
    REPLACE("NSView", "setFrameSize:", setFrameSize);
    REPLACE("NSView", "setFrame:", setFrame);
    REPLACE("NSView", "calculateVisibleRect", visible);
    REPLACE("CALayer", "resizeSublayersWithOldSize:", resizeSublayers);
    REPLACE("NSView", "setClipsToBounds:", setClips);
    REPLACE("NSView", "makeBackingLayer", backing);
    REPLACE("NSView", "_displayIfNeededWithoutViewWillDraw", displayDirty);
    REPLACE("NSView", "displayRectIgnoringOpacity:", displayRect);
}
