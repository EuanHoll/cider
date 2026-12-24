# Pictures, video and sound in web pages

How WebKit's media needs are met on Darling, what was built here, and what is left. Tests: `tests/media` and `native/tests/media` (see the end). Video calls: [calls.md](calls.md).

## What works

| | Works | Does not |
|---|---|---|
| Pictures | JPEG (progressive, turned by EXIF), PNG, APNG, GIF, WebP, AVIF, SVG, ICO, BMP, TIFF; see-through and moving ones | HEIC and JPEG XL: Safari does not ask for them. HDR and most colour profiles |
| `<video>`, `<audio>` | MP4 with H.264, HEVC or AV1; WebM with VP9 and Opus; MP3, M4A, AAC, WAV | Ogg, FLAC, VP8 with Vorbis: `canPlayType` says no |
| HLS (`.m3u8` in `<video>`) | recorded and live; MPEG-TS, MP4 pieces, bare AAC; sound in a list of its own; AES-128; quality chosen by the speed of the line | subtitles, low-latency parts, SAMPLE-AES, films with pictures only for fast winding |
| MediaSource | MP4 with H.264, HEVC or AV1; WebM with VP9 and Opus | the rest: `isTypeSupported` says no |
| Sound | films and Web Audio: WASAPI | Web Audio: small gaps when the computer is very busy |
| CSS | filters, shadows, repeated backgrounds, blending, 3D, everything that scrolls or moves in a layer of its own | see the limits |
| Drawing | canvas, WebGL 1 and 2: shadows, uniform blocks, instances, drawing into pictures. about 25 of three.js' examples were looked at and all draw; five measured by their own counters ran at 60 to 72 pictures a second, heavier ones were seen at 19 to 30 | WebGPU: it is switched off, so pages take WebGL 2 instead. Smooth edges in WebGL. Values that are the same in a whole shape (`flat`) come from another corner in indexed fans and loops |
| Site icons | sidebar and tabs | |

### Protected films (Netflix and the like)

The native version plays films with PlayReady, the protection that is built into Windows, through Windows' public interfaces, in the way Firefox and Chromium do.
Apple's own FairPlay is a part of macOS and does not exist here. Tried with Microsoft's public test film in two common players (dash.js and shaka), and with Netflix.
A service can refuse a program that it has not approved, and a service that sees "Safari" may ask for FairPlay only. What Cider does then is below, under Netflix.

**Netflix plays when it takes Safari for Edge on Windows, and not otherwise.** Cider sees to that itself, or the user does with "Microsoft Edge — Windows" (not macOS or Android) in Safari's own menu Develop > User Agent. Its script chooses the protection by the browser's name.
For Safari it asks for Apple's FairPlay alone (`com.apple.fps.3_0`), gets `NotSupportedError`, which is the truth, and the page shows error UI3001 (its own error is 7701).
For Edge on Windows it asks for PlayReady. When a site's protected film is refused to Safari, Cider shows that site Edge on Windows and begins the page again, once; if that has no film either, the site sees Safari again (`compat/filmtry.js`, `native/tests/filmtry.py`). A page that only asks what there is, or in which something is typed, is left alone. Cider changes the name in no other case. It keeps the user's own choice, which goes before its own, for the site it was made on (`compat/useragent.m`, `native/tests/agent.py`): in every tab and after a new start, until "Default" is chosen there. Other sites see Safari. A choice in a private window holds for that tab only. (No Develop menu: Settings > Advanced, the box for web developers.)

Tried in December 2026 on one computer (Windows 11 build 26300, RTX 5080, 2560x1440 screen without HDCP 2.2), signed in, with one test-pattern title and `SOW_FILMLOG=1`:

| | |
|---|---|
| protection | `com.microsoft.playready.recommendation.2000`, the software level. Netflix also asks about the hardware level (SL3000); Windows says yes for SDR and no for HDR, but the player did not open it |
| film | HEVC Main 10 at 59.94 pictures a second, HE-AAC stereo sound without a lock |
| quality | 1920x1080 in the last runs, up to 3840x2160 in one. The licence has a key that asks for HDCP 2.2, which this screen's connection has not; pieces with that key are not shown |
| one minute | 60.4 s of film in 60.4 s, 3618 pictures, none dropped, no hole in the sound. With the processor at 100 % from other work: 2 to 5 % of the pictures dropped, sound still whole |
| pause and play, jumps | 0.07 to 0.2 s; 0.25 to 1.7 s |
| full screen and back | no picture lost |
| the next episode | plays 4.4 to 5.6 s after the click |
| the start | about 5 s; 10 to 12 s on a very busy computer. Netflix gives up after about 10 s of its own count (D7353), and trying again then works |

The start takes this long because Windows' protected process (`mfpmp.exe`) checks itself, about 4.5 s of processor time, whenever no protected film has played for some 80 s. `ciderfilm.exe`
sets that going with an empty film as soon as a page asks about PlayReady, and keeps it fresh for ten minutes after the last film or licence.

What had to be mended for it was general: RSA keys and stored keys in WebCrypto, tracks with an open beginning, each key's own status, `waitingforkey`, `getStatusForPolicy`, and pieces whose key
this screen may not show: they wait until the page brings others, where they ended the film before.
Subtitles were not seen, because that title has none; Netflix draws them as text of the page, and the page's text stays in front of the film. HDR, Dolby sound, other titles and other services were not tried.

| A page asks for | Answer |
|---|---|
| `com.microsoft.playready`, `.recommendation` | yes, if Windows says that it can play the kind of film; PlayReady in software (SL2000) |
| `.recommendation.3000`, `.hardware` | asks Windows for the hardware level (SL3000). Not tried in Safari with a film |
| `MSMediaKeys` (Edge's own question) | only where the user has chosen Edge as the user agent; Windows answers |
| `MediaKeys.getStatusForPolicy` | Windows says whether the screen has HDCP, or HDCP 2.2; 2.3 is never claimed |
| `com.apple.fps`, `.1_0`, `.2_0`, `.3_0` | `NotSupportedError` at once, so a page can go on to the next system |
| `com.widevine.alpha` | `NotSupportedError` at once. Widevine is Google's, and Cider takes it from nobody |
| `org.w3.clearkey` | yes; WebKit has it built in. It is meant for tests and protects nothing. Whether a film with it plays was not tried |
| an HLS stream with FairPlay (`SAMPLE-AES`, `skd://`) | the film ends with `video.error.code` 4 |

The film stays locked all the way: `media/streamparser.m` and WebKit pass on the encrypted pieces, and only `ciderfilm.exe`, a small Windows program beside `cider.exe`, gives
them to Windows' player. No key and no picture comes back, only the time and a surface that Windows itself puts into the window at the film's place
(`native/src/film.cpp`). A page that draws such a film gets black (tested). At the software level Windows does not hide the film from screenshots, so tests put plain green in its place (`CIDER_FILM_TEST`).

| File | |
|---|---|
| `compat/playready.js`, `protectedfilms.m` | offers PlayReady's names to pages through WebKit's own interface for protected films; finds the film's place among the page's layers |
| `media/keys.m` | the licence request and the licence, between WebKit and Windows |
| `media/protected.m` | passes the pieces on; the clock follows Windows' player |
| `native/playready/` | `ciderfilm.exe`, with what was measured in its [README](../native/playready/README.md) |

Limits: only sessions that last as long as the page (no films to keep), only MediaSource (no protected MP4 file as such, no HLS), no picture in picture.
Microsoft's test film took 5 to 24 seconds from the page's opening to its first picture on a busy computer.

## How it is built

| File | |
|---|---|
| `codecs/`, `scripts/build-codecs.sh` | libwebp, dav1d and libavif at fixed versions with checksums, plus our own GIF, APNG and ICO reader, in one library |
| `compat/pictures.m`, `icons.m` | give those to ImageIO; write `.ico`, the form in which Safari keeps site icons |
| `media/films.m`, `filmitem.m`, `filmplayer.m`, `file.m`, `mp4.m` | the player for MP4 and sound files. WebKit's own session loads the data, so cookies, blobs and TLS checks stay WebKit's |
| `media/decoding.m` | the call with which WebKit decodes H.264 and HEVC itself, when a page counts or draws a film's pictures |
| `media/hls.m`, `hlsplaylists.m`, `hlssegments.m` | HLS: reads the lists, takes MPEG-TS, MP4 and AAC pieces apart, keeps up with a live list, picks the quality |
| `media/streamparser.m` | MP4 pieces for MediaSource |
| `media/renderers.m`, `frames.m`, `videorenderer.m`, `soundrenderer.m` | decode, keep frames, show each at its time; sound along the same clock. Its queues must give back a picture's memory after each picture, not after a whole batch: that held up the next ones, and most of a film with 60 a second was lost when the page was busy too |
| `media/coremedia.m`, `formats.m`, `timebases.m`, `bufferqueues.m`, `opus.m`, `pixels.m` | the parts of CoreMedia, the Opus decoder and the pixel formats that Darling lacks |
| `media/sound.m`, `routing.m` | Web Audio, enough sound kept ready, media keys (there are none) |
| `compat/filters.m`, `tiles.m`, `webgl.m`, `softlink.m`, `videolayers.m` | drawing |
| `compat/filmlayers.m` | a film's picture goes from the GPU process to the window as it is, without OpenGL in between |
| `compat/growing.m` | `NSMutableData` grows in steps: a film taken apart into small pieces was copied over and over |
| `compat/frames.m`, `fullscreen.m` | when layers are drawn; a page's element in full screen, and WebKit's settings that differ here |

`media/*.m` become `libsafari_media.dylib`, loaded when a process first opens AVFoundation, CoreMedia or VideoToolbox. WebKit finds these functions
with `dlsym`, which `compat/softlink.m` answers.

`scripts/setup.sh` builds all of this. `build-codecs.sh` needs `nasm meson ninja-build cmake`; the test files need `ffmpeg webp libavif-bin`.

## The native version

| Need | Done by | Why |
|---|---|---|
| H.264, HEVC, AAC | Windows' Media Foundation (`native/src/media.cpp`), asked by three small decoders in our FFmpeg (`native/media/ciderdec.c`) | These three have patent pools. Windows has the decoders and the right to use them, so Cider ships none |
| AV1, VP8, VP9, MP3, FLAC, Vorbis, Opus, ALAC, WAV, and all file formats | FFmpeg 8.0.1 as Mac libraries (`build-ffmpeg.sh`), with dav1d 1.5.3 | Darling calls FFmpeg's functions already, so they had to be there anyway. Free formats need nothing from Windows |
| Sound out | WASAPI, shared mode (`native/src/sound.cpp`), behind a small `libpulse.dylib` (`native/media/pulse.c`) | Darling's CoreAudio speaks PulseAudio's interface; only the functions it uses are there |
| Metal for WebGL | Vulkan of the graphics driver (`vulkan-1.dll`), shaders read by `cider-llvm.dll` (`build-llvm.cmd`) | Darling's Metal is written for Vulkan and LLVM |

**Media Foundation or FFmpeg alone?** FFmpeg could decode everything, and its H.264, HEVC and AAC decoders are LGPL too. Copyright is not the problem,
patents are: whoever gives out a decoder for them may owe a fee. Media Foundation alone does not do either: it lacks the interface that Darling wants,
Opus and VP9 depend on extensions from Microsoft's shop, and it does not read WebM pieces. So each does what it is good at. HEVC needs Windows'
"HEVC Video Extensions", which many computers have from their maker; without them `canPlayType` and `isTypeSupported` say no and sites send H.264. Editions of
Windows called N have no Media Foundation until the Media Feature Pack is added.

### Files for a setup program, and their licences

| In the root | From | Licence |
|---|---|---|
| `usr/lib/native/libavutil`, `libswresample`, `libswscale`, `libavcodec`, `libavformat` (`.dylib`) | FFmpeg 8.0.1 + `native/media/ciderdec.c`, `build-ffmpeg.sh` | LGPL 2.1 or later: give the source, our changes and the script along; they are separate files, so a user can put in others |
| inside `libavcodec` and `usr/local/lib/libsow_codecs.dylib` | dav1d 1.5.3; libwebp 1.6.0, libavif 1.3.0 with libyuv | BSD: keep the notices |
| `usr/lib/native/libpulse.dylib` | `native/media/pulse.c`; PulseAudio's header files for types only | GPLv3, this project |
| `usr/local/lib/libsafari_media.dylib`, `libsafari_compat.dylib` | `media/`, `compat/` | GPLv3, this project |
| `native/build/cider-llvm.dll`, beside `cider.exe` | LLVM 21.1.8 | Apache 2.0 with LLVM exceptions |

Nothing of Windows' own (Media Foundation, WASAPI, `vulkan-1.dll`) is copied. `usr/local/lib/libprobe.dylib`, `media-log`, `steps-log` and `profile` are for tests and do not belong in a package.

### How films run, measured

Safari behind the other windows, on one computer (Windows 11, RTX 5080) whose graphics card a training job kept about 95 % busy all the time. `stream.py` measured:

| | Time | Film against the clock | Pictures dropped | Pictures a second in the window | Holes in the sound |
|---|---|---|---|---|---|
| YouTube, 480p30 AV1 (its own choice) | 240 s | 240.4 s in 240.4 s | 0 of 7213 | 30 of 30; full screen 30 | 0 |
| YouTube, 720p60 | 90 s | 90.4 s in 90.4 s | 0 of 5425 | 50 of 60; full screen 37 | 0 (2, together 230 ms, just after the start, before the measured time) |
| The same, an earlier build | 240 s | 240.4 s in 240.4 s | 551 of 14427, 526 of them in the first 30 s | 52 of 60; full screen 38 | 1, of 35 ms |
| Twitch, 720p60, then 480p30 (its own choice) | 600 s | in step, at Twitch's own speed of 1.03 | 337 of 29087, 293 of them in one stop of 2 s | 31 of 30 | 0 |
| Twitch, 720p60 | 240 s | in step | 15 of 14301 | 45 of 60 | 0 |
| Twitch, 720p60 | 120 s | in step | 215 of 7409 | 43 of 60 | 0 |
| Twitch, 720p60, then 480p30 | 180 s | 180.3 s in 180.4 s | 219 of 6070, most in one stop of 2.5 s | 30 of 30 | 0, but silent during the stop |
| Twitch, 720p60, the last build | 72 s | in step | 5 of 4476 | 58 of 60 | 0 |
| Twitch, 1080p60, large window, December 2026, two starts, each 35 s | 70 s | in step | 9 of about 4500, all in the first 5 s | 72 to 97 | not counted |
| Wikipedia's player, 1080p60 VP9 with sound in 5.1 | 22 s | in step | 11 of 1505 | 34 to 42 of 60 (the same film from a file) | not counted |
| HLS live in `<video>`, 720p25 | 240 s | 240.5 s in 240.5 s | 1 of 5996 | not measured (a still test picture) | 0 |
| The same through hls.js (MediaSource) | 240 s | 240.4 s in 240.4 s | 0 of 6007 | 25 of 25 | 0 |
| HLS recorded, 720p60 MPEG-TS | 42 s | in step | 8 of 2277 | 46 to 55 of 60 | 0 |
| HLS recorded, 1080p60 MPEG-TS | 60 s | 60.3 s in 60.3 s | 48 of 3350 | 26 of 60 | 0 |
| HLS recorded, 1080p60 H.264 in MP4, sound apart | 60 s | 60.3 s in 60.3 s | 178 of 3341 | 53 of 60 | 0 |
| HLS recorded, 1080p60 HEVC in MP4, sound apart | 60 s | 60.5 s in 60.5 s | 93 of 3715 | 56 of 60 | 0 |

- Jumps play again after 0.3 to 1.5 s, inside or outside what is loaded. In a protected film a second jump during the first one used to hang; `stream.py` now tries that
  (`CIDER_JUMPS_ONLY=1` for only that part).
- Memory over those minutes: the GPU process stays level (YouTube 489 MB, live HLS 468 MB, Twitch 490 MB over 10 minutes). YouTube's page grows by about 13 MB a minute
  while its store of film grows; Twitch's page takes 1.6 to 1.9 GB and was level in the last 3 of 10 minutes.
- WebKit keeps finished downloads in memory, up to 64 MB, as on a Mac. In a page that loads many small pieces with XMLHttpRequest its handles grow until
  then, to about 4800, and no further (checked with 83 MB).
- "Dropped" is what `getVideoPlaybackQuality` says. How many pictures the window shows depends on the graphics card, see the limits.

### For tests

`CIDER_SOUND=silent` plays silence to Windows' output, `CIDER_SOUND_FILE=<file.wav>` writes the sound to a file instead, `CIDER_SOUND_STATS=<start of a path>` counts
seconds, loudness and holes (moments at which Windows wanted sound and got none) in a `.json` for each stream. The tests always use one of them, so they are silent.

## Known limits

- YouTube, about a second after the start. It replaces its sound then: WebKit empties the sound renderer and stops the clock until the page has sent the new sound, and the page
  is busy with its scripts. That was a pause of 0.2 to 0.8 s in about half of all starts. Now the old sound and the picture go on until the new sound is there (`flush` in `media/soundrenderer.m`, `forNewSound`
  in `media/renderers.m`; without new sound the clock stops after 1.5 s; a pause that the page asks for is one at once). YouTube also moves its player in the page, and now and then
  WebKit throws the film's layer away for that, until YouTube's scripts have finished. WebKit hands over only about 0.17 s of pictures ahead, so there is nothing to go on with: the last
  picture stays there (`compat/filmstill.m`) and the sound goes on, where there was a hole in the page. In 28 starts on a busy PC: 25 without a pause, 2 with a still picture of 1.5 to 1.9 s, 1 was another film.
- `backdrop-filter` does nothing. A filter on a box in a layer of its own (`will-change`, a running animation) is not drawn.
- `background-repeat: space` is wrong, and a `box-shadow` on a box without a background is missing.
- `videoWidth` is 0 for a moment after `loadedmetadata`. `getVideoPlaybackQuality` counts nothing for WebM.
- Twitch: its store of film is short (6 to 30 s), and in two of five runs it ran empty once, for 2 to 2.5 s. Why is not known: the line, Twitch's own server or
  Safari's reading of it.
- WebKit itself refuses Opus with more than two channels before macOS 27 when it decodes sound in the page's process, and with the sound the whole film.
  `compat/fullscreen.m` switches that way off, so our renderer decodes it. Surround sound is mixed down to two channels.
- A Wikipedia film started by a script, not by its button, once stood still for up to 11 s with the sound going on, while other copies of Safari were busy. Not seen again.
- HLS with H.264 and HEVC side by side: H.264 is taken. That HEVC is refused properly without Windows' HEVC extension was not tried on such a computer.
- A film with `loop` pauses for about a second at the end of each round. A jump in H.264 decodes from the last whole picture, which takes up to 2 s
  for streams that have one every 10 s.
- The window: Safari reads its finished picture back from the graphics card (`swap` in `native/src/gl.cpp`), and with a card that is busy with other
  work this limits the pictures a second that reach the screen more than decoding does.
- An icon that Safari noted before it could write `.ico` stays a letter. Delete the `Favicon Cache` folder in Safari's Library folder to load it again.

## What WebKit asks for, and what Darling gives

| WebKit part | Used for | Needs from macOS | In Darling |
|---|---|---|---|
| ImageIO | every picture | WebP, AVIF, GIF, APNG, ICO | JPEG, PNG, TIFF, BMP, first frame of GIF |
| `MediaPlayerPrivateAVFoundationObjC` | `<video src>` with MP4, MP3, M4A, WAV | `AVURLAsset`, `AVPlayer`, `AVPlayerLayer` | a real player on the host's FFmpeg, but for local files only |
| `MediaPlayerPrivateWebM` | `<video src>` with WebM | CoreMedia, sample buffer renderers | WebKit parses WebM itself; half of CoreMedia is missing |
| `MediaPlayerPrivateMediaSourceAVFObjC` | MediaSource (YouTube and most big sites) | `AVStreamDataParser` for MP4, sample buffer renderers | parser is empty, renderers ignore time |
| VideoToolbox | H.264, HEVC, VP9 frames | decompression sessions | real, through the host's FFmpeg |
| `CAContext` / `CALayerHost` | picture from the GPU process into the window | layers across processes | real, through IOSurfaces |

So decoding and showing exist. What lacks is the middle: loading over HTTP, CoreMedia's containers, the MP4 fragment parser and the clocks.

## Tests

`tests/media/make.sh` makes the files, `serve.py <folder>` serves them on port 8099 and prints what the pages report.

| Page | Shows |
|---|---|
| `pictures.html`, `moving.html`, `icons.html` | every picture format, moving ones, the site icon |
| `src.html`, `mse.html`, `video.html`, `tube.html` | films from a file, films in pieces, one film, YouTube's embedded player |
| `sound.html`, `webaudio.html` | click: MP3, MP4 and WebM hum at 440 Hz, Web Audio at 880 Hz |
| `styles.html`, `layers.html`, `effects.html`, `filters.html` | CSS |
| `canvas.html`, `webgl.html`, `instances.html`, `flat.html` | drawing; the last two: many copies of a thing, values that are the same in a whole shape |

`fuzz.sh` and `fuzz_mp4.sh` feed damaged pictures and films to the readers.

`native/tests/media/stream.py` (native version; needs `native/scripts/build-media-tests.sh`) starts Safari behind the other windows, silent, and measures:

    python native/tests/media/stream.py --minutes 4 --quality hd720 youtube
    python native/tests/media/stream.py --minutes 4 hls:live          # also recorded, fmp4 (sound apart), hevc, ts, or an address
    python native/tests/media/stream.py faults                        # a server that refuses or does not answer now and then
    python native/tests/media/stream.py --minutes 4 hlsjs:live        # the same stream through MediaSource
    python native/tests/media/stream.py --minutes 4 twitch            # the most watched channel; twitch:name for one of your choice
    python native/tests/media/stream.py begin                         # YouTube's first seconds: what the page did, and when nothing new was on the screen; begin:URL for another page
    python native/tests/media/stream.py moved                         # a page that moves a playing film and is then busy; films that are closed
    python native/tests/media/stream.py drm                           # what pages are told about protected films
    python native/tests/media/stream.py playready playready:shaka playready:opensound     # Microsoft's test film; with CIDER_FILM_TEST=1 plain green stands for the film, to check its place

It prints film time against the clock, pictures dropped, pictures that reached the page and the screen, holes in the sound, and memory and handles of each process every 10 seconds;
then it pauses, jumps, goes to full screen and changes the quality. `--shots folder` keeps pictures of the window.
