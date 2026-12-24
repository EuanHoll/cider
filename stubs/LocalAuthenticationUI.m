// The Touch ID control in the locked Passwords pane. A PC has none, so its view says so.
// Without any view Safari's own controller asks for one for ever.
@interface NSObject (LAUI)
+ (id)alloc;
- (id)init;
- (void)setView:(NSView *)v;
- (void)setTranslatesAutoresizingMaskIntoConstraints:(signed char)on;
@end

@interface NSTextField : NSView
+ (id)labelWithString:(id)s;
@end

@interface LAUIAuthenticationViewController : NSViewController
@end

@implementation LAUIAuthenticationViewController

- (id)initWithMechanisms:(id)mechanisms {
    return [self init];
}

- (void)loadView {
    NSView *v = [NSTextField labelWithString:@"Unlocking isn’t available on this computer."];
    [v setTranslatesAutoresizingMaskIntoConstraints:0];
    [self setView:v];
}

+ (BOOL)resolveInstanceMethod:(SEL)s {
    return gapResolve((Class)self, s, '-');
}

@end
