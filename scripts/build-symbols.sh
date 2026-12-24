#!/bin/bash
# Icons for Apple's SF Symbols, which are not ours to copy: the MIT-licensed Framework7 icons, which use nearly
# the same names.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
P=${DPREFIX:-$HOME/.darling}
W=$HOME/safari-work
V=5.0.5
O=$P/usr/local/share/safari-on-windows
mkdir -p "$W" "$O"
T=$W/framework7-icons-$V.tgz
[ -e "$T" ] || curl -fsSL "https://registry.npmjs.org/framework7-icons/-/framework7-icons-$V.tgz" -o "$T"
[ "$(openssl dgst -sha512 -binary "$T" | base64 -w0)" = \
    bvHMLyujV9TFuudehd3ORZ/EvNp19Ir3ckVzYAOf3MkLymHba/9oHLsgopCh0x5UsrYZUpkrE+fd7ggj5y4wRw== ] || {
        rm "$T"
        echo "the icon download is damaged"
        exit 1
    }
python3 -I "$HERE/tools/symbols.py" "$T" "$O/symbols.txt"
