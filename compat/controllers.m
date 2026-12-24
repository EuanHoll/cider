// View controllers as on macOS: their nibs, and when they hear that their view has loaded.
#import "fixes.h"

// A new collection view item has its view, and so everything its viewDidLoad sets up, before it is handed out to be
// filled.
static id (*old_makeItem)(id, SEL, id, id);

static id makeItem(id self, SEL s, id identifier, NSIndexPath *path) {
    NSCollectionViewItem *item = old_makeItem(self, s, identifier, path);
    [item view];
    return item;
}

// A view controller that names no nib uses the one named after its class, from the app or from its framework. Without
// one it gets an empty view instead of an exception.
static void (*old_loadView)(id, SEL);

static void loadView(NSViewController *self, SEL s) {
    if (self.nibName) {
        // Safari's own classes name its framework for nibs that are in the app
        NSBundle *app = [NSBundle mainBundle];
        if (![self.nibBundle ?: app pathForResource:self.nibName ofType:@"nib"] && [app pathForResource:self.nibName
                                                                                                 ofType:@"nib"])
            object_setIvar(self, class_getInstanceVariable([NSViewController class], "_nibBundle"), [app retain]);
        // Darling's spelling panel has no nib. WebKit asks for the panel for each menu shortcut on a page; the
        // exception ended Ctrl+R, Ctrl+M and others.
        if ([self isKindOfClass:objc_getClass("NSSpellingViewController")]) {
            self.view = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 200)] autorelease];
            return;
        }
        return old_loadView(self, s);
    }
    for (Class c = [self class]; c && c != [NSViewController class]; c = [c superclass]) {
        NSString *name = [NSStringFromClass(c) componentsSeparatedByString:@"."].lastObject;
        for (NSBundle *b in @[ self.nibBundle ?: [NSBundle mainBundle], [NSBundle bundleForClass:c] ])
            if ([b pathForResource:name ofType:@"nib"] && [b loadNibNamed:name owner:self topLevelObjects:nil]) return;
    }
    self.view = [[NSView new] autorelease];
}

// A view controller that is itself an object in a nib, with its view connected there, is told that the view has
// loaded.
static int loadingKey;
static char loadedKey;
static NSView *(*old_controllerView)(id, SEL);

static NSView *controllerView(NSViewController *self, SEL s) {
    if (self.isViewLoaded) return old_controllerView(self, s);
    // Now viewDidLoad comes from the old -view
    objc_setAssociatedObject(self, &loadingKey, @YES, OBJC_ASSOCIATION_RETAIN);
    NSView *v = old_controllerView(self, s);
    objc_setAssociatedObject(self, &loadingKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (v) objc_setAssociatedObject(self, &loadedKey, @YES, OBJC_ASSOCIATION_RETAIN);
    return v;
}

@interface NSViewController (SOWAwake)
@end

@implementation NSViewController (SOWAwake)

// Comes again with each nib it owns, also those of a table's cells: every row in the sidebar made Safari set up and
// reload the whole list
- (void)awakeFromNib {
    [super awakeFromNib];
    if (!self.isViewLoaded || objc_getAssociatedObject(self, &loadingKey) || objc_getAssociatedObject(self, &loadedKey))
        return;
    objc_setAssociatedObject(self, &loadedKey, @YES, OBJC_ASSOCIATION_RETAIN);
    [self viewDidLoad];
}

@end

void SOWInstallControllers(void) {
    REPLACE("NSCollectionView", "makeItemWithIdentifier:forIndexPath:", makeItem);
    REPLACE("NSViewController", "loadView", loadView);
    REPLACE("NSViewController", "view", controllerView);
}
