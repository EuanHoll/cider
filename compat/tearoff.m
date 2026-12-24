// Pulling a tab out of the tab bar. Safari shows the pulled tab in a window of AppKit's class NSTearOffTabWindow,
// which Darling lacks: there was no picture of the tab under the pointer, and letting go of it outside the bar put it
// back.
#import "sow.h"

@interface SOWTearOffWindow : NSPanel {
    BOOL _canDetachTab, _follows;
    NSPoint _offset;
}
@property BOOL canDetachTab;
- (void)follow;
@end

@implementation SOWTearOffWindow
@synthesize canDetachTab = _canDetachTab;

- (id)initWithContentRect:(NSRect)r tornFromWindow:(NSWindow *)w {
    if ((self = [super initWithContentRect:r
                                 styleMask:NSWindowStyleMaskBorderless
                                   backing:NSBackingStoreBuffered
                                     defer:NO])) {
        self.opaque = NO;
        self.backgroundColor = NSColor.clearColor;
        self.hasShadow = NO;
        self.ignoresMouseEvents = YES;
        self.level = NSPopUpMenuWindowLevel;
        self.releasedWhenClosed = NO;
        self.hidesOnDeactivate = NO;
    }
    return self;
}

- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (BOOL)canBecomeMainWindow {
    return NO;
}

- (void)_setWindowTag {
}

- (void)setTabDelegate:(id)d {
}

- (BOOL)shouldDisableTabBarDropTargets {
    return NO;
}

// From here on the Mac's window server moves it
- (void)beginServerSideWindowDragUsingOffset:(NSPoint)o {
    _offset = o;
    _follows = YES;
    [self follow];
}

- (void)follow {
    NSPoint p = NSEvent.mouseLocation;
    if (_follows) [self setFrameOrigin:NSMakePoint(p.x - _offset.x, p.y - _offset.y)];
}

@end

static id allocate(Class self, SEL s, NSZone *z) { return [SOWTearOffWindow allocWithZone:z]; }

// What is under the pointer: the pulled tab itself does not count.
static void under(id self, SEL s, NSWindow **window, int *level, NSView **view) {
    NSPoint p = NSEvent.mouseLocation;
    if (window) *window = nil;
    if (level) *level = 0;
    if (view) *view = nil;
    for (NSWindow *w in NSApp.orderedWindows) {
        if (w.visible && !w.ignoresMouseEvents && !w.miniaturized && NSPointInRect(p, w.frame)) {
            if (window) *window = w;
            if (level) *level = (int)w.level;
            if (view) *view = [w.contentView.superview hitTest:[w convertRectFromScreen:(NSRect){p, {0, 0}}].origin];
            return;
        }
    }
}

@interface NSObject (SOWMorphing)
- (NSWindow *)dragWindow;
@end
static void (*old_dragged)(id, SEL);

static void dragged(id self, SEL s) {
    [(SOWTearOffWindow *)[self dragWindow] follow];
    old_dragged(self, s);
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("_TearOffTabWindow");
    if (!c || getenv("SOW_SERVICE")) return;
    class_addMethod(object_getClass((id)c), @selector(allocWithZone:), (IMP)allocate, "@@:^{_NSZone=}");
    Method m = class_getInstanceMethod(objc_getClass("MorphingDragImageController"),
                                       sel_registerName("_findWindowUnderMouse:level:viewUnderMouse:"));
    if (m) method_setImplementation(m, (IMP)under);
    m = class_getInstanceMethod(objc_getClass("MorphingDragImageController"), sel_registerName("_handleMouseDragged"));
    if (m) old_dragged = (void *)method_setImplementation(m, (IMP)dragged);
}
