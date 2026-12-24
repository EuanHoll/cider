// The language of a page, which Safari looks up for its history. Darling's NSLinguisticTagger finds the sentence of
// each word by splitting the whole text into sentences again, so a long article kept a processor busy for minutes.
// Here that is done once.
#import "sow.h"
@interface NSObject (SOWTagger)
- (NSString *)string;
- (void)enumerateTagsInRange:(NSRange)r
                        unit:(NSInteger)u
                      scheme:(NSString *)s
                     options:(NSUInteger)o
                  usingBlock:(void (^)(NSString *, NSRange, BOOL *))b;
@end
static void (*old_enumerate)(id, SEL, NSRange, NSString *, NSUInteger, void (^)(NSString *, NSRange, NSRange, BOOL *));

static void enumerate(id self, SEL s, NSRange range, NSString *scheme, NSUInteger options,
                      void (^block)(NSString *, NSRange, NSRange, BOOL *)) {
    NSMutableData *found = [NSMutableData data];

    enum { Word, Sentence };

    if (!block || ![self string].length) return;
    [self enumerateTagsInRange:NSMakeRange(0, [self string].length)
                          unit:Sentence
                        scheme:@"TokenType"
                       options:0
                    usingBlock:^(NSString *tag, NSRange r, BOOL *stop) { [found appendBytes:&r length:sizeof r]; }];
    // Words come in order
    const NSRange *sentences = found.bytes;
    NSUInteger n = found.length / sizeof(NSRange);
    __block NSUInteger i = 0;
    [self enumerateTagsInRange:range
                          unit:Word
                        scheme:scheme
                       options:options
                    usingBlock:^(NSString *tag, NSRange r, BOOL *stop) {
                        while (i < n && NSMaxRange(sentences[i]) <= r.location)
                            i++;
                        block(tag, r,
                              i < n && sentences[i].location <= r.location ? sentences[i] : NSMakeRange(NSNotFound, 0),
                              stop);
                    }];
}

__attribute__((constructor)) static void start(void) {
    REPLACE("NSLinguisticTagger", "enumerateTagsInRange:scheme:options:usingBlock:", enumerate);
}
