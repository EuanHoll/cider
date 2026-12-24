// The microphone's sound units (microphone.m), for the functions that opus.m and sound.m give already.
#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <AudioUnit/AudioUnit.h>
#include <CoreAudio/CoreAudio.h>
BOOL SOWIsMicrophone(AudioUnit);
AudioComponent SOWMicrophoneComponent(const AudioComponentDescription *);
OSStatus SOWMicrophoneSet(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32),
    SOWMicrophoneStart(AudioUnit);
