#!/usr/bin/env bash
# Integration test the *rebuilt* whisper.framework with GGML's workaround
# explicitly disabled. This catches regressions that source-only tests miss.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
archive="${1:?usage: test-whisper-metal-teardown.sh WHISPER_XCFRAMEWORK_ZIP}"
if [[ "$(uname -m)" != arm64 ]] || (( $(sw_vers -productVersion | cut -d. -f1) < 15 )); then
  echo "Residency tests require Apple Silicon running macOS 15 or newer" >&2
  exit 1
fi
temp="$(mktemp -d "${TMPDIR:-/tmp}/whisper-test.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
if [[ -d "$archive" ]]; then
  ditto "$archive" "$temp/whisper.framework"
  fw="$temp/whisper.framework"
else
  unzip -q "$archive" -d "$temp"
  fw="$(find "$temp" -type d -name whisper.framework -path '*macos-arm64_x86_64*' | head -1)"
fi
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
  log="$temp/$mode.log"
  env -u GGML_METAL_NO_RESIDENCY "$temp/metal-teardown" "$mode" 2>&1 | tee "$log"
  grep -Eq 'use residency sets + = true' "$log"
  grep -Fq 'creating a residency set collection' "$log"
  if [[ "$mode" == --leak ]]; then
    grep -Fq 'unreleased Metal buffer shutdown' "$log"
    # p1 emits the count at DEBUG, compiled out of the release binary.
    # Only the pinned app bundle gets this compatibility path. All rebuilt
    # candidates and future pins must show a nonzero count at teardown.
    if [[ -d "$archive" ]] && grep -Fq 'ce0a6695b429326af947d77e09744b7dae4d3f5c2e4d4152eb4c84041b5d6bd8' "$repo/Package.swift"; then
      echo "Bundled p1: verified residency-enabled allocation and clean process exit only"
      continue
    fi
    grep -Eq '[1-9][0-9]* residency set\(s\) still registered at teardown' "$log"
  else
    grep -Fxq 'clean Metal buffer shutdown' "$log"
    if grep -q 'still registered at teardown' "$log"; then
      echo "Unexpected live residency sets after clean shutdown" >&2
      exit 1
    fi
  fi
done
echo "PASS: clean and leaked Metal buffers exited with residency enabled"
