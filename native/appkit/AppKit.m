// AppKit's display and windows on Win32. Darling's AppKit loads this as Windows.backend, next to its own X11 and
// Wayland ones; the windows themselves are CoreGraphics' (CoreGraphicsWindow.m). What the methods have to do follows
// Darling's X11 backend (X11Display.m, X11Window.m, copyright (c) 2008 Johannes Fortmann and Darling's authors, MIT
// licence).
// Windows draws no title bar: the title bar and its three buttons are AppKit's own views, at the top of the window's
// client area.
#import "AppKitBackend.h"

// What the CoreGraphics side calls its connection
enum { WINDOWS_KIND = 3 };

@implementation WindowsDisplay
- init {
    if (!(self = [super init])) return nil;
    if (!win_available() || _CGSNativeConnectionKind() != WINDOWS_KIND || !_CGSNativeConnectionDisplay()) {
        [self release];
        return nil;
    }
    CGLRegisterNativeDisplay(_CGSNativeConnectionDisplay());
    _all = [NSMutableDictionary new];
    patch_theme();
    _CGSSetNativeConnectionObserver(self);
    NSNotificationCenter *n = [NSNotificationCenter defaultCenter];
    for (NSString *s in @[
             NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification, NSWindowDidBecomeMainNotification,
             NSWindowDidResignMainNotification
         ])
        [n addObserver:self selector:@selector(activeChanged:) name:s object:nil];
    for (NSString *s in
         @[ NSMenuDidAddItemNotification, NSMenuDidRemoveItemNotification, NSMenuDidChangeItemNotification ])
        [n addObserver:self selector:@selector(menuChanged:) name:s object:nil];
    return self;
}

- (void)activeChanged:(NSNotification *)n {
    [platform([n object]) redrawTitlebar];
}

- (CGWindow *)newWindowWithDelegate:(NSWindow *)d {
    return [[WindowsWindow alloc] initWithDelegate:d];
}

- (WindowsWindow *)windowForHandle:(uint64_t)h {
    return [[_all objectForKey:@(h)] nonretainedObjectValue];
}

// The title bar is inside the window here, so a window's frame is that much higher than its content.
static CGFloat bar_height(NSUInteger s) {
    return s & NSWindowStyleMaskTitled && !(s & (NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskFullScreen))
               ? titlebar_height
               : 0;
}

- (CGRect)insetRect:(CGRect)f forNativeWindowBorderWithStyle:(NSUInteger)s {
    f.size.height -= bar_height(s);
    return f;
}

- (CGRect)outsetRect:(CGRect)f forNativeWindowBorderWithStyle:(NSUInteger)s {
    f.size.height += bar_height(s);
    return f;
}

// Without the taskbar's part, which a zoomed window leaves free
- (NSArray *)_screensFromDisplays {
    struct win_screen s[16];
    int n = (int)W(WIN_SCREENS, .p = s, .a = 16);
    if (n <= 0) return [super _screensFromDisplays];
    NSMutableArray *all = [NSMutableArray array];
    double high = s[0].frame.h;
    for (int i = 0; i < n; i++) {
        struct win_rect f = s[i].frame, w = s[i].work;
        NSScreen *c = [[[NSScreen alloc] initWithFrame:NSMakeRect(f.x, high - f.y - f.h, f.w, f.h)
                                          visibleFrame:NSMakeRect(w.x, high - w.y - w.h, w.w, w.h)] autorelease];
        [c setCgDirectDisplayID:s[i].id ?: i + 1];
        [c _setBackingScaleFactor:s[i].scale];
        [c _setOutputName:[NSString stringWithFormat:@"%S", s[i].name]];
        [all addObject:c];
    }
    return all;
}

- (void)nativeConnectionDisplayLayoutChanged {
    [self _invalidateScreens];
}

- (NSDraggingManager *)draggingManager {
    return [NSCGSDraggingManager sharedManager];
}

- (BOOL)usesPointerController {
    return NO;
}

// Without the Mac's menu bar and Dock nobody can reach a program that has no window left, so it quits, like Windows
// programs do.
- (void)lastWindowGone {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(quitWithoutWindows) object:nil];
    [self performSelector:@selector(quitWithoutWindows)
               withObject:nil
               afterDelay:1.5
                  inModes:@[ NSRunLoopCommonModes ]];
}

- (void)quitWithoutWindows {
    for (NSValue *v in [_all allValues]) {
        WindowsWindow *w = [v nonretainedObjectValue];
        if ((w->_shown || [w isMiniaturized]) && !w->_menu && w->_style & NSWindowStyleMaskTitled) return;
    }
    [NSApp terminate:nil];
}

- (void)hideCursorCounted {
    CGDisplayHideCursor(kCGNullDirectDisplay);
}

- (void)unhideCursorCounted {
    CGDisplayShowCursor(kCGNullDirectDisplay);
}

- (void)forceShowCursor {
    _cursorHiddenUntilMouseMoves = NO;
    CGSForceShowCursor(CGSMainConnectionID());
}

- (void)beep {
    W(WIN_BEEP);
}

- (void)applicationIconImageChanged {
    [super applicationIconImageChanged];
    for (NSValue *v in [_all allValues])
        [[v nonretainedObjectValue] setWindowIcon];
}

- (void)willWaitForEvents {
    _CGSProcessNativeConnectionEvents();
    for (NSValue *v in [_all allValues])
        [((WindowsWindow *)[v nonretainedObjectValue])->_strip displayIfNeeded];
}

- (void)_mainMenuDidChange:(NSMenu *)menu {
    [super _mainMenuDidChange:menu];
    [self menuChanged:nil];
}

// The strips' titles
- (void)menuChanged:(NSNotification *)n {
    if (n && [n object] != [NSApp mainMenu]) return;
    for (NSValue *v in [_all allValues]) {
        WindowsWindow *w = [v nonretainedObjectValue];
        if (w->_shown) [w strip];
        [w->_strip menuChanged];
    }
}

// Asking for a number registers it
- (NSArray *)orderedWindowNumbers {
    for (NSValue *v in [_all allValues])
        [[v nonretainedObjectValue] windowNumber];
    return _CGSOrderedToplevelWindowIDs();
}

// It is about to go away
- (void)windowLeaves:d unless:other {
    if (d && d != other && _focused == d) _focused = nil;
}

- (void)windowHoldsFocus:(WindowsWindow *)w {
    id d = [w delegate];
    if (_focused) {
        id old = _focused;
        _focused = nil;
        [old platformWindowDeactivated:w checkForAppDeactivation:NO];
    }
    w->_receiving = YES;
    [d platformWindowActivated:w displayIfNeeded:YES];
    w->_receiving = NO;
    _focused = d;
}

- (void)window:(WindowsWindow *)w focused:(BOOL)gained {
    NSWindow *d = [w delegate];
    if (!gained) {
        [d platformWindowDeactivated:w checkForAppDeactivation:NO];
        _focused = nil;
        return;
    }
    if (![w isMapped]) return;
    if ([d attachedSheet])
        [[d attachedSheet] makeKeyAndOrderFront:d];
    else
        [self windowHoldsFocus:w];
}

- (void)nativeConnectionFocusMovedToAnotherClient {
    [NSApp _systemFocusMovedToAnotherClient];
}

// From a second start of Safari.exe: opened like an address on the command line.
- (void)openAddresses {
    static uint16_t text[32768];
    int64_t n;
    id d = [NSApp delegate];
    while ((n = W(WIN_ADDRESS, .p = text, .a = 32768))) {
        if ([d respondsToSelector:@selector(application:openFile:)])
            [d application:NSApp openFile:[NSString stringWithCharacters:text length:n]];
    }
}

// AppKit only does it for views that ask what the look is
static void redraw(NSView *v) {
    [v setNeedsDisplay:YES];
    for (NSView *s in [v subviews])
        redraw(s);
}

// The cursor and the tracking areas follow the pointer
- (void)nativeConnectionEvent:(void *)event {
    const struct win_event *e = event;
    if (e->kind == WE_NOTE) {
        [[NSNotificationCenter defaultCenter] postNotificationName:@"CiderNoteClicked"
                                                            object:nil
                                                          userInfo:@{@"number" : @(e->code)}];
        return;
    }
    if (e->kind == WE_LOOK) {
        [NSApp performSelector:sel_registerName("_systemAppearanceDidChange")];
        for (NSWindow *w in [NSApp windows])
            redraw([[w contentView] superview] ?: [w contentView]);
        return;
    }
    if (e->kind == WE_DRAGGED) {
        drag_returns(e->code);
        return;
    }
    if (e->kind == WE_OPEN) {
        [self performSelector:@selector(openAddresses) withObject:nil afterDelay:0];
        return;
    }
    WindowsWindow *w = [self windowForHandle:e->window];
    if (!w) return;
    if (e->kind == WE_DROP) {
        drop_event(e, [w delegate]);
        return;
    }
    if (e->kind == WE_LEAVE) {
        [w pointer:CGPointMake(-1, -1) inside:NO];
        [[w delegate] platformWindowSetCursorEvent:w];
        return;
    }
    if (e->kind != WE_MOUSE) return;
    [w pointer:CGPointMake(e->wx, e->wy) inside:YES];
    if (e->code >= 0) return;
    if (e->buttons & 1 && dragged) drag_leaves();
    [self pointerMoved];
    if (e->buttons || [[w delegate] acceptsMouseMovedEvents]) [[w delegate] platformWindowSetCursorEvent:w];
}

- (BOOL)nativeConnectionWillPostPointerEvent:(CGEventRef)event forXEvent:(void *)from {
    const struct win_event *e = from;
    NSWindow *d = [[self windowForHandle:e->window] delegate];
    if (e->kind != WE_MOUSE) return YES;
    // On a Mac the click that brings a window to the front does no more than that, unless its view asks for it. On
    // Windows it also presses what is under it: every click says the window was in front.
    if (e->code >= 0) {
        if (e->count) CGEventSetIntegerValueField(event, kCGSMouseEventWindowKeyState, 1);
        return YES;
    }
    return e->buttons || !d || [d acceptsMouseMovedEvents];
}

- (BOOL)windowNumber:(NSInteger *)number location:(NSPoint *)at hasLocation:(BOOL *)has forPointerEvent:(CGEventRef)e {
    WindowsWindow *w = [self windowForHandle:CGEventGetIntegerValueField(e, kCGSEventNativeWindow)];
    if (!w) return NO;
    *number = [[w delegate] windowNumber];
    CGPoint p = CGEventGetLocation(e);
    // No event tap moved it
    if (llround(p.x * 1024) == CGEventGetIntegerValueField(e, kCGSEventPostedLocationX) &&
        llround(p.y * 1024) == CGEventGetIntegerValueField(e, kCGSEventPostedLocationY)) {
        *at = [w fromTop:NSMakePoint(CGEventGetIntegerValueField(e, kCGSEventNativeLocationX) / 1024.,
                                     CGEventGetIntegerValueField(e, kCGSEventNativeLocationY) / 1024.)];
        *has = YES;
    }
    return YES;
}

// For the key window, unless a menu has the focus
- (BOOL)windowNumber:(NSInteger *)number location:(NSPoint *)at forKeyEvent:(CGEventRef)e {
    uint64_t h = CGEventGetIntegerValueField(e, kCGSEventNativeWindow);
    if (!h) return [super windowNumber:number location:at forKeyEvent:e];
    WindowsWindow *w = [self windowForHandle:h], *key = platform([NSApp keyWindow]);
    if (w && ![w isMenuOrPopup] && [key isMapped]) w = key;
    *number = [[w delegate] windowNumber];
    *at = w ? [w mouseLocationOutsideOfEventStream] : NSZeroPoint;
    return YES;
}

- (NSEvent *)keyEventCreated:(NSEvent *)n fromCGEvent:(CGEventRef)e {
    return [self applyControlActsAsCommandToKeyEvent:n];
}

- (BOOL)implementsCustomPanelForClass:(Class)c {
    return [c isSubclassOfClass:[NSSavePanel class]];
}

- (int)savePanel:(NSSavePanel *)p runModalForDirectory:(NSString *)d file:(NSString *)f {
    return choose_files(p);
}

- (int)openPanel:(NSOpenPanel *)p runModalForDirectory:(NSString *)d file:(NSString *)f types:(NSArray *)t {
    return choose_files(p);
}

@end

// Hidden windows could not be brought back without a Dock: "Hide" puts them on the taskbar instead.
@implementation NSApplication (WindowsHide)

// miniaturizeAll: takes closed ones too, which then come back
- (void)hide:(id)sender {
    for (NSWindow *w in [self orderedWindows])
        if ([w isVisible] && [w styleMask] & NSWindowStyleMaskTitled) [w miniaturize:sender];
}

@end
