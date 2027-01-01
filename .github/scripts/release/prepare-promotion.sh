#!/usr/bin/env bash
# Copies the release of dev to prod and describes the change in GITHUB_OUTPUT; no outputs when prod is up to date.

set -euo pipefail

: "${DEV_CONFIG:?}" "${PROD_CONFIG:?}" "${REPO_URL:?}" "${GITHUB_OUTPUT:?}" "${GITHUB_STEP_SUMMARY:?}"

if cmp -s "$DEV_CONFIG" "$PROD_CONFIG"; then
  echo "Prod already runs the dev release; nothing to promote." | tee -a "$GITHUB_STEP_SUMMARY"
  exit 0
fi

from_tag=$(yq -e '.imageTag' "$PROD_CONFIG")
from_chart=$(yq -e '.chartVersion' "$PROD_CONFIG")
to_tag=$(yq -e '.imageTag' "$DEV_CONFIG")
to_chart=$(yq -e '.chartVersion' "$DEV_CONFIG")

image_changes="image unchanged"
if [ "$from_tag" != "$to_tag" ]; then
  image_changes="[between the two images](${REPO_URL}/compare/${from_tag#sha-}...${to_tag#sha-})"
fi

cp "$DEV_CONFIG" "$PROD_CONFIG"
tee -a "$GITHUB_OUTPUT" <<EOF
changed=true
from_tag=${from_tag}
from_chart=${from_chart}
to_tag=${to_tag}
to_chart=${to_chart}
image_changes=${image_changes}
EOF
