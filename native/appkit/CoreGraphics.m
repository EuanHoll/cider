// CoreGraphics' connection to the window system and its windows, on Win32 through cider. Darling's CoreGraphics loads
// this as Windows.backend, next to its own X11 and Wayland ones, whose interfaces (CGSConnection, CGSWindow) it
// follows.
#import "CoreGraphicsBackend.h"

CGRect rect(struct win_rect r) { return CGRectMake(r.x, r.y, r.w, r.h); }

static WindowsClipboard *clipboard;

// ---- the connection ----
@implementation WindowsConnection

static void readable(CFSocketRef s, CFSocketCallBackType t, CFDataRef a, const void *d, void *self) {
    [(WindowsConnection *)self processPendingEvents];
}

static void waiting(CFRunLoopObserverRef o, CFRunLoopActivity a, void *self) {
    [(WindowsConnection *)self processPendingEvents];
}

+ (BOOL)isAvailable {
    return win_available();
}

// Neither X11 (1) nor Wayland (2)
+ (int)nativeConnectionKind {
    return 3;
}

- (instancetype)initWithConnectionID:(CGSConnectionID)number {
    if (!(self = [super initWithConnectionID:number])) return nil;
    int fd = (int)W(WIN_START);
    _source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    _byHandle = [NSMutableDictionary new];
    CFSocketContext c = {0, self};
    CFSocketRef s = _socket = CFSocketCreateWithNative(NULL, fd, kCFSocketReadCallBack, readable, &c);
    CFRunLoopAddSource(CFRunLoopGetMain(), CFSocketCreateRunLoopSource(NULL, s, 0), kCFRunLoopCommonModes);
    CFRunLoopObserverContext o = {0, self};
    CFRunLoopAddObserver(CFRunLoopGetMain(),
                         CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeWaiting, true, 0, waiting, &o),
                         kCFRunLoopCommonModes);
    clipboard = [WindowsClipboard new];
    _CGSHostClipboardStart(clipboard);
    [clipboard check];
    return self;
}

- (void *)nativeDisplay {
    return self;
}

- (NSArray *)buildScreens {
    struct win_screen s[16];
    int n = (int)W(WIN_SCREENS, .p = s, .a = 16);
    NSMutableArray *all = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        CGSScreen *c = [[CGSScreen new] autorelease];
        c.displayID = s[i].id ?: i + 1;
        c.bounds = rect(s[i].frame);
        c.backingScale = s[i].scale;
        c.name = [NSString stringWithFormat:@"%S", s[i].name];
        c.modes = @[ @{
            @"Width" : @(lround(s[i].frame.w)),
            @"Height" : @(lround(s[i].frame.h)),
            @"PixelWidth" : @(s[i].width),
            @"PixelHeight" : @(s[i].height),
            @"Depth" : @32,
            @"RefreshRate" : @(s[i].hz)
        } ];
        c.currentMode = 0;
        [all addObject:c];
    }
    return n ? all : nil;
}

- (CGFloat)mainHeight {
    NSArray *s = [[self createScreens] autorelease];
    return [s count] ? ((CGSScreen *)s[0]).bounds.size.height : 0;
}

- (CGPoint)mouseLocation {
    double p[2] = {0};
    W(WIN_POINTER, .p = p);
    return CGPointMake(p[0], p[1]);
}

- (BOOL)isMouseButtonDown:(CGMouseButton)b {
    double p[2];
    return W(WIN_POINTER, .p = p) >> b & 1;
}

- (void)refreshHardwareState {
    W(WIN_KEYS, .p = _keys);
}

- (BOOL)isKeyDown:(CGKeyCode)k {
    return k < 256 && _keys[k / 8] >> k % 8 & 1;
}

- (void)addKeysDownToBitmap:(uint8_t *)map {
    for (int i = 0; i < 32; i++)
        map[i] |= _keys[i];
}

- (uint64_t)modifierFlags {
    return _flags;
}

- (CGError)warpPointerToPoint:(CGPoint)p {
    double d[2] = {p.x, p.y};
    if (!W(WIN_POINTER, .p = d, .a = 1)) return kCGErrorCannotComplete;
    _last = p;
    [self noteMouseWarp];
    return kCGErrorSuccess;
}

- (BOOL)managesPointer {
    return YES;
}

- (BOOL)cancelsHiddenUntilMouseMoves {
    return YES;
}

- (void)cursorHiddenStateChanged:(BOOL)hidden {
    [self cursorChanged];
}

- (void)cursorChanged {
    CGSCursor *c = [self cursor];
    if (![self cursorIsVisible]) {
        W(WIN_CURSOR, .a = -1);
        return;
    }
    if (![c isImage]) {
        W(WIN_CURSOR, .a = c ? [c shape] : 0);
        return;
    }
    NSArray *screens = [[self createScreens] autorelease];
    double scale = [screens count] ? ((CGSScreen *)screens[0]).backingScale : 1;
    CGSize s = [c pixelSizeForScale:scale];
    W(WIN_CURSOR, .a = -2, .b = (int64_t)s.width | (int64_t)s.height << 32,
      .p = (void *)[[c pixelsForScale:scale] bytes], .rect = {[c hotSpot].x * scale, [c hotSpot].y * scale});
}

- (void *)createNativeCursor:(CGSCursor *)c scale:(double)s {
    return NULL;
}

- (void)destroyNativeCursor:(void *)c {
}

// A keyboard layout as Mac programs read it (UCKeyTranslate), from what Windows says each key types.
static uint32_t key_symbol(void *c, int key, unsigned layer) {
    uint32_t r = (uint32_t)W(WIN_CHARACTER, .a = key, .b = layer), u = r & 0x7fffffff;
    if (!(r >> 31)) return u ? 0x01000000 | u : 0;
    for (size_t i = 0; i < sizeof DarlingDeadKeys / sizeof *DarlingDeadKeys; i++)
        if (DarlingDeadKeys[i].spacing == u) return DarlingDeadKeys[i].keysym;
    return 0x01000000 | u;
}

static uint32_t key_character(void *c, uint32_t symbol) { return symbol >> 24 == 1 ? symbol & 0xffffff : 0; }

- (CGSKeyboardLayout *)createKeyboardLayout {
    @synchronized(self) {
        if (!_layout) {
            DarlingKeyLayoutSource s = {NULL, key_symbol, key_character, DarlingComposeCharacters};
            uint32_t n = 0;
            UCKeyboardLayout *l = DarlingCreateUnicodeKeyLayout(&s, &n);
            _layout = [CGSKeyboardLayout new];
            if (l) [_layout setLayout:l length:n];
            _layout.name = _layout.fullName = @"Windows";
        }
        return [_layout retain];
    }
}

// ---- events ----
// While an edge is pulled the next size is always there already. A step takes long and the run loop serves one timer
// or port between two, so the page would not get its new size before the end: it waits for a few of them in turn. So
// the loop has some time for itself after each step: until it has nothing to do, 10 ms at most.
static void idle(CFRunLoopObserverRef o, CFRunLoopActivity a, void *timer) {
    CFRunLoopTimerSetNextFireDate((CFRunLoopTimerRef)timer, CFAbsoluteTimeGetCurrent());
}

static void rested(CFRunLoopTimerRef t, void *self) {
    ((WindowsConnection *)self)->_resting = NO;
    CFSocketEnableCallBacks(((WindowsConnection *)self)->_socket, kCFSocketReadCallBack);
    [(WindowsConnection *)self processPendingEvents];
}

- (void)processPendingEvents {
    static BOOL inside;
    if (inside || _resting || ![NSThread isMainThread]) return;
    inside = YES;
    // One at a time: handling it may read more
    struct win_event e;
    while (!_resting && W(WIN_EVENTS, .p = &e, .a = 1)) {
        @autoreleasepool {
            [self event:&e];
            if (e.kind != WE_FRAME || !e.code) continue;
            _resting = YES;
            CFSocketDisableCallBacks(_socket, kCFSocketReadCallBack);
            CFRunLoopTimerContext c = {0, self};
            CFRunLoopTimerRef t = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 0.01, 0, 0, 0, rested, &c);
            CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
            CFRunLoopObserverContext k = {0, t, CFRetain, CFRelease};
            CFRunLoopObserverRef o = CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeWaiting, false, 0, idle, &k);
            CFRunLoopAddObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
            CFRelease(o);
            CFRelease(t);
        }
    }
    inside = NO;
    if ([[CGSConnection nativeObserver] respondsToSelector:@selector(nativeConnectionDidProcessEvents)])
        [[CGSConnection nativeObserver] nativeConnectionDidProcessEvents];
}

- (WindowsWindowCG *)windowForHandle:(uint64_t)h {
    @synchronized(_byHandle) {
        return [[(id)[[_byHandle objectForKey:@(h)] pointerValue] retain] autorelease];
    }
}

- (void)event:(const struct win_event *)e {
    id<CGSNativeConnectionObserver> observer = [CGSConnection nativeObserver];
    WindowsWindowCG *w = [self windowForHandle:e->window];
    _flags = e->flags;
    switch (e->kind) {
    case WE_SCREENS:
        [self displayLayoutChanged];
        if ([observer respondsToSelector:@selector(nativeConnectionDisplayLayoutChanged)])
            [observer nativeConnectionDisplayLayoutChanged];
        break;
    case WE_LAYOUT:
        @synchronized(self) {
            [_layout release];
            _layout = nil;
        }
        [[NSDistributedNotificationCenter defaultCenter]
            postNotificationName:@"com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"
                          object:nil];
        break;
    case WE_CLIPBOARD: [clipboard check]; break;
    case WE_NOTE:
    case WE_OPEN:
    case WE_LOOK:
    case WE_DROP:
    case WE_DRAGGED:
        if ([observer respondsToSelector:@selector(nativeConnectionEvent:)]) [observer nativeConnectionEvent:(void *)e];
        break;
    case WE_INACTIVE:
        _CGSNativeFocusReport(NO);
        if ([observer respondsToSelector:@selector(nativeConnectionFocusMovedToAnotherClient)])
            [observer nativeConnectionFocusMovedToAnotherClient];
        break;
    case WE_MOUSE:
    case WE_WHEEL:
    case WE_LEAVE:
        if (w) [self pointer:e window:w];
        break;
    case WE_KEY:
    case WE_FLAGS:
    case WE_TEXT: [self key:e window:w]; break;
    default:
        if (e->kind == WE_FOCUS && e->code) _CGSNativeFocusReport(YES);
        [w event:e];
    }
}

- (void)pointer:(const struct win_event *)e window:(WindowsWindowCG *)w {
    id observer = [CGSConnection nativeObserver];
    CGPoint at = CGPointMake(e->rect.x, e->rect.y);
    CGEventRef event = NULL;
    int64_t dx = 0, dy = 0;
    if (e->kind == WE_WHEEL) {
        event = CGEventCreateScrollWheelEvent2(_source, e->code ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 2,
                                               (int32_t)lround(e->dy), (int32_t)lround(e->dx), 0);
        CGEventSetLocation(event, at);
    } else if (e->kind == WE_MOUSE) {
        static const CGEventType moves[] = {kCGEventLeftMouseDragged, kCGEventRightMouseDragged,
                                            kCGEventOtherMouseDragged},
                                 down[] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown},
                                 up[] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
        static int clicks[8];
        int button = e->code >= 0 ? e->code : e->buttons ? __builtin_ctz(e->buttons) : 0, i = MIN(button, 2);
        event = CGEventCreateMouseEvent(_source,
                                        e->code < 0 ? e->buttons ? moves[i] : kCGEventMouseMoved
                                        : e->count  ? down[i]
                                                    : up[i],
                                        at, button);
        CGEventSetIntegerValueField(event, kCGMouseEventButtonNumber, button);
        if (e->code < 0) {
            _restX += at.x - _last.x;
            _restY += at.y - _last.y;
            dx = _restX;
            dy = _restY;
            _restX -= dx;
            _restY -= dy;
            _last = at;
            [self accumulateMouseDeltaX:dx y:dy];
            [self pointerDidMove];
        } else {
            if (e->count) clicks[button & 7] = e->count;
            CGEventSetIntegerValueField(event, kCGMouseEventClickState, clicks[button & 7]);
            _last = at;
        }
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaX, dx);
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaY, dy);
        CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, w.windowId);
        CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, w.windowId);
    }
    if (event) {
        CGEventSetFlags(event, _flags);
        CGEventSetIntegerValueField(event, kCGSEventNativeWindow, w->_handle);
        CGEventSetIntegerValueField(event, kCGSEventNativeLocationX, llround(e->wx * 1024));
        CGEventSetIntegerValueField(event, kCGSEventNativeLocationY, llround(e->wy * 1024));
        CGEventSetIntegerValueField(event, kCGSEventPostedLocationX, llround(at.x * 1024));
        CGEventSetIntegerValueField(event, kCGSEventPostedLocationY, llround(at.y * 1024));
        if (e->kind == WE_MOUSE && ((e->code < 0 && [self localMouseMotionSuppressed]) ||
                                    ([observer respondsToSelector:@selector(nativeConnectionWillPostPointerEvent:
                                                                                                       forXEvent:)] &&
                                     ![observer nativeConnectionWillPostPointerEvent:event forXEvent:(void *)e])))
            CGEventSetIntegerValueField(event, kCGSEventTapsOnly, 1);
        _CGSEventStreamPost(event);
        CFRelease(event);
    }
    // The cursor and the tracking areas
    if ([observer respondsToSelector:@selector(nativeConnectionEvent:)]) [observer nativeConnectionEvent:(void *)e];
}

- (void)key:(const struct win_event *)e window:(WindowsWindowCG *)w {
    // Composed text is a key without a code
    for (int down = e->kind == WE_KEY ? e->count != 0 : 1; down >= 0; down = e->kind == WE_TEXT ? down - 1 : -1) {
        CGEventRef event = CGEventCreateKeyboardEvent(_source, e->kind == WE_TEXT ? 0 : e->code, down);
        if (!event) return;
        uint64_t flags = _flags;
        if (e->kind == WE_FLAGS) {
            CGEventSetType(event, kCGEventFlagsChanged);
        } else {
            int n = 0, m = 0;
            while (n < 16 && e->text[n])
                n++;
            while (m < 4 && e->plain[m])
                m++;
            const uint16_t *plain = e->plain;
            if (e->kind == WE_TEXT) {
                plain = e->text;
                m = MIN(n, 4);
            }
            flags |= CGEventGetFlags(event) & kCGEventFlagMaskNumericPad;
            if (plain[0] >> 8 == 0xf7) flags |= kCGEventFlagMaskSecondaryFn;
            CGEventKeyboardSetUnicodeString(event, n, e->text);
            CGEventSetIntegerValueField(event, kCGKeyboardEventAutorepeat, e->count == 2);
            int64_t packed = 0;
            for (int i = 0; i < m; i++)
                packed |= (int64_t)plain[i] << 16 * i;
            CGEventSetIntegerValueField(event, kCGSKeyboardEventUnmodifiedUnicode, packed);
            CGEventSetIntegerValueField(event, kCGSKeyboardEventUnmodifiedLength, m);
            CGEventSetIntegerValueField(event, kCGSKeyboardEventUnmodifiedKeyCode, e->kind == WE_TEXT ? 0 : e->code);
        }
        CGEventSetFlags(event, flags);
        CGEventSetLocation(event, [self mouseLocation]);
        CGEventSetIntegerValueField(event, kCGSEventNativeWindow, w ? w->_handle : 0);
        _CGSEventStreamPost(event);
        CFRelease(event);
    }
}

// ---- windows ----
- (CGSWindow *)add:(WindowsWindowCG *)w {
    if (!w) return nil;
    @synchronized(_windows) {
        [_windows setObject:w forKey:[NSNumber numberWithInt:w.windowId]];
    }
    [w release];
    return w;
}

- (CGSWindow *)newWindow:(CGSRegionRef)region {
    return [self add:[[WindowsWindowCG alloc] initWithRegion:region connection:self windowID:[self _allocateWindowID]]];
}

- (CGSWindow *)newToplevelWindowWithAttributes:(const CGSToplevelAttributes *)a {
    return [self add:[[WindowsWindowCG alloc] initToplevel:a connection:self windowID:[self _allocateWindowID]]];
}

- (BOOL)supportsTranslucentToplevels {
    return YES;
}

// Front to back
- (NSArray *)shown {
    uint64_t h[256];
    int n = (int)W(WIN_STACK, .p = h, .a = 256);
    NSMutableArray *a = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        id w = [self windowForHandle:h[i]];
        if (w) [a addObject:w];
    }
    return a;
}

- (NSArray *)orderedToplevelWindowIDs {
    NSMutableArray *a = [NSMutableArray array];
    for (CGSWindow *w in [self shown])
        [a addObject:@(w.windowId)];
    return a;
}

// Only this process' own
- (NSArray *)copyWindowDescriptions {
    NSMutableArray *a = [NSMutableArray new];
    for (WindowsWindowCG *w in [self shown]) {
        struct win_info i = {{0}};
        W(WIN_INFO, .window = w->_handle, .p = &i);
        NSDictionary *b = [(id)CGRectCreateDictionaryRepresentation(rect(i.frame)) autorelease];
        CFTypeRef title = NULL;
        [w getProperty:kCGSWindowTitle value:&title];
        [a addObject:@{
            (id)kCGWindowNumber : @(w.windowId),
            (id)kCGWindowOwnerPID : @(getpid()),
            (id)kCGWindowLayer : @(w.level),
            (id)kCGWindowAlpha : @1.0,
            (id)kCGWindowIsOnscreen : @YES,
            (id)kCGWindowBounds : b,
            (id)kCGWindowName : (id)title ?: @"",
            (id)kCGWindowOwnerName : [[NSProcessInfo processInfo] processName],
            (id)kCGWindowStoreType : @(kCGBackingStoreBuffered),
            (id)kCGWindowSharingState : @(kCGWindowSharingNone),
            (id)kCGWindowMemoryUsage : @((long long)(i.frame.w * i.frame.h * i.scale * i.scale * 4))
        }];
    }
    return a;
}

@end
