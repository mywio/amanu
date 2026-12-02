#!/usr/bin/env bash
# Safe MyWio recording export: upload two aligned audio tracks and meta.json.
# Invoked from Amanu on_stop <session_dir> or the retry scanner.
set -euo pipefail

[[ $# -eq 1 && -d "$1" ]] || { echo "usage: $0 SESSION_DIR" >&2; exit 2; }
session_dir="$(cd "$1" && pwd -P)"
config="$HOME/.config/mywio-capture/gcs.env"
if [[ -f "$config" ]]; then
  # User-owned configuration only: protect it with chmod 600.
  # shellcheck disable=SC1090
  source "$config"
fi
: "${MYWIO_GCS_BUCKET:?set MYWIO_GCS_BUCKET in ~/.config/mywio-capture/gcs.env}"
[[ "$MYWIO_GCS_BUCKET" == gs://* ]] || { echo "expected gs:// bucket" >&2; exit 2; }

gcloud_bin="${MYWIO_GCLOUD:-}"
if [[ -z "$gcloud_bin" ]]; then
  for binary in /opt/homebrew/bin/gcloud /usr/local/bin/gcloud "$HOME/google-cloud-sdk/bin/gcloud"; do
    [[ -x "$binary" ]] && { gcloud_bin="$binary"; break; }
  done
fi
if [[ -z "$gcloud_bin" ]]; then
  gcloud_bin="$(command -v gcloud || true)"
fi
[[ -n "$gcloud_bin" ]] || { echo "gcloud CLI not found" >&2; exit 2; }

for file in input.m4a output.m4a meta.json; do
  [[ -s "$session_dir/$file" ]] || {
    echo "incomplete session; missing $session_dir/$file — retaining local files" >&2
    exit 1
  }
done

session_name="$(basename "$session_dir")"
prefix="${MYWIO_GCS_PREFIX:-recordings}"
prefix="${prefix#/}"
prefix="${prefix%/}"
destination="${MYWIO_GCS_BUCKET%/}/$prefix/$session_name"

local_md5() {
  openssl dgst -md5 -binary "$1" | openssl base64 -A
}

remote_md5() {
  "$gcloud_bin" storage objects describe "$1" --format='value(md5_hash)' 2>/dev/null || true
}

for file in input.m4a output.m4a meta.json; do
  source_file="$session_dir/$file"
  target="$destination/$file"
  checksum="$(local_md5 "$source_file")"
  existing="$(remote_md5 "$target")"
  if [[ -n "$existing" ]]; then
    [[ "$existing" == "$checksum" ]] || {
      echo "GCS object exists with different contents: $target" >&2
      exit 1
    }
    echo "already verified: $target"
    continue
  fi
  # Create-only precondition protects previously uploaded content.
  if ! "$gcloud_bin" storage cp "$source_file" "$target" --if-generation-match=0; then
    [[ "$(remote_md5 "$target")" == "$checksum" ]] || {
      echo "upload failed or checksum mismatch: $target" >&2
      exit 1
    }
  fi
  [[ "$(remote_md5 "$target")" == "$checksum" ]] || {
    echo "remote checksum mismatch: $target" >&2
    exit 1
  }
  echo "uploaded and verified: $target"
done

# Local recording deletion is deliberately NOT implemented here.
printf 'verified %s\n' "$destination"
