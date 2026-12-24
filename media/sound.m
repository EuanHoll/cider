// Web Audio plays through a sound unit of its own. Two things differ from a Mac there.
#import "media.h"
#include "microphone.h"

// WebKit answers "no sound yet" until the page has made some. A Mac asks again; Darling stops the stream for good, so
// it hears silence instead.
static OSStatus askAgain(void *info, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *stamp, UInt32 bus,
                         UInt32 frames, AudioBufferList *out) {
    AURenderCallbackStruct *theirs = info;
    for (UInt32 i = 0; out && i < out->mNumberBuffers; i++)
        if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
    theirs->inputProc(theirs->inputProcRefCon, flags, stamp, bus, frames, out);
    return 0;
}

GIVE(OSStatus, AudioUnitSetProperty,
     (AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element, const void *data,
      UInt32 size)) {
    if (SOWIsMicrophone(unit)) return SOWMicrophoneSet(unit, property, scope, element, data, size);
    if (property != kAudioUnitProperty_SetRenderCallback || !data || size < sizeof(AURenderCallbackStruct) ||
        !((AURenderCallbackStruct *)data)->inputProc)
        return AudioUnitSetProperty(unit, property, scope, element, data, size);
    // 16 bytes, kept: the unit may still be asking when it is closed
    AURenderCallbackStruct *theirs = malloc(sizeof *theirs);
    *theirs = *(AURenderCallbackStruct *)data;
    return AudioUnitSetProperty(unit, property, scope, element, &(AURenderCallbackStruct){askAgain, theirs},
                                sizeof *theirs);
}

// Darling keeps three blocks ready. WebKit asks for blocks of 128 frames: 8 ms in all, too little on a busy computer.
// The next unit to start gets this size instead.
void SOWSoundBuffer(UInt32 frames) {
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0};
    AudioDeviceID d = 0;
    UInt32 n = sizeof d, had = 0;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &n, &d)) return;
    a.mSelector = kAudioDevicePropertyBufferFrameSize;
    n = sizeof had;
    if (!AudioObjectGetPropertyData(d, &a, 0, NULL, &n, &had) && had != frames) {
        OSStatus e = AudioObjectSetPropertyData(d, &a, 0, NULL, sizeof frames, &frames);
        LOG("sound blocks of %u frames: %d", (unsigned)frames, (int)e);
    }
}

// 64 ms: a game's sounds still follow its picture
GIVE(OSStatus, AudioOutputUnitStart, (AudioUnit unit)) {
    if (SOWIsMicrophone(unit)) return SOWMicrophoneStart(unit);
    SOWSoundBuffer(1024);
    return AudioOutputUnitStart(unit);
}
