// Picture in picture: a film in a small window of its own, above all others. On a Mac that window belongs to a
// private part of the system (PIP.framework), which Darling has only by name; without its class WebKit does not offer
// it. How WebKit uses the class is in its VideoPresentationInterfaceMac.mm. The window: moved with the mouse anywhere
// on it, sized at its edges with the film's proportions kept, and while the pointer is on it a cross (stop), an arrow
// (back into the page) and play or pause.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>

@class PIPViewController;

@interface NSObject (SOWPIPDelegate)
- (BOOL)pipShouldClose:(PIPViewController *)p;
- (void)pipDidClose:(PIPViewController *)p;
- (void)pipActionPlay:(PIPViewController *)p;
- (void)pipActionPause:(PIPViewController *)p;
- (void)pipActionStop:(PIPViewController *)p;
@end

@interface SOWPIPPanel : NSPanel
@end

@implementation SOWPIPPanel

- (CGFloat)_shapedCornerRadius {
    return 10;
}

- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (BOOL)canBecomeMainWindow {
    return NO;
}

@end

enum { CloseMark, BackMark, PlayMark, None };

@interface SOWPIPControls : NSView {
@public
    PIPViewController *pip;
    BOOL over;
    int pressed;
}
@end

@interface PIPViewController : NSViewController {
    id _delegate;
    NSWindow *_replacementWindow;
    SOWPIPPanel *_panel;
    NSViewController *_shown;
    SOWPIPControls *_controls;
    NSRect _replacementRect;
    bool _playing, _userCanResize;
    NSSize _aspectRatio;
}
@property (nonatomic, assign) id delegate;
@property (nonatomic, assign) NSWindow *replacementWindow;
@property (nonatomic) NSRect replacementRect;
@property (nonatomic) bool playing, userCanResize;
@property (nonatomic) NSSize aspectRatio;
- (void)pressed:(int)mark;
@end

// What WebKit tells about the film. Only whether it runs matters here; every other setting is taken and dropped.
@interface PIPMutablePlaybackState : NSObject {
@public
    NSInteger status;
}
@end

@implementation PIPMutablePlaybackState

- (void)setPlaybackRate:(double)r elapsedTime:(double)t timeControlStatus:(NSInteger)s {
    status = s;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    NSMethodSignature *m = [super methodSignatureForSelector:s];
    if (m) return m;
    NSUInteger n = [[NSStringFromSelector(s) componentsSeparatedByString:@":"] count] - 1;
    return [NSMethodSignature signatureWithObjCTypes:[[@"v@:" stringByPaddingToLength:3 + n
                                                                           withString:@"q"
                                                                      startingAtIndex:0] UTF8String]];
}

- (void)forwardInvocation:(NSInvocation *)i {
    if (getenv("SOW_LOG")) fprintf(stderr, "[pip] %s\n", sel_getName(i.selector));
}

@end

@implementation SOWPIPControls

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)e {
    return YES;
}

- (NSRect)place:(int)mark {
    NSRect b = self.bounds;
    if (mark == CloseMark) return NSMakeRect(10, NSMaxY(b) - 34, 24, 24);
    if (mark == BackMark) return NSMakeRect(NSMaxX(b) - 34, NSMaxY(b) - 34, 24, 24);
    return NSMakeRect(NSMidX(b) - 22, NSMidY(b) - 22, 44, 44);
}

- (int)markAt:(NSPoint)p {
    for (int i = 0; i < None; i++)
        if (NSPointInRect(p, [self place:i])) return i;
    return None;
}

- (void)updateTrackingAreas {
    for (NSTrackingArea *a in self.trackingAreas)
        if (a.owner == self) [self removeTrackingArea:a];
    [self addTrackingArea:[[[NSTrackingArea alloc] initWithRect:self.bounds
                                                        options:NSTrackingMouseEnteredAndExited |
                                                                NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                          owner:self
                                                       userInfo:nil] autorelease]];
    [super updateTrackingAreas];
}

- (void)mouseEntered:(NSEvent *)e {
    over = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseExited:(NSEvent *)e {
    over = NO;
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)e {
    pressed = [self markAt:[self convertPoint:e.locationInWindow fromView:nil]];
    [self setNeedsDisplay:YES];
    if (pressed == None) [self.window performWindowDragWithEvent:e];
}

- (void)mouseUp:(NSEvent *)e {
    int was = pressed;
    pressed = None;
    [self setNeedsDisplay:YES];
    if (was != None && [self markAt:[self convertPoint:e.locationInWindow fromView:nil]] == was) [pip pressed:was];
}

- (void)drawRect:(NSRect)r {
    [[NSColor clearColor] set];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationCopy);
    if (!over) return;
    [[NSColor colorWithCalibratedWhite:0 alpha:0.25] set];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationCopy);
    for (int i = 0; i < None; i++) {
        NSRect p = [self place:i];
        [[NSColor colorWithCalibratedWhite:0.12 alpha:pressed == i ? 0.95 : 0.7] set];
        [[NSBezierPath bezierPathWithOvalInRect:p] fill];
        [[NSColor whiteColor] set];
        CGFloat x = NSMidX(p), y = NSMidY(p);
        NSBezierPath *l = [NSBezierPath bezierPath];
        l.lineWidth = 1.75;
        l.lineCapStyle = NSRoundLineCapStyle;
        l.lineJoinStyle = NSRoundLineJoinStyle;
        if (i == CloseMark) {
            [l moveToPoint:NSMakePoint(x - 4, y - 4)];
            [l lineToPoint:NSMakePoint(x + 4, y + 4)];
            [l moveToPoint:NSMakePoint(x - 4, y + 4)];
            [l lineToPoint:NSMakePoint(x + 4, y - 4)];
            [l stroke];
        } else if (i == BackMark) { // an arrow into the corner of a frame
            [l moveToPoint:NSMakePoint(x + 5, y + 5)];
            [l lineToPoint:NSMakePoint(x - 3, y - 3)];
            [l moveToPoint:NSMakePoint(x - 3, y + 2)];
            [l lineToPoint:NSMakePoint(x - 3, y - 3)];
            [l lineToPoint:NSMakePoint(x + 2, y - 3)];
            [l moveToPoint:NSMakePoint(x - 6, y - 1)];
            [l lineToPoint:NSMakePoint(x - 6, y - 6)];
            [l lineToPoint:NSMakePoint(x - 1, y - 6)];
            [l stroke];
        } else if (pip.playing) {
            NSRectFill(NSMakeRect(x - 7, y - 9, 5, 18));
            NSRectFill(NSMakeRect(x + 2, y - 9, 5, 18));
        } else {
            [l moveToPoint:NSMakePoint(x - 6, y - 9)];
            [l lineToPoint:NSMakePoint(x + 10, y)];
            [l lineToPoint:NSMakePoint(x - 6, y + 9)];
            [l closePath];
            [l fill];
        }
    }
}

@end

@implementation PIPViewController
@synthesize delegate = _delegate, replacementWindow = _replacementWindow, replacementRect = _replacementRect,
            playing = _playing, userCanResize = _userCanResize, aspectRatio = _aspectRatio;

- (void)loadView {
    self.view = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)] autorelease];
}

- (NSSize)sized:(CGFloat)longer {
    NSSize a = _aspectRatio;
    if (a.width < 1 || a.height < 1) a = NSMakeSize(16, 9);
    CGFloat k = longer / MAX(a.width, a.height);
    return NSMakeSize(MAX(120, round(a.width * k)), MAX(90, round(a.height * k)));
}

- (void)setAspectRatio:(NSSize)a {
    if (NSEqualSizes(a, _aspectRatio)) return;
    _aspectRatio = a;
    if (!_panel || a.width < 1 || a.height < 1) return;
    // Keeps to the corner
    NSRect f = _panel.frame;
    NSSize n = [self sized:MAX(f.size.width, f.size.height)];
    _panel.contentAspectRatio = n;
    f.origin.x = NSMaxX(f) - n.width;
    f.size = n;
    [_panel setFrame:f display:YES];
}

- (PIPMutablePlaybackState *)playbackState {
    return [[[PIPMutablePlaybackState alloc] init] autorelease];
}

- (void)updatePlaybackStateUsingBlock:(void (^)(PIPMutablePlaybackState *))b {
    PIPMutablePlaybackState *s = self.playbackState;
    s->status = _playing;
    b(s);
    self.playing = s->status != 0;
}

- (void)setPlaying:(bool)p {
    _playing = p;
    [_controls setNeedsDisplay:YES];
}

- (void)presentViewControllerAsPictureInPicture:(NSViewController *)c {
    if (_panel || !c) return;
    NSSize n = [self sized:426];
    NSScreen *s = _replacementWindow.screen ?: NSApp.keyWindow.screen ?: NSScreen.mainScreen;
    NSRect all = s.visibleFrame;
    _panel = [[SOWPIPPanel alloc]
        initWithContentRect:NSMakeRect(NSMaxX(all) - n.width - 20, NSMinY(all) + 20, n.width, n.height)
                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskResizable |
                            NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _panel.level = NSFloatingWindowLevel;
    _panel.hidesOnDeactivate = NO;
    _panel.releasedWhenClosed = NO;
    _panel.backgroundColor = NSColor.blackColor;
    _panel.hasShadow = YES;
    _panel.contentAspectRatio = n;
    _panel.minSize = NSMakeSize(160, 90);
    _panel.title = @"Picture in Picture";
    NSView *in = _panel.contentView;
    in.wantsLayer = YES;
    _shown = [c retain];
    NSView *v = c.view;
    v.frame = in.bounds;
    v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [in addSubview:v];
    _controls = [[SOWPIPControls alloc] initWithFrame:in.bounds];
    _controls->pip = self;
    _controls->pressed = None;
    _controls.wantsLayer = YES;
    _controls.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [in addSubview:_controls];
    _panel.acceptsMouseMovedEvents = YES;
    [_panel orderFrontRegardless];
    [_controls updateTrackingAreas];
    // WebKit takes the film as arrived, and fits it, the first time its view is resized after this call; before that
    // it would not let it go again either.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (_shown != c) return;
        NSSize now = _panel.contentView.bounds.size, was = NSMakeSize(now.width - 2, now.height - 2);
        [v setFrameSize:was];
        [v resizeWithOldSuperviewSize:was];
    });
}

- (void)gone {
    [_controls removeFromSuperview];
    if (_controls) _controls->pip = nil;
    [_controls release];
    _controls = nil;
    [_shown.view removeFromSuperview];
    [_shown release];
    _shown = nil;
    [_panel orderOut:nil];
    [_panel release];
    _panel = nil;
}

- (void)dismissViewController:(NSViewController *)c {
    if (!_panel) return;
    [[self retain] autorelease];
    [self gone];
    id d = _delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (d == _delegate && [d respondsToSelector:@selector(pipDidClose:)]) [d pipDidClose:self];
    });
}

- (void)pressed:(int)mark {
    id d = _delegate;
    [[self retain] autorelease];
    if (mark == PlayMark) {
        if (_playing)
            [d pipActionPause:self];
        else
            [d pipActionPlay:self];
        return;
    }
    // The cross also stops the film; WebKit takes both ways out of the picture itself
    if (mark == CloseMark) [d pipActionPause:self];
    if ([d pipShouldClose:self]) [self dismissViewController:_shown];
}

- (void)dealloc {
    [self gone];
    [super dealloc];
}

@end
