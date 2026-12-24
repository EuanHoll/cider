// What the parts of the AppKit backend share: AppKit.m (the display), AppKitWindow.m,
// TitleBar.m, FilePanels.m, Explorer.m and Dragging.m.
#pragma once
#import <AppKit/AppKit.h>
#import <AppKit/DarlingDisplay.h>
#import <AppKit/NSMenuWindow.h>
#import <AppKit/NSMenuBarController.h>
#import <AppKit/NSMainMenuView.h>
#import <AppKit/NSPopUpWindow.h>
#import <AppKit/NSThemeFrame.h>
#import <CoreGraphics/CGSNativeConnection.h>
#import <CoreGraphics/CGSWindow.h>
#import <CoreGraphics/CGWindowPrivate.h>
#import <CoreGraphics/CoreGraphicsPrivate.h>
#import <Onyx2D/O2BitmapContext.h>
#import <Onyx2D/O2Context_builtin_FT.h>
#import <Onyx2D/O2Surface.h>
#import <objc/runtime.h>
#import "NSWindow-Private.h"
#import "DarlingWindowPresentation.h"
#import "NSCGSDraggingManager.h"
#include "win.h"

static const CGFloat titlebar_height = 28; // as on macOS 11 and later

// These mean nothing without a title
static const NSUInteger buttons_only =
    NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView;

@interface CGSWindow (Zoom)
- (BOOL)zoomToplevel; // CoreGraphicsWindow.m has these
- (BOOL)toplevelIsZoomed;
@end

@interface NSApplication (Backend)
- (BOOL)_mayTakeInputFocus;
- (void)_systemFocusMovedToAnotherClient;
@end

@interface NSWindow (Backend)
- (CGFloat)_shapedCornerRadius;
@end

@interface NSScreen (Backend)
- (void)setCgDirectDisplayID:(CGDirectDisplayID)n;
- (CGDirectDisplayID)cgDirectDisplayID;
- (void)_setBackingScaleFactor:(CGFloat)s;
- (void)_setOutputName:(NSString *)name;
@end

@interface NSDisplay (Backend)
- (NSArray *)_screensFromDisplays;
- (void)_invalidateScreens;
- (void)pointerMoved;
@end

@interface NSThemeFrame (Backend)
- (NSView *)_hiddenTitlebarView;
@end

@class WindowsWindow;

@interface WindowsDisplay : DarlingDisplay <CGSNativeConnectionObserver> {
@public
    NSMutableDictionary *_all;
    id _focused;
}
- (void)window:(WindowsWindow *)w focused:(BOOL)gained;
- (void)windowHoldsFocus:(WindowsWindow *)w;
- (void)windowLeaves:d unless:other;
- (void)lastWindowGone;
@end

// The Mac's menu bar, in a strip at the top of a window whose content leaves no room for it (Safari's).
@interface MenuStrip : NSMenuBarWindow
@end

@interface WindowsWindow : CGWindow {
@public
    CGSWindow *_window;
    NSWindow *_delegate;
    O2Context *_context;
    O2Surface *_old;
    WindowsWindow *_parent;
    // _pointer: from the window's top left corner
    NSRect _frame;
    NSUInteger _style;
    int _level, _bar;
    CGFloat _alpha;
    CGPoint _pointer;
    BOOL _shown, _hiding, _unmanaged, _menu, _translucent, _everShown, _wantsKey, _receiving, _hovered;
    CGFloat _radius;
    CGSToplevelDecorationLayout _layout;
    MenuStrip *_strip;
}
- (void)strip;
- (void)titlebar;
- (void)redrawTitlebar;
- (NSPoint)fromTop:(NSPoint)p;
- (void)setWindowIcon;
- (void)pointer:(CGPoint)p inside:(BOOL)inside;
- (BOOL)isMenuOrPopup;
- (BOOL)isMapped;
@end

// ---- windows ----
static uint64_t handle(WindowsWindow *w) { return (uint64_t)[w->_window nativeWindow]; }

#pragma GCC visibility push(hidden)

// TitleBar.m
WindowsWindow *platform(NSWindow *w);
void patch_theme(void);

// FilePanels.m
NSInteger choose_files(NSSavePanel *p);
void begin_files(NSSavePanel *self, SEL s, NSWindow *owner, void (^handler)(NSModalResponse));
void begin_files_alone(NSSavePanel *self, SEL s, void (^handler)(NSModalResponse));

#pragma GCC visibility pop

#pragma GCC visibility push(hidden)

// Dragging.m
void drop_event(const struct win_event *e, NSWindow *w);
void drag_leaves(void);
void drag_returns(int code);
extern NSPasteboard *dragged; // what is being dragged out of a window of ours, if anything

#pragma GCC visibility pop
