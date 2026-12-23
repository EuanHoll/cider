// HTTP Live Streaming: a film as a list of short files, recorded or live. Everything here happens on the work queue of the file.
#import "file.h"
#import "mp4.h"
@interface SOWStream : NSObject {
    @public SOWFile *file; SOWMovie *movie; NSString *why; BOOL ready, live, whole; double from, edge, start, target;  // times of the film: what the list offers, and where a live one begins to play
    id lanes[2]; NSArray *variants; NSMutableArray *chunks; NSMutableDictionary *offsets, *keys; uint64_t place; int turn, variant; double speed, at; BOOL cutting, ticking;
}
- (id)initWithFile:(SOWFile *)f text:(NSData *)first;  // the playlist at the file's address
- (void)keep:(double)now;                               // loads what comes next, looks for news in a live list, forgets what was played long ago
- (void)jump:(double)to;
- (NSData *)read:(uint64_t)at length:(size_t)n;
- (void)cut:(size_t *)first;                            // forgets the samples whose data are gone, and says how many of each track
- (CMTimeRange)loaded;
@end
