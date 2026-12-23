# Status

Tested 2026-12-23: Safari Technology Preview 259 (macOS 26 build), Darling nightly 20261221-a187a99405, Ubuntu 26.04 on WSL2.
What the native version can do is in [native/README.md](../native/README.md).

## Works

- **Window:** the Mac look with toolbar, sidebar, Start Page, tabs, and the Mac menu bar at the top.
- **Browsing:** typing an address or a search, Google's suggestions, links, Back and Forward, new tabs, bookmarks, the error page.
- **Text:** all scripts tried so far, also Arabic, Hebrew, Hindi and Thai (`tests/pages/scripts.html`), with HarfBuzz.
- **Pictures, video and sound:** WebP, AVIF, MP4, WebM, YouTube's embedded player, Web Audio, WebGL; what does not is in [media.md](media.md).
- **Settings:** all panes; what is chosen takes effect and is kept. What needs an Apple app or account says that it isn't available.
- **Downloads:** into the folder chosen in the settings, or asking for each; the list with progress.
- **Engine:** `scripts/jsc-test.sh` passes, at JIT speed.

## Known problems

- The page process is not sandboxed.
- History is only kept until Safari quits.
- Emoji are drawn as empty boxes.
- The list under the address field sometimes keeps its old height.
- A download sometimes starts up to 10 seconds late: a message of WebKit's network process waits until the next one.
- Typing the address of a download leaves the page white.
- Settings: with the compact tab layout the toolbar is squeezed; "Hide IP address from trackers" isn't kept.
- Sharing, iCloud, passwords and Apple Pay are stubs.

## How much of macOS is missing

Safari strictly needs 9,875 system symbols (counted per library). Darling exports 8,417 of them, 85%.
An exported symbol can still be an empty stub in Darling, so this overstates how much works.
Of the rest, SwiftUI is the largest group at over 500.

## Findings

- All 53 binaries in the package contain x86-64 code, so an Intel or AMD PC needs no CPU emulation.
- The package brings its own WebKit, JavaScriptCore and Safari frameworks.
- Imports must be read from the chained-fixups table. The symbol table leaves thousands out.
- **Darling bug:** its loader makes `__DATA_CONST` read-only before libobjc has finished writing selector references
  there, which crashes in `fixupMethodList`. `tools/unlock_data_const.py` works around it by clearing a flag in our
  copy of Safari. The real fix belongs in Darling.
- Darling only notices files added to its prefix after `darling shutdown`.
