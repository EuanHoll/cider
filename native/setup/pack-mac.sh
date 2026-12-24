#!/bin/bash
# The Mac side of a package: collects what may be given to others into build/dist/mac.cpio.xz. Run by pack.cmd
# inside WSL.
# Usage: pack-mac.sh <SafariTechnologyPreview.dmg> [name that must not occur in it...]
# Apple's image is only read: which symbols Safari needs tells what the stubs must have, and its files are
# compared with ours at the end. Nothing of it goes into the package. Everything is made afresh from Darling's
# install and this repository, in a work folder of its own. No prefix or test root is read.
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
N=$(cd "$(dirname "$0")/.." && pwd)
H=$(dirname "$N")
W=${WORK:-/root/cider-setup}/pack
OUT=$N/build/dist/files
LIC=$N/build/dist/Licences
D=${DARLING_ROOT:-/opt/darling/libexec/darling}
export HOME=$W/home SRC=${DARLING_SRC:-/root/src/darling}
A="Applications/Safari Technology Preview.app"
M=$W/mac F=System/Library/Frameworks
[ -s "${1:-}" ] || {
    echo "usage: pack-mac.sh <SafariTechnologyPreview.dmg>"
    exit 1
}
mkdir -p "$W" "$OUT" "$LIC" "$HOME/safari-work"
exec 9>"$W/lock"
flock -n 9 || {
    echo "another pack-mac.sh is running"
    exit 1
}
step() { echo "$(date +%T) $*"; }
cat >"$W/thin" <<'T'
#!/bin/bash
for f; do
    [ "$(head -c4 "$f" | xxd -p)" = cafebabe ] && llvm-lipo "$f" -thin x86_64 -output "$f.thin" 2>/dev/null && {
        cat "$f.thin" >"$f" # keeps mode and owner
        rm -f "$f.thin"
    }
done
true
T
thin() { find "$1" -type f -size +4k -print0 | xargs -0 -P 8 -n 20 bash "$W/thin"; }

step "Apple's package, only to read"
sum=$(sha256sum "$1" | cut -d' ' -f1)
read -r _ link others < <(grep "^$sum " "$N/setup/safari-links.txt" | tr -d '\r') || true
[ -n "$link" ] || {
    echo "add this image's SHA-256 and its address at Apple to setup/safari-links.txt: $sum"
    exit 1
}
if [ "$(cat "$W/apple.sum" 2>/dev/null)" != "$sum" ]; then
    rm -rf "$W/apple.sum" "$W/apple" "$W/x"
    mkdir -p "$W/apple" "$W/x"
    7z x "$1" "-o$W/x" -y >/dev/null
    bsdtar -xf "$W"/x/*.pkg -C "$W/x" SafariPackage.pkg/Payload SafariPackage.pkg/PackageInfo
    bsdtar -xf "$W/x/SafariPackage.pkg/Payload" -C "$W/apple"
    python3 -I "$H/tools/inventory.py" "$W/x/SafariPackage.pkg/Payload" "$HOME/safari-work/bins.json" >/dev/null
    python3 -I "$H/tools/needs.py" "$HOME/safari-work/bins.json" "$W/need.json" >/dev/null
    grep -oP '<pkg-info [^>]*identifier="\K[^"]+' "$W/x/SafariPackage.pkg/PackageInfo" >"$W/version"
    grep -A1 CFBundleVersion "$W/apple/$A/Contents/version.plist" | grep -oP '<string>\K[^<]+' >>"$W/version"
    python3 -I "$N/setup/check.py" list "$W/apple" "$W/apple.list"
    rm -rf "$W/x"
    echo "$sum" >"$W/apple.sum"
fi

[ "$(curl -fsSI "$link" | tr -d '\r' | grep -i '^content-length:' | cut -d' ' -f2)" = "$(stat -Lc %s "$1")" ] ||
    echo "WARNING: Apple does not have this image at $link any more"
step "stubs and the compat library"
P=$W/prefix
rm -rf "$P"
mkdir -p "$P" "$W/stubs"
python3 -I "$H/tools/compare.py" "$D" "$W/need.json" "$W/missing.json" >"$W/compare.txt"
python3 -I "$H/tools/softlinks.py" "$W/apple/$A" "$D" >"$W/softlinks.json"
python3 -I "$H/tools/softframeworks.py" "$W/apple/$A" "$D" >"$W/softfw.json"
python3 -I "$H/tools/stubgen.py" "$D" "$W/need.json" "$W/missing.json" "$W/softlinks.json" "$W/softfw.json" \
    "$P" "$W/stubs"
# the quick SwiftUI, built before
mkdir -p "$P/usr/lib"
PREFIX=$P bash "$H/scripts/build-swiftui.sh" install
find "$P" -name '*.slow' -delete
# own work folders, so that nothing else is disturbed
export DPREFIX=$P MEDIA_OBJ=$W/media CODECS_BUILD=$W/codecs TEXT_BUILD=$W/text
mkdir -p "$W/codecs" "$W/text"
bash "$H/scripts/build-codecs.sh" &
A=$!
bash "$H/scripts/build-text.sh" &
B=$!
OBJ=$W/compat bash "$H/scripts/build-compat.sh"
bash "$H/scripts/build-symbols.sh"
wait $A
wait $B

step "Darling's libraries, x86-64 only"
if [ ! -e "$W/darling.done" ] || [ "$D/usr/lib/libSystem.B.dylib" -nt "$W/darling.done" ]; then
    rm -rf "$W/darling"
    cp -a "$D" "$W/darling"
    thin "$W/darling"
    touch "$W/darling.done"
fi
rm -rf "$M"
cp -al "$W/darling" "$M"
rm -rf "$M"/{proc,dev,Volumes}/* "$M"/Users "$M"/private/var/{log,tmp,folders}/* "$M"/private/tmp/*
mkdir -p "$M"/Volumes/SystemRoot/{etc,dev,tmp,usr/share} "$M"/private/{tmp,var/{log,tmp,folders}}
cp -rL /usr/share/zoneinfo "$M/Volumes/SystemRoot/usr/share/"
# Pictures and a page of open-source WebKit that Apple's package has as well. Safari uses its own; without ours
# the check below stays strict.
V=Versions/A
(
    cd "$M/$F/WebKit.framework/$V/Frameworks"
    rm -f WebKitLegacy.framework/$V/Resources/url_icon.tiff
    cd WebCore.framework/$V/Resources
    rm -f {northWestSouthEastResize,northEastSouthWestResize,northSouthResize,copy,move}Cursor.png \
        textAreaResizeCorner{,@2x}.png missingImage{,@2x,@3x}.png ListButtonArrow{,@2x}.png \
        ContentFilterBlockedPage.html linearSRGB.icc audio/Composite.wav
)
thin "$P"
cp -a --remove-destination "$P/." "$M/"

step "windows, OpenGL, image libraries, fonts"
for i in fontconfig avcodec pulse; do
    [ -e "$N/build/libs/lib$i.dylib" ] || {
        echo "run build-libs.sh, build-ffmpeg.sh and build-sound.sh first"
        exit 1
    }
done
said=$(bash "$N/scripts/build-appkit.sh" cg appkit gl stubs)
echo "$said"
[[ $said != *FAILED* ]] || exit 1
put() {
    local d="$M/$F/$1/Resources/Backends"
    rm -rf "$d"/{X11,Wayland}.backend
    install -D "$N/build/appkit/$2" "$d/Windows.backend/Contents/MacOS/Windows"
    install -D "$N/appkit/$2.plist" "$d/Windows.backend/Contents/Info.plist"
}
put CoreGraphics.framework/Versions/A CoreGraphics
put AppKit.framework/Versions/C AppKit
for i in "$N"/build/libs/*.dylib; do
    rm -f "$M/usr/lib/native/$(basename "$i")"
    cp "$i" "$M/usr/lib/native/"
done
mkdir -p "$M/System/Library/Fonts" "$M/private/etc/fonts/conf.d"
rm -f "$M/private/etc/fonts/fonts.conf"
cp "$N/appkit/fonts.conf" "$M/private/etc/fonts/"
# a Windows checkout
sed -i 's/\r$//' "$M/private/etc/fonts/fonts.conf" \
    "$M/$F"/{CoreGraphics.framework/Versions/A,AppKit.framework/Versions/C}/Resources/Backends/Windows.backend/Contents/Info.plist
cp -rL /usr/share/fonts/{truetype/{dejavu,liberation},opentype/inter} "$M/System/Library/Fonts/"
{
    cat "$W/version"
    echo "Darling: $(ls /var/cache/darling 2>/dev/null | grep -oP '^darling-\d+-\w+(?=-macho)' | tail -1)"
    printf '%s\n' "$link" $others
} >"$OUT/made-for.txt"

step "licences"
Q=$W/licences
S=/root/native-window/src
X=$N/build/setup/_deps
mkdir -p "$Q"
rm -f "$LIC"/*
# a name can be a folder
export Q
part_licences() { # part, repository, commit, licence, names of its texts with commas between
    local names to
    IFS=, read -ra names <<<"$5"
    for i in "${names[@]}"; do
        to=$Q/$1-$i
        [ -e "$to" ] || curl -sSfL --retry 2 "https://raw.githubusercontent.com/$2/$3/$i" -o "$to" 2>/dev/null ||
            rm -f "$to"
    done
    true
}
export -f part_licences
grep -v '^#' "$N/setup/darling-parts.txt" | grep -v ' -$' | xargs -P 8 -L 1 bash -c 'part_licences "$0" "$@"'
(
    cd "$Q"
    for i in *; do
        printf '\n\n======== %s\n\n' "$i"
        cat "$i"
    done
) >"$LIC/Darling parts.txt"
cp "$N/setup/darling-parts.txt" "$LIC/Darling parts, list.txt"
text() {
    local to=$1
    shift
    for f; do
        [ -s "$f" ] || {
            echo "no licence text for $to: $f" >&2 # not into the file
            exit 1
        }
        echo
        cat "$f"
    done >"$LIC/$to.txt"
}
cp "$N/setup/licences.md" "$LIC/Read me.txt"
text "GPL 3 (Cider, Darling)" "$H/LICENSE"
text "Darling third party" $SRC/THIRD-PARTY-NOTICES.md
text "APSL 2 (XNU)" /root/native/darlingserver/duct-tape/xnu/APPLE_LICENSE
C=$W/codecs
text "libwebp" $C/webp/{COPYING,PATENTS}
text "dav1d" $C/dav1d/COPYING
text "libavif, libyuv" $C/avif/LICENSE
text "HarfBuzz" $W/text/harfbuzz-*/COPYING
text "Swift" /opt/darling/share/licenses/darling-swift-system/LICENSE.txt
text "FreeType" $S/freetype-2.14.1/docs/FTL.TXT
text "fontconfig" $S/fontconfig-2.16.0/COPYING
text "Brotli" $S/brotli-1.1.0/LICENSE
text "libpng" $S/libpng-1.6.50/LICENSE
text "libtiff" $S/tiff-4.7.0/LICENSE.md
text "ANGLE" $H/compat/licences/ANGLE.txt
text "libjpeg-turbo" $S/libjpeg-turbo-2.1.5.1/{LICENSE.md,README.ijg}
text "giflib" $S/giflib-5.2.2/COPYING
sed -n 's/^# //p' "$P/usr/local/share/safari-on-windows/symbols.txt" >"$LIC/Framework7 icons.txt"
for i in inter liberation dejavu-core; do
    text "Font $i" /usr/share/doc/fonts-$i/copyright
done
text "FFmpeg" /root/src/native-media/ffmpeg/{LICENSE.md,COPYING.LGPLv2.1}
text "LLVM" "$N/build/llvm/src/llvm/LICENSE.TXT"
text "zlib" "$X/zlib-src/LICENSE"
text "xz" "$X/xz-src/COPYING"
text "bzip2" "$X/bzip2-src/LICENSE"
text "lzfse" "$X/lzfse-src/LICENSE"

step "checks"
python3 -I "$N/setup/check.py" mac "$M" "$W/apple.list"
step "packing"
cd "$M"
find . -mindepth 1 | LC_ALL=C sort | bsdtar -cf - --format odc --uid 0 --gid 0 -n -T - | xz \
    -T8 -6 --block-size=16MiB >"$OUT/mac.cpio.xz.new"
mv "$OUT/mac.cpio.xz.new" "$OUT/mac.cpio.xz"
packed=$(du -m --apparent-size "$OUT/mac.cpio.xz" | cut -f1)
step "done: $(find . | wc -l) entries, $(du -sm --apparent-size . | cut -f1) MB, packed $packed MB"
# the finished package, also inside the archive
if [ -s "$N/build/dist/Cider Setup.exe" ]; then
    python3 -I "$N/setup/check.py" dist "$N/build/dist" "$W/apple.list" "${@:2}"
fi
