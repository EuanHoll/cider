// Find on page says how many matches there are. Safari works the text out ("1 of 91 matches"), but the bar it chooses
// here has no field for it.
#import "sow.h"
#import <objc/runtime.h>

@interface NSObject (SOWFind)
- (NSView *)searchField;
@end
static char fieldKey;
static void (*old_awake)(id, SEL), (*old_status)(id, SEL, NSString *);

static void awake(id self, SEL s) {
    old_awake(self, s);
    NSView *field = [self searchField];
    NSStackView *row = (id)field.superview;
    if (![row isKindOfClass:[NSStackView class]]) return;
    // Not in the bar that has a field for the status already
    if ([self respondsToSelector:sel_registerName("statusField")] &&
        [self performSelector:sel_registerName("statusField")])
        return;
    NSUInteger at = [row.arrangedSubviews indexOfObject:field];
    if (at == NSNotFound) return;
    NSTextField *f = [NSTextField labelWithString:@""];
    f.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    f.textColor = [NSColor secondaryLabelColor];
    f.alignment = NSRightTextAlignment;
    [f setContentHuggingPriority:750 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [f setContentCompressionResistancePriority:760 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row insertArrangedSubview:f atIndex:at];
    [f.widthAnchor constraintGreaterThanOrEqualToConstant:104].active = YES;
    objc_setAssociatedObject(self, &fieldKey, f, OBJC_ASSOCIATION_RETAIN);
}

static void status(id self, SEL s, NSString *text) {
    old_status(self, s, text);
    [(NSTextField *)objc_getAssociatedObject(self, &fieldKey) setStringValue:text ?: @""];
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("FindBanner");
    Method a = class_getInstanceMethod(c, @selector(awakeFromNib)),
           t = class_getInstanceMethod(c, sel_registerName("_setStatus:"));
    if (!a || !t || ![c instancesRespondToSelector:@selector(searchField)]) return;
    old_awake = (void *)method_setImplementation(a, (IMP)awake);
    old_status = (void *)method_setImplementation(t, (IMP)status);
}
