// The lists Safari shows like a menu under a field: known accounts, addresses, cards. The entry is taken when the
// button is let go over it. A Mac's table follows the mouse until then; Darling's returns at once, so that a click
// only marked the entry.
#import "sow.h"
#include <objc/runtime.h>

@interface NSObject (SOWMenuTable)
- (BOOL)_rowIsSelectableByUser:(NSInteger)r;
- (void)menuTableView:(NSTableView *)t mouseUpInRow:(NSInteger)r;
@end

static void down(NSTableView *self, SEL s, NSEvent *e) {
    [[self retain] autorelease];
    NSWindow *w = [[self.window retain] autorelease];
    for (;;) {
        [self mouseMoved:e];
        if (e.type == NSEventTypeLeftMouseUp) break;
        e = [w nextEventMatchingMask:NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged];
        if (!e || !w.isVisible) return;
    }
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    NSInteger r = NSPointInRect(p, self.visibleRect) ? [self rowAtPoint:p] : -1;
    if (r < 0 || ![self _rowIsSelectableByUser:r]) return;
    id d = self.delegate;
    if ([d respondsToSelector:@selector(menuTableView:mouseUpInRow:)]) [d menuTableView:self mouseUpInRow:r];
}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE")) return;
    Class c = objc_getClass("MenuTableView");
    Method m = class_getInstanceMethod(c, @selector(mouseDown:));
    if (m && class_getInstanceMethod(c, @selector(_rowIsSelectableByUser:)))
        class_replaceMethod(c, @selector(mouseDown:), (IMP)down, method_getTypeEncoding(m));
}
