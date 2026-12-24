// CoreGraphics' windows on Win32, and the surfaces they show.
#import "CoreGraphicsBackend.h"

// A program's own part of a window for OpenGL (CGSAddSurface).
@interface WindowsSurface : CGSSurface {
    uint64_t _surface;
    BOOL _visible;
}
@end

@implementation WindowsSurface

- (instancetype)initWithWindow:(CGSWindow *)w surfaceID:(CGSSurfaceID)n {
    if (!(self = [super initWithWindow:w surfaceID:n])) return nil;
    _surface = W(WIN_SURFACE, .window = (uint64_t)[w nativeWindow]);
    return self;
}

- (void)dealloc {
    W(WIN_SURFACE_FREE, .window = _surface);
    [super dealloc];
}

- (void *)nativeWindow {
    return (void *)_surface;
}

- (void)update {
    CGFloat k = [_window toplevelBackingScaleFactor];
    W(WIN_SURFACE_SET, .window = _surface,
      .rect = {_bounds.origin.x * k, _bounds.origin.y * k, _bounds.size.width * k, _bounds.size.height * k},
      .a = _visible);
}

- (CGError)setVisible:(BOOL)v {
    _visible = v;
    if (!CGRectIsNull(_bounds)) [self update];
    return kCGErrorSuccess;
}

- (CGError)setBounds:(CGRect)r {
    if (!(r.size.width >= 1 && r.size.height >= 1)) return kCGErrorIllegalArgument;
    [self _boundsDidChange:r];
    [self update];
    return kCGErrorSuccess;
}

@end

@implementation WindowsWindowCG {
    int _style;
    struct win_info _info;
    NSString *_title;
    CGSToplevelTitlebarKind _bar;
    CGSize _least, _most;
    BOOL _hidden, _menu, _wantsFull, _shadow;
}

- (WindowsConnection *)windows {
    return (WindowsConnection *)_connection;
}

- (instancetype)create:(struct win_rect)frame {
    _handle = W(WIN_CREATE, .rect = frame, .a = _style);
    if (!_handle) {
        [self release];
        return nil;
    }
    NSMutableDictionary *all = [self windows]->_byHandle;
    @synchronized(all) {
        [all setObject:[NSValue valueWithPointer:self] forKey:@(_handle)];
    }
    [self read];
    return self;
}

- (instancetype)initWithRegion:(CGSRegionRef)region connection:(CGSConnection *)c windowID:(CGSWindowID)number {
    if (!(self = [super initWithRegion:region connection:c windowID:number])) return nil;
    CGRect r = CGRectZero;
    if (region) CGSRegionToRect(region, &r);
    return [self create:(struct win_rect){r.origin.x, r.origin.y, MAX(1, r.size.width), MAX(1, r.size.height)}];
}

// AppKit's space has its origin at the bottom left of the main screen, Windows' at the top left.
- (struct win_rect)flip:(CGRect)r {
    return (struct win_rect){r.origin.x, [[self windows] mainHeight] - CGRectGetMaxY(r), MAX(1, r.size.width),
                             MAX(1, r.size.height)};
}

- (instancetype)initToplevel:(const CGSToplevelAttributes *)a
                  connection:(CGSConnection *)c
                    windowID:(CGSWindowID)number {
    if (!(self = [super initWithRegion:NULL connection:c windowID:number])) return nil;
    _style = (a->unmanaged ? WS_MAC_POPUP : 0) | (a->translucent ? WS_MAC_ALPHA : 0);
    return [self create:[self flip:a->frame]];
}

- (void)dealloc {
    if (_handle) {
        NSMutableDictionary *all = [self windows]->_byHandle;
        @synchronized(all) {
            [all removeObjectForKey:@(_handle)];
        }
        W(WIN_DESTROY, .window = _handle);
    }
    [_title release];
    [super dealloc];
}

- (void)read {
    W(WIN_INFO, .window = _handle, .p = &_info);
}

- (CGError)style:(int)bits on:(BOOL)on {
    int s = on ? _style | bits : _style & ~bits;
    if (s != _style) {
        _style = s;
        W(WIN_STYLE, .window = _handle, .a = s);
    }
    return kCGErrorSuccess;
}

- (void *)nativeWindow {
    return (void *)_handle;
}

- (CGSSurface *)createSurface {
    WindowsSurface *s = [[WindowsSurface alloc] initWithWindow:self surfaceID:atomic_fetch_add(&_nextSurfaceId, 1)];
    if (s) {
        @synchronized(_surfaces) {
            [_surfaces setObject:s forKey:@([s surfaceId])];
        }
    }
    return [s autorelease];
}

- (CGError)recreateToplevelWithAttributes:(const CGSToplevelAttributes *)a {
    [self style:WS_MAC_POPUP on:a->unmanaged];
    [self style:WS_MAC_ALPHA on:a->translucent];
    return [self setToplevelFrame:a->frame];
}

- (CGError)setToplevelFrame:(CGRect)f {
    W(WIN_FRAME, .window = _handle, .rect = [self flip:f]);
    [self read];
    return kCGErrorSuccess;
}

- (CGRect)toplevelFrame {
    struct win_rect r = _info.frame;
    return CGRectMake(r.x, [[self windows] mainHeight] - r.y - r.h, r.w, r.h);
}

- (CGFloat)toplevelBackingScaleFactor {
    return _info.scale ?: 1;
}

- (CGSize)toplevelDeviceSizeForSize:(CGSize)s {
    double k = _info.scale;
    return CGSizeMake(MAX(1, lround(s.width * k)), MAX(1, lround(s.height * k)));
}

- (CGRect)toplevelDeviceRectForRect:(CGRect)r {
    double k = _info.scale;
    return CGRectMake(lround(r.origin.x * k), lround(r.origin.y * k), MAX(1, lround(r.size.width * k)),
                      MAX(1, lround(r.size.height * k)));
}

- (CGRect)toplevelDeviceRectForFrame:(CGRect)r {
    return [self toplevelDeviceRectForRect:r];
}

- (CGError)moveTo:(const CGPoint *)p {
    struct win_rect r = _info.frame;
    r.x = p->x;
    r.y = p->y;
    W(WIN_FRAME, .window = _handle, .rect = r);
    [self read];
    return kCGErrorSuccess;
}

- (CGError)setRegion:(CGSRegionRef)region {
    CGRect r;
    CGSRegionToRect(region, &r);
    W(WIN_FRAME, .window = _handle, .rect = {r.origin.x, r.origin.y, r.size.width, r.size.height});
    [self read];
    return kCGErrorSuccess;
}

- (CGError)getRect:(CGRect *)out {
    *out = rect(_info.frame);
    return kCGErrorSuccess;
}

- (CGError)setProperty:(CFStringRef)key value:(CFTypeRef)value {
    if (!CFEqual(key, kCGSWindowTitle)) return kCGErrorSuccess;
    NSString *t = [(id)value description] ?: @"";
    NSUInteger n = [t length];
    [_title autorelease];
    _title = [t copy];
    NSMutableData *u = [NSMutableData dataWithLength:n * 2 + 2];
    [t getCharacters:[u mutableBytes] range:NSMakeRange(0, n)];
    W(WIN_TITLE, .window = _handle, .p = [u mutableBytes], .a = n);
    return kCGErrorSuccess;
}

- (CGError)getProperty:(CFStringRef)key value:(CFTypeRef *)value {
    *value = CFEqual(key, kCGSWindowTitle) ? _title : nil;
    return *value ? kCGErrorSuccess : kCGErrorIllegalArgument;
}

- (CGError)orderWindow:(CGSWindowOrderingMode)place relativeTo:(CGSWindow *)other {
    if (place == kCGSOrderOut) {
        W(WIN_SHOW, .window = _handle);
    } else {
        W(WIN_SHOW, .window = _handle, .a = 1);
        if (place != kCGSOrderIn || _menu) {
            W(WIN_ORDER, .window = _handle, .a = other ? ((WindowsWindowCG *)other)->_handle : 0,
              .b = place != kCGSOrderBelow);
        }
    }
    [self read];
    return kCGErrorSuccess;
}

- (CGError)orderToplevelAbove:(CGSWindow *)w {
    W(WIN_ORDER, .window = _handle, .a = w ? ((WindowsWindowCG *)w)->_handle : 0, .b = 1);
    return kCGErrorSuccess;
}

- (CGError)orderToplevelBelow:(CGSWindow *)w {
    W(WIN_ORDER, .window = _handle, .a = w ? ((WindowsWindowCG *)w)->_handle : 0);
    return kCGErrorSuccess;
}

- (CGError)restackToplevelForLevels {
    return kCGErrorSuccess;
}

- (CGError)setToplevelStacksByLevel:(BOOL)stacks {
    return kCGErrorSuccess;
}

- (CGError)setToplevelLevel:(int)level {
    return [self style:WS_MAC_TOPMOST on:level > 0 || _menu];
}

- (CGError)setLevel:(CGWindowLevel)level {
    [super setLevel:level];
    return [self setToplevelLevel:level];
}

- (CGError)setToplevelHoldsInputForMenu:(BOOL)menu {
    _menu = menu;
    return [self style:WS_MAC_MENU | (menu ? WS_MAC_TOPMOST : 0) on:menu];
}

- (CGError)requestToplevelKeyboardFocus {
    W(WIN_ORDER, .window = _handle, .b = 1);
    W(WIN_FOCUS, .window = _handle);
    return kCGErrorSuccess;
}

- (void)cancelToplevelKeyboardFocusRequest {
}

- (BOOL)toplevelHoldsKeyboardFocus {
    [self read];
    return _info.focused;
}

- (CGError)miniaturizeToplevel {
    W(WIN_MINIMIZE, .window = _handle, .a = 1);
    return kCGErrorSuccess;
}

- (CGError)deminiaturizeToplevel {
    W(WIN_MINIMIZE, .window = _handle);
    return kCGErrorSuccess;
}

- (BOOL)toplevelIsMiniaturized {
    return _info.minimized;
}

- (BOOL)toplevelFrameCoversDisplay:(CGRect)f {
    struct win_rect r = [self flip:f];
    for (CGSScreen *s in [[_connection createScreens] autorelease])
        if (CGRectEqualToRect(s.bounds, rect(r))) return YES;
    return NO;
}

- (CGError)setToplevelFullscreen:(BOOL)full force:(BOOL)force {
    if (_wantsFull != full) {
        _wantsFull = full;
        W(WIN_FULLSCREEN, .window = _handle, .a = full);
        [self read];
    }
    return kCGErrorSuccess;
}

- (BOOL)zoomToplevel {
    return W(WIN_ZOOM, .window = _handle) != 0;
}

- (BOOL)toplevelIsZoomed {
    [self read];
    return _info.maximized;
}

- (BOOL)toplevelFullscreenRequested {
    return _wantsFull;
}

- (BOOL)toplevelIsFullscreen {
    return _info.fullscreen;
}

- (CGError)setToplevelAlpha:(CGFloat)a {
    W(WIN_ALPHA, .window = _handle, .rect = {a});
    return kCGErrorSuccess;
}

- (BOOL)toplevelWindowSystemComposites {
    return YES;
}

- (CGError)setToplevelContentsOpaque:(BOOL)opaque {
    return kCGErrorSuccess;
}

- (CGError)setToplevelCornerRadius:(CGFloat)radius {
    [self style:WS_MAC_SMALL_ROUND on:radius > 0 && radius <= 5];
    return [self style:WS_MAC_ROUND on:radius > 5];
}

// Windows gives round windows one
- (CGError)setToplevelHasShadow:(BOOL)shadow {
    return kCGErrorSuccess;
}

- (CGError)setToplevelShapeEmpty:(BOOL)empty {
    return [self setToplevelAlpha:empty ? 0 : 1];
}

- (CGError)setToplevelIgnoresMouseEvents:(BOOL)ignores {
    return [self style:WS_MAC_CLICK_THROUGH on:ignores];
}

- (CGError)setToplevelDecorated:(BOOL)d {
    return kCGErrorSuccess;
}

- (CGError)setToplevelTitlebarKind:(CGSToplevelTitlebarKind)kind {
    _bar = kind;
    return [self style:WS_MAC_TITLED on:kind != kCGSToplevelTitlebarNone];
}

- (CGSToplevelTitlebarKind)toplevelTitlebarKind {
    return _bar;
}

- (CGError)setToplevelClientDecorationLayout:(const CGSToplevelDecorationLayout *)l {
    struct win_rect b[3] = {{0}};
    const CGRect *from[] = {&l->closeButton, &l->miniaturizeButton, &l->zoomButton};
    static const int bits[] = {WS_MAC_CLOSE, WS_MAC_MINIMIZE, 0};
    int s = _style & ~(WS_MAC_CLOSE | WS_MAC_MINIMIZE | WS_MAC_RESIZE);
    if (l) {
        for (int i = 0; i < 3; i++) {
            if (!CGRectIsNull(*from[i])) {
                b[i] =
                    (struct win_rect){from[i]->origin.x, from[i]->origin.y, from[i]->size.width, from[i]->size.height};
                s |= bits[i];
            }
        }
    }
    if (l && l->resizable) s |= WS_MAC_RESIZE;
    if (s != _style) {
        _style = s;
        W(WIN_STYLE, .window = _handle, .a = s);
    }
    W(WIN_BAR, .window = _handle, .rect = {0, 0, 0, l ? l->titleHeight : 0}, .p = b);
    return kCGErrorSuccess;
}

- (CGError)beginToplevelMoveByWindowSystem {
    return W(WIN_DRAG, .window = _handle) ? kCGErrorSuccess : kCGErrorCannotComplete;
}

- (CGError)setToplevelMinimumSize:(CGSize)least maximumSize:(CGSize)most {
    W(WIN_LIMITS, .window = _handle, .rect = {least.width, least.height, most.width, most.height});
    return kCGErrorSuccess;
}

- (CGError)setToplevelIcons:(NSArray *)icons {
    // From small to large
    NSData *best = nil;
    for (NSData *d in icons)
        if ([d length] <= 64 * 64 * 4) best = d;
    if (best) W(WIN_ICON, .window = _handle, .p = (void *)[best bytes], .a = (int64_t)sqrt([best length] / 4));
    return kCGErrorSuccess;
}

- (CGError)setToplevelHints:(const CGSToplevelHints *)h {
    [self style:WS_MAC_TOOL on:h->skipsTaskList];
    W(WIN_OWNER, .window = _handle, .a = h->transientFor ? ((WindowsWindowCG *)h->transientFor)->_handle : 0);
    return kCGErrorSuccess;
}

- (BOOL)presentBackingBytes:(const void *)bytes
                      width:(size_t)w
                     height:(size_t)h
                bytesPerRow:(size_t)row
                     damage:(CGRect)d
                     opaque:(BOOL)opaque
                      owner:(id)owner {
    return W(WIN_PRESENT, .window = _handle, .p = (void *)bytes, .a = w | h << 32, .b = row,
             .rect = {d.origin.x, d.origin.y, d.size.width, d.size.height}) != 0;
}

static void present(const void *bytes, size_t row, CGSize s, void *window) {
    [(WindowsWindowCG *)window presentBackingBytes:bytes
                                             width:s.width
                                            height:s.height
                                       bytesPerRow:row
                                            damage:CGRectMake(0, 0, s.width, s.height)
                                            opaque:NO
                                             owner:nil];
}

- (void)presentRect:(CGRect)r {
    [self withContentsFunction:present context:self];
}

- (void)event:(const struct win_event *)e {
    double old = _info.scale;
    [self read];
    CGSToplevelEvent t = {.rect = CGRectNull, .state = e->code};
    switch (e->kind) {
    case WE_FRAME:
        _CGSPostWindowEvent(kCGSWindowEventBounds, _windowId, rect(e->rect));
        t.kind = kCGSToplevelEventFrameChanged;
        t.rect = [self toplevelFrame];
        t.resized = e->code;
        break;
    case WE_PAINT:
        t.kind = kCGSToplevelEventExposed;
        t.rect = CGRectMake(0, 0, e->rect.w, e->rect.h);
        break;
    case WE_SCALE:
        (void)old;
        t.kind = kCGSToplevelEventBackingScaleChanged;
        t.oldScale = e->dx;
        break;
    case WE_FOCUS:
        _CGSPostWindowEvent(e->code ? kCGSWindowEventActivated : kCGSWindowEventDeactivated, _windowId, rect(e->rect));
        t.kind = e->code ? kCGSToplevelEventFocusGained : kCGSToplevelEventFocusLost;
        break;
    case WE_CLOSE:
        _CGSPostWindowEvent(kCGSWindowEventCloseRequested, _windowId, rect(e->rect));
        t.kind = kCGSToplevelEventCloseRequested;
        break;
    case WE_MINIMIZED: t.kind = e->code ? kCGSToplevelEventMiniaturized : kCGSToplevelEventDeminiaturized; break;
    case WE_FULLSCREEN:
        _wantsFull = e->code;
        t.kind = kCGSToplevelEventFullscreenChanged;
        break;
    case WE_SIZING: t.kind = e->code ? kCGSToplevelEventWillBeginSizing : kCGSToplevelEventDidEndSizing; break;
    case WE_MOVING: t.kind = e->code ? kCGSToplevelEventWillMove : kCGSToplevelEventDidMove; break;
    default: return;
    }
    [self postToplevelEvent:&t];
}

@end
