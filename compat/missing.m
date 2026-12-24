// Safety net: an unimplemented method logs "[missing]" once and returns 0 instead of throwing.
// Each line it prints is something to implement properly in this folder or in Darling.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <pthread.h>

@interface SOWNothing : NSObject
@end

// Zero every register a result can come back in: an NSRange uses two, a rectangle's fields are floating point.
__attribute__((naked)) static id SOWNothingMethod(id self, SEL _cmd) {
    __asm__("xorl %eax, %eax; xorl %edx, %edx; xorps %xmm0, %xmm0; xorps %xmm1, %xmm1; ret");
}

extern IMP SOWCompletionMethod(SEL);

@implementation SOWNothing

+ (BOOL)resolveInstanceMethod:(SEL)s {
    return class_addMethod(self, s, SOWCompletionMethod(s) ?: (IMP)SOWNothingMethod, "@@:");
}

@end

static void SOWReportMissing(id self, SEL s, BOOL isClass) {
    static CFMutableSetRef seen;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    if (!seen) seen = CFSetCreateMutable(NULL, 0, NULL);
    BOOL first = !CFSetContainsValue(seen, s);
    if (first) CFSetAddValue(seen, s);
    pthread_mutex_unlock(&lock);
    if (first) {
        fprintf(stderr, "[missing] %c[%s %s]\n", isClass ? '+' : '-',
                isClass ? class_getName((Class)self) : object_getClassName(self), sel_getName(s));
    }
}

static SOWNothing *gNothing;
static IMP gPlainForward[2];

// Does this object forward messages itself? A signature alone proves nothing: a declared property has one too.
static BOOL SOWForwards(Class c, id self, SEL s) {
    IMP f = class_getMethodImplementation(c, @selector(forwardInvocation:));
    return f != gPlainForward[0] && f != gPlainForward[1] && [self methodSignatureForSelector:s] != nil;
}

static id (*gInstanceTarget)(id, SEL, SEL), (*gClassTarget)(id, SEL, SEL);

static id SOWInstanceTarget(id self, SEL _cmd, SEL s) {
    id t = gInstanceTarget ? gInstanceTarget(self, _cmd, s) : nil;
    if (t || SOWForwards(object_getClass(self), self, s)) return t;
    SOWReportMissing(self, s, NO);
    return gNothing;
}

static id SOWClassTarget(id self, SEL _cmd, SEL s) {
    id t = gClassTarget ? gClassTarget(self, _cmd, s) : nil;
    if (t || SOWForwards(object_getClass(self), self, s)) return t;
    SOWReportMissing(self, s, YES);
    return gNothing;
}

__attribute__((constructor)) static void SOWInstallMissing(void) {
    if (getenv("SOW_STRICT")) return;
    gNothing = [SOWNothing new];
    Class c = [NSObject class], m = object_getClass(c);
    SEL s = @selector(forwardingTargetForSelector:);
    gPlainForward[0] = class_getMethodImplementation(c, @selector(forwardInvocation:));
    gPlainForward[1] = class_getMethodImplementation(m, @selector(forwardInvocation:));
    Method im = class_getInstanceMethod(c, s), cm = class_getInstanceMethod(m, s);
    IMP ip = im ? method_getImplementation(im) : NULL, cp = cm ? method_getImplementation(cm) : NULL;
    gInstanceTarget = (void *)ip;
    gClassTarget = (void *)cp;
    class_replaceMethod(m, s, (IMP)SOWClassTarget, "@@::");
    class_replaceMethod(c, s, (IMP)SOWInstanceTarget, "@@::");
}
