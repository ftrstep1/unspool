#!/bin/bash
# Builds a small unencrypted Blu-ray folder (BDMV) for testing.
# Playlist 00000: clips 00001 (12 s) + 00002 (11 s), chapters at 0/6/12 s, English + French audio (languages only in the playlist).
# Playlist 00001: clip 00002 alone (extra). 00002 duplicates 00000 (should be hidden). 00003 is 3 s (skipped).
# Usage: scripts/make-test-bluray.sh <ffmpeg> <output dir>
set -euo pipefail
FFMPEG="$1"; OUT="$2"
HERE="$(cd "$(dirname "$0")" && pwd)"
DISC="$OUT/Test Movie"
mkdir -p "$DISC/BDMV/STREAM" "$DISC/BDMV/PLAYLIST" "$DISC/BDMV/CLIPINF" "$DISC/CERTIFICATE"
clip() { # <name> <seconds> <tone>
  "$FFMPEG" -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=1280x720:rate=24000/1001:duration=$2" \
    -f lavfi -i "sine=frequency=$3:duration=$2" -f lavfi -i "sine=frequency=$(( $3 * 2 )):duration=$2" \
    -map 0 -map 1 -map 2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a ac3 -b:a 192k \
    -f mpegts -mpegts_m2ts_mode 1 -mpegts_start_pid 0x1011 "$DISC/BDMV/STREAM/$1.m2ts"
}
clip 00001 12 440
clip 00002 11 330
LANGS="langs=0x1011:v:und,0x1100:a:eng,0x1101:a:fra"
python3 "$HERE/make-mpls.py" "$DISC/BDMV/PLAYLIST/00000.mpls" 1.4 00001:12,00002:11 "marks=0@0,0@6,1@0" "$LANGS"
python3 "$HERE/make-mpls.py" "$DISC/BDMV/PLAYLIST/00001.mpls" 1.4 00002:11 "marks=0@0" "$LANGS"
python3 "$HERE/make-mpls.py" "$DISC/BDMV/PLAYLIST/00002.mpls" 1.4 00001:12,00002:11 "marks=0@0" "$LANGS"
python3 "$HERE/make-mpls.py" "$DISC/BDMV/PLAYLIST/00003.mpls" 1.4 00001:3 "marks=0@0" "$LANGS"
echo "$DISC"
