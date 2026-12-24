# Calls between browsers (WebRTC)

Video calls, data channels, the camera, the microphone and showing a screen or a window. Native version only. Test: `native/tests/webrtc.py`.

**Never tried with a real camera, microphone or screen.** All tests use stand-ins (below). The code for real devices is written and builds,
but its first use on a real one is yours. Only the capture of a window was tried with Windows' own functions, on a window of the test's.

## What works

| | Works | Does not, or was not tried |
|---|---|---|
| Connections | two ends in one page, two pages, two calls at once in a page; IPv4 and IPv6; STUN; TURN over UDP and TCP; addresses of this computer are hidden behind `.local` names (mDNS) until the page may use a camera, as on a Mac | TURN over TLS (`turns:`) goes through Darling's TLS with its checks on; no server to try it. A change of network during a call |
| Picture out and in | H.264 (Windows' encoder and decoder), VP8, VP9, AV1 (inside WebKit), HEVC where Windows can do both: a camera of 1280x720 arrives with 28 pictures a second | a Windows without Media Foundation ("N") has no H.264, but it is still offered |
| Sound | Opus both ways; what the far side says plays through WASAPI | |
| Camera, microphone | Safari's own question, Windows' names, choosing one, pulling one out, one page at a time as on a Mac (the other one is silent until its sign in the address bar is clicked) | cameras that only exist as DirectShow filters (older virtual cameras) are not in the list |
| Showing a screen or window | Safari's question, then Windows' own list to pick from; Windows draws its yellow frame around what is shown | sound of the computer (`audio: true` gives a picture only, as in Safari on a Mac) |
| Data channels | text and data, 8 MB between two pages | about 1 to 2.5 MB a second when both ends are on this computer, 0.4 beside a video. Every packet passes from the page's process to the network process one by one |

## Who may look and listen

- A page gets a camera or microphone only after Safari's question was answered with Allow; a frame of another site also needs the page's leave
  (`allow="camera"`). Windows' own switches (Settings, Privacy) come on top: when they forbid it, the page hears `NotAllowedError`.
- What a page may see of the screen is picked by the user in Windows' own list (`GraphicsCapturePicker`). Cider never lists windows or screens to a page, and has no way to
  capture one that was not picked there.
- While something is in use, the address bar shows Safari's red sign. Windows shows its own sign for the microphone and the camera.
- The device is closed when the page stops it, goes away, is closed, or its process dies.
- With `CIDER_BACKGROUND` (every test) no real device, screen or list can be reached at all, whatever else is set.

Windows' firewall may ask about `cider.exe` at the first call. Calls work without its leave in most networks, because this side speaks first; with it, two computers
in one network find each other directly.

## How it is built

| File | |
|---|---|
| `compat/network.m`, `mdns.m` | the UDP part of Apple's Network framework, on BSD sockets, and the `.local` names. TCP and TLS are Darling's |
| `compat/encoding.m`, `native/src/encode.cpp` | VideoToolbox' encoder on Media Foundation's: first the graphics card's, else Windows' own on the processor |
| `media/camera.m`, `native/src/capture.cpp` | AVFoundation's capture session on Media Foundation (camera) |
| `media/microphone.m`, `compat/devices.m` | CoreAudio's input unit on WASAPI (microphone), in Windows' mode for calls, which takes the echo away where the driver can |
| `media/screen.m`, `native/src/screen.cpp` | ScreenCaptureKit's list and stream on Windows.Graphics.Capture |
| `media/pictures.h`, `pixels.m`, `opus.m` | pictures in shared memory, changes of size and format, Opus |
| `compat/fullscreen.m` | takes HEVC out of the offer when this Windows cannot make and read it. It is found out a few seconds after a start, for the next one |

All of it was written for this project from Apple's public header files, WebKit's source and Microsoft's documentation; no code was taken over. H.264 and HEVC stay Windows' own
(see [media.md](media.md) for why). VP8, VP9, AV1 and the protocols are in Safari's own WebKit.

## Tests

`python native/tests/webrtc.py [part...]` needs no network and no devices. The stand-ins are lines in the file that `CIDER_CAPTURE` names, and work only together with `CIDER_BACKGROUND`:

    camera;cam-1;Bars Camera;200          kind;id;name;colour: bars in that hue, with a moving block
    microphone;mic-1;Tone Microphone;440  a tone of that pitch
    screen;1;Some Screen;200              what is "picked" in Windows' list; none: the list is closed without a choice
    window;2;Some Window;64
    forbidden;camera                      Windows' settings forbid it

Taking a line out pulls the device out. `<file>.log` says what was opened and closed. `relay` uses a small TURN server of its own (`native/tests/media/turn.py`). `window` builds and runs
`screentest.exe`: it captures a window of its own, of which one pixel is on the screen.

With `/usr/local/lib/media-log` in the root each process writes what it does with media to `/private/tmp/media-<pid>.log`. A process that crashes says so in `/private/var/log/cider.log`: WebKit
starts another GPU process without a word, and what one sees is only a camera that stopped.
