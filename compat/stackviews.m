// Views that only arrange others (stack and grid views): where their first line of text is, and controls that stick out of them.
#import "sow.h"
@interface NSView (Arranging)
- (NSRect)calculateVisibleRect;
@end

static CGFloat heightOf(NSView *v) { CGFloat h = v.intrinsicContentSize.height; return h > 0 ? h : NSHeight([v alignmentRectForFrame:v.frame]); }
// The first line is that of the first view, or in a row that of the view where it is lowest, so a label beside the stack view is level with it.
static CGFloat baseline(NSStackView *self, BOOL first) {
    CGFloat result = 0, row = 0; NSMutableArray *views = [NSMutableArray array];
    for (NSView *v in self.arrangedSubviews) if (!v.hidden) { [views addObject:v]; row = MAX(row, heightOf(v)); }
    NSEdgeInsets e = self.edgeInsets; if (!views.count) return 0;
    if (self.orientation == NSUserInterfaceLayoutOrientationVertical) return first ? e.top + [views[0] firstBaselineOffsetFromTop] : e.bottom + [views.lastObject lastBaselineOffsetFromBottom];
    NSLayoutAttribute a = self.alignment;
    for (NSView *v in views) {
        CGFloat room = a == NSLayoutAttributeCenterY ? (row - heightOf(v)) / 2 : a == (first ? NSLayoutAttributeBottom : NSLayoutAttributeTop) ? row - heightOf(v) : 0;
        result = MAX(result, room + (first ? v.firstBaselineOffsetFromTop : v.lastBaselineOffsetFromBottom));
    }
    return result + (first ? e.top : e.bottom);
}
@implementation NSStackView (Baseline)
- (CGFloat)firstBaselineOffsetFromTop { return baseline(self, YES); }
- (CGFloat)lastBaselineOffsetFromBottom { return baseline(self, NO); }
@end

// The frame of a button or pop-up button is a little larger than what is lined up, and views don't clip on macOS: its edge shows outside too.
static NSRect (*old_visible)(NSView *, SEL);
static NSRect visible(NSView *self, SEL s) {
    NSRect r = old_visible(self, s); static Class grid; if (!grid) grid = objc_getClass("NSGridView");
    if (NSIsEmptyRect(r) || self.layer || !self.superview || !([self isKindOfClass:grid] || [self isKindOfClass:[NSStackView class]])) return r;
    return NSIntersectionRect([self convertRect:self.superview.visibleRect fromView:self.superview], NSInsetRect(self.bounds, -4, -4));
}
// A stack view holds a label at the height it asks for. One that wraps at the width it was given asks for one line only, and lost the others.
@interface NSTextField (Wrapping) - (BOOL)_wrapsAtLayoutWidth; @end
static NSSize (*old_labelSize)(NSTextField *, SEL);
static NSSize labelSize(NSTextField *self, SEL s) {
    NSSize z = old_labelSize(self, s); CGFloat w = NSWidth(self.frame); if (self.editable || w <= 0 || w >= z.width || ![self.superview isKindOfClass:[NSStackView class]] || ![self _wrapsAtLayoutWidth]) return z;
    z.height = MAX(z.height, [self.cell cellSizeForBounds:NSMakeRect(0, 0, w, 1e5)].height); return z;
}
__attribute__((constructor)) static void install(void) {
    if ([NSTextField instancesRespondToSelector:@selector(_wrapsAtLayoutWidth)]) old_labelSize = (void *)method_setImplementation(class_getInstanceMethod([NSTextField class], @selector(intrinsicContentSize)), (IMP)labelSize);
    Method m = class_getInstanceMethod([NSView class], @selector(calculateVisibleRect)); if (m) old_visible = (void *)method_setImplementation(m, (IMP)visible);
}
