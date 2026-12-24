// A window with shapes, text, a button, a text field and a menu; says on stdout what happens to it. tests/window.py
// drives it.
#import <AppKit/AppKit.h>

static void say(NSString *f, ...) {
    va_list a;
    va_start(a, f);
    NSString *s = [[[NSString alloc] initWithFormat:f arguments:a] autorelease];
    va_end(a);
    printf("%s\n", [s UTF8String]);
    fflush(stdout);
}

@interface Canvas : NSView {
    NSPoint _dot;
}
@end

@implementation Canvas

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)drawRect:(NSRect)r {
    NSRect b = [self bounds];
    [[NSColor whiteColor] setFill];
    NSRectFill(b);
    [[[[NSGradient alloc] initWithStartingColor:[NSColor systemBlueColor]
                                    endingColor:[NSColor systemPurpleColor]] autorelease]
        drawInBezierPath:[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(20, 60, 120, 80) xRadius:16 yRadius:16]
                   angle:-90];
    [[NSColor systemOrangeColor] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(160, 60, 80, 80)] fill];
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(260, 60)];
    [p curveToPoint:NSMakePoint(400, 140) controlPoint1:NSMakePoint(320, 160) controlPoint2:NSMakePoint(340, 40)];
    [p setLineWidth:3];
    [[NSColor systemRedColor] setStroke];
    [p stroke];
    [@"Mac text in a Windows window: áéß €" drawAtPoint:NSMakePoint(20, 20)
                                         withAttributes:@{
                                             NSFontAttributeName : [NSFont systemFontOfSize:18],
                                             NSForegroundColorAttributeName : [NSColor blackColor]
                                         }];
    [@"Courier, small" drawAtPoint:NSMakePoint(20, 4)
                    withAttributes:@{NSFontAttributeName : [NSFont fontWithName:@"Courier" size:11]}];
    if (_dot.x) {
        [[NSColor systemGreenColor] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(_dot.x - 5, _dot.y - 5, 10, 10)] fill];
    }
}

- (void)at:(NSEvent *)e what:(NSString *)w {
    NSPoint p = [self convertPoint:[e locationInWindow] fromView:nil];
    say(@"%@ %.0f %.0f button %d clicks %d flags %x", w, p.x, p.y, (int)[e buttonNumber], (int)[e clickCount],
        (unsigned)([e modifierFlags] >> 16));
}

- (void)mouseDown:(NSEvent *)e {
    _dot = [self convertPoint:[e locationInWindow] fromView:nil];
    [self setNeedsDisplay:YES];
    [[self window] makeFirstResponder:self];
    [self at:e what:@"down"];
}

- (void)mouseDragged:(NSEvent *)e {
    [self at:e what:@"drag"];
}

- (void)mouseUp:(NSEvent *)e {
    [self at:e what:@"up"];
}

- (void)mouseMoved:(NSEvent *)e {
    [self at:e what:@"move"];
}

- (void)rightMouseDown:(NSEvent *)e {
    [self at:e what:@"right"];
}

- (void)scrollWheel:(NSEvent *)e {
    say(@"wheel %.1f %.1f", [e deltaX], [e deltaY]);
}

- (void)keyDown:(NSEvent *)e {
    say(@"key %d '%@' plain '%@' flags %x repeat %d", [e keyCode], [e characters], [e charactersIgnoringModifiers],
        (unsigned)([e modifierFlags] >> 16), [e isARepeat]);
}

- (void)keyUp:(NSEvent *)e {
    say(@"keyup %d", [e keyCode]);
}

@end

@interface Test : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    NSWindow *_w;
    NSTextField *_field, *_label;
    int _count;
}
@end

@implementation Test

- (void)push:(id)sender {
    [_label setStringValue:[NSString stringWithFormat:@"pushed %d", ++_count]];
    say(@"button %d field '%@'", _count, [_field stringValue]);
}

- (void)item:(id)sender {
    say(@"menu '%@'", [sender title]);
}

// A second window, from the menu
- (void)tool:(id)sender {
    NSPanel *p = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(200, 200, 200, 100)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow
                    backing:NSBackingStoreBuffered
                      defer:NO];
    [p setTitle:@"Panel"];
    [p orderFront:nil];
    say(@"panel");
}

// What else there is to see, by the program's first argument
- (void)scene:(NSString *)s {
    NSView *v = [_w contentView];
    // Like Safari
    if ([s isEqualToString:@"hidden"]) {
        [_w setStyleMask:[_w styleMask] | NSWindowStyleMaskFullSizeContentView];
        [_w setTitlebarAppearsTransparent:YES];
        [_w setTitleVisibility:NSWindowTitleHidden];
    }
    if ([s isEqualToString:@"full"]) [_w toggleFullScreen:nil];
    if ([s isEqualToString:@"alert"]) {
        NSAlert *a = [[NSAlert new] autorelease];
        [a setMessageText:@"A question"];
        [a setInformativeText:@"It hangs from its window."];
        [a addButtonWithTitle:@"Yes"];
        [a addButtonWithTitle:@"No"];
        [a beginSheetModalForWindow:_w completionHandler:^(NSModalResponse r) { say(@"answer %ld", (long)r); }];
    }
    if ([s isEqualToString:@"clear"]) { // a window that is only what it draws
        NSWindow *c = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 240, 200, 200)
                                                  styleMask:0
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        [c setOpaque:NO];
        [c setBackgroundColor:[NSColor clearColor]];
        [c setAlphaValue:.9];
        [c setLevel:NSFloatingWindowLevel];
        NSBox *b = [[[NSBox alloc] initWithFrame:NSMakeRect(50, 50, 100, 100)] autorelease];
        [b setBoxType:NSBoxCustom];
        [b setCornerRadius:50];
        [b setFillColor:[NSColor systemRedColor]];
        [[c contentView] addSubview:b];
        [c orderFront:nil];
        say(@"clear");
    }
    if ([s isEqualToString:@"layer"]) {
        NSView *l = [[[NSView alloc] initWithFrame:NSMakeRect(420, 100, 50, 50)] autorelease];
        [l setWantsLayer:YES];
        [[l layer] setBackgroundColor:[[NSColor systemGreenColor] CGColor]];
        [v addSubview:l];
        say(@"layer");
    }
    // tests/clipboard.py
    if ([s isEqualToString:@"board"])
        [NSTimer scheduledTimerWithTimeInterval:.1 target:self selector:@selector(board:) userInfo:nil repeats:YES];
    if ([s isEqualToString:@"clip"]) { // the clipboard, there and back
        NSPasteboard *p = [NSPasteboard generalPasteboard];
        say(@"had '%@'", [p stringForType:NSPasteboardTypeString]);
        [p clearContents];
        [p setString:@"from the Mac: é\nline 2" forType:NSPasteboardTypeString];
        say(@"copied");
        [NSTimer scheduledTimerWithTimeInterval:.2 target:self selector:@selector(poll:) userInfo:nil repeats:YES];
    }
}

// Says what another program copied; "give ..." asks for something back
- (void)board:(id)t {
    static NSInteger last;
    NSPasteboard *p = [NSPasteboard generalPasteboard];
    if ([p changeCount] == last) return;
    last = [p changeCount];
    NSString *s = [p stringForType:NSPasteboardTypeString], *h = [p stringForType:NSPasteboardTypeHTML];
    NSBitmapImageRep *i = [NSBitmapImageRep imageRepWithData:[p dataForType:NSPasteboardTypePNG]];
    NSColor *c = [[i colorAtX:1 y:0] colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
    say(@"board text '%@' html '%@' picture %dx%d %.0f %.0f %.0f",
        [s stringByReplacingOccurrencesOfString:@"\n" withString:@"|"], h, (int)[i pixelsWide], (int)[i pixelsHigh],
        [c redComponent] * 255, [c greenComponent] * 255, [c blueComponent] * 255);
    NSArray *files = [p propertyListForType:@"NSFilenamesPboardType"];
    if ([files count]) {
        say(@"files %@ urls %d", [[files valueForKey:@"lastPathComponent"] componentsJoinedByString:@"|"],
            (int)[[p readObjectsForClasses:@[ [NSURL class] ] options:nil] count]);
    }
    if (![s hasPrefix:@"give "]) return;
    [p clearContents];
    if ([s hasSuffix:@"text"]) [p setString:@"Mac é 漢 😀\nline 2" forType:NSPasteboardTypeString];
    if ([s hasSuffix:@"html"]) {
        [p setString:@"bold é" forType:NSPasteboardTypeString];
        [p setString:@"<b>bold</b> é" forType:NSPasteboardTypeHTML];
    }
    if ([s hasSuffix:@"link"]) {
        [p setString:@"https://example.com/?a=1&b=2" forType:@"public.url"];
        [p setString:@"A <page>" forType:@"public.url-name"];
    }
    if ([s hasSuffix:@"picture"]) { // 3 by 2, blue, the second pixel red, the last one half clear
        NSBitmapImageRep *r = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                       pixelsWide:3
                                                                       pixelsHigh:2
                                                                    bitsPerSample:8
                                                                  samplesPerPixel:4
                                                                         hasAlpha:YES
                                                                         isPlanar:NO
                                                                   colorSpaceName:NSDeviceRGBColorSpace
                                                                      bytesPerRow:12
                                                                     bitsPerPixel:32] autorelease];
        for (int n = 0; n < 6; n++)
            memcpy([r bitmapData] + n * 4, n == 1 ? "\xff\0\0\xff" : n == 5 ? "\0\0\x80\x80" : "\0\0\xff\xff", 4);
        [p setData:[r TIFFRepresentation] forType:NSPasteboardTypeTIFF];
    }
    last = [p changeCount];
}

- (void)poll:(id)t {
    static NSInteger last;
    NSPasteboard *p = [NSPasteboard generalPasteboard];
    if ([p changeCount] != last) {
        last = [p changeCount];
        say(@"has '%@'", [[p stringForType:NSPasteboardTypeString] stringByReplacingOccurrencesOfString:@"\n"
                                                                                             withString:@"|"]);
    }
}

- (void)fact:(NSString *)s {
    say(@"%@ frame %@ scale %.2f", s, NSStringFromRect([_w frame]), [_w backingScaleFactor]);
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    for (NSScreen *s in [NSScreen screens]) {
        say(@"screen %@ visible %@ scale %.2f name %@", NSStringFromRect([s frame]), NSStringFromRect([s visibleFrame]),
            [s backingScaleFactor], [s localizedName]);
    }
    _w = [[NSWindow alloc] initWithContentRect:NSMakeRect(120, 200, 480, 300)
                                     styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                               NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                       backing:NSBackingStoreBuffered
                                         defer:NO];
    [_w setTitle:@"Window Test"];
    [_w setDelegate:self];
    [_w setMinSize:NSMakeSize(300, 200)];
    [_w setAcceptsMouseMovedEvents:YES];
    [_w setReleasedWhenClosed:NO];
    NSView *v = [_w contentView];
    Canvas *c = [[[Canvas alloc] initWithFrame:NSMakeRect(0, 60, 480, 240)] autorelease];
    [c setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [v addSubview:c];
    NSButton *b = [[[NSButton alloc] initWithFrame:NSMakeRect(16, 14, 100, 32)] autorelease];
    [b setTitle:@"Push me"];
    [b setBezelStyle:NSBezelStyleRounded];
    [b setTarget:self];
    [b setAction:@selector(push:)];
    [v addSubview:b];
    _label = [[[NSTextField alloc] initWithFrame:NSMakeRect(124, 18, 100, 20)] autorelease];
    [_label setEditable:NO];
    [_label setBordered:NO];
    [_label setDrawsBackground:NO];
    [_label setStringValue:@"not pushed"];
    [v addSubview:_label];
    _field = [[[NSTextField alloc] initWithFrame:NSMakeRect(240, 18, 220, 24)] autorelease];
    [_field setAutoresizingMask:NSViewWidthSizable];
    [_field setStringValue:@"text"];
    [v addSubview:_field];
    [_w makeFirstResponder:c];
    [_w makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self fact:@"ready"];
    NSArray *a = [[NSProcessInfo processInfo] arguments];
    if ([a count] > 1) {
        [self scene:a[1]];
        say(@"scene");
    }
}

- (void)windowDidResize:(NSNotification *)n {
    [self fact:@"resize"];
}

- (void)windowDidMove:(NSNotification *)n {
    [self fact:@"moved"];
}

- (void)windowDidMiniaturize:(NSNotification *)n {
    say(@"mini %d", [_w isMiniaturized]);
}

- (void)windowDidDeminiaturize:(NSNotification *)n {
    say(@"demini %d", [_w isMiniaturized]);
}

- (void)windowDidBecomeKey:(NSNotification *)n {
    say(@"becomekey %d", [_w isKeyWindow]);
}

- (void)windowDidResignKey:(NSNotification *)n {
    say(@"resignkey");
}

- (void)windowWillStartLiveResize:(NSNotification *)n {
    say(@"liveresize 1");
}

- (void)windowDidEndLiveResize:(NSNotification *)n {
    say(@"liveresize 0");
}

- (void)windowDidEnterFullScreen:(NSNotification *)n {
    [self fact:@"full"];
}

- (void)windowDidExitFullScreen:(NSNotification *)n {
    [self fact:@"notfull"];
}

- (void)windowDidChangeBackingProperties:(NSNotification *)n {
    [self fact:@"backing"];
}

- (BOOL)windowShouldClose:(id)w {
    say(@"close");
    return YES;
}

- (void)windowWillClose:(NSNotification *)n {
    if ([n object] == _w) [NSApp terminate:nil];
}

- (void)applicationWillTerminate:(NSNotification *)n {
    say(@"end");
}

@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        Test *t = [Test new];
        [NSApp setDelegate:t];
        NSMenu *bar = [[NSMenu new] autorelease];
        NSMenuItem *i = [bar addItemWithTitle:@"Test" action:NULL keyEquivalent:@""];
        NSMenu *m = [[[NSMenu alloc] initWithTitle:@"Test"] autorelease];
        [bar setSubmenu:m forItem:i];
        [[m addItemWithTitle:@"First Item" action:@selector(item:) keyEquivalent:@"1"] setTarget:t];
        [[m addItemWithTitle:@"New Panel" action:@selector(tool:) keyEquivalent:@"n"] setTarget:t];
        [m addItem:[NSMenuItem separatorItem]];
        [m addItemWithTitle:@"Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
        [m addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
        i = [bar addItemWithTitle:@"Edit" action:NULL keyEquivalent:@""];
        m = [[[NSMenu alloc] initWithTitle:@"Edit"] autorelease];
        [bar setSubmenu:m forItem:i];
        [m addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
        [m addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
        [m addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
        [NSApp setMainMenu:bar];
        [NSApp run];
    }
}
