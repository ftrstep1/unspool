#!/bin/bash
# Builds Unspool.app with ffmpeg bundled inside.
#
#   ./build.sh            build into ./build/Unspool.app
#   ./build.sh --install  also copy it to /Applications
#
# Needs Apple's command line tools (xcode-select --install) or Xcode.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="1.3"
# Build number = time of the current commit (UTC), so every machine building the same commit
# gets the same number and the in-app updater can compare versions.
BUILD="$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d%H%M 2>/dev/null || true)"
[[ -n "$BUILD" ]] || BUILD="$(date -u +%Y%m%d%H%M)"
ARCH="${ARCH:-$(uname -m)}"             # arm64 (Apple Silicon) or x86_64 (Intel); override with ARCH=x86_64 ./build.sh
APP="build/Unspool.app"
VENDOR="vendor/$ARCH"

if ! command -v swift >/dev/null 2>&1; then
  echo "Swift isn't installed. Run:  xcode-select --install   then run this script again." >&2
  exit 1
fi

# 1. ffmpeg + ffprobe (static builds, downloaded once and cached in ./vendor)
if [[ ! -x "$VENDOR/ffmpeg" || ! -x "$VENDOR/ffprobe" ]]; then
  ./scripts/fetch-ffmpeg.sh "$ARCH" "$VENDOR"
fi

# 1b. whisper-cli for the Subtitles tab (optional: needs cmake)
if [[ ! -x "$VENDOR/whisper-cli" ]]; then
  ./scripts/build-whisper.sh "$ARCH" "$VENDOR" || echo "    (continuing without subtitles support)"
fi

# 2. Compile
echo "==> Compiling (this takes a minute the first time)"
SWIFT_FLAGS=(-c release --arch "$ARCH")
swift build "${SWIFT_FLAGS[@]}" --product Unspool
swift build "${SWIFT_FLAGS[@]}" --product unspool-cli
BIN="$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"

# 3. Assemble the .app bundle
echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"
cp "$BIN/Unspool" "$APP/Contents/MacOS/Unspool"
cp "$BIN/unspool-cli" "$APP/Contents/Resources/bin/unspool-cli"
cp "$VENDOR/ffmpeg" "$VENDOR/ffprobe" "$APP/Contents/Resources/bin/"
[[ -x "$VENDOR/whisper-cli" ]] && cp "$VENDOR/whisper-cli" "$APP/Contents/Resources/bin/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# 4. Sign locally (ad-hoc) so macOS will run it on this Mac
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$APP/Contents/Resources/bin/ffmpeg"
codesign --force --sign - "$APP/Contents/Resources/bin/ffprobe"
codesign --force --sign - "$APP/Contents/Resources/bin/unspool-cli"
[[ -x "$APP/Contents/Resources/bin/whisper-cli" ]] && codesign --force --sign - "$APP/Contents/Resources/bin/whisper-cli"
codesign --force --sign - "$APP"

echo "==> Built $(pwd)/$APP (version $VERSION, build $BUILD)"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf "/Applications/Unspool.app"
  cp -R "$APP" /Applications/
  echo "==> Installed to /Applications/Unspool.app"
fi
