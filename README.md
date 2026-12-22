# safari-on-windows

Running Apple's current Safari on Windows. Not a lookalike: the real macOS app.

```
Safari Technology Preview (Apple's x86-64 Mac build)
  -> Darling (open-source macOS system libraries)
    -> Linux in WSL2            <- phase 2 replaces this layer
      -> Windows
```

**Status:** Safari does not open a window yet. Its JavaScript engine works. See [docs/status.md](docs/status.md).

## Plan

1. Get Safari browsing on Darling in WSL2.
2. Port Darling's low-level layer to Windows, removing Linux.

## Setup

Needs WSL2. In PowerShell:

```powershell
wsl --install Ubuntu-26.04 --name safari-on-windows --no-launch
wsl -d safari-on-windows -u root
```

Then in that shell, from this repo's folder under `/mnt`:

```bash
apt update && apt install -y curl python3 xz-utils 7zip libarchive-tools clang lld llvm xvfb x11-utils imagemagick
# also install Darling's libraries: https://docs.darlinghq.org/build-instructions.html
bash scripts/install_darling.sh darling-20261221-a187a99405   # nightlies are kept for about 7 days
bash scripts/setup.sh /path/to/SafariTechnologyPreview.dmg    # macOS 26 build, from developer.apple.com/safari/resources
bash scripts/jsc-test.sh
bash scripts/launch-test.sh 20 /tmp/safari.png
```

`launch-test.sh` runs Safari on a virtual display and prints its windows, its log, the stubs it hit and a backtrace if it crashed.

## Rules

- Never commit or share Apple's files. Everyone downloads Safari from Apple. Its licence limits use to Apple hardware.
- No disassembling Apple's code. Darling does not accept fixes derived from it, and we want to send fixes upstream.
  Reading import tables, logs and crash backtraces is how we find gaps; check Darling's `AGENTS.md` before upstreaming.
- A stub is a to-do marker. It logs `[gap]` when hit and does nothing useful.
