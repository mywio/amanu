#!/usr/bin/env bash
# Integration test the *rebuilt* whisper.framework with GGML's workaround
# explicitly disabled. This catches regressions that source-only tests miss.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
archive="${1:?usage: test-whisper-metal-teardown.sh WHISPER_XCFRAMEWORK_ZIP}"
test -f "$archive"
temp="$(mktemp -d "${TMPDIR:-/tmp}/whisper-test.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
unzip -q "$archive" -d "$temp"
fw="$(find "$temp" -type d -name whisper.framework -path '*macos-arm64_x86_64*' | head -1)"
test -n "$fw" && test -s "$fw/Versions/A/whisper"
# An ad-hoc local code signature is sufficient for native smoke on CI; make
# app will later seal the same binary with the user's configured identity.
codesign --force --sign - --timestamp=none "$fw"
frameworks="$(dirname "$fw")"
xcrun --sdk macosx clang -O1 \
  -I "$fw/Headers" \
  -F "$frameworks" \
  -Wl,-rpath,"$frameworks" \
  "$repo/scripts/tests/whisper_metal_teardown.c" \
  -framework whisper -framework Metal -framework Foundation -framework Accelerate \
  -o "$temp/metal-teardown"

for mode in --clean --leak; do
  echo "Metal teardown test $mode (residency sets enabled)"
  set +e
  env -u GGML_METAL_NO_RESIDENCY "$temp/metal-teardown" "$mode"
  status=$?
  set -e
  if [[ "$status" == 77 ]]; then
    echo "SKIP: hosted macOS runner has no Metal-capable GPU; source checks still run"
    exit 0
  fi
  if [[ "$status" != 0 ]]; then
    echo "Metal teardown test $mode failed with exit status $status" >&2
    exit "$status"
  fi
done
echo "PASS: both clean and deliberately leaked Metal buffers exit without SIGABRT"
