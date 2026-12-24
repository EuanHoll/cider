#!/bin/bash
# Films whose pictures carry their number: 16 squares of 40 points along the bottom, black or white (lowest bit
# first), and a bar that moves evenly. make-film.sh FOLDER
set -e
cd "$1"
bits() {
    for i in $(seq 0 15); do
        echo \
            -n ",drawbox=x=iw*$i/24:y=ih*11/12:w=iw/24:h=ih/12:t=fill:color=white:enable='mod(floor(n/pow(2,$i)),2)',drawbox=x=iw*$i/24:y=ih*11/12:w=iw/24:h=ih/12:t=fill:color=black:enable='not(mod(floor(n/pow(2,$i)),2))'"
    done
}
make() {
    local n=$1 s=$2 r=$3
    [ -e $n.mp4 ] || ffmpeg -v error -y -f lavfi -i "testsrc2=size=$s:rate=$r:duration=20" -f lavfi \
        -i "color=red:size=20x200:rate=$r" \
        -filter_complex "[0][1]overlay=x='mod(n*8,W)':y=100:shortest=1$(bits)" -pix_fmt yuv420p -c:v libx264 \
        -preset veryfast -profile:v high -g $r -bf 2 -movflags +faststart $n.mp4
    [ -e $n-frag.mp4 ] || ffmpeg -v error -y -i $n.mp4 -c copy \
        -movflags frag_keyframe+empty_moov+default_base_moof $n-frag.mp4
}
# For wall.html: small films without numbers, of the size and rate that sites put into their tiles
i=0
for src in "testsrc2=size=640x800:rate=30:duration=8" "mandelbrot=size=640x800:rate=30,trim=duration=8" \
    "gradients=size=640x800:rate=30:duration=8:speed=0.05" \
    "life=size=160x200:rate=30:mold=10:ratio=0.1:death_color=#C83232:life_color=#00ff00,trim=duration=8,scale=640:800:flags=neighbor"
do
    [ -e wall$i.mp4 ] || ffmpeg -v error -y -f lavfi -i "$src" -pix_fmt yuv420p -c:v libx264 -preset fast \
        -profile:v high -g 60 -b:v 2500k -maxrate 3000k -bufsize 5000k -movflags +faststart wall$i.mp4 &
    i=$((i + 1))
done
make film60 1280x720 60 &
make film30 1280x720 30 &
make film1080 1920x1080 60 &
wait
ls -la *.mp4
