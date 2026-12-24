// Files that a page sends. WebKit gives what it sends as a stream as soon as a file from the disk is part of it, and
// Darling's network code turns such requests down ("not supported yet"): no page could take a file. Here the stream
// is read before the request starts, on another thread, as the network's one waits for
// nobody: into memory, and when it is large into a file without a name, which Windows reads as it is sent.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

enum { PIECE = 1 << 20, LARGE = 32 << 20 };

static ptrdiff_t requestAt, suspendedAt, startedAt;
static char readingKey;

// nil: a file is gone, was changed since it was chosen, or the disk is full
static NSData *all(NSInputStream *s) {
    NSMutableData *d = [NSMutableData data];
    char *b = malloc(PIECE), name[1024];
    int f = -1;
    off_t size = 0;
    NSInteger n;
    [s open];
    while ((n = [s read:(uint8_t *)b maxLength:PIECE]) > 0) {
        if (f < 0 && size + n > LARGE) {
            snprintf(name, sizeof name, "%s/upload-XXXXXX", NSTemporaryDirectory().fileSystemRepresentation);
            f = mkstemp(name);
            if (f < 0) {
                n = -1;
                break;
            }
            unlink(name);
            if (write(f, d.bytes, d.length) != (ssize_t)d.length) {
                n = -1;
                break;
            }
            d = nil;
        }
        if (f < 0) {
            [d appendBytes:b length:n];
        } else if (write(f, b, n) != n) {
            n = -1;
            break;
        }
        size += n;
    }
    BOOL bad = n < 0 || s.streamStatus == NSStreamStatusError;
    [s close];
    free(b);
    if (f < 0) return bad ? nil : d;
    void *p = bad ? MAP_FAILED : mmap(NULL, size, PROT_READ, MAP_PRIVATE, f, 0);
    close(f);
    return p == MAP_FAILED
               ? nil
               : [[[NSData alloc] initWithBytesNoCopy:p
                                               length:size
                                          deallocator:^(void *q, NSUInteger l) { munmap(q, l); }] autorelease];
}

static void (*old_resume)(NSURLSessionTask *, SEL);

static void resume(NSURLSessionTask *self, SEL s) {
    char *me = (char *)self;
    NSInputStream *stream = nil;
    BOOL waits = NO;
    @synchronized(self) {
        // Started already, as far as anybody else knows
        if (objc_getAssociatedObject(self, &readingKey))
            waits = *(NSUInteger *)(me + suspendedAt) == 1;
        else if (!*(BOOL *)(me + startedAt) && *(NSUInteger *)(me + suspendedAt) == 1 &&
                 (stream = [[(*(NSURLRequest **)(me + requestAt)).HTTPBodyStream retain] autorelease]))
            objc_setAssociatedObject(self, &readingKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    if (waits) return;
    if (!stream) return old_resume(self, s);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSData *d = all(stream);
            @synchronized(self) {
                // Without the body the stream stays, and Darling's code ends the request with an error
                if (d) {
                    NSURLRequest **at = (NSURLRequest **)(me + requestAt);
                    NSMutableURLRequest *q = [*at mutableCopy];
                    q.HTTPBodyStream = nil;
                    q.HTTPBody = d;
                    [*at release];
                    *at = q;
                }
                objc_setAssociatedObject(self, &readingKey, nil, OBJC_ASSOCIATION_RETAIN);
            }
            if (!d) fprintf(stderr, "[uploads] a file cannot be read\n");
            old_resume(self, s);
        }
    });
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("__NSCFURLSessionDataTask");
    Method m = class_getInstanceMethod(c, @selector(resume));
    Ivar q = class_getInstanceVariable(c, "_currentRequest"), n = class_getInstanceVariable(c, "_suspendCount"),
         b = class_getInstanceVariable(c, "_started");
    if (!m || !q || !n || !b) return;
    requestAt = ivar_getOffset(q);
    suspendedAt = ivar_getOffset(n);
    startedAt = ivar_getOffset(b);
    old_resume = (void *)method_setImplementation(m, (IMP)resume);
}
