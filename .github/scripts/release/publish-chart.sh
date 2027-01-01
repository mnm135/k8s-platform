#!/usr/bin/env bash
# Packages CHART_DIR and pushes it to CHART_REPO, with retries: GHCR sometimes fails for a moment.

set -euo pipefail

: "${CHART_DIR:?}" "${CHART_REPO:?}"

dist=$(mktemp -d)
trap 'rm -rf "$dist"' EXIT
helm package "$CHART_DIR" --destination "$dist"

for delay in 0 15 30; do
  sleep "$delay"
  if helm push "$dist"/*.tgz "oci://${CHART_REPO}"; then
    exit 0
  fi
  echo "::warning::helm push failed."
done
echo "::error::helm push failed after 3 attempts."
exit 1
