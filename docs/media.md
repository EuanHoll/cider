# Pictures, video and sound in web pages

How WebKit's media needs are met on Darling, what was built here, and what is left. Tests: `tests/media` (see the end).

## What works

| | Works | Does not |
|---|---|---|
| Pictures | JPEG (progressive, turned by EXIF), PNG, APNG, GIF, WebP, AVIF, SVG, ICO, BMP, TIFF; see-through and moving ones | HEIC and JPEG XL: Safari does not ask for them. HDR and most colour profiles |
| `<video>`, `<audio>` | MP4 with H.264, HEVC or AV1; WebM with VP9 and Opus; MP3, M4A, AAC, WAV | HLS, Ogg, FLAC, VP8 with Vorbis: `canPlayType` says no |
| MediaSource | MP4 with H.264, HEVC or AV1; WebM with VP9 and Opus | the rest: `isTypeSupported` says no |
| Sound | films and Web Audio, through PulseAudio | needs a PulseAudio server, see below |
| CSS | filters, shadows, repeated backgrounds, blending, 3D, everything that scrolls or moves in a layer of its own | see the limits |
| Drawing | canvas, WebGL 1 and 2 | smooth edges in WebGL |
| Site icons | sidebar and tabs | |

DRM (FairPlay, Widevine, EME) is out of scope: protected films do not play.

## How it is built

| File | |
|---|---|
| `codecs/`, `scripts/build-codecs.sh` | libwebp, dav1d and libavif at fixed versions with checksums, plus our own GIF, APNG and ICO reader, in one library |
| `compat/pictures.m`, `icons.m` | give those to ImageIO; write `.ico`, the form in which Safari keeps site icons |
| `media/films.m`, `file.m`, `mp4.m` | the player for MP4 and sound files. WebKit's own session loads the data, so cookies, blobs and TLS checks stay WebKit's |
| `media/streamparser.m` | MP4 pieces for MediaSource |
| `media/renderers.m` | decode, keep frames, show each at its time; sound along the same clock |
| `media/coremedia.m`, `opus.m`, `pixels.m` | the parts of CoreMedia, the Opus decoder and the pixel formats that Darling lacks |
| `media/sound.m`, `routing.m` | Web Audio, enough sound kept ready, media keys (there are none) |
| `compat/playlists.m` | says no to HLS, so that sites use MediaSource |
| `compat/filters.m`, `tiles.m`, `webgl.m`, `softlink.m`, `videolayers.m` | drawing |

`media/*.m` become `libsafari_media.dylib`, loaded when a process first opens AVFoundation, CoreMedia or VideoToolbox. WebKit finds these functions
with `dlsym`, which `compat/softlink.m` answers. H.264, HEVC, VP9, AV1, AAC and MP3 are decoded by Linux' FFmpeg, which Darling calls. **The native
version has no Linux libraries, so it needs an FFmpeg for Windows there, and WASAPI in place of PulseAudio.**

`scripts/setup.sh` builds all of this. `build-codecs.sh` needs `nasm meson ninja-build cmake`; the test files need `ffmpeg webp libavif-bin`.

## Sound in WSL

Darling's CoreAudio is a client of PulseAudio. WSL's own server (WSLg) is off with `guiApplications=false` in `.wslconfig`; without a server films play
silently. Sound was tested with a server of our own whose output was recorded. Hearing it through WSLg was not tested.

## Known limits

- `backdrop-filter` does nothing. A filter on a box in a layer of its own (`will-change`, a running animation) is not drawn.
- `background-repeat: space` is wrong, and a `box-shadow` on a box without a background is missing.
- `videoWidth` is 0 for a moment after `loadedmetadata`. `getVideoPlaybackQuality` counts nothing for WebM.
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
| `canvas.html`, `webgl.html` | drawing |

`fuzz.sh` and `fuzz_mp4.sh` feed damaged pictures and films to the readers.
