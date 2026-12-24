// Opus sound: Darling's AudioConverter decodes it (with FFmpeg), but nothing says so. WebKit asks for a decoder
// component and for the format behind a header; without answers it drops the sound of every WebM file and calls the
// type unsupported.
#import "media.h"
#include "microphone.h"

static struct {
    int unused;
} decoder;

static BOOL opus(const AudioStreamBasicDescription *f) { return f && f->mFormatID == kAudioFormatOpus; }

GIVE(AudioComponent, AudioComponentFindNext, (AudioComponent after, const AudioComponentDescription *d)) {
    if (d && d->componentType == 'adec' && d->componentSubType == kAudioFormatOpus)
        return after ? NULL : (AudioComponent)&decoder;
    AudioComponent microphone = SOWMicrophoneComponent(d);
    if (microphone) return after ? NULL : microphone;
    return AudioComponentFindNext(after, d);
}

// From an "OpusHead" header: the output is always 48 kHz. How long a packet is stands in the packet itself, so frames
// per packet stay open.
static AudioStreamBasicDescription described(const uint8_t *head, size_t n, int channels) {
    if (n >= 19 && !memcmp(head, "OpusHead", 8)) channels = head[9];
    return (AudioStreamBasicDescription){48000, kAudioFormatOpus, 0, 0, 0, 0, channels ?: 2};
}

GIVE(OSStatus, AudioFormatGetPropertyInfo, (AudioFormatPropertyID p, UInt32 n, const void *in, UInt32 *size)) {
    if (p == kAudioFormatProperty_FormatList && in && n >= sizeof(AudioFormatInfo) &&
        opus(&((AudioFormatInfo *)in)->mASBD)) {
        *size = sizeof(AudioFormatListItem);
        return 0;
    }
    return AudioFormatGetPropertyInfo(p, n, in, size);
}

GIVE(OSStatus, AudioFormatGetProperty, (AudioFormatPropertyID p, UInt32 n, const void *in, UInt32 *size, void *out)) {
    if (p == kAudioFormatProperty_FormatInfo && out && size && *size >= sizeof(AudioStreamBasicDescription) &&
        opus(out)) {
        AudioStreamBasicDescription *f = out;
        *f = described(in, in ? n : 0, f->mChannelsPerFrame);
        *size = sizeof *f;
        return 0;
    }
    if (p == kAudioFormatProperty_FormatList && in && n >= sizeof(AudioFormatInfo) &&
        opus(&((AudioFormatInfo *)in)->mASBD)) {
        const AudioFormatInfo *i = in;
        AudioFormatListItem *l = out;
        if (!l || *size < sizeof *l) return kAudioFormatBadPropertySizeError;
        l->mASBD = described(i->mMagicCookie, i->mMagicCookie ? i->mMagicCookieSize : 0, i->mASBD.mChannelsPerFrame);
        UInt32 c = l->mASBD.mChannelsPerFrame;
        l->mChannelLayoutTag = c == 1   ? kAudioChannelLayoutTag_Mono
                               : c == 2 ? kAudioChannelLayoutTag_Stereo
                                        : kAudioChannelLayoutTag_DiscreteInOrder | c;
        *size = sizeof *l;
        return 0;
    }
    if (p == kAudioFormatProperty_FirstPlayableFormatFromList && in && n >= sizeof(AudioFormatListItem) &&
        opus(&((AudioFormatListItem *)in)->mASBD)) {
        *(UInt32 *)out = 0;
        *size = 4;
        return 0;
    }
    return AudioFormatGetProperty(p, n, in, size, out);
}
