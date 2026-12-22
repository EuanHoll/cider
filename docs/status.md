# Status

Tested 2026-12-22: Safari Technology Preview 259 (macOS 26 build), Darling nightly 20261221-a187a99405, Ubuntu 26.04 on WSL2.

## Works

- Safari's `jsc` passes `scripts/jsc-test.sh`, at JIT speed.
- All of Safari's code loads. It finishes launching and starts creating its first browser window.

## Blocked on

1. `BrowserViewController` sets up its web view, then throws: `Cannot remove an observer ... for the key path effectiveAppearance`.
   It comes from `-[WebViewController dealloc]`, so the controller is torn down during setup. Cause not known yet.
2. `Unable to load main nib file MainMenu`. The file is in the `NIBArchive` format; not yet confirmed that this is why.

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
