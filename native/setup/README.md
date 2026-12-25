# Cider Setup

`Cider Setup.exe` puts Cider and the user's own copy of Safari on a plain Windows 11 PC. It needs no WSL, compiler, Python or administrator.
Cider contains nothing from Apple's package. The user downloads Safari and chooses the file in the window, or drops it there. The first page links to three places
(`safari-links.txt`), and every file from there goes through the same checks:

| Place | File | |
| --- | --- | --- |
| Apple | `SafariTechnologyPreview.dmg` | Apple deletes old releases after some weeks |
| [Internet Archive](https://archive.org/details/sucatalog_142-81606) | `SafariAuto-...-00000.warc.gz` | Apple's update package for the same build, in a web archive. Fast. All 813 files of Safari are the same as in the image |
| Wayback Machine | the image | the same bytes as Apple's, but slow |

## What it does

1. Reads the disk image (`dmg.cpp`: UDIF, with APFS or HFS+ inside) or the web archive (`unpack.cpp`: WARC) and the package in it (`pkg.cpp`: xar).
2. Checks the package: every checksum, and Apple's signature up to Apple's root certificate, which is built in. A changed package is refused.
3. Warns if this is not the Safari that the stub libraries were made for. That one is in `made-for.txt`: Safari Technology Preview 259 for macOS 26 (21627.1.11.19.6).
4. Shows Apple's licence from the package. The update package has none beside Safari, so there it is the one that Safari brings along (an older edition of the same terms).
5. Unpacks Cider's Mac files (`mac.cpio.xz`, behind the program in the same file) and Safari (`unpack.cpp`, `install.cpp`). It keeps only the x86-64 part of each program and makes the same changes as `tools/unlock_data_const.py` and `tools/service_env.py`.
6. Makes the icon from Safari's own and gives it to `Safari.exe`, which comes with Cider's logo (`logo/`; Apple's icon is in no package). Makes the shortcuts "Safari" on the desktop and in the Start menu (the page with the licence asks about each; installing again keeps what is there), and an entry in Windows' list of apps.

All goes to `%LOCALAPPDATA%\Cider`. New files are first put into `Cider\unfinished`; only renaming follows, and it is undone if a step fails. Cancelling leaves nothing.
Installing again replaces Cider and Safari but keeps the Safari profile (`Cider\root\Users`). Removing asks whether to keep it.

The download is treated as untrusted. Sizes and offsets are checked, and names or links that lead out of Safari's folder are refused.

Options: `"Cider Setup.exe" [image] [--folder <where to>] [--uninstall] [--test <folder>]`. With `--test`, that folder stands in for the desktop, the Start menu and the place in the registry.

## Making the package

`setup\pack.cmd <SafariTechnologyPreview.dmg>` makes `build\one\Cider Setup.exe`, the one file to give to others (about 200 MB), and `build\dist`, the same as a folder; `one-file.py` joins them. It is the last step of [Building it](../../README.md#building-it) and needs the ones before.
Apple's image is only read: its programs name the symbols that the stubs must have, and its files are compared with ours at the end.

`check.py` stops the package if it has a file of Apple's (by name and by SHA-256: whole, x86-64 only, or with our changes), a home folder, a log, or the name of the Windows user who made it.
Sixteen small pictures and pages of Darling's WebKit are the same as in Apple's package. They are open source, but left out too, so that the check needs no exceptions. Safari brings its own.

`licences.md` lists every part with its licence. Read its last section before you publish a package of your own: two licences meet in `ciderserver.exe`.

## Tests

    python tests\setup.py bad                      made-up bad packages, names, links, property lists
    python tests\setup.py damaged <image>          the real image or web archive, cut off or changed
    python tests\setup.py fuzz <image>             many changed copies; nothing may crash
    python tests\setup.py window <image> [root]    the window: errors, cancel, install, start Safari, remove (build\test\setup)
    python tests\setup.py all <image> [root]       all of it

`CIDER_SETUP=build\dist\Cider Setup.exe` tries the window with the folder instead of the one file.

`root` is a folder made by `native/scripts/get-root.sh` and `get-safari.sh`; Safari's files must be the same as there. Windows stay in the background; pictures of them are in `build\test\pictures`.

## Not done

- The programs are not signed, so Windows SmartScreen warns about a download.
- HFS+ files in more than eight pieces are read, but no real image with one was at hand to test it.
