// -updateViewConstraints of view controllers.
#import "sow.h"

// Darling never asks a controller for its view's constraints. The history and the bookmarks lay themselves out there,
// below the window's bars.
static void (*old_updateTree)(NSView *, SEL);

static void updateTree(NSView *self, SEL s) {
    if (self.needsUpdateConstraints) {
        id c = self.nextResponder;
        static IMP none;
        if (!none) none = class_getMethodImplementation([NSViewController class], @selector(updateViewConstraints));
        if ([c isKindOfClass:[NSViewController class]] &&
            class_getMethodImplementation(object_getClass(c), @selector(updateViewConstraints)) != none &&
            [c isViewLoaded] && [c view] == self)
            [c updateViewConstraints];
    }
    old_updateTree(self, s);
}

__attribute__((constructor)) static void installTree(void) {
    REPLACE("NSView", "updateConstraintsForSubtreeIfNeeded", updateTree);
}
