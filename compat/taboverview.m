// The pictures of pages in the overview of the tabs. Safari takes the height of the window's bar off the page's to
// get the picture's shape. Here the page begins below the bar already, so the shape was too low and the picture lost
// its top and its left edge.
#import "sow.h"
#include <objc/message.h>

@interface NSView (SOWPicture)
- (NSView *)boundWKView;
@end
static void (*old_frame)(NSView *, SEL, NSRect);

static void frame(NSView *self, SEL s, NSRect r) {
    NSSize page = [self respondsToSelector:@selector(boundWKView)] ? self.boundWKView.bounds.size : NSZeroSize,
           tile = self.superview.bounds.size;
    if (page.width > 0 && page.height > 0 && NSHeight(r) > 0 && tile.width > 0 && NSWidth(r) > tile.width) {
        CGFloat w = MAX(tile.width, round(NSHeight(r) * page.width / page.height));
        if (w < NSWidth(r)) {
            r.origin.x = 0;
            r.size.width = w;
        }
    }
    old_frame(self, s, r);
}

// WebKit makes such a picture as large as the page and it is made small when it is drawn, on a Mac with Core
// Animation's care. Here every fourth pixel was seen and letters were in shreds. So the picture is asked for at twice
// the size it is shown in.
@interface NSView (SOWThumbnail)
- (CGSize)maximumSnapshotSize;
- (void)setMaximumSnapshotSize:(CGSize)s;
@end

static void sized(NSView *self, SEL s, NSSize n) {
    struct objc_super up = {self, class_getSuperclass(objc_getClass("_WKThumbnailView"))};
    ((void (*)(struct objc_super *, SEL, NSSize))objc_msgSendSuper)(&up, s, n);
    CGFloat k = 2 * (self.window.backingScaleFactor ?: 1), had = self.maximumSnapshotSize.width;
    if (n.width > 60 && n.height > 40 && (had <= 0 || n.width * k > had * 1.1))
        self.maximumSnapshotSize = CGSizeMake(n.width * k, n.height * k);
}

__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("VisualTabPickerWebViewThumbnailView");
    Method m = c ? class_getInstanceMethod(c, @selector(setFrame:)) : NULL;
    if (!m) return;
    old_frame = (void *)method_getImplementation(m);
    class_replaceMethod(c, @selector(setFrame:), (IMP)frame, method_getTypeEncoding(m));
    c = objc_getClass("_WKThumbnailView");
    if (c && class_getInstanceMethod(c, @selector(setMaximumSnapshotSize:)))
        class_addMethod(c, @selector(setFrameSize:), (IMP)sized, "v@:{CGSize=dd}");
}
