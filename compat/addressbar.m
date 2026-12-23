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
    static const char *(*topLevel)(const char *, size_t);
    if (!topLevel) topLevel = dlsym(RTLD_DEFAULT, "_CFHostGetTopLevelDomain");
    NSArray *parts = [host componentsSeparatedByString:@"."];
    if (parts.count < 2 || [parts containsObject:@""] || !topLevel) return NO;
    if (parts.count == 4 && ![host rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]].length) return YES;
    const char *h = host.UTF8String, *top = topLevel(h, strlen(h));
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

// Typing the next letter of a completed address only shortens the selection. Safari answers that by completing again, at once if the suggestions are
// still known; that selects again, which it answered as well, until the stack was full. What it selects itself while it answers is not the user's.
static void (*old_selected)(id, SEL, id);
static BOOL answering;
static void selected(id self, SEL s, id note) { if (answering) return; answering = YES; @try { old_selected(self, s, note); } @finally { answering = NO; } }

// A completed address is cut to "www.exam…" while the page's name stands behind it, and written out again when the name goes. That left the cursor
// at the end instead of selecting what Safari had added, so the next letter came behind it: "www.example.comple.com".
static void (*old_expand)(NSTextField *, SEL);
static void expand(NSTextField *self, SEL s) {
    NSTextView *t = (NSTextView *)self.currentEditor; NSString *before = [[t.string copy] autorelease]; NSRange r = t ? t.selectedRange : NSMakeRange(0, 0);
    old_expand(self, s); t = (NSTextView *)self.currentEditor; NSString *now = t.string;
    if (!r.length || NSMaxRange(r) != before.length || [now isEqual:before] || now.length <= r.location || ![[now substringToIndex:r.location] isEqual:[before substringToIndex:r.location]]) return;
    BOOL outer = answering; answering = YES; @try { t.selectedRange = NSMakeRange(r.location, now.length - r.location); } @finally { answering = outer; }
}

// While the list of suggestions is open Safari keeps the mouse from the page, so a click there would only close the list, also on a Mac. In
// Windows' browsers that click counts, and people here expect it to.
@interface NSView (BlockedPage) @property BOOL shouldBlockAllMouseEvents; @end
static void (*old_event)(NSApplication *, SEL, NSEvent *);
static void event(NSApplication *self, SEL s, NSEvent *e) {
    if (e.type == NSLeftMouseDown || e.type == NSRightMouseDown || e.type == NSOtherMouseDown) for (NSWindow *w in e.window.childWindows) if (w.isVisible && [NSStringFromClass(w.class) containsString:@"Completion"]) {
        NSView *page = [e.window.contentView.superview hitTest:e.locationInWindow];
        if ([page respondsToSelector:@selector(setShouldBlockAllMouseEvents:)]) page.shouldBlockAllMouseEvents = NO;
    }
    old_event(self, s, e);
}

// Tab takes what Safari suggests and leaves the cursor behind it, so that Return opens it, as in Windows' browsers. On a Mac it goes on to the page. Suggestions may come later
// than a quick Tab, so it stays in the field once something is typed; from an address that is selected as a whole it goes on.
static BOOL suggesting(NSWindow *w) { for (NSWindow *c in w.childWindows) if (c.isVisible && [NSStringFromClass(c.class) containsString:@"Completion"]) return YES; return NO; }
static void (*old_command)(NSTextView *, SEL, SEL);
static void command(NSTextView *self, SEL s, SEL what) {
    if (what == @selector(insertTab:) && self.isFieldEditor && [(id)self.delegate isKindOfClass:objc_getClass("UnifiedField")]) {
        NSRange r = self.selectedRange; NSUInteger n = self.string.length; 
        if (n && (r.length < n || suggesting(self.window))) { if (r.length) old_command(self, s, @selector(moveRight:)); return; }
    }
    old_command(self, s, what);
}

// After Return the field stays the one that gets the keys, without its editor, until the page is there. When it then showed what was searched for it was taken
// for being edited: its text was selected and the arrow keys and space did not reach the page.
@interface NSWindowController (SOWFocus) - (void)_makeCurrentContentViewOfSelectedTabFirstResponderIfNecessary; @end
static void (*old_changed)(NSWindowController *, SEL);
static void changed(NSWindowController *self, SEL s) {
    NSTextField *field = (id)self.window.firstResponder;
    if ([field isKindOfClass:objc_getClass("UnifiedField")] && !field.currentEditor && [self respondsToSelector:@selector(_makeCurrentContentViewOfSelectedTabFirstResponderIfNecessary)]) { [self _makeCurrentContentViewOfSelectedTabFirstResponderIfNecessary]; if (self.window.firstResponder != (id)field) return; }
    old_changed(self, s);
}

// A field of one line scrolls sideways while it is edited. Darling only did that for a cell that says it scrolls, and made the editor as wide as the
// field for others: a long address broke into two lines, half of each to be seen.
extern NSColor *SOWPlateColor(NSView *v);               // look.m
static void (*old_edit)(id, SEL, NSRect, NSView *, NSText *, id);
static void edit(NSCell *self, SEL s, NSRect r, NSView *view, NSText *text, id delegate) {
    BOOL one = [text isKindOfClass:[NSTextView class]] && [view isKindOfClass:objc_getClass("UnifiedField")], was = self.scrollable; if (one) self.scrollable = YES;
    old_edit(self, s, r, view, text, delegate);
    if (!one) return; self.scrollable = was;
    // The colours of the field: Darling wrote in black on a white box, also in a private window's dark field.
    NSTextView *t = (id)text; NSColor *ink = ((NSTextFieldCell *)self).textColor ?: [NSColor textColor]; t.textColor = ink; t.insertionPointColor = ink;
    NSMutableDictionary *a = [[t.typingAttributes mutableCopy] autorelease]; a[NSForegroundColorAttributeName] = ink; t.typingAttributes = a;
    NSClipView *clip = (id)t.superview; NSColor *plate = SOWPlateColor(view); if (plate && [clip isKindOfClass:[NSClipView class]]) clip.backgroundColor = plate;
    NSTextContainer *c = ((NSTextView *)text).textContainer; c.widthTracksTextView = NO; c.containerSize = NSMakeSize(1e7, 1e7); [text sizeToFit];
    if (getenv("SOW_EDIT")) NSLog(@"[edit] %@ in %@ scrolls %d wraps %d single %d container %@ frame %@ over %@", text, view, was, self.wraps, self.usesSingleLineMode, NSStringFromSize(((NSTextView *)text).textContainer.containerSize), NSStringFromRect(text.frame), text.superview);
}

// A plain text has one colour. What is typed over a selection came out black here.
static void (*old_drawEditor)(NSTextView *, SEL, NSRect);
static void drawEditor(NSTextView *self, SEL s, NSRect r) {
    NSTextStorage *t = self.textStorage; NSRange all = { 0, t.length }, same;
    if (self.isFieldEditor && !self.isRichText && all.length && [(id)self.delegate isKindOfClass:objc_getClass("UnifiedField")]) {
        NSColor *ink = self.insertionPointColor; if (![[t attribute:NSForegroundColorAttributeName atIndex:0 longestEffectiveRange:&same inRange:all] isEqual:ink] || same.length < all.length) [t addAttribute:NSForegroundColorAttributeName value:ink range:all];
    }
    old_drawEditor(self, s, r);
}

__attribute__((constructor)) static void install(void) {
#define REPLACE(c, s, f) do { Method m = class_getInstanceMethod(objc_getClass(c), sel_registerName(s)); if (m) old_##f = (void *)method_setImplementation(m, (IMP)f); } while (0)
    REPLACE("UnifiedFieldCompletionControllerObjCAdapter", "selectItemAtIndex:", selectItem);
    REPLACE("NSTextView", "drawRect:", drawEditor);
    REPLACE("UnifiedField", "_hintString", hint); REPLACE("UnifiedField", "_hasHintString", hasHint); REPLACE("UnifiedField", "setShowingMagnifyingGlass:", glass);
    REPLACE("UnifiedField", "_editorSelectionDidChange:", selected);
    REPLACE("UnifiedField", "_expandTruncatedStringIfNeeded", expand);
    REPLACE("UnifiedField", "_bestReflectedURLForUserTypedString", best);
    REPLACE("UnifiedField", "setDetailString:withQuery:", detail);
    REPLACE("NSApplication", "sendEvent:", event); REPLACE("NSTextView", "doCommandBySelector:", command);
    REPLACE("BrowserWindowController", "_updateUIAfterProgrammaticUnifiedFieldTextChange", changed);
    REPLACE("AppController", "application:openFile:", openFile);
    REPLACE("NSCell", "_setupFieldEditorWithFrame:controlView:editor:delegate:", edit);
}
