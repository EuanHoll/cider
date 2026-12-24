// Helpers for adding methods that Darling lacks.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>

// To compare: the file /usr/local/lib/old-ways of the Mac's root may name parts that are left as they were (services
// see no variables of ours).
static inline BOOL SOWOldWay(const char *part) {
    char b[256] = " ";
    FILE *f = fopen("/usr/local/lib/old-ways", "r");
    if (!f) return NO;
    size_t n = fread(b + 1, 1, 253, f);
    fclose(f);
    b[n + 1] = 0;
    char *p = b;
    while ((p = strstr(p, part))) {
        char c = p[strlen(part)];
        if (p[-1] <= ' ' && c <= ' ') return YES;
        p++;
    }
    return NO;
}

// Puts our function in the place of a method, if there is one, and keeps the method in old_<our function>.
#define REPLACE(class_name, selector, ours)                                                        \
    do {                                                                                           \
        Method m = class_getInstanceMethod(objc_getClass(class_name), sel_registerName(selector)); \
        if (m) old_##ours = (void *)method_setImplementation(m, (IMP)ours);                        \
    } while (0)

// Stored properties. KVO-compliant because the setters follow the standard naming.
#define SOW_OBJECT(get, set)                                                                  \
    -(id)get {                                                                                \
        return objc_getAssociatedObject(self, @selector(get));                                \
    }                                                                                         \
    -(void)set : (id)v {                                                                      \
        objc_setAssociatedObject(self, @selector(get), v, OBJC_ASSOCIATION_RETAIN_NONATOMIC); \
    }
#define SOW_VALUE(type, get, set, initial)                                                                  \
    -(type)get {                                                                                            \
        NSNumber *n = objc_getAssociatedObject(self, @selector(get));                                       \
        return n ? (type)[n integerValue] : (initial);                                                      \
    }                                                                                                       \
    -(void)set : (type)v {                                                                                  \
        objc_setAssociatedObject(self, @selector(get), @((NSInteger)v), OBJC_ASSOCIATION_RETAIN_NONATOMIC); \
    }
#define SOW_DOUBLE(get, set, initial)                                                            \
    -(CGFloat)get {                                                                              \
        NSNumber *n = objc_getAssociatedObject(self, @selector(get));                            \
        return n ? [n doubleValue] : (initial);                                                  \
    }                                                                                            \
    -(void)set : (CGFloat)v {                                                                    \
        objc_setAssociatedObject(self, @selector(get), @(v), OBJC_ASSOCIATION_RETAIN_NONATOMIC); \
    }
