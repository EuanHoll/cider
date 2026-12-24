// The small pictures in the list under the address field (a magnifying glass, a globe, a clock on a grey tile).
// Safari's are SwiftUI views, one in each row, told again after every letter that nothing about them has changed;
// each took 5 to 10 ms of Darling's SwiftUI for a tile and a symbol, came half a second late, and stayed black on the
// blue row. These are plain views with the same tile, that draw once.
#import "sow.h"

@interface NSImage (Tint)
- (void)_drawTemplateInRect:(NSRect)r color:(NSColor *)c fraction:(CGFloat)f;
@end

@interface SOWListIcon : NSView {
@public
    NSString *symbol;
    BOOL chosen;
    double offset;
}
@end

@implementation SOWListIcon

- (void)drawRect:(NSRect)r {
    static NSCache *images;
    if (!images) images = [NSCache new];
    NSRect b = self.bounds;
    [chosen ? [NSColor colorWithWhite:1 alpha:0.2]
            : [NSColor colorWithSRGBRed:120 / 255. green:120 / 255. blue:128 / 255. alpha:0.12] set];
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:7 yRadius:7] fill];
    if (!symbol.length) return;
    NSImage *i = [images objectForKey:symbol];
    if (!i &&
        (i = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil]
             imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:13
                                                                                          weight:NSFontWeightRegular]]))
        [images setObject:i forKey:symbol];
    NSSize s = i.size;
    [i _drawTemplateInRect:NSMakeRect(round(NSMidX(b) - s.width / 2), round(NSMidY(b) - s.height / 2 - offset), s.width,
                                      s.height)
                     color:chosen ? NSColor.whiteColor : NSColor.secondaryLabelColor
                  fraction:1];
}

// The row takes the mouse
- (NSView *)hitTest:(NSPoint)p {
    return nil;
}

- (void)dealloc {
    [symbol release];
    [super dealloc];
}

@end

static char key;

static SOWListIcon *icon(id self) { return objc_getAssociatedObject(self, &key); }

static id make(id self, SEL s, NSString *name) {
    self = ((id (*)(id, SEL))[NSObject instanceMethodForSelector:@selector(init)])(self, @selector(init));
    SOWListIcon *v = [[SOWListIcon alloc] initWithFrame:NSMakeRect(0, 0, 28, 28)];
    v->symbol = [name copy];
    objc_setAssociatedObject(self, &key, v, OBJC_ASSOCIATION_RETAIN);
    [v release];
    return self;
}

static id plain(id self, SEL s) { return make(self, s, nil); }

static NSView *view(id self, SEL s) { return icon(self); }

static NSString *symbolName(id self, SEL s) { return icon(self)->symbol; }

static void setSymbolName(id self, SEL s, NSString *name) {
    SOWListIcon *v = icon(self);
    if (v->symbol == name || [v->symbol isEqual:name]) return;
    [v->symbol release];
    v->symbol = [name copy];
    [v setNeedsDisplay:YES];
}

static BOOL highlighted(id self, SEL s) { return icon(self)->chosen; }

static void setHighlighted(id self, SEL s, BOOL on) {
    SOWListIcon *v = icon(self);
    if (v->chosen != on) {
        v->chosen = on;
        [v setNeedsDisplay:YES];
    }
}

static double symbolOffset(id self, SEL s) { return icon(self)->offset; }

static void setSymbolOffset(id self, SEL s, double to) {
    SOWListIcon *v = icon(self);
    if (v->offset != to) {
        v->offset = to;
        [v setNeedsDisplay:YES];
    }
}

__attribute__((constructor)) static void install(void) {
    Class c = getenv("SOW_SERVICE") || getenv("SOW_LISTICONS")
                  ? Nil
                  : objc_getClass("WBSCompletionListIconHostingController");
    if (!c) return;
#define SET(name, f)                                                   \
    do {                                                               \
        Method m = class_getInstanceMethod(c, sel_registerName(name)); \
        if (m) method_setImplementation(m, (IMP)f);                    \
    } while (0)
    SET("initWithSymbolName:", make);
    if (class_getInstanceMethod(c, @selector(init)) != class_getInstanceMethod([NSObject class], @selector(init)))
        SET("init", plain);
    SET("view", view);
    SET("symbolName", symbolName);
    SET("setSymbolName:", setSymbolName);
    SET("isHighlighted", highlighted);
    SET("setIsHighlighted:", setHighlighted);
    SET("symbolOffset", symbolOffset);
    SET("setSymbolOffset:", setSymbolOffset);
}
