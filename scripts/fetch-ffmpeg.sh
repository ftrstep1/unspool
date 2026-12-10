#!/bin/bash
# Downloads static ffmpeg + ffprobe builds for macOS from https://ffmpeg.martin-riedl.de
# Usage: scripts/fetch-ffmpeg.sh <arm64|x86_64> <destination folder>
set -euo pipefail
ARCH="$1"; DEST="$2"
case "$ARCH" in
  arm64)  PLATFORM="arm64" ;;
  x86_64) PLATFORM="amd64" ;;
  *) echo "Unknown architecture $ARCH" >&2; exit 1 ;;
esac
mkdir -p "$DEST"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
for TOOL in ffmpeg ffprobe; do
  echo "==> Downloading $TOOL ($PLATFORM)"
  curl -fL --retry 3 -o "$TMP/$TOOL.zip" \
    "https://ffmpeg.martin-riedl.de/redirect/latest/macos/$PLATFORM/release/$TOOL.zip"
  unzip -o -q "$TMP/$TOOL.zip" -d "$TMP/$TOOL"
  FOUND="$(find "$TMP/$TOOL" -type f -name "$TOOL" | head -1)"
  [[ -n "$FOUND" ]] || { echo "$TOOL wasn't in the download" >&2; exit 1; }
  cp "$FOUND" "$DEST/$TOOL"
  chmod +x "$DEST/$TOOL"
  xattr -c "$DEST/$TOOL" 2>/dev/null || true
done
"$DEST/ffmpeg" -hide_banner -version | head -1
