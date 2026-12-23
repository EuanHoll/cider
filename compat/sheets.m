// View controllers shown as a sheet of the window of another one.
#import "sow.h"
@interface NSViewController (Sheets)
- (NSArray *)presentedViewControllers; - (NSViewController *)presentingViewController;
@end
static char presentedKey, presenterKey;

@implementation NSViewController (Sheets)
- (NSArray *)presentedViewControllers { return [[objc_getAssociatedObject(self, &presentedKey) copy] autorelease]; }
- (NSViewController *)presentingViewController { return objc_getAssociatedObject(self, &presenterKey); }
- (void)presentViewControllerAsSheet:(NSViewController *)c {
    NSWindow *parent = self.view.window ?: [NSApp keyWindow];  // a hidden view of a stack view is in no window
    if (!c || !parent || c.presentingViewController) return;
    NSMutableArray *all = objc_getAssociatedObject(self, &presentedKey); if (!all) objc_setAssociatedObject(self, &presentedKey, all = [NSMutableArray array], OBJC_ASSOCIATION_RETAIN);
    [all addObject:c]; objc_setAssociatedObject(c, &presenterKey, self, OBJC_ASSOCIATION_ASSIGN);
    NSView *v = c.view; NSSize size = c.preferredContentSize; if (size.width <= 0 || size.height <= 0) size = v.fittingSize;
    if (size.width <= 0) size.width = NSWidth(v.frame); if (size.height <= 0) size.height = NSHeight(v.frame);
    if (getenv("SOW_LOG")) NSLog(@"sheet %@ view %@ fits %@", c, v, NSStringFromSize(v.fittingSize));
    NSWindow *sheet = [[[NSWindow alloc] initWithContentRect:(NSRect){ NSZeroPoint, size } styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES] autorelease];
    [sheet setReleasedWhenClosed:NO]; sheet.contentViewController = c; [sheet setContentSize:size];
    [parent beginSheet:sheet completionHandler:^(NSModalResponse r) { [sheet orderOut:nil]; sheet.contentViewController = nil; [parent makeKeyWindow]; }];
    // A view that gets its contents when it appears had no size before.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSSize now = v.fittingSize, old = sheet.contentView.frame.size; if (sheet.sheetParent != parent || (now.width <= old.width && now.height <= old.height)) return;
        [sheet setContentSize:NSMakeSize(MAX(now.width, old.width), MAX(now.height, old.height))]; [parent performSelector:sel_registerName("_setSheetOrigin")];
    });
}
- (void)dismissViewController:(NSViewController *)c {
    if (c == self && self.presentingViewController) return [self.presentingViewController dismissViewController:c];
    if (c.presentingViewController != self) return;
    [[c retain] autorelease]; NSWindow *sheet = c.view.window; objc_setAssociatedObject(c, &presenterKey, nil, OBJC_ASSOCIATION_ASSIGN); [objc_getAssociatedObject(self, &presentedKey) removeObject:c];
    if (sheet.sheetParent) [sheet.sheetParent endSheet:sheet]; else [sheet orderOut:nil];
}
- (void)dismissController:(id)sender { NSViewController *p = self.presentingViewController; if (p) [p dismissViewController:self]; else [self.view.window performClose:sender]; }
@end
