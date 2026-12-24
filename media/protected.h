// Protected films: PlayReady and the player for them are Windows' own, in ciderfilm.exe (native/playready, messages
// in native/media/film.h).
#import "media.h"
#include "../native/media/film.h"

// The Objective-C runtime's
extern id objc_loadWeakRetained(id *);
extern id objc_initWeak(id *, id);
extern void objc_destroyWeak(id *);

uint32_t SOWFilmNumber(void); // a new number for a film, a key request or a page's MediaKeys
BOOL SOWFilmSend(struct film_message m, const void *data, size_t size); // NO: not here

// Called on the main thread; nil: no more
void SOWFilmHear(uint32_t number, void (^)(const struct film_message *, NSData *, uint64_t when));
BOOL SOWFilmCanPlay(NSString *type, int level); // level: 2000 or 3000

// "system\ntype", anew each time. Only a page for films knows this way to ask, so Windows gets ready for one
BOOL SOWFilmAsk(NSString *question);

// An extension of a protected track's format in the process that reads the file: its samples begin with struct
// film_sample.
extern NSString *const SOWProtected;
// WebKit makes the format anew in the process that plays, without the extension, so there the samples speak for
// themselves: as H.264 or HEVC the mark would be a length of more than a gigabyte.
const struct film_sample *SOWProtection(CMSampleBufferRef); // NULL: not protected

// AAC's AudioSpecificConfig in the descriptors of 'esds' (mp4.m)
NSData *SOWSoundSetup(const void *cookie, size_t size);

// The renderers; surface: what stands for the film's picture
@protocol SOWFilmed
- (void)sowFilmShows:(id)surface;
- (void)sowFilmHasRoom;
- (void)sowFilmFailed:(int32_t)code;
@end

@protocol SOWFilmClock
- (void)sowRun:(double)rate time:(CMTime)t host:(CMTime)h;
@end // the synchronizer
// WebKit decodes a film itself when its page counts or draws the pictures. A protected one it gives to decoding.m,
// which passes each piece on to the renderer it is for and gives WebKit an empty picture with the piece's time: on a
// Mac too such a picture can be shown but not looked at.
#define SOWForRenderer \
    @"SOWRenderer" // in the attributes that a renderer recommends to WebKit for the decoder: a SOWWeak with itself

// get: nil once it is gone
@interface SOWWeak : NSObject {
@public
    id object;
}
+ (SOWWeak *)to:(id)o;
- (id)get;
@end
CVPixelBufferRef SOWNoPicture(void);
BOOL SOWIsNoPicture(CVImageBufferRef);

@interface SOWFilm : NSObject { // one for each synchronizer; it does nothing until the first protected sample
    // clock and renderers are weak
@public
    pthread_mutex_t lock;
    uint32_t number, turn;
    BOOL on, opened;
    CMFormatDescriptionRef formats[2];
    double sent[2], rate;
    float loud;
    id clock, renderers[2];
    CMTimebaseRef base;
    id surface;
    unsigned long pictures, dropped;
}
- (id)initWithClock:(id<SOWFilmClock>)c timebase:(CMTimebaseRef)b;
- (void)take:(CMSampleBufferRef)s track:(int)n from:(id<SOWFilmed>)r; // 0: picture, 1: sound
- (BOOL)roomFor:(int)n;
- (BOOL)holds:(int)n; // it has samples that are not shown yet
- (void)flush:(int)n;
- (BOOL)setRate:(double)r time:(CMTime)t; // NO: no protected film, the clock runs by itself
- (void)setLoud:(float)v;
@end
