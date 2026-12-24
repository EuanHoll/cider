// SF Symbols by their names, drawn from the icons tools/symbols.py prepared (Darling knows only a few dozen names).
#import "sow.h"

@interface NSImageSymbolConfiguration (Private)
- (CGFloat)_placeholderSide;
@end

@interface NSAssetCatalog : NSObject
+ (id)catalogForBundle:(NSBundle *)b;
- (NSImage *)imageNamed:(NSString *)name;
@end

// "N M 1 2 L 3 4 …" of an icon
static NSString *lines(NSString *name) {
    static NSDictionary *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *d = [NSMutableDictionary new];
        for (NSString *l in [[NSString stringWithContentsOfFile:@"/usr/local/share/safari-on-windows/symbols.txt"
                                                       encoding:NSUTF8StringEncoding
                                                          error:0] componentsSeparatedByString:@"\n"]) {
            NSRange space = [l rangeOfString:@" "];
            if (space.length && ![l hasPrefix:@"#"])
                d[[l substringToIndex:space.location]] = [l substringFromIndex:space.location + 1];
        }
        all = d;
    });
    return all[name];
}

// Apple's name for an icon that is called something else, or for one that is close to it.
static NSString *iconName(NSString *name) {
    static NSDictionary *others;
    if (!others) {
        others = [@{
            @"sidebar.leading" : @"sidebar_left",
            @"sidebar.trailing" : @"sidebar_right",
            @"square.and.arrow.up" : @"square_arrow_up",
            @"square.and.arrow.down" : @"square_arrow_down",
            @"chevron.backward" : @"chevron_left",
            @"chevron.forward" : @"chevron_right",
            @"magnifyingglass" : @"search",
            @"gearshape" : @"gear_alt",
            @"gearshape.fill" : @"gear_alt_fill",
            @"gear" : @"gear_alt",
            @"character.book.closed" : @"book",
            @"trash.fill" : @"trash_fill",
            @"hand.raised" : @"hand_raised",
            @"puzzlepiece.extension" : @"cube_box",
            @"puzzlepiece.extension.fill" : @"cube_box_fill",
            @"key.fill" : @"lock_fill",
            @"network" : @"globe",
            @"safari" : @"compass",
            @"safari.fill" : @"compass_fill",
        } retain];
    }
    NSString *r = others[name] ?: [name stringByReplacingOccurrencesOfString:@"." withString:@"_"];
    for (NSString *n = r;;) { // "x.badge.plus" without its badge, "x.fill" without its fill, rather than nothing
        if (lines(n)) return n;
        NSRange cut = [n rangeOfString:@"_" options:NSBackwardsSearch];
        if (!cut.length) return nil;
        NSString *last = [n substringFromIndex:cut.location + 1];
        if (![@[
                @"fill", @"badge", @"plus", @"rtl", @"minus", @"slash", @"checkmark", @"xmark", @"ellipsis", @"circle",
                @"square"
            ] containsObject:last])
            return nil;
        n = [n substringToIndex:cut.location];
    }
}

// In a 56 x 56 box, y up
static NSBezierPath *path(NSString *icon) {
    static NSCache *cache;
    if (!cache) cache = [NSCache new];
    NSBezierPath *p = [cache objectForKey:icon];
    if (p) return p;
    p = [NSBezierPath bezierPath];
    NSScanner *s = [NSScanner scannerWithString:lines(icon)];
    NSString *word;
    [s scanString:@"E" intoString:&word] ? [p setWindingRule:NSEvenOddWindingRule]
                                         : [s scanString:@"N" intoString:&word];
    while ([s scanCharactersFromSet:[NSCharacterSet uppercaseLetterCharacterSet] intoString:&word]) {
        double v[6];
        int n = 0;
        while (n < 6 && [s scanDouble:&v[n]]) {
            if (n & 1) v[n] = 56 - v[n];
            n++;
            if (n == 2 && ![word isEqual:@"C"]) break;
        }
        if ([word isEqual:@"M"]) {
            [p moveToPoint:NSMakePoint(v[0], v[1])];
        } else if ([word isEqual:@"L"]) {
            [p lineToPoint:NSMakePoint(v[0], v[1])];
        } else if ([word isEqual:@"C"]) {
            [p curveToPoint:NSMakePoint(v[4], v[5])
                controlPoint1:NSMakePoint(v[0], v[1])
                controlPoint2:NSMakePoint(v[2], v[3])];
        } else {
            [p closePath];
        }
    }
    [cache setObject:p forKey:icon];
    return p;
}

static char symbolKey, capitalKey;
static NSImage *(*oldNamed)(id, SEL, NSString *, NSString *, NSImageSymbolConfiguration *);

static NSImage *named(id self, SEL s, NSString *name, NSString *description, NSImageSymbolConfiguration *c) {
    NSString *icon = name.length ? iconName(name) : nil;
    CGFloat side = [c ?: [NSImageSymbolConfiguration configurationWithScale:NSImageSymbolScaleMedium] _placeholderSide];
    NSNumber *capital = @(side * .54);
    if (!icon) {
        NSImage *i = oldNamed(self, s, name, description, c);
        static NSMutableSet *said;
        if (!said) said = [NSMutableSet new];
        if (name.length && getenv("SOW_LOG") && ![said containsObject:name]) {
            [said addObject:name];
            fprintf(stderr, "[symbol] %s %s\n", i ? "Darling's" : "missing", name.UTF8String);
        }
        if (i) objc_setAssociatedObject(i, &capitalKey, capital, OBJC_ASSOCIATION_RETAIN);
        return i;
    }
    NSBezierPath *p = path(icon);
    NSRect box = p.bounds;
    CGFloat scale = side / 56 * 1.1;
    NSSize size = {ceil(NSWidth(box) * scale) + 1, ceil(NSHeight(box) * scale) + 1};
    NSImage *i = [NSImage imageWithSize:size
                                flipped:NO
                         drawingHandler:^BOOL(NSRect r) {
                             CGFloat fit = MIN((NSWidth(r)) / size.width, NSHeight(r) / size.height) * scale;
                             NSAffineTransform *t = [NSAffineTransform transform];
                             [t translateXBy:NSMidX(r) yBy:NSMidY(r)];
                             [t scaleBy:fit];
                             [t translateXBy:-NSMidX(box) yBy:-NSMidY(box)];
                             [[NSColor blackColor] set];
                             [[t transformBezierPath:p] fill];
                             return YES;
                         }];
    [i setTemplate:YES];
    i.accessibilityDescription = description;
    objc_setAssociatedObject(i, &symbolKey, name, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(i, &capitalKey, capital, OBJC_ASSOCIATION_RETAIN);
    return i;
}

static NSImage *(*oldConfigured)(NSImage *, SEL, NSImageSymbolConfiguration *);

static NSImage *configured(NSImage *self, SEL s, NSImageSymbolConfiguration *c) {
    NSString *name = objc_getAssociatedObject(self, &symbolKey);
    return name ? named([NSImage class], @selector(_systemSymbolImageNamed:description:configuration:), name,
                        self.accessibilityDescription, c)
                : oldConfigured(self, s, c);
}

@implementation NSImage (Symbols)

+ (NSImage *)imageWithSymbolName:(NSString *)name bundle:(NSBundle *)b variableValue:(double)v {
    NSImage *i = [[objc_getClass("NSAssetCatalog") catalogForBundle:b ?: [NSBundle mainBundle]] imageNamed:name];
    [i setTemplate:YES];
    if (i) objc_setAssociatedObject(i, &capitalKey, @9.2, OBJC_ASSOCIATION_RETAIN);
    return i;
}

@end

// A symbol's middle is that of a capital letter beside it, so the line it stands on is above its lower edge. Rows
// lined up by their text had each icon, and its check box, at another height.
@implementation NSImageView (SymbolBaseline)

- (CGFloat)lastBaselineOffsetFromBottom {
    NSNumber *capital = self.image ? objc_getAssociatedObject(self.image, &capitalKey) : nil;
    return capital ? round((self.intrinsicContentSize.height - capital.doubleValue) / 2) : 0;
}

- (CGFloat)firstBaselineOffsetFromTop {
    CGFloat below = self.lastBaselineOffsetFromBottom;
    return below ? self.intrinsicContentSize.height - below : 0;
}

@end

__attribute__((constructor)) static void SOWInstallSymbols(void) {
    if (access("/usr/local/share/safari-on-windows/symbols.txt", R_OK)) return;
    Method m = class_getClassMethod([NSImage class], @selector(_systemSymbolImageNamed:description:configuration:));
    if (m) oldNamed = (void *)method_setImplementation(m, (IMP)named);
    m = class_getInstanceMethod([NSImage class], @selector(imageWithSymbolConfiguration:));
    if (m) oldConfigured = (void *)method_setImplementation(m, (IMP)configured);
}
