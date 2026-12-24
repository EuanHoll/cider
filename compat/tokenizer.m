// TIWordTokenizer: the words of a string, one after another, and NSNotFound at the end.
#import "sow.h"

struct words {
    NSUInteger next, end;
};

static char kText, kState;

static BOOL ideograph(unichar c) { return (c >= 0x2e80 && c < 0xa000) || (c >= 0xf900 && c < 0xfb00); }

static BOOL inWord(NSString *s, NSUInteger i, NSUInteger end) {
    unichar c = [s characterAtIndex:i];
    if ((c & 0xf800) == 0xd800 || [[NSCharacterSet alphanumericCharacterSet] characterIsMember:c]) return YES;
    // An apostrophe or full stop between two letters belongs to the word.
    if (c != '\'' && c != 0x2019 && c != '.') return NO;
    NSCharacterSet *l = [NSCharacterSet alphanumericCharacterSet];
    return i > 0 && i + 1 < end && [l characterIsMember:[s characterAtIndex:i - 1]] &&
           [l characterIsMember:[s characterAtIndex:i + 1]];
}

static void setText(id self, SEL _cmd, NSString *s, NSRange r) {
    objc_setAssociatedObject(self, &kText, s, OBJC_ASSOCIATION_COPY_NONATOMIC);
    NSUInteger n = [s length];
    struct words w = {MIN(r.location, n), 0};
    w.end = w.next + MIN(r.length, n - w.next);
    objc_setAssociatedObject(self, &kState, [NSMutableData dataWithBytes:&w length:sizeof w],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSRange advance(id self, SEL _cmd) {
    NSString *s = objc_getAssociatedObject(self, &kText);
    struct words *w = [objc_getAssociatedObject(self, &kState) mutableBytes];
    if (!w) return NSMakeRange(NSNotFound, 0);
    while (w->next < w->end && !inWord(s, w->next, w->end))
        w->next++;
    if (w->next >= w->end) return NSMakeRange(NSNotFound, 0);
    NSUInteger from = w->next++;
    if (!ideograph([s characterAtIndex:from])) {
        while (w->next < w->end && inWord(s, w->next, w->end) && !ideograph([s characterAtIndex:w->next]))
            w->next++;
    }
    return NSMakeRange(from, w->next - from);
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("TIWordTokenizer");
    if (!c) return;
    class_addMethod(c, sel_registerName("setString:withSearchRange:"), (IMP)setText, "v40@0:8@16{_NSRange=QQ}24");
    class_addMethod(c, sel_registerName("advanceToNextToken"), (IMP)advance, "{_NSRange=QQ}16@0:8");
}
