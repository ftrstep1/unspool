#!/bin/bash
# Makes a short MKV with 1 video, 3 audio and 3 subtitle tracks for the Tracks e2e test.
# Usage: scripts/make-test-mkv.sh <ffmpeg> <output.mkv>
set -euo pipefail
FF="$1"; OUT="$2"
W="$(mktemp -d)"
for l in en fr es; do
  printf '1\n00:00:01,000 --> 00:00:03,000\nHello (%s)\n\n2\n00:00:04,000 --> 00:00:06,000\nGoodbye (%s)\n' "$l" "$l" > "$W/$l.srt"
done
"$FF" -hide_banner -loglevel error -y \
  -f lavfi -i testsrc=size=320x240:rate=25:duration=8 \
  -f lavfi -i sine=frequency=440:duration=8 \
  -f lavfi -i sine=frequency=660:duration=8 \
  -f lavfi -i sine=frequency=880:duration=8 \
  -i "$W/en.srt" -i "$W/fr.srt" -i "$W/es.srt" \
  -map 0 -map 1 -map 2 -map 3 -map 4 -map 5 -map 6 \
  -c:v libx264 -preset ultrafast -c:a ac3 -c:s srt \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=fre -metadata:s:a:2 language=eng \
  -metadata:s:a:2 title="Director's commentary" \
  -metadata:s:s:0 language=eng -metadata:s:s:1 language=fre -metadata:s:s:2 language=spa \
  -disposition:a:0 default -disposition:a:1 0 -disposition:a:2 comment \
  -disposition:s:0 0 -disposition:s:1 default+forced -disposition:s:2 0 \
  "$OUT"
rm -rf "$W"
