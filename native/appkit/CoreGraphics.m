// CoreGraphics' connection to the window system and its windows, on Win32 through cider. Darling's CoreGraphics loads this as
// Windows.backend, next to its own X11 and Wayland ones, whose interfaces (CGSConnection, CGSWindow) it follows.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreGraphics/CoreGraphicsPrivate.h>
#import <CoreGraphics/CGSConnection.h>
#import <CoreGraphics/CGSWindow.h>
#import <CoreGraphics/CGSScreen.h>
#import <CoreGraphics/CGSSurface.h>
#include <stdatomic.h>
#import <CoreGraphics/CGSCursorPrivate.h>
#import <CoreGraphics/CGSKeyboardLayout.h>
#import <CoreGraphics/CGSNativeConnection.h>
#import <CoreGraphics/CGSSelection.h>
#import <CoreGraphics/CGWindowPrivate.h>
#include <CarbonCore/UnicodeUtilities.h>
#include "DarlingUnicodeKeyLayout.h"
#include "DarlingUnicodeKeyLayoutCompose.h"
#include "win.h"

@interface WindowsWindowCG : CGSWindow {
@public
    uint64_t _handle;
}
- (void) event: (const struct win_event *) e;
@end

@interface WindowsConnection : CGSConnection <CGSCursorNativeOwner> {
@public
    CGEventSourceRef _source; uint64_t _flags; CGSKeyboardLayout *_layout; uint8_t _keys[32]; double _restX, _restY; CGPoint _last;
    NSMutableDictionary *_byHandle; CFSocketRef _socket; BOOL _resting;
}
- (CGFloat) mainHeight;
@end

static CGRect rect(struct win_rect r) { return CGRectMake(r.x, r.y, r.w, r.h); }

// ---- the clipboard ----
// Text, HTML (formatted text and links) and pictures. The general pasteboard of Darling's CoreFoundation is kept in step with it (_CGSHostClipboardStart).
@interface WindowsClipboard : NSObject <CGSSelectionEndpoint> { id<CGSSelectionSource> _source; int64_t _seen, _own; void (^_changed)(void); }
@property(assign) id<CGSSelectionSource> source;
- (void) check;
@end
@implementation WindowsClipboard
@synthesize source = _source;
static NSString *const text = @"public.utf8-plain-text", *const html = @"public.html", *const png = @"public.png", *const tiff = @"public.tiff";
static NSString *const names = @"NSFilenamesPboardType", *const file = @"public.file-url";
static NSString *escaped(NSString *s) { for (NSArray *p in @[@[@"&", @"&amp;"], @[@"<", @"&lt;"], @[@"\"", @"&quot;"]]) s = [s stringByReplacingOccurrencesOfString: p[0] withString: p[1]]; return s; }
- (NSInteger) changeCount { return W(WIN_CLIPBOARD); }
- (void) bumpChangeCount {}
- (BOOL) ownsSelection { return _own != 0 && _own == W(WIN_CLIPBOARD); }
- (void) acquire {}
- (NSString *) string: (NSString *) type from: (NSArray *) types {     // UTF-8, but Darling's AppKit writes strings of other types than text as UTF-16
    NSData *d = [types containsObject: type] ? [_source selectionDataForType: type] : nil; if (![d length]) return nil;
    return [[[NSString alloc] initWithData: d encoding: memchr([d bytes], 0, [d length]) ? NSUTF16LittleEndianStringEncoding : NSUTF8StringEncoding] autorelease];
}
- (void) setLocalTypes: (NSArray *) types {             // Windows gets everything at once, not when a program asks for it
    NSString *s = [self string: text from: types], *h = [self string: html from: types], *link = [self string: @"public.url" from: types]; NSData *picture = nil; NSMutableData *u = nil;
    for (NSString *t in @[png, tiff]) if (!picture && [types containsObject: t]) picture = [_source selectionDataForType: t];
    if (link && !h && !picture) h = [NSString stringWithFormat: @"<a href=\"%@\">%@</a>", escaped(link), escaped([self string: @"public.url-name" from: types] ?: link)];
    if (s ?: (s = picture ? nil : link)) {
        s = [s stringByReplacingOccurrencesOfString: @"\r\n" withString: @"\n"]; s = [s stringByReplacingOccurrencesOfString: @"\n" withString: @"\r\n"]; u = [NSMutableData dataWithLength: [s length] * 2]; [s getCharacters: [u mutableBytes] range: NSMakeRange(0, [s length])];
    }
    if (![u length] && ![h length] && ![picture length]) return;
    NSData *d = [h dataUsingEncoding: NSUTF8StringEncoding]; struct win_clip all[CLIP_KINDS] = {{[u bytes], [u length]}, {[d bytes], [d length]}, {[picture bytes], [picture length]}};
    W(WIN_COPY, .p = all); _own = _seen = W(WIN_CLIPBOARD);
}
- (void) relinquish { _own = 0; }
- (NSArray *) remoteTypes {
    int64_t has = [self ownsSelection] ? 0 : W(WIN_CLIPBOARD, .a = 1); NSMutableArray *all = [NSMutableArray array];
    if (has >> CLIP_FILES & 1) [all addObject: names];
    if (has >> CLIP_TEXT & 1) [all addObject: text]; if (has >> CLIP_HTML & 1) [all addObject: html]; if (has >> CLIP_PICTURE & 1) [all addObject: png]; return all;
}
- (NSData *) remoteDataForType: (NSString *) type {
    if ([type isEqualToString: names] || [type isEqualToString: file]) {        // files that were copied in Explorer
        int64_t n = W(WIN_PASTE, .b = CLIP_FILES); if (n <= 0) return nil; NSMutableData *d = [NSMutableData dataWithLength: n]; n = MIN(n, W(WIN_PASTE, .b = CLIP_FILES, .p = [d mutableBytes], .a = n)); NSMutableArray *all = [NSMutableArray array];
        for (const char *p = [d bytes], *end = p + n; p < end; p += strnlen(p, end - p) + 1) { NSString *s = [NSString stringWithUTF8String: p]; if (s) [all addObject: s]; } if (![all count]) return nil;
        return type == file || [type isEqualToString: file] ? [[[NSURL fileURLWithPath: all[0]] absoluteString] dataUsingEncoding: NSUTF8StringEncoding] : [NSPropertyListSerialization dataWithPropertyList: all format: NSPropertyListXMLFormat_v1_0 options: 0 error: NULL];
    }
    int kind = [type isEqualToString: text] ? CLIP_TEXT : [type isEqualToString: html] ? CLIP_HTML : [type isEqualToString: png] ? CLIP_PICTURE : -1;
    int64_t n = W(WIN_PASTE, .b = kind); if (n <= 0) return nil; NSMutableData *d = [NSMutableData dataWithLength: n]; [d setLength: MIN(n, W(WIN_PASTE, .b = kind, .p = [d mutableBytes], .a = n))];
    if (kind != CLIP_TEXT) return d;
    return [[[NSString stringWithCharacters: [d bytes] length: [d length] / 2] stringByReplacingOccurrencesOfString: @"\r\n" withString: @"\n"] dataUsingEncoding: NSUTF8StringEncoding];
}
- (void) setHostChangeHandler: (void (^)(void)) h { h = [h copy]; [_changed release]; _changed = h; }
- (void) check { int64_t now = W(WIN_CLIPBOARD); if (now == _seen) return; _seen = now; if (_own) { _own = 0; [_source selectionLost]; } if (_changed) _changed(); }
@end
static WindowsClipboard *clipboard;

// ---- the connection ----
@implementation WindowsConnection
static void readable(CFSocketRef s, CFSocketCallBackType t, CFDataRef a, const void *d, void *self) { [(WindowsConnection *) self processPendingEvents]; }
static void waiting(CFRunLoopObserverRef o, CFRunLoopActivity a, void *self) { [(WindowsConnection *) self processPendingEvents]; }

+ (BOOL) isAvailable { return win_available(); }
+ (int) nativeConnectionKind { return 3; }              // neither X11 (1) nor Wayland (2)

- (instancetype) initWithConnectionID: (CGSConnectionID) number {
    if (!(self = [super initWithConnectionID: number])) return nil;
    int fd = (int) W(WIN_START); _source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState); _byHandle = [NSMutableDictionary new];
    CFSocketContext c = {0, self}; CFSocketRef s = _socket = CFSocketCreateWithNative(NULL, fd, kCFSocketReadCallBack, readable, &c);
    CFRunLoopAddSource(CFRunLoopGetMain(), CFSocketCreateRunLoopSource(NULL, s, 0), kCFRunLoopCommonModes);
    CFRunLoopObserverContext o = {0, self}; CFRunLoopAddObserver(CFRunLoopGetMain(), CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeWaiting, true, 0, waiting, &o), kCFRunLoopCommonModes);
    clipboard = [WindowsClipboard new]; _CGSHostClipboardStart(clipboard); [clipboard check];
    return self;
}
- (void *) nativeDisplay { return self; }

- (NSArray *) buildScreens {
    struct win_screen s[16]; int n = (int) W(WIN_SCREENS, .p = s, .a = 16); NSMutableArray *all = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        CGSScreen *c = [[CGSScreen new] autorelease]; c.displayID = s[i].id ?: i + 1; c.bounds = rect(s[i].frame); c.backingScale = s[i].scale; c.name = [NSString stringWithFormat: @"%S", s[i].name];
        c.modes = @[@{@"Width": @(lround(s[i].frame.w)), @"Height": @(lround(s[i].frame.h)), @"PixelWidth": @(s[i].width), @"PixelHeight": @(s[i].height), @"Depth": @32, @"RefreshRate": @(s[i].hz)}]; c.currentMode = 0;
        [all addObject: c];
    }
    return n ? all : nil;
}
- (CGFloat) mainHeight { NSArray *s = [[self createScreens] autorelease]; return [s count] ? ((CGSScreen *) s[0]).bounds.size.height : 0; }

- (CGPoint) mouseLocation { double p[2] = {0}; W(WIN_POINTER, .p = p); return CGPointMake(p[0], p[1]); }
- (BOOL) isMouseButtonDown: (CGMouseButton) b { double p[2]; return W(WIN_POINTER, .p = p) >> b & 1; }
- (void) refreshHardwareState { W(WIN_KEYS, .p = _keys); }
- (BOOL) isKeyDown: (CGKeyCode) k { return k < 256 && _keys[k / 8] >> k % 8 & 1; }
- (void) addKeysDownToBitmap: (uint8_t *) map { for (int i = 0; i < 32; i++) map[i] |= _keys[i]; }
- (uint64_t) modifierFlags { return _flags; }
- (CGError) warpPointerToPoint: (CGPoint) p { double d[2] = {p.x, p.y}; if (!W(WIN_POINTER, .p = d, .a = 1)) return kCGErrorCannotComplete; _last = p; [self noteMouseWarp]; return kCGErrorSuccess; }

- (BOOL) managesPointer { return YES; }
- (BOOL) cancelsHiddenUntilMouseMoves { return YES; }
- (void) cursorHiddenStateChanged: (BOOL) hidden { [self cursorChanged]; }
- (void) cursorChanged {
    CGSCursor *c = [self cursor]; if (![self cursorIsVisible]) { W(WIN_CURSOR, .a = -1); return; }
    if (![c isImage]) { W(WIN_CURSOR, .a = c ? [c shape] : 0); return; }
    NSArray *screens = [[self createScreens] autorelease]; double scale = [screens count] ? ((CGSScreen *) screens[0]).backingScale : 1; CGSize s = [c pixelSizeForScale: scale];
    W(WIN_CURSOR, .a = -2, .b = (int64_t) s.width | (int64_t) s.height << 32, .p = (void *) [[c pixelsForScale: scale] bytes], .rect = {[c hotSpot].x * scale, [c hotSpot].y * scale});
}
- (void *) createNativeCursor: (CGSCursor *) c scale: (double) s { return NULL; }
- (void) destroyNativeCursor: (void *) c {}

// A keyboard layout as Mac programs read it (UCKeyTranslate), from what Windows says each key types.
static uint32_t key_symbol(void *c, int key, unsigned layer) {
    uint32_t r = (uint32_t) W(WIN_CHARACTER, .a = key, .b = layer), u = r & 0x7fffffff; if (!(r >> 31)) return u ? 0x01000000 | u : 0;
    for (size_t i = 0; i < sizeof DarlingDeadKeys / sizeof *DarlingDeadKeys; i++) if (DarlingDeadKeys[i].spacing == u) return DarlingDeadKeys[i].keysym;
    return 0x01000000 | u;
}
static uint32_t key_character(void *c, uint32_t symbol) { return symbol >> 24 == 1 ? symbol & 0xffffff : 0; }
- (CGSKeyboardLayout *) createKeyboardLayout {
    @synchronized (self) {
        if (!_layout) {
            DarlingKeyLayoutSource s = {NULL, key_symbol, key_character, DarlingComposeCharacters}; uint32_t n = 0; UCKeyboardLayout *l = DarlingCreateUnicodeKeyLayout(&s, &n);
            _layout = [CGSKeyboardLayout new]; if (l) [_layout setLayout: l length: n]; _layout.name = _layout.fullName = @"Windows";
        }
        return [_layout retain];
    }
}

// ---- events ----
// While an edge is pulled the next size is always there already. A step takes long and the run loop serves one timer or port between two, so the page would
// not get its new size before the end: it waits for a few of them in turn. So the loop has some time for itself after each step.
static void rested(CFRunLoopTimerRef t, void *self) { ((WindowsConnection *) self)->_resting = NO; CFSocketEnableCallBacks(((WindowsConnection *) self)->_socket, kCFSocketReadCallBack); [(WindowsConnection *) self processPendingEvents]; }
- (void) processPendingEvents {
    static BOOL inside; if (inside || _resting || ![NSThread isMainThread]) return; inside = YES;
    struct win_event e; while (!_resting && W(WIN_EVENTS, .p = &e, .a = 1)) @autoreleasepool {       // one at a time: handling it may read more
        [self event: &e]; if (e.kind != WE_FRAME || !e.code) continue;
        _resting = YES; CFSocketDisableCallBacks(_socket, kCFSocketReadCallBack); CFRunLoopTimerContext c = {0, self};
        CFRunLoopTimerRef t = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 0.01, 0, 0, 0, rested, &c); CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes); CFRelease(t);
    }
    inside = NO;
    if ([[CGSConnection nativeObserver] respondsToSelector: @selector(nativeConnectionDidProcessEvents)]) [[CGSConnection nativeObserver] nativeConnectionDidProcessEvents];
}
- (WindowsWindowCG *) windowForHandle: (uint64_t) h { @synchronized (_byHandle) { return [[(id) [[_byHandle objectForKey: @(h)] pointerValue] retain] autorelease]; } }
- (void) event: (const struct win_event *) e {
    id<CGSNativeConnectionObserver> observer = [CGSConnection nativeObserver]; WindowsWindowCG *w = [self windowForHandle: e->window];
    _flags = e->flags;
    switch (e->kind) {
    case WE_SCREENS:
        [self displayLayoutChanged]; if ([observer respondsToSelector: @selector(nativeConnectionDisplayLayoutChanged)]) [observer nativeConnectionDisplayLayoutChanged]; break;
    case WE_LAYOUT:
        @synchronized (self) { [_layout release]; _layout = nil; }
        [[NSDistributedNotificationCenter defaultCenter] postNotificationName: @"com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged" object: nil]; break;
    case WE_CLIPBOARD: [clipboard check]; break;
    case WE_NOTE: case WE_OPEN: case WE_LOOK: case WE_DROP: case WE_DRAGGED: if ([observer respondsToSelector: @selector(nativeConnectionEvent:)]) [observer nativeConnectionEvent: (void *) e]; break;
    case WE_INACTIVE: _CGSNativeFocusReport(NO); if ([observer respondsToSelector: @selector(nativeConnectionFocusMovedToAnotherClient)]) [observer nativeConnectionFocusMovedToAnotherClient]; break;
    case WE_MOUSE: case WE_WHEEL: case WE_LEAVE: if (w) [self pointer: e window: w]; break;
    case WE_KEY: case WE_FLAGS: case WE_TEXT: [self key: e window: w]; break;
    default: if (e->kind == WE_FOCUS && e->code) _CGSNativeFocusReport(YES); [w event: e];
    }
}
- (void) pointer: (const struct win_event *) e window: (WindowsWindowCG *) w {
    id observer = [CGSConnection nativeObserver]; CGPoint at = CGPointMake(e->rect.x, e->rect.y); CGEventRef event = NULL; int64_t dx = 0, dy = 0;
    if (e->kind == WE_WHEEL) {
        event = CGEventCreateScrollWheelEvent2(_source, e->code ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 2, (int32_t) lround(e->dy), (int32_t) lround(e->dx), 0); CGEventSetLocation(event, at);
    } else if (e->kind == WE_MOUSE) {
        static const CGEventType moves[] = {kCGEventLeftMouseDragged, kCGEventRightMouseDragged, kCGEventOtherMouseDragged}, down[] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown}, up[] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
        static int clicks[8]; int button = e->code >= 0 ? e->code : e->buttons ? __builtin_ctz(e->buttons) : 0, i = MIN(button, 2);
        event = CGEventCreateMouseEvent(_source, e->code < 0 ? e->buttons ? moves[i] : kCGEventMouseMoved : e->count ? down[i] : up[i], at, button);
        CGEventSetIntegerValueField(event, kCGMouseEventButtonNumber, button);
        if (e->code < 0) {
            _restX += at.x - _last.x; _restY += at.y - _last.y; dx = _restX; dy = _restY; _restX -= dx; _restY -= dy; _last = at;
            [self accumulateMouseDeltaX: dx y: dy]; [self pointerDidMove];
        } else { if (e->count) clicks[button & 7] = e->count; CGEventSetIntegerValueField(event, kCGMouseEventClickState, clicks[button & 7]); _last = at; }
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaX, dx); CGEventSetIntegerValueField(event, kCGMouseEventDeltaY, dy);
        CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, w.windowId); CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, w.windowId);
    }
    if (event) {
        CGEventSetFlags(event, _flags);
        CGEventSetIntegerValueField(event, kCGSEventNativeWindow, w->_handle);
        CGEventSetIntegerValueField(event, kCGSEventNativeLocationX, llround(e->wx * 1024)); CGEventSetIntegerValueField(event, kCGSEventNativeLocationY, llround(e->wy * 1024));
        CGEventSetIntegerValueField(event, kCGSEventPostedLocationX, llround(at.x * 1024)); CGEventSetIntegerValueField(event, kCGSEventPostedLocationY, llround(at.y * 1024));
        if (e->kind == WE_MOUSE && ((e->code < 0 && [self localMouseMotionSuppressed]) || ([observer respondsToSelector: @selector(nativeConnectionWillPostPointerEvent:forXEvent:)] && ![observer nativeConnectionWillPostPointerEvent: event forXEvent: (void *) e])))
            CGEventSetIntegerValueField(event, kCGSEventTapsOnly, 1);
        _CGSEventStreamPost(event); CFRelease(event);
    }
    if ([observer respondsToSelector: @selector(nativeConnectionEvent:)]) [observer nativeConnectionEvent: (void *) e];       // the cursor and the tracking areas
}
- (void) key: (const struct win_event *) e window: (WindowsWindowCG *) w {
    for (int down = e->kind == WE_KEY ? e->count != 0 : 1; down >= 0; down = e->kind == WE_TEXT ? down - 1 : -1) {          // composed text is a key without a code
        CGEventRef event = CGEventCreateKeyboardEvent(_source, e->kind == WE_TEXT ? 0 : e->code, down); if (!event) return;
        uint64_t flags = _flags;
        if (e->kind == WE_FLAGS) CGEventSetType(event, kCGEventFlagsChanged);
        else {
            int n = 0, m = 0; while (n < 16 && e->text[n]) n++; while (m < 4 && e->plain[m]) m++;
            const uint16_t *plain = e->plain; if (e->kind == WE_TEXT) plain = e->text, m = MIN(n, 4);
            flags |= CGEventGetFlags(event) & kCGEventFlagMaskNumericPad; if (plain[0] >> 8 == 0xf7) flags |= kCGEventFlagMaskSecondaryFn; CGEventKeyboardSetUnicodeString(event, n, e->text);
            CGEventSetIntegerValueField(event, kCGKeyboardEventAutorepeat, e->count == 2);
            int64_t packed = 0; for (int i = 0; i < m; i++) packed |= (int64_t) plain[i] << 16 * i;
            CGEventSetIntegerValueField(event, kCGSKeyboardEventUnmodifiedUnicode, packed); CGEventSetIntegerValueField(event, kCGSKeyboardEventUnmodifiedLength, m); CGEventSetIntegerValueField(event, kCGSKeyboardEventUnmodifiedKeyCode, e->kind == WE_TEXT ? 0 : e->code);
        }
        CGEventSetFlags(event, flags); CGEventSetLocation(event, [self mouseLocation]); CGEventSetIntegerValueField(event, kCGSEventNativeWindow, w ? w->_handle : 0);
        _CGSEventStreamPost(event); CFRelease(event);
    }
}

// ---- windows ----
- (CGSWindow *) add: (WindowsWindowCG *) w {
    if (!w) return nil;
    @synchronized (_windows) { [_windows setObject: w forKey: [NSNumber numberWithInt: w.windowId]]; }
    [w release]; return w;
}
- (CGSWindow *) newWindow: (CGSRegionRef) region { return [self add: [[WindowsWindowCG alloc] initWithRegion: region connection: self windowID: [self _allocateWindowID]]]; }
- (CGSWindow *) newToplevelWindowWithAttributes: (const CGSToplevelAttributes *) a {
    return [self add: [[WindowsWindowCG alloc] initToplevel: a connection: self windowID: [self _allocateWindowID]]];
}
- (BOOL) supportsTranslucentToplevels { return YES; }
- (NSArray *) shown {                                   // front to back
    uint64_t h[256]; int n = (int) W(WIN_STACK, .p = h, .a = 256); NSMutableArray *a = [NSMutableArray array];
    for (int i = 0; i < n; i++) { id w = [self windowForHandle: h[i]]; if (w) [a addObject: w]; }
    return a;
}
- (NSArray *) orderedToplevelWindowIDs { NSMutableArray *a = [NSMutableArray array]; for (CGSWindow *w in [self shown]) [a addObject: @(w.windowId)]; return a; }
- (NSArray *) copyWindowDescriptions {                  // only this process' own
    NSMutableArray *a = [NSMutableArray new];
    for (WindowsWindowCG *w in [self shown]) {
        struct win_info i = {{0}}; W(WIN_INFO, .window = w->_handle, .p = &i); NSDictionary *b = [(id) CGRectCreateDictionaryRepresentation(rect(i.frame)) autorelease]; CFTypeRef title = NULL; [w getProperty: kCGSWindowTitle value: &title];
        [a addObject: @{(id) kCGWindowNumber: @(w.windowId), (id) kCGWindowOwnerPID: @(getpid()), (id) kCGWindowLayer: @(w.level), (id) kCGWindowAlpha: @1.0, (id) kCGWindowIsOnscreen: @YES, (id) kCGWindowBounds: b, (id) kCGWindowName: (id) title ?: @"",
            (id) kCGWindowOwnerName: [[NSProcessInfo processInfo] processName], (id) kCGWindowStoreType: @(kCGBackingStoreBuffered), (id) kCGWindowSharingState: @(kCGWindowSharingNone), (id) kCGWindowMemoryUsage: @((long long) (i.frame.w * i.frame.h * i.scale * i.scale * 4))}];
    }
    return a;
}
@end

// A program's own part of a window for OpenGL (CGSAddSurface).
@interface WindowsSurface : CGSSurface { uint64_t _surface; BOOL _visible; }
@end
@implementation WindowsSurface
- (instancetype) initWithWindow: (CGSWindow *) w surfaceID: (CGSSurfaceID) n {
    if (!(self = [super initWithWindow: w surfaceID: n])) return nil;
    _surface = W(WIN_SURFACE, .window = (uint64_t) [w nativeWindow]); return self;
}
- (void) dealloc { W(WIN_SURFACE_FREE, .window = _surface); [super dealloc]; }
- (void *) nativeWindow { return (void *) _surface; }
- (void) update { CGFloat k = [_window toplevelBackingScaleFactor]; W(WIN_SURFACE_SET, .window = _surface, .rect = {_bounds.origin.x * k, _bounds.origin.y * k, _bounds.size.width * k, _bounds.size.height * k}, .a = _visible); }
- (CGError) setVisible: (BOOL) v { _visible = v; if (!CGRectIsNull(_bounds)) [self update]; return kCGErrorSuccess; }
- (CGError) setBounds: (CGRect) r { if (!(r.size.width >= 1 && r.size.height >= 1)) return kCGErrorIllegalArgument; [self _boundsDidChange: r]; [self update]; return kCGErrorSuccess; }
@end

@implementation WindowsWindowCG {
    int _style; struct win_info _info; NSString *_title; CGSToplevelTitlebarKind _bar; CGSize _least, _most; BOOL _hidden, _menu, _wantsFull, _shadow;
}
- (WindowsConnection *) windows { return (WindowsConnection *) _connection; }
- (instancetype) create: (struct win_rect) frame {
    _handle = W(WIN_CREATE, .rect = frame, .a = _style); if (!_handle) { [self release]; return nil; }
    NSMutableDictionary *all = [self windows]->_byHandle; @synchronized (all) { [all setObject: [NSValue valueWithPointer: self] forKey: @(_handle)]; }
    [self read]; return self;
}
- (instancetype) initWithRegion: (CGSRegionRef) region connection: (CGSConnection *) c windowID: (CGSWindowID) number {
    if (!(self = [super initWithRegion: region connection: c windowID: number])) return nil;
    CGRect r = CGRectZero; if (region) CGSRegionToRect(region, &r);
    return [self create: (struct win_rect) {r.origin.x, r.origin.y, MAX(1, r.size.width), MAX(1, r.size.height)}];
}
// AppKit's space has its origin at the bottom left of the main screen, Windows' at the top left.
- (struct win_rect) flip: (CGRect) r { return (struct win_rect) {r.origin.x, [[self windows] mainHeight] - CGRectGetMaxY(r), MAX(1, r.size.width), MAX(1, r.size.height)}; }
- (instancetype) initToplevel: (const CGSToplevelAttributes *) a connection: (CGSConnection *) c windowID: (CGSWindowID) number {
    if (!(self = [super initWithRegion: NULL connection: c windowID: number])) return nil;
    _style = (a->unmanaged ? WS_MAC_POPUP : 0) | (a->translucent ? WS_MAC_ALPHA : 0);
    return [self create: [self flip: a->frame]];
}
- (void) dealloc {
    if (_handle) { NSMutableDictionary *all = [self windows]->_byHandle; @synchronized (all) { [all removeObjectForKey: @(_handle)]; } W(WIN_DESTROY, .window = _handle); }
    [_title release]; [super dealloc];
}
- (void) read { W(WIN_INFO, .window = _handle, .p = &_info); }
- (CGError) style: (int) bits on: (BOOL) on { int s = on ? _style | bits : _style & ~bits; if (s != _style) { _style = s; W(WIN_STYLE, .window = _handle, .a = s); } return kCGErrorSuccess; }
- (void *) nativeWindow { return (void *) _handle; }
- (CGSSurface *) createSurface { WindowsSurface *s = [[WindowsSurface alloc] initWithWindow: self surfaceID: atomic_fetch_add(&_nextSurfaceId, 1)]; if (s) @synchronized (_surfaces) { [_surfaces setObject: s forKey: @([s surfaceId])]; } return [s autorelease]; }

- (CGError) recreateToplevelWithAttributes: (const CGSToplevelAttributes *) a { [self style: WS_MAC_POPUP on: a->unmanaged]; [self style: WS_MAC_ALPHA on: a->translucent]; return [self setToplevelFrame: a->frame]; }
- (CGError) setToplevelFrame: (CGRect) f { W(WIN_FRAME, .window = _handle, .rect = [self flip: f]); [self read]; return kCGErrorSuccess; }
- (CGRect) toplevelFrame { struct win_rect r = _info.frame; return CGRectMake(r.x, [[self windows] mainHeight] - r.y - r.h, r.w, r.h); }
- (CGFloat) toplevelBackingScaleFactor { return _info.scale ?: 1; }
- (CGSize) toplevelDeviceSizeForSize: (CGSize) s { double k = _info.scale; return CGSizeMake(MAX(1, lround(s.width * k)), MAX(1, lround(s.height * k))); }
- (CGRect) toplevelDeviceRectForRect: (CGRect) r { double k = _info.scale; return CGRectMake(lround(r.origin.x * k), lround(r.origin.y * k), MAX(1, lround(r.size.width * k)), MAX(1, lround(r.size.height * k))); }
- (CGRect) toplevelDeviceRectForFrame: (CGRect) r { return [self toplevelDeviceRectForRect: r]; }
- (CGError) moveTo: (const CGPoint *) p { struct win_rect r = _info.frame; r.x = p->x; r.y = p->y; W(WIN_FRAME, .window = _handle, .rect = r); [self read]; return kCGErrorSuccess; }
- (CGError) setRegion: (CGSRegionRef) region { CGRect r; CGSRegionToRect(region, &r); W(WIN_FRAME, .window = _handle, .rect = {r.origin.x, r.origin.y, r.size.width, r.size.height}); [self read]; return kCGErrorSuccess; }
- (CGError) getRect: (CGRect *) out { *out = rect(_info.frame); return kCGErrorSuccess; }
- (CGError) setProperty: (CFStringRef) key value: (CFTypeRef) value {
    if (!CFEqual(key, kCGSWindowTitle)) return kCGErrorSuccess;
    NSString *t = [(id) value description] ?: @""; NSUInteger n = [t length]; [_title autorelease]; _title = [t copy];
    NSMutableData *u = [NSMutableData dataWithLength: n * 2 + 2]; [t getCharacters: [u mutableBytes] range: NSMakeRange(0, n)]; W(WIN_TITLE, .window = _handle, .p = [u mutableBytes], .a = n); return kCGErrorSuccess;
}
- (CGError) getProperty: (CFStringRef) key value: (CFTypeRef *) value { *value = CFEqual(key, kCGSWindowTitle) ? _title : nil; return *value ? kCGErrorSuccess : kCGErrorIllegalArgument; }

- (CGError) orderWindow: (CGSWindowOrderingMode) place relativeTo: (CGSWindow *) other {
    if (place == kCGSOrderOut) W(WIN_SHOW, .window = _handle);
    else {
        W(WIN_SHOW, .window = _handle, .a = 1); if (place != kCGSOrderIn || _menu) W(WIN_ORDER, .window = _handle, .a = other ? ((WindowsWindowCG *) other)->_handle : 0, .b = place != kCGSOrderBelow);
    }
    [self read]; return kCGErrorSuccess;
}
- (CGError) orderToplevelAbove: (CGSWindow *) w { W(WIN_ORDER, .window = _handle, .a = w ? ((WindowsWindowCG *) w)->_handle : 0, .b = 1); return kCGErrorSuccess; }
- (CGError) orderToplevelBelow: (CGSWindow *) w { W(WIN_ORDER, .window = _handle, .a = w ? ((WindowsWindowCG *) w)->_handle : 0); return kCGErrorSuccess; }
- (CGError) restackToplevelForLevels { return kCGErrorSuccess; }
- (CGError) setToplevelStacksByLevel: (BOOL) stacks { return kCGErrorSuccess; }
- (CGError) setToplevelLevel: (int) level { return [self style: WS_MAC_TOPMOST on: level > 0 || _menu]; }
- (CGError) setLevel: (CGWindowLevel) level { [super setLevel: level]; return [self setToplevelLevel: level]; }
- (CGError) setToplevelHoldsInputForMenu: (BOOL) menu { _menu = menu; return [self style: WS_MAC_MENU | (menu ? WS_MAC_TOPMOST : 0) on: menu]; }
- (CGError) requestToplevelKeyboardFocus { W(WIN_ORDER, .window = _handle, .b = 1); W(WIN_FOCUS, .window = _handle); return kCGErrorSuccess; }
- (void) cancelToplevelKeyboardFocusRequest {}
- (BOOL) toplevelHoldsKeyboardFocus { [self read]; return _info.focused; }
- (CGError) miniaturizeToplevel { W(WIN_MINIMIZE, .window = _handle, .a = 1); return kCGErrorSuccess; }
- (CGError) deminiaturizeToplevel { W(WIN_MINIMIZE, .window = _handle); return kCGErrorSuccess; }
- (BOOL) toplevelIsMiniaturized { return _info.minimized; }
- (BOOL) toplevelFrameCoversDisplay: (CGRect) f { struct win_rect r = [self flip: f]; for (CGSScreen *s in [[_connection createScreens] autorelease]) if (CGRectEqualToRect(s.bounds, rect(r))) return YES; return NO; }
- (CGError) setToplevelFullscreen: (BOOL) full force: (BOOL) force { if (_wantsFull != full) { _wantsFull = full; W(WIN_FULLSCREEN, .window = _handle, .a = full); [self read]; } return kCGErrorSuccess; }
- (BOOL) zoomToplevel { return W(WIN_ZOOM, .window = _handle) != 0; }
- (BOOL) toplevelIsZoomed { [self read]; return _info.maximized; }
- (BOOL) toplevelFullscreenRequested { return _wantsFull; }
- (BOOL) toplevelIsFullscreen { return _info.fullscreen; }

- (CGError) setToplevelAlpha: (CGFloat) a { W(WIN_ALPHA, .window = _handle, .rect = {a}); return kCGErrorSuccess; }
- (BOOL) toplevelWindowSystemComposites { return YES; }
- (CGError) setToplevelContentsOpaque: (BOOL) opaque { return kCGErrorSuccess; }
- (CGError) setToplevelCornerRadius: (CGFloat) radius { [self style: WS_MAC_SMALL_ROUND on: radius > 0 && radius <= 5]; return [self style: WS_MAC_ROUND on: radius > 5]; }
- (CGError) setToplevelHasShadow: (BOOL) shadow { return kCGErrorSuccess; }     // Windows gives round windows one
- (CGError) setToplevelShapeEmpty: (BOOL) empty { return [self setToplevelAlpha: empty ? 0 : 1]; }
- (CGError) setToplevelIgnoresMouseEvents: (BOOL) ignores { return [self style: WS_MAC_CLICK_THROUGH on: ignores]; }
- (CGError) setToplevelDecorated: (BOOL) d { return kCGErrorSuccess; }
- (CGError) setToplevelTitlebarKind: (CGSToplevelTitlebarKind) kind { _bar = kind; return [self style: WS_MAC_TITLED on: kind != kCGSToplevelTitlebarNone]; }
- (CGSToplevelTitlebarKind) toplevelTitlebarKind { return _bar; }
- (CGError) setToplevelClientDecorationLayout: (const CGSToplevelDecorationLayout *) l {
    struct win_rect b[3] = {{0}}; const CGRect *from[] = {&l->closeButton, &l->miniaturizeButton, &l->zoomButton}; static const int bits[] = {WS_MAC_CLOSE, WS_MAC_MINIMIZE, 0}; int s = _style & ~(WS_MAC_CLOSE | WS_MAC_MINIMIZE | WS_MAC_RESIZE);
    if (l) for (int i = 0; i < 3; i++) if (!CGRectIsNull(*from[i])) { b[i] = (struct win_rect) {from[i]->origin.x, from[i]->origin.y, from[i]->size.width, from[i]->size.height}; s |= bits[i]; }
    if (l && l->resizable) s |= WS_MAC_RESIZE;
    if (s != _style) { _style = s; W(WIN_STYLE, .window = _handle, .a = s); }
    W(WIN_BAR, .window = _handle, .rect = {0, 0, 0, l ? l->titleHeight : 0}, .p = b); return kCGErrorSuccess;
}
- (CGError) beginToplevelMoveByWindowSystem { return W(WIN_DRAG, .window = _handle) ? kCGErrorSuccess : kCGErrorCannotComplete; }
- (CGError) setToplevelMinimumSize: (CGSize) least maximumSize: (CGSize) most { W(WIN_LIMITS, .window = _handle, .rect = {least.width, least.height, most.width, most.height}); return kCGErrorSuccess; }
- (CGError) setToplevelIcons: (NSArray *) icons {
    NSData *best = nil; for (NSData *d in icons) if ([d length] <= 64 * 64 * 4) best = d;      // from small to large
    if (best) W(WIN_ICON, .window = _handle, .p = (void *) [best bytes], .a = (int64_t) sqrt([best length] / 4)); return kCGErrorSuccess;
}
- (CGError) setToplevelHints: (const CGSToplevelHints *) h {
    [self style: WS_MAC_TOOL on: h->skipsTaskList]; W(WIN_OWNER, .window = _handle, .a = h->transientFor ? ((WindowsWindowCG *) h->transientFor)->_handle : 0); return kCGErrorSuccess;
}

- (BOOL) presentBackingBytes: (const void *) bytes width: (size_t) w height: (size_t) h bytesPerRow: (size_t) row damage: (CGRect) d opaque: (BOOL) opaque owner: (id) owner {
    return W(WIN_PRESENT, .window = _handle, .p = (void *) bytes, .a = w | h << 32, .b = row, .rect = {d.origin.x, d.origin.y, d.size.width, d.size.height}) != 0;
}
static void present(const void *bytes, size_t row, CGSize s, void *window) { [(WindowsWindowCG *) window presentBackingBytes: bytes width: s.width height: s.height bytesPerRow: row damage: CGRectMake(0, 0, s.width, s.height) opaque: NO owner: nil]; }
- (void) presentRect: (CGRect) r { [self withContentsFunction: present context: self]; }

- (void) event: (const struct win_event *) e {
    double old = _info.scale; [self read]; CGSToplevelEvent t = {.rect = CGRectNull, .state = e->code};
    switch (e->kind) {
    case WE_FRAME: _CGSPostWindowEvent(kCGSWindowEventBounds, _windowId, rect(e->rect)); t.kind = kCGSToplevelEventFrameChanged; t.rect = [self toplevelFrame]; t.resized = e->code; break;
    case WE_PAINT: t.kind = kCGSToplevelEventExposed; t.rect = CGRectMake(0, 0, e->rect.w, e->rect.h); break;
    case WE_SCALE: (void) old; t.kind = kCGSToplevelEventBackingScaleChanged; t.oldScale = e->dx; break;
    case WE_FOCUS: _CGSPostWindowEvent(e->code ? kCGSWindowEventActivated : kCGSWindowEventDeactivated, _windowId, rect(e->rect)); t.kind = e->code ? kCGSToplevelEventFocusGained : kCGSToplevelEventFocusLost; break;
    case WE_CLOSE: _CGSPostWindowEvent(kCGSWindowEventCloseRequested, _windowId, rect(e->rect)); t.kind = kCGSToplevelEventCloseRequested; break;
    case WE_MINIMIZED: t.kind = e->code ? kCGSToplevelEventMiniaturized : kCGSToplevelEventDeminiaturized; break;
    case WE_FULLSCREEN: _wantsFull = e->code; t.kind = kCGSToplevelEventFullscreenChanged; break;
    case WE_SIZING: t.kind = e->code ? kCGSToplevelEventWillBeginSizing : kCGSToplevelEventDidEndSizing; break;
    case WE_MOVING: t.kind = e->code ? kCGSToplevelEventWillMove : kCGSToplevelEventDidMove; break;
    default: return;
    }
    [self postToplevelEvent: &t];
}
@end
