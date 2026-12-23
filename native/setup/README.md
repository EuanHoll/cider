# Cider Setup

`Cider Setup.exe` puts Cider and the user's own copy of Safari on a plain Windows 11 PC. It needs no WSL, compiler, Python or administrator.
Cider contains nothing from Apple's package. The user downloads `SafariTechnologyPreview.dmg` from Apple's page and chooses it in the window, or drops it there.

## What it does

1. Reads the disk image (`dmg.cpp`: UDIF, with APFS or HFS+ inside) and the package in it (`pkg.cpp`: xar).
2. Checks the package: every checksum, and Apple's signature up to Apple's root certificate, which is built in. A changed package is refused.
3. Warns if this is not the Safari that the stub libraries were made for. That one is in `files\made-for.txt`: Safari Technology Preview 259 for macOS 26 (21627.1.11.19.6).
4. Shows Apple's licence from the package.
5. Unpacks Cider's Mac files (`files\mac.cpio.xz`) and Safari (`unpack.cpp`, `install.cpp`). It keeps only the x86-64 part of each program and makes the same changes as `tools/unlock_data_const.py` and `tools/service_env.py`.
6. Makes the icon from Safari's own, the shortcuts "Safari" on the desktop and in the Start menu, and an entry in Windows' list of apps.

All goes to `%LOCALAPPDATA%\Cider`. New files are first put into `Cider\unfinished`; only renaming follows, and it is undone if a step fails. Cancelling leaves nothing.
Installing again replaces Cider and Safari but keeps the Safari profile (`Cider\root\Users`). Removing asks whether to keep it.

The download is treated as untrusted. Sizes and offsets are checked, and names or links that lead out of Safari's folder are refused.

Options: `"Cider Setup.exe" [image] [--folder <where to>] [--uninstall] [--test <folder>]`. With `--test`, that folder stands in for the desktop, the Start menu and the place in the registry.

## Making the package

`setup\pack.cmd <SafariTechnologyPreview.dmg>` makes `build\dist`, the folder to give to others. It needs WSL with Darling, Visual Studio, and once before it `build-xnu.sh` and `build-libs.sh`.
Apple's image is only read: its programs name the symbols that the stubs must have, and its files are compared with ours at the end.

`check.py` stops the package if it has a file of Apple's (by name and by SHA-256: whole, x86-64 only, or with our changes), a home folder, a log, or the name of the Windows user who made it.
Sixteen small pictures and pages of Darling's WebKit are the same as in Apple's package. They are open source, but left out too, so that the check needs no exceptions. Safari brings its own.

`licences.md` lists every part with its licence. **Read its last section before you publish a package**: whether `ciderserver.exe` may be given to others is not certain.

## Tests

    python tests\setup.py bad                      made-up bad packages, names, links, property lists
    python tests\setup.py damaged <image>          the real image, cut off or changed
    python tests\setup.py fuzz <image>             many changed copies; nothing may crash
    python tests\setup.py window <image> [root]    the window: errors, cancel, install, start Safari, remove (build\test\setup)
    python tests\setup.py all <image> [root]       all of it

`root` is a folder made by `scripts/get-root.sh` and `get-safari.sh`; Safari's files must be the same as there. Windows stay in the background; pictures of them are in `build\test\pictures`.

## Not done

- The programs are not signed, so Windows SmartScreen warns about a package that was downloaded.
- The first page links to the supported release on Apple's server (`safari-links.txt`), because Apple's own page only shows the newest one. Should Apple delete that file, a new package is needed.
- HFS+ files in more than eight pieces are read, but no real image with one was at hand to test it.
