#!/bin/bash
# Films whose pictures carry their number: 16 squares of 40 points along the bottom, black or white (lowest bit first), and a bar that moves evenly. make-film.sh FOLDER
set -e; cd "$1"; bits() { for i in $(seq 0 15); do echo -n ",drawbox=x=iw*$i/24:y=ih*11/12:w=iw/24:h=ih/12:t=fill:color=white:enable='mod(floor(n/pow(2,$i)),2)',drawbox=x=iw*$i/24:y=ih*11/12:w=iw/24:h=ih/12:t=fill:color=black:enable='not(mod(floor(n/pow(2,$i)),2))'"; done; }
make() { local n=$1 s=$2 r=$3; [ -e $n.mp4 ] || ffmpeg -v error -y -f lavfi -i "testsrc2=size=$s:rate=$r:duration=20" -f lavfi -i "color=red:size=20x200:rate=$r" -filter_complex "[0][1]overlay=x='mod(n*8,W)':y=100:shortest=1$(bits)" -pix_fmt yuv420p -c:v libx264 -preset veryfast -profile:v high -g $r -bf 2 -movflags +faststart $n.mp4
    [ -e $n-frag.mp4 ] || ffmpeg -v error -y -i $n.mp4 -c copy -movflags frag_keyframe+empty_moov+default_base_moof $n-frag.mp4; }
make film60 1280x720 60 & make film30 1280x720 30 & make film1080 1920x1080 60 & wait; ls -la *.mp4
