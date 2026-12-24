// See file.h.
#import "file.h"
#include <unistd.h>

@interface SOWPull : NSObject {
@public
    NSURLSessionDataTask *task;
    uint64_t asked, at, got;
    BOOL dead;
    NSMutableData *all;
    NSURL *from;
    double since;
    void (^done)(NSData *, NSURL *, double);
}
@end

@implementation SOWPull

- (void)dealloc {
    [task release];
    [all release];
    [from release];
    [done release];
    [super dealloc];
}

@end

@implementation SOWFile

- (id)initWithURL:(NSURL *)u {
    if (!(self = [super init])) return nil;
    url = [u retain];
    size = limit = UINT64_MAX;
    pulls = [NSMutableArray new];
    work = dispatch_queue_create("sow.film", DISPATCH_QUEUE_SERIAL);
    // Nameless from the start, so it goes away with the process
    char name[] = "/private/tmp/film-XXXXXX";
    fd = mkstemp(name);
    if (fd >= 0) unlink(name);
    return self;
}

- (void)dealloc {
    if (fd >= 0) close(fd);
    free(spans);
    [url release];
    [final release];
    [session release];
    [failure release];
    [news release];
    [pulls release];
    dispatch_release(work);
    [super dealloc];
}

- (uint64_t)loadedFrom:(uint64_t)at {
    for (int i = 0; i < count; i++)
        if (spans[i].from <= at && at < spans[i].to) return spans[i].to;
    return at;
}

- (BOOL)has:(uint64_t)at length:(uint64_t)n {
    return at + n <= size && [self loadedFrom:at] >= at + n;
}

- (NSData *)read:(uint64_t)at length:(size_t)n {
    if (![self has:at length:n]) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:n];
    size_t done = 0;
    while (done < n) {
        ssize_t r = pread(fd, (char *)d.mutableBytes + done, n - done, at + done);
        if (r <= 0) return nil;
        done += r;
    }
    return d;
}

- (void)loadedFrom:(uint64_t)a to:(uint64_t)b {
    int i = 0;
    while (i < count && spans[i].to < a)
        i++;
    int j = i;
    for (; j < count && spans[j].from <= b; j++) {
        a = MIN(a, spans[j].from);
        b = MAX(b, spans[j].to);
    }
    if (i == j) spans = reallocf(spans, (count + 1) * sizeof *spans);
    memmove(spans + i + 1, spans + j, (count - j) * sizeof *spans);
    spans[i] = (struct span){a, b};
    count += i + 1 - j;
}

- (void)drop:(SOWPull *)p {
    p->dead = YES;
    [p->task cancel];
    [pulls removeObject:p];
}

- (void)want:(uint64_t)at {
    if (closed || failure) return;
    at = [self loadedFrom:at];
    if (at >= size) return;
    for (SOWPull *p in pulls)
        if (p->at <= at && at - p->at < 1 << 20) return;
    // WebKit gives a session of its own
    if (!session) {
        session = [[NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]
                                                 delegate:(id)self
                                            delegateQueue:nil] retain];
    }
    while (pulls.count > 1)
        [self drop:pulls[0]];
    SOWPull *p = [[SOWPull new] autorelease];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    [r setValue:[NSString stringWithFormat:@"bytes=%llu-", at] forHTTPHeaderField:@"Range"];
    [r setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    p->asked = p->at = at;
    p->task = [[session dataTaskWithRequest:r] retain];
    [pulls addObject:p];
    [p->task resume];
}

- (void)get:(NSURL *)u from:(uint64_t)a length:(uint64_t)n done:(void (^)(NSData *, NSURL *, double))done {
    if (closed) return;
    SOWPull *p = [[SOWPull new] autorelease];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
    if (n) [r setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", a, a + n - 1] forHTTPHeaderField:@"Range"];
    p->asked = n;
    p->all = [NSMutableData new];
    p->done = [done copy];
    p->since = CFAbsoluteTimeGetCurrent();
    p->task = [[session dataTaskWithRequest:r] retain];
    [pulls addObject:p];
    [p->task resume];
    [self watch:p had:0];
}

// Every request ends once, also one that WebKit's session says nothing more about: after a refused answer, or when
// the server is silent.
- (void)end:(SOWPull *)p with:(NSData *)d {
    if (![pulls containsObject:p]) return;
    [[p retain] autorelease];
    [pulls removeObject:p];
    p->done(d, p->from, CFAbsoluteTimeGetCurrent() - p->since);
}

- (void)watch:(SOWPull *)p had:(NSUInteger)n {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), work, ^{
        @autoreleasepool {
            if (closed || ![pulls containsObject:p]) return;
            if (p->all.length > n) {
                [self watch:p had:p->all.length];
                return;
            }
            LOG("stream: nothing comes for %s", p->task.originalRequest.URL.path.UTF8String);
            [p->task cancel];
            [self end:p with:nil];
        }
    });
}

- (SOWPull *)pullOf:(NSURLSessionTask *)t {
    for (SOWPull *p in pulls)
        if (p->task == t) return [[p retain] autorelease];
    return nil;
}

- (void)fail:(NSError *)e {
    if (failure || closed) return;
    LOG("film: %s", e.description.UTF8String);
    failure = [(e ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]) retain];
    if (news) news();
}

- (void)URLSession:(id)s
              dataTask:(NSURLSessionDataTask *)t
    didReceiveResponse:(NSURLResponse *)r
     completionHandler:(void (^)(NSURLSessionResponseDisposition))go {
    go = [[go copy] autorelease];
    dispatch_async(work, ^{
        @autoreleasepool {
            SOWPull *p = [self pullOf:t];
            if (!p || closed) {
                go(NSURLSessionResponseCancel);
                return;
            }
            if (p->all) {
                long s = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 200;
                p->from = [r.URL retain];
                p->dead = s >= 400 || (p->asked && s == 200 && r.expectedContentLength > (long long)p->asked);
                if (p->dead) LOG("stream: %ld for %s", s, r.URL.path.UTF8String);
                go(p->dead ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
                if (p->dead) [self end:p with:nil];
                return;
            }
            if (!final) final = [r.URL retain];
            long status = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 200;
            NSString *range = nil;
            if (status == 206) {
                for (NSString *k in ((NSHTTPURLResponse *)r).allHeaderFields) {
                    if (![k caseInsensitiveCompare:@"Content-Range"])
                        range = ((NSHTTPURLResponse *)r).allHeaderFields[k];
                }
            }
            if (status == 416 && size == UINT64_MAX) size = p->at;
            if (status >= 400) {
                go(NSURLSessionResponseCancel);
                if (status != 416) [self fail:nil];
                return;
            }
            unsigned long long from = p->at, to = 0, all = 0;
            int n = range ? sscanf(range.UTF8String, "bytes %llu-%llu/%llu", &from, &to, &all) : 0;
            // No ranges here: everything comes from the start
            if (n >= 1) {
                p->at = from;
                if (n == 3 && all) size = all;
            } else if (status != 206) {
                p->at = 0;
                plain = YES;
                if (r.expectedContentLength > 0) size = r.expectedContentLength;
            }
            go(NSURLSessionResponseAllow);
        }
    });
}

- (void)URLSession:(id)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)d {
    dispatch_async(work, ^{
        @autoreleasepool {
            SOWPull *p = [self pullOf:t];
            if (!p || closed) return;
            __block BOOL ok = YES;
            if (p->all) {
                [p->all appendData:d];
                return;
            }
            [d enumerateByteRangesUsingBlock:^(const void *b, NSRange r, BOOL *stop) {
                size_t done = 0;
                while (done < r.length) {
                    ssize_t n = pwrite(fd, (char *)b + done, r.length - done, p->at + r.location + done);
                    if (n <= 0) {
                        ok = NO;
                        *stop = YES;
                        return;
                    }
                    done += n;
                }
            }];
            if (!ok) {
                [self fail:[NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]];
                return;
            }
            [self loadedFrom:p->at to:p->at + d.length];
            p->at += d.length;
            p->got += d.length;
            empty = 0;
            if (p->at > limit || [self loadedFrom:p->at] > p->at + (1 << 18)) [self drop:p];
            if (news) news();
        }
    });
}

- (void)URLSession:(id)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    dispatch_async(work, ^{
        @autoreleasepool {
            SOWPull *p = [self pullOf:t];
            if (!p || closed) return;
            if (p->all) {
                [self end:p with:e ? nil : p->all];
                return;
            }
            [pulls removeObject:p];
            if (!e && size == UINT64_MAX) size = p->at;
            if (!p->got && p->at < size && ++empty > 3)
                [self fail:e];
            else if (news)
                news();
        }
    });
}

- (void)close {
    closed = YES;
    for (SOWPull *p in [[pulls copy] autorelease])
        [self drop:p];
    [session finishTasksAndInvalidate];
    [news release];
    news = nil;
}

@end
