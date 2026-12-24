// Plays two seconds of 440 Hz through Darling's CoreAudio: the way of WebKit's sound. tone.py checks what would have
// been heard.
#include <AudioToolbox/AudioToolbox.h>
#include <AudioUnit/AudioUnit.h>
#include <math.h>
#include <stdio.h>
#include <unistd.h>
static double at;
static long asked;

static OSStatus render(void *p, AudioUnitRenderActionFlags *f, const AudioTimeStamp *t, UInt32 bus, UInt32 n,
                       AudioBufferList *l) {
    for (UInt32 i = 0; i < n; i++, at += 440 * 2 * M_PI / 44100) {
        for (UInt32 b = 0; b < l->mNumberBuffers; b++) {
            for (UInt32 c = 0; c < l->mBuffers[b].mNumberChannels; c++)
                ((float *)l->mBuffers[b].mData)[i * l->mBuffers[b].mNumberChannels + c] = .25 * sin(at);
        }
    }
    asked += n;
    return 0;
}

int main(void) {
    AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                   kAudioUnitManufacturer_Apple};
    AudioUnit u;
    OSStatus r = AudioComponentInstanceNew(AudioComponentFindNext(0, &d), &u);
    if (r) {
        printf("no output: %d\n", (int)r);
        return 1;
    }
    AudioStreamBasicDescription s = {
        44100, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32};
    AURenderCallbackStruct c = {render};
    r = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &s, sizeof s)
            ?: AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &c, sizeof c)
            ?: AudioUnitInitialize(u)
            ?: AudioOutputUnitStart(u);
    printf("start: %d\n", (int)r);
    usleep(2000000);
    r = AudioOutputUnitStop(u);
    usleep(200000);
    long n = asked;
    usleep(200000);
    printf("stop: %d, %ld frames, %ld after that\n", (int)r, n, asked - n);
    return n < 80000 || asked != n;
}
