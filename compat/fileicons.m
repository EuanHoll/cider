// The icon of a file: a white page with a folded corner that says what kind it is, as on macOS. Darling has pictures
// of other programs for a few kinds, some with a grey box around them. Folders, disks and programs keep theirs.
#import "sow.h"

@interface NSObject (SOWKinds)
+ (id)typeWithIdentifier:(NSString *)i;
+ (id)typeWithFilenameExtension:(NSString *)e;
- (NSString *)preferredFilenameExtension;
- (BOOL)conformsToType:(id)t;
@end

static NSImage *page(NSString *kind) {
    NSImage *i = [NSImage
         imageWithSize:NSMakeSize(32, 32)
               flipped:NO
        drawingHandler:^BOOL(NSRect r) {
            CGFloat k = NSWidth(r) / 32, l = 4.5 * k, b = 1.5 * k, w = 23 * k, h = 29 * k, f = 7.5 * k, c = 2 * k,
                    R = l + w, T = b + h;
            NSBezierPath *p = [NSBezierPath bezierPath];
            [p moveToPoint:NSMakePoint(l + c, b)];
            [p lineToPoint:NSMakePoint(R - c, b)];
            [p curveToPoint:NSMakePoint(R, b + c)
                controlPoint1:NSMakePoint(R - c / 2, b)
                controlPoint2:NSMakePoint(R, b + c / 2)];
            [p lineToPoint:NSMakePoint(R, T - f)];
            [p lineToPoint:NSMakePoint(R - f, T)];
            [p lineToPoint:NSMakePoint(l + c, T)];
            [p curveToPoint:NSMakePoint(l, T - c)
                controlPoint1:NSMakePoint(l + c / 2, T)
                controlPoint2:NSMakePoint(l, T - c / 2)];
            [p lineToPoint:NSMakePoint(l, b + c)];
            [p curveToPoint:NSMakePoint(l + c, b)
                controlPoint1:NSMakePoint(l, b + c / 2)
                controlPoint2:NSMakePoint(l + c / 2, b)];
            [p closePath];
            [[NSColor whiteColor] setFill];
            [p fill];
            [[NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:0.28] setStroke];
            p.lineWidth = MAX(0.5, 0.75 * k);
            [p stroke];
            NSBezierPath *q = [NSBezierPath bezierPath];
            [q moveToPoint:NSMakePoint(R - f, T)];
            [q lineToPoint:NSMakePoint(R - f, T - f + c / 2)];
            [q curveToPoint:NSMakePoint(R - f + c / 2, T - f)
                controlPoint1:NSMakePoint(R - f, T - f + c / 4)
                controlPoint2:NSMakePoint(R - f + c / 4, T - f)];
            [q lineToPoint:NSMakePoint(R, T - f)];
            [q closePath];
            [[NSColor colorWithSRGBRed:0.9 green:0.9 blue:0.91 alpha:1] setFill];
            [q fill];
            q.lineWidth = p.lineWidth;
            [q stroke];
            if (kind.length && kind.length < 6) {
                NSString *t = kind.uppercaseString;
                CGFloat size = 8 * k;
                NSDictionary *a = nil;
                NSSize z = NSZeroSize;
                do {
                    a = @{
                        NSFontAttributeName : [NSFont systemFontOfSize:size weight:NSFontWeightSemibold],
                        NSForegroundColorAttributeName : [NSColor colorWithSRGBRed:0.45 green:0.45 blue:0.47 alpha:1]
                    };
                    z = [t sizeWithAttributes:a];
                    size -= 0.5 * k;
                } while (z.width > w - 3 * k && size > 3 * k);
                [t drawAtPoint:NSMakePoint(l + (w - z.width) / 2, b + 2.5 * k) withAttributes:a];
            }
            return YES;
        }];
    return i;
}

static NSImage *(*old_icon)(NSWorkspace *, SEL, NSString *);

static NSImage *icon(NSWorkspace *self, SEL s, NSString *type) {
    if (!type.length || [type hasPrefix:@"'"]) return old_icon(self, s, type);
    static NSMutableDictionary *made;
    @synchronized([NSWorkspace class]) {
        if (!made) made = [NSMutableDictionary new];
        NSImage *i = made[type];
        if (i) return i;
    }
    Class types = objc_getClass("UTType");
    id t = [types typeWithIdentifier:type];
    NSString *kind = t ? [t preferredFilenameExtension] : type;
    if (!t) t = [types typeWithFilenameExtension:type];
    for (NSString *n in @[ @"public.directory", @"public.volume", @"com.apple.application", @"public.disk-image" ])
        if ([t conformsToType:[types typeWithIdentifier:n]]) return old_icon(self, s, type);
    NSImage *i = page(kind);
    if (i) {
        @synchronized([NSWorkspace class]) {
            made[type] = i;
        }
    }
    return i ?: old_icon(self, s, type);
}

__attribute__((constructor)) static void start(void) {
    Method m = class_getInstanceMethod(objc_getClass("MacWorkspace"), @selector(iconForFileType:));
    if (m) old_icon = (void *)method_setImplementation(m, (IMP)icon);
}
