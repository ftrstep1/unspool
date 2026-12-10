#!/bin/bash
# Subtitle check with a small Whisper model: English speech, and (if the voice exists) French speech.
# Usage: scripts/subtitle-test.sh build/Unspool.app
set -euo pipefail
APP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
BIN="$APP/Contents/Resources/bin"
WORK="$(mktemp -d)"
MODELS="$HOME/Library/Application Support/Unspool/Models"
mkdir -p "$MODELS"
curl -fsSL -o "$WORK/ggml-base.bin" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin
curl -fsSL -o "$MODELS/ggml-silero-v6.2.0.bin" https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin
export UNSPOOL_WHISPER_MODEL="$WORK/ggml-base.bin"

echo "==> English speech"
curl -fsSL -o "$WORK/jfk.wav" https://github.com/ggml-org/whisper.cpp/raw/master/samples/jfk.wav
"$BIN/ffmpeg" -hide_banner -loglevel error -y -f lavfi -i color=c=black:s=320x240:r=25 -i "$WORK/jfk.wav" \
  -shortest -c:v libx264 -c:a aac "$WORK/jfk.mp4"
"$BIN/unspool-cli" --subtitles "$WORK/jfk.mp4" --embed
cat "$WORK/jfk.en.srt"
grep -qi "country" "$WORK/jfk.en.srt" || { echo "FAIL: English transcript missing"; exit 1; }
"$BIN/ffprobe" -v error -show_entries stream=codec_name:stream_tags=language -select_streams s -of csv=p=0 \
  "$WORK/jfk (English subtitles).mp4" | grep -q "mov_text,eng" || { echo "FAIL: subtitles not embedded"; exit 1; }
echo "ok   English transcription + embedded track"

if say -v '?' | grep -q '^Thomas '; then
  echo "==> French speech (translated to English)"
  say -v Thomas -o "$WORK/fr.aiff" "Bonjour à tous. Aujourd'hui, nous allons au marché pour acheter du pain, du fromage et des pommes. Il fait très beau ce matin, et les enfants sont contents."
  "$BIN/ffmpeg" -hide_banner -loglevel error -y -f lavfi -i color=c=black:s=320x240:r=25 -i "$WORK/fr.aiff" \
    -shortest -c:v mpeg4 -c:a libmp3lame "$WORK/marche.avi"
  "$BIN/unspool-cli" --subtitles "$WORK/marche.avi" --original | tee "$WORK/fr.log"
  cat "$WORK/marche.en.srt"
  grep -q "Spoken language: French" "$WORK/fr.log" || { echo "FAIL: French not detected"; exit 1; }
  [[ -s "$WORK/marche.fr.srt" ]] || { echo "FAIL: no original-language SRT"; exit 1; }
  echo "ok   French detected and translated"
else
  echo "(French voice not installed on this runner, skipped)"
fi
echo "Subtitle checks passed."
