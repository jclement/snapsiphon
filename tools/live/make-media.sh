#!/bin/bash
# Makes the photos and videos the live engine tests add to the simulator's
# library: real JPEG, HEIC and H.264 files that Photos accepts, each with
# different bytes. Needs ffmpeg and sips.
#
#   tools/live/make-media.sh <folder>
set -euo pipefail
out=$1
mkdir -p "$out"
command -v ffmpeg >/dev/null || { echo "ffmpeg is needed for the live engine tests" >&2; exit 1; }

# Random noise, so no two files share bytes and nothing compresses away.
photo() {  # name seed
  ffmpeg -loglevel error -y -f lavfi -i "nullsrc=s=1600x1200,geq=random(1)*255:128+64*sin(X/$2):random(1)*255" \
    -frames:v 1 -q:v 3 "$out/$1"
}
photo a.jpg 7
photo dup.jpg 11
photo same-1.jpg 13
photo same-2.jpg 17
photo heic-source.jpg 19
sips -s format heic "$out/heic-source.jpg" --out "$out/b.heic" >/dev/null
rm "$out/heic-source.jpg"

# video name seconds bitrate: noisy frames keep the size close to the bitrate.
video() {
  ffmpeg -loglevel error -y -f lavfi -i "testsrc2=s=1280x720:r=30,noise=alls=80:allf=t+u:all_seed=$RANDOM" \
    -f lavfi -i "sine=frequency=440:sample_rate=44100" -t "$2" \
    -c:v libx264 -preset ultrafast -b:v "$3" -maxrate "$3" -bufsize "$3" -pix_fmt yuv420p \
    -c:a aac -b:a 64k -movflags +faststart "$out/$1"
}
video clip.mov 3 4M
# Over the 64 MiB multipart threshold once encrypted, with two 64 MiB parts.
video big.mov 30 20M
# Two more, for pausing mid-file and switching the one-piece setting.
video switch-1.mov 30 20M
video switch-2.mov 31 20M
ls -l "$out"
