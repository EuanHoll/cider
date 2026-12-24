// An address typed into the field is loaded in a new web view, which takes the old one's place. If a download comes
// instead of a page, that view stays white, while the field and the tab name the page that was there. So that page is
// shown again.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface NSObject (SOWPages)
- (NSURL *)_committedURL;
- (id)backForwardList;
- (id)currentItem;
- (id)goToBackForwardListItem:(id)i;
- (BOOL)isLoading;
@end
static void (*old_fail)(id, SEL, id, id, NSError *);

static void fail(id self, SEL s, id view, id navigation, NSError *e) {
    old_fail(self, s, view, navigation, e);
    if (e.code != 102 || ![e.domain isEqual:@"WebKitErrorDomain"]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURL *u = [view respondsToSelector:@selector(_committedURL)] ? [view _committedURL] : (id)[NSNull null];
        id item = [[view backForwardList] currentItem];
        if (getenv("SOW_UI")) {
            fprintf(stderr, "[download] shown %s, item %s\n", [[u description] UTF8String],
                    [[item description] UTF8String]);
        }
        if (item && ![view isLoading] &&
            (!u || ([u isKindOfClass:[NSURL class]] &&
                    (!u.absoluteString.length || [u.absoluteString isEqual:@"about:blank"]))))
            [view goToBackForwardListItem:item];
    });
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod(objc_getClass("BrowserNavigationDelegate"),
                                       sel_registerName("webView:didFailProvisionalNavigation:withError:"));
    if (m) old_fail = (void *)method_setImplementation(m, (IMP)fail);
}
