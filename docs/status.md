# Status

Tested 2026-12-24 on Windows 11 with `Safari.exe`: Safari Technology Preview 259 (macOS 26 build), Darling nightly
20261221-a187a99405. How it is built and its own gaps: [native/README.md](../native/README.md). Video and sound: [media.md](media.md).

## Works

- **Windows' keys:** Ctrl with the arrows, Backspace and Delete by words, Ctrl+Home and End, Ctrl+Page Up and Down for the tabs, Alt+Left and Right, F5, F11.
- **Window:** the Mac look without Windows' title bar: toolbar, sidebar, Start Page, tabs, the Mac menus in a strip at the top. The free places of the
  toolbar move the window, a double click there enlarges it.
- **Many tabs and windows:** 40 light tabs at once, eight heavy sites side by side, tabs pulled to another place or out into a window of their own,
  pinned tabs, the overview with pictures of the tabs, private windows, windows that pages open, closing and quitting while pages load.
- **Checks for humans:** hCaptcha, reCAPTCHA and Cloudflare's Turnstile appear and take a click (tried with the test keys their makers publish for
  that). Cider never answers one itself, and a site can still decide that it doesn't trust the browser. theguardian.com and nytimes.com, which refused
  Safari here before, open.
- **Browsing:** typing an address or a search, suggestions, links, Back and Forward, tabs, bookmarks, history (kept after a restart), the error page,
  copy and paste with Windows programs. `native/tests/session.py` visits 30 well-known sites for 15 minutes without a process that crashes.
  Sharing from a page by copy or e-mail, printing (the pages open as a PDF of pictures), logging in, sending files.
- **Text:** all scripts tried so far, also Arabic, Hebrew, Hindi and Thai (`tests/pages/scripts.html`), and emoji in colour. Web fonts, also as
  WOFF2: until 23 December none of them loaded, and pages came in replacement fonts. Pulling over text selects it.
- **Text in pictures** (Live Text), also in films paused in full screen: select, copy, look up. Windows reads it, on this computer.
- **Settings:** all 13 panes open; what was tried takes effect and is kept (search engine, full address, download folder, tabs).
  What needs an Apple app or account says that it isn't available.
  The sheet for a new profile, the Privacy Report, Reader, Share, tab groups and the page menu show and work.
- **Light and dark:** Safari and the pages follow Windows' setting, also while Safari is open. Pages without a dark look of their own can get one: Safari
  offers that in the dark (Adaptive Dark Mode), and it works.
- **Calls between browsers** (WebRTC): video, sound, data, camera and microphone after Safari's question, showing a window or a screen that is picked in
  Windows' own list; tested with stand-ins for the devices. See [calls.md](calls.md).
- **Passkeys:** through Windows Hello, a security key or a phone; Windows keeps the keys. They are not offered in a text field.
- **Sending files:** through Windows' file dialog, also large ones.
- **Pages and pictures from your own disk:** drop them on the window, or type or paste where they are (`C:\Users\...\page.html`). A page may read what is in its folder, nothing else.
- **Passwords:** Safari offers to save them, fills them in, asks to update them when they change, and makes up strong ones for a new account. Windows locks the list for your Windows account
  (`Library/Keychains/Passwords.cider` in Cider's home folder). Settings › Passwords shows them: search, copy, delete.
- **Reader, tool tips, picture in picture:** as on a Mac. A film in the small window has its own back, play and close, and stays when you change tabs.
- **Downloads:** into Windows' Downloads folder with Windows' mark "from the internet", or another folder, or asking for each. Stop and go on, also after
  a restart. The magnifying glass shows the file in Explorer.

## Known problems

- The processes for pages and for the network are shut in: they open none of your files and start no programs. The one for graphics is not yet, unless you ask for it, and nobody else has examined this young work. See [sandbox.md](sandbox.md). In WSL nothing is shut in.
- Films with copy protection: Microsoft's PlayReady test film plays. Netflix plays: as Safari it is refused (it asks for Apple's FairPlay only), and Cider then shows that site Edge on Windows and begins the page again by itself. Prime Video, Disney+ and others were not tried. See [media.md](media.md).
- Calls between browsers were never tried with a real camera, microphone or screen, only with stand-ins, and no service (Meet, Teams, Discord) was tried. Limits: [calls.md](calls.md).
- "Hide IP address from trackers" is not Apple's: a Mac sends such requests through Apple's relay, Cider does not send them at all. So a few adverts, embedded posts or payment buttons can be missing while it is on; "Reload and Show IP Address" in the View menu lets one page load them. A tracker behind the site's own address is not seen. It is off until you turn it on.
- iCloud, passkeys in text fields, sharing with other devices and Apple Pay are stubs. Safari cannot be made Windows' default browser yet.
- Pulling the window's edge quickly (700 px/s): with a page like bbc.com edge and page move together, 35 to 38 times a second and 24 to 28 px behind the mouse. The Start Page needs about 45 ms for each size: there the edge follows the mouse and the contents trail it by 24 to 60 px, 14 to 21 sizes a second. On a busy PC more pages behave like the Start Page.
- YouTube: in about one start of ten the picture stands still for up to 1.5 s, a second after the start, while the sound goes on. The others have no pause any more. See [media.md](media.md).
- Closing 39 of 40 tabs quickly takes 2 s on a quiet PC and 4 to 6 s on a busy one, during which Safari stands still; the settings window opens in 0.2 to 0.4 s, and the find bar takes 0.3 s. The first opening of a panel after the start takes up to 0.3 s, on a busy PC 0.75.
- Twitch: right after the start its front page ends in grey boxes until the next rows have come; the wheel can do nothing there for up to a second. In a run of 4 minutes 146 of 14421 pictures were dropped; why is not known.
- figma.com keeps two to three processor cores busy while one scrolls, and up to one and a half when nothing moves in view: its own animations go on out of sight. Moving the sheet of a Figma file gives 40 to 46 pictures a second.
- A blurred picture (`filter: blur`) that lies over the border of two of a page's tiles has a light line there: each tile is blurred for itself.
- An address typed and sent within a few seconds of the start was now and then not opened (about one start in twenty on a busy PC). It has not come back in 22 starts since, but no cause was found.
- Passwords: "Open Passwords" in the list under a field does nothing (there is no such app here; Settings › Passwords has the list), and Windows Hello is not asked before a password is filled in.

Safari's own behaviour, not a fault here: it does not ask "Leave this page?" when another address is typed, and its bar of progress stays after
"Stay on Page".

## How much of macOS is missing

Safari strictly needs 9,875 system symbols (counted per library). Darling exports 8,417 of them, 85%.
An exported symbol can still be an empty stub in Darling, so this overstates how much works.
Of the rest, SwiftUI is the largest group at over 500.

## Safari's interface and SwiftUI

Safari's interface is AppKit nearly everywhere. Of its windows, panels, menus, settings and the start page only two things use SwiftUI: the small pictures in the list under the
address field, which are plain views of ours now (`compat/listicons.m`), and a line above the Passwords pane. The other SwiftUI views in the package belong to what doesn't exist here
(the Passwords app's windows, the desktop widget, the banner about the default browser). The time went into Darling's AppKit: layout, drawing things again, waiting for launchd.
native/README.md, "Speed", says what was done about it, and `native/tests/interface.py` measures it.

Darling's SwiftUI is slow all the same. `scripts/build-swiftui.sh` builds it again, about 15 times faster at small views. Then
`build-swiftui.sh install` uses it and `build-swiftui.sh remove` goes back; the originals stay beside it as `*.slow`, and
`build-stubs.sh` keeps the choice. Stop Darling first. For `cider.exe`, use `PREFIX=.../native/root` in front of it, with Safari closed.

- Most of it is `build-swiftui.patch`: OpenAttributeGraph kept every value of every view in one linked list, from which nothing is
  ever removed, and walked it for each read and write.
- Darling gives no reason for `-Onone`; its pull request (darling-swift 51) only speaks of build time. `-O` with whole-module works, and
  is about a fifth faster by itself.
- Not done: OpenAttributeGraph still never frees the values of views that are gone. With one small SwiftUI view left in use that costs nothing worth the risk.

## Findings

- All 53 binaries in the package contain x86-64 code, so an Intel or AMD PC needs no CPU emulation.
- The package brings its own WebKit, JavaScriptCore and Safari frameworks.
- Imports must be read from the chained-fixups table. The symbol table leaves thousands out.
- **Darling bug:** its loader makes `__DATA_CONST` read-only before libobjc has finished writing selector references
  there, which crashes in `fixupMethodList`. `tools/unlock_data_const.py` works around it by clearing a flag in our
  copy of Safari. The real fix belongs in Darling.
- Darling only notices files added to its prefix after `darling shutdown`.
