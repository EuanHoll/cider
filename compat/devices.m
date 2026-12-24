// The microphones of Windows as CoreAudio's devices, under their own names. Darling knows one device, for sound going
// out; it stays the one for that and takes the name of the loudspeaker that Windows has chosen. WebKit asks in
// Safari's own process (the list) and in the GPU process (which opens one, media/microphone.m).
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>
#include <pthread.h>
#include "../native/media/media.h"
extern int64_t SOWWindowsMedia(uint32_t what, uint64_t argument);

enum { FIRST = 0x5000, MOST = 256 };

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

// A number stays with its microphone as long as the process lives
static struct capture_device known[MOST];
static int count;
static BOOL there[MOST];

static int usual = -1;
static uint64_t looked;

// Reads the list again, at most every half second: WebKit asks a dozen things about each one in a row.
static void look(BOOL now) {
    uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!now && looked && t - looked < 500000000) return;
    looked = t;
    struct capture_device *d = calloc(64, sizeof *d);
    struct capture_list l = {CAPTURE_MICROPHONE, 64, d};
    int n = (int)SOWWindowsMedia(CAPTURE_LIST, (uint64_t)&l);
    if (n > 64) n = 64;
    memset(there, 0, sizeof there);
    usual = -1;
    for (int i = 0; i < n; i++) {
        int k = 0;
        while (k < count && strcmp(known[k].id, d[i].id))
            k++;
        if (k == MOST) continue;
        if (k == count) count++;
        known[k] = d[i];
        there[k] = YES;
        if (d[i].usual) usual = k;
    }
    if (usual < 0) {
        for (int k = 0; k < count; k++) {
            if (there[k]) {
                usual = k;
                break;
            }
        }
    }
    free(d);
}

__attribute__((visibility("default"))) const char *SOWMicrophoneID(AudioObjectID o) {
    return o >= FIRST && o < FIRST + count ? known[o - FIRST].id : NULL;
}

static OSStatus put(const void *value, UInt32 n, UInt32 *size, void *out) {
    if (!size) return kAudioHardwareBadPropertySizeError;
    if (out) {
        if (*size < n) return kAudioHardwareBadPropertySizeError;
        memcpy(out, value, n);
    }
    *size = n;
    return 0;
}

static OSStatus text(const char *s, UInt32 *size, void *out) {
    CFStringRef c = NULL;
    if (out) c = CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8) ?: CFSTR("");
    return put(&c, sizeof c, size, out);
}

// One question about a microphone. out: none when only the size is asked.
static OSStatus answer(int k, const AudioObjectPropertyAddress *a, UInt32 *size, void *out) {
    UInt32 one = 1, none = 0;
    Float64 rate = 48000;
    BOOL input = a->mScope != kAudioDevicePropertyScopeOutput;
    switch (a->mSelector) {
    case kAudioDevicePropertyStreamConfiguration: {
        if (!input) {
            UInt32 zero = 0;
            return put(&zero, sizeof zero, size, out);
        }
        AudioBufferList l = {1, {{1, 0, NULL}}};
        return put(&l, sizeof l, size, out);
    }
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID: return text(known[k].id, size, out);
    case kAudioObjectPropertyName: return text(known[k].name, size, out);
    case kAudioObjectPropertyManufacturer: return text("", size, out);
    // WebKit takes only devices of the system itself
    case kAudioObjectPropertyCreator: return text("com.apple.audio.CoreAudio", size, out);
    case kAudioDevicePropertyDeviceIsAlive: return put(there[k] ? &one : &none, 4, size, out);
    case kAudioDevicePropertyNominalSampleRate: return put(&rate, sizeof rate, size, out);
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange r = {rate, rate};
        return put(&r, sizeof r, size, out);
    }
    case kAudioDevicePropertyBufferFrameSize: {
        UInt32 n = 480;
        return put(&n, 4, size, out);
    }
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyDeviceIsRunningSomewhere: return put(&none, 4, size, out);
    case kAudioObjectPropertyClass: {
        AudioClassID c = kAudioDeviceClassID;
        return put(&c, 4, size, out);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static BOOL ours(AudioObjectID o) { return o >= FIRST && o < FIRST + MOST; }

static OSStatus question(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 *size, void *out) {
    pthread_mutex_lock(&lock);
    look(NO);
    OSStatus e = (int)(o - FIRST) < count ? answer(o - FIRST, a, size, out) : kAudioHardwareBadObjectError;
    pthread_mutex_unlock(&lock);
    return e;
}

// Sound goes out in blocks of this many frames (media/sound.m sees to it). WebKit hands a microphone's sound on in
// blocks as long as the ones it hears of here, and keeps two of them ready for Web Audio, which takes a whole block
// for the loudspeaker at once: told a smaller number, it would always run dry.
enum { BLOCK = 1024 };

// Darling's device says that it can listen, too; that would be through a sound server that is not here.
static BOOL listens(AudioObjectID o, const AudioObjectPropertyAddress *a) {
    return o != kAudioObjectSystemObject && a->mSelector == kAudioDevicePropertyStreamConfiguration &&
           a->mScope == kAudioDevicePropertyScopeInput;
}

static OSStatus getSize(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 q, const void *with,
                        UInt32 *size) {
    if (!a || !size) return kAudioHardwareIllegalOperationError;
    if (ours(o)) return question(o, a, size, NULL);
    if (listens(o, a)) {
        *size = 0;
        return 0;
    }
    if (o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDefaultInputDevice) {
        *size = 4;
        return 0;
    }
    OSStatus e = AudioObjectGetPropertyDataSize(o, a, q, with, size);
    // Of Darling's own only the one that sound goes to
    if (!e && o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDevices) {
        *size = 4;
        pthread_mutex_lock(&lock);
        look(NO);
        for (int k = 0; k < count; k++)
            if (there[k]) *size += 4;
        pthread_mutex_unlock(&lock);
    }
    return e;
}

static OSStatus getData(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 q, const void *with, UInt32 *size,
                        void *out) {
    if (!a || !size || !out) return kAudioHardwareIllegalOperationError;
    if (ours(o)) return question(o, a, size, out);
    if (listens(o, a)) {
        *size = 0;
        return 0;
    }
    if (o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDefaultInputDevice) {
        pthread_mutex_lock(&lock);
        look(NO);
        AudioObjectID d = usual < 0 ? kAudioObjectUnknown : FIRST + usual;
        pthread_mutex_unlock(&lock);
        return put(&d, 4, size, out);
    }
    if (o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDevices) {
        UInt32 room = *size, had = 4;
        AudioObjectPropertyAddress first = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal,
                                            0};
        if (room < 4) return kAudioHardwareBadPropertySizeError;
        if (AudioObjectGetPropertyData(o, &first, 0, NULL, &had, out)) had = 0;
        pthread_mutex_lock(&lock);
        look(NO);
        for (int k = 0; k < count; k++) {
            if (there[k] && had + 4 <= room) {
                *(AudioObjectID *)((char *)out + had) = FIRST + k;
                had += 4;
            }
        }
        pthread_mutex_unlock(&lock);
        *size = had;
        return 0;
    }
    if (o != kAudioObjectSystemObject && a->mSelector == kAudioDevicePropertyBufferFrameSize && *size >= 4) {
        OSStatus e = AudioObjectGetPropertyData(o, a, q, with, size, out);
        if (!e && *(UInt32 *)out < BLOCK) *(UInt32 *)out = BLOCK;
        return e;
    }
    if (o != kAudioObjectSystemObject && a->mSelector == kAudioObjectPropertyName) {
        struct capture_device *d = calloc(1, sizeof *d);
        struct capture_list l = {CAPTURE_SPEAKER, 1, d};
        BOOL found = SOWWindowsMedia(CAPTURE_LIST, (uint64_t)&l) > 0 && *d->name;
        OSStatus e = found ? text(d->name, size, out) : 0;
        free(d);
        if (found) return e;
    }
    return AudioObjectGetPropertyData(o, a, q, with, size, out);
}

static Boolean has(AudioObjectID o, const AudioObjectPropertyAddress *a) {
    UInt32 n = 0;
    if (a && ours(o)) return !question(o, a, &n, NULL);
    if (a && o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDefaultInputDevice) return true;
    return AudioObjectHasProperty(o, a);
}

static OSStatus set(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 q, const void *with, UInt32 n,
                    const void *value) {
    UInt32 block = BLOCK;
    if (!ours(o) && a && a->mSelector == kAudioDevicePropertyBufferFrameSize && n >= 4 && value &&
        *(const UInt32 *)value < BLOCK)
        value = &block;
    return ours(o) ? kAudioHardwareUnknownPropertyError : AudioObjectSetPropertyData(o, a, q, with, n, value);
}

static OSStatus settable(AudioObjectID o, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!ours(o)) return AudioObjectIsPropertySettable(o, a, out);
    *out = false;
    return 0;
}

// Who wants to hear that microphones came and went, or that another one is the usual one.
static NSMutableArray *listeners;

static void *watch(void *none) {
    pthread_setname_np("microphones that come and go");
    for (uint32_t seen = 1;;) {
        uint32_t now = (uint32_t)SOWWindowsMedia(CAPTURE_CHANGES, seen);
        if (!now) return NULL;
        if (now == seen) continue;
        seen = now;
        @autoreleasepool {
            pthread_mutex_lock(&lock);
            look(YES);
            NSArray *all = [[listeners copy] autorelease];
            pthread_mutex_unlock(&lock);
            for (NSArray *one in all) {
                dispatch_async(one[0], ^{
                    AudioObjectPropertyAddress a[] = {
                        {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0},
                        {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, 0}};
                    ((AudioObjectPropertyListenerBlock)one[1])(2, a);
                });
            }
        }
    }
}

static OSStatus addBlock(AudioObjectID o, const AudioObjectPropertyAddress *a, dispatch_queue_t q,
                         AudioObjectPropertyListenerBlock b) {
    if (ours(o)) return 0;
    BOOL list = o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDevices;
    if (list && b) { // who asks for the list asks for the usual one as well, with the same block: one call says both
        pthread_mutex_lock(&lock);
        if (!listeners) {
            listeners = [NSMutableArray new];
            pthread_t t;
            if (!pthread_create(&t, NULL, watch, NULL)) pthread_detach(t);
        }
        [listeners addObject:@[ (id)(q ?: dispatch_get_global_queue(0, 0)), [[b copy] autorelease] ]];
        pthread_mutex_unlock(&lock);
    }
    if (o == kAudioObjectSystemObject && a->mSelector == kAudioHardwarePropertyDefaultInputDevice) return 0;
    OSStatus e = AudioObjectAddPropertyListenerBlock(o, a, q, b);
    return list ? 0 : e;
}

static OSStatus add(AudioObjectID o, const AudioObjectPropertyAddress *a, AudioObjectPropertyListenerProc p,
                    void *info) {
    return ours(o) ? kAudioHardwareUnknownPropertyError : AudioObjectAddPropertyListener(o, a, p, info);
}

static OSStatus takeAway(AudioObjectID o, const AudioObjectPropertyAddress *a, AudioObjectPropertyListenerProc p,
                         void *info) {
    return ours(o) ? 0 : AudioObjectRemovePropertyListener(o, a, p, info);
}

INTERPOSE(getSize, AudioObjectGetPropertyDataSize);
INTERPOSE(getData, AudioObjectGetPropertyData);
INTERPOSE(has, AudioObjectHasProperty);
INTERPOSE(set, AudioObjectSetPropertyData);
INTERPOSE(settable, AudioObjectIsPropertySettable);
INTERPOSE(addBlock, AudioObjectAddPropertyListenerBlock);
INTERPOSE(add, AudioObjectAddPropertyListener);
INTERPOSE(takeAway, AudioObjectRemovePropertyListener);
