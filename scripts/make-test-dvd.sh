#!/bin/bash
# Authors a small synthetic VIDEO_TS for testing (needs ffmpeg and dvdauthor/spumux).
# Title 1: 60 s 16:9, 3 chapters, English + French audio, English subtitles.
# Title 2: 10 s 4:3 clip in a second title set.
# Usage: scripts/make-test-dvd.sh <ffmpeg> <output dir>
set -euo pipefail
FFMPEG="$1"; OUT="$2"
mkdir -p "$OUT"; cd "$OUT"
"$FFMPEG" -hide_banner -loglevel error -y -f lavfi -i testsrc=size=720x480:rate=30000/1001:duration=60 \
  -f lavfi -i sine=frequency=440:duration=60 -f lavfi -i sine=frequency=880:duration=60 \
  -map 0 -map 1 -map 2 -target ntsc-dvd -aspect 16:9 main.mpg
"$FFMPEG" -hide_banner -loglevel error -y -f lavfi -i smptebars=size=720x480:rate=30000/1001:duration=10 \
  -f lavfi -i sine=frequency=300:duration=10 -target ntsc-dvd -aspect 4:3 extra.mpg
# 3-colour subtitle image
"$FFMPEG" -hide_banner -loglevel error -y -f lavfi -i "color=c=black@0.0:s=720x480,format=rgba,drawbox=x=180:y=400:w=360:h=40:color=black:t=fill,drawbox=x=190:y=408:w=340:h=24:color=white:t=fill" -frames:v 1 -pix_fmt pal8 sub.png
cat > spu.xml <<'XML'
<subpictures><stream>
<spu start="00:00:02.00" end="00:00:08.00" image="sub.png"/>
<spu start="00:00:32.00" end="00:00:38.00" image="sub.png"/>
</stream></subpictures>
XML
VIDEO_FORMAT=NTSC spumux -s0 spu.xml < main.mpg > main_sub.mpg
cat > dvd.xml <<'XML'
<dvdauthor dest="DVD">
 <vmgm/>
 <titleset><titles>
   <video format="ntsc" aspect="16:9"/>
   <audio lang="en"/><audio lang="fr"/>
   <subpicture lang="en"/>
   <pgc><vob file="main_sub.mpg" chapters="0,0:20,0:40"/></pgc>
 </titles></titleset>
 <titleset><titles>
   <video format="ntsc" aspect="4:3"/>
   <pgc><vob file="extra.mpg"/></pgc>
 </titles></titleset>
</dvdauthor>
XML
VIDEO_FORMAT=NTSC dvdauthor -x dvd.xml
ls -la DVD/VIDEO_TS
