#!/bin/bash
# Builds whisper.cpp's command-line tool (whisper-cli) as a single self-contained binary.
# Usage: scripts/build-whisper.sh <arm64|x86_64> <destination folder>
set -euo pipefail
ARCH="$1"; DEST="$2"
WHISPER_TAG="v1.9.6"
SRC="vendor/whisper.cpp-$WHISPER_TAG"

if ! command -v cmake >/dev/null 2>&1; then
  echo "cmake isn't installed, so the Subtitles feature is left out of this build (brew install cmake to include it)." >&2
  exit 2
fi
if [[ ! -d "$SRC" ]]; then
  echo "==> Downloading whisper.cpp $WHISPER_TAG"
  git clone --quiet --depth 1 --branch "$WHISPER_TAG" https://github.com/ggml-org/whisper.cpp.git "$SRC"
fi

METAL=OFF
X86_FLAGS=()
if [[ "$ARCH" == "arm64" ]]; then
  METAL=ON
else
  # Intel Macs from 2013 on have AVX2/FMA/F16C.
  X86_FLAGS=(-DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON)
fi

BUILD="$SRC/build-$ARCH"
echo "==> Building whisper-cli ($ARCH, Metal $METAL)"
cmake -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
  -DGGML_NATIVE=OFF -DGGML_METAL="$METAL" -DGGML_METAL_EMBED_LIBRARY=ON \
  ${X86_FLAGS[@]+"${X86_FLAGS[@]}"} >/dev/null
cmake --build "$BUILD" --config Release --target whisper-cli -j "$(sysctl -n hw.ncpu)" >/dev/null
mkdir -p "$DEST"
cp "$BUILD/bin/whisper-cli" "$DEST/whisper-cli"
echo "==> whisper-cli ready"
