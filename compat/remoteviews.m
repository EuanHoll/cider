// Two controls of the settings are drawn by a separate process on macOS, so that no other program can press them: the
// homepage and the checkbox for the Develop menu. That process can't run here. They are made in Safari itself and
// report what the user does the same way.
#import "sow.h"
#include <mach/message.h>
#include <unistd.h>

@interface NSObject (RemoteHosts)
- (NSURL *)safari_bestURLForUserTypedString;
- (void)tryApplyingHomepageURL:(NSURL *)url sandboxExtensionToken:(id)token completionHandler:(void (^)(void))done;
- (void)setShowDevelopMenu:(BOOL)on;
- (void)setDownloadLocationURL:(NSURL *)folder;
- (NSURL *)_defaultDownloadLocationURL;
- (id)initWithPID:(int)pid auditToken:(audit_token_t)token;
@end

@interface SOWRemoteSide : NSObject {
@public
    id host;
    NSView *view;
    NSTextField *field;
    NSButton *develop;
    NSString *homepage;
}
@end

@implementation SOWRemoteSide

- (id)initWithField:(BOOL)homepage {
    self = [super init];
    NSControl *c;
    if (homepage) {
        field = [NSTextField new];
        field.editable = field.bezeled = field.drawsBackground = YES;
        field.textColor = [NSColor controlTextColor];
        field.target = self;
        field.action = @selector(homepageEntered:);
        c = field;
        ((NSTextFieldCell *)field.cell).sendsActionOnEndEditing = YES;
        ((NSTextFieldCell *)field.cell).scrollable = YES;
    } else {
        develop = [[NSButton checkboxWithTitle:@"Show features for web developers"
                                        target:self
                                        action:@selector(developClicked:)] retain];
        c = develop;
    }
    c.font = [NSFont systemFontOfSize:13];
    c.translatesAutoresizingMaskIntoConstraints = NO;
    // Room for the focus ring, which the settings pane allows for
    view = [NSView new];
    [view addSubview:c];
    CGFloat edge = 5;
    [NSLayoutConstraint activateConstraints:@[
        [c.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:edge],
        [c.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-edge],
        [c.topAnchor constraintEqualToAnchor:view.topAnchor constant:edge],
        [c.bottomAnchor constraintEqualToAnchor:view.bottomAnchor constant:-edge]
    ]];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refresh)
                                                 name:NSUserDefaultsDidChangeNotification
                                               object:nil];
    [self refresh];
    return self;
}

- (void)refresh {
    if (![NSThread isMainThread]) return (void)[self performSelectorOnMainThread:_cmd withObject:nil waitUntilDone:NO];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *url = [d stringForKey:@"HomePage"] ?: @"";
    if (field && ![homepage isEqual:url]) {
        [homepage release];
        homepage = [url copy];
        [field abortEditing];
        field.stringValue = url;
    }
    if (develop) develop.state = [d boolForKey:@"IncludeDevelopMenu"];
}

- (void)homepageEntered:(NSTextField *)f {
    if ([f.stringValue isEqual:homepage]) return;
    [host tryApplyingHomepageURL:[f.stringValue safari_bestURLForUserTypedString]
           sandboxExtensionToken:nil
               completionHandler:^{
                   [homepage release];
                   homepage = nil;
                   [self performSelectorOnMainThread:@selector(refresh) withObject:nil waitUntilDone:NO];
               }];
}

- (void)developClicked:(NSButton *)b {
    [host setShowDevelopMenu:b.state == NSControlStateValueOn];
}

// What the settings ask of the other side.
- (void)setFieldIsEnabled:(BOOL)on {
    field.enabled = on;
}

- (void)setFieldToolTip:(NSString *)tip {
    field.toolTip = tip;
}

// The settings close or change pane once this has answered.
- (void)performHomepageUpdateOnlyIfFieldIsFirstResponder:(BOOL)editing
                         handlerToUnblockUserInteraction:(void (^)(long, long))done {
    if (!editing || field.currentEditor) [self homepageEntered:field];
    if (done) done(0, 0);
}

- (void)makeFieldFirstResponder {
    [field.window makeFirstResponder:field];
}

@end

static char sideKey;

static id side(id host) { return objc_getAssociatedObject(host, &sideKey); }

static void request(Class self, SEL s, id parameters, void (^connected)(id, NSError *)) {
    BOOL homepage = self == objc_getClass("HomepageHostViewController"),
         develop = self == objc_getClass("EnableDevelopMenuButtonHostViewController");
    // The panels that ask where to put a download or a saved page. Safari has the code of the other side of these,
    // too.
    Class panels = self == objc_getClass("DownloadLocationRemoteViewController")
                       ? objc_getClass("DownloadLocationServiceViewController")
                       : Nil;
    if (!homepage && !develop && !panels) return;
    id host = [[self alloc] init], other;
    if (panels) {
        other = [[panels alloc] init];
        objc_setAssociatedObject(other, &sideKey, host, OBJC_ASSOCIATION_ASSIGN);
    } else {
        SOWRemoteSide *r = other = [[SOWRemoteSide alloc] initWithField:homepage];
        r->host = host;
    }
    objc_setAssociatedObject(host, &sideKey, other, OBJC_ASSOCIATION_RETAIN);
    [other release];
    connected = [connected copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        connected(host, nil);
        [connected release];
    });
}

static void withSide(id self, SEL s, void (^use)(NSError *, id), id failed) {
    id r = side(self);
    if (r) use(nil, r);
}

static NSView *view(id self, SEL s) {
    id r = side(self);
    return [r isKindOfClass:[SOWRemoteSide class]] ? ((SOWRemoteSide *)r)->view : [r view];
}

static char viewKey;

static void setPanelView(id self, SEL s, NSView *v) {
    objc_setAssociatedObject(self, &viewKey, v, OBJC_ASSOCIATION_RETAIN);
}

static NSView *panelView(id self, SEL s) {
    if (!objc_getAssociatedObject(self, &viewKey)) {
        setPanelView(self, s, [[NSView new] autorelease]);
        if ([self respondsToSelector:@selector(loadView)]) [self loadView];
    }
    return objc_getAssociatedObject(self, &viewKey);
}

// On macOS the broker below shows those panels, so it is the broker that they save the chosen download folder with.
// The one they get here hands the folder to the real one through the preferences, with the time, so that the same
// folder counts again later, and reads what the real one has saved.
#define APP CFSTR("com.apple.SafariTechnologyPreview")
#define FOLDER CFSTR("SOWDownloadFolder")

static id broker(id self, SEL s) {
    static id b;
    if (!b) {
        b = [[objc_getClass("SafariSandboxBroker") alloc] initWithPID:getpid()
                                                           auditToken:(audit_token_t){.val = {[5] = getpid()}}];
    }
    return b;
}

// Its answers come on a queue of its own. From another process they reach a view controller on the main thread, and
// WebKit insists on that.
extern const char *_Block_signature(void *);

static id onMain(id block) {
    NSMethodSignature *g = block ? [NSMethodSignature signatureWithObjCTypes:_Block_signature(block)] : nil;
    if (!g || g.numberOfArguments > 5) return block;
    for (NSUInteger i = 1; i < g.numberOfArguments; i++) {
        if (*[g getArgumentTypeAtIndex:i] != '@') {
            NSLog(@"[remoteviews] an answer of type %s stays on its thread", _Block_signature(block));
            return block;
        }
    }
    NSUInteger n = g.numberOfArguments - 1;
    block = [[block copy] autorelease];
    return [[^(id a, id b, id c, id d) {
        id v[4] = {n > 0 ? a : nil, n > 1 ? b : nil, n > 2 ? c : nil, n > 3 ? d : nil};
        NSMutableArray *keep = [NSMutableArray array];
        for (int i = 0; i < 4; i++)
            if (v[i]) [keep addObject:v[i]];
        id w = v[0], x = v[1], y = v[2], z = v[3];
        [keep retain];
        void (^say)(id, id, id, id) = [block retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            say(w, x, y, z);
            [keep release];
            [say release];
        });
    } copy] autorelease];
}

static void (*old_bundle)(id, SEL, NSString *, NSURL *, NSArray *, BOOL, id),
    (*old_unpack)(id, SEL, NSURL *, NSUInteger, id);

static void bundle(id self, SEL s, NSString *name, NSURL *in, NSArray *tags, BOOL over, id done) {
    old_bundle(self, s, name, in, tags, over, onMain(done));
}

static void unpack(id self, SEL s, NSURL *u, NSUInteger type, id done) { old_unpack(self, s, u, type, onMain(done)); }

static NSURL *folder(id self, SEL s) {
    CFPreferencesAppSynchronize(APP);
    NSArray *f = [(id)CFPreferencesCopyAppValue(FOLDER, APP) autorelease];
    return f.count == 2 ? [NSURL fileURLWithPath:f[1] isDirectory:YES] : [self _defaultDownloadLocationURL];
}

static void chooseFolder(id self, SEL s, NSURL *folder) {
    CFPreferencesSetAppValue(
        FOLDER, (CFTypeRef)(folder ? @[ @([NSDate timeIntervalSinceReferenceDate]), folder.path ] : nil), APP);
    CFPreferencesAppSynchronize(APP);
}

// Safari asks its broker for that folder before it shows the first menu of a page, which waited most of a second
// until that program had started. Unless the user has chosen another one it is known here.
typedef void (^Where)(NSURL *, BOOL, BOOL);
static void (*old_where)(id, SEL, Where);

static void where(id self, SEL s, Where done) {
    CFPreferencesAppSynchronize(APP);
    NSArray *own = [(id)CFPreferencesCopyAppValue(FOLDER, APP) autorelease];
    NSString *usual = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES).firstObject;
    BOOL dir = NO;
    if (own || !usual || !done || strcmp(_Block_signature(done) ?: "", "v24@?0@\"NSURL\"8c16c20") ||
        ![[NSFileManager defaultManager] fileExistsAtPath:usual isDirectory:&dir] || !dir)
        return old_where(self, s, done);
    NSURL *u = [NSURL fileURLWithPath:usual isDirectory:YES];
    dispatch_async(dispatch_get_main_queue(), ^{ done(u, NO, NO); });
}

static BOOL alwaysAsks(id self, SEL s) {
    CFStringRef real = CFSTR("com.apple.SafariTechnologyPreview.SandboxBroker");
    CFPreferencesAppSynchronize(real);
    return CFPreferencesGetAppBooleanValue(CFSTR("AlwaysPromptForDownloadFolder"), real, NULL);
}

// Safari's sandbox broker only lets it have the Develop menu when the checkbox is on. It looks where its own checkbox
// would have saved that.
static BOOL developerMode(id self, SEL s) {
    CFPreferencesAppSynchronize(APP);
    return CFPreferencesGetAppBooleanValue(CFSTR("IncludeDevelopMenu"), APP, NULL);
}

static void takeFolder(id broker) {
    CFPreferencesAppSynchronize(APP);
    NSArray *new = [ (id)CFPreferencesCopyAppValue(FOLDER, APP) autorelease ];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (new.count == 2 && ![new isEqual:[ d objectForKey : (id)FOLDER ]]) {
        [broker setDownloadLocationURL:[NSURL fileURLWithPath:new[1] isDirectory:YES]];
        [d setObject:new forKey:(id)FOLDER];
        [d synchronize];
    }
}

static void (*old_getFolder)(id, SEL, id), (*old_ask)(id, SEL, BOOL, id);

static void getFolder(id self, SEL s, id done) {
    takeFolder(self);
    old_getFolder(self, s, done);
}

static void askAlways(id self, SEL s, BOOL on, id done) {
    takeFolder(self);
    old_ask(self, s, on, done);
}

__attribute__((constructor)) static void install(void) {
    if (getenv("SOW_SERVICE")) {
        Class b = objc_getClass("SafariSandboxBroker");
        Method m;
        if ((m = class_getInstanceMethod(b, sel_registerName("_isDeveloperModeEnabled"))))
            method_setImplementation(m, (IMP)developerMode);
        if ((m = class_getInstanceMethod(b, sel_registerName("getDownloadLocationURLWithCompletionHandler:"))))
            old_getFolder = (void *)method_setImplementation(m, (IMP)getFolder);
        if ((m = class_getInstanceMethod(b,
                                         sel_registerName("setShouldAlwaysPromptForDownloadPath:completionHandler:"))))
            old_ask = (void *)method_setImplementation(m, (IMP)askAlways);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ // in Safari its classes come later
            Method m = class_getInstanceMethod(objc_getClass("DownloadLocationServiceViewController"),
                                               sel_registerName("_sharedSandboxBroker"));
            if (m) method_setImplementation(m, (IMP)broker);
            if ((m = class_getInstanceMethod(objc_getClass("SafariSandboxBroker"), @selector(setDownloadLocationURL:))))
                method_setImplementation(m, (IMP)chooseFolder);
            if ((m = class_getInstanceMethod(
                     objc_getClass("SafariSandboxBroker"),
                     sel_registerName(
                         "createDownloadBundleWithSuggestedFilename:inFolderAtURL:tagNames:allowsOverwrite:completionHandler:"))))
                old_bundle = (void *)method_setImplementation(m, (IMP)bundle);
            if ((m = class_getInstanceMethod(
                     objc_getClass("SafariSandboxBroker"),
                     sel_registerName("extractDownloadedArchiveWithURL:ofType:completionHandler:"))))
                old_unpack = (void *)method_setImplementation(m, (IMP)unpack);
            if ((m = class_getInstanceMethod(objc_getClass("SafariSandboxBroker"),
                                             sel_registerName("downloadLocationURL"))))
                method_setImplementation(m, (IMP)folder);
            if ((m = class_getInstanceMethod(objc_getClass("SafariSandboxBroker"),
                                             sel_registerName("alwaysPromptForDownloadFolder"))))
                method_setImplementation(m, (IMP)alwaysAsks);
            if ((m = class_getInstanceMethod(objc_getClass("DownloadsManager"),
                                             sel_registerName("getDownloadLocationURLWithCompletionHandler:"))))
                old_where = (void *)method_setImplementation(m, (IMP)where);
        });
    }
    Class c = objc_getClass("NSRemoteViewController");
    if (!c) return;
    class_addMethod(object_getClass(c), sel_registerName("requestViewController:connectionHandler:"), (IMP)request,
                    "v@:@@?");
    class_addMethod(c, @selector(view), (IMP)view, "@@:");
    class_addMethod(c, sel_registerName("serviceViewControllerProxy"), (IMP)side, "@@:");
    class_addMethod(c, sel_registerName("serviceViewControllerProxyWithErrorHandler:"), (IMP)side, "@@:@?");
    if (!(c = objc_getClass("NSServiceViewController"))) return;
    class_addMethod(c, sel_registerName("remoteViewControllerProxy"), (IMP)side, "@@:");
    class_addMethod(c, sel_registerName("remoteViewControllerProxyWithErrorHandler:"), (IMP)side, "@@:@?");
    class_addMethod(c, sel_registerName("remoteViewControllerProxy:withProxyErrorHandler:"), (IMP)withSide, "v@:@?@?");
    class_addMethod(c, @selector(view), (IMP)panelView, "@@:");
    class_addMethod(c, @selector(setView:), (IMP)setPanelView, "v@:@");
}
