// The passwords Safari has saved: to look for one, copy it, take it away. On a Mac that is the Passwords app and
// parts of it in Safari, all SwiftUI and none of it here: the Passwords pane of the settings could only say so, and
// "Other Passwords…" under a field put an empty box on the window that nothing took away. So here is a list of our
// own, for both.
#import "sow.h"
#include <objc/runtime.h>

@interface NSObject (SOWAccounts)
+ (id)sharedStore;
+ (id)defaultClientWorld;
- (NSArray *)savedAccountsWithPasswordsExcludingNeverSaveMarkerPasswords;
- (void)removeCredentialTypes:(NSInteger)t forSavedAccount:(id)a completionHandler:(void (^)(void))h;
- (NSString *)user;
- (NSString *)password;
- (NSString *)highLevelDomain;
- (NSInteger)credentialTypes;
- (void)callAsyncJavaScript:(NSString *)s
                  arguments:(NSDictionary *)a
                    inFrame:(id)f
             inContentWorld:(id)w
          completionHandler:(void (^)(id, NSError *))h;
@end

static id store(void) { return [objc_getClass("WBSSavedAccountStore") sharedStore]; }

@interface SOWPasswordList : NSView <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate> {
    NSSearchField *_search;
    NSTableView *_table;
    NSScrollView *_scroll;
    NSArray *_all, *_shown;
    NSMutableArray *_buttons;
    NSTextField *_none;
}
@property (copy) void (^chosen)(id account);
@end

@implementation SOWPasswordList
@synthesize chosen;

static NSButton *button(SOWPasswordList *self, NSString *title, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:action];
    [b sizeToFit];
    [self addSubview:b];
    return b;
}

- (id)initWithFrame:(NSRect)r choosing:(BOOL)choosing {
    if (!(self = [super initWithFrame:r])) return nil;
    CGFloat w = NSWidth(r), h = NSHeight(r);
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSTextField *t = [NSTextField labelWithString:choosing ? @"Choose a password to fill in" : @"Saved passwords"];
    t.font = [NSFont boldSystemFontOfSize:13];
    [t sizeToFit];
    t.frameOrigin = NSMakePoint(20, h - 38);
    t.autoresizingMask = NSViewMinYMargin;
    [self addSubview:t];
    _search = [[[NSSearchField alloc] initWithFrame:NSMakeRect(w - 220, h - 42, 200, 24)] autorelease];
    _search.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _search.placeholderString = @"Search";
    _search.delegate = self;
    [self addSubview:_search];
    _scroll = [[[NSScrollView alloc] initWithFrame:NSMakeRect(20, 56, w - 40, h - 108)] autorelease];
    _scroll.borderType = NSBezelBorder;
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _table = [[[NSTableView alloc] initWithFrame:(NSRect){NSZeroPoint, _scroll.contentSize}] autorelease];
    _table.rowHeight = 22;
    _table.usesAlternatingRowBackgroundColors = YES;
    for (NSArray *c in @[ @[ @"site", @"Website" ], @[ @"user", @"User Name" ] ]) {
        NSTableColumn *k = [[[NSTableColumn alloc] initWithIdentifier:c[0]] autorelease];
        k.title = c[1];
        k.editable = NO;
        k.width = floor((_scroll.contentSize.width - 6) / 2);
        [_table addTableColumn:k];
    }
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.doubleAction = choosing ? @selector(fill:) : @selector(copyPassword:);
    _scroll.documentView = _table;
    [self addSubview:_scroll];
    _none = [NSTextField labelWithString:@""];
    _none.textColor = [NSColor secondaryLabelColor];
    _none.alignment = NSTextAlignmentCenter;
    _none.frame = NSMakeRect(40, h / 2 - 20, w - 80, 20);
    _none.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin | NSViewMaxYMargin;
    [self addSubview:_none];
    _buttons = [[NSMutableArray alloc] init];
    CGFloat x = 14;
    for (NSArray *b in @[
             @[ @"Copy User Name", @"copyUser:" ], @[ @"Copy Password", @"copyPassword:" ], @[ @"Delete…", @"remove:" ]
         ]) {
        NSButton *n = button(self, b[0], NSSelectorFromString(b[1]));
        n.frameOrigin = NSMakePoint(x, 14);
        x += NSWidth(n.frame) + 4;
        [_buttons addObject:n];
    }
    if (choosing) {
        NSButton *f = button(self, @"Fill In", @selector(fill:)), *c = button(self, @"Cancel", @selector(cancel:));
        f.keyEquivalent = @"\r";
        c.keyEquivalent = @"\033";
        f.frameOrigin = NSMakePoint(w - 14 - NSWidth(f.frame), 14);
        c.frameOrigin = NSMakePoint(NSMinX(f.frame) - 4 - NSWidth(c.frame), 14);
        f.autoresizingMask = c.autoresizingMask = NSViewMinXMargin;
        [_buttons addObject:f];
    }
    [self read];
    return self;
}

- (void)dealloc {
    _table.dataSource = nil;
    _table.delegate = nil;
    _search.delegate = nil;
    [_all release];
    [_shown release];
    [_buttons release];
    [chosen release];
    [super dealloc];
}

- (void)read {
    NSArray *a = [store() savedAccountsWithPasswordsExcludingNeverSaveMarkerPasswords];
    if ([a isKindOfClass:[NSSet class]]) a = [(NSSet *)a allObjects];
    a = [a sortedArrayUsingComparator:^NSComparisonResult(id x, id y) {
        NSComparisonResult r = [[x highLevelDomain] ?: @"" localizedCaseInsensitiveCompare:[y highLevelDomain] ?: @""];
        return r ?: [[x user] ?: @"" localizedCaseInsensitiveCompare:[y user] ?: @""];
    }];
    [_all release];
    _all = [a retain];
    [self narrow];
}

- (void)narrow {
    NSString *s = _search.stringValue;
    NSArray *a = _all;
    if (s.length) {
        a = [_all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id x, NSDictionary *b) {
                      return [[x highLevelDomain] ?: @"" rangeOfString:s options:NSCaseInsensitiveSearch].length ||
                             [[x user] ?: @"" rangeOfString:s options:NSCaseInsensitiveSearch].length;
                  }]];
    }
    [_shown release];
    _shown = [a retain];
    _none.stringValue = a.count      ? @""
                        : _all.count ? @"Nothing found."
                                     : @"No passwords saved yet. Safari asks when you sign in somewhere.";
    [_table reloadData];
    _scroll.hidden = !a.count;
    if (a.count && _table.selectedRow < 0)
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self mark];
}

- (void)mark {
    BOOL any = [self account] != nil;
    for (NSButton *b in _buttons)
        b.enabled = any;
}

- (id)account {
    NSInteger r = _table.selectedRow;
    return r >= 0 && r < (NSInteger)_shown.count ? _shown[r] : nil;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t {
    return _shown.count;
}

- (id)tableView:(NSTableView *)t objectValueForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    if (r < 0 || r >= (NSInteger)_shown.count) return @"";
    return ([c.identifier isEqual:@"site"] ? [_shown[r] highLevelDomain] : [_shown[r] user]) ?: @"";
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    [self mark];
}

- (void)controlTextDidChange:(NSNotification *)n {
    [self narrow];
}

static void copyText(NSString *s) {
    if (!s) return;
    NSPasteboard *p = [NSPasteboard generalPasteboard];
    [p clearContents];
    [p setString:s forType:NSPasteboardTypeString];
}

- (void)copyUser:(id)s {
    copyText([[self account] user]);
}

- (void)copyPassword:(id)s {
    copyText([[self account] password]);
}

- (void)remove:(id)s {
    id a = [[[self account] retain] autorelease];
    if (!a) return;
    NSAlert *q = [[[NSAlert alloc] init] autorelease];
    q.messageText = [NSString stringWithFormat:@"Delete the password for “%@”?", [a highLevelDomain]];
    q.informativeText =
        [NSString stringWithFormat:@"Safari will no longer fill in the password of %@. This can’t be undone.",
                                   [[a user] length] ? [a user] : @"this website"];
    [q addButtonWithTitle:@"Delete"];
    [q addButtonWithTitle:@"Cancel"];
    [q beginSheetModalForWindow:self.window
              completionHandler:^(NSModalResponse r) {
                  if (r == NSAlertFirstButtonReturn) {
                      [store()
                          removeCredentialTypes:[a credentialTypes]
                                forSavedAccount:a
                              completionHandler:^{ dispatch_async(dispatch_get_main_queue(), ^{ [self read]; }); }];
                  }
              }];
}

- (void)done:(id)a {
    void (^h)(id) = [[chosen retain] autorelease];
    self.chosen = nil;
    if (h) h(a);
}

- (void)fill:(id)s {
    id a = [self account];
    if (a) [self done:a];
}

- (void)cancel:(id)s {
    [self done:nil];
}

@end

// preferences.m
NSView *SOWPasswordPane(NSRect r) { return [[[SOWPasswordList alloc] initWithFrame:r choosing:NO] autorelease]; }

static NSView *page(NSView *v) {
    if (v.hidden) return nil;
    if ([v isKindOfClass:objc_getClass("WKWebView")]) return v;
    for (NSView *w in v.subviews.reverseObjectEnumerator) {
        NSView *p = page(w);
        if (p) return p;
    }
    return nil;
}

static NSString *const fill =
    @"const at = document.activeElement, open = e => !e.disabled && !e.readOnly && e.getClientRects().length, all = "
    @"[...document.querySelectorAll('input')].filter(open), text = e => ['text', 'email', 'tel', 'url', "
    @"'number'].includes(e.type);"
     "const mine = at && at.form ? all.filter(e => e.form == at.form) : all, secret = at && at.type == 'password' ? at "
     ": mine.find(e => e.type == 'password') || all.find(e => e.type == 'password');"
     "const name = at && all.includes(at) && text(at) ? at : all.slice(0, secret ? all.indexOf(secret) : "
     "0).reverse().find(text);"
     "const put = (e, v) => { if (!e || !v) return; e.value = v; e.dispatchEvent(new InputEvent('input', { bubbles: "
     "true, inputType: 'insertReplacementText', data: v })); e.dispatchEvent(new Event('change', { bubbles: true })); "
     "};"
     "if (at) at.blur(); put(name, user); put(secret, password);"
     "const go = secret && secret.form && secret.form.querySelector('button:not([type=button]):not([type=reset]), "
     "input[type=submit]'); if (go) go.focus();";
static void (*old_sheet)(NSWindow *, SEL, NSWindow *, void (^)(NSModalResponse));

static BOOL has(NSView *v, const char *name) {
    if (strstr(object_getClassName(v), name)) return YES;
    for (NSView *w in v.subviews)
        if (has(w, name)) return YES;
    return NO;
}

static void sheet(NSWindow *self, SEL s, NSWindow *w, void (^h)(NSModalResponse)) {
    if (!has(w.contentView, "PMPasswordAutoFillPocketView")) return old_sheet(self, s, w, h);
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 600, 380)
                                            styleMask:NSWindowStyleMaskTitled
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    p.releasedWhenClosed = NO;
    SOWPasswordList *l = [[[SOWPasswordList alloc] initWithFrame:NSMakeRect(0, 0, 600, 380) choosing:YES] autorelease];
    [p.contentView addSubview:l];
    NSWindow *over = self;
    h = [[h copy] autorelease];
    l.chosen = ^(id a) {
        [over endSheet:p];
        [p orderOut:nil];
        if (h) h(NSModalResponseCancel);
        if (!a) return;
        NSView *v = page(over.contentView);
        [over makeFirstResponder:v];
        [v callAsyncJavaScript:fill
                     arguments:@{@"user" : [a user] ?: @"", @"password" : [a password] ?: @""}
                       inFrame:nil
                inContentWorld:[objc_getClass("WKContentWorld") defaultClientWorld]
             completionHandler:^(id r, NSError *e) {
                 if (e) NSLog(@"filling in: %@", e);
             }];
    };
    old_sheet(self, s, p, ^(NSModalResponse r) { [p autorelease]; });
}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE")) return;
    Method m = class_getInstanceMethod([NSWindow class], @selector(beginSheet:completionHandler:));
    if (m) old_sheet = (void *)method_setImplementation(m, (IMP)sheet);
}

// After "Use Strong Password" and the like Safari introduces Apple's Passwords app in a second panel, once. Its
// SwiftUI view stays empty here, and that app does not exist: a grey box was left beside the field.
static BOOL noIntroduction(id self, SEL s) { return NO; }

__attribute__((constructor)) static void introductions(void) {
    Class c = object_getClass(objc_getClass("PMSafariAutoFillStrongPasswordIntroductionViewController"));
    if (!c || getenv("SOW_SERVICE")) return;
    for (NSString *n in @[
             @"shouldShowView", @"shouldShowViewsInMode:", @"shouldShowLoginIntroduction",
             @"shouldShowStrongPasswordIntroduction", @"shouldShowStrongPasswordSavedView",
             @"shouldShowICloudKeychainSyncingView"
         ]) {
        Method m = class_getInstanceMethod(c, NSSelectorFromString(n));
        if (m) method_setImplementation(m, (IMP)noIntroduction);
    }
}
