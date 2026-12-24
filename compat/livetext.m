// Live Text, the text in pictures and paused films, is Apple's VisionKit with its own models. Darling has only an
// empty library of that name, and WebKit ends Safari when the classes it expects there are missing. These let Windows
// read the picture (native/src/reading.cpp), on this computer and in Safari's own process, never in a page's. WebKit
// asks when the pointer rests on a picture, and lays the words over it itself; over a film in full screen it wants a
// view from here. Not there: subjects cut out of pictures and what is seen in them (compat/softlink.m tells WebKit
// so), translations, and links for addresses in the text.
#import "sow.h"
#include "../native/src/window.h"

@interface VKQuad : NSObject <NSCopying> {
@public
    CGPoint c[4];
}
@end

@implementation VKQuad

- (CGPoint)topLeft {
    return c[0];
}

- (CGPoint)topRight {
    return c[1];
}

- (CGPoint)bottomRight {
    return c[2];
}

- (CGPoint)bottomLeft {
    return c[3];
}

- (CGRect)boundingBox {
    CGFloat l = c[0].x, r = l, t = c[0].y, b = t;
    for (int i = 1; i < 4; i++) {
        l = MIN(l, c[i].x);
        r = MAX(r, c[i].x);
        t = MIN(t, c[i].y);
        b = MAX(b, c[i].y);
    }
    return CGRectMake(l, t, r - l, b - t);
}

- (id)copyWithZone:(NSZone *)z {
    return [self retain];
}

@end

@interface VKWKTextInfo : NSObject
@property (copy) NSString *string;
@property (retain) VKQuad *quad;
@end

@implementation VKWKTextInfo

- (void)dealloc {
    self.string = nil;
    self.quad = nil;
    [super dealloc];
}

@end

@interface VKWKLineInfo : VKWKTextInfo
@property (retain) NSMutableArray *children;
@property BOOL shouldWrap;
@end

@implementation VKWKLineInfo

- (NSUInteger)layoutDirection {
    return 0;
}

- (void)dealloc {
    self.children = nil;
    [super dealloc];
}

@end

@interface VKCImageAnalysis : NSObject
@property (retain) NSArray *allLines;
@end

@implementation VKCImageAnalysis

- (NSArray *)textDataDetectors {
    return @[];
}

- (BOOL)hasResultsForAnalysisTypes:(NSUInteger)types {
    return types & 1 && self.allLines.count;
}

- (void)dealloc {
    self.allLines = nil;
    [super dealloc];
}

@end

@interface VKCImageAnalyzerRequest : NSObject <NSCopying> {
@public
    CGImageRef image;
    NSUInteger types;
}
@property (copy) NSURL *imageURL, *pageURL;
@property NSInteger imageSource;
@end

@implementation VKCImageAnalyzerRequest

- (instancetype)initWithCGImage:(CGImageRef)i orientation:(NSInteger)way requestType:(NSUInteger)t {
    if ((self = [super init])) {
        image = CGImageRetain(i);
        types = t;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)z {
    return [self retain];
}

- (void)dealloc {
    CGImageRelease(image);
    self.imageURL = self.pageURL = nil;
    [super dealloc];
}

@end

// WebKit's are as Windows wants them; others are drawn
static NSData *pixelsOf(CGImageRef i, size_t *row) {
    size_t w = CGImageGetWidth(i), h = CGImageGetHeight(i);
    CGBitmapInfo k = CGImageGetBitmapInfo(i);
    int alpha = k & kCGBitmapAlphaInfoMask;
    if (CGImageGetBitsPerPixel(i) == 32 && (k & kCGBitmapByteOrderMask) == kCGBitmapByteOrder32Little &&
        alpha == kCGImageAlphaPremultipliedFirst) {
        NSData *d = [(id)CGDataProviderCopyData(CGImageGetDataProvider(i)) autorelease];
        *row = CGImageGetBytesPerRow(i);
        if (d.length >= *row * (h - 1) + w * 4) return d;
    }
    *row = w * 4;
    NSMutableData *d = [NSMutableData dataWithLength:*row * h];
    CGColorSpaceRef s = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = d ? CGBitmapContextCreate(d.mutableBytes, w, h, 8, *row, s,
                                               kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little)
                       : NULL;
    CGColorSpaceRelease(s);
    if (!c) return nil;
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), i);
    CGContextRelease(c);
    return d;
}

@interface NSWorkspace (Cider)
- (long)_ciderRead:(void *)question;
@end

static VKCImageAnalysis *analyse(CGImageRef i) {
    size_t w = CGImageGetWidth(i), h = CGImageGetHeight(i), row;
    if (w < 8 || h < 8 || ![[NSWorkspace sharedWorkspace] respondsToSelector:@selector(_ciderRead:)]) return nil;
    NSData *d = pixelsOf(i, &row);
    if (!d) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:1 << 20];
    struct win_read q = {d.bytes, w, h, row, out.mutableBytes, out.length};
    long n = [[NSWorkspace sharedWorkspace] _ciderRead:&q];
    if (n < 0) return nil;
    NSMutableArray *lines = [NSMutableArray array];
    const char *p = out.bytes;
    for (const char *end = p + n; p < end;) {
        const struct win_read_item *x = (void *)p;
        BOOL word = x->kind == READ_WORD;
        VKWKTextInfo *t = [[word ? [VKWKTextInfo class] : [VKWKLineInfo class] new] autorelease];
        VKQuad *c = [[VKQuad new] autorelease];
        for (int k = 0; k < 4; k++)
            c->c[k] = CGPointMake(x->corners[k * 2], x->corners[k * 2 + 1]);
        t.quad = c;
        t.string = [NSString stringWithCharacters:(void *)(x + 1) length:x->length];
        p += sizeof *x + (x->length * 2 + 7 & ~7);
        if (word) {
            [[(VKWKLineInfo *)lines.lastObject children] addObject:t];
        } else {
            [(VKWKLineInfo *)t setChildren:[NSMutableArray array]];
            [(VKWKLineInfo *)t setShouldWrap:x->kind == READ_WRAPPED];
            [lines addObject:t];
        }
    }
    if (getenv("SOW_READING")) {
        for (VKWKLineInfo *l in lines) {
            fprintf(stderr, "[reading] %s %.3f,%.3f %.3f,%.3f %s\n", l.shouldWrap ? "+" : " ", l.quad.topLeft.x,
                    l.quad.topLeft.y, l.quad.bottomRight.x, l.quad.bottomRight.y, l.string.UTF8String);
        }
    }
    VKCImageAnalysis *a = [[VKCImageAnalysis new] autorelease];
    a.allLines = lines;
    return a;
}

@interface VKCImageAnalyzer : NSObject {
    NSMutableIndexSet *waiting;
}
@property (retain) dispatch_queue_t callbackQueue;
@end

@implementation VKCImageAnalyzer

// WebKit asks only before it translates
+ (NSArray *)supportedRecognitionLanguages {
    return @[];
}

- (int)processRequest:(VKCImageAnalyzerRequest *)r
      progressHandler:(void (^)(double))progress
    completionHandler:(void (^)(id, NSError *))done {
    // One after the other; the very large ones, which take seconds, apart
    static int last;
    static dispatch_queue_t queues[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int i = 0; i < 2; i++)
            queues[i] = dispatch_queue_create("cider.reading", NULL);
    });
    int number;
    @synchronized(self) {
        number = ++last;
        if (!waiting) waiting = [NSMutableIndexSet new];
        [waiting addIndex:number];
    }
    dispatch_queue_t back = self.callbackQueue ?: dispatch_get_main_queue();
    dispatch_retain(back);
    done = [done copy];
    dispatch_async(queues[r->image && CGImageGetWidth(r->image) * CGImageGetHeight(r->image) > 10000000], ^{
        @autoreleasepool {
            BOOL wanted;
            @synchronized(self) {
                wanted = [waiting containsIndex:number];
            }
            double t = CFAbsoluteTimeGetCurrent();
            VKCImageAnalysis *a = nil;
            if (wanted && r->types & 1 && r->image) {
                @try {
                    a = analyse(r->image);
                } @catch (id e) {
                    NSLog(@"[compat] reading a picture: %@", e);
                }
            }
            if (getenv("SOW_READING")) {
                fprintf(stderr, "[reading] %.2f %zux%zu: %d lines, %.0f ms\n",
                        fmod(CFAbsoluteTimeGetCurrent() + 978307200, 1000), CGImageGetWidth(r->image),
                        CGImageGetHeight(r->image), a ? (int)a.allLines.count : -1,
                        (CFAbsoluteTimeGetCurrent() - t) * 1000);
            }
            @synchronized(self) {
                wanted = [waiting containsIndex:number];
                [waiting removeIndex:number];
            }
            dispatch_async(back, ^{
                if (done) {
                    done(wanted ? a : nil, wanted && a ? nil
                                                       : [NSError errorWithDomain:@"com.apple.VisionKit.ImageAnalyzer"
                                                                             code:1
                                                                         userInfo:nil]);
                }
                [done release];
                dispatch_release(back);
            });
        }
    });
    return number;
}

- (void)cancelRequestID:(int)request {
    @synchronized(self) {
        [waiting removeIndex:request];
    }
}

- (void)cancelAllRequests {
    @synchronized(self) {
        [waiting removeAllIndexes];
    }
}

- (void)dealloc {
    self.callbackQueue = nil;
    [waiting release];
    [super dealloc];
}

@end

// What lies over a paused film in full screen: only the words take the mouse; all else goes to the film and its
// buttons.
@protocol SOWOverlayOwner
- (CGRect)contentsRectForImageAnalysisOverlayView:(id)v;
- (BOOL)imageAnalysisOverlay:(id)v shouldHandleKeyDownEvent:(NSEvent *)e;
@end

// words: {word, its line, where it is in text}; selected: from ..< to
@interface VKCImageAnalysisOverlayView : NSView {
    NSMutableString *text;
    NSMutableArray *words;
    NSUInteger from, to, first, last;
}
@property (nonatomic, retain) VKCImageAnalysis *analysis;
@property (nonatomic, assign) id delegate;
@property (nonatomic) NSUInteger activeInteractionTypes;
@property (nonatomic) BOOL actionInfoLiveTextButtonDisabled, actionInfoQuickActionsDisabled,
    wantsAutomaticContentsRectCalculation, hasActiveTextSelection;
@end

static CGPoint mix(CGPoint a, CGPoint b, CGFloat t) {
    return CGPointMake(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t);
}

@implementation VKCImageAnalysisOverlayView
@synthesize analysis = _analysis;

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)e {
    return YES;
}

- (void)setActionInfoViewHidden:(BOOL)hidden animated:(BOOL)animated {
}

- (void)setAnalysis:(VKCImageAnalysis *)a {
    [a retain];
    [_analysis release];
    _analysis = a;
    [text release];
    [words release];
    text = [NSMutableString new];
    words = [NSMutableArray new];
    [self select:0 to:0];
    for (VKWKLineInfo *l in a.allLines) {
        if (text.length) [text appendString:l.shouldWrap ? @" " : @"\n"];
        NSUInteger start = text.length, at = 0;
        [text appendString:l.string];
        for (VKWKTextInfo *w in l.children) {
            NSRange r = [l.string rangeOfString:w.string options:0 range:NSMakeRange(at, l.string.length - at)];
            if (r.length) {
                [words addObject:@[ w, l, @(start + r.location) ]];
                at = NSMaxRange(r);
            }
        }
    }
}

// A word's corners in the view, as high as its line.
- (void)corners:(CGPoint *)c of:(NSArray *)word {
    NSRect b = self.bounds;
    CGRect r = [self.delegate respondsToSelector:@selector(contentsRectForImageAnalysisOverlayView:)]
                   ? [self.delegate contentsRectForImageAnalysisOverlayView:self]
                   : CGRectMake(0, 0, 1, 1);
    for (int i = 0; i < 4; i++) {
        CGPoint p = ((VKWKTextInfo *)word[0]).quad->c[i];
        c[i] = CGPointMake((r.origin.x + p.x * r.size.width) * b.size.width,
                           (r.origin.y + p.y * r.size.height) * b.size.height);
    }
}

// The letter at a place, or the nearest one; on: whether it is on a word
- (NSUInteger)letterAt:(CGPoint)p on:(BOOL *)on word:(NSRange *)whole {
    CGFloat best = INFINITY;
    NSUInteger found = 0;
    if (on) *on = NO;
    for (NSArray *w in words) {
        CGPoint c[4];
        [self corners:c of:w];
        CGPoint a = mix(c[0], c[3], .5), b = mix(c[1], c[2], .5);
        CGFloat dx = b.x - a.x, dy = b.y - a.y, wide = MAX(hypot(dx, dy), 1),
                high = MAX(hypot(c[3].x - c[0].x, c[3].y - c[0].y), 1);
        // Sooner far along the same line than on another
        CGFloat along = ((p.x - a.x) * dx + (p.y - a.y) * dy) / wide,
                off = fabs((p.x - a.x) * dy - (p.y - a.y) * dx) / wide,
                beside = along < 0      ? -along
                         : along > wide ? along - wide
                                        : 0,
                far = beside + MAX(0, off - high / 2) * 4;
        if (far >= best) continue;
        NSUInteger n = [((VKWKTextInfo *)w[0]).string length], start = [w[2] unsignedIntegerValue];
        best = far;
        found = start + (NSUInteger)llround(MIN(MAX(along / wide, 0), 1) * n);
        if (whole) *whole = NSMakeRange(start, n);
        if (on) *on = beside < high * .3 && off < high * .7;
    }
    return found;
}

- (void)select:(NSUInteger)a to:(NSUInteger)b {
    // WebKit watches it to pass on the focus
    BOOL some = a != b;
    from = MIN(a, b);
    to = MAX(a, b);
    if (some != self.hasActiveTextSelection) self.hasActiveTextSelection = some;
    [self setNeedsDisplay:YES];
}

// The film goes on: the page has the keys again
- (void)removeFromSuperview {
    [self select:0 to:0];
    if (self.window.firstResponder == self) [self.window makeFirstResponder:self.superview];
    [super removeFromSuperview];
}

- (BOOL)interactableItemExistsAtPoint:(CGPoint)p {
    BOOL on;
    [self letterAt:p on:&on word:NULL];
    return on;
}

- (NSView *)hitTest:(NSPoint)p {
    NSPoint q = [self convertPoint:p fromView:self.superview];
    return to > from && NSPointInRect(q, self.bounds) || [self interactableItemExistsAtPoint:q] ? self : nil;
}

- (void)mouseDown:(NSEvent *)e {
    BOOL on;
    NSRange word = {0, 0};
    first = last = [self letterAt:[self convertPoint:e.locationInWindow fromView:nil] on:&on word:&word];
    [self.window makeFirstResponder:self];
    if (on && e.clickCount > 1) {
        first = word.location;
        last = NSMaxRange(word);
    }
    [self select:first to:last];
}

- (void)mouseDragged:(NSEvent *)e {
    last = [self letterAt:[self convertPoint:e.locationInWindow fromView:nil] on:NULL word:NULL];
    [self select:first to:last];
}

- (void)mouseUp:(NSEvent *)e {
}

- (void)resetCursorRects {
    for (NSArray *w in words) {
        CGPoint c[4];
        [self corners:c of:w];
        CGFloat l = MIN(c[0].x, c[3].x), t = MIN(c[0].y, c[1].y);
        [self addCursorRect:NSMakeRect(l, t, MAX(c[1].x, c[2].x) - l, MAX(c[2].y, c[3].y) - t)
                     cursor:[NSCursor IBeamCursor]];
    }
}

- (void)selectAll:(id)sender {
    [self select:0 to:text.length];
}

- (void)copy:(id)sender {
    if (to <= from) return;
    NSPasteboard *b = [NSPasteboard generalPasteboard];
    [b declareTypes:@[ NSPasteboardTypeString ] owner:nil];
    [b setString:[text substringWithRange:NSMakeRange(from, to - from)] forType:NSPasteboardTypeString];
}

- (BOOL)validateMenuItem:(NSMenuItem *)i {
    return i.action == @selector(copy:) ? to > from : [self respondsToSelector:i.action];
}

- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)i {
    return i.action == @selector(copy:) ? to > from : [self respondsToSelector:i.action];
}

- (NSMenu *)menuForEvent:(NSEvent *)e {
    NSMenu *m = [[[NSMenu alloc] initWithTitle:@""] autorelease];
    [m addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""].target = self;
    [m addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@""].target = self;
    return m;
}

- (void)drawRect:(NSRect)dirty {
    [[[NSColor selectedTextBackgroundColor] colorWithAlphaComponent:.5] set];
    for (NSUInteger i = 0; i < words.count; i++) {
        NSArray *w = words[i], *next = i + 1 < words.count ? words[i + 1] : nil;
        NSUInteger start = [w[2] unsignedIntegerValue], n = [((VKWKTextInfo *)w[0]).string length],
                   a = MAX(from, start), b = MIN(to, start + n);
        if (a >= b) continue;
        CGPoint c[4], d[4];
        [self corners:c of:w];
        CGFloat s = (CGFloat)(a - start) / n, t = (CGFloat)(b - start) / n;
        NSBezierPath *p = [NSBezierPath bezierPath];
        // With the space after it
        if (next && next[1] == w[1] && to > [next[2] unsignedIntegerValue]) {
            [self corners:d of:next];
            c[1] = d[0];
            c[2] = d[3];
        }
        [p moveToPoint:mix(c[0], c[1], s)];
        [p lineToPoint:mix(c[0], c[1], t)];
        [p lineToPoint:mix(c[3], c[2], t)];
        [p lineToPoint:mix(c[3], c[2], s)];
        [p closePath];
        [p fill];
    }
}

- (void)dealloc {
    [_analysis release];
    [text release];
    [words release];
    [super dealloc];
}

@end
