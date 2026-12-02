#!/usr/bin/env bash
# Replay uploads after the Mac has been offline. Schedule with launchd/cron.
set -euo pipefail
root="${1:-${HOME}/Recordings}"
[[ -d "$root" ]] || exit 0
here="$(cd "$(dirname "$0")" && pwd -P)"
failures=0
while IFS= read -r -d '' meta; do
  dir="$(dirname "$meta")"
  [[ -s "$dir/input.m4a" && -s "$dir/output.m4a" ]] || continue
  if ! bash "$here/mywio-upload-gcs.sh" "$dir"; then
    failures=$((failures + 1))
  fi
done < <(find "$root" -type f -name 'meta.json' -print0)
[[ "$failures" -eq 0 ]] || { echo "$failures uploads failed" >&2; exit 1; }
