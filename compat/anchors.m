// The distance between two anchors as a dimension of its own, which Darling doesn't have: the width or height of a
// guide between them.
#import "sow.h"
#import <AppKit/NSLayoutGuide.h>

@interface NSLayoutAnchor (Offset)
- (id)item;
@end

static id offset(NSLayoutAnchor *self, SEL s, NSLayoutAnchor *other) {
    BOOL x = [self isKindOfClass:[NSLayoutXAxisAnchor class]];
    id item = self.item;
    NSLayoutGuide *g = [[[NSLayoutGuide alloc] init] autorelease];
    [[item isKindOfClass:[NSLayoutGuide class]] ? [item owningView] : item addLayoutGuide:g];
    NSArray *between = @[
        [(id)(x ? (id)g.leftAnchor : (id)g.topAnchor) constraintEqualToAnchor:self],
        [(id)(x ? (id)g.rightAnchor : (id)g.bottomAnchor) constraintEqualToAnchor:other]
    ];
    // The views may only get into the same window later.
    void (^connect)(void) = ^{
        for (NSLayoutConstraint *c in between) {
            @try {
                if (!c.active) c.active = YES;
            } @catch (id e) {}
        }
    };
    connect();
    dispatch_async(dispatch_get_main_queue(), connect);
    return x ? g.widthAnchor : g.heightAnchor;
}

__attribute__((constructor)) static void install(void) {
    SEL s = sel_registerName("anchorWithOffsetToAnchor:");
    class_addMethod(objc_getClass("NSLayoutXAxisAnchor"), s, (IMP)offset, "@@:@");
    class_addMethod(objc_getClass("NSLayoutYAxisAnchor"), s, (IMP)offset, "@@:@");
}
