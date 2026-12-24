// What the files about <video src> and <audio src> share: films.m (assets), filmitem.m (what plays), filmplayer.m (the
// player, its layer, and pictures for pages).
#import "hls.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>

#define MISSING(what)                                                 \
    -(NSMethodSignature *)methodSignatureForSelector : (SEL)s {       \
        NSMethodSignature *m = [super methodSignatureForSelector:s];  \
        if (!m) {                                                     \
            LOG(what ": %s is missing", sel_getName(s));              \
            m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"]; \
        }                                                             \
        return m;                                                     \
    }                                                                 \
    -(void)forwardInvocation : (NSInvocation *)i {                    \
        id none = nil;                                                \
        [i setReturnValue:&none];                                     \
    }
#define ALSO(name)                                                             \
    -(BOOL)isKindOfClass : (Class)c {                                          \
        return [super isKindOfClass:c] || [NSStringFromClass(c) isEqual:name]; \
    } // WebKit checks what it casts

@interface SOWResourceLoader : NSObject {
@public
    SOWFile *file;
}
@end

enum { UNKNOWN, MP4, MP3, ADTS, WAV, HLS };

// scan: how far the file was read for samples; whole: no more will come
@interface SOWAsset : NSObject {
@public
    SOWFile *file;
    SOWResourceLoader *loader;
    SOWMovie *movie;
    SOWStream *stream;
    int kind;
    uint64_t scan, soundFrom;
    int state;
    NSError *error;
    NSMutableArray *waiting;
    SOWPending *due;
    size_t room;
    double rateOfBytes;
    BOOL whole, measured;
    void (^first)(void);

    struct point {
        double time;
        uint64_t at;
    } *points;

    int marks;
}
- (CMTime)duration;
- (void)more:(double)until;
@end

@class SOWPlayer, SOWItem;

@interface SOWPlayerLayer : CALayer {
    SOWPlayer *player;
    CALayer *picture;
    NSString *gravity;
    BOOL ready;
    CGAffineTransform turn;
    CGSize shape;
}
- (void)sowTake:(SOWItem *)i;
@end

@interface SOWItemTrack : NSObject {
@public
    SOWMovieTrack *track;
    SOWItem *item;
    BOOL enabled;
}
@end

struct feed {
    SOWMovieTrack *t;
    id renderer;
    size_t next;
    double fed;
    int format;
};

@interface SOWItem : NSObject {
@public
    SOWAsset *asset;
    SOWPlayer *player;
    struct feed feeds[2];
    int count;
    dispatch_source_t timer;
    id clock;
    double wanted, target, hidden;
    BOOL running, seeking, ended;
    void (^sought)(BOOL);
    NSString *pitch;
    int beats;
    NSMutableArray *outputs;
    CALayer *surface;
    dispatch_queue_t work;
    CGSize shape;
}
@property (nonatomic) long status;
@property (nonatomic, retain) NSError *error;
@property (nonatomic, retain) NSArray *tracks, *loadedTimeRanges, *seekableTimeRanges;
@property (nonatomic) CGSize presentationSize;
@property (nonatomic) CMTime duration;
@property (nonatomic, getter=isPlaybackLikelyToKeepUp) BOOL playbackLikelyToKeepUp;
@property (nonatomic, getter=isPlaybackBufferFull) BOOL playbackBufferFull;
@property (nonatomic, getter=isPlaybackBufferEmpty) BOOL playbackBufferEmpty;
@property (nonatomic) BOOL hasEnabledAudio, hasEnabledVideo, canPlayFastForward, canPlayFastReverse;
- (CVPixelBufferRef)sowShown;
- (void)sowStart:(SOWPlayer *)p;
- (void)sowStop;
- (void)sowRate:(double)r;
@end

// layer: not kept
@interface SOWPlayer : NSObject {
@public
    id clock;
    SOWItem *item;
    float loud;
    BOOL quiet;
    SOWPlayerLayer *layer;
    float asked;
}
@property (nonatomic) long status, timeControlStatus;
@property (nonatomic, retain) NSError *error;
@property (nonatomic) BOOL allowsExternalPlayback, externalPlaybackActive,
    outputObscuredDueToInsufficientExternalProtection, automaticallyWaitsToMinimizeStalling,
    appliesMediaSelectionCriteriaAutomatically;
@property (nonatomic, copy) NSString *audioOutputDeviceUniqueID;
@property (nonatomic) long actionAtItemEnd;
- (void)sowEnded;
@end

// drawImage(video), WebGL textures and films that no layer shows. WebKit collects the frames from here: while playing
// by the clock, else when told that there is one.
@interface SOWVideoOutput : NSObject {
    SOWItem *item;
    CVPixelBufferRef last;
    id delegate;
    dispatch_queue_t queue;
    BOOL waiting;
}
@end

#pragma GCC visibility push(hidden)

// films.m
void onMain(void (^b)(void));

#pragma GCC visibility pop
