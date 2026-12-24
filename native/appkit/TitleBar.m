// The title bar and its three buttons, drawn as a Mac does. Darling's are made to stay hidden, since its window managers
// draw their own.
#import "AppKitBackend.h"

// -[NSWindow platformWindow] would make one
WindowsWindow *platform(NSWindow *w) {
    if (w) {
        for (NSValue *v in [((WindowsDisplay *)[NSDisplay currentDisplay])->_all allValues]) {
            WindowsWindow *p = [v nonretainedObjectValue];
            if (p->_delegate == w) return p;
        }
    }
    return nil;
}

static BOOL active(NSWindow *w) { return [w isKeyWindow] || [w isMainWindow]; }

static void draw_button(NSCell *cell, SEL _cmd, NSRect frame, NSView *view) {
    static ptrdiff_t kind_at;
    if (!kind_at) kind_at = ivar_getOffset(class_getInstanceVariable(object_getClass(cell), "_kind"));
    int kind = (int)*(NSWindowButton *)((char *)cell + kind_at);
    WindowsWindow *w = platform([view window]);
    BOOL hovered = w && w->_hovered, on = [cell isEnabled] && (hovered || active([view window]));
    static const CGFloat colors[3][3] = {{1, .37, .34}, {1, .74, .18}, {.16, .78, .25}};
    const CGFloat *c = colors[MIN(MAX(kind, 0), 2)];
    CGFloat x = NSMidX(frame), y = NSMidY(frame), up = [view isFlipped] ? -1 : 1;
    NSBezierPath *disc = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - 6, y - 6, 12, 12)];
    [(on ? [NSColor colorWithCalibratedRed:c[0] green:c[1] blue:c[2] alpha:1]
         : [NSColor colorWithCalibratedWhite:.5 alpha:.35]) setFill];
    [disc fill];
    if (on) {
        [[NSColor colorWithCalibratedWhite:0 alpha:.15] setStroke];
        [disc setLineWidth:.5];
        [disc stroke];
    }
    if ([cell isHighlighted]) {
        [[NSColor colorWithCalibratedWhite:0 alpha:.25] setFill];
        [disc fill];
    }
    if (!hovered || !on) return;
    NSBezierPath *sign = [NSBezierPath bezierPath];
    [[NSColor colorWithCalibratedWhite:0 alpha:.55] set];
    if (kind == NSWindowZoomButton) { // two corners that point away from each other
        for (int s = -1; s <= 1; s += 2) {
            [sign moveToPoint:NSMakePoint(x + 3 * s, y - 3 * s * up)];
            [sign lineToPoint:NSMakePoint(x + 3 * s, y + 1.5 * s * up)];
            [sign lineToPoint:NSMakePoint(x - 1.5 * s, y - 3 * s * up)];
            [sign closePath];
        }
        [sign fill];
        return;
    }
    [sign moveToPoint:NSMakePoint(x - 3, y - (kind ? 0 : 3))];
    [sign lineToPoint:NSMakePoint(x + 3, y + (kind ? 0 : 3))];
    if (!kind) {
        [sign moveToPoint:NSMakePoint(x - 3, y + 3)];
        [sign lineToPoint:NSMakePoint(x + 3, y - 3)];
    }
    [sign setLineWidth:1.2];
    [sign stroke];
}

static void draw_titlebar(NSView *view, SEL _cmd, NSRect dirty) {
    NSWindow *w = [view window];
    NSRect b = [view bounds];
    if (!w) return;
    // The content is below it
    if ([w styleMask] & NSWindowStyleMaskFullSizeContentView) {
        [[NSColor windowBackgroundColor] setFill];
        NSRectFill(b);
    }
    if (![w titlebarAppearsTransparent]) {
        [[NSColor colorWithCalibratedWhite:0 alpha:.15] setFill];
        NSRectFillUsingOperation(NSMakeRect(0, 0, b.size.width, 1 / [w backingScaleFactor]),
                                 NSCompositingOperationSourceOver);
    }
    if ([w titleVisibility] == NSWindowTitleHidden || ![[w title] length]) return;
    NSMutableParagraphStyle *p = [[[NSParagraphStyle defaultParagraphStyle] mutableCopy] autorelease];
    [p setLineBreakMode:NSLineBreakByTruncatingTail];
    NSColor *color = [NSColor windowFrameTextColor];
    if (!active(w)) color = [color colorWithAlphaComponent:.4];
    NSDictionary *look = @{
        NSFontAttributeName : [NSFont titleBarFontOfSize:13],
        NSForegroundColorAttributeName : color,
        NSParagraphStyleAttributeName : p
    };
    NSSize s = [[w title] sizeWithAttributes:look];
    CGFloat left = 74, wide = MIN(ceil(s.width), b.size.width - left - 10);
    if (wide <= 0) return;
    CGFloat x = MIN(MAX(left, (b.size.width - wide) / 2), b.size.width - 10 - wide);
    [[w title] drawInRect:NSMakeRect(floor(x), floor((b.size.height - s.height) / 2), wide + 1, ceil(s.height))
           withAttributes:look];
}

static void (*old_update_buttons)(id, SEL);

static void update_buttons(NSThemeFrame *frame, SEL _cmd) {
    old_update_buttons(frame, _cmd);
    [platform([frame window]) titlebar];
}

// Showing the menu strip makes it higher without telling its subviews
static void resize_frame(NSThemeFrame *frame, SEL _cmd, NSSize size) {
    ((void (*)(id, SEL, NSSize))class_getMethodImplementation([NSView class], _cmd))(frame, _cmd, size);
    [platform([frame window]) titlebar];
}

static void (*old_sheet_origin)(id, SEL);

// A sheet hangs from below the title bar, not from its top
static void sheet_origin(NSWindow *w, SEL _cmd) {
    old_sheet_origin(w, _cmd);
    NSWindow *sheet = [w attachedSheet];
    NSRect f = [sheet frame];
    f.origin.y = NSMinY([w frame]) + NSMaxY([w contentLayoutRect]) - f.size.height;
    [sheet setFrameOrigin:f.origin];
}

// Darling's title bar is made to stay hidden: this shows it and gives it its looks
void patch_theme(void) {
    Method m = class_getInstanceMethod(objc_getClass("NSStandardWindowButtonCell"), @selector(drawWithFrame:inView:));
    if (m) method_setImplementation(m, (IMP)draw_button);
    class_addMethod(objc_getClass("NSTitlebarView"), @selector(drawRect:), (IMP)draw_titlebar,
                    "v@:{CGRect={CGPoint=dd}{CGSize=dd}}");
    m = class_getInstanceMethod([NSThemeFrame class], @selector(_updateStandardWindowButtons));
    if (m) old_update_buttons = (void *)method_setImplementation(m, (IMP)update_buttons);
    m = class_getInstanceMethod([NSWindow class], @selector(_setSheetOrigin));
    if (m) old_sheet_origin = (void *)method_setImplementation(m, (IMP)sheet_origin);
    class_addMethod([NSThemeFrame class], @selector(setFrameSize:), (IMP)resize_frame, "v@:{CGSize=dd}");
}
