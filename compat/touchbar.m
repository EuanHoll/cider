// NSPopoverTouchBarItem: keeps what it is told. There is no Touch Bar to show it on.
#import "sow.h"
#import <AppKit/NSPopoverTouchBarItem.h>

@implementation NSPopoverTouchBarItem (Compat)
SOW_OBJECT(customizationLabel, setCustomizationLabel)
SOW_OBJECT(collapsedRepresentation, setCollapsedRepresentation)
SOW_OBJECT(collapsedRepresentationImage, setCollapsedRepresentationImage)
SOW_OBJECT(collapsedRepresentationLabel, setCollapsedRepresentationLabel)
SOW_OBJECT(pressAndHoldTouchBar, setPressAndHoldTouchBar)
SOW_VALUE(BOOL, showsCloseButton, setShowsCloseButton, YES)
- (id)popoverTouchBar { id bar = objc_getAssociatedObject(self, @selector(popoverTouchBar)); if (!bar) { bar = [[NSTouchBar new] autorelease]; objc_setAssociatedObject(self, @selector(popoverTouchBar), bar, OBJC_ASSOCIATION_RETAIN); } return bar; }
- (void)setPopoverTouchBar:(id)bar { objc_setAssociatedObject(self, @selector(popoverTouchBar), bar, OBJC_ASSOCIATION_RETAIN); }
- (NSView *)view { return self.collapsedRepresentation; }
- (void)showPopover:(id)sender {}
- (void)dismissPopover:(id)sender {}
- (id)makeStandardActivatePopoverGestureRecognizer { return [[NSClickGestureRecognizer new] autorelease]; }
@end
