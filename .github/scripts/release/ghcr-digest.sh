#!/usr/bin/env bash
# Prints the digest of an image or a chart in GHCR, nothing when it does not exist.

set -euo pipefail

ref=$1

if out=$(docker buildx imagetools inspect "$ref" --format '{{.Manifest.Digest}}' 2>&1); then
  if [[ ! "$out" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::Unexpected digest of ${ref}: ${out}" >&2
    exit 1
  fi
  echo "$out"
# Any other error must stop the release: a published tag would be overwritten.
elif ! grep -qF "${ref}: not found" <<<"$out"; then
  echo "$out" >&2
  echo "::error::Cannot tell whether ${ref} exists; run the job again." >&2
  exit 1
fi
