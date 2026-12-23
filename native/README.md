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
| `window.py` (by itself) | AppKit: a window with drawing, text, controls, menus, sheets, mouse, keyboard, clipboard, resizing, zoom, full screen |
| `objc` | Objective-C classes and exceptions, CoreFoundation, Foundation: collections, formatters, run loop, operations |
| `jsc` | Safari's own unmodified JavaScript shell: JIT, garbage collector, WebAssembly, threads, Intl (milestone 3) |
| `spawn`, `fork`, `share` | several processes: posix_spawn, fork, exec, wait, ports and shared memory passed on, Unix sockets, POSIX semaphores |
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
    wsl -d safari-on-windows -u root -- bash native/scripts/build-tests.sh   # the test programs -> native\tests\bin
    native\build.cmd                                                         # Visual Studio 2022 -> native\Safari.exe, native\build\cider.exe, ciderserver.exe

After a change in `compat/`, `media/`, `text/` or `codecs/`: `DPREFIX=$PWD/native/root` in front of the matching `scripts/build-*.sh`. After one in
`tools/` or `stubs/`: `native/scripts/get-stubs.sh`. Neither touches a Darling that is running.

    python native\tests\run.py            # every test once; `run.py 20 threads mach` runs two of them 20 times
    native\build\cider.exe native\tests\bin\hello

`cider [--instance name] [--root folder] [--folder folder] [--env NAME=VALUE]... program [arguments]`. The program is a path inside
the root, or a Windows path. `--folder` shows a Windows folder to it as `/Volumes/win`; a program given by its Windows
path gets its own folder there. By itself a program gets a small Mac system of its own, which ends with it. `--instance name`
joins the one of that name and starts it when needed, with launchd and all its services; `cider --instance name stop` ends it.
Its log is `root/private/var/log/cider.log`. For debugging: `CIDER_TRACE=1` (every call; 2 adds XNU's log), `CIDER_FAULTS=1`
(faults the program handles itself), `CIDER_DUMP=10` (all call stacks after 10 seconds).
An instance and its services keep the settings that it was started with.

### Safari

Double-click `native\Safari.exe` (it needs `native\root` and `native\build` beside it), or give it an address: `Safari.exe https://www.wikipedia.org`.
It shows "Starting Safari…" until the window is there and stops the Mac system when the last window is closed. A second start brings the first
window to the front. What Safari says goes to `build\safari.log`. `--keep` leaves the Mac system up, which saves 1 to 3 seconds at the next start.

- **The Mac's menu bar** is hidden above the toolbar. The small grey handle at the top centre brings it out: rest the pointer on it. It is part of
  the window and moves with it. The rest of the top edge resizes and moves the window as usual, without the menus.
- **Keys**: Ctrl is Command, Alt is Option, the Windows key is Control. Ctrl+T, Ctrl+L, Ctrl+F, Ctrl+, and so on.
- `tests/safari.py` drives Safari in the background and takes pictures.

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
- Shared mappings are real Windows sections. Private file mappings are copies (code has to be changed anyway).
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

Darling's AppKit is unchanged. It looks for its window system in `Resources/Backends`, so `build-appkit.sh` puts ours there, one for
CoreGraphics and one for AppKit, in place of X11 and Wayland:

    AppKit <- appkit/AppKit.m         NSDisplay and window class, title bar, drawing into a bitmap in memory
    CoreGraphics <- appkit/CoreGraphics.m    connection, window-server windows, screens, pointer, keyboard, clipboard
    ------------------------------    one call, window_call(operation, arguments); src/window.h lists the operations
    cider: src/window.cpp          one thread owns all Win32 windows; events wait in a queue whose descriptor the run loop watches

- **No Windows title bar.** The window keeps Windows' own frame for resizing, but `WM_NCCALCSIZE` gives its top to the client area. AppKit draws the
  Mac bar there (28 points, the three buttons, their signs under the pointer). `WM_NCHITTEST` makes the bar drag the window and answers
  `HTMAXBUTTON` over the green button, which is what Windows 11 needs for its Snap layouts. DWM adds round corners and the shadow.
- **A zoomed Mac window is a maximised Windows window**, so snapping, restoring and the taskbar know about it.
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
- **From OpenGL to the window**: a finished picture is read back and blended with what AppKit has drawn, in `window.cpp`. Only the rows that changed
  are read and painted, and what an opaque layer covers is not drawn. An idle page costs about 3 % of one processor core, typing about 30 %.
- **Pages** go from WebKit's GPU process to Safari's as IOSurfaces: shared memory, whose name travels in a Mach message. Shared textures would save copies.

## Known gaps

- Starting a program suspended, SIGSTOP and SIGCONT. Futexes and locks in memory shared by several processes wake only the own process.
- `O_NONBLOCK` is kept for each process, not for each open file. Changing the user (setuid, `RESETIDS`) has no effect: programs of the user
  run as 501, services as 0, and every file seems to belong to 501.
- Sockets: no control messages (`IP_PKTINFO`), no routing or kernel-control sockets.
- `/proc` has only what Darling reads so far; Linux libraries that Darling insists on (X11, EGL) are replaced by empty ones.
- Each process has its own copy of the changed code, about 225 MB for a WebKit process, and needs 0.4 s to make it. A copy kept in a file and
  shared by all would save both. A page in a new web view takes 7 seconds from nothing, most of it dyld and Objective-C starting five processes.
- Extended attributes are not kept and file locks always succeed; watching files never reports a change.
- AVX registers survive signals; AVX-512 ones do not.
- A system call may clear the upper halves of AVX registers. Compiled code never relies on them across a call.
- A fault while a thread's Mac stack is full ends the program: Windows needs room on it for its record.
- Now and then Windows has put something at the one address that must be free (the commpage, `0x7fffffe00000`). cider says so; run it again.
- Windows: no drag and drop, no input method window (composed text arrives when it is finished), the clipboard has text only,
  and `requestUserAttention:` does nothing. While resizing, about one step in
  40 shows a black edge for less than a frame, as GDI windows do.
- Safari: the first window takes 4 to 10 seconds, each new page process some more. A second start with an address does not open that address. Letters
  typed within 0.3 seconds after Ctrl+F can be mixed up. The first click on a page after typing an address only closes the list. Colour emoji are
  empty boxes. A masked icon (`mask-image`) in a page is sometimes a filled square.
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
