#!/bin/bash
# Darling's source, for its headers and the few files that are compiled anew: the commit that all this was made
# with, and of its 180 parts only
# those that the scripts read. Usage: get-darling-source.sh   into /root/src/darling, or DARLING_SRC. Safe to
# repeat.
# A part's commit and address stand in Darling's own tree, so this one commit fixes them all. (build-swiftui.sh
# fetches the parts for SwiftUI itself.)
set -euo pipefail
export GIT_LFS_SKIP_SMUDGE=1 GIT_TERMINAL_PROMPT=0
COMMIT=cda28ad6952f613f110c4432a7cdd05db414d945
HUB=${HUB:-https://github.com/darlinghq}
SRC=${DARLING_SRC:-/root/src/darling}
PARTS="IOKitUser Libinfo architecture cctools cfnetwork cocotron commoncrypto copyfile corefoundation dyld foundation icu libc libclosure libcxx libdispatch libiconv libmalloc libnotify libplatform
 libpthread libtrace libunwind libxpc metal objc4 security xnu zlib"
# parts of parts
WITHIN="corefoundation/submodules/swift-corelibs-foundation IOKitUser/darling/submodules/IOGraphics IOKitUser/darling/submodules/IOHIDFamily"
at() { # folder, address, commit: only that commit, without its history
    [ "$(git -C "$1" rev-parse -q --verify HEAD 2>/dev/null)" != "$3" ] || [ ! -e "$1/.git" ] || return 0
    mkdir -p "$1"
    git init -q "$1"
    for i in 1 2 3; do
        git -C "$1" fetch -q --depth 1 "$2" "$3" && break
        [ $i != 3 ] || {
            echo "cannot fetch $2 $3"
            return 1
        }
        sleep 3
    done
    git -C "$1" -c advice.detachedHead=false checkout -qf FETCH_HEAD
}
at "$SRC" "$HUB/darling.git" $COMMIT
export -f at
export HUB SRC
xargs -n 1 -P 8 bash \
    -euc 'd=src/external/$0; u=$(git -C "$SRC" config -f .gitmodules "submodule.$d.url"); at "$SRC/$d" "${u/#../$HUB}" "$(git -C "$SRC" rev-parse "HEAD:$d")"' \
    <<<"$PARTS"
xargs -n 1 -P 8 bash \
    -euc 'p=$SRC/src/external/${0%%/*}; d=${0#*/}; at "$p/$d" "$HUB/darling-${0##*/}.git" "$(git -C "$p" rev-parse "HEAD:$d")"' \
    <<<"$WITHIN"
echo "Darling's source: $(git -C "$SRC" rev-parse --short HEAD) with $(echo $PARTS $WITHIN | wc -w) parts," \
    "$(du -sm "$SRC" | cut -f1) MB"
