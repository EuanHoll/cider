// The two sound units with which WebKit listens: "voice processing" (for calls: Windows takes echo and noise out, and
// the far side's sound is played through the same unit) and the plain one. Darling has neither for a microphone. The
// device numbers are compat/devices.m's, the sound comes from native/src/capture.cpp.
#import "media.h"
#include "microphone.h"
#include "../native/media/media.h"
#include <stdatomic.h>
extern uint64_t SOWMediaCall(uint32_t what, uint64_t argument);
extern const char *SOWMicrophoneID(AudioObjectID);

// Our audio units
static struct {
    int unused;
} voice, plain;

struct unit {
    BOOL voice, hears, speaks;
    AudioObjectID from, to;
    AudioStreamBasicDescription in, out;
    AURenderCallbackStruct heard, wanted;
    uint64_t stream;
    AudioUnit speaker;
    pthread_t thread;
    atomic_bool over;
    atomic_uint mute;
    float *block;
    UInt32 frames;
    BOOL running;
};
static struct unit *units[32];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

BOOL SOWIsMicrophone(AudioUnit u) {
    for (int i = 0; u && i < 32; i++)
        if (units[i] == (struct unit *)u) return YES;
    return NO;
}

AudioComponent SOWMicrophoneComponent(const AudioComponentDescription *d) {
    return !d || d->componentType != kAudioUnitType_Output              ? NULL
           : d->componentSubType == kAudioUnitSubType_VoiceProcessingIO ? (AudioComponent)&voice
           : d->componentSubType == kAudioUnitSubType_HALOutput         ? (AudioComponent)&plain
                                                                        : NULL;
}

GIVE(OSStatus, AudioComponentCopyName, (AudioComponent c, CFStringRef *name)) {
    if (c != (void *)&voice && c != (void *)&plain) return AudioComponentCopyName(c, name);
    *name = c == (void *)&voice ? CFSTR("Voice of Windows") : CFSTR("Microphone of Windows");
    CFRetain(*name);
    return 0;
}

GIVE(OSStatus, AudioComponentInstanceNew, (AudioComponent c, AudioComponentInstance *out)) {
    if (c != (void *)&voice && c != (void *)&plain) return AudioComponentInstanceNew(c, out);
    struct unit *u = calloc(1, sizeof *u);
    u->voice = c == (void *)&voice;
    u->speaks = YES;
    u->hears = u->voice;
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 n = 4;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &n, &u->from);
    a.mSelector = kAudioHardwarePropertyDefaultOutputDevice;
    n = 4;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &n, &u->to);
    u->in = u->out = (AudioStreamBasicDescription){
        48000, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved, 4, 1, 4, 1,
        32};
    pthread_mutex_lock(&lock);
    int i = 0;
    while (i < 32 && units[i])
        i++;
    if (i < 32) units[i] = u;
    pthread_mutex_unlock(&lock);
    if (i == 32) {
        free(u);
        return kAudioUnitErr_FailedInitialization;
    }
    *out = (AudioComponentInstance)u;
    return 0;
}

static void *listen(void *p) {
    struct unit *u = p;
    pthread_setname_np("microphone");
    struct sched_param s = {47};
    pthread_setschedparam(pthread_self(), SCHED_RR, &s);
    UInt32 used = 0;
    Float64 at = 0;
    while (!atomic_load(&u->over)) {
        // WebKit notices by itself that nothing comes
        struct capture_read r = {u->stream, 200};
        int got = (int)SOWMediaCall(CAPTURE_READ, (uint64_t)&r);
        if (got < 0) {
            LOG("the microphone is gone");
            break;
        }
        if (!got) continue;
        for (const float *f = (const float *)r.data[0]; r.samples > 0 && !atomic_load(&u->over);) {
            UInt32 n = MIN(u->frames - used, (UInt32)r.samples);
            if (atomic_load(&u->mute))
                memset(u->block + used, 0, n * 4);
            else
                memcpy(u->block + used, f, n * 4);
            used += n;
            f += n;
            r.samples -= n;
            if (used < u->frames) break;
            used = 0;
            AudioTimeStamp t = {.mSampleTime = at,
                                .mHostTime = mach_absolute_time(),
                                .mRateScalar = 1,
                                .mFlags = kAudioTimeStampSampleHostTimeValid | kAudioTimeStampRateScalarValid};
            at += u->frames;
            AudioUnitRenderActionFlags flags = 0;
            OSStatus e = 0;
            // WebKit takes the block with AudioUnitRender
            if (u->heard.inputProc) e = u->heard.inputProc(u->heard.inputProcRefCon, &flags, &t, 1, u->frames, NULL);
            if ((int64_t)at % (u->frames * 25) == 0) {
                LOG("microphone: %.0f frames, last answer %d, muted %d, first %.3f", at, (int)e, atomic_load(&u->mute),
                    u->block[7]);
            }
        }
    }
    return NULL;
}

// What WebKit has to say for the loudspeaker; it is silent at first and says so with an error that would stop
// Darling's unit.
static OSStatus speak(void *p, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *t, UInt32 bus, UInt32 n,
                      AudioBufferList *out) {
    struct unit *u = p;
    for (UInt32 i = 0; out && i < out->mNumberBuffers; i++)
        if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
    if (u->wanted.inputProc && !atomic_load(&u->over))
        u->wanted.inputProc(u->wanted.inputProcRefCon, flags, t, 0, n, out);
    return 0;
}

static void stop(struct unit *u) {
    if (!u->running) return;
    atomic_store(&u->over, true);
    if (u->thread) pthread_join(u->thread, NULL);
    u->thread = NULL;
    if (u->speaker) {
        AudioOutputUnitStop(u->speaker);
        AudioUnitUninitialize(u->speaker);
        AudioComponentInstanceDispose(u->speaker);
        u->speaker = NULL;
    }
    if (u->stream) SOWMediaCall(CAPTURE_CLOSE, u->stream);
    u->stream = 0;
    free(u->block);
    u->block = NULL;
    u->running = NO;
    LOG("microphone closed");
}

OSStatus SOWMicrophoneStart(AudioUnit unit) {
    struct unit *u = (struct unit *)unit;
    if (u->running) return 0;
    atomic_store(&u->over, false);
    if (u->hears) {
        struct capture_open o = {.kind = CAPTURE_MICROPHONE,
                                 .id = SOWMicrophoneID(u->from),
                                 .rate = (int)u->in.mSampleRate,
                                 .call = u->voice};
        if (o.id) u->stream = SOWMediaCall(CAPTURE_OPEN, (uint64_t)&o);
        LOG("microphone %u %s at %d Hz", (unsigned)u->from, u->stream ? "open" : "refused", o.rate);
        if (!u->stream) return kAudioHardwareNotRunningError;
        u->frames = MAX(1, (UInt32)u->in.mSampleRate / 50);
        u->block = calloc(u->frames, 4);
    }
    if (u->speaks && u->wanted.inputProc) {
        AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                       kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent c = AudioComponentFindNext(NULL, &d);
        AURenderCallbackStruct s = {speak, u};
        OSStatus e = c ? AudioComponentInstanceNew(c, &u->speaker) : -1;
        if (!e) {
            e = AudioUnitSetProperty(u->speaker, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &u->out,
                                     sizeof u->out);
        }
        if (!e) {
            e = AudioUnitSetProperty(u->speaker, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &s,
                                     sizeof s);
        }
        if (!e) e = AudioUnitInitialize(u->speaker);
        SOWSoundBuffer(1024);
        if (!e) e = AudioOutputUnitStart(u->speaker);
        if (e) LOG("the call's loudspeaker: %d", (int)e);
    }
    u->running = YES;
    if (u->hears && pthread_create(&u->thread, NULL, listen, u)) {
        u->thread = NULL;
        stop(u);
        return -1;
    }
    return 0;
}

GIVE(OSStatus, AudioOutputUnitStop, (AudioUnit u)) {
    if (!SOWIsMicrophone(u)) return AudioOutputUnitStop(u);
    stop((struct unit *)u);
    return 0;
}

GIVE(OSStatus, AudioComponentInstanceDispose, (AudioComponentInstance u)) {
    if (!SOWIsMicrophone(u)) return AudioComponentInstanceDispose(u);
    stop((struct unit *)u);
    pthread_mutex_lock(&lock);
    for (int i = 0; i < 32; i++)
        if (units[i] == (struct unit *)u) units[i] = NULL;
    pthread_mutex_unlock(&lock);
    free(u);
    return 0;
}

GIVE(OSStatus, AudioUnitInitialize, (AudioUnit u)) { return SOWIsMicrophone(u) ? 0 : AudioUnitInitialize(u); }

GIVE(OSStatus, AudioUnitUninitialize, (AudioUnit u)) {
    if (!SOWIsMicrophone(u)) return AudioUnitUninitialize(u);
    stop((struct unit *)u);
    return 0;
}

GIVE(OSStatus, AudioUnitRender,
     (AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *t, UInt32 bus, UInt32 n,
      AudioBufferList *out)) {
    if (!SOWIsMicrophone(unit)) return AudioUnitRender(unit, flags, t, bus, n, out);
    struct unit *u = (struct unit *)unit;
    if (bus != 1 || !out || !out->mNumberBuffers || n > u->frames || !u->block) return kAudio_ParamError;
    for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
        AudioBuffer *b = &out->mBuffers[i];
        if (!b->mData || b->mDataByteSize < n * 4) return kAudio_ParamError;
        memcpy(b->mData, u->block, n * 4);
        b->mDataByteSize = n * 4;
    }
    return 0;
}

OSStatus SOWMicrophoneSet(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement e,
                          const void *data, UInt32 size) {
    struct unit *u = (struct unit *)unit;
    if (!data || size < 4) return kAudioUnitErr_InvalidPropertyValue;
    UInt32 v = *(const UInt32 *)data;
    switch (property) {
    case kAudioOutputUnitProperty_EnableIO:
        if (e)
            u->hears = v;
        else
            u->speaks = v;
        return 0;
    case kAudioOutputUnitProperty_CurrentDevice:
        if (!e) {
            if (SOWMicrophoneID(v))
                u->from = v;
            else
                u->to = v;
            return 0;
        }
        if (!SOWMicrophoneID(v)) return kAudioUnitErr_InvalidPropertyValue;
        u->from = v;
        return 0;
    case kAudioOutputUnitProperty_SetInputCallback:
        if (size < sizeof u->heard) return kAudioUnitErr_InvalidPropertyValue;
        u->heard = *(const AURenderCallbackStruct *)data;
        return 0;
    case kAudioUnitProperty_SetRenderCallback:
        if (size < sizeof u->wanted) return kAudioUnitErr_InvalidPropertyValue;
        u->wanted = *(const AURenderCallbackStruct *)data;
        return 0;
    case kAudioUnitProperty_StreamFormat: {
        const AudioStreamBasicDescription *f = data;
        if (size < sizeof *f || f->mFormatID != kAudioFormatLinearPCM || f->mSampleRate < 8000 ||
            f->mSampleRate > 192000)
            return kAudioUnitErr_FormatNotSupported;
        if (e) {
            if (f->mChannelsPerFrame != 1 || !(f->mFormatFlags & kAudioFormatFlagIsFloat) || f->mBitsPerChannel != 32)
                return kAudioUnitErr_FormatNotSupported;
            u->in = *f;
        } else {
            u->out = *f;
        }
        return 0;
    }
    case 2104 /* kAUVoiceIOProperty_MuteOutput */: atomic_store(&u->mute, v); return 0;
    // Without voice processing, gain, how much quieter other sound gets: Windows' own affair
    case 2100:
    case 2101:
    case 2108: return u->voice ? 0 : kAudioUnitErr_InvalidProperty;
    }
    return kAudioUnitErr_InvalidProperty;
}

GIVE(OSStatus, AudioUnitGetProperty,
     (AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement e, void *data,
      UInt32 *size)) {
    if (!SOWIsMicrophone(unit)) return AudioUnitGetProperty(unit, property, scope, e, data, size);
    struct unit *u = (struct unit *)unit;
    if (!data || !size) return kAudioUnitErr_InvalidPropertyValue;
    UInt32 v;
    switch (property) {
    case kAudioUnitProperty_StreamFormat:
        if (*size < sizeof u->in) return kAudioUnitErr_InvalidPropertyValue;
        *(AudioStreamBasicDescription *)data = e ? u->in : u->out;
        *size = sizeof u->in;
        return 0;
    case kAudioOutputUnitProperty_CurrentDevice: v = e ? u->from : u->to; break;
    case kAudioOutputUnitProperty_EnableIO: v = e ? u->hears : u->speaks; break;
    case kAudioOutputUnitProperty_IsRunning: v = u->running; break;
    case kAudioUnitProperty_MaximumFramesPerSlice: v = 4096; break;
    case 2104: v = atomic_load(&u->mute); break;
    case kAudioUnitProperty_Latency:
        if (*size < 8) return kAudioUnitErr_InvalidPropertyValue;
        *(Float64 *)data = 0.02;
        *size = 8;
        return 0;
    default: return kAudioUnitErr_InvalidProperty;
    }
    if (*size < 4) return kAudioUnitErr_InvalidPropertyValue;
    *(UInt32 *)data = v;
    *size = 4;
    return 0;
}
