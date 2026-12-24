// The Touch Bar, a strip on some Macs' keyboards. There is none here, but Safari prepares what it would show all the
// same, with classes Darling has only by name, and ended when one of them gave nothing: on opening a page whose
// password is known, and at times on typing an address. So nothing is prepared.
#import "sow.h"
#include <objc/runtime.h>

static void nothing(id self, SEL s) {}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE")) return;
    const char *all[][2] = {
        {"FavoritesPickerVisibilityManager", "_scheduleFavoritesPickerToBeShown"},
        {"BrowserWindowController", "showFavoritesPickerFromVisibilityManager:"},
        {"BrowserWindowController", "dismissFavoritesPickerFromVisibilityManager:"},
        {"WindowFunctionBarProvider", "showFavoritesPicker"},
        {"AutoFillFunctionBarProvider", "formAutoFillController:didRefreshCompletionListItems:formURL:"}};
    for (unsigned i = 0; i < sizeof all / sizeof *all; i++) {
        Method m = class_getInstanceMethod(objc_getClass(all[i][0]), sel_registerName(all[i][1]));
        if (m)
            method_setImplementation(m, (IMP)nothing);
        else
            fprintf(stderr, "[compat] no %s\n", all[i][1]);
    }
}
