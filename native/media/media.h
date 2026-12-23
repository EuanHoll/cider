// The calls between the Mac side's media libraries (media/ciderdec.c in FFmpeg, media/pulse.c) and Windows:
// media_call (src/media.cpp, Media Foundation's decoders) and sound_call (src/sound.cpp, WASAPI). Both: call(what, argument).
#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

enum { MEDIA_H264 = 1, MEDIA_HEVC, MEDIA_AAC };
enum {
    MEDIA_HAS = 1,          // codec -> 1 when this Windows has a decoder for it
    MEDIA_OPEN,             // struct media_open -> a decoder or 0
    MEDIA_SEND,             // struct media_data -> 0: taken, 1: full, take frames first, -1: broken data
    MEDIA_RECEIVE,          // struct media_frame -> 1: a frame, valid until the next call; 0: needs more data; 2: the end; -1: error
    MEDIA_FLUSH,            // decoder
    MEDIA_CLOSE,            // decoder
    MEDIA_PICTURE,          // struct media_picture -> 1: read; for HEIC, asked by compat/pictures.m
    MEDIA_FILM_SEND,        // struct film_send -> 1; 0: this Windows cannot (film.h: protected films)
    MEDIA_FILM_RECEIVE,     // struct film_receive -> 1: a message, 0: none in that time
    MEDIA_FILM_ASK          // struct film_ask -> 1: yes, 0: no, -1: no answer
};
struct media_open { int32_t codec, width, height, rate, channels, setup_size; const void *setup; };        // setup: AAC's AudioSpecificConfig
struct media_data { uint64_t decoder; const void *data; int32_t size; int64_t time; };                      // no data: the stream ends. time: in any unit, comes back with the frame
struct media_frame {
    uint64_t decoder; int64_t time;
    int32_t width, height, stride;                  // video, NV12: the visible part
    int32_t matrix, full;                           // 1: BT.709, 6: BT.601, 9: BT.2020 (H.273); full: 0..255 instead of 16..235
    int32_t rate, channels, samples;                // sound, 32-bit float, channels in turn
    const uint8_t *data[2];
};

struct media_picture { const void *data; uint64_t size; uint32_t *pixels; int32_t width, height; };        // pixels: width * height of B, G, R, A times alpha; none: only the measures are asked

enum { SOUND_U8 = 0, SOUND_S16 = 3, SOUND_FLOAT = 5, SOUND_S32 = 7, SOUND_S24 = 9 };                          // PulseAudio's numbers
enum {
    SOUND_OPEN = 1,         // struct sound_open -> a stream or 0; it waits until it is told to go on
    SOUND_WRITE,            // struct sound_data -> bytes taken
    SOUND_ROOM,             // stream -> bytes that can be written now; the stream's fd is quiet until there is new room
    SOUND_LATENCY,          // stream -> microseconds until a byte written now is heard
    SOUND_PLAY,             // stream
    SOUND_PAUSE,            // stream
    SOUND_FLUSH,            // stream: forget what is queued
    SOUND_CLOSE             // stream; its fd stays the caller's to close
};
struct sound_open { int32_t format, rate, channels, size, step, fd; };      // size: of the queue in bytes, step: least room worth telling; fd: comes back, readable when there is room
struct sound_data { uint64_t stream; const void *data; uint64_t size; };
#ifdef __cplusplus
}
#endif
