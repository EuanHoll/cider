// Links that Safari gives to the system: web pages (Safari is the browser here), help, and other apps, which are not there.
#import "sow.h"
#define INTERPOSE(new, old) __attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } i_##old = { (void *)new, (void *)old }
@interface NSObject (Links) - (id)goToURLFromExternalApplication:(NSURL *)u forcingHTMLMIMEType:(BOOL)html openInNewPrivateWindowIfNecessary:(BOOL)priv bundleIdentifierOfApplicationThatInitiatedNavigation:(NSString *)app; @end

// Yes if Safari shows the page itself.
static BOOL here(NSURL *u) {
    if (![@[@"http", @"https"] containsObject:u.scheme.lowercaseString ?: @""] || !objc_getClass("BrowserDocumentController")) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [[NSDocumentController sharedDocumentController] goToURLFromExternalApplication:u forcingHTMLMIMEType:NO openInNewPrivateWindowIfNecessary:NO bundleIdentifierOfApplicationThatInitiatedNavigation:nil]; });
    return YES;
}
static void explain(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = [NSApp keyWindow]; if (!w || w.attachedSheet || w.sheetParent) return;
        NSAlert *a = [[NSAlert new] autorelease]; a.messageText = @"This opens in another app, which isn’t available on this computer."; [a addButtonWithTitle:@"OK"];
        [a beginSheetModalForWindow:w completionHandler:^(NSModalResponse r) {}];
    });
}
static OSStatus result(NSURL *u, OSStatus e) { if (e && u && !u.isFileURL && objc_getClass("BrowserDocumentController")) explain(); return e; }
static OSStatus openURL(CFURLRef u, CFURLRef *app) { return here((id)u) ? noErr : result((id)u, LSOpenCFURLRef(u, app)); }
static OSStatus openSpec(const LSLaunchURLSpec *spec, CFURLRef *app) {
    NSURL *u = spec && !spec->appURL ? [(NSArray *)spec->itemURLs firstObject] : nil; return here(u) ? noErr : result(u, LSOpenFromURLSpec(spec, app));
}
static OSStatus openURLs(CFArrayRef us, LSRolesMask role, const AEKeyDesc *ae, const LSApplicationParameters *app, ProcessSerialNumber *psn, CFIndex n) {
    return result([(NSArray *)us firstObject], LSOpenURLsWithRole(us, role, ae, app, psn, n));
}
INTERPOSE(openURL, LSOpenCFURLRef);
INTERPOSE(openSpec, LSOpenFromURLSpec);
INTERPOSE(openURLs, LSOpenURLsWithRole);

// Safari's help book has the same topics as Apple's guide on the web.
static void help(id self, SEL s, NSString *anchor, NSString *book) {
    here([NSURL URLWithString:[NSString stringWithFormat:@"https://support.apple.com/guide/safari/%@/mac", [anchor stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet] ?: @"welcome"]]);
}
// Safari crashes when it doesn't find the System Settings.
static BOOL systemSettings(id self, SEL s, NSString *extension, NSString *part) { explain(); return YES; }
__attribute__((constructor)) static void install(void) {
    dispatch_async(dispatch_get_main_queue(), ^{  // Safari's own classes come later
        Method m = class_getClassMethod(objc_getClass("SystemPreferences"), sel_registerName("_openSettingsExtension:subsection:")); if (m) method_setImplementation(m, (IMP)systemSettings);
    });
    class_replaceMethod(objc_getClass("NSHelpManager"), sel_registerName("openHelpAnchor:inBook:"), (IMP)help, "v@:@@");
}
