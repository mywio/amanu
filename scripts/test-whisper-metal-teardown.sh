#!/usr/bin/env bash
# Integration test the *rebuilt* whisper.framework with GGML's workaround
# explicitly disabled. This catches regressions that source-only tests miss.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
allow_vm=0
if [[ "${1:-}" == --allow-paravirtual-smoke ]]; then
  allow_vm=1
  shift
fi
if [[ $# != 1 || "$1" == -* ]]; then
  echo "Usage: $0 [--allow-paravirtual-smoke] ARCHIVE_OR_FRAMEWORK" >&2
  exit 2
fi
archive="$1"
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
xcrun --sdk macosx clang -O1 -x objective-c -fobjc-arc \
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
  grep -Eq 'use residency sets[[:space:]]+=[[:space:]]+true$' "$log"
  grep -Fq 'creating a residency set collection' "$log"
  if [[ "$mode" == --clean ]]; then
    grep -Fxq 'clean Metal buffer shutdown' "$log"
    if grep -q 'still registered at teardown' "$log"; then
      echo "Unexpected live residency sets after clean shutdown" >&2
      exit 1
    fi
  else
    grep -Fxq 'unreleased Metal buffer shutdown' "$log"
  fi
done

# Never infer device capabilities from the runner label or a missing log.
paravirtual_nil() {
  local file
  for file in "$temp/--clean.log" "$temp/--leak.log"; do
    [[ "$(grep '^METAL_PROBE device=' "$file")" == 'METAL_PROBE device=Apple Paravirtual device' ]] || return 1
    [[ "$(grep '^METAL_PROBE residency_set=' "$file")" == 'METAL_PROBE residency_set=nil' ]] || return 1
    grep -Fxq 'ggml_metal_init: picking default device: Apple Paravirtual device' "$file" || return 1
  done
}

leak="$temp/--leak.log"
if grep -Eq '[1-9][0-9]* residency set\(s\) still registered at teardown' "$leak"; then
  echo "VALIDATION: positive residency count and clean exit verified in leak mode"
elif [[ "$allow_vm" == 1 ]] && paravirtual_nil; then
  echo "VALIDATION: PARAVIRTUAL SMOKE ONLY (nil MTLResidencySet). Before publishing or pinning, run scripts/test-whisper-metal-teardown.sh without the flag on physical Apple Silicon."
elif [[ "$archive" == */Amanu.app/Contents/Frameworks/whisper.framework && -d "$archive" ]] &&
     grep -Fq 'ce0a6695b429326af947d77e09744b7dae4d3f5c2e4d4152eb4c84041b5d6bd8' "$repo/Package.swift" &&
     [[ "$(plutil -extract MinimumOSVersion raw "$fw/Resources/Info.plist")" == 13.3 ]]; then
  # Legacy p1 compiled out the DEBUG count. Rebuilt p2 has minimum OS 14.2.
  echo "VALIDATION: bundled p1 process exit only (no residency count)"
else
  echo "FAIL: --leak did not report a positive residency count at teardown." >&2
  if grep -Fxq 'METAL_PROBE residency_set=nil' "$leak"; then
    echo "The host GPU returned a nil MTLResidencySet. A paravirtual VM may lack support. Run strict verification on physical Apple Silicon." >&2
  else
    echo "Check the probe, ggml set registration and destructor logging in teardown.log." >&2
  fi
  exit 1
fi
