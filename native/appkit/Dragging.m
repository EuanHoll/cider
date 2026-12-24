// Dragging between Safari and Windows' programs (src/drag.cpp).
// Within Safari's own windows Darling's drag "in process" goes on as before: this only adds what comes in from other
// programs, and what happens outside the windows.
#import "AppKitBackend.h"

@interface NSWindow (InProcessDrag)
- (NSView *)_inProcessDragDestinationAt:(NSPoint)p types:(NSArray *)types;
@end

@interface NSDraggingSession (Backend)
+ (void)_enumerateItemsOfDraggingInfo:(id)info
                               source:(id)source
                              forView:(NSView *)view
                              classes:(NSArray *)classes
                        searchOptions:(NSDictionary *)options
                           usingBlock:(id)block;
@end

static NSString *const file_names = @"NSFilenamesPboardType";

static NSString *utf16_string(NSData *d) {
    return [d length] ? [NSString stringWithCharacters:[d bytes] length:[d length] / 2] : nil;
}

static NSArray *paths(NSData *d) {
    NSMutableArray *all = [NSMutableArray array];
    const char *p = [d bytes], *end = p + [d length];
    for (; p < end; p += strlen(p) + 1)
        if (*p) [all addObject:[NSString stringWithUTF8String:p] ?: @"/"];
    return all;
}

@interface WindowsDrop : NSObject <NSDraggingInfo> {
@public
    NSPasteboard *_board;
    NSWindow *_window;
    id _view;
    NSPoint _screen;
    NSDragOperation _mask, _answer;
    NSInteger _valid, _number;
    NSDraggingFormation _formation;
    BOOL _animates;
}
@end

@implementation WindowsDrop

- (void)dealloc {
    [_board release];
    [_window release];
    [_view release];
    [super dealloc];
}

- (NSPasteboard *)draggingPasteboard {
    return _board;
}

// With the Mac's keys, which are Windows' too: Ctrl copies, Alt makes a link
- (NSDragOperation)draggingSourceOperationMask {
    NSUInteger keys = [NSEvent modifierFlags];
    NSDragOperation some = keys & NSEventModifierFlagCommand  ? NSDragOperationCopy
                           : keys & NSEventModifierFlagOption ? NSDragOperationLink
                                                              : NSDragOperationEvery;
    return _mask & some ?: _mask;
}

- (NSPoint)draggingLocation {
    return [_window convertScreenToBase:_screen];
}

- (NSImage *)draggedImage {
    return nil;
}

- (NSPoint)draggedImageLocation {
    return [self draggingLocation];
}

- (NSWindow *)draggingDestinationWindow {
    return _window;
}

- (id)draggingSource {
    return nil;
}

- (NSInteger)draggingSequenceNumber {
    return _number;
}

- (NSDraggingFormation)draggingFormation {
    return _formation;
}

- (void)setDraggingFormation:(NSDraggingFormation)f {
    _formation = f;
}

- (BOOL)animatesToDestination {
    return _animates;
}

- (void)setAnimatesToDestination:(BOOL)a {
    _animates = a;
}

- (NSInteger)numberOfValidItemsForDrop {
    return _valid >= 0 ? _valid : (NSInteger)[[_board pasteboardItems] count];
}

- (void)setNumberOfValidItemsForDrop:(NSInteger)n {
    _valid = n;
}

- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)o
                                  forView:(NSView *)v
                                  classes:(NSArray *)c
                            searchOptions:(NSDictionary *)s
                               usingBlock:(void (^)(NSDraggingItem *, NSInteger, BOOL *))b {
    [NSDraggingSession _enumerateItemsOfDraggingInfo:self source:nil forView:v classes:c searchOptions:s usingBlock:b];
}

- (NSSpringLoadingHighlight)springLoadingHighlight {
    return NSSpringLoadingHighlightNone;
}

- (void)resetSpringLoading {
}

- (void)slideDraggedImageTo:(NSPoint)p {
}

- (NSArray *)namesOfPromisedFilesDroppedAtDestination:(NSURL *)d {
    return nil;
}

static NSData *over(int kind) {
    int64_t n = W(WIN_DROP, .b = kind);
    if (n <= 0) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:n];
    [d setLength:MIN(n, W(WIN_DROP, .b = kind, .p = [d mutableBytes], .a = n))];
    return d;
}

// The Mac's pasteboard for drags gets everything at once: pages are told its name and read it themselves
- (void)fill {
    NSString *text = [utf16_string(over(CLIP_TEXT)) stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"],
             *url = utf16_string(over(DROP_URL));
    NSData *html = over(CLIP_HTML), *png = over(CLIP_PICTURE);
    NSArray *files = paths(over(DROP_FILES));
    NSURL *web = url ? [NSURL URLWithString:url] : nil;
    if (!web && !url && [text hasPrefix:@"http"] &&
        [text rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location == NSNotFound)
        web = [NSURL URLWithString:text];
    _board = [[NSPasteboard pasteboardWithName:NSPasteboardNameDrag] retain];
    [_board clearContents];
    NSMutableArray *types = [NSMutableArray array];
    if ([files count]) {
        NSMutableArray *urls = [NSMutableArray array];
        for (NSString *p in files)
            [urls addObject:[NSURL fileURLWithPath:p]];
        [_board writeObjects:urls];
        [_board addTypes:@[ file_names ] owner:nil];
        [_board setPropertyList:files forType:file_names];
        return;
    }
    if (web) [types addObject:@"public.url"];
    if (html) [types addObject:@"public.html"];
    if (png) [types addObject:@"public.png"];
    if ([text length] || web) [types addObject:@"public.utf8-plain-text"];
    [_board declareTypes:types owner:nil];
    if (web) {
        [_board setString:[web absoluteString] forType:@"public.url"];
        NSString *name = [text length] && ![text isEqual:url] && [text length] < 200 ? text : nil;
        if (name) {
            [_board addTypes:@[ @"public.url-name" ] owner:nil];
            [_board setString:name forType:@"public.url-name"];
        }
    }
    if (html) [_board setData:html forType:@"public.html"];
    if (png) [_board setData:png forType:@"public.png"];
    if ([text length] || web) [_board setString:web ? [web absoluteString] : text forType:@"public.utf8-plain-text"];
}

- (void)leave {
    if ([_view respondsToSelector:@selector(draggingExited:)]) [_view draggingExited:self];
    if ([_view respondsToSelector:@selector(draggingEnded:)]) [_view draggingEnded:self];
    [_view release];
    _view = nil;
    _answer = 0;
}

- (void)moveTo:(NSPoint)p {
    _screen = p;
    NSView *v = [_window _inProcessDragDestinationAt:p types:[_board types]];
    if (v != _view) {
        if ([_view respondsToSelector:@selector(draggingExited:)]) [_view draggingExited:self];
        [_view release];
        _view = [v retain];
        _answer = [v respondsToSelector:@selector(draggingEntered:)] ? [(id)v draggingEntered:self] : 0;
    } else if ([v respondsToSelector:@selector(draggingUpdated:)]) {
        _answer = [(id)v draggingUpdated:self];
    }
}

- (void)drop {
    id v = _view;
    BOOL done = _answer != 0 &&
                (![v respondsToSelector:@selector(prepareForDragOperation:)] || [v prepareForDragOperation:self]);
    if (!done) return [self leave];
    _mask = _answer;
    if ([v performDragOperation:self] && [v respondsToSelector:@selector(concludeDragOperation:)])
        [v concludeDragOperation:self];
    if ([v respondsToSelector:@selector(draggingEnded:)]) [v draggingEnded:self];
    [_view release];
    _view = nil;
}

@end

static WindowsDrop *incoming;

void drop_event(const struct win_event *e, NSWindow *w) {
    static NSInteger number = 1000000;
    if (e->code == DROP_ENTER) {
        [incoming leave];
        [incoming release];
        incoming = [WindowsDrop new];
        incoming->_window = [w retain];
        incoming->_valid = -1;
        incoming->_number = ++number;
        incoming->_mask = (e->buttons & 1 ? NSDragOperationCopy | NSDragOperationGeneric : 0) |
                          (e->buttons & 2 ? NSDragOperationMove : 0) | (e->buttons & 4 ? NSDragOperationLink : 0);
        [incoming fill];
    }
    WindowsDrop *d = [incoming retain];
    if (!d || d->_window != w) {
        W(WIN_DROP_ANSWER, .a = e->count);
        [d release];
        return;
    }
    @try {
        if (e->code == DROP_LEAVE)
            [d leave];
        else
            [d moveTo:[w convertRectToScreen:NSMakeRect(e->wx, NSHeight([w frame]) - e->wy, 0, 0)].origin];
        W(WIN_DROP_ANSWER, .a = e->count,
          .b = (d->_answer & 5 ? 1 : 0) | (d->_answer & NSDragOperationMove ? 2 : 0) |
               (d->_answer & NSDragOperationLink ? 4 : 0));
        if (e->code == DROP_DROPPED) [d drop];
    } @finally {
        [d release];
        if (e->code == DROP_LEAVE || e->code == DROP_DROPPED) {
            [incoming release];
            incoming = nil;
        }
    }
}

// ---- out ----

// outside: Windows has it
NSPasteboard *dragged;
static id drag_source;
static int outside;
static NSDragOperation outcome;

static NSString *board_string(NSPasteboard *b, NSArray *types) {
    for (NSString *t in types) {
        if ([[b types] containsObject:t]) {
            // Darling writes some types as UTF-16
            NSData *d = [b dataForType:t];
            if (![d length]) continue;
            BOOL wide = memchr([d bytes], 0, [d length]) != NULL;
            NSString *s = [[[NSString alloc]
                initWithData:d
                    encoding:wide ? NSUTF16LittleEndianStringEncoding : NSUTF8StringEncoding] autorelease];
            if ([s length]) return s;
        }
    }
    return nil;
}

static NSData *zero_ended(NSString *s) {
    if (![s length]) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:[s length] * 2 + 2];
    [s getCharacters:[d mutableBytes] range:NSMakeRange(0, [s length])];
    return d;
}

static NSArray *dragged_files(NSPasteboard *b) {
    NSArray *names = [[b types] containsObject:file_names] ? [b propertyListForType:file_names] : nil;
    if ([names isKindOfClass:[NSArray class]] && [names count]) return names;
    NSMutableArray *all = [NSMutableArray array];
    for (NSPasteboardItem *i in [b pasteboardItems]) {
        NSURL *u = [[i types] containsObject:@"public.file-url"]
                       ? [NSURL URLWithString:[i stringForType:@"public.file-url"] ?: @""]
                       : nil;
        if ([u isFileURL]) [all addObject:[u path]];
    }
    if ([all count]) return all;
    // A picture of a page promises a file; it is written now, as Windows' programs want one that is there.
    BOOL promises = NO;
    for (NSString *t in [b types])
        promises |= [t rangeOfString:@"romise"].location != NSNotFound;
    if (!promises || ![drag_source respondsToSelector:@selector(namesOfPromisedFilesDroppedAtDestination:)]) return nil;
    NSFileManager *m = [NSFileManager defaultManager];
    NSString *all_of_them = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Cider drags"],
             *folder = [all_of_them
                 stringByAppendingPathComponent:[NSString
                                                    stringWithFormat:@"%.0f",
                                                                     [NSDate timeIntervalSinceReferenceDate] * 1000]];
    for (NSString *old in [m contentsOfDirectoryAtPath:all_of_them error:NULL]) {
        if ([old doubleValue] < ([NSDate timeIntervalSinceReferenceDate] - 86400) * 1000)
            [m removeItemAtPath:[all_of_them stringByAppendingPathComponent:old] error:NULL];
    }
    if (![m createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL]) return nil;
    for (NSString *n in [drag_source namesOfPromisedFilesDroppedAtDestination:[NSURL fileURLWithPath:folder
                                                                                         isDirectory:YES]]) {
        NSString *p = [folder stringByAppendingPathComponent:[n lastPathComponent]];
        if ([m fileExistsAtPath:p]) [all addObject:p];
    }
    return all;
}

void drag_leaves(void) {
    if (outside || !dragged || !W(WIN_DRAG_OUT)) return;
    id s = drag_source;
    if ([s respondsToSelector:@selector(draggingSourceOperationMaskForLocal:)] &&
        ![s draggingSourceOperationMaskForLocal:NO])
        return;
    NSPasteboard *b = dragged;
    struct win_drag g = {0};
    NSString *address = board_string(b, @[ @"public.url", @"Apple URL pasteboard type" ]);
    if ([address hasPrefix:@"file:"]) address = nil;
    NSData *text = zero_ended([board_string(b, @[ @"public.utf8-plain-text", @"NSStringPboardType" ])
               stringByReplacingOccurrencesOfString:@"\n"
                                         withString:@"\r\n"]),
           *url = zero_ended(address), *name = zero_ended(board_string(b, @[ @"public.url-name" ])),
           *html = [board_string(b, @[ @"public.html" ]) dataUsingEncoding:NSUTF8StringEncoding], *picture = nil;
    NSMutableData *files = [NSMutableData data];
    for (NSString *p in dragged_files(b)) {
        const char *c = [p fileSystemRepresentation];
        [files appendBytes:c length:strlen(c) + 1];
    }
    if (![files length]) {
        for (NSArray *k in @[
                 @[ @"public.png", @"Picture.png" ], @[ @"public.jpeg", @"Picture.jpg" ],
                 @[ @"public.tiff", @"Picture.tiff" ]
             ]) {
            if (!picture && [[b types] containsObject:k[0]] && [(picture = [b dataForType:k[0]]) length])
                name = zero_ended(k[1]);
        }
    }
    g.text = [text bytes];
    g.url = [url bytes];
    g.name = [name bytes];
    g.html = (struct win_bytes){[html bytes], [html length]};
    g.picture = (struct win_bytes){[picture bytes], [picture length]};
    g.files = [files bytes];
    g.file_bytes = [files length];
    if (text || url || html || picture || [files length]) outside = W(WIN_DRAG_OUT, .p = &g) != 0;
}

void drag_returns(int code) {
    outside = 0;
    outcome = code > 0 ? (code & 1 ? NSDragOperationCopy : 0) | (code & 2 ? NSDragOperationMove : 0) |
                             (code & 4 ? NSDragOperationLink : 0)
                       : 0;
}

static void (*old_in_process)(id, SEL, NSImage *, NSPoint, NSEvent *, NSPasteboard *, id);

static void in_process(id self, SEL s, NSImage *i, NSPoint p, NSEvent *e, NSPasteboard *b, id source) {
    NSPasteboard *was = dragged;
    id was_source = drag_source;
    dragged = [b retain];
    drag_source = [source retain];
    outcome = 0;
    outside = 0;
    Method m = [source respondsToSelector:@selector(draggedImage:endedAt:operation:)]
                   ? class_getInstanceMethod(object_getClass(source), @selector(draggedImage:endedAt:operation:))
                   : NULL;
    static NSMutableSet *known;
    Class c = object_getClass(source);
    if (m && ![known containsObject:c]) { // Darling looks at the source's class, so it stays the one that is asked
        if (!known) known = [NSMutableSet new];
        [known addObject:c];
        void (*old)(id, SEL, NSImage *, NSPoint, NSDragOperation) = (void *)method_getImplementation(m);
        IMP n = imp_implementationWithBlock(^(id me, NSImage *i, NSPoint p, NSDragOperation o) {
            NSDragOperation did = o ?: outcome;
            outcome = 0;
            old(me, @selector(draggedImage:endedAt:operation:), i, p, did);
        });
        if (!class_addMethod(c, @selector(draggedImage:endedAt:operation:), n, method_getTypeEncoding(m)))
            method_setImplementation(m, n);
    }
    @try {
        old_in_process(self, s, i, p, e, b, source);
    } @finally {
        [dragged release];
        [drag_source release];
        dragged = was;
        drag_source = was_source;
    }
}

__attribute__((constructor)) static void watch_drags(void) {
    Method m =
        class_getInstanceMethod([NSWindow class], sel_registerName("_dragImageInProcess:at:event:pasteboard:source:"));
    if (m) old_in_process = (void *)method_setImplementation(m, (IMP)in_process);
}
