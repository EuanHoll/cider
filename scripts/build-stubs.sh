#!/bin/bash
# Compares Safari's imports with Darling and (re)builds the stub libraries.
# Usage: build-stubs.sh <work dir with need.json>
set -eo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
. "$HERE/scripts/darling.sh"
W=${1:-$HOME/safari-work}
/opt/darling/bin/darling shutdown 2>/dev/null || true # Darling only sees library changes after a restart
python3 -I "$HERE/tools/compare.py" $R "$W/need.json" "$W/missing.json" >"$W/compare.txt"
head -2 "$W/compare.txt"
P=${DPREFIX:-$HOME/.darling}
python3 -I "$HERE/tools/softlinks.py" "$P/Applications/Safari Technology Preview.app" $R >"$W/softlinks.json"
python3 -I "$HERE/tools/softframeworks.py" "$P/Applications/Safari Technology Preview.app" $R >"$W/softfw.json"
python3 -I "$HERE/tools/stubgen.py" $R "$W/need.json" "$W/missing.json" "$W/softlinks.json" "$W/softfw.json" \
    "${DPREFIX:-$HOME/.darling}" /root/build
# the wrapped SwiftUI is Darling's again now; use the optimised one if this prefix did
[ ! -e "$P/System/Library/Frameworks/SwiftUI.framework/Versions/A/SwiftU~.slow" ] ||
    PREFIX=$P bash "$HERE/scripts/build-swiftui.sh" install
