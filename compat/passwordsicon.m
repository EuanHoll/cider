// The icon of the Mac's Passwords app, which Safari shows beside a saved account and on the question whether to save
// one. There is no such app here, so the icon it got was that of an empty document. This is a drawing of our own: a
// key on a white tile.
#import "sow.h"
#include <objc/runtime.h>

static NSImage *key(void) {
    static NSImage *i;
    if (i) return i;
    i = [[NSImage imageWithSize:NSMakeSize(64, 64)
                        flipped:NO
                 drawingHandler:^BOOL(NSRect r) {
                     CGFloat u = r.size.width / 64;
                     NSAffineTransform *t = [NSAffineTransform transform];
                     [t translateXBy:r.origin.x yBy:r.origin.y];
                     [t scaleBy:u];
                     [NSGraphicsContext saveGraphicsState];
                     [t concat];
                     NSBezierPath *tile = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(5, 5, 54, 54)
                                                                          xRadius:13
                                                                          yRadius:13];
                     [[NSColor colorWithSRGBRed:.99 green:.99 blue:1 alpha:1] setFill];
                     [tile fill];
                     [[NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:.16] setStroke];
                     tile.lineWidth = 1;
                     [tile stroke];
                     [[NSColor colorWithSRGBRed:.04 green:.48 blue:1 alpha:1] setFill];
                     NSBezierPath *k = [NSBezierPath bezierPath];
                     k.windingRule = NSWindingRuleEvenOdd;
                     [k appendBezierPathWithOvalInRect:NSMakeRect(21, 31, 22, 22)];
                     [k appendBezierPathWithOvalInRect:NSMakeRect(28.5, 42.5, 7, 7)];
                     [k fill];
                     NSBezierPath *b = [NSBezierPath bezierPath];
                     [b moveToPoint:NSMakePoint(29, 33)];
                     [b lineToPoint:NSMakePoint(29, 14)];
                     [b lineToPoint:NSMakePoint(32.5, 10.5)];
                     [b lineToPoint:NSMakePoint(38, 16)];
                     [b lineToPoint:NSMakePoint(35, 19)];
                     [b lineToPoint:NSMakePoint(38, 22)];
                     [b lineToPoint:NSMakePoint(35, 25)];
                     [b lineToPoint:NSMakePoint(35, 33)];
                     [b closePath];
                     [b fill];
                     [NSGraphicsContext restoreGraphicsState];
                     return YES;
                 }] retain];
    return i;
}

static id (*old)(id, SEL, NSString *);

static id icon(id self, SEL s, NSString *path) { return path.length ? old(self, s, path) : key(); }

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE")) return;
    Method m = class_getInstanceMethod(objc_getClass("MacWorkspace"), @selector(iconForFile:));
    if (m) old = (void *)method_setImplementation(m, (IMP)icon);
}
