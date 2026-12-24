// LPLinkView (LinkPresentation), which Darling lacks: a link shown as a card with its picture, title and site.
// The class itself is a stub made by tools/stubgen.py; this gives it its methods.
#import "sow.h"

@interface NSObject (LinkMetadata)
- (NSURL *)URL;
- (NSURL *)originalURL;
- (NSString *)title;
- (id)imageProvider;
- (id)iconProvider;
@end
static const void *Data = &Data, *Picture = &Picture, *Inset = &Inset, *Back = &Back;

static void load(NSView *self, id provider, BOOL retry) {
    if (!provider || ![provider respondsToSelector:@selector(loadObjectOfClass:completionHandler:)]) return;
    [(NSItemProvider *)provider loadObjectOfClass:[NSImage class]
                                completionHandler:^(id image, NSError *e) {
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        if (image) {
                                            objc_setAssociatedObject(self, Picture, image, OBJC_ASSOCIATION_RETAIN);
                                            [self setNeedsDisplay:YES];
                                        }
                                    });
                                }];
}

static void setMetadata(NSView *self, SEL s, id m) {
    objc_setAssociatedObject(self, Data, m, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(self, Picture, nil, OBJC_ASSOCIATION_RETAIN);
    @try {
        load(self, [m imageProvider] ?: [m iconProvider], NO);
    } @catch (NSException *e) {}
    [self setNeedsDisplay:YES];
}

static id metadata(NSView *self, SEL s) { return objc_getAssociatedObject(self, Data); }

static id initWithMetadata(NSView *self, SEL s, id m) {
    if ((self = [self initWithFrame:NSZeroRect])) setMetadata(self, s, m);
    return self;
}

static id initWithURL(NSView *self, SEL s, NSURL *u) {
    id m = [[objc_getClass("LPLinkMetadata") new] autorelease];
    [m performSelector:@selector(setURL:) withObject:u];
    return initWithMetadata(self, s, m);
}

// Room that the owner keeps for itself: the Start Page puts the day of the visit at the bottom.
static void setInset(NSView *self, SEL s, NSEdgeInsets i) {
    objc_setAssociatedObject(self, Inset, [NSValue valueWithEdgeInsets:i], OBJC_ASSOCIATION_RETAIN);
    [self setNeedsDisplay:YES];
}

static NSEdgeInsets inset(NSView *self, SEL s) { return [objc_getAssociatedObject(self, Inset) edgeInsetsValue]; }

static void setBack(NSView *self, SEL s, NSColor *c) {
    objc_setAssociatedObject(self, Back, c, OBJC_ASSOCIATION_RETAIN);
    [self setNeedsDisplay:YES];
}

static NSSize size(NSView *self, SEL s) { return NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric); }

static BOOL flipped(NSView *self, SEL s) { return YES; }

// One line; Darling's drawInRect: goes on past the edge instead of ending in dots
static void line(NSString *t, NSRect r, NSDictionary *look) {
    if ([t sizeWithAttributes:look].width > NSWidth(r)) {
        NSUInteger low = 0, high = t.length;
        NSString * (^cut)(NSUInteger) = ^(NSUInteger n) {
            if (n) n = NSMaxRange([t rangeOfComposedCharacterSequenceAtIndex:n - 1]);
            return [[[t substringToIndex:n] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                stringByAppendingString:@"\u2026"];
        };
        while (low < high) {
            NSUInteger n = (low + high + 1) / 2;
            if ([cut(n) sizeWithAttributes:look].width <= NSWidth(r))
                low = n;
            else
                high = n - 1;
        }
        t = cut(low);
    }
    [t drawAtPoint:r.origin withAttributes:look];
}

static void draw(NSView *self, SEL s, NSRect dirty) {
    id m = metadata(self, s);
    NSURL *u = [m URL] ?: [m originalURL];
    NSImage *picture = objc_getAssociatedObject(self, Picture);
    NSRect all = self.bounds, b = all;
    NSEdgeInsets i = inset(self, s);
    b.origin = NSMakePoint(i.left, i.top);
    b.size.width -= i.left + i.right;
    b.size.height -= i.top + i.bottom;
    NSRect text = NSMakeRect(NSMinX(b) + 12, NSMaxY(b) - 39, NSWidth(b) - 24, 32);
    NSString *title = [m title].length ? [m title] : u.absoluteString ?: @"";
    [[NSBezierPath bezierPathWithRoundedRect:all xRadius:12 yRadius:12] addClip];
    [(objc_getAssociatedObject(self, Back) ?: NSColor.controlBackgroundColor) setFill];
    NSRectFillUsingOperation(all, NSCompositingOperationSourceOver);
    NSRect top = NSMakeRect(NSMinX(b), NSMinY(b), NSWidth(b), MAX(0, NSHeight(b) - 46));
    NSSize p = picture.size;
    [[NSColor.labelColor colorWithAlphaComponent:0.06] setFill];
    NSRectFillUsingOperation(top, NSCompositingOperationSourceOver);
    // Fills the space, cut at the edges; a small icon stays small
    if (picture && p.width > 0 && p.height > 0 && NSHeight(top) > 0) {
        CGFloat k = MAX(NSWidth(top) / p.width, NSHeight(top) / p.height);
        if (p.width <= 64) k = 1;
        [NSGraphicsContext saveGraphicsState];
        NSRectClip(top);
        [picture drawInRect:NSMakeRect(NSMidX(top) - p.width * k / 2, NSMidY(top) - p.height * k / 2, p.width * k,
                                       p.height * k)
                   fromRect:NSZeroRect
                  operation:NSCompositingOperationSourceOver
                   fraction:1
             respectFlipped:YES
                      hints:nil];
        [NSGraphicsContext restoreGraphicsState];
    } else if (title.length && NSHeight(top) > 40) { // like the Favorites without a picture
        NSDictionary *look = @{
            NSFontAttributeName : [NSFont systemFontOfSize:44],
            NSForegroundColorAttributeName : NSColor.tertiaryLabelColor
        };
        NSString *name = [u.host hasPrefix:@"www."] ? [u.host substringFromIndex:4] : u.host ?: title, *letter = [[name substringToIndex:MIN(name.length, 1)] uppercaseString];
        NSSize z = [letter sizeWithAttributes:look];
        [letter drawAtPoint:NSMakePoint(NSMidX(top) - z.width / 2, NSMidY(top) - z.height / 2) withAttributes:look];
    }
    line(
        title, NSMakeRect(NSMinX(text), NSMinY(text), NSWidth(text), 16),
        @{NSFontAttributeName : [NSFont boldSystemFontOfSize:12], NSForegroundColorAttributeName : NSColor.labelColor});
    line(u.host ?: @"", NSMakeRect(NSMinX(text), NSMinY(text) + 17, NSWidth(text), 15), @{
        NSFontAttributeName : [NSFont systemFontOfSize:11],
        NSForegroundColorAttributeName : NSColor.secondaryLabelColor
    });
}

__attribute__((constructor)) static void install(void) {
    void (^add)(void) = ^{
        Class c = objc_getClass("LPLinkView");
        if (!c) return;
        class_addMethod(c, @selector(initWithURL:), (IMP)initWithURL, "@@:@");
        class_addMethod(c, sel_registerName("initWithMetadata:"), (IMP)initWithMetadata, "@@:@");
        class_addMethod(c, sel_registerName("setMetadata:"), (IMP)setMetadata, "v@:@");
        class_addMethod(c, sel_registerName("metadata"), (IMP)metadata, "@@:");
        class_addMethod(c, sel_registerName("setContentInset:"), (IMP)setInset, "v@:{NSEdgeInsets=dddd}");
        class_addMethod(c, sel_registerName("contentInset"), (IMP)inset, "{NSEdgeInsets=dddd}@:");
        class_addMethod(c, sel_registerName("_setOverrideBackgroundColor:"), (IMP)setBack, "v@:@");
        class_addMethod(c, @selector(intrinsicContentSize), (IMP)size, "{CGSize=dd}@:");
        class_addMethod(c, @selector(isFlipped), (IMP)flipped, "c@:");
        class_addMethod(c, @selector(drawRect:), (IMP)draw, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}");
    };
    // The stub library may load after this one; the Start Page of a first window comes before the main queue
    if (objc_getClass("LPLinkView"))
        add();
    else
        dispatch_async(dispatch_get_main_queue(), add);
}
