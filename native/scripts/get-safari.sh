#!/bin/bash
# Adds Safari's own files and this project's stub libraries to native/root, x86-64 code only (run inside WSL,
# once). They come from a Darling prefix that scripts/setup.sh prepared; the prefix is only read. Never commit
# the result.
# Usage: get-safari.sh [framework...|all]  (default: only JavaScriptCore, which is enough for jsc; all: the
# whole app)
set -e
P=${DPREFIX:-/root/.darling}
D=${DARLING_ROOT:-/opt/darling/libexec/darling}
DST=$(cd "$(dirname "$0")/.." && pwd)/root
thin() {
    mkdir -p "$(dirname "$2")"
    if [ -L "$1" ]; then
        rm -f "$2"
        cp -P "$1" "$2"
    elif [ "$(head -c4 "$1" | xxd -p)" = cafebabe ]; then
        llvm-lipo "$1" -thin x86_64 -output /tmp/thin.$$ && cp /tmp/thin.$$ "$2"
    else
        cp "$1" "$2"
    fi
}
cd "$P"
find usr/lib usr/local System -type f -o -type l -path '*.framework/*' | while IFS= read -r f; do
    [ -L "$f" ] && { [ -L "$D/$f" ] && continue; } || cmp -s "$f" "$D/$f" && continue
    thin "$P/$f" "$DST/$f"
    echo "$f"
done | tee /tmp/stubs.$$ | wc -l
A="Applications/Safari Technology Preview.app/Contents"
# thinned here first: many small writes to a Windows drive are slow
if [ "$1" = all ]; then
    T=$(mktemp -d)
    cp -a "$P/$A" "$T/Contents"
    find "$T/Contents" -type f -size +4k -print0 | xargs -0 -P "$(nproc)" -n 20 bash \
        -c 'for f; do [ "$(head -c4 "$f" | xxd -p)" = cafebabe ] && llvm-lipo "$f" -thin x86_64 -output "$f.thin" 2>/dev/null && cat "$f.thin" > "$f" && rm -f "$f.thin"; done; true' \
        _
    mkdir -p "$DST/$A"
    cp -a --no-preserve=ownership "$T/Contents/." "$DST/$A/"
    du -sh "$T"
    rm -rf "$T"
else
    for f in "${@:-JavaScriptCore}"; do
        find "$A/Frameworks/$f.framework" \( -type f -o -type l \) | while IFS= read -r x; do
            thin "$P/$x" "$DST/$x"
        done
    done
fi
rm -f /tmp/thin.$$ /tmp/stubs.$$
