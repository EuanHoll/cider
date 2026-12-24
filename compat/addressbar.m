// Return in the address bar opens what is typed if that is an address. Safari preselects Google's suggestion with the
// same text as soon as it comes in, which would search for "en.wikipedia.org" instead of going there.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <dlfcn.h>

// C:\Users\...\page.html, also between quotes, as Windows copies it: the file on that drive
static NSURL *windowsFile(NSString *t) {
    t = [t stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" \""]];
    if (t.length < 4 || [t characterAtIndex:1] != ':' || !strchr("\\/", [t characterAtIndex:2]) ||
        [t characterAtIndex:2] > 127)
        return nil;
    unichar c = [t characterAtIndex:0] & ~32;
    if (c < 'A' || c > 'Z' || [t characterAtIndex:0] > 127 || [t characterAtIndex:3] == '/') return nil;
    return [NSURL fileURLWithPath:[NSString stringWithFormat:@"/Volumes/%C%@", c,
                                                             [[t substringFromIndex:2]
                                                                 stringByReplacingOccurrencesOfString:@"\\"
                                                                                           withString:@"/"]]];
}

static BOOL isAddress(NSString *t) {
    if (windowsFile(t)) return YES;
    if (!t.length || [t rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]].length) return NO;
    if ([t rangeOfString:@"://"].length) return YES;
    NSString *host = [[[t componentsSeparatedByString:@"/"].firstObject
                          componentsSeparatedByString:@":"].firstObject lowercaseString];
    if ([host isEqual:@"localhost"]) return YES;
    static const char *(*topLevel)(const char *, size_t);
    if (!topLevel) topLevel = dlsym(RTLD_DEFAULT, "_CFHostGetTopLevelDomain");
    NSArray *parts = [host componentsSeparatedByString:@"."];
    if (parts.count < 2 || [parts containsObject:@""] || !topLevel) return NO;
    if (parts.count == 4 &&
        ![host rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]]
             .length)
        return YES;
    const char *h = host.UTF8String, *top = topLevel(h, strlen(h));
    return top && top != h;
}

static NSTextView *editor(NSWindow *w) {
    NSTextView *t = (id)w.firstResponder;
    return [t isKindOfClass:[NSTextView class]] && t.isFieldEditor ? t : nil;
}

@interface NSObject (SOWCompletion)
- (NSWindowController *)_browserWindowController;
- (void)updateUnifiedFieldIconSoon:(id)x;
- (NSURL *)safari_bestURLForUserTypedString;
@end

static BOOL noRow = YES;
static void (*old_selectItem)(id, SEL, NSInteger);

static void selectItem(id self, SEL s, NSInteger i) {
    NSEvent *e = [NSApp currentEvent];
    NSWindow *w = [self _browserWindowController].window;
    // Down, up, tab
    BOOL byUser = e.type == NSEventTypeKeyDown && (e.keyCode == 125 || e.keyCode == 126 || e.keyCode == 48);
    NSString *typed = byUser || i < 0 ? nil : [[editor(w).string copy] autorelease];
    old_selectItem(self, s, i);
    noRow = i < 0;
    if (isAddress(typed) && [editor(w).string isEqual:typed]) {
        old_selectItem(self, s, -1);
        noRow = YES;
    }
    if (!noRow) return;
    [self updateUnifiedFieldIconSoon:nil];
    [(NSView *)editor(w).delegate setNeedsLayout:YES];
    [(NSView *)editor(w).delegate setNeedsDisplay:YES];
}

// The magnifying glass and "Search Google" belong to the chosen row, and Safari keeps them when there is none.
static BOOL opensAddress(NSTextField *field) { return noRow && isAddress(((NSTextView *)field.currentEditor).string); }

static NSString *(*old_hint)(id, SEL);

static NSString *hint(id self, SEL s) { return opensAddress(self) ? nil : old_hint(self, s); }

@interface NSObject (SOWHint)
- (BOOL)_hasHintString;
@end
static BOOL (*old_hasHint)(id, SEL);

static BOOL hasHint(id self, SEL s) { return !opensAddress(self) && old_hasHint(self, @selector(_hasHintString)); }

// The selection reaches under "— Search Google", if that is there
static double (*old_padding)(id, SEL, id);

static double padding(id self, SEL s, id e) { return hasHint(self, NULL) ? old_padding(self, s, e) : 0; }

// A space before the dash
static void (*old_drawHint)(id, SEL, NSString *, NSString *, NSRect, BOOL);

static void drawHint(id self, SEL s, NSString *t, NSString *main, NSRect r, BOOL editing) {
    r.origin.x += 4;
    old_drawHint(self, s, t, main, r, editing);
}

static NSURL *(*old_best)(id, SEL);

static NSURL *best(NSTextField *self, SEL s) {
    return (opensAddress(self) ? [((NSTextView *)self.currentEditor).string safari_bestURLForUserTypedString] : nil)
               ?: old_best(self, s);
}

static void (*old_glass)(id, SEL, BOOL);

static void glass(id self, SEL s, BOOL on) { old_glass(self, s, on && !opensAddress(self)); }

// An address given to the program at its start is one, not the name of a file, whose ? and % would be escaped.
@interface NSObject (OpenURL)
- (void)_openURL:(NSURL *)u
                                     forcingHTMLMIMEType:(BOOL)html
    bundleIdentifierOfApplicationThatInitiatedNavigation:(NSString *)who;
@end

static BOOL (*old_openFile)(id, SEL, NSApplication *, NSString *);

static BOOL openFile(id self, SEL s, NSApplication *app, NSString *name) {
    NSURL *u = [name rangeOfString:@"://"].length ? [NSURL URLWithString:name] : nil;
    if (!u) return old_openFile(self, s, app, name);
    [self _openURL:u forcingHTMLMIMEType:NO bundleIdentifierOfApplicationThatInitiatedNavigation:nil];
    return YES;
}

// "— Search Google" behind the text is a label of its own, which Safari hides when it draws the field's upper layer.
// Without a detail that layer isn't drawn again here, so the label stayed on top of the page's name.
static void (*old_detail)(NSView *, SEL, NSString *, NSString *);

static void detail(NSView *self, SEL s, NSString *d, NSString *query) {
    old_detail(self, s, d, query);
    if (d.length) return;
    for (CALayer *l in self.layer.sublayers)
        if (l.delegate == (id)self) [l setNeedsDisplay];
    for (NSView *v in self.superview.subviews)
        if ([v isKindOfClass:objc_getClass("TextFieldThatIgnoresClicks")]) v.hidden = YES;
}

// Typing the next letter of a completed address only shortens the selection. Safari answers that by completing again,
// at once if the suggestions are still known; that selects again, which it answered as well, until the stack was
// full. What it selects itself while it answers is not the user's.
static void (*old_selected)(id, SEL, id);
static BOOL answering;

static void selected(id self, SEL s, id note) {
    if (answering) return;
    answering = YES;
    @try {
        old_selected(self, s, note);
    } @finally {
        answering = NO;
    }
}

// A completed address is cut to "www.exam…" while the page's name stands behind it, and written out again when the
// name goes. That left the cursor at the end instead of selecting what Safari had added, so the next letter came
// behind it: "www.example.comple.com".
static void (*old_expand)(NSTextField *, SEL);

static void expand(NSTextField *self, SEL s) {
    NSTextView *t = (NSTextView *)self.currentEditor;
    NSString *before = [[t.string copy] autorelease];
    NSRange r = t ? t.selectedRange : NSMakeRange(0, 0);
    old_expand(self, s);
    t = (NSTextView *)self.currentEditor;
    NSString *now = t.string;
    if (!r.length || NSMaxRange(r) != before.length || [now isEqual:before] || now.length <= r.location ||
        ![[now substringToIndex:r.location] isEqual:[before substringToIndex:r.location]])
        return;
    BOOL outer = answering;
    answering = YES;
    @try {
        t.selectedRange = NSMakeRange(r.location, now.length - r.location);
    } @finally {
        answering = outer;
    }
}

// While the list of suggestions is open Safari keeps the mouse from the page, so a click there would only close the
// list, also on a Mac. In Windows' browsers that click counts, and people here expect it to.
@interface NSView (BlockedPage)
@property BOOL shouldBlockAllMouseEvents;
@end

// When the mouse was, and when the text in the field changed; a key is being answered
static void (*old_event)(NSApplication *, SEL, NSEvent *);
static double pressed, wrote;
static BOOL keying;

static void event(NSApplication *self, SEL s, NSEvent *e) {
    if (e.type == NSLeftMouseDown || e.type == NSOtherMouseDown) pressed = CACurrentMediaTime();
    if (e.type == NSLeftMouseDown || e.type == NSRightMouseDown || e.type == NSOtherMouseDown) {
        for (NSWindow *w in e.window.childWindows) {
            if (w.isVisible && [NSStringFromClass(w.class) containsString:@"Completion"]) {
                NSView *page = [e.window.contentView.superview hitTest:e.locationInWindow];
                if ([page respondsToSelector:@selector(setShouldBlockAllMouseEvents:)])
                    page.shouldBlockAllMouseEvents = NO;
            }
        }
    }
    BOOL outer = keying;
    keying = e.type == NSEventTypeKeyDown;
    @try {
        old_event(self, s, e);
    } @finally {
        keying = outer;
    }
}

@interface NSWindowController (SOWRevert)
- (void)_revertEditsInUnifiedField;
@end

// Tab takes what Safari suggests and leaves the cursor behind it, so that Return opens it, as in Windows' browsers.
// On a Mac it goes on to the page. Suggestions may come later than a quick Tab, so it stays in the field once
// something is typed; from an address that is selected as a whole it goes on.
static BOOL suggesting(NSWindow *w) {
    for (NSWindow *c in w.childWindows)
        if (c.isVisible && [NSStringFromClass(c.class) containsString:@"Completion"]) return YES;
    return NO;
}

static void (*old_command)(NSTextView *, SEL, SEL);

static void command(NSTextView *self, SEL s, SEL what) {
    if (what == @selector(insertTab:) && self.isFieldEditor &&
        [(id)self.delegate isKindOfClass:objc_getClass("UnifiedField")]) {
        NSRange r = self.selectedRange;
        NSUInteger n = self.string.length;
        if (n && (r.length < n || suggesting(self.window))) {
            if (r.length) old_command(self, s, @selector(moveRight:));
            return;
        }
    }
    if ((what == @selector(insertNewline:) || what == @selector(insertNewlineIgnoringFieldEditor:)) &&
        self.isFieldEditor && [(id)self.delegate isKindOfClass:objc_getClass("UnifiedField")]) {
        // Safari looks at the letters, and searches for what is no address to it
        NSURL *file = noRow ? windowsFile(self.string) : nil;
        if (file) {
            self.selectedRange = NSMakeRange(0, self.string.length);
            [self insertText:file.absoluteString];
        }
    }
    // Escape closes the list of suggestions and then brings the page's own address back.
    NSWindowController *c = self.window.windowController;
    if (what == @selector(cancelOperation:) && self.isFieldEditor &&
        [(id)self.delegate isKindOfClass:objc_getClass("UnifiedField")] && !suggesting(self.window) && wrote &&
        [c respondsToSelector:@selector(_revertEditsInUnifiedField)]) {
        wrote = 0;
        [c _revertEditsInUnifiedField];
        return;
    }
    old_command(self, s, what);
}

// After Return the field stays the one that gets the keys, without its editor, until the page is there. When it then
// showed what was searched for it was taken for being edited: its text was selected and the arrow keys and space did
// not reach the page.
@interface NSWindowController (SOWFocus)
- (void)_makeCurrentContentViewOfSelectedTabFirstResponderIfNecessary;
@end
static void (*old_changed)(NSWindowController *, SEL);

static void changed(NSWindowController *self, SEL s) {
    NSTextField *field = (id)self.window.firstResponder;
    if ([field isKindOfClass:objc_getClass("UnifiedField")] && !field.currentEditor &&
        [self respondsToSelector:@selector(_makeCurrentContentViewOfSelectedTabFirstResponderIfNecessary)]) {
        [self _makeCurrentContentViewOfSelectedTabFirstResponderIfNecessary];
        if (self.window.firstResponder != (id)field) return;
    }
    old_changed(self, s);
}

// A field of one line scrolls sideways while it is edited. Darling only did that for a cell that says it scrolls, and
// made the editor as wide as the field for others: a long address broke into two lines, half of each to be seen.
// look.m
NSColor *SOWSearchPlate(void), *SOWFieldPlate(void);
extern NSColor *SOWPlateColor(NSView *v);

static void (*old_edit)(id, SEL, NSRect, NSView *, NSText *, id);

static void edit(NSCell *self, SEL s, NSRect r, NSView *view, NSText *text, id delegate) {
    // See darkmode.m
    if ([text isKindOfClass:[NSTextView class]] && [self isKindOfClass:[NSSearchFieldCell class]]) {
        old_edit(self, s, r, view, text, delegate);
        NSTextView *t = (id)text;
        NSColor *ink = [NSColor controlTextColor];
        t.textColor = ink;
        t.insertionPointColor = ink;
        t.drawsBackground = YES;
        t.backgroundColor = SOWSearchPlate();
        NSMutableDictionary *a = [[t.typingAttributes mutableCopy] autorelease];
        a[NSForegroundColorAttributeName] = ink;
        t.typingAttributes = a;
        if ([t.superview isKindOfClass:[NSClipView class]])
            ((NSClipView *)t.superview).backgroundColor = SOWSearchPlate();
        return;
    }
    BOOL one = [text isKindOfClass:[NSTextView class]] && [view isKindOfClass:objc_getClass("UnifiedField")],
         was = self.scrollable;
    if (one) self.scrollable = YES;
    old_edit(self, s, r, view, text, delegate);
    if (!one) return;
    self.scrollable = was;
    // The colours of the field: Darling wrote in black on a white box, also in a private window's dark field.
    NSTextView *t = (id)text;
    NSColor *ink = ((NSTextFieldCell *)self).textColor ?: [NSColor textColor];
    t.textColor = ink;
    t.insertionPointColor = ink;
    NSMutableDictionary *a = [[t.typingAttributes mutableCopy] autorelease];
    a[NSForegroundColorAttributeName] = ink;
    t.typingAttributes = a;
    NSClipView *clip = (id)t.superview;
    NSColor *plate = SOWPlateColor(view) ?: SOWFieldPlate();
    if (plate && [clip isKindOfClass:[NSClipView class]]) clip.backgroundColor = plate;
    NSTextContainer *c = ((NSTextView *)text).textContainer;
    c.widthTracksTextView = NO;
    c.containerSize = NSMakeSize(1e7, 1e7);
    [text sizeToFit];
    if (getenv("SOW_EDIT")) {
        NSLog(@"[edit] %@ in %@ scrolls %d wraps %d single %d container %@ frame %@ over %@", text, view, was,
              self.wraps, self.usesSingleLineMode, NSStringFromSize(((NSTextView *)text).textContainer.containerSize),
              NSStringFromRect(text.frame), text.superview);
    }
}

// The field that shows the address in the middle is as wide as its text, also when that is the grey one. Darling's
// counts only what was typed: the glass stood alone in the middle.
static NSSize (*old_cellSize)(NSTextFieldCell *, SEL, NSRect);

static NSSize cellSize(NSTextFieldCell *self, SEL s, NSRect r) {
    NSSize n = old_cellSize(self, s, r);
    if (self.stringValue.length || !self.placeholderString.length ||
        ![self.controlView isKindOfClass:objc_getClass("InteriorUnifiedField")])
        return n;
    n.width += ceil([self.placeholderString sizeWithAttributes:@{NSFontAttributeName : self.font}].width);
    return n;
}

// A page that is there now takes the keyboard. Not from someone who is writing the next address already: it took that
// away and put its own in place of it.
static void (*old_edited)(id, SEL, NSNotification *), (*old_commit)(NSWindowController *, SEL);

static void edited(NSTextField *self, SEL s, NSNotification *n) {
    if (keying) wrote = CACurrentMediaTime();
    old_edited(self, s, n);
}

static BOOL writing(NSWindowController *c) {
    NSTextView *t = editor(c.window);
    return t.string.length && [(id)t.delegate isKindOfClass:objc_getClass("UnifiedField")] && wrote > pressed;
}

static void commit(NSWindowController *self, SEL s) {
    if (!writing(self)) old_commit(self, s);
}

static BOOL there;
static void (*old_there)(NSWindowController *, SEL, id, id, id), (*old_clear)(NSWindowController *, SEL);

static void loaded(NSWindowController *self, SEL s, id c, id load, id tab) {
    BOOL outer = there;
    there = YES;
    @try {
        old_there(self, s, c, load, tab);
    } @finally {
        there = outer;
    }
}

static void clear(NSWindowController *self, SEL s) {
    if (!there || !writing(self)) old_clear(self, s);
}

// Between typing and showing an address a copy of the text moves to the middle, and the field in the middle comes
// back when that is over. A Mac draws what comes back before it is seen. Here the picture from before was there for a
// moment: the address of the page before, squeezed into the size of the new one.
static void drawNow(NSView *v) {
    if (v.hidden || NSIsEmptyRect(v.bounds)) return;
    if ([v isKindOfClass:[NSTextField class]] && v.layer) {
        [v setNeedsDisplay:YES];
        [v displayIfNeeded];
    }
    for (NSView *x in v.subviews)
        drawNow(x);
}

static void (*old_moved)(NSView *, SEL, CAAnimation *, BOOL), (*old_leave)(NSView *, SEL), (*old_enter)(NSView *, SEL);

static void moved(NSView *self, SEL s, CAAnimation *a, BOOL done) {
    old_moved(self, s, a, done);
    drawNow(self);
}

// That copy is made a moment after the typing is over; without it there would be a picture of an empty field.
extern double SOWHoldPictures;
static void (*old_typed)(NSView *, SEL, NSNotification *);

static void typed(NSView *self, SEL s, NSNotification *n) {
    wrote = 0;
    SOWHoldPictures = CACurrentMediaTime() + .15;
    old_typed(self, s, n);
    dispatch_async(dispatch_get_main_queue(), ^{ SOWHoldPictures = 0; });
}

extern BOOL SOWInputWaiting(void);
static void (*old_updated)(NSWindowController *, SEL, id, id, BOOL);
@interface NSWindowController (SOWField)
- (NSView *)unifiedField;
- (BOOL)_isShowingHistoryInCurrentBrowserView;
- (BOOL)_isShowingBookmarksInCurrentBrowserView;
@end

static void updated(NSWindowController *self, SEL s, id tab, id url, BOOL other) {
    if ((!other || there) && writing(self) && !keying) return;
    // They have no address; the one of the page before stayed
    if (url && [self respondsToSelector:@selector(_isShowingHistoryInCurrentBrowserView)] &&
        ([self _isShowingHistoryInCurrentBrowserView] || [self _isShowingBookmarksInCurrentBrowserView]))
        url = nil;
    old_updated(self, s, tab, url, other);
    // The glass of a search stayed before an address that was dropped there
    if ([self respondsToSelector:@selector(unifiedField)] && [url isKindOfClass:[NSURL class]]) {
        NSTextField *f = (id)self.unifiedField;
        if (!f.currentEditor && isAddress(f.stringValue) && old_glass)
            old_glass(f, sel_registerName("setShowingMagnifyingGlass:"), NO);
    }
    if (other && [self respondsToSelector:@selector(unifiedField)] && !SOWInputWaiting()) {
        [self.unifiedField.window layoutIfNeeded];
        drawNow(self.unifiedField);
    }
}

static void leave(NSView *self, SEL s) {
    old_leave(self, s);
    drawNow(self);
}

static void enter(NSView *self, SEL s) {
    old_enter(self, s);
    drawNow(self);
}

// What a longer text or its selection left beside a shorter one is painted over.
static void (*old_setText)(NSTextView *, SEL, NSString *);

static void setText(NSTextView *self, SEL s, NSString *t) {
    old_setText(self, s, t);
    if (self.isFieldEditor) [self setNeedsDisplay:YES];
}

// A plain text has one colour. What is typed over a selection came out black here.
static void (*old_drawEditor)(NSTextView *, SEL, NSRect);

static void drawEditor(NSTextView *self, SEL s, NSRect r) {
    NSTextStorage *t = self.textStorage;
    NSRange all = {0, t.length}, same;
    if (self.isFieldEditor && !self.isRichText && all.length &&
        [(id)self.delegate isKindOfClass:objc_getClass("UnifiedField")]) {
        NSColor *ink = self.insertionPointColor;
        if (![[t attribute:NSForegroundColorAttributeName atIndex:0 longestEffectiveRange:&same
                              inRange:all] isEqual:ink] ||
            same.length < all.length)
            [t addAttribute:NSForegroundColorAttributeName value:ink range:all];
    }
    old_drawEditor(self, s, r);
}

// A text field hands what its editor is about to do (a line down, Escape, Return) to its delegate first. Darling's
// fields never asked: the arrow keys didn't move through the list.
static BOOL fieldCommand(NSTextField *self, SEL s, NSTextView *editor, SEL what) {
    id d = self.delegate;
    return [d respondsToSelector:@selector(control:textView:doCommandBySelector:)] && [d control:self
                                                                                                     textView:editor
                                                                                          doCommandBySelector:what];
}

// While Reader is on, the field is cut to the shape of a plain view that has nothing in it. Only what a mask covers
// shows, so the whole field was gone.
static void (*old_maskView)(NSView *, SEL, NSView *);

static void maskView(NSView *self, SEL s, NSView *m) {
    if (m && m.class == [NSView class] && !m.subviews.count && [self isKindOfClass:objc_getClass("UnifiedField")]) {
        m.wantsLayer = YES;
        CALayer *l = m.layer;
        if (!l.backgroundColor) {
            l.backgroundColor = [NSColor blackColor].CGColor;
            l.cornerRadius = m.frame.size.height / 2;
        }
    }
    old_maskView(self, s, m);
}

__attribute__((constructor)) static void install(void) {
    REPLACE("UnifiedFieldCompletionControllerObjCAdapter", "selectItemAtIndex:", selectItem);
    REPLACE("NSTextFieldCell", "cellSizeForBounds:", cellSize);
    REPLACE("NSTextView", "drawRect:", drawEditor);
    REPLACE("NSTextView", "setString:", setText);
    REPLACE("UnifiedField", "animationDidStop:finished:", moved);
    REPLACE("UnifiedField", "textDidEndEditing:", typed);
    REPLACE("UnifiedField", "_animateToResignFirstResponder", leave);
    REPLACE("UnifiedField", "_animateToBecomeFirstResponder", enter);
    REPLACE("NSView", "setMaskView:", maskView);
    REPLACE("UnifiedField", "_hintString", hint);
    REPLACE("UnifiedField", "textDidChange:", edited);
    {
        Method m = class_getInstanceMethod(
            objc_getClass("BrowserWindowController"),
            sel_registerName("backgroundLoadController:didCommitBackgroundLoad:intoTabViewItem:"));
        if (m) old_there = (void *)method_setImplementation(m, (IMP)loaded);
    }
    REPLACE("BrowserWindowController", "clearFirstResponder", clear);
    REPLACE("BrowserWindowController", "updateFirstResponderOnPageLoadCommit", commit);
    REPLACE("BrowserWindowController", "_updateUnifiedFieldTextNowForTab:url:isSelectingNewTab:", updated);
    REPLACE("UnifiedField", "_hasHintString", hasHint);
    REPLACE("UnifiedField", "_drawHintString:mainString:textRect:isEditing:", drawHint);
    REPLACE("UnifiedField", "extraTrailingPaddingForSelectionRectInUnifiedFieldEditor:", padding);
    REPLACE("UnifiedField", "setShowingMagnifyingGlass:", glass);
    REPLACE("UnifiedField", "_editorSelectionDidChange:", selected);
    REPLACE("UnifiedField", "_expandTruncatedStringIfNeeded", expand);
    REPLACE("UnifiedField", "_bestReflectedURLForUserTypedString", best);
    REPLACE("UnifiedField", "setDetailString:withQuery:", detail);
    REPLACE("NSApplication", "sendEvent:", event);
    REPLACE("NSTextView", "doCommandBySelector:", command);
    class_addMethod([NSTextField class], @selector(textView:doCommandBySelector:), (IMP)fieldCommand, "c@:@:");
    REPLACE("BrowserWindowController", "_updateUIAfterProgrammaticUnifiedFieldTextChange", changed);
    REPLACE("AppController", "application:openFile:", openFile);
    REPLACE("NSCell", "_setupFieldEditorWithFrame:controlView:editor:delegate:", edit);
}
