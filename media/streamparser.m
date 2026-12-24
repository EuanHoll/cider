// AVStreamDataParser: MediaSource pages (YouTube and most big sites) hand over MP4 in pieces; WebKit wants its tracks
// and samples back.
#import "mp4.h"
#import <AVFoundation/AVFoundation.h>

@protocol SOWParserOutput
- (void)streamDataParser:(id)p didParseStreamDataAsAsset:(id)a;
- (void)streamDataParser:(id)p didParseStreamDataAsAsset:(id)a withDiscontinuity:(BOOL)d;
- (void)streamDataParser:(id)p didFailToParseStreamDataWithError:(NSError *)e;
- (void)streamDataParser:(id)p
     didProvideMediaData:(CMSampleBufferRef)s
              forTrackID:(CMPersistentTrackID)t
               mediaType:(NSString *)m
                   flags:(NSUInteger)f;
@end

@interface SOWStreamParser : NSObject {
    // base: where in the stream data starts; cut: bytes still to be passed over
    NSObject<SOWParserOutput> *output;
    NSMutableData *data;
    uint64_t base, cut, mdatEnd;
    SOWMovie *movie;
    SOWPending *due;
    size_t count, done, room;
    BOOL failed, broken;
}
@property BOOL preferSandboxedParsing;
@end

@implementation SOWStreamParser
@synthesize preferSandboxedParsing;
- init {
    if ((self = [super init])) data = [NSMutableData new];
    return self;
}

- (void)dealloc {
    [data release];
    [movie release];
    free(due);
    [super dealloc];
}

+ (NSArray *)audiovisualMIMETypes {
    return @[ @"video/mp4", @"audio/mp4", @"video/x-m4v", @"audio/x-m4a" ];
}

+ (BOOL)canParseExtendedMIMEType:(NSString *)t {
    return SOWCanPlay(t, YES);
}

+ (NSString *)outputMIMECodecParameterForInputMIMECodecParameter:(NSString *)c {
    return c;
}

- (void)setDelegate:(id)d {
    output = d;
}

- (id)delegate {
    return output;
}

- (void)providePendingMediaData {
} // samples are given as soon as their bytes are here

- (void)fail:(NSString *)why {
    LOG("stream: %s", why.UTF8String);
    failed = YES;
    [output streamDataParser:self
        didFailToParseStreamDataWithError:[NSError errorWithDomain:AVFoundationErrorDomain
                                                              code:-11828
                                                          userInfo:@{NSLocalizedDescriptionKey : why}]];
}

- (void)appendStreamData:(NSData *)d {
    [self appendStreamData:d withFlags:0];
}

- (void)appendStreamData:(NSData *)d withFlags:(NSUInteger)f {
    @autoreleasepool {
        if (f & 1) {
            [data setLength:0];
            cut = mdatEnd = 0;
            count = done = 0;
            failed = NO;
            broken = YES;
        }
        if (failed) return;
        [data appendData:d];
        for (;;) {
            if (cut) {
                size_t n = MIN(cut, data.length);
                [self drop:n];
                cut -= n;
                if (cut) return;
            }
            const uint8_t *p = data.bytes;
            size_t n = data.length;
            if (mdatEnd) {
                size_t used = 0;
                for (; done < count; done++) {
                    SOWSample *s = &due[done].s;
                    if (s->at < base || s->at + s->size > mdatEnd) continue;
                    if (s->at + s->size > base + n) break;
                    CMSampleBufferRef b = SOWNewSample(due[done].t, s, p + (s->at - base));
                    used = MAX(used, s->at + s->size - base);
                    if (!b) continue;
                    [output streamDataParser:self
                         didProvideMediaData:b
                                  forTrackID:due[done].t->number
                                   mediaType:[due[done].t mediaType]
                                       flags:0];
                    CFRelease(b);
                }
                if (done < count) {
                    if (used > 1 << 20) [self drop:used];
                    return;
                }
                cut = mdatEnd - base;
                mdatEnd = 0;
                count = done = 0;
                continue;
            }
            if (n < 8) return;
            SOWBox b = {p, p + n};
            uint64_t size = take(&b, 4), head = 8;
            uint32_t type = (uint32_t)take(&b, 4);
            if (size == 1) {
                if (n < 16) return;
                size = take(&b, 8);
                head = 16;
            }
            if (size < head || size > 1ull << 40) {
                [self fail:@"a box has an impossible size"];
                return;
            }
            if (type == 'mdat') {
                mdatEnd = base + size;
                continue;
            }
            if (type != 'moov' && type != 'moof') {
                for (int i = 24; i >= 0; i -= 8) {
                    if ((type >> i & 255) < 32) {
                        [self fail:@"this is not an MP4 stream"];
                        return;
                    }
                }
                cut = size;
                continue;
            }
            if (size > 64 << 20) {
                [self fail:@"a header is too big"];
                return;
            }
            if (n < size) return;
            b.end = p + size;
            if (type == 'moov') {
                SOWMovie *m = SOWReadMovie(b);
                if (!m) {
                    [self fail:@"no track that can be played"];
                    return;
                }
                m->length = m->length ?: INFINITY;
                [movie release];
                movie = [m retain];
                LOG("stream: %lu tracks, %g s", (unsigned long)m->tracks.count, m->length);
                if (broken)
                    [output streamDataParser:self didParseStreamDataAsAsset:m withDiscontinuity:YES];
                else
                    [output streamDataParser:self didParseStreamDataAsAsset:m];
                broken = NO;
            } else if (!movie) {
                [self fail:@"samples before their description"];
                return;
            } else {
                done = 0;
                count = SOWReadFragment(movie, b, base, &due, &room);
            }
            cut = size;
        }
    }
}

- (void)drop:(size_t)n {
    [data replaceBytesInRange:NSMakeRange(0, n) withBytes:NULL length:0];
    base += n;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    NSMethodSignature *m = [super methodSignatureForSelector:s];
    if (!m) {
        LOG("stream parser: %s is missing", sel_getName(s));
        m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
    }
    return m;
}

- (void)forwardInvocation:(NSInvocation *)i {
    id none = nil;
    [i setReturnValue:&none];
}

@end

// WebKit also asks the class, so its own methods answer as well as those of the objects.
__attribute__((constructor)) static void start(void) {
    Class theirs = objc_getClass("AVStreamDataParser"), meta = object_getClass(theirs), ours = [SOWStreamParser class];
    if (!theirs) return;
    unsigned n = 0;
    Method *m = class_copyMethodList(object_getClass(ours), &n);
    for (unsigned i = 0; i < n; i++)
        class_replaceMethod(meta, method_getName(m[i]), method_getImplementation(m[i]), method_getTypeEncoding(m[i]));
    free(m);
    class_replaceMethod(meta, @selector(alloc),
                        imp_implementationWithBlock(^id(Class me) { return [SOWStreamParser alloc]; }), "@@:");
    class_replaceMethod(meta, @selector(allocWithZone:),
                        imp_implementationWithBlock(^id(Class me, void *z) { return [SOWStreamParser alloc]; }),
                        "@@:^v");
}
