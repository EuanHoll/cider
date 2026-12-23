// Protected films: the messages between the Mac side (media/film.m, in WebKit's GPU process) and ciderfilm.exe (playready/film.cpp), where Windows'
// PlayReady and Windows' player are. media_call (src/film.cpp) passes them on: MEDIA_FILM_SEND, MEDIA_FILM_RECEIVE. Nothing here is ever a key or a picture.
#pragma once
#include <stdint.h>

struct film_message { uint32_t kind, id, track, size; int64_t time, duration; double number; };              // `size` bytes follow. Times: 100 ns
struct film_send { const struct film_message *message; const void *data; };
struct film_receive { struct film_message message; void *data; uint32_t room; int32_t wait; };                // wait: milliseconds
struct film_ask { const void *data; uint32_t size; int32_t wait; uint32_t soon; };                             // soon: a film is likely to follow

enum {                          // to ciderfilm; id: a number that the sender chooses
    FILM_ASK = 1,               // "system\ncontent type", UTF-8; track: 1 if a film is likely to follow -> FILM_ANSWER. Sent by MEDIA_FILM_ASK, which waits for the answer
    FILM_KEYS,                  // id: a key session; track: the page's MediaKeys that it belongs to; number: 2000 or 3000; time: 1 if data is a list of key IDs; data: the site's number in 40 hex digits, then "pssh" boxes
    FILM_LICENCE,               // id: a key session; data: the server's answer
    FILM_KEYS_END,              // id: a key session
    FILM_TRACK,                 // id: a film; track: 0 picture, 1 sound; data: struct film_track and its setup
    FILM_SAMPLE,                // id, track, time, duration; data: struct film_sample, its parts, the bytes
    FILM_FLUSH,                 // id, track: forget what has not been shown
    FILM_CLOCK,                 // id; track: a number that FILM_TIME brings back; time, number: from there at this speed, 0: stop
    FILM_SOUND,                 // id; number: loudness from 0 to 1
    FILM_CLOSE,                 // id: a film

    FILM_ANSWER = 64,           // from ciderfilm: id, number: 1 or 0
    FILM_REQUEST,               // id: a key session; track: 0 first request, 1 renewal, 2 release, 3 individualization; data: the message for the licence server
    FILM_STATUS,                // id: a key session; track: grows each time a film has to wait at a piece whose key is here but cannot be used; data: 17 bytes for each key: its ID and enum film_status
    FILM_TAKEN,                 // id: a key session; number: the licence was accepted (0) or an HRESULT
    FILM_SHOWN,                 // id: a film whose first picture is ready; track: width | height << 16; time: ciderfilm's process number; number: grows with each new surface
    FILM_TIME,                  // id: a film; time: where it is; number: its speed now, 0: it stands still; duration: how long ago that was; track: of the last FILM_CLOCK, and none is said before that has been done
    FILM_JUMPED,                // id: a film that is ready to go on after a jump
    FILM_FAILED,                // id: a film or key session; number: HRESULT; data: where
    FILM_COUNT,                 // id: a film; time: pictures shown; duration: pictures dropped
};
enum film_status { FILM_USABLE, FILM_EXPIRED, FILM_DOWNSCALED, FILM_NOT_ALLOWED, FILM_PENDING, FILM_ERROR, FILM_RELEASED, FILM_RESTRICTED };         // as in Windows' MF_MEDIAKEY_STATUS
struct film_track { uint32_t codec, width, height, rate, channels, setup, encrypted; };                       // codec: 'avc1', 'hvc1', 'mp4a'; setup: size of the avcC, hvcC or AudioSpecificConfig that follows

// A protected sample as it goes through WebKit: this head, the parts, then the bytes of the file, still encrypted.
enum { FILM_MARK = 0x4d4c4946, FILM_KEY = 1, FILM_ENCRYPTED = 2, FILM_CBCS = 4, FILM_GUARDED = 8 };                              // flags; GUARDED: others of its track are encrypted, if not this one
struct film_sample { uint32_t mark, flags, crypt, skip, iv_size, parts; uint8_t kid[16], iv[16]; };            // parts: how many struct film_part follow
struct film_part { uint32_t clear, encrypted; };

// How Safari's own process learns which film belongs to a layer: the first four pixels of the layer's picture. A real picture never has them, because all of its pixels are opaque.
enum { FILM_PIXEL_0 = 0x00c1de0f, FILM_PIXEL_1 = 0x0046494c };                                                 // then ciderfilm's process number, then the film's id << 8 | the surface's number
// "\\.\pipe\cider-film-<process number>": film id (4 bytes), asker's process number (4) -> a handle for the asker (8), width, height (4 each)
