#!/bin/bash
# Installs what the scripts need, on Ubuntu 26.04 as root.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
TOOLS="bzip2 ca-certificates clang cmake curl file fontconfig git gnupg libarchive-tools lld llvm make meson nasm ninja-build openssl python3 tzdata xxd xz-utils 7zip"
# The system libraries that Darling's nightly builds are linked with (docs.darlinghq.org/build-instructions.html)
DARLING="libavcodec62 libavformat62 libavutil60 libcairo2 libdbus-1-3 libegl1 libfontconfig1 libfreetype6 libfuse2t64 libgbm1 libgif7 libgl1 libgles1 libgles2 libglu1-mesa libjpeg-turbo8 libllvm21 libopengl0
 libpng16-16t64 libpulse0 libswresample6 libswscale9 libtiff6 libvulkan1 libwayland-client0 libwayland-cursor0 libwayland-egl1 libx11-6 libxcursor1 libxext6 libxi6 libxkbcommon0 libxkbfile1 libxrandr2 ocl-icd-libopencl1"
apt-get -qq update
apt-get -qq install -y --no-install-recommends $TOOLS $DARLING >/dev/null
echo "packages installed"
