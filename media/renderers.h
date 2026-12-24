// What the files about showing and playing samples share: renderers.m (the clock), videorenderer.m, soundrenderer.m and
// frames.m (pictures in shared memory).
#import "protected.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

@protocol SOWClocked
- (void)sowSetTimebase:(CMTimebaseRef)b;
- (void)sowSetFilm:(SOWFilm *)f;
- (void)sowClockChanged;
@end
#define NOTE(name)                                \
    static NSString *const note_##name = @ #name; \
    TABLE(name, &note_##name)

// Making shared memory for every picture costs more than filling it, so a film's pictures take turns in a few
// surfaces. One is free again when only this list holds it.
struct ring {
    CVPixelBufferRef b[16];
    long held[16];
    double since[16];
};

@interface AVSampleBufferVideoRenderer : NSObject <SOWClocked, SOWFilmed> {
    // When a picture was shown
    pthread_mutex_t lock;
    dispatch_queue_t queue, work, asker;
    void (^ask)(void);
    dispatch_source_t timer;
    CMTimebaseRef base;
    double last;
    // film: where protected samples go; away: the last one went there; stand: what is shown for it
    NSMutableArray *waiting, *frames;
    CVPixelBufferRef shown;
    VTDecompressionSessionRef session;
    CMFormatDescriptionRef format;
    int failures, generation, sessionGeneration;
    unsigned long total, dropped;
    BOOL fresh, showing, feeding, away;
    struct ring ring;
    SOWFilm *film;
    id stand;
    // Not kept: the layer keeps us and clears this; told: who hears that a frame is shown, if not the layer
@public
    CALayer *layer, *told;
}
@property (nonatomic, retain) NSError *error;
@property (nonatomic) long status;
@property (nonatomic) BOOL preventsDisplaySleepDuringVideoPlayback, preventsAutomaticBackgroundingDuringVideoPlayback,
    preventsCapture, requiresFlushToResumeDecoding;
@property (nonatomic) BOOL outputObscuredDueToInsufficientExternalProtection;
@end

@interface SOWDisplayLayer : AVSampleBufferDisplayLayer <SOWClocked> {
    AVSampleBufferVideoRenderer *renderer;
    BOOL ready;
}
@end

@interface SOWAudioRenderer : AVSampleBufferAudioRenderer <SOWClocked, SOWFilmed> {
    pthread_mutex_t lock;
    dispatch_queue_t queue, asker;
    void (^ask)(void);
    dispatch_source_t timer;
    CMTimebaseRef base;
    NSMutableArray *waiting;
    AudioConverterRef converter;
    CMFormatDescriptionRef format;
    struct sound *first, *last;
    double expected, playhead;
    AudioUnit unit;
    BOOL running, noDevice;
    float loud;
    BOOL quiet;
    int generation, seen;
    const uint8_t *input;
    const AudioStreamPacketDescription *packets;
    long inputPackets, given;
    size_t packetSize, inputSize;
    AudioStreamPacketDescription one;
    SOWFilm *film;
    BOOL away;
}
@property (nonatomic, retain) NSError *error;
@property (nonatomic, copy) NSString *audioTimePitchAlgorithm, *audioOutputDeviceUniqueID;
@property (nonatomic) long status;
- (BOOL)sowPlaysOn;
@end

#pragma GCC visibility push(hidden)

// frames.m
double wall(void);
void emptyRing(struct ring *r);
CVPixelBufferRef copyAsBGRA(CVPixelBufferRef in, struct ring *ring);
extern __thread BOOL forUs;
void takeBuffers(void);

#pragma GCC visibility pop
