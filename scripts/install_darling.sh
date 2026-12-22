#!/bin/bash
# Install a Darling nightly into /opt/darling. Usage: install_darling.sh <build prefix>
set -euo pipefail
BUILD=$1; DAY=$(cut -d- -f2 <<<"$BUILD")
U="https://objectstorage.eu-frankfurt-1.oraclecloud.com/n/frkl6trjljgg/b/darlinghq/o/nightly%2F$DAY%2F"
mkdir -p /var/cache/darling; cd /var/cache/darling
for f in SHA256SUMS macho.tar.xz host-x86_64.tar.xz; do curl -fsS -o "$BUILD-$f" "$U$BUILD-$f" & done; wait
sha256sum -c --ignore-missing "$BUILD-SHA256SUMS"
for f in macho host-x86_64; do
  if tar -tJf "$BUILD-$f.tar.xz" | grep -vE '^(\./)?(opt/?|opt/darling(/.*)?)?$' | head -3 | grep .; then echo "unexpected paths in $f"; exit 1; fi
  tar -xJf "$BUILD-$f.tar.xz" -C / &
done; wait
du -sh /opt/darling; ls /opt/darling /opt/darling/bin
