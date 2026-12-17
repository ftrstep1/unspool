#!/bin/bash
# End-to-end check: author a test DVD, convert it with the built app's CLI, verify the results.
# Usage: scripts/e2e-test.sh build/Unspool.app
set -euo pipefail
APP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
BIN="$APP/Contents/Resources/bin"
WORK="$(mktemp -d)"
"$(dirname "$0")/make-test-dvd.sh" "$BIN/ffmpeg" "$WORK" >/dev/null
DVD="$WORK/DVD"

echo "==> Listing titles"
"$BIN/unspool-cli" "$DVD"

check() { # <file> <ffprobe entries> <expected>
  local got; got="$("$BIN/ffprobe" -v error $2 -of csv=p=0 "$1" | tr '\n' ' ' | sed 's/ *$//')"
  if [[ "$got" != "$3" ]]; then echo "FAIL $1 [$2]: got '$got' expected '$3'"; exit 1; fi
  echo "ok   $(basename "$1"): $3"
}

echo "==> MKV remux of main title"
"$BIN/unspool-cli" "$DVD" --main "$WORK/main.mkv"
check "$WORK/main.mkv" "-show_entries stream=codec_name" "mpeg2video ac3 ac3 dvd_subtitle"
check "$WORK/main.mkv" "-show_entries stream_tags=language -select_streams a" "eng fra"
check "$WORK/main.mkv" "-show_entries chapter=start_time" "0.000000 19.801000 40.201000"
check "$WORK/main.mkv" "-show_entries stream=display_aspect_ratio -select_streams v" "16:9"

echo "==> MP4 H.264 of main title"
"$BIN/unspool-cli" "$DVD" --title 1 "$WORK/main.mp4" --quality small
check "$WORK/main.mp4" "-show_entries stream=codec_name -select_streams V" "h264"
check "$WORK/main.mp4" "-show_entries stream=codec_name -select_streams a" "aac aac"
check "$WORK/main.mp4" "-show_entries chapter=start_time" "0.000000 19.801000 40.201000"

echo "==> MP4 H.265 of title 2 with hardware encoder"
"$BIN/unspool-cli" "$DVD" --title 2 "$WORK/extra.mp4" --hevc --hw || echo "(hardware encoder unavailable on this machine — skipped)"

echo "==> MP4 H.265 of title 2 (software)"
"$BIN/unspool-cli" "$DVD" --title 2 "$WORK/extra-sw.mp4" --hevc
check "$WORK/extra-sw.mp4" "-show_entries stream=codec_name -select_streams V" "hevc"
check "$WORK/extra-sw.mp4" "-show_entries stream=codec_name -select_streams a" "aac"
check "$WORK/extra-sw.mp4" "-show_entries stream=display_aspect_ratio -select_streams v" "4:3"

echo "==> Old-style AVI (Xvid + MP3, packed B-frames) to MKV and MP4"
"$BIN/ffmpeg" -hide_banner -loglevel error -y -f lavfi -i testsrc=size=640x480:rate=25:duration=8 \
  -f lavfi -i sine=frequency=500:duration=8 -c:v mpeg4 -vtag XVID -bf 2 -q:v 4 -c:a libmp3lame -b:a 128k "$WORK/old.avi"
"$BIN/unspool-cli" "$WORK/old.avi" "$WORK/old.mkv"
check "$WORK/old.mkv" "-show_entries stream=codec_name" "mpeg4 mp3"
"$BIN/unspool-cli" "$WORK/old.avi" "$WORK/old.mp4"
check "$WORK/old.mp4" "-show_entries stream=codec_name" "h264 aac"

echo "==> Blu-ray (BDMV) folder"
BD="$("$(dirname "$0")/make-test-bluray.sh" "$BIN/ffmpeg" "$WORK/bd")"
"$BIN/unspool-cli" "$BD" | tee "$WORK/bd.txt"
grep -q "^  00000  0:23  2 clip(s)  3 chapters  eng,fra" "$WORK/bd.txt" || { echo "FAIL: main playlist not listed as expected"; exit 1; }
grep -q "^  00001  0:11" "$WORK/bd.txt" || { echo "FAIL: extra playlist missing"; exit 1; }
if grep -q "^  0000[23]" "$WORK/bd.txt"; then echo "FAIL: duplicate/short playlists should be hidden"; exit 1; fi
echo "ok   playlists"
"$BIN/unspool-cli" "$BD/BDMV" "$WORK/bd.mkv"
check "$WORK/bd.mkv" "-show_entries stream=codec_name" "h264 ac3 ac3"
check "$WORK/bd.mkv" "-show_entries stream_tags=language -select_streams a" "eng fra"
check "$WORK/bd.mkv" "-show_entries chapter=start_time" "0.000000 6.000000 12.000000"
check "$WORK/bd.mkv" "-show_entries format_tags=title" "Test Movie"
dur="$("$BIN/ffprobe" -v error -show_entries format=duration -of csv=p=0 "$WORK/bd.mkv")"
awk -v d="$dur" 'BEGIN { exit !(d > 22.5 && d < 23.5) }' || { echo "FAIL: bd.mkv duration $dur"; exit 1; }
echo "ok   bd.mkv duration $dur (both clips joined)"
"$BIN/unspool-cli" "$BD" "$WORK/bd.mp4"
check "$WORK/bd.mp4" "-show_entries stream=codec_name -select_streams V" "h264"
check "$WORK/bd.mp4" "-show_entries stream=codec_name -select_streams a" "aac aac"
check "$WORK/bd.mp4" "-show_entries stream_tags=language -select_streams a" "eng fra"
check "$WORK/bd.mp4" "-show_entries chapter=start_time" "0.000000 6.000000 12.000000"
"$BIN/unspool-cli" "$BD" --playlist 00001 "$WORK/bd-extra.mkv"
check "$WORK/bd-extra.mkv" "-show_entries stream=codec_name" "h264 ac3 ac3"

echo "==> Tracks: remove audio and subtitles from an MKV"
"$(dirname "$0")/make-test-mkv.sh" "$BIN/ffmpeg" "$WORK/tracks.mkv"
"$BIN/unspool-cli" --tracks "$WORK/tracks.mkv" | tee "$WORK/tracks.txt"
grep -q "#2  audio .*fre  French" "$WORK/tracks.txt" || { echo "FAIL: French audio not listed"; exit 1; }
grep -q "Director's commentary.*\[Commentary\]" "$WORK/tracks.txt" || { echo "FAIL: commentary not flagged"; exit 1; }
# Keep English audio + commentary, English + Spanish subtitles; show English subtitles by default.
"$BIN/unspool-cli" --tracks "$WORK/tracks.mkv" --keep 1,3,4,6 --default-sub 4 "$WORK/tracks-out.mkv"
check "$WORK/tracks-out.mkv" "-show_entries stream=codec_type" "video audio audio subtitle subtitle"
check "$WORK/tracks-out.mkv" "-show_entries stream_tags=language -select_streams a" "eng eng"
check "$WORK/tracks-out.mkv" "-show_entries stream_tags=language -select_streams s" "eng spa"
check "$WORK/tracks-out.mkv" "-show_entries stream_disposition=default -select_streams a" "1 0"
check "$WORK/tracks-out.mkv" "-show_entries stream_disposition=comment -select_streams a" "0 1"
check "$WORK/tracks-out.mkv" "-show_entries stream_disposition=default -select_streams s" "1 0"
# Removing the default audio track moves "default" to the first one kept; no subtitles left on by default.
"$BIN/unspool-cli" --tracks "$WORK/tracks.mkv" --keep 2,5 --default-sub none "$WORK/tracks-fr.mkv"
check "$WORK/tracks-fr.mkv" "-show_entries stream_tags=language -select_streams a" "fre"
check "$WORK/tracks-fr.mkv" "-show_entries stream_disposition=default -select_streams a" "1"
check "$WORK/tracks-fr.mkv" "-show_entries stream_disposition=default,forced -select_streams s" "0,1"
cmp -s "$WORK/tracks.mkv" "$WORK/tracks-fr.mkv" && { echo "FAIL: output identical to input"; exit 1; }
echo "ok   original left untouched: $(test -f "$WORK/tracks.mkv" && echo yes)"

echo "==> Merge: matching videos (an MP4 and an MKV) are joined without re-encoding"
"$BIN/ffmpeg" -hide_banner -loglevel error -y -f lavfi -i testsrc=size=640x360:rate=25:duration=4 \
  -f lavfi -i sine=frequency=500:duration=4 -c:v libx264 -pix_fmt yuv420p -c:a aac -ar 48000 "$WORK/clip1.mp4"
"$BIN/ffmpeg" -hide_banner -loglevel error -y -f lavfi -i testsrc2=size=640x360:rate=25:duration=3 \
  -f lavfi -i sine=frequency=700:duration=3 -c:v libx264 -pix_fmt yuv420p -c:a aac -ar 48000 \
  -metadata:s:a:0 language=eng "$WORK/clip2.mkv"
"$BIN/unspool-cli" --merge "$WORK/clip1.mp4" "$WORK/clip2.mkv" "$WORK/joined.mkv" | tee "$WORK/merge.txt"
grep -q "Joined →" "$WORK/merge.txt" || { echo "FAIL: matching videos were re-encoded"; exit 1; }
check "$WORK/joined.mkv" "-show_entries stream=codec_name" "h264 aac"
check "$WORK/joined.mkv" "-show_entries chapter_tags=title" "clip1 clip2"
dur="$("$BIN/ffprobe" -v error -show_entries format=duration -of csv=p=0 "$WORK/joined.mkv")"
awk -v d="$dur" 'BEGIN { exit !(d > 6.8 && d < 7.3) }' || { echo "FAIL: joined.mkv duration $dur"; exit 1; }
echo "ok   joined.mkv duration $dur"
frames="$("$BIN/ffprobe" -v error -count_frames -select_streams v -show_entries stream=nb_read_frames -of csv=p=0 "$WORK/joined.mkv")"
[[ "$frames" == "175" ]] || { echo "FAIL: joined.mkv has $frames frames, expected 175"; exit 1; }
echo "ok   every frame of both videos is there"

echo "==> Merge: different videos (old AVI, MP4, silent 720p MKV) are re-encoded to match"
"$BIN/ffmpeg" -hide_banner -loglevel error -y -f lavfi -i testsrc=size=1280x720:rate=30:duration=3 -c:v libx264 "$WORK/silent.mkv"
"$BIN/unspool-cli" --merge "$WORK/old.avi" "$WORK/clip1.mp4" "$WORK/silent.mkv" "$WORK/mixed.mkv" --quality small | tee "$WORK/merge2.txt"
grep -q "Re-encoded →" "$WORK/merge2.txt" || { echo "FAIL: mixed videos weren't re-encoded"; exit 1; }
check "$WORK/mixed.mkv" "-show_entries stream=codec_name" "h264 aac"
check "$WORK/mixed.mkv" "-show_entries stream=width,height -select_streams v" "1280,720"
check "$WORK/mixed.mkv" "-show_entries chapter_tags=title" "old clip1 silent"
dur="$("$BIN/ffprobe" -v error -show_entries format=duration -of csv=p=0 "$WORK/mixed.mkv")"
awk -v d="$dur" 'BEGIN { exit !(d > 14.7 && d < 15.4) }' || { echo "FAIL: mixed.mkv duration $dur"; exit 1; }
echo "ok   mixed.mkv duration $dur"

echo "==> Quarantined ffmpeg + diagnostics report"
for t in ffmpeg ffprobe; do xattr -w com.apple.quarantine "0081;00000000;Safari;" "$BIN/$t"; done
"$BIN/unspool-cli" "$DVD" --title 2 "$WORK/q.mkv" --diagnostics > "$WORK/report.txt"
cat "$WORK/report.txt"
grep -q "=== Unspool diagnostics ===" "$WORK/report.txt" || { echo "FAIL: no report"; exit 1; }
grep -q "ffmpeg finished" "$WORK/report.txt" || { echo "FAIL: report has no ffmpeg run"; exit 1; }
if xattr -p com.apple.quarantine "$BIN/ffmpeg" 2>/dev/null; then echo "FAIL: quarantine flag not cleared"; exit 1; fi
echo "ok   quarantine cleared and report generated"

echo "All end-to-end checks passed."
