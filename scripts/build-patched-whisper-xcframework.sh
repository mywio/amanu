#!/usr/bin/env bash
# Build the pinned whisper.cpp b5130 binary with the source Metal teardown fix.
# CI with full Xcode produces a checksum-pinned artifact for normal users.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"

PIN="927cfce34f31707e17f2bff35c349632fb9e2c3a"
UPSTREAM_URL="https://github.com/ggml-org/whisper.cpp.git"
BASE_URL="https://github.com/ggml-org/whisper.cpp/releases/download/b5130/whisper-b5130-xcframework.zip"
BASE_SHA="033a43b0174e8cf9b366f72e4a428cdcf126f93ad1c87d3fa119a96bed6f231a"
DEST="${1:-$repo/.build/whisper-metal-teardown}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mywio-whisper.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT

command -v cmake >/dev/null
command -v git >/dev/null
command -v libtool >/dev/null
command -v xcodebuild >/dev/null
command -v xcrun >/dev/null
xcodebuild -version
# Fail closed on an unavailable Metal toolchain; never silently ship CPU-only.
xcrun --find metal >/dev/null
python3 -m unittest discover -s scripts/tests -p 'test_whisper_metal_patch.py'

echo "Fetching exact upstream source commit $PIN"
git init -q "$TEMP/source"
git -C "$TEMP/source" remote add origin "$UPSTREAM_URL"
git -C "$TEMP/source" fetch -q --no-tags --depth=1 origin "$PIN"
git -C "$TEMP/source" checkout -q --detach FETCH_HEAD
test "$(git -C "$TEMP/source" rev-parse HEAD)" = "$PIN"
python3 "$repo/scripts/patch-whisper-metal.py" "$TEMP/source/ggml/src/ggml-metal/ggml-metal-device.m"

echo "Building native universal Metal framework from patched source"
cmake -S "$TEMP/source" -B "$TEMP/build" -G Xcode \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="14.2" \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED=NO \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
  -DBUILD_SHARED_LIBS=OFF \
  -DWHISPER_BUILD_EXAMPLES=OFF \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_SERVER=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_METAL_USE_BF16=ON \
  -DGGML_BLAS_DEFAULT=ON \
  -DGGML_NATIVE=OFF \
  -DGGML_OPENMP=OFF \
  -DWHISPER_COREML=ON \
  -DWHISPER_COREML_ALLOW_FALLBACK=ON
cmake --build "$TEMP/build" --config Release --parallel 8

libs=(
  "$TEMP/build/src/Release/libwhisper.a"
  "$TEMP/build/src/Release/libparakeet.a"
  "$TEMP/build/ggml/src/Release/libggml.a"
  "$TEMP/build/ggml/src/Release/libggml-base.a"
  "$TEMP/build/ggml/src/Release/libggml-cpu.a"
  "$TEMP/build/ggml/src/ggml-metal/Release/libggml-metal.a"
  "$TEMP/build/ggml/src/ggml-blas/Release/libggml-blas.a"
  "$TEMP/build/src/Release/libwhisper.coreml.a"
)
for lib in "${libs[@]}"; do
  test -s "$lib" || { echo "Missing native lib: $lib" >&2; exit 1; }
done
libtool -static -o "$TEMP/combined.a" "${libs[@]}"

echo "Fetching original ABI-compatible official XCFramework scaffolding"
curl --fail --location --retry 3 --silent --show-error "$BASE_URL" -o "$TEMP/base.zip"
echo "$BASE_SHA  $TEMP/base.zip" | shasum -a 256 -c -
mkdir "$TEMP/extracted"
unzip -q "$TEMP/base.zip" -d "$TEMP/extracted"
BASE_FRAMEWORK="$(find "$TEMP/extracted" -maxdepth 3 -name whisper.xcframework -type d | head -1)"
test -n "$BASE_FRAMEWORK"
cp -R "$BASE_FRAMEWORK" "$TEMP/whisper.xcframework"

FRAMEWORK="$(find "$TEMP/whisper.xcframework" -type d -name whisper.framework \
  -path '*macos-arm64_x86_64*' | head -1)"
test -n "$FRAMEWORK"
rm -rf "$FRAMEWORK/_CodeSignature" "$FRAMEWORK/Versions/A/_CodeSignature"
SLICE="$(dirname "$FRAMEWORK")"
rm -rf "$SLICE/dSYMs/whisper.framework.dSYM" "$SLICE/dSYMs/whisper.dSYM" "$SLICE/whisper.dSYM"
python3 - "$TEMP/whisper.xcframework/Info.plist" "$FRAMEWORK/Resources/Info.plist" <<'PYTHON'
import pathlib
import plistlib
import sys

index, metadata = map(pathlib.Path, sys.argv[1:])
info = plistlib.loads(index.read_bytes())
for library in info["AvailableLibraries"]:
    if library["SupportedPlatform"] == "macos":
        library.pop("DebugSymbolsPath", None)
index.write_bytes(plistlib.dumps(info))
info = plistlib.loads(metadata.read_bytes())
info["MinimumOSVersion"] = "14.2"
metadata.write_bytes(plistlib.dumps(info))
PYTHON
TARGET="$FRAMEWORK/Versions/A/whisper"
test -f "$TARGET"
rm "$TARGET"
xcrun --sdk macosx clang++ -dynamiclib \
  -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -arch arm64 -arch x86_64 \
  -mmacosx-version-min=14.2 \
  -Wl,-force_load,"$TEMP/combined.a" \
  -framework Foundation -framework Metal -framework Accelerate -framework CoreML \
  -install_name "@rpath/whisper.framework/Versions/Current/whisper" \
  -o "$TARGET"

lipo -archs "$TARGET" | grep -q arm64
lipo -archs "$TARGET" | grep -q x86_64
test "$(otool -D "$TARGET" | tail -1)" = "@rpath/whisper.framework/Versions/Current/whisper"
xcrun --sdk macosx nm -g "$TARGET" > "$TEMP/symbols.txt"
grep -q "_whisper_init_from_file_with_params" "$TEMP/symbols.txt"
# Preserve Swift API module map, headers, plist and all other platform slices.
# Only replace the MAC universal Mach-O; the Whisper C ABI is unchanged.

ARCHIVE="$DEST/whisper-b5130-metal-teardown-p2-xcframework.zip"
rm -f "$ARCHIVE"
(cd "$TEMP" && zip -q -y -r "$ARCHIVE" whisper.xcframework)
archive_sha="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
printf '%s  %s\n' "$archive_sha" "$(basename "$ARCHIVE")" | tee "$DEST/SHA256SUMS"
swift package compute-checksum "$ARCHIVE" | tee "$DEST/swift-package-checksum.txt"
echo "Built native patched Whisper artifact: $ARCHIVE"
