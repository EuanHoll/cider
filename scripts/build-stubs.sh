#!/bin/bash
# Compare Safari's imports with Darling and (re)build the stub libraries. Usage: build-stubs.sh <work dir with need.json>
set -eo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd); D=/opt/darling/libexec/darling; W=${1:-$HOME/safari-work}
/opt/darling/bin/darling shutdown 2>/dev/null || true   # Darling only sees library changes after a restart
python3 -I "$HERE/tools/compare.py" $D "$W/need.json" "$W/missing.json" >"$W/compare.txt"; head -2 "$W/compare.txt"
P=${DPREFIX:-$HOME/.darling}
python3 -I "$HERE/tools/softlinks.py" "$P/Applications/Safari Technology Preview.app" $D >"$W/softlinks.json"
python3 -I "$HERE/tools/softframeworks.py" "$P/Applications/Safari Technology Preview.app" $D >"$W/softfw.json"
python3 -I "$HERE/tools/stubgen.py" $D "$W/need.json" "$W/missing.json" "$W/softlinks.json" "$W/softfw.json" "${DPREFIX:-$HOME/.darling}" /root/build
