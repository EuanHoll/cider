// NSPreferences and NSPreferencesModule: a settings window with a toolbar of panes, each pane loaded from its own
// nib. stubs/AppKit.m declares the classes; the method names are the ones Safari calls or overrides.
#import "sow.h"
NSView *SOWPasswordPane(NSRect r); // passwordlist.m

@interface NSPreferences : NSObject {
@public
    NSWindow *_preferencesPanel;
    id _currentModule;
    NSMutableArray *_preferenceTitles, *_preferenceModules;
}
- (void)showPreferencesPanelForOwner:(id)owner;
@end

@interface NSPreferencesModule : NSObject {
@public
    id _preferencesView;
}
- (NSString *)preferencesNibName;
- (NSView *)viewForPreferenceNamed:(NSString *)name;
- (NSImage *)imageForPreferenceNamed:(NSString *)name;
- (NSString *)titleForIdentifier:(NSString *)identifier;
- (void)initializeFromDefaults;
- (void)willBeDisplayed;
- (void)moduleWasInstalled;
- (void)moduleWillBeRemoved;
- (void)saveChanges;
- (BOOL)isResizable;
- (BOOL)hasChangesPending;
- (BOOL)preferencesWindowShouldClose;
- (NSSize)minSize;
@end

@interface NSToolbar (Compat)
- (NSSize)_minimumWindowSizeEnsuringVisibilityOfItem:(id)item;
@end

@interface SOWSettingsPanel : NSPanel
@end

@implementation SOWSettingsPanel

// See _updateToolbar
- (void)setToolbar:(NSToolbar *)t {
    if (t) [super setToolbar:t];
}

@end

static Class gClass;
static NSPreferences *gShared;

@interface NSPreferences (Compat) <NSToolbarDelegate, NSWindowDelegate>
@end

@implementation NSPreferences (Compat)

+ (void)setDefaultPreferencesClass:(Class)c {
    gClass = c;
}

+ (Class)defaultPreferencesClass {
    return gClass ?: [NSPreferences class];
}

+ (id)sharedPreferences {
    if (!gShared) gShared = [[self defaultPreferencesClass] new];
    return gShared;
}

- (id)init {
    if (!(self = [super init])) return nil;
    _preferenceTitles = [NSMutableArray new];
    _preferenceModules = [NSMutableArray new];
    _preferencesPanel =
        [[SOWSettingsPanel alloc] initWithContentRect:NSMakeRect(0, 0, 720, 400)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:YES];
    [_preferencesPanel setReleasedWhenClosed:NO];
    [(NSPanel *)_preferencesPanel setHidesOnDeactivate:NO];
    _preferencesPanel.delegate = self;
    [self _updateToolbar];
    return self;
}

- (void)addPreferenceNamed:(NSString *)title owner:(id)module {
    if (!title || !module || [_preferenceModules containsObject:module]) return;
    [_preferenceTitles addObject:title];
    [_preferenceModules addObject:module];
    NSToolbar *t = _preferencesPanel.toolbar;
    [t insertItemWithItemIdentifier:title atIndex:t.items.count];
}

// When panes come or go, Safari changes the lists itself, takes the toolbar away and asks for a new one. The old one
// gets the difference.
- (void)_updateToolbar {
    NSToolbar *t = _preferencesPanel.toolbar;
    if (!t) {
        t = [[[NSToolbar alloc] initWithIdentifier:@"NSPreferences"] autorelease];
        t.delegate = self;
        t.allowsUserCustomization = NO;
        t.displayMode = NSToolbarDisplayModeIconAndLabel;
        _preferencesPanel.toolbar = t;
    }
    for (NSInteger i = t.items.count - 1; i >= 0; i--)
        if (![_preferenceTitles containsObject:t.items[i].itemIdentifier]) [t removeItemAtIndex:i];
    for (NSUInteger i = 0; i < _preferenceTitles.count; i++) {
        if (i >= t.items.count || ![t.items[i].itemIdentifier isEqual:_preferenceTitles[i]])
            [t insertItemWithItemIdentifier:_preferenceTitles[i] atIndex:i];
    }
    if (_currentModule) t.selectedItemIdentifier = [self _itemIdentifierForModule:_currentModule];
}

- (BOOL)usesButtons {
    return NO;
}

- (NSString *)_itemIdentifierForModule:(id)module {
    NSUInteger i = [_preferenceModules indexOfObject:module];
    return i == NSNotFound ? nil : _preferenceTitles[i];
}

- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)t {
    return _preferenceTitles;
}

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)t {
    return _preferenceTitles;
}

- (NSArray *)toolbarSelectableItemIdentifiers:(NSToolbar *)t {
    return _preferenceTitles;
}

- (NSToolbarItem *)toolbar:(NSToolbar *)t
        itemForItemIdentifier:(NSString *)name
    willBeInsertedIntoToolbar:(BOOL)inserted {
    NSUInteger i = [_preferenceTitles indexOfObject:name];
    if (i == NSNotFound) return nil;
    NSToolbarItem *item = [[[NSToolbarItem alloc] initWithItemIdentifier:name] autorelease];
    item.label = name;
    item.target = self;
    item.action = @selector(toolbarItemClicked:);
    NSImage *image = [_preferenceModules[i] imageForPreferenceNamed:name];
    if (image) item.image = image;
    return item;
}

- (void)toolbarItemClicked:(NSToolbarItem *)item {
    NSUInteger i = [_preferenceTitles indexOfObject:item.itemIdentifier];
    if (i != NSNotFound) [self _selectModuleOwner:_preferenceModules[i]];
}

// The window takes the size that the pane's constraints ask for, and is never narrower than its toolbar. Its top edge
// stays in place.
- (void)_fitPane:(NSView *)view {
    // Another pane was chosen in the meantime
    BOOL shown = view.window == _preferencesPanel;
    if (!shown && _preferencesPanel.contentView.subviews.count) return;
    // A pane is often a box whose constraints are partly its own and partly those of its content view.
    NSSize size = view.frame.size, minimum = [_currentModule minSize],
           bar = [_preferencesPanel.toolbar _minimumWindowSizeEnsuringVisibilityOfItem:nil];
    size.width = MAX(MAX(size.width, minimum.width), bar.width);
    size.height = MAX(size.height, minimum.height);
    for (NSView *v in
         [@[ view ] arrayByAddingObjectsFromArray:[view isKindOfClass:[NSBox class]] ? view.subviews : @[]]) {
        NSSize fitting = v.fittingSize;
        size.width = MAX(size.width, fitting.width);
        size.height = MAX(size.height, fitting.height);
        if (getenv("SOW_LOG")) {
            NSLog(@"pane %@ is %@ asks %@ minimum %@", [_currentModule class], NSStringFromSize(view.frame.size),
                  NSStringFromSize(fitting), NSStringFromSize(minimum));
        }
    }
    NSRect frame = _preferencesPanel.frame,
           wanted = [_preferencesPanel frameRectForContentRect:(NSRect){NSZeroPoint, size}];
    wanted.origin = NSMakePoint(NSMinX(frame), NSMaxY(frame) - wanted.size.height);
    if (!NSEqualRects(frame, wanted)) [_preferencesPanel setFrame:wanted display:shown];
    view.frame = (NSRect){NSZeroPoint, _preferencesPanel.contentView.bounds.size};
}

// What is in a pane may only have its size after the window has fitted it.
- (void)windowDidResize:(NSNotification *)n {
    NSView *view = _preferencesPanel.contentView.subviews.firstObject;
    if (!view) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_fitPane:) object:view];
    [self performSelector:@selector(_fitPane:) withObject:view afterDelay:0];
}

// The Passwords pane only points to Apple's Passwords app, with a SwiftUI view that can't be drawn here. The list is
// our own (passwordlist.m).
- (void)_explainPasswordsIn:(NSView *)view {
    if (![_currentModule isKindOfClass:objc_getClass("PasswordsPreferences")]) return;
    for (NSView *v in view.subviews)
        if ([v isKindOfClass:objc_getClass("SOWPasswordList")]) return;
    [view addSubview:SOWPasswordPane(view.bounds)];
}

- (void)_selectModuleOwner:(NSPreferencesModule *)module {
    NSUInteger i = [_preferenceModules indexOfObject:module];
    if (i == NSNotFound) return;
    NSString *title = _preferenceTitles[i];
    _preferencesPanel.toolbar.selectedItemIdentifier = title;
    if (module == _currentModule) return;
    NSView *view = [module viewForPreferenceNamed:title];
    if (!view) {
        NSLog(@"no view for settings pane %@", title);
        return;
    }
    [_currentModule moduleWillBeRemoved];
    for (NSView *old in [[_preferencesPanel.contentView.subviews copy] autorelease])
        [old removeFromSuperview];
    _currentModule = module;
    [module initializeFromDefaults];
    [module willBeDisplayed];
    _preferencesPanel.styleMask = [module isResizable] ? _preferencesPanel.styleMask | NSWindowStyleMaskResizable
                                                       : _preferencesPanel.styleMask & ~NSWindowStyleMaskResizable;
    NSView *inner = [view isKindOfClass:[NSBox class]] && view.subviews.count == 1 ? view.subviews[0] : view;
    [self _fitPane:view];
    if (inner != view) {
        inner.frame = view.bounds;
        inner.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    }
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_preferencesPanel.contentView addSubview:view];
    _preferencesPanel.title = [module titleForIdentifier:title] ?: title;
    [module moduleWasInstalled];
    // Panes add rows while they are being installed.
    [self _fitPane:view];
    [self performSelector:@selector(_fitPane:) withObject:view afterDelay:0];
    [self _explainPasswordsIn:view];
    [_preferencesPanel display];
}

- (void)showPreferencesPanel {
    [self showPreferencesPanelForOwner:nil];
}

- (void)showPreferencesPanelForOwner:(id)owner {
    BOOL wasVisible = _preferencesPanel.visible;
    [self _selectModuleOwner:owner ?: _currentModule ?: _preferenceModules.firstObject];
    if (!wasVisible) [_preferencesPanel center];
    [_preferencesPanel makeKeyAndOrderFront:nil];
}

- (BOOL)windowShouldClose:(id)sender {
    if (![_currentModule preferencesWindowShouldClose]) return NO;
    if ([_currentModule hasChangesPending]) [_currentModule saveChanges];
    return YES;
}

- (void)ok:(id)sender {
    [_currentModule saveChanges];
    [_preferencesPanel performClose:sender];
}

- (void)cancel:(id)sender {
    [_preferencesPanel performClose:sender];
}

@end

@implementation NSPreferencesModule (Compat)

+ (id)sharedInstance {
    id me = objc_getAssociatedObject(self, _cmd);
    if (!me) {
        me = [[self new] autorelease];
        objc_setAssociatedObject(self, _cmd, me, OBJC_ASSOCIATION_RETAIN);
    }
    return me;
}

- (NSString *)preferencesNibName {
    return NSStringFromClass([self class]);
}

- (void)setPreferencesView:(id)view {
    if (view != _preferencesView) {
        [_preferencesView release];
        _preferencesView = [view retain];
    }
}

- (id)preferencesView {
    return _preferencesView;
}

- (NSView *)viewForPreferenceNamed:(NSString *)name {
    if (!_preferencesView) {
        NSString *nib = [self preferencesNibName];
        // The panes' nibs are partly in the app and partly in the framework that has the class.
        for (NSBundle *b in @[ [NSBundle mainBundle], [NSBundle bundleForClass:[self class]] ]) {
            if (![b pathForResource:nib ofType:@"nib"]) continue;
            NSArray *objects = nil;
            if ([b loadNibNamed:nib owner:self topLevelObjects:&objects]) {
                objc_setAssociatedObject(self, _cmd, objects, OBJC_ASSOCIATION_RETAIN);
                break;
            }
        }
    }
    return [_preferencesView isKindOfClass:[NSWindow class]] ? [(NSWindow *)_preferencesView contentView]
                                                             : _preferencesView;
}

- (NSImage *)imageForPreferenceNamed:(NSString *)name {
    return [NSImage imageNamed:name];
}

- (NSString *)titleForIdentifier:(NSString *)identifier {
    return identifier;
}

- (void)initializeFromDefaults {
}

- (void)willBeDisplayed {
}

- (void)moduleWasInstalled {
}

- (void)moduleWillBeRemoved {
}

- (void)saveChanges {
}

- (void)didChange {
}

- (BOOL)isResizable {
    return NO;
}

- (BOOL)hasChangesPending {
    return NO;
}

- (BOOL)preferencesWindowShouldClose {
    return YES;
}

- (BOOL)moduleCanBeRemoved {
    return YES;
}

- (NSSize)minSize {
    return [objc_getAssociatedObject(self, _cmd) sizeValue];
}

- (void)setMinSize:(NSSize)size {
    objc_setAssociatedObject(self, @selector(minSize), [NSValue valueWithSize:size], OBJC_ASSOCIATION_RETAIN);
}

@end

// Since macOS 13, AppKit calls this menu item Settings, whatever the app's own files say.
static void (*old_setMainMenu)(NSApplication *, SEL, NSMenu *);

static void setMainMenu(NSApplication *self, SEL s, NSMenu *m) {
    old_setMainMenu(self, s, m);
    for (NSMenuItem *i in m.numberOfItems ? [m itemAtIndex:0].submenu.itemArray : nil)
        if ([i.title isEqual:@"Preferences…"] || [i.title isEqual:@"Preferences..."]) i.title = @"Settings…";
}

__attribute__((constructor)) static void SOWInstallSettingsName(void) {
    Method m = class_getInstanceMethod([NSApplication class], @selector(setMainMenu:));
    old_setMainMenu = (void *)method_setImplementation(m, (IMP)setMainMenu);
}
