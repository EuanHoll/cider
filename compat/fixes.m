// Methods Darling has that behave differently from Apple's: replaced here, each calling the original where it can.
#import "fixes.h"

// No image makes no representation, instead of a crash.
static id (*old_repWithImage)(id, SEL, CGImageRef);

static id repWithImage(id self, SEL s, CGImageRef image) {
    if (image) return old_repWithImage(self, s, image);
    [self release];
    return nil;
}

static id (*old_imageWithImage)(id, SEL, CGImageRef, NSSize);

static id imageWithImage(id self, SEL s, CGImageRef image, NSSize size) {
    return image ? old_imageWithImage(self, s, image, size) : [self initWithSize:size];
}

// While a window changes its first responder, views ask it which one is next and whether a click caused it.
static id next;
static BOOL byMouse;
static BOOL (*old_makeFirst)(NSWindow *, SEL, id);

static BOOL makeFirst(NSWindow *self, SEL s, id r) {
    id was = next;
    BOOL wasMouse = byMouse;
    next = r ?: self;
    byMouse = [NSApp currentEvent].type == NSEventTypeLeftMouseDown;
    BOOL done = old_makeFirst(self, s, r);
    next = was;
    byMouse = wasMouse;
    return done;
}

@implementation NSWindow (FirstResponder)

- (id)_newFirstResponderAfterResigning {
    return next;
}

- (BOOL)_makingFirstResponderForMouseDown {
    return byMouse;
}

@end

@implementation NSEvent (Compat)

- (BOOL)_isSynthesizedKeyEvent {
    return NO;
}

@end

// +setCellClass: also counts for the classes that have a +cellClass of their own (NSTextField, NSButton, ...).
static void setCellClass(Class self, SEL s, Class cell) {
    class_replaceMethod(object_getClass((id)self), @selector(cellClass),
                        imp_implementationWithBlock(^Class(id me) { return cell; }), "#@:");
}

// Shortens a string to a width. Safari's own version puts a CTLine together from runs, which Darling's CoreText
// cannot do.
static IMP old_shortened;

static NSString *shortened(NSString *self, SEL _cmd, NSFont *font, CGFloat width, NSLineBreakMode mode) {
    NSDictionary *a = font ? @{NSFontAttributeName : font} : @{};
    if (mode < NSLineBreakByTruncatingHead || [self sizeWithAttributes:a].width <= width) return self;
    NSString *best = @"…";
    NSUInteger low = 0, high = self.length;
    while (low < high) { // the most characters that still fit
        NSUInteger n = (low + high + 1) / 2,
                   head = mode == NSLineBreakByTruncatingHead     ? 0
                          : mode == NSLineBreakByTruncatingMiddle ? (n + 1) / 2
                                                                  : n,
                   tail = n - head;
        if (head) head = [self rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, head)].length;
        NSUInteger from = self.length - tail;
        if (tail) from = [self rangeOfComposedCharacterSequenceAtIndex:from].location;
        NSString *s =
            [NSString stringWithFormat:@"%@…%@", [self substringToIndex:head], [self substringFromIndex:from]];
        if ([s sizeWithAttributes:a].width <= width) {
            best = s;
            low = n;
        } else {
            high = n - 1;
        }
    }
    return best;
}

// Safari puts a page's dialogs (alert, prompt, logins) somewhere else each time, so that nobody is
// tricked into a click. It asks for places beyond the free part of the page as well. A Mac then leaves that wish out;
// Darling's layout made the page higher, or never came to an end. So: above the middle.
@interface NSObject (SOWDialogs)
- (NSView *)dimmingView;
- (NSView *)tabDialogView;
@end
static NSArray *(*old_dialogPlace)(id, SEL, long, double, double);

static NSArray *dialogPlace(id self, SEL s, long place, double top, double away) {
    // The toolbar, which its layout counts twice
    NSWindow *w = [self dimmingView].window;
    double bar = w ? NSHeight(w.contentView.frame) - NSMaxY(w.contentLayoutRect) : 0;
    double most =
        MAX((NSHeight([self dimmingView].bounds) - NSHeight([self tabDialogView].frame)) / 2 - top - bar - 5, 0);
    return old_dialogPlace(self, s, place, top, -fmod(fabs(away), most + 1));
}

// Escape presses the button that waits for it, also from a text field.
static void escape(NSWindow *self, SEL s, id sender) {
    NSEvent *e = [NSApp currentEvent];
    if (e.type == NSKeyDown && e.keyCode == 53) [self performKeyEquivalent:e];
}

// On macOS the new key window is already NSApp's when it is told. Safari's windows look there, and give the focus
// back to the one they find, which here was the previous one: after Settings had been open no other window got the
// keyboard again.
@interface NSApplication (KeyWindow)
- (void)_setKeyWindow:(NSWindow *)w;
@end
static void (*old_becomeKey)(NSWindow *, SEL);

static void becomeKey(NSWindow *self, SEL s) {
    NSWindow *before = [[NSApp.keyWindow retain] autorelease];
    if (before == self) before = nil;
    if (before) [NSApp _setKeyWindow:nil];
    old_becomeKey(self, s);
    [before resignKeyWindow];
}

// Safari's history sends visits and their titles to its service in batches. A title that comes in the same
// millisecond as its visit, as often here, can get lost between two of them ("(no title)" in the History). So it is
// told once more.
@interface NSObject (SOWVisit)
- (NSString *)title;
@end
static void (*old_titled)(id, SEL, id);

static void titled(id self, SEL s, id visit) {
    old_titled(self, s, visit);
    if (![visit title].length) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(),
                   ^{ old_titled(self, s, visit); });
}

__attribute__((constructor)) static void install(void) {
    SOWInstallToolbarItems();
    SOWInstallViews();
    SOWInstallTextFields();
    SOWInstallControllers();
    REPLACE("NSString", "safari_stringWithFont:forWidth:lineBreakMode:", shortened);
    REPLACE("Window", "becomeKeyWindow", becomeKey);
    REPLACE("NSBitmapImageRep", "initWithCGImage:", repWithImage);
    REPLACE("NSImage", "initWithCGImage:size:", imageWithImage);
    method_setImplementation(class_getClassMethod([NSControl class], @selector(setCellClass:)), (IMP)setCellClass);
    REPLACE("NSWindow", "makeFirstResponder:", makeFirst);
    {
        Method m = class_getInstanceMethod([NSWindow class], @selector(cancelOperation:));
        if (m) method_setImplementation(m, (IMP)escape);
    }
    REPLACE("TabDialogInstaller",
            "_dialogPlacementConstraintsForPlacement:verticalOffset:additionalOffsetToAvoidClickJacking:", dialogPlace);
    REPLACE("WBSHistoryServiceStore", "visitTitleWasUpdated:", titled);
}
