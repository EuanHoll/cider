// AppKit additions Safari expects from macOS. Categories never replace what Darling already implements on the same
// class.
#import "sow.h"

@implementation NSTabViewItem (SafariOnWindows)
SOW_OBJECT(image, setImage)
SOW_OBJECT(toolTip, setToolTip) // of a tab: Safari hands it on to the tab's button
@end

@implementation NSApplication (SafariOnWindows)

- (NSWindow *)_mainWindow {
    return [self mainWindow];
}

- (NSWindow *)_keyWindow {
    return [self keyWindow];
}

@end

@implementation NSWindow (SafariOnWindows)

- (NSView *)_borderView {
    return [[self contentView] superview];
}

- (NSWindow *)_windowForToolbar {
    return self;
}
SOW_VALUE(NSInteger, contentTitlebarSeparatorStyle, setContentTitlebarSeparatorStyle, 0)
SOW_VALUE(BOOL, titlebarAppearsTransparentWhenFullscreen, setTitlebarAppearsTransparentWhenFullscreen, NO)
SOW_VALUE(BOOL, canHostLayersInWindowServer, setCanHostLayersInWindowServer, NO)
@end

@implementation NSTitlebarAccessoryViewController (SafariOnWindows)
SOW_VALUE(BOOL, allowsAutomaticSeparator, setAllowsAutomaticSeparator, YES)
@end

@implementation NSColor (SafariOnWindows)

+ (NSColor *)detailAccentColor {
    return [NSColor controlAccentColor];
}

@end

@implementation NSControl (SafariOnWindows)

- (NSWritingDirection)baseWritingDirection {
    return [[self cell] baseWritingDirection];
}

- (void)setBaseWritingDirection:(NSWritingDirection)d {
    [[self cell] setBaseWritingDirection:d];
}

@end

@implementation NSTextField (SafariOnWindows)
SOW_VALUE(BOOL, allowsCharacterPickerTouchBarItem, setAllowsCharacterPickerTouchBarItem, NO)
@end

@implementation NSView (SafariOnWindows)

- (CGFloat)backingScaleFactor {
    return self.window ? self.window.backingScaleFactor : 1;
}

@end
