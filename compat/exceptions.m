// Log every Objective-C exception when it is thrown. Safari rethrows during cleanup, which hides the first cause.
#import <Foundation/Foundation.h>
#include <execinfo.h>
#include <stdlib.h>

typedef id (*objc_exception_preprocessor)(id);
extern objc_exception_preprocessor objc_setExceptionPreprocessor(objc_exception_preprocessor);
static objc_exception_preprocessor gNext;

static id SOWLogException(id e) {
    static int count;
    if (count++ < 40) {
        void *f[24];
        fprintf(stderr, "[throw] %s: %s\n", object_getClassName(e),
                [e respondsToSelector:@selector(reason)] ? [[e reason] UTF8String] : "?");
        backtrace_symbols_fd(f, backtrace(f, 24), 2);
    }
    return gNext ? gNext(e) : e;
}

__attribute__((constructor)) static void SOWInstallExceptionLog(void) {
    if (getenv("SOW_THROWS") || getenv("SOW_SERVICE")) gNext = objc_setExceptionPreprocessor(SOWLogException);
}
