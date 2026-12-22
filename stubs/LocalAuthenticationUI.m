// The Touch ID control in the locked Passwords pane. A PC has none, so it is an empty view: without any view Safari's own controller
// asks for one for ever.
@interface NSObject (LAUI) + (id)alloc; - (id)init; - (void)setView:(NSView *)v; @end
@interface LAUIAuthenticationViewController : NSViewController @end
@implementation LAUIAuthenticationViewController
- (id)initWithMechanisms:(id)mechanisms { return [self init]; }
- (void)loadView { [self setView:[[NSView alloc] init]]; }
+ (BOOL)resolveInstanceMethod:(SEL)s { return gapResolve((Class)self, s, '-'); }
@end
