#!/bin/bash
# Rebuilds the stub libraries (tools/stubgen.py, stubs/) for native/root and puts in those that changed. Run it
# inside WSL after either changes. Unlike scripts/build-stubs.sh it leaves the Darling installation and its
# running programs alone. Needs the lists that script makes (WORK).
set -e
cd "$(dirname "$0")/../.."
T=$PWD/native/root
O=${OBJ:-/root/native}
W=${WORK:-/root/safari-work}
mkdir -p "$O/stubs-prefix"
python3 -I tools/stubgen.py "${DARLING_ROOT:-/opt/darling/libexec/darling}" \
    "$W"/{need,missing,softlinks,softfw}.json "$O/stubs-prefix" "$O/stubs-build"
cd "$O/stubs-prefix"
find . -type f | while IFS= read -r f; do
    cmp -s "$f" "$T/$f" || {
        mkdir -p "$(dirname "$T/$f")"
        cp "$f" "$T/$f"
        echo "new ${f:2}"
    }
done
