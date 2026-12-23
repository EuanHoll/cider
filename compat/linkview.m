// LPLinkView (LinkPresentation), which Darling lacks: a link shown as a card with its picture, title and site.
// The class itself is a stub made by tools/stubgen.py; this gives it its methods.
#import "sow.h"

@interface NSObject (LinkMetadata) - (NSURL *)URL; - (NSURL *)originalURL; - (NSString *)title; - (id)imageProvider; - (id)iconProvider; @end
static const void *Data = &Data, *Picture = &Picture;
static void load(NSView *self, id provider, BOOL retry) {
    if (!provider || ![provider respondsToSelector:@selector(loadObjectOfClass:completionHandler:)]) return;
    [(NSItemProvider *)provider loadObjectOfClass:[NSImage class] completionHandler:^(id image, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (image) { objc_setAssociatedObject(self, Picture, image, OBJC_ASSOCIATION_RETAIN); [self setNeedsDisplay:YES]; } });
    }];
}
static void setMetadata(NSView *self, SEL s, id m) {
    objc_setAssociatedObject(self, Data, m, OBJC_ASSOCIATION_RETAIN); objc_setAssociatedObject(self, Picture, nil, OBJC_ASSOCIATION_RETAIN);
    @try { load(self, [m imageProvider] ?: [m iconProvider], NO); } @catch (NSException *e) {}
    [self setNeedsDisplay:YES];
}
static id metadata(NSView *self, SEL s) { return objc_getAssociatedObject(self, Data); }
static id initWithMetadata(NSView *self, SEL s, id m) { if ((self = [self initWithFrame:NSZeroRect])) setMetadata(self, s, m); return self; }
static id initWithURL(NSView *self, SEL s, NSURL *u) {
    id m = [[objc_getClass("LPLinkMetadata") new] autorelease]; [m performSelector:@selector(setURL:) withObject:u]; return initWithMetadata(self, s, m);
}
static NSSize size(NSView *self, SEL s) { return NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric); }
static BOOL flipped(NSView *self, SEL s) { return YES; }
static void draw(NSView *self, SEL s, NSRect dirty) {
    id m = metadata(self, s); NSURL *u = [m URL] ?: [m originalURL]; NSImage *picture = objc_getAssociatedObject(self, Picture);
    NSRect b = self.bounds, text = NSInsetRect(b, 10, 7); text.size.height = 32; text.origin.y = NSMaxY(b) - 39;
    [NSColor.controlBackgroundColor setFill]; NSRectFill(b);
    NSRect top = NSMakeRect(0, 0, NSWidth(b), MAX(0, NSHeight(b) - 46)); NSSize p = picture.size;
    [[NSColor.labelColor colorWithAlphaComponent:0.06] setFill]; NSRectFillUsingOperation(top, NSCompositingOperationSourceOver);
    if (picture && p.width > 0 && p.height > 0 && NSHeight(top) > 0) {  // fills the space, cut at the edges; a small icon stays small
        CGFloat k = MAX(NSWidth(top) / p.width, NSHeight(top) / p.height); if (p.width <= 64) k = 1;
        [NSGraphicsContext saveGraphicsState]; NSRectClip(top);
        [picture drawInRect:NSMakeRect(NSMidX(top) - p.width * k / 2, NSMidY(top) - p.height * k / 2, p.width * k, p.height * k) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        [NSGraphicsContext restoreGraphicsState];
    }
    NSMutableParagraphStyle *cut = [[NSMutableParagraphStyle new] autorelease]; cut.lineBreakMode = NSLineBreakByTruncatingTail;
    [([m title].length ? [m title] : u.absoluteString ?: @"") drawInRect:NSMakeRect(NSMinX(text), NSMinY(text), NSWidth(text), 16) withAttributes:@{ NSFontAttributeName: [NSFont boldSystemFontOfSize:12], NSForegroundColorAttributeName: NSColor.labelColor, NSParagraphStyleAttributeName: cut }];
    [(u.host ?: @"") drawInRect:NSMakeRect(NSMinX(text), NSMinY(text) + 17, NSWidth(text), 15) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: NSColor.secondaryLabelColor, NSParagraphStyleAttributeName: cut }];
}
__attribute__((constructor)) static void install(void) {
    void (^add)(void) = ^{
        Class c = objc_getClass("LPLinkView"); if (!c) return;
        class_addMethod(c, @selector(initWithURL:), (IMP)initWithURL, "@@:@"); class_addMethod(c, sel_registerName("initWithMetadata:"), (IMP)initWithMetadata, "@@:@");
        class_addMethod(c, sel_registerName("setMetadata:"), (IMP)setMetadata, "v@:@"); class_addMethod(c, sel_registerName("metadata"), (IMP)metadata, "@@:");
        class_addMethod(c, @selector(intrinsicContentSize), (IMP)size, "{CGSize=dd}@:"); class_addMethod(c, @selector(isFlipped), (IMP)flipped, "c@:");
        class_addMethod(c, @selector(drawRect:), (IMP)draw, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}");
    };
    if (objc_getClass("LPLinkView")) add(); else dispatch_async(dispatch_get_main_queue(), add);  // the stub library may load after this one; the Start Page of a first window comes before the main queue
}
