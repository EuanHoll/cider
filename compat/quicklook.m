// The menu item that shows a preview of a link. WebKit insists that the class exists; Darling's QuickLookUI has none.
#import <AppKit/AppKit.h>

@interface QLPreviewMenuItem : NSMenuItem
@property (assign) id delegate;
@property NSInteger previewStyle;
- (void)close;
@end

@implementation QLPreviewMenuItem
@synthesize delegate, previewStyle;

- (void)close {
}

@end
