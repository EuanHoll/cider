# Cider

Runs Apple's current Safari on Windows 11. Not a lookalike: the real macOS app, without a Mac, a virtual machine or WSL.
Like Wine, but for the Mac, and the other way round.

![Safari on Windows, with Wikipedia's article about cider](docs/images/safari.png)

**[Download Cider Setup](https://github.com/EuanHoll/cider/releases/download/v1.0/Cider-Setup.exe)** ([what it is](https://cider.euanh.com)), or read on to build it yourself.

> [!WARNING]
> **This is a finished experiment, not a product.** There is one release and there will be no other: no fixes, no security updates, no support, and this repository is archived.
> Every hole found in Safari after December 2026 stays open here. Don't make it your everyday browser, and don't use it for banking or for passwords you care about.

## Credit comes first

It is shared so that others can learn from it and build on it. Forks are welcome. Whatever you do with it, give credit in this order:

1. **[Darling](https://www.darlinghq.org) and its creators.** Most of the code that runs here is theirs. Without it there would be no Cider.
2. **[Euan](https://euanh.com)**, for [Cider](https://github.com/EuanHoll/cider).
3. **Yourself**, for what you made of it.

If you pass on the code or a program made from it, this is a term of the [licence](LICENSE): keep the credit, in this order, in the code and where your program shows its credits. In articles, videos and posts it is a request.

## How it works

```
Safari Technology Preview 259 (Apple's x86-64 Mac build, from the user's own download)
  -> compat/, stubs/   what Darling does not have yet
    -> Darling         open-source macOS system libraries
      -> cider.exe     does the work of the Mac kernel with Windows' own calls
        -> Windows
```

Safari's own code runs as it is on the processor. Below it are [Darling](https://www.darlinghq.org)'s versions of Apple's system libraries, which normally run on Linux.
Cider replaces that Linux: `cider.exe` loads Mac programs and answers their system calls, `ciderserver.exe` runs Apple's open-source XNU Mach code for messages between processes, and
windows, graphics, sound, films, passkeys and the clipboard go to Windows' own functions.

- [docs/status.md](docs/status.md): what works, what doesn't, how it was measured
- [native/README.md](native/README.md): how the native part is put together, and the hard questions
- [docs/media.md](docs/media.md), [docs/calls.md](docs/calls.md), [docs/sandbox.md](docs/sandbox.md): films and sound, calls between browsers, how web pages are shut in
- [native/setup/README.md](native/setup/README.md): the setup program

**Works:** browsing, tabs, windows, bookmarks, history, downloads, settings, light and dark, passwords, passkeys through Windows Hello, YouTube, Netflix.
**Doesn't:** iCloud, Apple Pay, sharing with other devices, being Windows' default browser. Some things are slower than on a Mac.

## Installing

Run `Cider-Setup.exe`. It asks for Safari, which is not part of Cider, and links to three places that have the right version:

1. [Apple](https://secure-appldnld.apple.com/STP/142-81607-20261217-96e01198-321a-4189-b3fe-d0cac937b433/SafariTechnologyPreview.dmg), who delete old versions after some weeks
2. the [Internet Archive](https://archive.org/details/sucatalog_142-81606): Apple's update package with the same files (setup takes the `.warc.gz` as it is)
3. the [Wayback Machine](https://web.archive.org/web/20261218030003id_/https://secure-appldnld.apple.com/STP/142-81607-20261217-96e01198-321a-4189-b3fe-d0cac937b433/SafariTechnologyPreview.dmg), slow: the same file as Apple's, SHA-256 `05753d5f23bacf2d81dfb9383907f99422b4672f17ee8e0a1345eb2e5188d452`

Setup accepts only a package with Apple's signature. The program isn't signed, so Windows warns about it. No administrator is needed; everything goes to `%LOCALAPPDATA%\Cider`, and Windows' list of apps removes it again.
Apple's licence allows Safari Technology Preview only on Apple hardware. Whether you use it on a PC is your decision.

## Building it

Needs Windows 11 with WSL2, Git, about 20 GB of disk and 40 minutes (measured with 20 threads), and Visual Studio 2022 with "Desktop development with C++"
(MSVC x64, a Windows 11 SDK, "C++ CMake tools for Windows"). Tested with 17.14, MSVC 14.44, SDK 10.0.26100 and Ubuntu 26.04. The tests need Python 3 on Windows.
Get Safari's disk image as described above (the `.dmg`, not the `.warc.gz`). In PowerShell:

```powershell
git clone https://github.com/EuanHoll/cider.git
cd cider
wsl --install Ubuntu-26.04 --name safari-on-windows --no-launch
wsl -d safari-on-windows -u root
```

In that Linux shell, which starts in the same folder:

```bash
bash scripts/packages.sh              # compilers, and the libraries Darling needs
bash scripts/install_darling.sh       # Darling's build of 2026-12-21, from its server or from this repository's release
bash scripts/get-darling-source.sh    # its source at the same state, for the headers
bash scripts/setup.sh /mnt/c/path/to/SafariTechnologyPreview.dmg
bash native/scripts/get-root.sh
bash native/scripts/get-safari.sh all
bash scripts/build-swiftui.sh         # 7 to 10 minutes; JOBS=8 in front leaves processors free
PREFIX=native/root bash scripts/build-swiftui.sh install
bash native/scripts/build-xnu.sh
bash native/scripts/build-libs.sh
bash native/scripts/build-appkit.sh
bash native/scripts/build-ffmpeg.sh
bash native/scripts/build-sound.sh
bash native/scripts/build-tests.sh    # only for the tests
exit
```

Back in PowerShell:

```powershell
native\scripts\build-llvm.cmd         # 10 to 20 minutes; 8 files at once, or as many as JOBS says
native\build.cmd
native\Safari.exe
python native\tests\smoke.py          # uses Safari for half a minute, in the background
native\setup\pack.cmd C:\path\to\SafariTechnologyPreview.dmg   # makes native\build\one\Cider Setup.exe
```

What each step does: [native/README.md](native/README.md).

## What is where

| Folder | |
| --- | --- |
| `native/` | `cider.exe`, `ciderserver.exe`, `Safari.exe`, the setup program, and the windows and OpenGL for the Mac side |
| `compat/` | a library loaded into every program: fixes and additions to Darling's classes |
| `text/` | letters that join, reorder or combine, with HarfBuzz |
| `stubs/` | system libraries that Darling does not have. `tools/stubgen.py` generates the rest of each one |
| `media/`, `codecs/` | video, sound and picture formats, see [docs/media.md](docs/media.md) |
| `scripts/`, `tools/`, `tests/` | building and testing |
| `site/` | the page at cider.euanh.com |

Each source file begins with a line on what it is for. Good places to start reading:

- `native/src/main.cpp` loads a Mac program and starts it, `native/src/linux.cpp` answers its system calls. The map of all files is in [native/README.md](native/README.md#how-it-is-put-together).
- `native/src/server.cpp` starts and ends processes; `native/src/mach.cpp` passes messages between them.
- `compat/sow.h` and `compat/fixes.m` show how Darling's classes are changed without changing Darling.
- `media/films.m` is AVFoundation's player for Safari, `native/appkit/AppKit.m` where AppKit meets Windows.

A first version ran in WSL. The first commits have it (`Safari.cmd` and `desktop/`).

The history is shortened: about 660 commits, made from 22 to 25 December 2026, became six. Each one is the project as it was at that moment, with the licence added.

## If you build on it

- Never commit or share Apple's files. Everyone downloads Safari themselves.
- No disassembling Apple's code. Darling does not accept fixes derived from it. Reading import tables, logs and crash backtraces is how the gaps were found; check Darling's `AGENTS.md` before sending something upstream.
- A stub is a to-do marker. It logs `[gap]` when hit and does nothing useful.
- Formatting is done by tools: clang-format 21 for C, C++ and Objective-C, ruff for Python, prettier for the site and shfmt (`-i 4`) for shell scripts. Their settings are in the top folder.

## Licence

[GPLv3](LICENSE), like Darling, for what was written here, with the [credit above](#credit-comes-first) as an additional term (section 7b); parts from others keep theirs, listed in [native/setup/licences.md](native/setup/licences.md) and, for the site's fonts, [site/fonts.txt](site/fonts.txt). The first list also names an open question about
`ciderserver.exe`, which joins GPLv3 code with Apple's open-source XNU code (APSL 2.0), as Darling does.

Most of the code was written by Claude (Anthropic), directed and tested by a human.

Not made, approved or supported by Apple. Safari and macOS are Apple's trademarks. Not related to the Apple Music app that is also called Cider.
