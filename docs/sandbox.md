# The processes for the web in a box

On a Mac the processes that handle what comes from the web run in a sandbox. Darling's `sandbox_init` does nothing, so in Cider they had all the rights of
the Windows account. This page says who is shut in now, how, and what is still open. It is about the native version (`native/`); in WSL nothing is shut in.

| Process | Runs | Now |
|---|---|---|
| `com.apple.WebKit.WebContent` | the page: HTML, JavaScript, pictures | **shut in** |
| `com.apple.WebKit.Networking` | connections, cookies, cache, downloads | **shut in** |
| `com.apple.WebKit.GPU` | drawing, WebGL, films, sound | only with `CIDER_SANDBOX=page,network,graphics`, and less tightly |
| Safari itself, `launchd`, the Mac's services, `ciderserver.exe` | | not, as on the Mac (there some services are) |

`CIDER_SANDBOX=0` turns it off, `CIDER_SANDBOX=page,network` names who is shut in (that is the default; `page,network,graphics` is all three), `CIDER_SANDBOX_LOG=1` writes what was refused into `/private/var/log/cider.log`.

## What we protect against

A page finds a mistake in WebKit and runs machine code of its own in the page's process. It then has everything that this process has: every Windows
call, every handle, every request to `ciderserver.exe`. So a check inside the process is worth nothing; only Windows and the server can refuse.
(The process also refuses some things itself. That only makes the refusal tidy.)

What such a page could do before, all tried with `native/tests/sandbox.py --before`: read and write every file of the user, start programs, write the registry's list of what starts at
log-in, read and change the memory of the user's other programs and end them, look at the screen and the clipboard, have the user's secrets decrypted (DPAPI), connect to anything, among it the home network,
and on the Mac's side get other programs' task ports, define services, read Safari's cookies and history.

## How the page's process is shut in

As in Chromium (the ideas are from its sandbox design; no code was taken over):

- **Its token** has all groups and the user "for refusing only", no privileges, and as the one restricting entry the SID of nobody. Windows opens no file, registry key, device,
  pipe, process or named object for it. The integrity level is Untrusted, so it cannot write or send to anything of the user's even where that is open to all.
- **Its job** allows one process: it starts no programs. The process was also started with that ban.
- **win32k is off**: no windows, screen, clipboard, input, and none of that part of Windows' kernel, where many ways out of a sandbox were found.
- No extension DLLs, no DLLs from the network or marked as low; of the server's handles it inherits only the one for its log, which can only add at the end.
  Its Windows environment is a short list, because the user's may hold passwords. Code made at run time stays allowed: JavaScript and the Mac's loader need it.

Windows' own libraries need more rights than that while they load. So the main thread begins with a second token, and `cider.exe` gives it up (`box_enter`) before the first
instruction of a Mac program runs. The server then lowers the integrity level and remembers that this process is sealed.

**What it needs, it asks the server for.** `ciderserver.exe` knows who asks by the pipe and the shared memory, which program that is by how it was started, and looks at copies of the request:

- **Files** (`sandbox.cpp`): it may read the system's own files, which are the same in every copy of Safari, and what Safari or the network's process gave it a token for (WebKit's sandbox extensions, 128 bits of
  chance made by the server). The server opens the file first, asks Windows for the real name of what is open, and decides by that: links, `..`, short names, streams and capitals change nothing. It follows no Windows link and opens nothing on another computer.
  No process may make links, except the network's between files within its own cache.
- **Mach messages**: `launchd` answers it two calls, its own check-in and the look-up of five services (notifications, logs, fonts). Everything else that goes to `launchd` is thrown away. The check is where XNU's code
  sends (`patches/message-filter.patch`), after the port's name is looked up and with the kernel's copy, so nothing can be swapped in between.
- **The rest**: no `posix_spawn`, `fork`, `kill`, no `task_for_pid`, no list of the other processes with their arguments, no sockets to the internet, no connection to the Mac services' sockets, no pictures (IOSurfaces) or memory of others by number.

Because every question about a file is a message, the server notes what it answered about the system's files in a table that all shut-in processes read and none can write.

## What a taken-over page can still do

- **All that WebKit lets a page's process ask of Safari and of the other two processes.** They speak WebKit's own protocol with it and do not trust it, but a second mistake there leads further: into the network's
  process, which holds the cookies of all sites, or into the process for graphics, which takes drawing commands, films and WebGL from the page. The first is shut in too, so there it takes a third mistake to get at the user's files. **The process for graphics is not, unless you ask for it (below): a second mistake there has the whole Windows account.**
- **Data of its own site**, and of other sites that share its process: see the next section.
- **`ciderserver.exe`** runs with the user's rights and holds XNU's message code, written in C. A mistake in it leads out too. A page can also make it use much memory or keep some of its threads waiting: Safari would hang or end.
- Read the Mac system's files and Windows' fonts, and by that learn which version it runs on; see that a few folders exist; fill the log.
- Write where Safari gave it a token to write (`~/Library/WebKit/MediaKeys`). It could mark such a file as a link in the way Cider keeps the Mac's links; a program that is not shut in and later opens it would follow.
- Mistakes in Windows' kernel outside win32k, and what processors leak to other programs (Spectre).

So one mistake in WebKit no longer opens the whole account. It is not as tight as Safari on a Mac or Chrome on Windows: the box is new, nobody else has examined it, and the process for graphics is outside of it.

## Other processes

- **Network**: the same token, job and rules. The server opens each socket (only TCP and UDP) and hands it over, and tells it Windows' name servers and addresses, because Windows' network driver opens for nobody with such a token.
  It may read and write its cookies, its caches, the sites' databases (WebKit gives it tokens for these), its own folder for temporary files and each file of a download that Safari has chosen, and asks `launchd` for six services more
  (network settings, name service, certificates, trackers' list). Of a file that somebody chose for a page it may know the size before it takes the token, as on the Mac. **Taken over, it can** connect to anything, also in the home network, and read and send all sites'
  cookies and stored data: that is its work, and a Mac's sandbox does not keep it from that either. It cannot read the user's documents or the saved passwords (`~/Library/Keychains`, which none of the three may open), start programs or reach other processes.
- **Graphics**, only with `CIDER_SANDBOX=page,network,graphics`. Pages, WebGL, films and copy protection work with it here, but it was tried with one computer's graphics driver (NVIDIA), and cameras, microphones and Windows' list of windows to share, which this process opens for calls,
  were not tried in the box with real devices; so it is off until that is proven. How it is made: OpenGL and the decoders for films are Windows' drivers, which open files and devices while they run, so nobody's rights will not do (Chromium gives this process a weaker box as well). It has the rights that **every user of the computer** has
  and none that are only this user's: groups and user are for refusing only, the restricting entries are Everyone, Users and the log-on. Integrity is Low, it starts no programs, and it lives on a desktop of its own that nobody sees, where it finds no other program's windows and gets no
  picture of the screen; its job keeps it from the clipboard, from other programs' window handles and from Windows' settings. `ciderserver.exe` starts `ciderfilm.exe` (PlayReady) for it, once, and lets it put layers' names at `launchd`, which is how Safari finds a film.
  **Taken over, it can** see the pictures and films of all open pages, read what every user of the computer may read (Windows, installed programs, the computer's part of the registry, the names of the folders in `C:\Users`, and files on other drives where Windows lets every user read, as it does by default on `D:` and so on; Safari's own folders in Cider's root are closed to other users at start), connect to anything
  (it fetches films itself), and reach Windows' graphics drivers and win32k, where ways out of sandboxes were found before; and it can send what it likes to `ciderfilm.exe`, which is not shut in. It cannot read or write what is in the user's profile, the user's registry or other programs' memory.

## One process for each site?

What this build does, looked at with small sites on this computer (`127.0.0.1` and `localhost` are two sites for WebKit):

- Another page of the same site in the same tab stays in its process. **Going to another site in the same tab starts another process**, and the old one stays a while for the Back button. So does every new tab.
  This is WebKit's process swap, on by default as on the Mac.
- **A frame of another site (an advertisement, a video, a log-in) runs in the process of the page around it.** WebKit has a setting for that, Site Isolation, among Safari's feature flags. It is off in this Technology Preview as Apple ships it,
  and Cider leaves it so: it is unfinished. So a page that takes over its process can read what sites in its frames show and store.
- Safari also keeps one empty process ready for the next page.


## The test

`python native/tests/sandbox.py` (first `scripts/build-media-tests.sh attack`) puts a library (`tests/attack.c`) into the page's process that plays the attacker, with the Mac's calls and with Windows' own past them, and lists what works.
`--before` does it with nobody shut in, `--all` also shows what was refused. It touches only files that it made itself; it opens the clipboard but does not read it.

`python native/tests/files.py` checks the other half, that pages still can do what they should: web fonts, WebGL, sound, sending files from the file dialog, downloads with Windows' mark, storage that is there after a new start, printing. `python native/tests/storage.py` checks what sites store (localStorage, IndexedDB, Cache API, private files): there again after visits elsewhere and a new start, each site's for itself, gone when deleted.

## Calls

With pages and network shut in, calls between browsers work (`tests/webrtc.py`): the network's process gets its UDP sockets from the server, and the process for graphics opens camera and microphone after Safari has asked. A page's process can open neither itself, as Windows opens no device for it.

## What it costs

Measured on 24 December 2026 in turns, with nobody shut in and with the default (pages and network). Other programs were at work on the computer too, so only the big differences mean something:

- **Start**: no slower. The window shows after 1.7 to 1.8 s with nobody shut in and after 1.6 to 1.8 s with the default (two starts each, computer 40 % busy).
- **Going to another site** (a small page on this computer, a new process each time): 0.21 s until it shows with nobody shut in, 0.28 s with the default, on a computer that other programs kept half busy (ten times each, in turns; on a quiet one about 0.16 and 0.20 s). Before a request goes out, the network's process looks through the folders of all sites that ever stored something, and each look is a question to the server: once 48 for each such site, now 14. Folders' lists answer the rest (`from_list()` in `files.cpp`), for half a second at most and only until the process changes something; nothing is allowed by that which the server would refuse. So the more sites have stored something the longer it takes (43 sites here), and on a busy computer it can be 0.3 s more than with nobody shut in.
- **Pages from the internet**: no difference that stands out of the noise (example.com and bbc.com/news, four rounds in turns).
- **Films**: 24 new pictures a second with two and with three processes shut in.
- **Processor at the start**: 15 to 16 s in all processes together, 6 s after the window shows, with nobody shut in; 19 to 20 s with the default.
- **Processor**: `ciderserver.exe` does the opening of files for the others. For the BBC's page and four seconds after it: 2.6 s of processor time in it and 29.9 s in the others with nobody shut in, about 10.5 and 25.4 s with pages and network shut in.
