// Small things of Foundation, QuartzCore and AppKit that Safari and WebKit ask for and Darling's have not. Without
// the first of them Safari did not know for which site a user name was and asked for it each time a password was to
// be saved.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#include <arpa/inet.h>
#include <dlfcn.h>

static BOOL isAddress(NSString *h) {
    struct in_addr a;
    return [h rangeOfString:@":"].length || inet_pton(AF_INET, h.UTF8String ?: "", &a) == 1;
}

static BOOL has(NSString *s, BOOL (*in)(UTF32Char)) {
    for (NSUInteger i = 0, n = s.length; i < n; i++) {
        UTF32Char c = [s characterAtIndex:i];
        if (CFStringIsSurrogateHighCharacter(c) && i + 1 < n &&
            CFStringIsSurrogateLowCharacter([s characterAtIndex:i + 1]))
            c = CFStringGetLongCharacterForSurrogatePair(c, [s characterAtIndex:++i]);
        if (in(c)) return YES;
    }
    return NO;
}

static BOOL ideograph(UTF32Char c) {
    return (c >= 0x3400 && c <= 0x4dbf) || (c >= 0x4e00 && c <= 0x9fff) || (c >= 0xf900 && c <= 0xfaff) ||
           (c >= 0x20000 && c <= 0x323af) || c == 0x3005 || c == 0x3007;
}

static BOOL korean(UTF32Char c) {
    return (c >= 0xac00 && c <= 0xd7ff) || (c >= 0x1100 && c <= 0x11ff) || (c >= 0x3131 && c <= 0x318e) ||
           (c >= 0xa960 && c <= 0xa97f) || (c >= 0xffa0 && c <= 0xffdc);
}

static BOOL kana(UTF32Char c) {
    return (c >= 0x3041 && c <= 0x30ff) || (c >= 0x3105 && c <= 0x312f) || (c >= 0x31a0 && c <= 0x31ff) ||
           (c >= 0xff66 && c <= 0xff9f);
}

@implementation NSString (SOWHosts)

// www.example.co.uk: example.co.uk. An address in numbers, and a name without a dot, as they are
- (NSString *)_web_domainFromHost {
    static Boolean (*top)(CFStringRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ *(void **)&top = dlsym(RTLD_DEFAULT, "_CFHostIsDomainTopLevel"); });
    NSString *h = self.lowercaseString;
    while ([h hasPrefix:@"."])
        h = [h substringFromIndex:1];
    if (!h.length || isAddress(h) || !top || top((CFStringRef)h)) return h;
    for (;;) {
        NSRange dot = [h rangeOfString:@"."];
        if (!dot.length) return h;
        NSString *up = [h substringFromIndex:NSMaxRange(dot)];
        if (!up.length || top((CFStringRef)up)) return h;
        h = up;
    }
}

- (BOOL)_web_domainMatches:(NSString *)domain {
    NSString *h = self.lowercaseString, *d = domain.lowercaseString;
    if ([d hasPrefix:@"."]) d = [d substringFromIndex:1];
    if (!d.length) return NO;
    return [h isEqualToString:d] || (!isAddress(h) && [h hasSuffix:[@"." stringByAppendingString:d]]);
}

- (NSRange)_web_rangeOfURLHost {
    NSRange none = {NSNotFound, 0}, s = [self rangeOfString:@"://"];
    if (!s.length) return none;
    NSUInteger from = NSMaxRange(s), n = self.length;
    NSUInteger to = [self rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/?#"]
                                          options:0
                                            range:NSMakeRange(from, n - from)]
                        .location;
    if (to == NSNotFound) to = n;
    NSRange at = [self rangeOfString:@"@" options:NSBackwardsSearch range:NSMakeRange(from, to - from)];
    if (at.length) from = NSMaxRange(at);
    BOOL six = from < to && [self characterAtIndex:from] == '[';
    NSRange end = [self rangeOfString:six ? @"]" : @":" options:0 range:NSMakeRange(from, to - from)];
    if (end.length) to = six ? NSMaxRange(end) : end.location;
    return to > from ? NSMakeRange(from, to - from) : none;
}

- (BOOL)_containsIdeographicCharacters {
    return has(self, ideograph);
}

- (BOOL)_containsKorean {
    return has(self, korean);
}

- (BOOL)_containsHiraganaKatakanaOrBopomofo {
    return has(self, kana);
}

@end

@implementation NSError (SOWHosts)

+ (NSError *)_web_errorWithDomain:(NSString *)domain code:(NSInteger)code failingURL:(NSString *)u {
    NSMutableDictionary *i = [NSMutableDictionary dictionary];
    if (u) {
        i[NSURLErrorFailingURLStringErrorKey] = u;
        NSURL *l = [NSURL URLWithString:u];
        if (l) i[NSURLErrorFailingURLErrorKey] = l;
    }
    return [NSError errorWithDomain:domain code:code userInfo:i];
}

@end

@implementation NSUserDefaults (SOWHosts)

- (id)objectForKey:(NSString *)k inDomain:(NSString *)d {
    return k && d ? [(id)CFPreferencesCopyAppValue((CFStringRef)k, (CFStringRef)d) autorelease] : nil;
}

@end

@implementation CALayer (SOWHosts)

- (BOOL)containsPoint:(CGPoint)p {
    return CGRectContainsPoint(self.bounds, p);
}

@end

@implementation NSEvent (SOWHosts)

+ (NSTimeInterval)keyRepeatDelay {
    NSInteger n = [[NSUserDefaults standardUserDefaults] integerForKey:@"InitialKeyRepeat"];
    return n > 0 ? n * 0.015 : 0.5;
}

+ (NSTimeInterval)keyRepeatInterval {
    NSInteger n = [[NSUserDefaults standardUserDefaults] integerForKey:@"KeyRepeat"];
    return n > 0 ? n * 0.015 : 0.033;
}

@end
