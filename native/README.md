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

    wsl -d safari-on-windows -u root -- bash native/scripts/get-root.sh      # Darling's libraries -> native\root
    wsl -d safari-on-windows -u root -- bash native/scripts/get-safari.sh all # Safari and the stub libraries -> native\root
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
- `tests/safari.py` drives Safari in the background and takes pictures. `tests/smoke.py` uses it as a person does for half a minute: run it after every change. `tests/agent.py`: the browser name that a site is shown; `tests/filmtry.py`: that it becomes Edge where a film was refused.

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
      main.cpp loader, faults    patch.cpp instruction changes    entry.asm the way in and out    client.cpp the server, fork, spawn
      vm.cpp memory    files.cpp files    proc.cpp /proc    events.cpp epoll, timers    sockets.cpp, inet.cpp sockets
      threads.cpp threads, futexes, signals    instance.cpp the user's account and settings of an instance
    ciderserver.exe, one for each Mac system: server.cpp processes; mach.cpp answers darlingserver's messages, using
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
- darlingserver's messages are answered in `mach.cpp` by **Apple's XNU code itself**, built for Windows by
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
  (`mach.cpp`), which use Windows' calls for other processes. The alternative, the kernel's tables in memory shared by
  all programs, would save about 4 µs a message, but one crash would damage every program.
- **Starting programs**: `posix_spawn` is answered as a whole with a new cider.exe; descriptors go along as duplicated handles, ports
  through the server. Services and other background processes are in a job object, so none is left when the server ends.
- **launchd and XPC are Darling's own, unchanged.** A small stand-in would have had to know jobs, XPC bundles, ports by name and the
  launchd protocol; Darling's needed only `/proc` and a few small calls once `fork` worked, and brings all of that as it is.
- **Shared memory**: sections, passed by handle through the server; read-only entries give a handle without the right to write.
- **Internet**: Winsock behind the Linux socket calls; name servers are taken from Windows' settings. TLS is Darling's and Safari's own, checks on.

### Windows

Darling's AppKit is unchanged on disk (`compat/` corrects it in Safari's processes, and puts a corrected constraint solver in the place of its own). It looks for its window system in `Resources/Backends`, so `build-appkit.sh` puts ours there, one for
CoreGraphics and one for AppKit, in place of X11 and Wayland:

    AppKit <- appkit/AppKit.m         NSDisplay and window class, title bar, drawing into a bitmap in memory
    CoreGraphics <- appkit/CoreGraphics.m    connection, window-server windows, screens, pointer, keyboard, clipboard
    ------------------------------    one call, window_call(operation, arguments); src/window.h lists the operations
    cider: src/window.cpp          one thread owns all Win32 windows; events wait in a queue whose descriptor the run loop watches

- **No Windows title bar.** The window keeps Windows' own frame for resizing, but `WM_NCCALCSIZE` gives its top to the client area. AppKit draws the
  Mac bar there (28 points, the three buttons, their signs under the pointer). `WM_NCHITTEST` makes the bar drag the window and answers
  `HTMAXBUTTON` over the green button, which is what Windows 11 needs for its Snap layouts. DWM adds round corners and the shadow.
- **The green button, and a double click on the bar, is Windows' maximise**, so snapping, restoring and the taskbar know about it. Pulling the bar of a maximised
  window gives it its size back under the pointer (`pull_out`). A window that was maximised at the end is so again at the next start. F11 is the Mac's full screen.
- **The click that brings a window to the front also counts**, as on Windows. A Mac only activates the window.
- When a window comes to another monitor `compat/screens.m` says so; Darling does not, and pages went on with the first one's size.
- **A pulled edge follows the mouse at each refresh**, whatever the Mac side does. Its last picture stays at the top left until the next one comes, and what is
  new beside it gets the colour of its edge.
- Points are 1/96 inch times the monitor's scale; the backing scale factor follows the monitor (per monitor, version 2).
- Menus, tooltips and sheets never take the focus. A click elsewhere closes a menu.
- Ctrl is Command, Alt is Option, the Windows key is Control. Ctrl+Tab stays Control+Tab.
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
| a letter in a page, in the address bar | | 25 ms, 50 to 60 ms (now and then over 150) |
| film of 60 pictures/s, 1280x720 and 1920x1080 | | 60, 42 to 54 |
| something moving in a page, on a screen of 144 Hz | 54 pictures/s, 99 % within 65 ms | 72, 99 % within 15 ms |
| one notch of the wheel after another | jumps of 120 points, 8 a second | steps of 14 points, 68 to 72 a second |
| from a click on a tab to its page | 156 ms, at worst 207 | 112 ms, at worst 138 |
| Netflix at 1920x1040 while other programs keep the processor busy: a title's details opening, and closing again | 13, 26 to 27 pictures/s | 39 to 47, 33 to 38 |
| the same, from the click until the details are there; a card growing under the pointer | 4.1 to 4.5 s; 31 to 35 pictures/s | 2.1 to 2.7 s; 40 to 54 |
| the sidebar sliding in | 3 pictures | 15 to 18 pictures |
| an edge pulled at 700 points/s: the frame is behind by, and moves in | 16 to 18 points, a seventh of the refreshes | 3 points, nearly every refresh |
| the same, sizes of the content a second: start page, BBC | 2 to 4, 7 | 3 to 6, 10 to 19 |

- What waits most while a page loads is WebKit's page process itself (scripts, layout), then painting in the GPU process, which uses the processor.
- An open page costs nothing unless something on it moves. Then each picture is drawn by OpenGL as a whole and read back.
- Films of 1920x1080 at 60: the processor decodes them, and that leaves little room when other programs are busy.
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
- Many tabs: the inside of each tab's button is solved by itself and only when it changed ("islands" in `scripts/build-layout.sh`; `SOW_WHOLE=1` turns it off, to compare).
  With 20 tabs a switch takes 0.19 s instead of 0.36, and the longest pause for a new tab is 0.45 s instead of 0.59. `SOW_UI=1` and `objects` (`compat/uitest.m`) count what is alive.
- Scaled pictures are painted by `compat/scaling.m`. Darling's own code read past the right edge of the picture, which ended the graphics process with several heavy pages open; it was also four times slower.
- A page whose kept connection turns out to be gone is asked for again (`compat/retries.m`; `SOW_RETRIES=1` tells of it).
- A layer that a script moves or scales keeps its picture until it rests (`compat/moving.m`). WebKit repaints a layer when the part of a point it is off the screen's grid changes, which is
  every step of a pop-up whose script sets `left` to a fraction: 100 to 200 ms of painting each time. Real changes in the layer are painted at once, as before.
- Pictures, groups, boxes in a clip and box shadows are painted by `compat/blits.m` and `compat/painting.m` in whole rows with Darling's own arithmetic, about eight times faster for pictures.
  `tests/smooth/painting.html` and `moving-parts.html` show many kinds of drawing on a page that stands still: screenshots before and after a change must be equal.
- `python native\tests\smooth.py cards` measures a page of films: a card that grows, its details opening and closing (`tests/smooth/cards.html`).
- Shadows of letters are painted in a small part of a kept picture (`compat/painting.m`): Netflix has hundreds of words with one.
- Pulling the edge of the start page: each size costs about 125 to 170 ms, more than half of it the constraint solver, which lays out the whole window about three times
  (320 views, 1650 constraints, 17 ms each time; two constraints of Safari's contradict each other, so it begins from nothing every time).

## Known gaps

- Starting a program suspended, SIGSTOP and SIGCONT. Futexes and locks in memory shared by several processes wake only the own process.
- `O_NONBLOCK` is kept for each process, not for each open file. Changing the user (setuid, `RESETIDS`) has no effect: programs of the user
  run as 501, services as 0, and every file seems to belong to 501.
- Sockets: no control messages (`IP_PKTINFO`), no routing or kernel-control sockets.
- `/proc` has only what Darling reads so far; Linux libraries that Darling insists on (X11, EGL) are replaced by empty ones.
- File locks always succeed; watching files never reports a change.
- AVX registers survive signals; AVX-512 ones do not.
- A system call may clear the upper halves of AVX registers. Compiled code never relies on them across a call.
- A fault while a thread's Mac stack is full ends the program: Windows needs room on it for its record.
- Now and then Windows has put something at the one address that must be free (the commpage, `0x7fffffe00000`). cider says so; run it again.
- Windows: no drag and drop, no input method window (composed text arrives when it is finished), the clipboard has text,
  formatted text, links and pictures but no files,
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
