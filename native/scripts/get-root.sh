#!/bin/bash
# Copies Darling's installed macOS root to native/root, keeping only the x86-64 code.
# Run inside WSL (only needed once; cider itself never uses WSL):
#   wsl -d safari-on-windows -u root -- bash native/scripts/get-root.sh
# The result must stay out of git. Symlinks become NTFS reparse points that cider reads.
set -e
SRC=${1:-/opt/darling/libexec/darling}
DST=${2:-$(cd "$(dirname "$0")/.." && pwd)/root}
TMP=/root/native/root
rm -rf "$TMP"
mkdir -p "$TMP" "$DST"
cp -a "$SRC/." "$TMP/"
rm -rf "$TMP"/{proc,dev,Volumes}/*
find "$TMP" -type f -size +4k -print0 | xargs -0 -P "$(nproc)" -n 20 bash -c '
  for f; do
    if [ "$(head -c4 "$f" | xxd -p)" = cafebabe ] && llvm-lipo "$f" -thin x86_64 -output "$f.thin" 2>/dev/null; then
      cat "$f.thin" > "$f"; rm -f "$f.thin"      # keep mode and owner
    fi
  done' _
# Darling reads these from the Linux system through /Volumes/SystemRoot; here they are part of the root.
mkdir -p "$TMP"/Volumes/SystemRoot/{etc,dev,tmp,usr/share}
cp -rL /usr/share/zoneinfo "$TMP/Volumes/SystemRoot/usr/share/"
# Many small files, and each write to a Windows drive waits: several at a time.
cd "$TMP"
find . -type d -print0 | (
    cd "$DST"
    xargs -0 -P 12 -n 100 mkdir -p
)
find . ! -type d -print0 | xargs -0 -P 12 -n 100 cp -af --no-preserve=ownership --parents -t "$DST" 2>&1 | tail -5
du -sh "$TMP" "$DST"
