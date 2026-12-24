// Asking the user for Touch ID or the login password. Darling has neither, so nobody is ever reported as identified,
// and Safari leaves the settings it protects this way (feature flags, developer options) as they are. It says nothing
// about that, so a message explains it.
#import "sow.h"

static NSError *noPassword(void) {
    return [NSError errorWithDomain:@"com.apple.LocalAuthentication"
                               code:-5
                           userInfo:@{NSLocalizedDescriptionKey : @"Passcode not set."}];
}

static BOOL canEvaluate(id self, SEL s, NSInteger policy, NSError **e) {
    if (e) *e = noPassword();
    return NO;
}

static void evaluate(id self, SEL s, NSInteger policy, NSString *reason, void (^reply)(BOOL, NSError *)) {
    reply = [[reply copy] autorelease];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ reply(NO, noPassword()); });
}

static BOOL shown;

static void explain(void) {
    if (shown) return;
    shown = YES;
    // After the question that some of these settings ask has gone.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
        NSWindow *w = [NSApp keyWindow];
        shown = NO;
        if (!w || w.attachedSheet || w.sheetParent) return;
        NSAlert *a = [[NSAlert new] autorelease];
        a.messageText = @"This setting can’t be changed on this computer.";
        a.informativeText =
            @"Safari changes it only after checks that need a Mac, such as Touch ID or the login password.";
        [a addButtonWithTitle:@"OK"];
        [a beginSheetModalForWindow:w completionHandler:^(NSModalResponse r){}];
    });
}

static long (*old_request)(id, SEL), (*old_authorize)(id, SEL, NSWindow *, id);

static long request(id self, SEL s) {
    explain();
    return old_request(self, s);
}

static long authorize(id self, SEL s, NSWindow *w, id done) {
    explain();
    return old_authorize(self, s, w, done);
}

// The feature flags also want a pointer that the window server vouches for. Safari says nothing without one either.
static void (*old_toggle)(id, SEL, BOOL, int, void (^)(void), void (^)(void));

static void toggle(id self, SEL s, BOOL trusted, int right, void (^change)(void), void (^update)(void)) {
    __block BOOL changed = NO;
    change = [[change copy] autorelease];
    old_toggle(
        self, s, trusted, right,
        ^{
            changed = YES;
            change();
        },
        update);
    if (!changed) explain();
}

__attribute__((constructor)) static void install(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ // the classes come with libraries that are loaded later
        Class c = objc_getClass("LAContext"), r = objc_getClass("AuthorizationRequest");
        Method m;
        if (c) {
            class_replaceMethod(c, sel_registerName("canEvaluatePolicy:error:"), (IMP)canEvaluate, "c@:q^@");
            class_replaceMethod(c, sel_registerName("evaluatePolicy:localizedReason:reply:"), (IMP)evaluate, "v@:q@@?");
        }
        if ((m = class_getInstanceMethod(
                 objc_getClass("SecurePreferencesModule"),
                 sel_registerName(
                     "toggleSettingEnsuringTrustedUserInteraction:authorizationRight:toggleBlock:updateBlock:"))))
            old_toggle = (void *)method_setImplementation(m, (IMP)toggle);
        if ((m = class_getInstanceMethod(r, sel_registerName("_requestLocalAuthentication"))))
            old_request = (void *)method_setImplementation(m, (IMP)request);
        if ((m = class_getInstanceMethod(r, sel_registerName("authorizeWithSheetInWindow:completionHandler:"))))
            old_authorize = (void *)method_setImplementation(m, (IMP)authorize);
    });
}
