#!/bin/bash
# Make the pictures, sounds and films for tests/media/*.html in a folder. Usage: make.sh <folder>. Needs
# imagemagick, webp, libavif-bin, ffmpeg.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
cd "$1"
cp "$HERE"/*.{html,js} .
# The base picture: colored quarters with an arrow, so that wrong colors, order or direction show.
convert -size 160x120 xc:white -fill '#e03030' -draw 'rectangle 0,0 79,59' -fill '#30a030' \
    -draw 'rectangle 80,0 159,59' -fill '#3050e0' -draw 'rectangle 0,60 79,119' -fill '#f0c020' \
    -draw 'rectangle 80,60 159,119' \
    -fill white -draw 'polygon 80,10 110,50 90,50 90,105 70,105 70,50 50,50' base.png
convert base.png \( -size 160x120 gradient:white-black \) -alpha off -compose CopyOpacity -composite alpha.png
F=()
for i in 0 1 2 3 4 5; do
    convert -size 160x120 xc:none -fill "hsl($((i * 60)),200,120)" \
        -draw "circle $((20 + i * 24)),60 $((20 + i * 24)),40" f$i.png
    F+=(f$i.png)
done
{
    cwebp -quiet -q 80 base.png -o lossy.webp
    cwebp -quiet -lossless base.png -o lossless.webp
    cwebp -quiet -q 80 alpha.png -o alpha.webp
    img2webp -loop 0 -lossy -d 150 "${F[@]}" -o anim.webp >/dev/null
    convert base.png -quality 90 baseline.jpg
    convert base.png -interlace JPEG -quality 90 progressive.jpg
    convert base.png -colorspace Gray gray.jpg
    convert base.png -colorspace CMYK cmyk.jpg
    # stored turned, with the EXIF orientation that turns it back
    python3 -I - <<'P'
import struct, subprocess
for o, turn in ((3, '180'), (6, '-90'), (8, '90')):
    j = subprocess.run(['convert', 'base.png', '-rotate', turn, 'jpg:-'], capture_output=True, check=True).stdout
    tiff = b'MM\0*' + struct.pack('>IHHHIHHI', 8, 1, 0x112, 3, 1, o, 0, 0); exif = b'Exif\0\0' + tiff
    open(f'exif{o}.jpg', 'wb').write(j[:2] + b'\xff\xe1' + struct.pack('>H', len(exif) + 2) + exif + j[2:])
P
    convert base.png -colors 16 PNG8:palette.png
    convert alpha.png -interlace PNG interlaced.png
    convert base.png -depth 16 PNG48:deep.png
    convert base.png -colorspace Gray graypng.png
    convert -delay 15 -loop 0 -dispose Background "${F[@]}" anim.gif
    convert base.png still.gif
    convert -delay 15 -loop 0 base.png -dispose None \( f1.png f2.png f3.png \) -layers optimize over.gif
    convert base.png -interlace GIF interlaced.gif
    ffmpeg -v error -y -framerate 7 -i f%d.png -plays 0 -f apng anim.png
    convert base.png -type TrueColor BMP3:bmp24.bmp
    convert base.png -colors 200 -type Palette BMP3:bmp8.bmp
    convert base.png -monochrome BMP3:bmp1.bmp
    convert alpha.png bmp32.bmp
    convert base.png -resize 32x32! -define icon:auto-resize=32,16 icon.ico
    convert alpha.png -resize 256x256! big.ico
    convert base.png -resize 16x16! -colors 16 icon4.ico
    convert base.png base.tiff
    convert -size 64x64 xc:'#e03030' -fill white -draw 'circle 32,32 32,18' icon.png
    printf \
        '<svg xmlns="http://www.w3.org/2000/svg" width="160" height="120"><defs><linearGradient id="g"><stop stop-color="#e03030"/><stop offset="1" stop-color="#3050e0"/></linearGradient></defs><rect width="160" height="120" fill="url(#g)"/><circle cx="80" cy="60" r="40" fill="#f0c020"/><text x="80" y="68" text-anchor="middle" font-size="24">SVG</text></svg>' \
        >plain.svg
}
avifenc -q 80 -s 9 base.png still.avif >/dev/null
avifenc -q 80 -s 9 alpha.png alpha.avif >/dev/null
avifenc -s 9 -d 10 base.png deep.avif >/dev/null
avifenc -s 9 --irot 1 base.png turned.avif >/dev/null
avifenc -s 9 --timescale 7 "${F[@]}" anim.avif >/dev/null
S="testsrc2=size=640x360:rate=30:duration=20"
A="sine=frequency=440:duration=20"
[ -e h264.mp4 ] || {
    X="-v error -y -f lavfi -i $S -f lavfi -i $A -pix_fmt yuv420p"
    ffmpeg $X -c:v libx264 -preset veryfast -g 30 -c:a aac -movflags +faststart h264.mp4 &
    ffmpeg $X -c:v libx264 -preset veryfast -g 30 -c:a aac \
        -movflags frag_keyframe+empty_moov+default_base_moof frag.mp4 &
    ffmpeg $X -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 1M -g 60 -c:a libopus vp9.webm &
    ffmpeg -v error -y -f lavfi -i $A -c:a libmp3lame tone.mp3 &
    ffmpeg -v error -y -f lavfi -i $A -c:a aac tone.m4a &
    ffmpeg -v error -y -f lavfi -i $A tone.wav &
    wait
}
# sound in six channels, which WebKit's own decoder refuses
[ -e surround.webm ] || ffmpeg -v error -y -t 6 -i vp9.webm -c:v copy \
    -af 'pan=5.1|c0=c0|c1=c0|c2=c0|c3=c0|c4=c0|c5=c0' -c:a libopus -mapping_family 1 surround.webm
# ways an MP4 can differ: index at the end, turned, no sound, other codecs; and bare AAC
[ -e end.mp4 ] || {
    M="-v error -y -t 6 -i h264.mp4"
    ffmpeg -v error -y -i h264.mp4 -c copy end.mp4 &
    ffmpeg -v error -y -display_rotation 90 -t 6 -i h264.mp4 -c copy -movflags +faststart turned.mp4 &
    ffmpeg $M -an -c copy mute.mp4 &
    ffmpeg -v error -y -i tone.m4a -c copy tone.aac &
    ffmpeg $M -c:v libx265 -x265-params log-level=error -preset ultrafast -tag:v hvc1 -c:a copy hevc.mp4 &
    ffmpeg $M -c:v libsvtav1 -preset 12 -c:a copy av1.mp4 &
    wait
}
for c in hevc av1; do
    [ -e frag$c.mp4 ] || ffmpeg -v error -y -stream_loop 3 -i $c.mp4 -c copy \
        -movflags frag_keyframe+empty_moov+default_base_moof $([ $c = hevc ] && echo -tag:v hvc1) frag$c.mp4
done
ls | wc -l
