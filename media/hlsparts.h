// What the files about HTTP Live Streaming share: hls.m (the stream), hlsplaylists.m and hlssegments.m.
#import "hls.h"

#define HZ 90000 // the unit of all times

// part: counts the discontinuities; within one, the timestamps go on
@interface SOWSegment : NSObject {
@public
    NSURL *url, *map, *key;
    NSData *iv;
    double start, length;
    int64_t number;
    int part;
    uint64_t from, size, mapFrom, mapSize;
    BOOL hole;
}
@end

@interface SOWVariant : NSObject {
@public
    NSURL *url;
    double rate;
    int height;
    NSString *group, *codecs;
}
@end

// One playlist of segments that is being played: the pictures, with or without their sound, or sound alone.
// next: the number of the segment to load; end: up to where the film is here
@interface SOWLane : NSObject {
@public
    NSURL *url, *mapURL;
    NSArray *segments;
    SOWMovie *init;
    int64_t next, mapFrom;
    double target, looked, end;
    BOOL busy, listing, switching, live, whole, changed;
    int failures, reads;
}
@end

// The samples of one segment before they join the film: with the timestamps of the stream itself.
struct piece {
    NSMutableData *out;
    CMFormatDescriptionRef format[2];
    CGSize size;
    SOWSample *s[2];
    size_t n[2];
};

#pragma GCC visibility push(hidden)

// hlsplaylists.m
NSURL *address(NSString *s, NSURL *base);
NSDictionary *attributes(NSString *s);
NSString *after(NSString *line, NSString *tag);
NSArray *linesOf(NSData *d);
NSArray *segments(NSArray *lines, NSURL *base, SOWLane *lane, NSString **why);

// hlssegments.m
BOOL transport(NSData *d, struct piece *out);
BOOL plainSound(NSData *d, struct piece *out);
BOOL fragments(NSData *d, SOWMovie *init, struct piece *out);

#pragma GCC visibility pop
