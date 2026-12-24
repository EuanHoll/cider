#!/bin/bash
# Fonts for what macOS has and Linux has not: Inter stands in for San Francisco, Liberation for Helvetica and
# its like, DejaVu for Menlo, Noto for the rest of the world's scripts and emoji. All are free licences (OFL).
set -e
P="fonts-inter fonts-dejavu-core fonts-liberation fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji"
dpkg -s $P >/dev/null 2>&1 || {
    apt-get -qq update
    DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends $P >/dev/null
}
use() {
    local to=$1
    shift
    for f in "$@"; do
        echo \
            "  <match target=\"pattern\"><test name=\"family\" qual=\"first\"><string>$f</string></test><edit name=\"family\" mode=\"assign\" binding=\"same\"><string>$to</string></edit></match>"
    done
}
{
    echo '<?xml version="1.0"?><!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd"><fontconfig>'
    use Inter "San Francisco" ".AppleSystemUIFont" ".SF NS" "SF Pro" "SF Pro Text" "SF Pro Display" "Lucida Grande"
    use "Liberation Sans" Helvetica Arial Geneva
    use "Liberation Serif" Times "Times New Roman" ".AppleSystemUIFontSerif"
    use "Liberation Mono" Courier "Courier New"
    use "DejaVu Sans Mono" Menlo Monaco ".AppleSystemUIFontMonospaced" "SF Mono"
    echo '</fontconfig>'
} >/etc/fonts/local.conf
fc-cache
fc-match "San Francisco"
fc-match Helvetica
fc-match ":lang=ja"
