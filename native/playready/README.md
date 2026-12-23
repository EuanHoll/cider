# Protected films with Windows' PlayReady

`native\build.cmd` makes `ciderfilm.exe`, which plays Safari's protected films; how it fits together is in [docs/media.md](../../docs/media.md). `build.cmd` here makes
`native/build/playready/playready.exe`, a test without Safari. Both play encrypted MP4 pieces with the PlayReady that is built into Windows, through Media
Foundation's public interfaces, in the order in which Firefox and Chromium call them.
The code is our own; theirs was read for the order of calls and for two values that Microsoft's header files lack (`CDM_ORIGIN`, `OBJECT_STREAM`).
No key and no decoded picture comes back to the program.

| File | |
|---|---|
| `protected.h`, `.cpp` | the key session, the source that hands over encrypted pieces, the player |
| `film.cpp` | `ciderfilm.exe`: messages from Safari's GPU process (`native/media/film.h`), one player for each film |
| `test.cpp` | reads MP4 files, asks a licence server, shows the film in a small silent window behind the others |

Film: Microsoft's public test film "Tears of Steel" (`test.playready.microsoft.com/media/profficialsite/tearsofsteel_4k.ism`), H.264 640x288 with AAC, the first
40 seconds, each stream's pieces put together in one file. Licences: Microsoft's public test server.

## In Safari, 2026-12-23 (one computer: Windows 11 build 26300, RTX 5080)

The computer was busy with other work during the last runs (graphics card about 98 %, processor about 60 %). `stream.py`, Microsoft's test film, SL2000:

| Test | Result |
|---|---|
| dash.js, two last runs | 10 of 10 each: 9.84 s of film in 10.07 s and 9.90 in 10.08; jumps play after 0.2 to 0.4 s |
| shaka, two last runs | 10 of 10 each: 9.94 s in 10.08 s and 9.93 in 10.10; jumps 0.2 to 1.2 s, once 5.0 s (cause not looked for) |
| locked pictures with another film's open sound | 10 of 10: 10.06 s in 10.15 s |
| the film's place, with plain green (`CIDER_FILM_TEST`), also in full screen and back | 12 of 12 |
| from opening the page to the first picture | 5 to 17 s, once 25 s |

Two faults that only the pictures' count showed, while the clock ran on: a jump to where the player is already is no jump for it, and its picture freezes soon
after (`Player::jump`); and WebKit's new decoder at each change of quality stopped the supply (`media/decoding.m`). The test now fails when that happens.

## Without Safari, the same day and computer

| Run | Result |
|---|---|
| software level (SL2000), three runs | plays in step with the clock, 0 pictures dropped, a jump to 30 s works |
| the same without a licence | no picture within 25 s, as it should be |
| hardware level (SL3000), pictures only | plays, 0 dropped |
| hardware level, pictures and sound with it | fails: 0x8004b821, "no decryptor available". Probably the sound needs a software licence; not tried |

- Between "waits for data" and the first picture pass about 1 s, or 5 to 15 s when no program has played a protected film for some 80 s: Windows' protected process (`mfpmp.exe`) then checks
  itself, with about 4.5 s of processor time. An empty film starts that check too, and it holds for all programs: `--warm seconds` shows it, `ciderfilm.exe` does it (`warm_up` in `film.cpp`).
- `--ask`, or `--ask system type`: Windows says yes to H.264, HEVC, AV1 and AAC on both levels, and no to HDCP 2.2.
- "Pictures shown" is the player's own count. At the software level Windows does not hide the film from pictures of the window: tests must never take one without `CIDER_FILM_TEST`.

## Not known

- Whether film services other than Netflix give Cider a licence. Netflix does, with Edge chosen as the user agent: [docs/media.md](../../docs/media.md).
- How the real picture looks: nobody has looked yet. The tests look at the clock, at the player's own counts and at plain green in the film's place.
- The hardware level and other sites in Safari; other computers and graphics cards.
- In some runs dash.js never handed over one piece of 2 s while it changed the quality, and then jumped over the hole. WebKit's log shows no such piece; whether dash.js
  or a lost download is the cause was not looked for. shaka did not do it.
- On a busy computer a jump of the dash.js page sometimes hung for good (3 of about 20 test runs): Windows' player had about 1.3 s of pictures for the new place and got no more, although the sound
  went on. Another jump helped. Why the supply ends there is not known; Netflix' player and shaka did not show it.
- When a page begins to count pictures in the middle of a film, the film stands for 0.1 to 0.7 s, more when the computer is busy.
