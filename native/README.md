# Safari on Windows without WSL: the native port

`cider.exe` is an ordinary Windows x64 program that loads and runs x86-64 macOS programs. It does the work that
Darling leaves to Linux: loading Mach-O files, the system calls, and the Mach kernel. Everything above that (dyld,
libSystem, the Objective-C runtime, Foundation, ...) is Darling's own, unchanged. No WSL, no driver, no administrator
rights and no optional Windows feature is needed to run it.

**`native\Safari.exe` starts Safari itself** (after the steps below, once): a window without Windows' title bar, web pages, tabs, settings.

## What runs

| Test | What it shows |
| --- | --- |
| `raw` | a static program that makes BSD system calls itself (milestone 1) |
| `hello`, `files`, `threads` | Darling's dyld and libSystem; printf, malloc, files; pthreads, signals, dispatch (milestone 2) |
| `mach`, `ports` | Mach messages, port sets, out-of-line memory, semaphores, VM calls; ports as dispatch sources; exception ports |
| `clipboard.py` (by itself) | text, formatted text, links and pictures to and from Windows programs, on a clipboard of its own |
| `window.py` (by itself) | AppKit: a window with drawing, text, controls, menus, sheets, mouse, keyboard, clipboard, resizing, zoom, full screen |
| `objc` | Objective-C classes and exceptions, CoreFoundation, Foundation: collections, formatters, run loop, operations |
| `jsc` | Safari's own unmodified JavaScript shell: JIT, garbage collector, WebAssembly, threads, Intl (milestone 3) |
| `spawn`, `fork`, `share`, `entry` | several processes: posix_spawn, fork, exec, wait, ports and shared memory passed on (also of files), Unix sockets, POSIX semaphores |
| `webkit` | **a web page in Safari's own WebKit**: its Networking, WebContent and GPU processes, started by launchd, fetch and run a page |

`launchd`, XPC services, `ps`, `sqlite3`, `curl` (https with its checks on) and other command-line programs of Darling's run too.

## Build and run

The files copied by the two `get-` scripts belong to Darling's install and to Apple. They stay on this computer:
`root/`, `build/` and `tests/bin/` are in `.gitignore`. WSL is used only to copy and compile, not to run.

Once before, in WSL: the packages, Darling, its source and `scripts/setup.sh`, as the [front page](../README.md#building-it) says. Then, from the repository's root:

    wsl -d safari-on-windows -u root -- bash native/scripts/get-root.sh      # Darling's libraries -> native\root
    wsl -d safari-on-windows -u root -- bash native/scripts/get-safari.sh all # Safari and the stub libraries -> native\root
    wsl -d safari-on-windows -u root -- bash scripts/build-swiftui.sh        # a quicker SwiftUI, about 10 minutes and 3 GB
    wsl -d safari-on-windows -u root -- env PREFIX=native/root bash scripts/build-swiftui.sh install # that one -> native\root
    wsl -d safari-on-windows -u root -- bash native/scripts/build-xnu.sh     # XNU's Mach code -> native\build\xnu\xnu.lib
    wsl -d safari-on-windows -u root -- bash native/scripts/build-libs.sh    # FreeType, fontconfig, image libraries for the Mac side
    wsl -d safari-on-windows -u root -- bash native/scripts/build-appkit.sh  # windows for AppKit, fonts, a window test -> native\root
    wsl -d safari-on-windows -u root -- bash native/scripts/build-ffmpeg.sh  # films and sound: FFmpeg, which asks Windows for H.264, HEVC and AAC
    wsl -d safari-on-windows -u root -- bash native/scripts/build-sound.sh   # sound out, through WASAPI
    wsl -d safari-on-windows -u root -- bash native/scripts/build-tests.sh   # the test programs -> native\tests\bin; build-media-tests.sh: those for films
    native\scripts\build-llvm.cmd                                            # once, 10 to 20 minutes: reads WebGL's shaders -> native\build\cider-llvm.dll
    native\build.cmd                                                         # Visual Studio 2022 -> native\Safari.exe, native\build\cider.exe, ciderserver.exe

After a change in `compat/`, `media/`, `text/` or `codecs/`: `DPREFIX=$PWD/native/root` in front of the matching `scripts/build-*.sh`. After one in
`tools/` or `stubs/`: `native/scripts/get-stubs.sh`. Neither touches a Darling that is running.

    python native\tests\session.py 15 NAME   # browses for 15 minutes and prints memory, handles and whether it still runs
    python native\tests\run.py            # every test once; `run.py 20 threads mach` runs two of them 20 times
    python native\tests\media\stream.py youtube   # films: YouTube, HLS, Twitch, measured (docs/media.md); behind the other windows and silent
    native\build\cider.exe native\tests\bin\hello

`cider [--instance name] [--root folder] [--folder folder] [--env NAME=VALUE]... program [arguments]`. The program is a path inside
the root, or a Windows path. `--folder` shows a Windows folder to it as `/Volumes/win`; a program given by its Windows
path gets its own folder there. By itself a program gets a small Mac system of its own, which ends with it. `--instance name`
joins the one of that name and starts it when needed, with launchd and all its services; `cider --instance name stop` ends it.
Its log is `root/private/var/log/cider.log`. For debugging: `CIDER_TRACE=1` (every call; 2 adds XNU's log), `CIDER_FAULTS=1`
(faults the program handles itself), `CIDER_DUMP=10` (all call stacks after 10 seconds, and what each thread waits for; with 0 whenever
`tests/stacks.py` asks), `CIDER_SLOW=20` (system calls that take longer than 20 ms). `CIDER_SOUND=silent` or `CIDER_SOUND_FILE=x.wav`
keeps sound off the speakers, `CIDER_SOUND_STATS` counts its gaps. `tests/processes.py NAME --each` lists the processes of an
instance; `tools/overflow.py PID` waits for a crash that leaves no report, such as a full stack; `tools/live.m` finds views that are never freed and
what holds them, `tools/big.c` who asks for much memory.
An instance and its services keep the settings that it was started with.

### Safari

Double-click `native\Safari.exe` (it needs `native\root` and `native\build` beside it), or give it an address: `Safari.exe https://www.wikipedia.org`.
It shows Safari's icon with a ring turning around it until the window is there and stops the Mac system when the last window is closed. A second start brings the first
window to the front and opens its addresses there, each in a new tab. A name without `https://` will do, and so will an Internet shortcut (`.url`),
which can also be dropped on `Safari.exe`. Other files are refused. Safari is not registered as a browser with Windows: that would change the
user's settings. What Safari says goes to `build\safari.log`. `--log` also
writes what pages say, and what they ask about protected films. `--keep` leaves the Mac system up, which saves about a second at the next start.
Safari opens on the monitor where it was used last.

- **The Mac's menu bar** is hidden above the toolbar. The small grey handle at the top centre brings it out: rest the pointer on it. It is part of
  the window and moves with it. The rest of the top edge resizes and moves the window as usual, without the menus.
- **Keys**: Ctrl is Command, Alt is Option, the Windows key is Control. Ctrl+T, Ctrl+L, Ctrl+F, Ctrl+, and so on.
- `tests/safari.py` drives Safari in the background and takes pictures. `tests/smoke.py` uses it as a person does for half a minute: run it after every change. `tests/look.py`: light and dark, which follow Windows' setting for apps (`CIDER_LOOK=dark` or `light` decides otherwise; tests are light). `tests/agent.py`: the browser name that a site is shown; `tests/editing.py`: the keys that change text in pages; `tests/filmtry.py`: that it becomes Edge where a film was refused; `tests/passkeys.py`: signing in with a passkey; `tests/webrtc.py`: calls, with stand-ins for camera, microphone and screen ([docs/calls.md](../docs/calls.md)).

Safari's jsc, from the repository's root (Git Bash):

    A="/Applications/Safari Technology Preview.app/Contents/Frameworks"; export MSYS_NO_PATHCONV=1
    native/build/cider.exe --env "DYLD_FRAMEWORK_PATH=$A" --env "DYLD_LIBRARY_PATH=$A" \
        "$A/JavaScriptCore.framework/Versions/A/Helpers/jsc" -e 'print("hello from jsc", 6*7)'

A web page, in the same way (it prints what the script answers; many lines of WebKit's log come with it):

    native/build/cider.exe --instance dev --env "DYLD_FRAMEWORK_PATH=$A" --env "DYLD_LIBRARY_PATH=$A" \
        --env DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib native/tests/bin/webkit https://www.wikipedia.org/ "document.title"

## How it is put together

    Mac program, Safari's frameworks                      unchanged
    Darling's dyld, libSystem, CoreFoundation, ...        unchanged files; two kinds of instruction changed in memory
    ----------------------------------------------------- a small set of Linux system calls + darlingserver's messages
    cider.exe, one for each Mac process:
      main.cpp loader, start    faults.cpp    patch.cpp instruction changes    entry.asm the way in and out    client.cpp the server
      hooks.cpp changes to Darling's functions    spawn.cpp fork, exec, posix_spawn    vm.cpp memory
      files.cpp, files_*.cpp files    proc.cpp /proc    events.cpp epoll, timers    sockets.cpp Unix sockets
      inet.cpp internet sockets    interfaces.cpp the network    linux.cpp the other system calls (their numbers: linux_calls.h)
      threads.cpp threads    futex.cpp    signals.cpp    elfcalls.cpp what libraries ask of the loader
      instance.cpp the user's account and settings of an instance
    ciderserver.exe, one for each Mac system: server.cpp processes; server_*.cpp what they ask for;
    sandbox*.cpp what Safari's helpers may do; mach*.cpp answer darlingserver's messages, using
    xnu.lib: Apple's open-source XNU Mach code as darlingserver uses it (102 files, no changes to the source)
    ----------------------------------------------------- Win32 and a few ntdll functions

Pictures, films and sound have a page of their own: [docs/media.md](../docs/media.md).

## The hard questions

Measured on Windows 11 build 26300 with the programs in `probes/`, on one computer.

### Segment registers: `gs:`

Mac code finds its thread data at `gs:`; Windows keeps its own thread block (TEB) there. Findings (`segbase.c`, `faults.c`):

- `wrfsbase`/`wrgsbase` are allowed in ordinary programs, and a write takes 11.7 cycles.
- Neither value lasts. At a thread switch Windows sets the GS base back to the TEB and the FS base to 0.
- A GS base that is not the TEB is dangerous (Windows' own code can run on the thread at any time) and its loss is
  **silent**: `gs:0x30` then reads the TEB. With FS the loss is a fault, because address 0 is not mapped.

| Way | Verdict |
| --- | --- |
| Set the GS base for Mac code | no: silently wrong after any thread switch |
| Run Mac code in a VM (Windows Hypervisor Platform) | works in principle, 4.09 µs for each exit (`hypervisor.c`), needs a Windows feature that is off by default. The fallback. |
| **Change `gs:` to `fs:` when code is loaded** | **chosen**: the same length, one byte per instruction, full speed |

`fs:` is set on each return to Mac code. After a thread switch the next use faults, a handler sets it again and retries:
1.16 µs, only when it is needed. Which bytes are instructions was checked against a disassembly of all of *Darling's*
libraries (`tools/check_gs.py`): 1995 changes right, 0 wrong. The rare form `gs:(%reg)` looks like other bytes
too easily (it broke libobjc once), so it is only changed in libsystem_c, the one library that uses it.
Apple's code is changed by the same rule but, on purpose, not disassembled; there the evidence is only that jsc works.
JavaScriptCore's JIT has not produced any `gs:` access so far.

### System calls: which layer to replace

Replaced: Linux underneath Darling's `libsystem_kernel`. That library already turns every macOS call into fewer than 200 Linux calls plus
messages to darlingserver, both small, documented and stable. Its many details of macOS behaviour are kept for nothing.
The alternative, writing a libsystem_kernel for Windows, means about 500 BSD calls and Mach traps, each with its details.

- `syscall` instructions in Darling's code are changed at load to jump into `entry.asm`; the rare ones that do not fit
  become an illegal instruction that the fault handler completes.
- darlingserver's messages are answered in `mach*.cpp` by **Apple's XNU code itself**, built for Windows by
  `build-xnu.sh` (clang's `cygnus` target has the 64-bit `long` it expects). A Mach message there and back took
  20-24 µs when the kernel code was in the same process, and takes about 54 µs through the server (150 µs on a very busy computer).
- At the boundary the code switches from the Mac stack to the thread's own Windows stack and from the System V to the
  Windows calling convention. Mac code keeps 128 bytes below the stack pointer (the red zone); Windows' fault handling
  left it intact in 100,000 tries, but writes its own record below it, so signal frames are built only after leaving the handler.

### Memory

- **4 KiB placing works** in spite of Windows' 64 KiB rule, with placeholders (`VirtualAlloc2`, `MapViewOfFile3`): splitting,
  fixed addresses, replacing, shared views and per-page protection all passed (`memory.c`). One operation cannot cross two
  allocations, so `vm.cpp` keeps a list and splits.
- Shared mappings are real Windows sections. Private file mappings of 64 KiB and more, mostly code, are changed once and then shared: the changed
  copy is a named section that every process maps copy-on-write (`shared_copy()`), and it goes with the last of them. With one page open Safari's
  processes use 0.7 GB of RAM of their own instead of 4.1. `CIDER_OWN_COPIES=1` gives each process its own copy again.
- Big reservations are given memory only when touched, in the fault handler: JavaScriptCore reserves many gigabytes.
- **JIT**: memory that is writable and executable at once is allowed, and jsc's JIT and WebAssembly run. Windows'
  shadow stack (CET) is opted out of for this one program in its own header; no system setting changes.
- **Faults become signals or Mach exceptions**: a vectored handler sees each fault first and tells apart its own (lazy memory, lost
  FS base) and the program's. The latter go to the program's exception port, as JavaScriptCore expects, or its signal handler.
- **Signals to another thread** stop it and point it at the handler, but only while it runs Mac code. In our own code it looks
  for signals itself on the way out, and while Windows is handling a fault of it (`CONTEXT_EXCEPTION_REQUEST` tells: 91 of 4000 looks
  under load) the sender tries again. Without these rules a handler ran with the wrong registers now and then.
- **fork**: works. `RtlCloneUserProcess` (ntdll, not documented) copies the process with its memory; the copy makes itself new
  locks, threads and a new connection to the server. Memory that a fork has to share is made from sections beforehand.

### Several processes, shared memory, ports

- **Ports**: `ciderserver.exe` holds XNU's code, as darlingserver does in Darling. Each thread has a slot in shared memory for its messages;
  both sides spin for a few microseconds before they wait. XNU's code reaches a program's memory, files and threads through hooks
  (`mach_kernel.cpp`), which use Windows' calls for other processes. The alternative, the kernel's tables in memory shared by
  all programs, would save about 4 µs a message, but one crash would damage every program.
- **Starting programs**: `posix_spawn` is answered as a whole with a new cider.exe; descriptors go along as duplicated handles, ports
  through the server. Services and other background processes are in a job object, so none is left when the server ends.
- **launchd and XPC are Darling's own, unchanged.** A small stand-in would have had to know jobs, XPC bundles, ports by name and the
  launchd protocol; Darling's needed only `/proc` and a few small calls once `fork` worked, and brings all of that as it is.
- **Shared memory**: sections, passed by handle through the server; read-only entries give a handle without the right to write.
- **Internet**: Winsock behind the Linux socket calls; name servers are taken from Windows' settings. TLS is Darling's and Safari's own, checks on.

### Shutting in what comes from the web

Pages (`WebContent`) and the network's process run with a token that opens nothing in Windows, in a job of their own, without win32k (`sandbox.cpp`, `box_enter` in `client.cpp`). The process for graphics can be shut in on request: it then has the rights of any user, but none of this one's, and a desktop of its own, as Windows' drivers need more. What they need they ask `ciderserver.exe` for, which decides by who asks:
files by their real names, Mach messages to `launchd` in XNU's own send path (`patches/message-filter.patch`; run `build-xnu.sh` again when it changes), sockets, but not for pages.
`CIDER_SANDBOX=page,network` (the default; `graphics` can be added) names who is shut in, `0` nobody; `CIDER_SANDBOX_LOG=1` writes refusals to `cider.log`. `tests/sandbox.py` plays the attacker, `tests/files.py` the honest page. The whole story, and what is still open: [docs/sandbox.md](../docs/sandbox.md).
New code in `src/` that opens files or asks Windows for anything has to work for these processes too: use `win_open` and the like in `files_windows.cpp`, and ask Windows what never changes before `box_enter`.

### Windows

Darling's AppKit is unchanged on disk (`compat/` corrects it in Safari's processes, and puts another constraint solver in the place of its own). It looks for its window system in `Resources/Backends`, so `build-appkit.sh` puts ours there, one for
CoreGraphics and one for AppKit, in place of X11 and Wayland:

    AppKit <- appkit/AppKit.m                NSDisplay: events, screens, pointer
              AppKitWindow.m, TitleBar.m     the window class, which draws into a bitmap in memory; its title bar
              FilePanels.m, Explorer.m, Dragging.m    Windows' file dialogs, opening folders and links, drag and drop
    CoreGraphics <- appkit/CoreGraphics.m    connection, screens, keyboard
              CoreGraphicsWindow.m, Clipboard.m    window-server windows; the clipboard
    ------------------------------    one call, window_call(operation, arguments); src/window.h lists the operations
    cider: src/window.cpp          one thread owns all Win32 windows; events wait in a queue whose descriptor the run loop watches

- **No Windows title bar.** The window keeps Windows' own frame for resizing, but `WM_NCCALCSIZE` gives its top to the client area. AppKit draws the
  Mac bar there (28 points, the three buttons, their signs under the pointer). `WM_NCHITTEST` makes the bar drag the window and answers
  `HTMAXBUTTON` over the green button, which is what Windows 11 needs for its Snap layouts. DWM adds round corners and the shadow.
- **The green button, and a double click on the bar, is Windows' maximise**, so snapping, restoring and the taskbar know about it. Pulling the bar of a maximised
  window gives it its size back under the pointer (`pull_out`). A window that was maximised at the end is so again at the next start. F11 is the Mac's full screen.
- **The click that brings a window to the front also counts**, as on Windows. A Mac only activates the window.
- When a window comes to another monitor `compat/screens.m` says so; Darling does not, and pages went on with the first one's size.
- **A pulled edge and what is in the window move together** (`step_together` in `window.cpp`): each step waits for the Mac side's picture of the new size, up to 40 ms. If pictures take
  longer than that the edge goes ahead and follows the mouse at each refresh; the last picture stays at the top left until the next one comes, and what is new beside it gets the colour
  of its edge. Below 28 ms they move together again, and each new pull begins that way.
- Points are 1/96 inch times the monitor's scale; the backing scale factor follows the monitor (per monitor, version 2).
- Menus, tooltips and sheets never take the focus. A click elsewhere closes a menu.
- Ctrl is Command, Alt is Option, the Windows key is Control. Ctrl+Tab stays Control+Tab, and these are Windows' own: Ctrl with Backspace,
  Delete or the left and right arrows goes by words, Ctrl+Home and Ctrl+End go to the ends of a text or page, Home and End to those of a line (of the page, outside a field), Ctrl+Page Up
  and Ctrl+Page Down change the tab, Alt with the left or right arrow goes back or forward, F5 loads the page again, F11 is full screen.
- The window libraries load with the first window. Linked normally they broke `fork`: a forked copy crashes in them.

To check (`build-libs.sh` and `build-appkit.sh` come first, see above):

    python native\tests\window.py                       # drives a test window with posted messages, saves pictures
    native\build\cider.exe native\build\appkit\window   # the same window for you to use

`CIDER_BACKGROUND=1` is for tests: windows open behind the others, never take the focus, ignore the real mouse and keyboard and have a clipboard
of their own. `CIDER_SCALE=1.5` pretends that the monitors have that scale.

### Layers and web pages

Darling draws CoreAnimation layers with desktop OpenGL, and everything in Safari's window that moves, and every page, is a layer.

- **Windows' own OpenGL (WGL), not ANGLE.** Darling's `CARenderer` uses old fixed-function OpenGL (`glOrtho`, `glMatrixMode`), which needs a
  compatibility profile. The graphics driver has one; ANGLE offers only OpenGL ES, so the renderer would have to be written again.
- `libGL.dylib` for the Mac side is generated: each function passes its arguments to `src/gl.cpp`, which calls the driver's. `libEGL.dylib` gives
  contexts on WGL pbuffers. Without a driver that has OpenGL (some remote desktops and virtual machines) layers stay invisible.
- **From OpenGL to the window**: the graphics card copies a finished picture to memory; a thread of its own waits for that and blends it with what AppKit has
  drawn, in `window.cpp`, so the program's main thread needn't. Only the rows that changed
  are read and painted, and what an opaque layer covers is not drawn. An idle page costs about 3 % of one processor core, typing about 30 %.
- **Pages** go from WebKit's GPU process to Safari's as IOSurfaces: shared memory, whose name travels in a Mach message. Shared textures would save copies.

### Live Text

Text in pictures, and in films paused in full screen, can be selected, copied and looked up. WebKit asks for it when the pointer rests on a picture;
`compat/livetext.m` stands in for Apple's VisionKit, and `src/reading.cpp` has Windows' own text recognition (`Windows.Media.Ocr`) read the picture, on a
thread of its own in Safari's process. No picture leaves the computer. It reads the languages of the user's Windows profile that have text recognition
installed; without any, nothing happens. An ordinary picture takes 20 to 130 ms, a scanned page about half a second; very large pictures wait in a queue
of their own.

Hand lettering is read badly, and now and then a full stop or an accent is lost. Links and telephone numbers in pictures can't be clicked, because Darling's
DataDetectors is empty; "Copy Subject" stays grey. `NAME=live python -X utf8 native\tests\livetext.py FOLDER` (needs Pillow) draws ten pictures, selects their text with
the mouse and compares it; `SOW_READING=1` prints what is read and how long it took.

### Passkeys

"Sign in with a passkey" opens Windows' own dialog: Windows Hello, a security key, or a phone through a QR code. Windows keeps the keys; Cider stores none.

- **The way there**: WebKit checks in Safari's own process whether the page may ask for this site, and fills Apple's `ASAuthorizationController`, whose daemon does not run here.
  `compat/passkeys.m` takes the question from it, checks once more that the site is the page's host or a domain above it that is not everybody's, builds the client data and asks
  `src/passkeys.cpp`, which calls `webauthn.dll` on a thread of its own. `window.cpp` lets only Safari itself in, for a window of its own; the programs that run pages get no answer.
- The dialog goes when the page aborts, loads something else, or its tab closes. Nothing about sites, names or keys is printed, only Windows' error code.
- **Not there**: passkeys offered in a text field (a page is told so, and gets NotSupportedError if it asks all the same); `signal…` methods. WebKit does not pass on the page's `timeout` (it is five minutes),
  `credProps`, the site's name (Windows shows its address), or the algorithms when a page asks for this computer only (then ES256 or RS256).
- `python native\tests\passkeys.py` plays a site that checks every signature. It never opens the dialog: `build\cidertest.exe` is the same program with `tests/standin.cpp`, a passkey store in memory,
  where Windows' library would be. Only that program is compiled to load it, `cider.exe` has no switch for it, and with `CIDER_BACKGROUND` `cider.exe` refuses instead of asking the user.

## Speed

`python native\tests\bench.py ADDRESS...` measures Safari as someone using it feels it: the first window, Return to the first picture of each page, processor
time, pictures per second while the wheel turns, and with `--only type` how long a letter takes to show. `--size 1920x1040` sets the window's size.
`--profile load|idle|scroll` (or `tests/profile.py` with `CIDER_PROFILE` set) also says which functions the time goes to, in Mac and Windows code.
`CIDER_PROFILE_ALL=1` also records threads that wait (lines with `V`), to see what one waits for.

On the computer above (December 2026):

| | before | now |
|---|---|---|
| Safari.exe to the first window, 5 starts in turns | 2.8 s in the middle, 2.6 at best | 2.2 while other programs keep the processor busy, 1.6 at best |
| Return to first picture, 14 sites | 0.9 to 4.5 s, some more than 9 | 0.6 to 2.6 s |
| scrolling a 984x892 window: Wikipedia, BBC, reddit, GitHub | 44, 38, 55, 32 pictures/s | 51 to 58, 54, 51, 43 to 49 |
| the same at 1920x1040: Wikipedia, BBC, reddit | 30, 36, 30 | 47, 51, 48 |
| a letter in a page | | 25 ms |
| a letter in the address bar with its list open (`interface.py`, PC 80 to 100 % busy, as all rows down to the panels) | 48 ms in the middle, 9 of 10 within 138, at worst 999 | 27, 45, 62 |
| a new tab, until its page is there and until all is quiet: beside 1 other, beside 20 | quiet after 660 to 820 ms, 1437 to 1656 | there after 112 to 200, 200 to 230; quiet after 333 to 550, 635 to 673 |
| closing 39 of 40 tabs quickly | 36.9 s | 4.1 to 5.7 s |
| the settings window; its slowest panes (General, Websites) | 699 ms; 309, 337 | 434; 142, 89 |
| the sidebar; other panels (page menu, downloads, share, Reader, bookmarks, tab overview) | 600 to 767 ms; not measured | 183; 16 to 155, the first time after the start up to 750 |
| film of 60 pictures/s, 1280x720 and 1920x1080 | | 60, 42 to 54 |
| something moving in a page, on a screen of 144 Hz | 54 pictures/s, 99 % within 65 ms | 72, 99 % within 15 ms |
| one notch of the wheel after another | jumps of 120 points, 8 a second | steps of 14 points, 68 to 72 a second |
| from a click on a tab to its page | 156 ms, at worst 207 | 112 ms, at worst 138 |
| a live channel (`smooth.py stream`) at 1920x1040, PC 80 to 90 % busy: pictures of the film lost, alone and while the wheel turns | 27, 61 % | 1, 0 % |
| the same: pictures/s in the window; the page's longest stop while the wheel turns | 46, 36; 0.24 to 0.55 s | 68, 73; none over 50 ms |
| figma.com at 1920x1040, PC 70 to 100 % busy, wheel turning: pictures/s, processor time of all programs, longest gap | 24 to 33, 504 %, 153 to 167 ms | 41 to 57, 195 to 270 %, 34 to 67 ms |
| a Figma file open to everybody: until its drawing is there; moving the sheet | never (white) | 8 to 12 s; 39 to 46 pictures/s |
| a large WebGL picture that moves all the time (`smooth.py drawing`, `?turn`): pictures/s in the window, page faults a second in Safari | 40 to 49, 58,000 | 53 to 60, 67 |
| a page whose script is busy and listens to the wheel (`smooth.py wall:busy=60&listen`) | 15 pictures/s | 54 |
| Netflix at 1920x1040 while other programs keep the processor busy: a title's details opening, and closing again | 13, 26 to 27 pictures/s | 39 to 47, 33 to 38 |
| the same, from the click until the details are there; a card growing under the pointer | 4.1 to 4.5 s; 31 to 35 pictures/s | 2.1 to 2.7 s; 40 to 54 |
| the sidebar sliding in | 3 pictures | 15 to 18 pictures |
| an edge pulled at 700 points/s: the frame is behind by, and moves in | 16 to 18 points, a seventh of the refreshes | 3 points, nearly every refresh |
| the same, sizes of the content a second: start page, BBC | 2 to 4, 7 | 14 to 21, 35 to 38 |

- What waits most while a page loads is WebKit's page process itself (scripts, layout), then painting in the GPU process, which uses the processor.
- An open page costs nothing unless something on it moves. Then each picture is drawn by OpenGL as a whole and read back.
- `python native\tests\smooth.py wall` is a front page full of films as design tools have it, `drawing` a drawing program in one large WebGL picture (`tests/smooth/wall.html`, `drawing.html`; both need no
  network). `tests/profile.py --waits` counts what threads sleep for and who wakes them: each sleep costs a turn of the server and two changes of thread, on Windows more than most of the work between.
- What costs least is what is not done twice. For figma.com, Figma's files and pages like them:
  - What a server sends reaches WebKit in fewer pieces (`compat/pieces.m`): curl gives 16 KB at a time, and each was a message through three processes.
  - Pictures go to the graphics card through mapped memory (`gl.cpp`, `CIDER_PLAIN_UPLOADS=1` for the old way), and from one process to another in memory that stays mapped where it is
    (`nameless` in `elfcalls.cpp`, `park` and `surface_views` in `vm.cpp`). A new view of a 7 MB picture costs 4 ms in page faults alone, a kept one nothing. They lay in files on the disk before.
    `CIDER_SURFACE_FILES=1` and `CIDER_NEW_VIEWS=1` bring both back.
  - The finished window is copied and put together 48 rows at a time, so that it stays in the processor's cache (`CIDER_WHOLE_PICTURES=1`: as a whole).
  - A change that nobody sees draws nothing (`compat/unseen.m`): a film far down the page, a row of logos that slides by above. The window was drawn 60 times a second for them.
  - What happened at a Mach port is told with the question whether something happened, not in three more trips (`PortChannel::look` in `mach_channels.cpp`, `CIDER_PORT_NOTICES=1`).
  - Films decode on a few threads for all, not on some for each (`CIDER_MANY_WORKERS=1`), and large still pictures on as many as their size is worth (`threadsFor` in `codecs/pictures.c`).
- The wheel: a page that listens to it is asked at the start of a turn, and what follows scrolls without waiting for its script, as on a Mac (`compat/wheel.m`).
- WebGL: shaders are made ready in the background when the page compiles them, and kept in WebKit's cache folder for the next time (`compat/webglstore.m`); before, each held up the page when it was first
  used. A colour that a shader writes and its picture does not have is left out; Figma's shaders failed over that. Pictures that are read back lie in memory that the processor reads fast
  (`libraries.cpp`, `CIDER_PLAIN_VULKAN=1`).
- Services do not see `SOW_...` variables. To compare Mac-side parts, put their names into `usr/local/lib/old-ways` in the Mac's root (`pieces`, `wheel`, `shaders`, `shaders-at-once`, `unseen`; `count-pieces` and
  `print-shaders` tell what happens). Without the file all is new.
- H.264 and HEVC films of more than 100,000 points (about 420x240) are decoded by the graphics card, through Windows (`native/src/media.cpp`; `CIDER_CARD_FILMS=points` for another limit), smaller ones by the processor. `CIDER_SOFTWARE_FILMS=1` leaves all to the
  processor, to compare. The card's start takes a quarter of a second, so the GPU process does it ahead (`media_ahead`). `native/tests/media/films.c` prints a number made of all points, which must be the same both ways.
- `python native\tests\smooth.py stream` is a live channel without the network: a film of 60 pictures a second beside a chat with moving pictures, and cards, all in boxes that scroll. It tells how
  many pictures of the film were lost, how often the page stood still for over 50 ms, how long a notch, a letter, a click and the pointer take to show, and the processor time of each program.
- `python native\tests\steps.py` shows WebKit's own marks for each step of a page's picture, of all programs in one row (`compat/steps.m`; only while `usr/local/lib/steps-log` exists in the Mac's root).
- WebKit scrolls on a thread of its own and moves dozens of layers for each picture. Darling sent the main thread a task for every change, and a run loop does one such task in a round, so WebKit's
  messages stood behind hundreds of them: while the wheel turned a page got no new picture for up to 3 s. `compat/frames.m` sends one task for all changes together.
- Boxes that scroll by themselves turn with the wheel, and pages hear "wheel" events, since layers can say what lies under a point (`compat/hittest.m`). All of Twitch is such a box.
- `python native\tests\smooth.py` measures how even movement is: it times each picture that reaches the window (moving, wheel, film, tabs, sidebar, pulled edges).
- How it starts: `tests/start.py` (`--starts yes` shows when each program begins and ends). While launchd and its services start, Safari already loads its libraries, and waits for
  them only at its first message to one (`wait_for_system` in `server.cpp`). Meanwhile other threads make ready the libraries that the last start used (`ahead.cpp`, the list is
  in `/private/var/db/cider-ahead`) and OpenGL. `CIDER_NOT_AHEAD=1` turns both off, to compare. Darling's SwiftUI looked for each of its own 17,000 names in every library;
  `scripts/own-names.py` changes that to "in this one", which saves over a second.
  Programs with nothing to do are not started until the system is up (`pointless` in `server.cpp`): darling-prefsd without a security.plist, two shell scripts of cups and heimdal.
  `compat/startup.m` lets libxpc's `realpath` of missing files fail with one call instead of one for each folder.
- The threads of Safari's window get a higher Windows priority, and the main thread of the network process too, by the
  class of work that the Mac's program gives them (`follow` in `threads.cpp`). Nothing gets a lower one: on a busy computer such a thread stands still for seconds, and with it whoever
  waits for its lock. For half a day the network process did that now and then, and the first page came after 15 s. The programs of pages and pictures are left alone: a film there gains nothing. `CIDER_NO_CLASSES=1` turns it off, to compare.
- The first menu of a page comes within 0.1 s instead of 0.6 to 0.9: Safari need not start its broker to learn the folder for downloads (`where` in `compat/remoteviews.m`).
- **Safari's own interface** (tabs, panels, settings) is AppKit almost everywhere, hardly any SwiftUI, and `python native\tests\interface.py` measures it: `typing`, `tabs:20`, `close:40`, `panes`,
  `popovers`, `popovers:NAME`, and `again:50,NAME` for the memory that opening and closing leaves behind. `--profile yes --tree 5` says what the time goes to. What it cost, and what was done:
  - Layout: Darling gave all constraints of a window to one simplex solver at each pass. `compat/linear.h` and `layoutengine.h` (built in by `scripts/build-layout.sh`) use up the equations
    first and solve the small groups that remain by themselves, by the same rules. `SOW_LAYOUT_CHECK=1` has Darling's solver do each layout too and tells of differences;
    `tests/linear.cpp` compares the two on thousands of random layouts.
  - Drawing: a view with a layer keeps its picture until something about it changes, and one that draws nothing gets none (`compat/redraws.m`; `SOW_REDRAW_ALL=1` draws all anew, `SOW_REDRAWS=1` tells what
    draws and why). `python native\tests\redraws.py` goes through the interface both ways and compares the pictures, `CIDER_LOOK=dark` in the dark. A list is often caught at another moment; look at what it names.
  - Input goes before pictures, and the two halves of a new tab are shown at once (`compat/waiting.m`, `closing.m`); start pages that nobody sees wait (`startpages.m`); nib files and measured
    texts are kept (`caches.m`); the tab bar's springs take as long as a Mac's (`springs.m`).
  - Closing tabs waited up to half a minute for launchd, which read the Info.plist of a hundred services again for each web process (`compat/services.m`), and for an agent of iCloud that isn't here.
  - The small pictures in the list under the address field were SwiftUI, 5 to 10 ms each; they are plain views now (`compat/listicons.m`; `SOW_LISTICONS=1` uses Safari's).
  - Each menu, panel or window left 5 MB behind: the graphics driver keeps memory for every thread that ever read a picture back, so those threads are used again (`Reader` in `src/gl.cpp`).
  - `SOW_UI=1` and the questions of `compat/uitest.m` help to look inside: `objects` counts what is alive, `islands` the SwiftUI views, `constraints NAME`, `layers NAME`, `class NAME`.
- Scaled pictures are painted by `compat/scaling.m`. Darling's own code read past the right edge of the picture, which ended the graphics process with several heavy pages open; it was also four times slower.
- A page whose kept connection turns out to be gone is asked for again (`compat/retries.m`; `SOW_RETRIES=1` tells of it).
- A layer that a script moves or scales keeps its picture until it rests (`compat/moving.m`). WebKit repaints a layer when the part of a point it is off the screen's grid changes, which is
  every step of a pop-up whose script sets `left` to a fraction: 100 to 200 ms of painting each time. Real changes in the layer are painted at once, as before.
- Pictures, groups, boxes in a clip and box shadows are painted by `compat/blits.m` and `compat/painting.m` in whole rows with Darling's own arithmetic, about eight times faster for pictures.
  `tests/smooth/painting.html` and `moving-parts.html` show many kinds of drawing on a page that stands still: screenshots before and after a change must be equal.
- `python native\tests\smooth.py cards` measures a page of films: a card that grows, its details opening and closing (`tests/smooth/cards.html`).
- Shadows of letters are painted in a small part of a kept picture (`compat/painting.m`): Netflix has hundreds of words with one.
- Pulling the edge of the start page: each size costs about 45 ms, more while the PC is busy; the window has 320 views and 1650 constraints. No single part of it stands out any more.

- **"Hide IP address from trackers"** needs a relay of Apple's on a Mac. Here `compat/trackers.m` answers Safari in that service's place, keeps the choice, and while it is on gives every page
  a content rule list made from the list of trackers that Safari brings along, so that nothing is loaded from them. `python native\tests\trackers.py` checks 11 kinds of requests against a tracker of
  our own: with the box on not one connection may reach it, from the first page after a start.

## Known gaps

- The process for graphics is shut in only on request and less tightly than the others, and `ciderfilm.exe` not at all (see docs/sandbox.md).
- Starting a program suspended, SIGSTOP and SIGCONT. Futexes and locks in memory shared by several processes wake only the own process.
- `O_NONBLOCK` is kept for each process, not for each open file. Changing the user (setuid, `RESETIDS`) has no effect: programs of the user
  run as 501, services as 0, and every file seems to belong to 501.
- Sockets: no control messages (`IP_PKTINFO`), no routing or kernel-control sockets.
- `/proc` has only what Darling reads so far; Linux libraries that Darling insists on (X11, EGL) are replaced by empty ones.
- File locks always succeed; watching files never reports a change.
- AVX registers survive signals; AVX-512 ones do not.
- A system call may clear the upper halves of AVX registers. Compiled code never relies on them across a call.
- Windows writes over the 128 bytes below the stack pointer, where Mac functions may keep data, at a fault (a page used for the first time) while the upper halves
  of AVX registers are in use. Cider does not leave them so after a signal (`sigreturn`, `tests/threads.c`); a function that does both by itself is still at risk.
- A fault while a thread's Mac stack is full ends the program: Windows needs room on it for its record.
- Now and then Windows has put something at the one address that must be free (the commpage, `0x7fffffe00000`). cider says so; run it again.
- Dragging to and from Windows' programs is `src/drag.cpp` (OLE) and `appkit/Dragging.m`: files, text, links and pictures. `tests/drag.py` checks it without the mouse.
- Windows: no input method window (composed text arrives when it is finished), the clipboard has text,
  formatted text, links and pictures, and files from Explorer to Safari but not the other way,
  and `requestUserAttention:` does nothing.
- Safari: emoji come from Windows' own font (Segoe UI Emoji),
  which has letters instead of flags; in Safari's own controls joined emoji show as their parts.
- Needs a processor with FSGSBASE and AVX, and Windows 10 2004 or later. Tested only on the Windows 11 computer above.
- Speed was not compared with Darling in WSL.

## Sources and licences

- `src/rpc_gen.h` is generated by `tools/gen_rpc.py` from Darling's [darlingserver](https://github.com/darlinghq/darlingserver) (GPLv3).
- `xnu.lib` is built from darlingserver's copy of Apple's XNU (APSL 2.0) and its own duct tape (GPLv3), with
  [bootstrap_cmds](https://github.com/darlinghq/darling-bootstrap_cmds)' migcom (APSL). They are fetched at build time, not in git.
- `src/` was written for this project from Darling's interfaces, so treat `native/` as GPLv3. A build that contains `xnu.lib` combines GPLv3 and
  APSL code, as darlingserver itself does; look at that before giving builds to others.
- `appkit/` follows Darling's X11 backends: AppKit's (from Cocotron, MIT) and CoreGraphics' (GPLv3). `build-libs.sh` downloads its libraries' sources at
  build time, each under its own free licence.
- Nothing of Apple's or from Darling's install is in git.
