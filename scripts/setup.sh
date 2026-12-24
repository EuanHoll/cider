#!/bin/bash
# Put Safari Technology Preview into a Darling prefix and build the stubs it needs.
# Usage (as root, in an Ubuntu 26.04 WSL distro with Darling in /opt/darling): setup.sh
# <SafariTechnologyPreview.dmg>
set -euo pipefail
# without the Windows folders, which are slow to search
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HERE=$(cd "$(dirname "$0")/.." && pwd)
DMG=$(realpath "$1")
export DPREFIX=${DPREFIX:-$HOME/.darling}
W=$HOME/safari-work
APP="$DPREFIX/Applications/Safari Technology Preview.app"
for c in 7z bsdtar clang ld64.lld llvm-lipo; do
    command -v $c >/dev/null || {
        echo "missing tool: $c (run scripts/packages.sh)"
        exit 1
    }
done
rm -rf "$W/unpack"
mkdir -p "$W/unpack"
7z x "$DMG" "-o$W/unpack" -y >/dev/null
bsdtar -xf "$W"/unpack/*.pkg -C "$W/unpack" SafariPackage.pkg/Payload
/opt/darling/bin/darling shell /usr/bin/true
/opt/darling/bin/darling shutdown
rm -rf "$APP"
bsdtar -xf "$W/unpack/SafariPackage.pkg/Payload" -C "$DPREFIX"
python3 -I "$HERE/tools/inventory.py" "$W/unpack/SafariPackage.pkg/Payload" "$W/bins.json" | head -3
python3 -I "$HERE/tools/needs.py" "$W/bins.json" "$W/need.json" | head -1
rm -rf "$W/unpack"
python3 -I "$HERE/tools/unlock_data_const.py" "$APP"
python3 -I "$HERE/tools/service_env.py" "$APP"
bash "$HERE/scripts/build-stubs.sh" "$W"
bash "$HERE/scripts/build-codecs.sh"
bash "$HERE/scripts/build-compat.sh"
bash "$HERE/scripts/build-symbols.sh"
bash "$HERE/scripts/fonts.sh"
bash "$HERE/scripts/build-text.sh"
