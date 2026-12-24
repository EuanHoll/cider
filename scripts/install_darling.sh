#!/bin/bash
# Install a Darling nightly into /opt/darling. Usage: install_darling.sh [build prefix]
# Darling keeps its nightlies for some days only. The one that this repository was made with (the default) is
# also in Cider's own release, and its checksums are here; any other is checked with the list beside it. MIRROR:
# another folder with the same files.
set -euo pipefail
KNOWN=darling-20261221-a187a99405
BUILD=${1:-$KNOWN}
DAY=$(cut -d- -f2 <<<"$BUILD")
SERVER=${SERVER:-https://objectstorage.eu-frankfurt-1.oraclecloud.com/n/frkl6trjljgg/b/darlinghq/o/nightly%2F$DAY%2F}
MIRROR=${MIRROR:-https://github.com/EuanHoll/cider/releases/download/v1.0/}
mkdir -p /var/cache/darling
cd /var/cache/darling
FILES="macho.tar.xz host-x86_64.tar.xz"
get() {
    local to=$BUILD-$1
    [ ! -s "$to" ] || return 0
    curl -fsSL --retry 2 -o "$to.new" "$SERVER$to" || curl -fsSL --retry 2 -o "$to.new" "$MIRROR$to" || {
        echo "neither Darling's server nor $MIRROR has $to"
        return 1
    }
    mv "$to.new" "$to"
}
get SHA256SUMS
P=
for f in $FILES; do
    get $f &
    P="$P $!"
done
for p in $P; do wait $p; done
if [ $BUILD = $KNOWN ]; then
    echo "161a0e9abbff85db2687f0ff735be29be033ccfc26876ee3e87f875be1cbc1b3  $BUILD-macho.tar.xz
fabf08eabea6bb88a5efe7179ea322e659030bcc7e36de1ff3158b7d795a185e  $BUILD-host-x86_64.tar.xz"
else
    grep -E 'macho|host-x86_64' "$BUILD-SHA256SUMS"
fi | sha256sum -c || {
    for f in SHA256SUMS $FILES; do rm -f "$BUILD-$f"; done
    echo "a download is damaged; try again"
    exit 1
}
for f in $FILES; do
    if tar -tJf "$BUILD-$f" | grep -vE '^(\./)?(opt/?|opt/darling(/.*)?)?$' | head -3 | grep .; then
        echo "unexpected paths in $f"
        exit 1
    fi
    tar -xJf "$BUILD-$f" -C / &
done
wait
du -sh /opt/darling
ls /opt/darling /opt/darling/bin
