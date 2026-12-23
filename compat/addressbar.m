// Return in the address bar opens what is typed if that is an address. Safari preselects Google's suggestion with the same text as soon as it
// comes in, which would search for "en.wikipedia.org" instead of going there.
#import "sow.h"
#import <objc/runtime.h>
#include <dlfcn.h>

static BOOL isAddress(NSString *t) {
    if (!t.length || [t rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]].length) return NO;
    if ([t rangeOfString:@"://"].length) return YES;
    NSString *host = [[[t componentsSeparatedByString:@"/"].firstObject componentsSeparatedByString:@":"].firstObject lowercaseString];
    if ([host isEqual:@"localhost"]) return YES;
    static const char *(*topLevel)(const char *);
    if (!topLevel) topLevel = dlsym(RTLD_DEFAULT, "_CFHostGetTopLevelDomain");
    NSArray *parts = [host componentsSeparatedByString:@"."];
    if (parts.count < 2 || [parts containsObject:@""] || !topLevel) return NO;
    if (parts.count == 4 && ![host rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]].length) return YES;
    const char *h = host.UTF8String, *top = topLevel(h);
    return top && top != h;
}
static NSTextView *editor(NSWindow *w) { NSTextView *t = (id)w.firstResponder; return [t isKindOfClass:[NSTextView class]] && t.isFieldEditor ? t : nil; }

@interface NSObject (SOWCompletion)
- (NSWindowController *)_browserWindowController;
- (void)updateUnifiedFieldIconSoon:(id)x;
- (NSURL *)safari_bestURLForUserTypedString;
@end
static BOOL noRow = YES;
static void (*old_selectItem)(id, SEL, NSInteger);
static void selectItem(id self, SEL s, NSInteger i) {
    NSEvent *e = [NSApp currentEvent]; NSWindow *w = [self _browserWindowController].window;
    BOOL byUser = e.type == NSEventTypeKeyDown && (e.keyCode == 125 || e.keyCode == 126 || e.keyCode == 48); // down, up, tab
    NSString *typed = byUser || i < 0 ? nil : [[editor(w).string copy] autorelease];
    old_selectItem(self, s, i);
    noRow = i < 0;
    if (isAddress(typed) && [editor(w).string isEqual:typed]) { old_selectItem(self, s, -1); noRow = YES; }
    if (!noRow) return;
    [self updateUnifiedFieldIconSoon:nil]; [(NSView *)editor(w).delegate setNeedsLayout:YES]; [(NSView *)editor(w).delegate setNeedsDisplay:YES];
}
// The magnifying glass and "Search Google" belong to the chosen row, and Safari keeps them when there is none.
static BOOL opensAddress(NSTextField *field) { return noRow && isAddress(((NSTextView *)field.currentEditor).string); }
static NSString *(*old_hint)(id, SEL);
static NSString *hint(id self, SEL s) { return opensAddress(self) ? nil : old_hint(self, s); }
static BOOL (*old_hasHint)(id, SEL);
static BOOL hasHint(id self, SEL s) { return !opensAddress(self) && old_hasHint(self, s); }
static NSURL *(*old_best)(id, SEL);
static NSURL *best(NSTextField *self, SEL s) { return (opensAddress(self) ? [((NSTextView *)self.currentEditor).string safari_bestURLForUserTypedString] : nil) ?: old_best(self, s); }
static void (*old_glass)(id, SEL, BOOL);
static void glass(id self, SEL s, BOOL on) { old_glass(self, s, on && !opensAddress(self)); }

// An address given to the program at its start is one, not the name of a file, whose ? and % would be escaped.
@interface NSObject (OpenURL)
- (void)_openURL:(NSURL *)u forcingHTMLMIMEType:(BOOL)html bundleIdentifierOfApplicationThatInitiatedNavigation:(NSString *)who;
@end
static BOOL (*old_openFile)(id, SEL, NSApplication *, NSString *);
static BOOL openFile(id self, SEL s, NSApplication *app, NSString *name) {
    NSURL *u = [name rangeOfString:@"://"].length ? [NSURL URLWithString:name] : nil;
    if (!u) return old_openFile(self, s, app, name);
    [self _openURL:u forcingHTMLMIMEType:NO bundleIdentifierOfApplicationThatInitiatedNavigation:nil]; return YES;
}

// "— Search Google" behind the text is a label of its own, which Safari hides when it draws the field's upper layer. Without a detail that
// layer isn't drawn again here, so the label stayed on top of the page's name.
static void (*old_detail)(NSView *, SEL, NSString *, NSString *);
static void detail(NSView *self, SEL s, NSString *d, NSString *query) {
    old_detail(self, s, d, query); if (d.length) return;
    for (CALayer *l in self.layer.sublayers) if (l.delegate == (id)self) [l setNeedsDisplay];
    for (NSView *v in self.superview.subviews) if ([v isKindOfClass:objc_getClass("TextFieldThatIgnoresClicks")]) v.hidden = YES;
}

__attribute__((constructor)) static void install(void) {
#define REPLACE(c, s, f) do { Method m = class_getInstanceMethod(objc_getClass(c), sel_registerName(s)); if (m) old_##f = (void *)method_setImplementation(m, (IMP)f); } while (0)
    REPLACE("UnifiedFieldCompletionControllerObjCAdapter", "selectItemAtIndex:", selectItem);
    REPLACE("UnifiedField", "_hintString", hint); REPLACE("UnifiedField", "_hasHintString", hasHint); REPLACE("UnifiedField", "setShowingMagnifyingGlass:", glass);
    REPLACE("UnifiedField", "_bestReflectedURLForUserTypedString", best);
    REPLACE("UnifiedField", "setDetailString:withQuery:", detail);
    REPLACE("AppController", "application:openFile:", openFile);
}
