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
    MEDIA_FILM_ASK,         // struct film_ask -> 1: yes, 0: no, -1: no answer
    MEDIA_ENCODES,          // codec -> 1 when this Windows can make it (src/encode.cpp)
    MEDIA_ENCODE_OPEN,      // struct media_encode_open -> an encoder or 0
    MEDIA_ENCODE,           // struct media_encode -> 1: a packet, valid until the next call; 0: nothing yet; -1: error
    MEDIA_ENCODE_CLOSE,     // encoder
    MEDIA_NV12_FROM,        // struct media_change -> 1: done
    CAPTURE_LIST,           // struct capture_list -> how many there are (src/capture.cpp: cameras and microphones)
    CAPTURE_SIZES,          // struct capture_sizes -> how many a camera has
    CAPTURE_OPEN,           // struct capture_open -> a stream or 0; from now on the device is in use, and Windows shows that
    CAPTURE_READ,           // struct capture_read -> 1: a picture or sound, valid until the next call; 0: none in that time; -1: the device is gone
    CAPTURE_CLOSE,          // stream; the device is free when this returns
    CAPTURE_CHANGES,        // the number seen last -> another one as soon as a device came, went or became the usual one; the same after a while
    CAPTURE_ALLOWED,        // kind -> 0: the user has forbidden it to programs in Windows' privacy settings
    CAPTURE_PICK,           // struct capture_pick -> 1: the user has picked a window or a screen in Windows' own list; waits for that
    CAPTURE_UNPICK          // takes the list away again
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

enum { MEDIA_NV12 = 0, MEDIA_NV12_FULL, MEDIA_BGRA };
struct media_encode_open { int32_t codec, width, height, bitrate, fps, profile, layers, matrix, transfer; };          // profile: 0 baseline, 1 main, 2 high; layers: 2: every other picture is one nothing refers to; matrix, transfer: H.273's numbers
struct media_encode {
    uint64_t encoder; int64_t time;                 // microseconds; comes back with the packet
    const uint8_t *from[2]; int32_t stride[2], width, height, format;     // the picture, of any size; none: only what is ready is asked
    int32_t bitrate, key;                           // key: wanted, and whether it is one
    const uint8_t *data; int64_t size;              // Annex B; a key picture has its parameter sets before it
};

struct media_change { const uint8_t *from[2]; int32_t stride[2], width, height, format; uint8_t *to[2]; int32_t steps[2], w, h, full, matrix; };     // any of the three formats to NV12 of any size

enum { CAPTURE_CAMERA = 1, CAPTURE_MICROPHONE, CAPTURE_SPEAKER, CAPTURE_WINDOW, CAPTURE_SCREEN };
struct capture_device { int32_t kind, usual; char id[512], name[256]; };                                    // UTF-8; usual: Windows' default one, and first
struct capture_list { int32_t kind, room; struct capture_device *devices; };
struct capture_size { int32_t width, height; double fastest; };
struct capture_sizes { const char *id; int32_t room; struct capture_size *sizes; };
struct capture_open { int32_t kind; const char *id; int32_t width, height, rate, call; double fps; };       // rate: of sound, which is one channel of floats; call: Windows takes the far side's voice, noise and echo out
struct capture_pick { int32_t want, kind; uint32_t number; int32_t width, height; char name[256]; };           // want: kind the user has spoken of, or 0; kind: what it is; number: as text the id for CAPTURE_OPEN, which only the process that asked can use
struct capture_read { uint64_t stream; int32_t wait, width, height, stride, matrix, samples; const uint8_t *data[2]; };        // wait: milliseconds; pictures are NV12, 16..235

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
