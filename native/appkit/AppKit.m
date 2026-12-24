// AppKit's display and windows on Win32. Darling's AppKit loads this as Windows.backend, next to its own X11 and Wayland ones; the
// windows themselves are CoreGraphics' (CoreGraphics.m). What the methods have to do follows Darling's X11 backend (X11Display.m,
// X11Window.m, copyright (c) 2008 Johannes Fortmann and Darling's authors, MIT licence).
// Windows draws no title bar: the title bar and its three buttons are AppKit's own views, at the top of the window's client area.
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
#include "Dragging.m"

static const CGFloat titlebar_height = 28;             // as on macOS 11 and later
enum { WINDOWS_KIND = 3 };                                // what the CoreGraphics side calls its connection
static const NSUInteger buttons_only = NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView;     // these mean nothing without a title

@interface CGSWindow (Zoom)
- (BOOL) zoomToplevel;                                   // CoreGraphics.m has these
- (BOOL) toplevelIsZoomed;
@end
@interface NSApplication (Backend)
- (BOOL) _mayTakeInputFocus;
- (void) _systemFocusMovedToAnotherClient;
@end
@interface NSWindow (Backend)
- (CGFloat) _shapedCornerRadius;
@end
@interface NSScreen (Backend)
- (void) setCgDirectDisplayID: (CGDirectDisplayID) n;
- (CGDirectDisplayID) cgDirectDisplayID;
- (void) _setBackingScaleFactor: (CGFloat) s;
- (void) _setOutputName: (NSString *) name;
@end
@interface NSDisplay (Backend)
- (NSArray *) _screensFromDisplays;
- (void) _invalidateScreens;
- (void) pointerMoved;
@end
@interface NSThemeFrame (Backend)
- (NSView *) _hiddenTitlebarView;
@end

@class WindowsWindow;
@interface WindowsDisplay : DarlingDisplay <CGSNativeConnectionObserver> { @public NSMutableDictionary *_all; id _focused; }
- (void) window: (WindowsWindow *) w focused: (BOOL) gained;
- (void) windowHoldsFocus: (WindowsWindow *) w;
- (void) windowLeaves: d unless: other;
- (void) lastWindowGone;
@end

// Has the scale in the device transform, because NSView replaces the user transform whenever it draws.
@interface WindowsContext : O2Context_builtin_FT
@end
@implementation WindowsContext
- (id) initWithSurface: (O2Surface *) s size: (NSSize) size {
    if (!(self = [super initWithSurface: s flipped: NO])) return nil;
    CGFloat w = O2SurfaceGetWidth(s), h = O2SurfaceGetHeight(s); _userToDeviceTransform = O2AffineTransformMake(w / size.width, 0, 0, -h / size.height, 0, h);
    O2ContextSetCTM(self, O2AffineTransformIdentity); return self;
}
@end

// The Mac's menu bar, in a strip at the top of a window whose content leaves no room for it (Safari's).
@interface MenuStrip : NSMenuBarWindow
@end
@implementation MenuStrip
- (void) placeAtTopOfScreen {}
- (CGFloat) menusWidth { CGFloat x = 12; while (x < 4000 && [_barView itemIndexAtPoint: NSMakePoint(x, 8)] != NSNotFound) x += 8; return x; }
@end

@interface WindowsWindow : CGWindow {
@public
    CGSWindow *_window; NSWindow *_delegate; O2Context *_context; O2Surface *_old; WindowsWindow *_parent;
    NSRect _frame; NSUInteger _style; int _level, _bar; CGFloat _alpha; CGPoint _pointer;       // _pointer: from the window's top left corner
    BOOL _shown, _hiding, _unmanaged, _menu, _translucent, _everShown, _wantsKey, _receiving, _hovered; CGFloat _radius;
    CGSToplevelDecorationLayout _layout; MenuStrip *_strip;
}
- (void) strip;
- (void) titlebar;
@end

// ---- the title bar ----
static WindowsWindow *platform(NSWindow *w) {           // -[NSWindow platformWindow] would make one
    if (w) for (NSValue *v in [((WindowsDisplay *) [NSDisplay currentDisplay])->_all allValues]) { WindowsWindow *p = [v nonretainedObjectValue]; if (p->_delegate == w) return p; }
    return nil;
}
static BOOL active(NSWindow *w) { return [w isKeyWindow] || [w isMainWindow]; }

static void draw_button(NSCell *cell, SEL _cmd, NSRect frame, NSView *view) {
    static ptrdiff_t kind_at; if (!kind_at) kind_at = ivar_getOffset(class_getInstanceVariable(object_getClass(cell), "_kind"));
    int kind = (int) *(NSWindowButton *) ((char *) cell + kind_at); WindowsWindow *w = platform([view window]); BOOL hovered = w && w->_hovered, on = [cell isEnabled] && (hovered || active([view window]));
    static const CGFloat colors[3][3] = {{1, .37, .34}, {1, .74, .18}, {.16, .78, .25}}; const CGFloat *c = colors[MIN(MAX(kind, 0), 2)]; CGFloat x = NSMidX(frame), y = NSMidY(frame), up = [view isFlipped] ? -1 : 1;
    NSBezierPath *disc = [NSBezierPath bezierPathWithOvalInRect: NSMakeRect(x - 6, y - 6, 12, 12)];
    [(on ? [NSColor colorWithCalibratedRed: c[0] green: c[1] blue: c[2] alpha: 1] : [NSColor colorWithCalibratedWhite: .5 alpha: .35]) setFill]; [disc fill];
    if (on) { [[NSColor colorWithCalibratedWhite: 0 alpha: .15] setStroke]; [disc setLineWidth: .5]; [disc stroke]; }
    if ([cell isHighlighted]) { [[NSColor colorWithCalibratedWhite: 0 alpha: .25] setFill]; [disc fill]; }
    if (!hovered || !on) return;
    NSBezierPath *sign = [NSBezierPath bezierPath]; [[NSColor colorWithCalibratedWhite: 0 alpha: .55] set];
    if (kind == NSWindowZoomButton) {                   // two corners that point away from each other
        for (int s = -1; s <= 1; s += 2) { [sign moveToPoint: NSMakePoint(x + 3 * s, y - 3 * s * up)]; [sign lineToPoint: NSMakePoint(x + 3 * s, y + 1.5 * s * up)]; [sign lineToPoint: NSMakePoint(x - 1.5 * s, y - 3 * s * up)]; [sign closePath]; }
        [sign fill]; return;
    }
    [sign moveToPoint: NSMakePoint(x - 3, y - (kind ? 0 : 3))]; [sign lineToPoint: NSMakePoint(x + 3, y + (kind ? 0 : 3))];
    if (!kind) { [sign moveToPoint: NSMakePoint(x - 3, y + 3)]; [sign lineToPoint: NSMakePoint(x + 3, y - 3)]; }
    [sign setLineWidth: 1.2]; [sign stroke];
}

static void draw_titlebar(NSView *view, SEL _cmd, NSRect dirty) {
    NSWindow *w = [view window]; NSRect b = [view bounds]; if (!w) return;
    if ([w styleMask] & NSWindowStyleMaskFullSizeContentView) { [[NSColor windowBackgroundColor] setFill]; NSRectFill(b); }     // the content is below it
    if (![w titlebarAppearsTransparent]) { [[NSColor colorWithCalibratedWhite: 0 alpha: .15] setFill]; NSRectFillUsingOperation(NSMakeRect(0, 0, b.size.width, 1 / [w backingScaleFactor]), NSCompositingOperationSourceOver); }
    if ([w titleVisibility] == NSWindowTitleHidden || ![[w title] length]) return;
    NSMutableParagraphStyle *p = [[[NSParagraphStyle defaultParagraphStyle] mutableCopy] autorelease]; [p setLineBreakMode: NSLineBreakByTruncatingTail];
    NSColor *color = [NSColor windowFrameTextColor]; if (!active(w)) color = [color colorWithAlphaComponent: .4];
    NSDictionary *look = @{NSFontAttributeName: [NSFont titleBarFontOfSize: 13], NSForegroundColorAttributeName: color, NSParagraphStyleAttributeName: p};
    NSSize s = [[w title] sizeWithAttributes: look]; CGFloat left = 74, wide = MIN(ceil(s.width), b.size.width - left - 10); if (wide <= 0) return;
    CGFloat x = MIN(MAX(left, (b.size.width - wide) / 2), b.size.width - 10 - wide);
    [[w title] drawInRect: NSMakeRect(floor(x), floor((b.size.height - s.height) / 2), wide + 1, ceil(s.height)) withAttributes: look];
}

static void (*old_update_buttons)(id, SEL);
static void update_buttons(NSThemeFrame *frame, SEL _cmd) { old_update_buttons(frame, _cmd); [platform([frame window]) titlebar]; }

static void resize_frame(NSThemeFrame *frame, SEL _cmd, NSSize size) {      // showing the menu strip makes it higher without telling its subviews
    ((void (*)(id, SEL, NSSize)) class_getMethodImplementation([NSView class], _cmd))(frame, _cmd, size); [platform([frame window]) titlebar];
}

static void (*old_sheet_origin)(id, SEL);
static void sheet_origin(NSWindow *w, SEL _cmd) {       // a sheet hangs from below the title bar, not from its top
    old_sheet_origin(w, _cmd); NSWindow *sheet = [w attachedSheet]; NSRect f = [sheet frame]; f.origin.y = NSMinY([w frame]) + NSMaxY([w contentLayoutRect]) - f.size.height; [sheet setFrameOrigin: f.origin];
}

static void patch_theme(void) {                         // Darling's title bar is made to stay hidden: this shows it and gives it its looks
    Method m = class_getInstanceMethod(objc_getClass("NSStandardWindowButtonCell"), @selector(drawWithFrame:inView:)); if (m) method_setImplementation(m, (IMP) draw_button);
    class_addMethod(objc_getClass("NSTitlebarView"), @selector(drawRect:), (IMP) draw_titlebar, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}");
    m = class_getInstanceMethod([NSThemeFrame class], @selector(_updateStandardWindowButtons)); if (m) old_update_buttons = (void *) method_setImplementation(m, (IMP) update_buttons);
    m = class_getInstanceMethod([NSWindow class], @selector(_setSheetOrigin)); if (m) old_sheet_origin = (void *) method_setImplementation(m, (IMP) sheet_origin);
    class_addMethod([NSThemeFrame class], @selector(setFrameSize:), (IMP) resize_frame, "v@:{CGSize=dd}");
}

// ---- windows ----
static uint64_t handle(WindowsWindow *w) { return (uint64_t) [w->_window nativeWindow]; }
@interface WindowsSubWindow : CGSubWindow { @public WindowsWindow *_parent; uint64_t _surface; CGRect _place, _clip; BOOL _visible, _opaque; }
- (id) initWithParent: (WindowsWindow *) w frame: (CGRect) f;
@end
@implementation WindowsSubWindow
- (id) initWithParent: (WindowsWindow *) w frame: (CGRect) f {
    if (!(_surface = W(WIN_SURFACE, .window = handle(w)))) { [self release]; return nil; }
    _parent = [w retain]; _place = f; _clip = CGRectInfinite; _visible = YES; [self update]; return self;       // its owner may outlive the window
}
- (void) dealloc { if (_surface) W(WIN_SURFACE_FREE, .window = _surface); [_parent release]; [super dealloc]; }
- (struct win_rect) pixels: (CGRect) r {                // from points up from the window's bottom left corner
    CGFloat k = [self backingScaleFactor], x = lround(r.origin.x * k), y = lround(([_parent frame].size.height - CGRectGetMaxY(r)) * k);
    return (struct win_rect) {x, y, MAX(1, lround(r.size.width * k)), MAX(1, lround(r.size.height * k))};
}
- (void) update {
    CGRect shown = CGRectIsInfinite(_clip) ? _place : CGRectIntersection(_place, _clip); BOOL some = !CGRectIsNull(shown) && !CGRectIsEmpty(shown); struct win_rect clip = [self pixels: some ? shown : _place];
    W(WIN_SURFACE_SET, .window = _surface, .rect = [self pixels: _place], .p = &clip, .a = (_visible && some ? SURFACE_VISIBLE : 0) | (_opaque ? SURFACE_OPAQUE : 0));
}
- (void *) nativeWindow { return (void *) _surface; }
- (CGFloat) backingScaleFactor { return [_parent backingScaleFactor]; }
- (CGSize) drawablePixelSize { [self update]; struct win_rect r = [self pixels: _place]; return CGSizeMake(r.w, r.h); }        // asked before each frame: the window may have moved to another monitor
- (void) setFrame: (CGRect) f { if (!isfinite(f.origin.x + f.origin.y + f.size.width + f.size.height) || f.size.width > 16384 || f.size.height > 16384) return; _place = f; [self update]; }
- (void) setClipRect: (CGRect) r { if (!CGRectEqualToRect(r, _clip)) { _clip = r; [self update]; } }
- (void) setOpaque: (BOOL) o { _opaque = o; [self update]; }
- (void) show { _visible = YES; [self update]; }
- (void) hide { _visible = NO; [self update]; }
@end

@implementation WindowsWindow
static void toplevel_event(CGSWindow *window, const CGSToplevelEvent *e, void *self) { WindowsWindow *w = [(WindowsWindow *) self retain]; [w toplevelEvent: e]; [w release]; }

- (BOOL) isTranslucent {
    if (!_delegate || [_delegate isOpaque]) return NO;
    NSColor *c = [_delegate backgroundColor]; return !c || [c alphaComponent] < 1 || [[c colorSpaceName] isEqualToString: NSPatternColorSpace];
}
- (instancetype) initWithDelegate: (NSWindow *) d {
    if (!(self = [super init])) return nil;
    _delegate = d; _level = (int) [d level]; _style = [d styleMask]; _frame = [d frame]; _frame.size = NSMakeSize(MAX(1, _frame.size.width), MAX(1, _frame.size.height)); _alpha = 1;
    BOOL panel = [d isKindOfClass: [NSPanel class]], sheet = panel && (_style & NSDocModalWindowMask); if (sheet) _style = 0;
    _bar = _style & NSWindowStyleMaskTitled ? kCGSToplevelTitlebarStandard : kCGSToplevelTitlebarNone;
    // Menus, sheets and borderless windows that cannot become key never take the focus.
    _menu = [d isKindOfClass: [NSMenuWindow class]] || [d isKindOfClass: [NSPopUpWindow class]];
    _unmanaged = sheet || (!(_style & ~buttons_only) && (_menu || (!panel && ![d canBecomeKeyWindow])));
    _translucent = [self isTranslucent];
    CGSToplevelAttributes a = {.frame = NSRectToCGRect(_frame), .unmanaged = _unmanaged, .translucent = _translucent};
    if (!(_window = [_CGSNewToplevelWindow(&a) retain])) { [self release]; return nil; }
    [_window setToplevelEventProc: toplevel_event info: self]; [((WindowsDisplay *) [NSDisplay currentDisplay])->_all setObject: [NSValue valueWithNonretainedObject: self] forKey: @(handle(self))];
    [self syncDelegateProperties]; [_window setToplevelLevel: _level]; [_window setToplevelHoldsInputForMenu: _menu];
    [self hints]; [self updateStyle: _style first: YES]; [self setWindowIcon];
    return self;
}
- (void) dealloc { [self invalidate]; [super dealloc]; }
- (void) invalidate {                                   // may come more than once
    [(WindowsDisplay *) [NSDisplay currentDisplay] windowLeaves: _delegate unless: nil];
    [_old release]; _old = nil; [_context release]; _context = nil; [_window setToplevelEventProc: NULL info: NULL]; [_delegate platformWindowDidInvalidateCGContext: self]; _delegate = nil; [_parent release]; _parent = nil;
    if (_strip) { W(WIN_STRIP, .window = handle(self)); [_strip close]; [_strip release]; _strip = nil; [(WindowsDisplay *) [NSDisplay currentDisplay] lastWindowGone]; }
    if (_window) { [((WindowsDisplay *) [NSDisplay currentDisplay])->_all removeObjectForKey: @(handle(self))]; CGSReleaseWindow(CGSMainConnectionID(), [_window windowId]); }
    [_window release]; _window = nil;
}
- (void) setWindowIcon {
    NSMutableArray *all = [NSMutableArray array]; static const int sides[] = {16, 32, 48, 64};
    for (int i = 0; i < 4; i++) { NSData *d = [(WindowsDisplay *) [NSDisplay currentDisplay] applicationIconPixelsOfSide: sides[i]]; if (d) [all addObject: d]; }
    [_window setToplevelIcons: all];
}

- (void) hints {                                        // the taskbar and which window this one stays in front of
    int p = [_delegate respondsToSelector: @selector(_windowPresentation)] ? [_delegate _windowPresentation] : DarlingWindowPresentationApplication; BOOL modal = [_delegate isSheet] || [NSApp modalWindow] == _delegate;
    WindowsWindow *parent = nil;
    if (modal || _menu || p != DarlingWindowPresentationApplication || [_delegate isKindOfClass: [NSPanel class]]) {
        NSWindow *candidates[] = {[_delegate parentWindow], [NSApp mainWindow], [NSApp keyWindow]};
        for (int i = 0; i < 3 && !parent; i++) {
            WindowsWindow *w = platform(candidates[i]), *up = w; int depth = 0; while (up && up != self && depth++ < 16) up = up->_parent;
            if (w && w->_window && up != self) parent = w;
        }
    }
    if (parent != _parent) { [_parent release]; _parent = [parent retain]; }
    CGSToplevelHints h = {.acceptsKeyboardInput = [_delegate canBecomeKeyWindow], .takesFocusWhenShown = p == DarlingWindowPresentationApplication && [NSApp _mayTakeInputFocus], .skipsTaskList = p != DarlingWindowPresentationApplication, .transientFor = parent ? parent->_window : nil};
    [_window setToplevelHints: &h]; [self limits: _style];
}
- (void) presentationChanged { if (_shown && _window) [self hints]; }
- (void) limits: (NSUInteger) style {                   // for the user's resizing; the program may go past them
    if (!(style & NSWindowStyleMaskResizable) || !_delegate) return;
    NSSize least = [_delegate _minFrameSize], most = [_delegate _maxFrameSize], now = _frame.size;
    least.width = MIN(least.width, now.width); least.height = MIN(least.height, now.height); if (most.width > 0) most.width = MAX(most.width, now.width); if (most.height > 0) most.height = MAX(most.height, now.height);
    [_window setToplevelMinimumSize: NSSizeToCGSize(least) maximumSize: NSSizeToCGSize(most)];
}
- (void) sizeLimitsChanged { [self limits: _style]; }

- (BOOL) wantsFull: (NSUInteger) style frame: (NSRect) f {      // asked for, or a window without a title that covers a monitor (a game)
    if (_unmanaged) return NO;
    return (style & NSWindowStyleMaskFullScreen) || (!(style & NSWindowStyleMaskTitled) && [_window toplevelFrameCoversDisplay: NSRectToCGRect(f)]);
}
- (void) updateStyle: (NSUInteger) style first: (BOOL) first {
    NSUInteger old = _style; _style = style; [self limits: style]; [_window setToplevelTitlebarKind: _bar]; [self corners]; [self titlebar];
    BOOL left = (old & ~style & NSWindowStyleMaskFullScreen) != 0; [_window setToplevelFullscreen: !left && [self wantsFull: style frame: [self frame]] force: first];
}
- (NSUInteger) styleMask { return _style; }
- (void) setStyleMask: (NSUInteger) style { [self updateStyle: style first: NO]; if (_shown) [self strip]; }
- (void) setTitlebarKind: (int) kind { _bar = kind; [_window setToplevelTitlebarKind: kind]; [self titlebar]; }
- (void) corners {                                      // a menu's or a sheet's: Windows rounds it and gives it a shadow
    _radius = [_delegate respondsToSelector: @selector(_shapedCornerRadius)] ? [_delegate _shapedCornerRadius] : [_delegate styleMask] & NSDocModalWindowMask ? 12 : 0; if (_bar == kCGSToplevelTitlebarNone) [_window setToplevelCornerRadius: _radius];
}

- (void) titlebar {
    static BOOL busy; if (busy) return; busy = YES;     // a window without buttons makes them, in vain, whenever it is asked for one, and that comes back here
    NSThemeFrame *frame = (NSThemeFrame *) [[_delegate contentView] superview]; while (frame && ![frame isKindOfClass: [NSThemeFrame class]]) frame = (NSThemeFrame *) [frame superview];
    BOOL shown = _bar == kCGSToplevelTitlebarStandard && !(_style & NSWindowStyleMaskFullScreen);
    if (frame) {
        NSView *bar = shown ? [frame _hiddenTitlebarView] : nil, *box = [bar superview]; NSRect b = [frame bounds];
        if (shown) {
            NSRect r = NSMakeRect(0, NSMaxY(b) - titlebar_height, b.size.width, titlebar_height); if (!NSEqualRects([box frame], r)) [box setFrame: r];
            [box setHidden: NO]; if (_style & NSWindowStyleMaskFullSizeContentView && [[frame subviews] lastObject] != box) [frame addSubview: box positioned: NSWindowAbove relativeTo: nil];
            for (int i = 0; i < 3; i++) { NSButton *n = [_delegate standardWindowButton: i]; if ([n superview] == bar) [n setFrame: NSMakeRect(8 + 20 * i, (titlebar_height - 16) / 2, 14, 16)]; }
        } else {
            for (NSView *v in [frame subviews]) if ([v isKindOfClass: objc_getClass("NSTitlebarContainerView")]) [v setHidden: YES];
        }
    }
    [self layout]; busy = NO;
}
- (void) layout {                                       // where Windows finds the title bar and the buttons
    CGSToplevelDecorationLayout l = {.titleHeight = _bar == kCGSToplevelTitlebarStandard && !(_style & NSWindowStyleMaskFullScreen) ? titlebar_height : 0, .size = NSSizeToCGSize(_frame.size), .resizable = (_style & NSWindowStyleMaskResizable) != 0};
    CGRect *to[] = {&l.closeButton, &l.miniaturizeButton, &l.zoomButton};
    for (int i = 0; i < 3; i++) {
        *to[i] = CGRectNull; NSButton *n = _style & NSWindowStyleMaskTitled ? [_delegate standardWindowButton: i] : nil;
        if ([n window] && [n isEnabled] && ![n isHiddenOrHasHiddenAncestor]) { NSRect r = [n convertRect: [n bounds] toView: nil]; r.origin.y = _frame.size.height - NSMaxY(r); *to[i] = NSRectToCGRect(r); }
    }
    if (!memcmp(&l, &_layout, sizeof l)) return;
    _layout = l; [_window setToplevelClientDecorationLayout: &l];
}
- (void) redrawTitlebar { for (int i = 0; i < 3; i++) [[_delegate standardWindowButton: i] setNeedsDisplay: YES]; NSView *bar = [[_delegate standardWindowButton: 0] superview]; if ([bar isKindOfClass: objc_getClass("NSTitlebarView")]) [bar setNeedsDisplay: YES]; }
- (void) pointer: (CGPoint) p inside: (BOOL) inside {   // the signs in the buttons show while the pointer is over any of them
    _pointer = p; CGRect all = CGRectUnion(_layout.closeButton, CGRectUnion(_layout.miniaturizeButton, _layout.zoomButton)); BOOL over = inside && !CGRectIsNull(all) && CGRectContainsPoint(CGRectInset(all, -3, -3), p);
    if (over == _hovered) return;
    _hovered = over; for (int i = 0; i < 3; i++) [[_delegate standardWindowButton: i] setNeedsDisplay: YES];
}

- (void) strip {
    BOOL wanted = _window && _style & NSWindowStyleMaskTitled && _style & NSWindowStyleMaskFullSizeContentView && ![_delegate isKindOfClass: [NSPanel class]] && [_delegate canBecomeMainWindow] && [_delegate canBecomeKeyWindow] && [[NSApp mainMenu] numberOfItems];
    if (!wanted && _strip) { W(WIN_STRIP, .window = handle(self)); [_strip close]; [_strip release]; _strip = nil; }
    if (!wanted) return;
    if (!_strip) {
        NSDictionary *info = [[NSBundle mainBundle] localizedInfoDictionary] ?: [[NSBundle mainBundle] infoDictionary]; NSString *name = info[@"CFBundleName"] ?: [[NSBundle mainBundle] infoDictionary][@"CFBundleName"] ?: [[NSProcessInfo processInfo] processName];
        _strip = [[MenuStrip alloc] initWithMenu: [NSApp mainMenu] applicationName: name]; [_strip platformWindow];
    } else [_strip setMainMenu: [NSApp mainMenu]];
    W(WIN_STRIP, .window = handle(self), .a = handle(platform(_strip)), .rect = {0, 0, [_strip menusWidth], [NSMainMenuView menuHeight]}); [_strip orderFront: nil];
}
- (void) ensureShown {
    if (_hiding) { _hiding = NO; return; }
    if (_shown || !_window) return;
    [self hints]; [self titlebar]; [self strip]; [_window setToplevelFullscreen: [self wantsFull: _style frame: [self frame]] force: NO];
    BOOL t = [self isTranslucent]; if (!_everShown && t != _translucent) { CGSToplevelAttributes a = {.frame = NSRectToCGRect([self frame]), .unmanaged = _unmanaged, .translucent = _translucent = t}; [_window recreateToplevelWithAttributes: &a]; }
    [_window orderWindow: kCGSOrderIn relativeTo: nil]; _shown = _everShown = YES;
    if (_wantsKey) [self makeKey];
}
- (void) hideNow { _hiding = NO; if (!_window) return; [_window orderWindow: kCGSOrderOut relativeTo: nil]; _shown = _wantsKey = NO; if (_strip) [(WindowsDisplay *) [NSDisplay currentDisplay] lastWindowGone]; }
- (void) hideWindow {                                   // a window that comes back in the same pass of the run loop never goes
    if (!_shown || _menu) { [self hideNow]; return; }
    if (_hiding) return;
    _hiding = YES; _wantsKey = NO; CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ if (_hiding) [self hideNow]; }); CFRunLoopWakeUp(CFRunLoopGetMain());
}
- (void) showWindowWithoutActivation { [self ensureShown]; }
- (void) showWindowForAppActivation: (NSRect) f { [self ensureShown]; }
- (void) hideWindowForAppDeactivation: (NSRect) f {}
- (void) placeAboveWindow: (NSInteger) n { [self place: n above: YES]; }
- (void) placeBelowWindow: (NSInteger) n { [self place: n above: NO]; }
- (void) place: (NSInteger) n above: (BOOL) above {
    id other = [CGWindow windowWithWindowNumber: n]; CGSWindow *o = [other isKindOfClass: [WindowsWindow class]] ? ((WindowsWindow *) other)->_window : nil;
    if (!_delegate || [_delegate isVisible]) [self ensureShown]; if (above) [_window orderToplevelAbove: o]; else [_window orderToplevelBelow: o];
}
- (void) sheetOrderFrontFromFrame: (NSRect) f aboveWindow: (CGWindow *) w { [self setFrame: f]; [self placeAboveWindow: [w windowNumber]]; }
- (void) sheetOrderOutToFrame: (NSRect) f { [self hideWindow]; }

- (void) makeKey {
    if (_receiving) return;                             // Windows already gave it the focus
    _wantsKey = YES; if (!_shown) return;
    [_window requestToplevelKeyboardFocus];
    if ([_window toplevelHoldsKeyboardFocus] && ![_delegate isKeyWindow]) [(WindowsDisplay *) [NSDisplay currentDisplay] windowHoldsFocus: self];
}
- (BOOL) takeKeyRequest { BOOL r = _wantsKey; _wantsKey = NO; return r; }
- (BOOL) isMenuOrPopup { return _menu || _unmanaged; }
- (BOOL) isMapped { return _shown; }
- (BOOL) isFullyTransparent { return _alpha <= 0; }
- (void) makeMain {}
- (void) captureEvents {}
- (void) flashWindow {}
- (BOOL) moveByWindowSystem { return [_window beginToplevelMoveByWindowSystem] == kCGErrorSuccess; }
- (void) miniaturize { [_window miniaturizeToplevel]; }
- (void) deminiaturize { [_window deminiaturizeToplevel]; }
- (BOOL) isMiniaturized { return [_window toplevelIsMiniaturized]; }
- (BOOL) isOccluded { return NO; }
- (BOOL) zoomByWindowSystem { return [_window zoomToplevel]; }
- (BOOL) isZoomedByWindowSystem { return [_window toplevelIsZoomed]; }
- (BOOL) isFullScreen { return [_window toplevelIsFullscreen]; }

- (void) setDelegate: d { [(WindowsDisplay *) [NSDisplay currentDisplay] windowLeaves: _delegate unless: d]; _delegate = d; [self syncDelegateProperties]; }
- delegate { return _delegate; }
- (void) syncDelegateProperties { [_window setToplevelIgnoresMouseEvents: [_delegate ignoresMouseEvents]]; if (_delegate && [_delegate alphaValue] != _alpha) [self setAlphaValue: [_delegate alphaValue]]; }
- (void) setAlphaValue: (CGFloat) a { _alpha = a; [_window setToplevelAlpha: a]; }
- (void) setTitle: (NSString *) t { [_window setProperty: kCGSWindowTitle value: (CFTypeRef) t]; [self redrawTitlebar]; }
- (void) setLevel: (int) level { _level = level; [_window setToplevelLevel: level]; }
- (void) setOpaque: (BOOL) o {}
- (void) setHasShadow: (BOOL) s { [_window setToplevelHasShadow: s]; }
- (NSInteger) _assignedWindowNumber { return _window ? [_window windowId] : 0; }
- (unsigned long) platformWindowID { return _window ? handle(self) : 0; }
- (void) addEntriesToDeviceDictionary: (NSDictionary *) d {}
- (CGFloat) backingScaleFactor { return [_window toplevelBackingScaleFactor]; }

- (CGRect) frame { return _window ? [_window toplevelFrame] : NSRectToCGRect(_frame); }
- (void) setFrame: (CGRect) f {
    f.size = CGSizeMake(MAX(1, f.size.width), MAX(1, f.size.height)); BOOL full = [self wantsFull: _style frame: f], moved = !CGPointEqualToPoint(_frame.origin, f.origin), sized = !CGSizeEqualToSize(_frame.size, f.size);
    if ([_window toplevelFullscreenRequested] && (!full || moved)) [_window setToplevelFullscreen: NO force: NO];
    _frame = f; if (sized) [self limits: _style];
    [_window setToplevelFrame: f]; if (sized) [self newSize];
    if (full && ![_window toplevelFullscreenRequested]) [_window setToplevelFullscreen: YES force: NO];
}
- (void) newSize { if (![_context resizeWithNewSize: _frame.size]) { if (_context) { [_old release]; _old = [[_context surface] retain]; } [_context release]; _context = nil; [_delegate platformWindowDidInvalidateCGContext: self]; } }

// ---- drawing ----
- (O2Context *) cgContext {
    if (_context) return _context;
    CGSize s = [_window toplevelDeviceSizeForSize: _frame.size]; if (!(_frame.size.width >= 1 && _frame.size.height >= 1 && s.width <= 65535 && s.height <= 65535)) return nil;
    O2ColorSpaceRef rgb = O2ColorSpaceCreateDeviceRGB();
    O2Surface *surface = [[O2Surface alloc] initWithBytes: NULL width: s.width height: s.height bitsPerComponent: 8 bytesPerRow: 0 colorSpace: rgb bitmapInfo: kO2ImageAlphaPremultipliedFirst | kO2BitmapByteOrder32Little];
    if (_old) {                                         // until it is drawn again: the old picture, its last column and row repeated
        size_t w = O2SurfaceGetWidth(_old), h = O2SurfaceGetHeight(_old), row = O2SurfaceGetBytesPerRow(_old), W = s.width, H = s.height, to = O2SurfaceGetBytesPerRow(surface); char *a = O2SurfaceGetPixelBytes(_old), *b = O2SurfaceGetPixelBytes(surface);
        if (a && b && w && h) for (size_t y = 0; y < H; y++) { uint32_t *p = (uint32_t *) (a + MIN(y, h - 1) * row), *q = (uint32_t *) (b + y * to); memcpy(q, p, MIN(w, W) * 4); for (size_t x = w; x < W; x++) q[x] = p[w - 1]; }
        [_old release]; _old = nil;
    }
    O2ColorSpaceRelease(rgb); _context = [[WindowsContext alloc] initWithSurface: surface size: _frame.size]; [surface release]; return _context;
}
- (void) flushBuffer {
    if (!_context) return;
    [self layout];                                      // a program may have moved the buttons
    if ([_delegate hasShadow] && _bar == kCGSToplevelTitlebarNone && !_radius) [_delegate _drawShadowEdgeIntoContext: _context size: NSSizeToCGSize(_frame.size) scale: [self backingScaleFactor]];
    O2ContextFlush(_context); O2Surface *s = [_context surface]; size_t w = O2SurfaceGetWidth(s), h = O2SurfaceGetHeight(s);
    [_window presentBackingBytes: O2SurfaceGetPixelBytes(s) width: w height: h bytesPerRow: O2SurfaceGetBytesPerRow(s) damage: CGRectMake(0, 0, w, h) opaque: NO owner: _context];
}
// OpenGL views and layers draw into a part of the window of their own.
- (CGSubWindow *) createSubWindowWithFrame: (CGRect) f { return [[[WindowsSubWindow alloc] initWithParent: self frame: f] autorelease]; }
- (void) orderSubWindows: (NSArray *) all { if ([all count] > 1) for (CGSubWindow *w in all) W(WIN_SURFACE_FRONT, .window = (uint64_t) [w nativeWindow]); }      // from back to front
- (CGLContextObj) cglContext { return NULL; }

// ---- events ----
- (NSPoint) fromTop: (NSPoint) p { return NSMakePoint(p.x, _frame.size.height - p.y); }
- (NSPoint) mouseLocationOutsideOfEventStream { return [self fromTop: _pointer]; }
- (void) toplevelEvent: (const CGSToplevelEvent *) e {
    NSWindow *d = [[_delegate retain] autorelease]; WindowsDisplay *display = (WindowsDisplay *) [NSDisplay currentDisplay];
    switch (e->kind) {
    case kCGSToplevelEventCloseRequested:               // later, not in the middle of reading events
        [[NSRunLoop currentRunLoop] cancelPerformSelector: @selector(platformWindowWillClose:) target: d argument: self];
        [[NSRunLoop currentRunLoop] performSelector: @selector(platformWindowWillClose:) target: d argument: self order: 0 modes: @[NSDefaultRunLoopMode, NSModalPanelRunLoopMode, NSEventTrackingRunLoopMode]]; break;
    case kCGSToplevelEventFrameChanged: {
        BOOL sized = !NSEqualSizes(_frame.size, NSSizeFromCGSize(e->rect.size)); _frame = NSRectFromCGRect(e->rect); if (sized) [self newSize];
        [d platformWindow: self frameChanged: [self frame] didSize: e->resized]; if (e->resized) [d displayIfNeeded]; break;   
    }
    case kCGSToplevelEventExposed: [self flushBuffer]; [d platformWindowExposed: self inRect: [self upright: e->rect]]; break;
    case kCGSToplevelEventBackingScaleChanged:
        [_context release]; _context = nil; [d platformWindowDidInvalidateCGContext: self]; [d platformWindow: self didChangeBackingScaleFrom: e->oldScale];
        [d platformWindowExposed: self inRect: NSMakeRect(0, 0, _frame.size.width, _frame.size.height)]; break;
    case kCGSToplevelEventFocusGained: [display window: self focused: YES]; [self redrawTitlebar]; break;
    case kCGSToplevelEventFocusLost: [display window: self focused: NO]; [self redrawTitlebar]; break;
    case kCGSToplevelEventMiniaturized: [d platformWindowMiniaturized: self]; break;
    case kCGSToplevelEventDeminiaturized: [d platformWindowDeminiaturized: self]; break;
    case kCGSToplevelEventFullscreenChanged: [d platformWindow: self didChangeFullScreen: e->state]; break;
    case kCGSToplevelEventWillBeginSizing: [d platformWindowWillBeginSizing: self]; break;
    case kCGSToplevelEventDidEndSizing: [d platformWindowDidEndSizing: self]; break;
    case kCGSToplevelEventWillMove: [d platformWindowWillMove: self]; break;
    case kCGSToplevelEventDidMove: [d platformWindowExitMove: self]; break;
    default: break;
    }
}
- (NSRect) upright: (CGRect) r { return NSMakeRect(r.origin.x, _frame.size.height - CGRectGetMaxY(r), r.size.width, r.size.height); }
@end

// ---- the display ----
// Choosing files: Windows' own dialogs in place of the Mac's panels. A pop-up button that the program added to the panel, such as Safari's file format, comes along.
@interface NSSavePanel (Backend)
- (void) _setAcceptedPaths: (NSArray *) paths;
- (BOOL) _validatePaths: (NSArray *) paths;
- (NSString *) _nameWithAllowedExtension: (NSString *) name;
@end
static NSPopUpButton *choices(NSView *v) {
    if ([v isKindOfClass: [NSPopUpButton class]]) return (id) v;
    for (NSView *s in [v subviews]) { NSPopUpButton *b = choices(s); if (b) return b; } return nil;
}
static const uint16_t *utf16(NSString *s) { return [s length] ? [[s stringByAppendingString: @"\0"] dataUsingEncoding: NSUTF16LittleEndianStringEncoding].bytes : NULL; }
static int64_t show_files(NSSavePanel *p, NSWindow *owner) {
    BOOL open = [p isKindOfClass: [NSOpenPanel class]]; NSOpenPanel *o = open ? (id) p : nil; NSPopUpButton *b = choices([p accessoryView]); NSMutableArray *types = [NSMutableArray array];
    for (NSString *t in [p allowedFileTypes]) { if ([t rangeOfString: @"."].length) { [types removeAllObjects]; break; } [types addObject: t]; }          // with a dot: a kind that is not an extension, so any file
    NSString *prompt = [p prompt]; if ([@[@"Open", @"Save"] containsObject: prompt ?: @""]) prompt = nil;                // Windows has its own words for these
    struct win_files f = {(open ? 0 : FILES_SAVE) | ([o allowsMultipleSelection] ? FILES_MANY : 0) | (open && ![o canChooseFiles] ? FILES_FOLDERS : 0), b ? MAX([b indexOfSelectedItem], 0) : 0, utf16([p message]), utf16(prompt),
        open ? NULL : utf16([p nameFieldStringValue]), utf16([types componentsJoinedByString: @";"]), b ? utf16([[b itemTitles] componentsJoinedByString: @"\n"]) : NULL, [[p directoryURL] fileSystemRepresentation]};
    WindowsWindow *w = platform(owner); return W(WIN_FILES, .window = w ? handle(w) : 0, .p = &f);
}
static BOOL files_chosen(NSSavePanel *p, int64_t n, NSInteger *code) {          // NO: the dialog is still open
    NSMutableData *d = [NSMutableData dataWithLength: 1 << 20]; int64_t size = W(WIN_FILES_ANSWER, .a = n, .p = [d mutableBytes], .b = [d length]); if (size < 0) return NO;
    *code = NSModalResponseCancel; if (!size || size > [d length]) return YES;
    const char *s = [d bytes], *end = s + size; int choice = atoi(s); NSMutableArray *paths = [NSMutableArray array];
    for (s += strlen(s) + 1; s < end; s += strlen(s) + 1) { NSString *path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation: s length: strlen(s)]; if (path) [paths addObject: path]; }
    if (![paths count]) return YES;
    if (![p isKindOfClass: [NSOpenPanel class]]) {
        NSString *path = [paths firstObject], *name = [path lastPathComponent], *was = [[p allowedFileTypes] firstObject]; NSPopUpButton *b = choices([p accessoryView]);
        if (b && choice != [b indexOfSelectedItem] && choice < [b numberOfItems]) {
            [b selectItemAtIndex: choice]; if ([b action]) [NSApp sendAction: [b action] to: [b target] from: b];
            if ([was length] && [[name pathExtension] isEqual: was] && ![[p allowedFileTypes] containsObject: was]) name = [name stringByDeletingPathExtension];      // Windows added the old format's
        }
        name = [p _nameWithAllowedExtension: name]; [p setNameFieldStringValue: name]; path = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent: name]; paths = [NSMutableArray arrayWithObject: path];
    }
    if (![p _validatePaths: paths]) return YES;
    [p setDirectory: [[paths firstObject] stringByDeletingLastPathComponent]]; [p _setAcceptedPaths: paths]; *code = NSModalResponseOK; return YES;
}
static NSInteger choose_files(NSSavePanel *p) {         // Windows keeps the user's clicks from the owner meanwhile; everything else goes on
    NSInteger code; int64_t n = show_files(p, [NSApp keyWindow] ?: [NSApp mainWindow]);
    while (!files_chosen(p, n, &code)) { NSEvent *e = [NSApp nextEventMatchingMask: NSEventMaskAny untilDate: [NSDate dateWithTimeIntervalSinceNow: .05] inMode: NSModalPanelRunLoopMode dequeue: YES]; if (e) [NSApp sendEvent: e]; }
    return code;
}
static void begin_files(NSSavePanel *self, SEL s, NSWindow *owner, void (^handler)(NSModalResponse)) {
    int64_t n = show_files(self, owner); handler = [handler copy];
    NSTimer *t = [NSTimer timerWithTimeInterval: .05 repeats: YES block: ^(NSTimer *t) {
        NSInteger code; if (!files_chosen(self, n, &code)) return;
        [[self retain] autorelease]; [t invalidate]; if (handler) { handler(code); [handler release]; }
    }];
    [[NSRunLoop mainRunLoop] addTimer: t forMode: NSRunLoopCommonModes];
}
static void begin_files_alone(NSSavePanel *self, SEL s, void (^handler)(NSModalResponse)) { begin_files(self, s, [NSApp keyWindow] ?: [NSApp mainWindow], handler); }

@implementation WindowsDisplay
- init {
    if (!(self = [super init])) return nil;
    if (!win_available() || _CGSNativeConnectionKind() != WINDOWS_KIND || !_CGSNativeConnectionDisplay()) { [self release]; return nil; }
    CGLRegisterNativeDisplay(_CGSNativeConnectionDisplay()); _all = [NSMutableDictionary new]; patch_theme(); _CGSSetNativeConnectionObserver(self);
    NSNotificationCenter *n = [NSNotificationCenter defaultCenter]; for (NSString *s in @[NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification, NSWindowDidBecomeMainNotification, NSWindowDidResignMainNotification]) [n addObserver: self selector: @selector(activeChanged:) name: s object: nil];
    for (NSString *s in @[NSMenuDidAddItemNotification, NSMenuDidRemoveItemNotification, NSMenuDidChangeItemNotification]) [n addObserver: self selector: @selector(menuChanged:) name: s object: nil];
    return self;
}
- (void) activeChanged: (NSNotification *) n { [platform([n object]) redrawTitlebar]; }
- (CGWindow *) newWindowWithDelegate: (NSWindow *) d { return [[WindowsWindow alloc] initWithDelegate: d]; }
- (WindowsWindow *) windowForHandle: (uint64_t) h { return [[_all objectForKey: @(h)] nonretainedObjectValue]; }

// The title bar is inside the window here, so a window's frame is that much higher than its content.
static CGFloat bar_height(NSUInteger s) { return s & NSWindowStyleMaskTitled && !(s & (NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskFullScreen)) ? titlebar_height : 0; }
- (CGRect) insetRect: (CGRect) f forNativeWindowBorderWithStyle: (NSUInteger) s { f.size.height -= bar_height(s); return f; }
- (CGRect) outsetRect: (CGRect) f forNativeWindowBorderWithStyle: (NSUInteger) s { f.size.height += bar_height(s); return f; }

- (NSArray *) _screensFromDisplays {                    // without the taskbar's part, which a zoomed window leaves free
    struct win_screen s[16]; int n = (int) W(WIN_SCREENS, .p = s, .a = 16); if (n <= 0) return [super _screensFromDisplays];
    NSMutableArray *all = [NSMutableArray array]; double high = s[0].frame.h;
    for (int i = 0; i < n; i++) {
        struct win_rect f = s[i].frame, w = s[i].work; NSScreen *c = [[[NSScreen alloc] initWithFrame: NSMakeRect(f.x, high - f.y - f.h, f.w, f.h) visibleFrame: NSMakeRect(w.x, high - w.y - w.h, w.w, w.h)] autorelease];
        [c setCgDirectDisplayID: s[i].id ?: i + 1]; [c _setBackingScaleFactor: s[i].scale]; [c _setOutputName: [NSString stringWithFormat: @"%S", s[i].name]]; [all addObject: c];
    }
    return all;
}
- (void) nativeConnectionDisplayLayoutChanged { [self _invalidateScreens]; }

- (NSDraggingManager *) draggingManager { return [NSCGSDraggingManager sharedManager]; }
- (BOOL) usesPointerController { return NO; }
// Without the Mac's menu bar and Dock nobody can reach a program that has no window left, so it quits, like Windows programs do.
- (void) lastWindowGone { [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(quitWithoutWindows) object: nil]; [self performSelector: @selector(quitWithoutWindows) withObject: nil afterDelay: 1.5 inModes: @[NSRunLoopCommonModes]]; }
- (void) quitWithoutWindows {
    for (NSValue *v in [_all allValues]) { WindowsWindow *w = [v nonretainedObjectValue]; if ((w->_shown || [w isMiniaturized]) && !w->_menu && w->_style & NSWindowStyleMaskTitled) return; }
    [NSApp terminate: nil];
}
- (void) hideCursorCounted { CGDisplayHideCursor(kCGNullDirectDisplay); }
- (void) unhideCursorCounted { CGDisplayShowCursor(kCGNullDirectDisplay); }
- (void) forceShowCursor { _cursorHiddenUntilMouseMoves = NO; CGSForceShowCursor(CGSMainConnectionID()); }
- (void) beep { W(WIN_BEEP); }
- (void) applicationIconImageChanged { [super applicationIconImageChanged]; for (NSValue *v in [_all allValues]) [[v nonretainedObjectValue] setWindowIcon]; }
- (void) willWaitForEvents { _CGSProcessNativeConnectionEvents(); for (NSValue *v in [_all allValues]) [((WindowsWindow *) [v nonretainedObjectValue])->_strip displayIfNeeded]; }
- (void) _mainMenuDidChange: (NSMenu *) menu { [super _mainMenuDidChange: menu]; [self menuChanged: nil]; }
- (void) menuChanged: (NSNotification *) n {             // the strips' titles
    if (n && [n object] != [NSApp mainMenu]) return;
    for (NSValue *v in [_all allValues]) { WindowsWindow *w = [v nonretainedObjectValue]; if (w->_shown) [w strip]; [w->_strip menuChanged]; }
}
- (NSArray *) orderedWindowNumbers { for (NSValue *v in [_all allValues]) [[v nonretainedObjectValue] windowNumber]; return _CGSOrderedToplevelWindowIDs(); }     // asking for a number registers it

- (void) windowLeaves: d unless: other { if (d && d != other && _focused == d) _focused = nil; }                // it is about to go away
- (void) windowHoldsFocus: (WindowsWindow *) w {
    id d = [w delegate]; if (_focused) { id old = _focused; _focused = nil; [old platformWindowDeactivated: w checkForAppDeactivation: NO]; }
    w->_receiving = YES; [d platformWindowActivated: w displayIfNeeded: YES]; w->_receiving = NO; _focused = d;
}
- (void) window: (WindowsWindow *) w focused: (BOOL) gained {
    NSWindow *d = [w delegate];
    if (!gained) { [d platformWindowDeactivated: w checkForAppDeactivation: NO]; _focused = nil; return; }
    if (![w isMapped]) return;
    if ([d attachedSheet]) [[d attachedSheet] makeKeyAndOrderFront: d]; else [self windowHoldsFocus: w];
}
- (void) nativeConnectionFocusMovedToAnotherClient { [NSApp _systemFocusMovedToAnotherClient]; }

// From a second start of Safari.exe: opened like an address on the command line.
- (void) openAddresses {
    static uint16_t text[32768]; int64_t n; id d = [NSApp delegate];
    while ((n = W(WIN_ADDRESS, .p = text, .a = 32768))) if ([d respondsToSelector: @selector(application:openFile:)]) [d application: NSApp openFile: [NSString stringWithCharacters: text length: n]];
}
static void redraw(NSView *v) { [v setNeedsDisplay: YES]; for (NSView *s in [v subviews]) redraw(s); }      // AppKit only does it for views that ask what the look is
- (void) nativeConnectionEvent: (void *) event {        // the cursor and the tracking areas follow the pointer
    const struct win_event *e = event; if (e->kind == WE_NOTE) { [[NSNotificationCenter defaultCenter] postNotificationName: @"CiderNoteClicked" object: nil userInfo: @{@"number": @(e->code)}]; return; }
    if (e->kind == WE_LOOK) { [NSApp performSelector: sel_registerName("_systemAppearanceDidChange")]; for (NSWindow *w in [NSApp windows]) redraw([[w contentView] superview] ?: [w contentView]); return; }
    if (e->kind == WE_DRAGGED) { drag_returns(e->code); return; }
    if (e->kind == WE_OPEN) { [self performSelector: @selector(openAddresses) withObject: nil afterDelay: 0]; return; }
    WindowsWindow *w = [self windowForHandle: e->window]; if (!w) return;
    if (e->kind == WE_DROP) { drop_event(e, [w delegate]); return; }
    if (e->kind == WE_LEAVE) { [w pointer: CGPointMake(-1, -1) inside: NO]; [[w delegate] platformWindowSetCursorEvent: w]; return; }
    if (e->kind != WE_MOUSE) return;
    [w pointer: CGPointMake(e->wx, e->wy) inside: YES]; if (e->code >= 0) return;
    if (e->buttons & 1 && dragged) drag_leaves();
    [self pointerMoved]; if (e->buttons || [[w delegate] acceptsMouseMovedEvents]) [[w delegate] platformWindowSetCursorEvent: w];
}
- (BOOL) nativeConnectionWillPostPointerEvent: (CGEventRef) event forXEvent: (void *) from {
    const struct win_event *e = from; NSWindow *d = [[self windowForHandle: e->window] delegate]; if (e->kind != WE_MOUSE) return YES;
    // On a Mac the click that brings a window to the front does no more than that, unless its view asks for it. On Windows it also presses what is under it: every click says the window was in front.
    if (e->code >= 0) { if (e->count) CGEventSetIntegerValueField(event, kCGSMouseEventWindowKeyState, 1); return YES; }
    return e->buttons || !d || [d acceptsMouseMovedEvents];
}
- (BOOL) windowNumber: (NSInteger *) number location: (NSPoint *) at hasLocation: (BOOL *) has forPointerEvent: (CGEventRef) e {
    WindowsWindow *w = [self windowForHandle: CGEventGetIntegerValueField(e, kCGSEventNativeWindow)]; if (!w) return NO;
    *number = [[w delegate] windowNumber]; CGPoint p = CGEventGetLocation(e);
    if (llround(p.x * 1024) == CGEventGetIntegerValueField(e, kCGSEventPostedLocationX) && llround(p.y * 1024) == CGEventGetIntegerValueField(e, kCGSEventPostedLocationY)) {      // no event tap moved it
        *at = [w fromTop: NSMakePoint(CGEventGetIntegerValueField(e, kCGSEventNativeLocationX) / 1024., CGEventGetIntegerValueField(e, kCGSEventNativeLocationY) / 1024.)]; *has = YES;
    }
    return YES;
}
- (BOOL) windowNumber: (NSInteger *) number location: (NSPoint *) at forKeyEvent: (CGEventRef) e {      // for the key window, unless a menu has the focus
    uint64_t h = CGEventGetIntegerValueField(e, kCGSEventNativeWindow); if (!h) return [super windowNumber: number location: at forKeyEvent: e];
    WindowsWindow *w = [self windowForHandle: h], *key = platform([NSApp keyWindow]); if (w && ![w isMenuOrPopup] && [key isMapped]) w = key;
    *number = [[w delegate] windowNumber]; *at = w ? [w mouseLocationOutsideOfEventStream] : NSZeroPoint; return YES;
}
- (NSEvent *) keyEventCreated: (NSEvent *) n fromCGEvent: (CGEventRef) e { return [self applyControlActsAsCommandToKeyEvent: n]; }
- (BOOL) implementsCustomPanelForClass: (Class) c { return [c isSubclassOfClass: [NSSavePanel class]]; }
- (int) savePanel: (NSSavePanel *) p runModalForDirectory: (NSString *) d file: (NSString *) f { return choose_files(p); }
- (int) openPanel: (NSOpenPanel *) p runModalForDirectory: (NSString *) d file: (NSString *) f types: (NSArray *) t { return choose_files(p); }
@end

// Files are shown in Windows' Explorer. Opening one shows it there as well: whether a program from the internet should start is for the user and Windows to say.
static BOOL reveal(NSString *path) { return path.length && W(WIN_REVEAL, .p = (void *) [[path stringByStandardizingPath] fileSystemRepresentation]); }
static void reveal_all(id self, SEL s, NSArray *urls) { for (NSURL *u in urls) if ([u isFileURL] && reveal([u path])) return; }
static BOOL reveal_in(id self, SEL s, NSString *path, NSString *root) { return reveal([path length] ? path : root); }
static BOOL open_file(id self, SEL s, NSString *path) { return reveal(path); }
static void show_note(id self, SEL s, NSString *title, NSString *text, long number) { NSMutableData *d = [NSMutableData data]; [d appendBytes: [title ?: @"" UTF8String] length: strlen([title ?: @"" UTF8String]) + 1]; [d appendBytes: [text ?: @"" UTF8String] length: strlen([text ?: @"" UTF8String]) + 1]; W(WIN_NOTE, .p = [d mutableBytes], .a = number); }      // for compat/notifications.m
static BOOL open_pdf(id self, SEL s, NSString *path) { return W(WIN_PDF, .p = (void *) [path fileSystemRepresentation]) != 0; }        // for compat/printing.m
static int find_place(id self, SEL s, double *to, BOOL again) { return (int) W(WIN_PLACE, .a = again, .p = to); }        // for compat/location.m
static long read_text(id self, SEL s, void *question) { return W(WIN_READ, .p = question); }        // for compat/livetext.m, from any thread
static BOOL (*old_open_url)(id, SEL, NSURL *);
static BOOL open_url(id self, SEL s, NSURL *u) { if (W(WIN_WRITE_TO, .p = (void *) ([[u absoluteString] UTF8String] ?: ""))) return YES; return [u isFileURL] ? reveal([u path]) : old_open_url ? old_open_url(self, s, u) : NO; }
// A Mac's dark mode is the user default AppleInterfaceStyle. Windows' setting stands in for it as long as nothing else is stored there.
static NSAppearance *(*old_look)(id, SEL);
static NSAppearance *system_look(id self, SEL s) {
    static int last; int now = (int) W(WIN_DARK); if (now != last) { last = now; [[NSUserDefaults standardUserDefaults] registerDefaults: @{@"AppleInterfaceStyle": now ? @"Dark" : @"Light"}]; }
    return old_look(self, s);
}
__attribute__((constructor)) static void explorer(void) {
    Method look = class_getInstanceMethod([NSApplication class], sel_registerName("_deriveSystemAppearance")); if (look) { old_look = (void *) method_getImplementation(look); method_setImplementation(look, (IMP) system_look); }
    class_replaceMethod([NSSavePanel class], @selector(beginSheetModalForWindow:completionHandler:), (IMP) begin_files, "v@:@@"); class_replaceMethod([NSSavePanel class], @selector(beginWithCompletionHandler:), (IMP) begin_files_alone, "v@:@");
    Class c = objc_getClass("MacWorkspace") ?: [NSWorkspace class]; Method m = class_getInstanceMethod(c, @selector(openURL:)); old_open_url = m ? (void *) method_getImplementation(m) : NULL;
    class_replaceMethod(c, sel_registerName("_ciderNote:text:number:"), (IMP) show_note, "v@:@@q");
    class_replaceMethod(c, sel_registerName("_ciderPDF:"), (IMP) open_pdf, "c@:@");
    class_replaceMethod(c, sel_registerName("_ciderPlace:again:"), (IMP) find_place, "i@:^dc"); class_replaceMethod(c, sel_registerName("_ciderRead:"), (IMP) read_text, "q@:^v"); class_replaceMethod(c, @selector(openURL:), (IMP) open_url, "c@:@"); class_replaceMethod(c, @selector(openFile:), (IMP) open_file, "c@:@");
    class_replaceMethod(c, @selector(activateFileViewerSelectingURLs:), (IMP) reveal_all, "v@:@"); class_replaceMethod(c, @selector(selectFile:inFileViewerRootedAtPath:), (IMP) reveal_in, "c@:@@");
}

// Hidden windows could not be brought back without a Dock: "Hide" puts them on the taskbar instead.
@implementation NSApplication (WindowsHide)
- (void) hide: (id) sender { for (NSWindow *w in [self orderedWindows]) if ([w isVisible] && [w styleMask] & NSWindowStyleMaskTitled) [w miniaturize: sender]; }       // miniaturizeAll: takes closed ones too, which then come back
@end
