// Shared by media/*.m, the library that fills the gaps between WebKit and Darling's media frameworks (docs/media.md).
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <mach/mach_time.h>
#include <CoreAudio/HostTime.h>

// Functions and constants that WebKit looks up by name. SOWMediaSymbol finds them before Darling's own.
struct sowEntry {
    const char *name;
    const void *address;
};

#define TABLE(symbol, value)                                                                      \
    __attribute__((used, section("__DATA,__sowtable"))) static struct sowEntry entry_##symbol = { \
        #symbol, (const void *)(value)};
#define GIVE(result, name, args)   \
    static result sow_##name args; \
    TABLE(name, sow_##name) static result sow_##name args
#define NAMED(name)                              \
    static NSString *const sow_##name = @ #name; \
    TABLE(name, &sow_##name)
#define LOG(...)                                                                  \
    do {                                                                          \
        FILE *f_ = SOWMediaTalk();                                                \
        if (f_) fprintf(f_, "[media] " __VA_ARGS__), fputc('\n', f_), fflush(f_); \
    } while (0)

// A file of its own: WebKit's GPU process keeps nothing written to stderr. None unless testing.
FILE *SOWMediaTalk(void);
const void *SOWMediaSymbol(const char *name);
void SOWSoundBuffer(UInt32 frames); // enough sound kept ready; call before a sound unit starts

// From Apple's public headers; Darling's lack these.
typedef struct {
    AudioStreamBasicDescription mASBD;
    AudioChannelLayoutTag mChannelLayoutTag;
} SOWFormatItem;

typedef CFTypeRef CMBufferRef;
typedef struct opaqueCMBufferQueue *CMBufferQueueRef;
typedef struct opaqueCMBufferQueueTriggerToken *CMBufferQueueTriggerToken;
typedef void (*CMBufferQueueTriggerCallback)(void *, CMBufferQueueTriggerToken);
typedef int32_t CMBufferQueueTriggerCondition;
#pragma pack(push, 4)

typedef struct {
    uint32_t version;
    void *refcon;
    CMTime (*getDecodeTimeStamp)(CMBufferRef, void *), (*getPresentationTimeStamp)(CMBufferRef, void *),
        (*getDuration)(CMBufferRef, void *);
    Boolean (*isDataReady)(CMBufferRef, void *);
    CFComparisonResult (*compare)(CMBufferRef, CMBufferRef, void *);
    CFStringRef dataBecameReadyNotification;
    size_t (*getSize)(CMBufferRef, void *);
} CMBufferCallbacks;

#pragma pack(pop)

// Timebases whose timers and observers work: Darling's have neither.
// Invalid times mean "as it is" and "now"
void SOWSetTimebase(CMTimebaseRef, double rate, CMTime time, CMTime hostTime);
extern CFStringRef const SOWRateChanged;

static inline double seconds(CMTime t) { return CMTIME_IS_NUMERIC(t) ? (double)t.value / t.timescale : NAN; }

CMTime SOWTimeOf(CMSampleBufferRef); // when a sample is shown
const AudioStreamPacketDescription *SOWPackets(CMSampleBufferRef, CMItemCount *);
