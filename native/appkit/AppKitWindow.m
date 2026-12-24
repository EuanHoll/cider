// AppKit's windows (CGWindow) and the parts of them that OpenGL and Metal draw into (CGSubWindow).
#import "AppKitBackend.h"

// Has the scale in the device transform, because NSView replaces the user transform whenever it draws.
@interface WindowsContext : O2Context_builtin_FT
@end

@implementation WindowsContext

- (id)initWithSurface:(O2Surface *)s size:(NSSize)size {
    if (!(self = [super initWithSurface:s flipped:NO])) return nil;
    CGFloat w = O2SurfaceGetWidth(s), h = O2SurfaceGetHeight(s);
    _userToDeviceTransform = O2AffineTransformMake(w / size.width, 0, 0, -h / size.height, 0, h);
    O2ContextSetCTM(self, O2AffineTransformIdentity);
    return self;
}

@end

@implementation MenuStrip

- (void)placeAtTopOfScreen {
}

- (CGFloat)menusWidth {
    CGFloat x = 12;
    while (x < 4000 && [_barView itemIndexAtPoint:NSMakePoint(x, 8)] != NSNotFound)
        x += 8;
    return x;
}

@end

@interface WindowsSubWindow : CGSubWindow {
@public
    WindowsWindow *_parent;
    uint64_t _surface;
    CGRect _place, _clip;
    BOOL _visible, _opaque;
}
- (id)initWithParent:(WindowsWindow *)w frame:(CGRect)f;
@end

@implementation WindowsSubWindow

- (id)initWithParent:(WindowsWindow *)w frame:(CGRect)f {
    if (!(_surface = W(WIN_SURFACE, .window = handle(w)))) {
        [self release];
        return nil;
    }
    // Its owner may outlive the window
    _parent = [w retain];
    _place = f;
    _clip = CGRectInfinite;
    _visible = YES;
    [self update];
    return self;
}

- (void)dealloc {
    if (_surface) W(WIN_SURFACE_FREE, .window = _surface);
    [_parent release];
    [super dealloc];
}

// From points up from the window's bottom left corner
- (struct win_rect)pixels:(CGRect)r {
    CGFloat k = [self backingScaleFactor], x = lround(r.origin.x * k),
            y = lround(([_parent frame].size.height - CGRectGetMaxY(r)) * k);
    return (struct win_rect){x, y, MAX(1, lround(r.size.width * k)), MAX(1, lround(r.size.height * k))};
}

- (void)update {
    CGRect shown = CGRectIsInfinite(_clip) ? _place : CGRectIntersection(_place, _clip);
    BOOL some = !CGRectIsNull(shown) && !CGRectIsEmpty(shown);
    struct win_rect clip = [self pixels:some ? shown : _place];
    W(WIN_SURFACE_SET, .window = _surface, .rect = [self pixels:_place], .p = &clip,
      .a = (_visible && some ? SURFACE_VISIBLE : 0) | (_opaque ? SURFACE_OPAQUE : 0));
}

- (void *)nativeWindow {
    return (void *)_surface;
}

- (CGFloat)backingScaleFactor {
    return [_parent backingScaleFactor];
}

// Asked before each frame: the window may have moved to another monitor
- (CGSize)drawablePixelSize {
    [self update];
    struct win_rect r = [self pixels:_place];
    return CGSizeMake(r.w, r.h);
}

- (void)setFrame:(CGRect)f {
    if (!isfinite(f.origin.x + f.origin.y + f.size.width + f.size.height) || f.size.width > 16384 ||
        f.size.height > 16384)
        return;
    _place = f;
    [self update];
}

- (void)setClipRect:(CGRect)r {
    if (!CGRectEqualToRect(r, _clip)) {
        _clip = r;
        [self update];
    }
}

- (void)setOpaque:(BOOL)o {
    _opaque = o;
    [self update];
}

- (void)show {
    _visible = YES;
    [self update];
}

- (void)hide {
    _visible = NO;
    [self update];
}

@end

@implementation WindowsWindow

static void toplevel_event(CGSWindow *window, const CGSToplevelEvent *e, void *self) {
    WindowsWindow *w = [(WindowsWindow *)self retain];
    [w toplevelEvent:e];
    [w release];
}

- (BOOL)isTranslucent {
    if (!_delegate || [_delegate isOpaque]) return NO;
    NSColor *c = [_delegate backgroundColor];
    return !c || [c alphaComponent] < 1 || [[c colorSpaceName] isEqualToString:NSPatternColorSpace];
}

- (instancetype)initWithDelegate:(NSWindow *)d {
    if (!(self = [super init])) return nil;
    _delegate = d;
    _level = (int)[d level];
    _style = [d styleMask];
    _frame = [d frame];
    _frame.size = NSMakeSize(MAX(1, _frame.size.width), MAX(1, _frame.size.height));
    _alpha = 1;
    BOOL panel = [d isKindOfClass:[NSPanel class]], sheet = panel && (_style & NSDocModalWindowMask);
    if (sheet) _style = 0;
    _bar = _style & NSWindowStyleMaskTitled ? kCGSToplevelTitlebarStandard : kCGSToplevelTitlebarNone;
    // Menus, sheets and borderless windows that cannot become key never take the focus.
    _menu = [d isKindOfClass:[NSMenuWindow class]] || [d isKindOfClass:[NSPopUpWindow class]];
    _unmanaged = sheet || (!(_style & ~buttons_only) && (_menu || (!panel && ![d canBecomeKeyWindow])));
    _translucent = [self isTranslucent];
    CGSToplevelAttributes a = {.frame = NSRectToCGRect(_frame), .unmanaged = _unmanaged, .translucent = _translucent};
    if (!(_window = [_CGSNewToplevelWindow(&a) retain])) {
        [self release];
        return nil;
    }
    [_window setToplevelEventProc:toplevel_event info:self];
    [((WindowsDisplay *)[NSDisplay currentDisplay])->_all setObject:[NSValue valueWithNonretainedObject:self]
                                                             forKey:@(handle(self))];
    [self syncDelegateProperties];
    [_window setToplevelLevel:_level];
    [_window setToplevelHoldsInputForMenu:_menu];
    [self hints];
    [self updateStyle:_style first:YES];
    [self setWindowIcon];
    return self;
}

- (void)dealloc {
    [self invalidate];
    [super dealloc];
}

// May come more than once
- (void)invalidate {
    [(WindowsDisplay *)[NSDisplay currentDisplay] windowLeaves:_delegate unless:nil];
    [_old release];
    _old = nil;
    [_context release];
    _context = nil;
    [_window setToplevelEventProc:NULL info:NULL];
    [_delegate platformWindowDidInvalidateCGContext:self];
    _delegate = nil;
    [_parent release];
    _parent = nil;
    if (_strip) {
        W(WIN_STRIP, .window = handle(self));
        [_strip close];
        [_strip release];
        _strip = nil;
        [(WindowsDisplay *)[NSDisplay currentDisplay] lastWindowGone];
    }
    if (_window) {
        [((WindowsDisplay *)[NSDisplay currentDisplay])->_all removeObjectForKey:@(handle(self))];
        CGSReleaseWindow(CGSMainConnectionID(), [_window windowId]);
    }
    [_window release];
    _window = nil;
}

- (void)setWindowIcon {
    NSMutableArray *all = [NSMutableArray array];
    static const int sides[] = {16, 32, 48, 64};
    for (int i = 0; i < 4; i++) {
        NSData *d = [(WindowsDisplay *)[NSDisplay currentDisplay] applicationIconPixelsOfSide:sides[i]];
        if (d) [all addObject:d];
    }
    [_window setToplevelIcons:all];
}

// The taskbar and which window this one stays in front of
- (void)hints {
    int p = [_delegate respondsToSelector:@selector(_windowPresentation)] ? [_delegate _windowPresentation]
                                                                          : DarlingWindowPresentationApplication;
    BOOL modal = [_delegate isSheet] || [NSApp modalWindow] == _delegate;
    WindowsWindow *parent = nil;
    if (modal || _menu || p != DarlingWindowPresentationApplication || [_delegate isKindOfClass:[NSPanel class]]) {
        NSWindow *candidates[] = {[_delegate parentWindow], [NSApp mainWindow], [NSApp keyWindow]};
        for (int i = 0; i < 3 && !parent; i++) {
            WindowsWindow *w = platform(candidates[i]), *up = w;
            int depth = 0;
            while (up && up != self && depth++ < 16)
                up = up->_parent;
            if (w && w->_window && up != self) parent = w;
        }
    }
    if (parent != _parent) {
        [_parent release];
        _parent = [parent retain];
    }
    CGSToplevelHints h = {.acceptsKeyboardInput = [_delegate canBecomeKeyWindow],
                          .takesFocusWhenShown =
                              p == DarlingWindowPresentationApplication && [NSApp _mayTakeInputFocus],
                          .skipsTaskList = p != DarlingWindowPresentationApplication,
                          .transientFor = parent ? parent->_window : nil};
    [_window setToplevelHints:&h];
    [self limits:_style];
}

- (void)presentationChanged {
    if (_shown && _window) [self hints];
}

// For the user's resizing; the program may go past them
- (void)limits:(NSUInteger)style {
    if (!(style & NSWindowStyleMaskResizable) || !_delegate) return;
    NSSize least = [_delegate _minFrameSize], most = [_delegate _maxFrameSize], now = _frame.size;
    least.width = MIN(least.width, now.width);
    least.height = MIN(least.height, now.height);
    if (most.width > 0) most.width = MAX(most.width, now.width);
    if (most.height > 0) most.height = MAX(most.height, now.height);
    [_window setToplevelMinimumSize:NSSizeToCGSize(least) maximumSize:NSSizeToCGSize(most)];
}

- (void)sizeLimitsChanged {
    [self limits:_style];
}

// Asked for, or a window without a title that covers a monitor (a game)
- (BOOL)wantsFull:(NSUInteger)style frame:(NSRect)f {
    if (_unmanaged) return NO;
    return (style & NSWindowStyleMaskFullScreen) ||
           (!(style & NSWindowStyleMaskTitled) && [_window toplevelFrameCoversDisplay:NSRectToCGRect(f)]);
}

- (void)updateStyle:(NSUInteger)style first:(BOOL)first {
    NSUInteger old = _style;
    _style = style;
    [self limits:style];
    [_window setToplevelTitlebarKind:_bar];
    [self corners];
    [self titlebar];
    BOOL left = (old & ~style & NSWindowStyleMaskFullScreen) != 0;
    [_window setToplevelFullscreen:!left && [self wantsFull:style frame:[self frame]] force:first];
}

- (NSUInteger)styleMask {
    return _style;
}

- (void)setStyleMask:(NSUInteger)style {
    [self updateStyle:style first:NO];
    if (_shown) [self strip];
}

- (void)setTitlebarKind:(int)kind {
    _bar = kind;
    [_window setToplevelTitlebarKind:kind];
    [self titlebar];
}

// A menu's or a sheet's: Windows rounds it and gives it a shadow
- (void)corners {
    _radius = [_delegate respondsToSelector:@selector(_shapedCornerRadius)] ? [_delegate _shapedCornerRadius]
              : [_delegate styleMask] & NSDocModalWindowMask                ? 12
                                                                            : 0;
    if (_bar == kCGSToplevelTitlebarNone) [_window setToplevelCornerRadius:_radius];
}

- (void)titlebar {
    // A window without buttons makes them, in vain, whenever it is asked for one, and that comes back here
    static BOOL busy;
    if (busy) return;
    busy = YES;
    NSThemeFrame *frame = (NSThemeFrame *)[[_delegate contentView] superview];
    while (frame && ![frame isKindOfClass:[NSThemeFrame class]])
        frame = (NSThemeFrame *)[frame superview];
    BOOL shown = _bar == kCGSToplevelTitlebarStandard && !(_style & NSWindowStyleMaskFullScreen);
    if (frame) {
        NSView *bar = shown ? [frame _hiddenTitlebarView] : nil, *box = [bar superview];
        NSRect b = [frame bounds];
        if (shown) {
            NSRect r = NSMakeRect(0, NSMaxY(b) - titlebar_height, b.size.width, titlebar_height);
            if (!NSEqualRects([box frame], r)) [box setFrame:r];
            [box setHidden:NO];
            if (_style & NSWindowStyleMaskFullSizeContentView && [[frame subviews] lastObject] != box)
                [frame addSubview:box positioned:NSWindowAbove relativeTo:nil];
            for (int i = 0; i < 3; i++) {
                NSButton *n = [_delegate standardWindowButton:i];
                if ([n superview] == bar) [n setFrame:NSMakeRect(8 + 20 * i, (titlebar_height - 16) / 2, 14, 16)];
            }
        } else {
            for (NSView *v in [frame subviews])
                if ([v isKindOfClass:objc_getClass("NSTitlebarContainerView")]) [v setHidden:YES];
        }
    }
    [self layout];
    busy = NO;
}

// Where Windows finds the title bar and the buttons
- (void)layout {
    CGSToplevelDecorationLayout l = {
        .titleHeight =
            _bar == kCGSToplevelTitlebarStandard && !(_style & NSWindowStyleMaskFullScreen) ? titlebar_height : 0,
        .size = NSSizeToCGSize(_frame.size),
        .resizable = (_style & NSWindowStyleMaskResizable) != 0};
    CGRect *to[] = {&l.closeButton, &l.miniaturizeButton, &l.zoomButton};
    for (int i = 0; i < 3; i++) {
        *to[i] = CGRectNull;
        NSButton *n = _style & NSWindowStyleMaskTitled ? [_delegate standardWindowButton:i] : nil;
        if ([n window] && [n isEnabled] && ![n isHiddenOrHasHiddenAncestor]) {
            NSRect r = [n convertRect:[n bounds] toView:nil];
            r.origin.y = _frame.size.height - NSMaxY(r);
            *to[i] = NSRectToCGRect(r);
        }
    }
    if (!memcmp(&l, &_layout, sizeof l)) return;
    _layout = l;
    [_window setToplevelClientDecorationLayout:&l];
}

- (void)redrawTitlebar {
    for (int i = 0; i < 3; i++)
        [[_delegate standardWindowButton:i] setNeedsDisplay:YES];
    NSView *bar = [[_delegate standardWindowButton:0] superview];
    if ([bar isKindOfClass:objc_getClass("NSTitlebarView")]) [bar setNeedsDisplay:YES];
}

// The signs in the buttons show while the pointer is over any of them
- (void)pointer:(CGPoint)p inside:(BOOL)inside {
    _pointer = p;
    CGRect all = CGRectUnion(_layout.closeButton, CGRectUnion(_layout.miniaturizeButton, _layout.zoomButton));
    BOOL over = inside && !CGRectIsNull(all) && CGRectContainsPoint(CGRectInset(all, -3, -3), p);
    if (over == _hovered) return;
    _hovered = over;
    for (int i = 0; i < 3; i++)
        [[_delegate standardWindowButton:i] setNeedsDisplay:YES];
}

- (void)strip {
    BOOL wanted = _window && _style & NSWindowStyleMaskTitled && _style & NSWindowStyleMaskFullSizeContentView &&
                  ![_delegate isKindOfClass:[NSPanel class]] && [_delegate canBecomeMainWindow] &&
                  [_delegate canBecomeKeyWindow] && [[NSApp mainMenu] numberOfItems];
    if (!wanted && _strip) {
        W(WIN_STRIP, .window = handle(self));
        [_strip close];
        [_strip release];
        _strip = nil;
    }
    if (!wanted) return;
    if (!_strip) {
        NSDictionary *info = [[NSBundle mainBundle] localizedInfoDictionary] ?: [[NSBundle mainBundle] infoDictionary];
        NSString *name = info[@"CFBundleName"] ?: [[NSBundle mainBundle] infoDictionary][@"CFBundleName"] ?: [[NSProcessInfo processInfo] processName];
        _strip = [[MenuStrip alloc] initWithMenu:[NSApp mainMenu] applicationName:name];
        [_strip platformWindow];
    } else {
        [_strip setMainMenu:[NSApp mainMenu]];
    }
    W(WIN_STRIP, .window = handle(self), .a = handle(platform(_strip)),
      .rect = {0, 0, [_strip menusWidth], [NSMainMenuView menuHeight]});
    [_strip orderFront:nil];
}

- (void)ensureShown {
    if (_hiding) {
        _hiding = NO;
        return;
    }
    if (_shown || !_window) return;
    [self hints];
    [self titlebar];
    [self strip];
    [_window setToplevelFullscreen:[self wantsFull:_style frame:[self frame]] force:NO];
    BOOL t = [self isTranslucent];
    if (!_everShown && t != _translucent) {
        CGSToplevelAttributes a = {
            .frame = NSRectToCGRect([self frame]), .unmanaged = _unmanaged, .translucent = _translucent = t};
        [_window recreateToplevelWithAttributes:&a];
    }
    [_window orderWindow:kCGSOrderIn relativeTo:nil];
    _shown = _everShown = YES;
    if (_wantsKey) [self makeKey];
}

- (void)hideNow {
    _hiding = NO;
    if (!_window) return;
    [_window orderWindow:kCGSOrderOut relativeTo:nil];
    _shown = _wantsKey = NO;
    if (_strip) [(WindowsDisplay *)[NSDisplay currentDisplay] lastWindowGone];
}

// A window that comes back in the same pass of the run loop never goes
- (void)hideWindow {
    if (!_shown || _menu) {
        [self hideNow];
        return;
    }
    if (_hiding) return;
    _hiding = YES;
    _wantsKey = NO;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        if (_hiding) [self hideNow];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (void)showWindowWithoutActivation {
    [self ensureShown];
}

- (void)showWindowForAppActivation:(NSRect)f {
    [self ensureShown];
}

- (void)hideWindowForAppDeactivation:(NSRect)f {
}

- (void)placeAboveWindow:(NSInteger)n {
    [self place:n above:YES];
}

- (void)placeBelowWindow:(NSInteger)n {
    [self place:n above:NO];
}

- (void)place:(NSInteger)n above:(BOOL)above {
    id other = [CGWindow windowWithWindowNumber:n];
    CGSWindow *o = [other isKindOfClass:[WindowsWindow class]] ? ((WindowsWindow *)other)->_window : nil;
    if (!_delegate || [_delegate isVisible]) [self ensureShown];
    if (above)
        [_window orderToplevelAbove:o];
    else
        [_window orderToplevelBelow:o];
}

- (void)sheetOrderFrontFromFrame:(NSRect)f aboveWindow:(CGWindow *)w {
    [self setFrame:f];
    [self placeAboveWindow:[w windowNumber]];
}

- (void)sheetOrderOutToFrame:(NSRect)f {
    [self hideWindow];
}

- (void)makeKey {
    if (_receiving) return; // Windows already gave it the focus
    _wantsKey = YES;
    if (!_shown) return;
    [_window requestToplevelKeyboardFocus];
    if ([_window toplevelHoldsKeyboardFocus] && ![_delegate isKeyWindow])
        [(WindowsDisplay *)[NSDisplay currentDisplay] windowHoldsFocus:self];
}

- (BOOL)takeKeyRequest {
    BOOL r = _wantsKey;
    _wantsKey = NO;
    return r;
}

- (BOOL)isMenuOrPopup {
    return _menu || _unmanaged;
}

- (BOOL)isMapped {
    return _shown;
}

- (BOOL)isFullyTransparent {
    return _alpha <= 0;
}

- (void)makeMain {
}

- (void)captureEvents {
}

- (void)flashWindow {
}

- (BOOL)moveByWindowSystem {
    return [_window beginToplevelMoveByWindowSystem] == kCGErrorSuccess;
}

- (void)miniaturize {
    [_window miniaturizeToplevel];
}

- (void)deminiaturize {
    [_window deminiaturizeToplevel];
}

- (BOOL)isMiniaturized {
    return [_window toplevelIsMiniaturized];
}

- (BOOL)isOccluded {
    return NO;
}

- (BOOL)zoomByWindowSystem {
    return [_window zoomToplevel];
}

- (BOOL)isZoomedByWindowSystem {
    return [_window toplevelIsZoomed];
}

- (BOOL)isFullScreen {
    return [_window toplevelIsFullscreen];
}

- (void)setDelegate:d {
    [(WindowsDisplay *)[NSDisplay currentDisplay] windowLeaves:_delegate unless:d];
    _delegate = d;
    [self syncDelegateProperties];
}

- delegate {
    return _delegate;
}

- (void)syncDelegateProperties {
    [_window setToplevelIgnoresMouseEvents:[_delegate ignoresMouseEvents]];
    if (_delegate && [_delegate alphaValue] != _alpha) [self setAlphaValue:[_delegate alphaValue]];
}

- (void)setAlphaValue:(CGFloat)a {
    _alpha = a;
    [_window setToplevelAlpha:a];
}

- (void)setTitle:(NSString *)t {
    [_window setProperty:kCGSWindowTitle value:(CFTypeRef)t];
    [self redrawTitlebar];
}

- (void)setLevel:(int)level {
    _level = level;
    [_window setToplevelLevel:level];
}

- (void)setOpaque:(BOOL)o {
}

- (void)setHasShadow:(BOOL)s {
    [_window setToplevelHasShadow:s];
}

- (NSInteger)_assignedWindowNumber {
    return _window ? [_window windowId] : 0;
}

- (unsigned long)platformWindowID {
    return _window ? handle(self) : 0;
}

- (void)addEntriesToDeviceDictionary:(NSDictionary *)d {
}

- (CGFloat)backingScaleFactor {
    return [_window toplevelBackingScaleFactor];
}

- (CGRect)frame {
    return _window ? [_window toplevelFrame] : NSRectToCGRect(_frame);
}

- (void)setFrame:(CGRect)f {
    f.size = CGSizeMake(MAX(1, f.size.width), MAX(1, f.size.height));
    BOOL full = [self wantsFull:_style frame:f], moved = !CGPointEqualToPoint(_frame.origin, f.origin),
         sized = !CGSizeEqualToSize(_frame.size, f.size);
    if ([_window toplevelFullscreenRequested] && (!full || moved)) [_window setToplevelFullscreen:NO force:NO];
    _frame = f;
    if (sized) [self limits:_style];
    [_window setToplevelFrame:f];
    if (sized) [self newSize];
    if (full && ![_window toplevelFullscreenRequested]) [_window setToplevelFullscreen:YES force:NO];
}

- (void)newSize {
    if (![_context resizeWithNewSize:_frame.size]) {
        if (_context) {
            [_old release];
            _old = [[_context surface] retain];
        }
        [_context release];
        _context = nil;
        [_delegate platformWindowDidInvalidateCGContext:self];
    }
}

// ---- drawing ----
- (O2Context *)cgContext {
    if (_context) return _context;
    CGSize s = [_window toplevelDeviceSizeForSize:_frame.size];
    if (!(_frame.size.width >= 1 && _frame.size.height >= 1 && s.width <= 65535 && s.height <= 65535)) return nil;
    O2ColorSpaceRef rgb = O2ColorSpaceCreateDeviceRGB();
    O2Surface *surface = [[O2Surface alloc] initWithBytes:NULL
                                                    width:s.width
                                                   height:s.height
                                         bitsPerComponent:8
                                              bytesPerRow:0
                                               colorSpace:rgb
                                               bitmapInfo:kO2ImageAlphaPremultipliedFirst | kO2BitmapByteOrder32Little];
    if (_old) { // until it is drawn again: the old picture, its last column and row repeated
        size_t w = O2SurfaceGetWidth(_old), h = O2SurfaceGetHeight(_old), row = O2SurfaceGetBytesPerRow(_old),
               W = s.width, H = s.height, to = O2SurfaceGetBytesPerRow(surface);
        char *a = O2SurfaceGetPixelBytes(_old), *b = O2SurfaceGetPixelBytes(surface);
        if (a && b && w && h) {
            for (size_t y = 0; y < H; y++) {
                uint32_t *p = (uint32_t *)(a + MIN(y, h - 1) * row), *q = (uint32_t *)(b + y * to);
                memcpy(q, p, MIN(w, W) * 4);
                for (size_t x = w; x < W; x++)
                    q[x] = p[w - 1];
            }
        }
        [_old release];
        _old = nil;
    }
    O2ColorSpaceRelease(rgb);
    _context = [[WindowsContext alloc] initWithSurface:surface size:_frame.size];
    [surface release];
    return _context;
}

- (void)flushBuffer {
    if (!_context) return;
    [self layout]; // a program may have moved the buttons
    if ([_delegate hasShadow] && _bar == kCGSToplevelTitlebarNone && !_radius) {
        [_delegate _drawShadowEdgeIntoContext:_context
                                         size:NSSizeToCGSize(_frame.size)
                                        scale:[self backingScaleFactor]];
    }
    O2ContextFlush(_context);
    O2Surface *s = [_context surface];
    size_t w = O2SurfaceGetWidth(s), h = O2SurfaceGetHeight(s);
    [_window presentBackingBytes:O2SurfaceGetPixelBytes(s)
                           width:w
                          height:h
                     bytesPerRow:O2SurfaceGetBytesPerRow(s)
                          damage:CGRectMake(0, 0, w, h)
                          opaque:NO
                           owner:_context];
}

// OpenGL views and layers draw into a part of the window of their own.
- (CGSubWindow *)createSubWindowWithFrame:(CGRect)f {
    return [[[WindowsSubWindow alloc] initWithParent:self frame:f] autorelease];
}

// From back to front
- (void)orderSubWindows:(NSArray *)all {
    if ([all count] > 1) {
        for (CGSubWindow *w in all)
            W(WIN_SURFACE_FRONT, .window = (uint64_t)[w nativeWindow]);
    }
}

- (CGLContextObj)cglContext {
    return NULL;
}

// ---- events ----
- (NSPoint)fromTop:(NSPoint)p {
    return NSMakePoint(p.x, _frame.size.height - p.y);
}

- (NSPoint)mouseLocationOutsideOfEventStream {
    return [self fromTop:_pointer];
}

- (void)toplevelEvent:(const CGSToplevelEvent *)e {
    NSWindow *d = [[_delegate retain] autorelease];
    WindowsDisplay *display = (WindowsDisplay *)[NSDisplay currentDisplay];
    switch (e->kind) {
    case kCGSToplevelEventCloseRequested: // later, not in the middle of reading events
        [[NSRunLoop currentRunLoop] cancelPerformSelector:@selector(platformWindowWillClose:) target:d argument:self];
        [[NSRunLoop currentRunLoop]
            performSelector:@selector(platformWindowWillClose:)
                     target:d
                   argument:self
                      order:0
                      modes:@[ NSDefaultRunLoopMode, NSModalPanelRunLoopMode, NSEventTrackingRunLoopMode ]];
        break;
    case kCGSToplevelEventFrameChanged: {
        BOOL sized = !NSEqualSizes(_frame.size, NSSizeFromCGSize(e->rect.size));
        _frame = NSRectFromCGRect(e->rect);
        if (sized) [self newSize];
        [d platformWindow:self frameChanged:[self frame] didSize:e->resized];
        if (e->resized) [d displayIfNeeded];
        break;
    }
    case kCGSToplevelEventExposed:
        [self flushBuffer];
        [d platformWindowExposed:self inRect:[self upright:e->rect]];
        break;
    case kCGSToplevelEventBackingScaleChanged:
        [_context release];
        _context = nil;
        [d platformWindowDidInvalidateCGContext:self];
        [d platformWindow:self didChangeBackingScaleFrom:e->oldScale];
        [d platformWindowExposed:self inRect:NSMakeRect(0, 0, _frame.size.width, _frame.size.height)];
        break;
    case kCGSToplevelEventFocusGained:
        [display window:self focused:YES];
        [self redrawTitlebar];
        break;
    case kCGSToplevelEventFocusLost:
        [display window:self focused:NO];
        [self redrawTitlebar];
        break;
    case kCGSToplevelEventMiniaturized: [d platformWindowMiniaturized:self]; break;
    case kCGSToplevelEventDeminiaturized: [d platformWindowDeminiaturized:self]; break;
    case kCGSToplevelEventFullscreenChanged: [d platformWindow:self didChangeFullScreen:e->state]; break;
    case kCGSToplevelEventWillBeginSizing: [d platformWindowWillBeginSizing:self]; break;
    case kCGSToplevelEventDidEndSizing: [d platformWindowDidEndSizing:self]; break;
    case kCGSToplevelEventWillMove: [d platformWindowWillMove:self]; break;
    case kCGSToplevelEventDidMove: [d platformWindowExitMove:self]; break;
    default: break;
    }
}

- (NSRect)upright:(CGRect)r {
    return NSMakeRect(r.origin.x, _frame.size.height - CGRectGetMaxY(r), r.size.width, r.size.height);
}

@end
