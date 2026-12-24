# Cider

Runs macOS programs on Windows. Like Wine, but for the Mac, and the other way round.

The first goal is Apple's current Safari: not a lookalike, the real macOS app.

```
Safari Technology Preview (Apple's x86-64 Mac build)
  -> compat/, stubs/   what Darling does not have yet
    -> Darling         open-source macOS system libraries
      -> cider.exe     does the work of the Mac kernel with Windows' own calls
        -> Windows
```

**Status:** Safari opens a window, browses the web and shows its settings. See [docs/status.md](docs/status.md).

![Safari on Windows](docs/images/new-look.png)

> **Warning:** the native version shuts in the processes for pages and for the network, not yet the one for graphics ([docs/sandbox.md](docs/sandbox.md)), but this is young work that nobody else has examined: not the place for banking yet.
> In WSL nothing is shut in: a web page that breaks out of WebKit has all the rights of your account.
> Use it to try things out, not for passwords or banking.

## Two ways to run it

| | What is under Darling | Start | Use |
| --- | --- | --- | --- |
| **Native** | `cider.exe`, no WSL | `native\Safari.exe` | the goal, and where testing moves to |
| WSL | Linux in WSL2 | `Safari.cmd` | the first version; for comparing |

Mac code is compiled in WSL in both cases.

## Setup

This is for developers. For everyone else there is `Cider Setup.exe`, which needs only Windows 11 and your own download from Apple: [native/setup](native/setup/README.md).

Needs WSL2 and, for the native version, Visual Studio 2022. In PowerShell:

```powershell
wsl --install Ubuntu-26.04 --name safari-on-windows --no-launch
wsl -d safari-on-windows -u root
```

Then in that shell, from this repository's folder under `/mnt`:

```bash
apt update && apt install -y curl python3 xz-utils 7zip libarchive-tools clang lld llvm xvfb x11-utils imagemagick nasm meson ninja-build cmake
# also install Darling's libraries: https://docs.darlinghq.org/build-instructions.html
bash scripts/install_darling.sh darling-20261221-a187a99405   # nightlies are kept for about 7 days
# compat/ is compiled with the headers of Darling's source, expected in /root/src/darling (or set DARLING_SRC)
bash scripts/setup.sh /path/to/SafariTechnologyPreview.dmg    # macOS 26 build, from developer.apple.com/safari/resources
bash scripts/jsc-test.sh
bash scripts/launch-test.sh 20 /tmp/safari.png
```

`launch-test.sh` runs Safari on a virtual display and prints its windows, its log, the stubs it hit and a backtrace if it crashed.
`scripts/instance.sh` gives a test its own copy, so that several can run at once.

For the native version, go on with [native/README.md](native/README.md).

## What is where

| Folder | |
| --- | --- |
| `native/` | `cider.exe`, `ciderserver.exe`, `Safari.exe`, and the windows and OpenGL for the Mac side |
| `compat/` | a library loaded into every program: fixes and additions to Darling's classes |
| `text/` | letters that join, reorder or combine, with HarfBuzz |
| `stubs/` | system libraries that Darling does not have. `tools/stubgen.py` generates the rest of each one |
| `media/`, `codecs/` | video, sound and picture formats, see [docs/media.md](docs/media.md) |
| `scripts/`, `tools/` | building and testing |

## Rules

- Never commit or share Apple's files. Everyone downloads Safari from Apple. Its licence limits use to Apple hardware.
- No disassembling Apple's code. Darling does not accept fixes derived from it, and we want to send fixes upstream.
  Reading import tables, logs and crash backtraces is how we find gaps; check Darling's `AGENTS.md` before upstreaming.
- A stub is a to-do marker. It logs `[gap]` when hit and does nothing useful.
- Treat `native/` as GPLv3. Check how the licences combine (its README lists them) before giving anyone a build.

Not related to Apple, or to the Apple Music app that is also called Cider.
