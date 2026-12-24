// What Darling works out again each time, though the answer is always the same: every new tab reads some twenty nib
// files, and each label is measured for every layout.
#include "interpose.h"
#import "sow.h"
#include <pthread.h>
// The files of programs and frameworks do not change while they run.
static id (*old_nib)(NSNib *, SEL, NSString *);

static id nib(NSNib *self, SEL s, NSString *path) {
    static NSMutableDictionary *read;
    NSData *d = nil;
    if (path) {
        @synchronized([NSNib class]) {
            d = [[read[path] retain] autorelease];
        }
    }
    if (d) return [self initWithNibData:d bundle:nil];
    self = old_nib(self, s, path);
    if (!self || !([path containsString:@".app/"] || [path containsString:@".framework/"])) return self;
    BOOL folder = NO;
    [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&folder];
    if (folder) return self;
    Ivar i = class_getInstanceVariable([NSNib class], "_data");
    d = i ? object_getIvar(self, i) : nil;
    if (d) {
        @synchronized([NSNib class]) {
            if (!read) read = [NSMutableDictionary new];
            read[path] = d;
        }
    }
    return self;
}

@interface SOWMeasured : NSObject <NSCopying> {
@public
    NSAttributedString *text;
    NSSize most;
    NSUInteger lines, hash;
}
@end

@implementation SOWMeasured

- (NSUInteger)hash {
    return hash;
}

- (BOOL)isEqual:(SOWMeasured *)o {
    return hash == o->hash && lines == o->lines && NSEqualSizes(most, o->most) &&
           [text isEqualToAttributedString:o->text];
}

- (id)copyWithZone:(NSZone *)z {
    return [self retain];
}

- (void)dealloc {
    [text release];
    [super dealloc];
}

@end

struct Answer {
    NSSize size;
    NSRange last;
    BOOL hidden;
    NSUInteger count;
};

static NSSize (*old_measure)(id, SEL, NSAttributedString *, NSSize, NSUInteger, NSRange *, BOOL *, NSUInteger *);

static NSSize measure(id self, SEL s, NSAttributedString *text, NSSize most, NSUInteger lines, NSRange *last,
                      BOOL *hidden, NSUInteger *count) {
    if (![NSThread isMainThread] || !text.length || text.length > 500)
        return old_measure(self, s, text, most, lines, last, hidden, count);
    static NSMutableDictionary *known;
    if (!known) known = [NSMutableDictionary new];
    SOWMeasured *k = [SOWMeasured new];
    k->text = [text copy];
    k->most = most;
    k->lines = lines;
    k->hash = text.string.hash * 31 + (NSUInteger)(most.width * 7 + most.height) * 17 + lines;
    NSData *d = [known objectForKey:k];
    struct Answer a;
    if (d) {
        a = *(const struct Answer *)d.bytes;
    } else {
        memset(&a, 0, sizeof a);
        a.size = old_measure(self, s, text, most, lines, &a.last, &a.hidden, &a.count);
        if (known.count > 2000) [known removeAllObjects];
        [known setObject:[NSData dataWithBytes:&a length:sizeof a] forKey:k];
    }
    [k release];
    if (last) *last = a.last;
    if (hidden) *hidden = a.hidden;
    if (count) *count = a.count;
    return a.size;
}

// Whether contrast is increased is asked for every colour, and the locale for every text with a number in it; each
// looks through the settings, and stands still while another thread writes them to the disk. For a second the answer
// stays.
#define SECOND(t) (CFAbsoluteTimeGetCurrent() - (t) < 1 && CFAbsoluteTimeGetCurrent() >= (t))

static CFPropertyListRef setting(CFStringRef key, CFStringRef app) {
    if (!pthread_main_np() || !key || !app || !CFEqual(app, CFSTR("com.apple.universalaccess")) ||
        !CFEqual(key, CFSTR("increaseContrast")))
        return CFPreferencesCopyAppValue(key, app);
    static CFPropertyListRef kept;
    static CFAbsoluteTime when;
    if (!SECOND(when)) {
        CFPropertyListRef was = kept;
        kept = CFPreferencesCopyAppValue(key, app);
        if (was) CFRelease(was);
        when = CFAbsoluteTimeGetCurrent();
    }
    return kept ? CFRetain(kept) : NULL;
}

INTERPOSE(setting, CFPreferencesCopyAppValue);

static id (*old_locale)(id, SEL);

static id locale(id self, SEL s) {
    if (!pthread_main_np()) return old_locale(self, s);
    static NSLocale *kept;
    static CFAbsoluteTime when;
    if (!SECOND(when)) {
        NSLocale *was = kept;
        kept = [old_locale(self, s) retain];
        [was release];
        when = CFAbsoluteTimeGetCurrent();
    }
    return [[kept retain] autorelease];
}

__attribute__((constructor)) static void start(void) {
    {
        Method m = class_getClassMethod([NSLocale class], @selector(currentLocale));
        if (m) old_locale = (void *)method_setImplementation(m, (IMP)locale);
    }
    REPLACE("NSNib", "initWithContentsOfFile:", nib);
    REPLACE("NSStringDrawer",
            "sizeOfAttributedString:fittingInSize:maximumNumberOfLines:lastLineRange:hasHiddenText:numberOfLines:",
            measure);
}
