# Status

Tested 2026-12-23 on Windows 11 with the native version (`Safari.exe`, no WSL): Safari Technology Preview 259 (macOS 26 build), Darling nightly
20261221-a187a99405. How it is built and its own gaps: [native/README.md](../native/README.md). Video and sound: [media.md](media.md).

## Works

- **Window:** the Mac look without Windows' title bar: toolbar, sidebar, Start Page, tabs, the Mac menus in a strip at the top. The free places of the
  toolbar move the window, a double click there enlarges it.
- **Many tabs and windows:** 40 light tabs at once, eight heavy sites side by side, tabs pulled to another place or out into a window of their own,
  pinned tabs, the overview with pictures of the tabs, private windows, windows that pages open, closing and quitting while pages load.
- **Browsing:** typing an address or a search, suggestions, links, Back and Forward, tabs, bookmarks, history (kept after a restart), the error page,
  copy and paste with Windows programs. `native/tests/session.py` visits 30 well-known sites for 15 minutes without a process that crashes.
  Sharing from a page by copy or e-mail, printing (the pages open as a PDF of pictures), logging in, sending files.
- **Text:** all scripts tried so far, also Arabic, Hebrew, Hindi and Thai (`tests/pages/scripts.html`), and emoji in colour. Web fonts, also as
  WOFF2: until 23 December none of them loaded, and pages came in replacement fonts. Pulling over text selects it.
- **Text in pictures** (Live Text), also in films paused in full screen: select, copy, look up. Windows reads it, on this computer.
- **Settings:** all 13 panes open; what was tried takes effect and is kept (search engine, full address, download folder, tabs).
  What needs an Apple app or account says that it isn't available.
- **Downloads:** into Windows' Downloads folder with Windows' mark "from the internet", or another folder, or asking for each. Stop and go on, also after
  a restart. The magnifying glass shows the file in Explorer.

## Known problems

- The page process is not sandboxed: a page that breaks out of WebKit has all the rights of your Windows account.
- Films with copy protection: Microsoft's PlayReady test film plays. Netflix plays: as Safari it is refused (it asks for Apple's FairPlay only), and Cider then shows that site Edge on Windows and begins the page again by itself. Other services were not tried. See [media.md](media.md).
- Video calls are off: WebRTC needs Apple's Network framework.
- Some sites turn Safari away or ask for a captcha, because a filter against robots does not know the connection's TLS library
  (theguardian.com: "Forbidden", the same as for `curl` with OpenSSL; nytimes.com: a check).
- Typing the address of a download leaves the page white.
- Settings: with the compact tab layout the toolbar is squeezed; "Hide IP address from trackers" isn't kept.
- iCloud, the Passwords app, sharing with other devices and Apple Pay are stubs. Safari cannot be made Windows' default browser yet, and nothing can be dragged between Safari and Windows programs (inside a page it works).
- Pulling the window's edge: the edge follows the mouse, the page trails it (bbc.com: 35-58 px behind, measured before the last changes), and the Start Page draws only 3 to 6 sizes a second.
- YouTube stands still once for about half a second shortly after the start.
- With 20 tabs open a new one takes 0.5 to 0.8 s until the window is quiet again, and closing 39 of 40 quickly about a minute. Most of it is building the
  Start Page and laying out the window.
- A page that asks before it is left (`beforeunload`) is not asked when another address is typed. After its question is answered with Escape the bar of progress stays.
- Closing the last tab but one can leave the page's scroll bar too short until the page is scrolled.
- Find on page shows no number of matches: Safari counts them, but the bar it chooses here has no place for it.
- Safari does not follow Windows' dark mode.
- Figma keeps five to six processor cores busy while one scrolls.

## How much of macOS is missing

Safari strictly needs 9,875 system symbols (counted per library). Darling exports 8,417 of them, 85%.
An exported symbol can still be an empty stub in Darling, so this overstates how much works.
Of the rest, SwiftUI is the largest group at over 500.

## SwiftUI is slow in Darling

`scripts/build-swiftui.sh` builds Darling's SwiftUI again, about 15 times faster at the small pictures in the list under the address field. Then
`build-swiftui.sh install` uses it and `build-swiftui.sh remove` goes back; the originals stay beside it as `*.slow`, and
`build-stubs.sh` keeps the choice. Stop Darling first. For `cider.exe`, use `PREFIX=.../native/root` in front of it, with Safari closed.

- Most of it is `build-swiftui.patch`: OpenAttributeGraph kept every value of every view in one linked list, from which nothing is
  ever removed, and walked it for each read and write.
- Darling gives no reason for `-Onone`; its pull request (darling-swift 51) only speaks of build time. `-O` with whole-module works, and
  is about a fifth faster by itself.
- Not done: OpenAttributeGraph still never frees the values of views that are gone.

## Findings

- All 53 binaries in the package contain x86-64 code, so an Intel or AMD PC needs no CPU emulation.
- The package brings its own WebKit, JavaScriptCore and Safari frameworks.
- Imports must be read from the chained-fixups table. The symbol table leaves thousands out.
- **Darling bug:** its loader makes `__DATA_CONST` read-only before libobjc has finished writing selector references
  there, which crashes in `fixupMethodList`. `tools/unlock_data_const.py` works around it by clearing a flag in our
  copy of Safari. The real fix belongs in Darling.
- Darling only notices files added to its prefix after `darling shutdown`.
