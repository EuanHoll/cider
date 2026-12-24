// Reads the boxes of MP4 files: tracks from 'moov', samples from 'moof'. Everything comes from the network, so no
// read goes past its box.
#import "media.h"
#include "../native/media/film.h"

typedef struct {
    const uint8_t *p, *end;
} SOWBox;

static inline uint64_t take(SOWBox *b, int n) {
    uint64_t v = 0;
    if (b->end - b->p < n) {
        b->p = b->end;
        return 0;
    }
    while (n--)
        v = v << 8 | *b->p++;
    return v;
}

static inline void skip(SOWBox *b, size_t n) { b->p += MIN(n, (size_t)(b->end - b->p)); }

static inline size_t left(SOWBox *b) { return b->end - b->p; }

BOOL SOWNextBox(SOWBox *in, SOWBox *out, uint32_t *type); // steps over one box; NO at the end or at nonsense
BOOL SOWFindBox(SOWBox in, SOWBox *out, uint32_t type);

// decode is in track units; shown at decode + shift; format: which of the track's formats, if they change; guard:
// where in the film's guards, plus 1, its struct film_sample is
typedef struct {
    uint64_t at;
    uint32_t size, duration;
    int64_t decode;
    int32_t shift;
    BOOL key;
    uint16_t format;
    uint32_t guard;
} SOWSample;

// Stands for an AVAssetTrack: WebKit asks these for no more than their descriptions
@interface SOWMovieTrack : NSObject {
@public
    uint32_t number, scale, usualDuration, usualSize, usualFlags;
    int64_t next, start;
    BOOL video;
    CMFormatDescriptionRef format;
    CGSize size;
    CGAffineTransform turn;
    NSString *language;
    id asset;
    double length;
    // Of a whole file, from 'stbl'
    SOWSample *samples;
    size_t count;
    // Of a protected track: guarded for sure, else some of its samples may be; what 'tenc' says of all samples; a
    // 'sgpd' that says it of some
    BOOL guarded;
    struct film_sample guard;
    NSData *groups;
    // Of a stream whose quality changes or a track with several descriptions; nil: always format
    NSMutableArray *formats;

    // The descriptions in 'stsd', counted from 0: a protected film often begins with a part that is not, described by
    // an entry of its own
    struct {
        uint16_t format;
        BOOL guarded;
        struct film_sample guard;
    } entries[8];

    uint32_t entryCount, usualEntry;
}
@end

// Takes the place of an AVAsset
@interface SOWMovie : NSObject {
@public
    NSMutableArray *tracks;
    double length;
    BOOL protected, fragmented;
    NSMutableData *guards;
}
@end
SOWMovie *SOWReadMovie(SOWBox moov); // nil if there is nothing in it that we can play

typedef struct {
    SOWSample s;
    SOWMovieTrack *t;
} SOWPending;

// The samples of a 'moof' that starts at start, in the order of the file
size_t SOWReadFragment(SOWMovie *, SOWBox moof, uint64_t start, SOWPending **list, size_t *room);
CMSampleBufferRef SOWNewSample(SOWMovieTrack *t, const SOWSample *s, const void *bytes);
BOOL SOWCanPlay(NSString *mimeType, BOOL streamed); // with or without codecs
