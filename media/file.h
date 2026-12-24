// A file on the web, loaded in pieces into a temporary file. All calls happen on its work queue.
#import "media.h"

@interface SOWFile : NSObject {
    // size: UINT64_MAX while unknown; limit: no need to load beyond this; plain: the server has no ranges
@public
    dispatch_queue_t work;
    uint64_t size, limit;
    NSURL *url, *final;
    id session;
    NSError *failure;
    void (^news)(void);
    int fd, count;

    struct span {
        uint64_t from, to;
    } *spans;

    NSMutableArray *pulls;
    int empty;
    BOOL closed, plain;
}
- (id)initWithURL:(NSURL *)u;
- (BOOL)has:(uint64_t)at length:(uint64_t)n;
- (uint64_t)loadedFrom:(uint64_t)at;            // the end of the loaded piece that contains it, or itself
- (void)want:(uint64_t)at;                      // sees to it that this byte and those after it come
- (NSData *)read:(uint64_t)at length:(size_t)n; // nil unless all of it is here

// Another file, whole or a part (length 0: whole), with the seconds it took; nil if that failed
- (void)get:(NSURL *)u from:(uint64_t)a length:(uint64_t)n done:(void (^)(NSData *, NSURL *, double))done;
- (void)close;
@end
