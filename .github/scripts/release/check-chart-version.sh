#!/usr/bin/env bash
# Fails when CHART_DIR changed since the base commit but its version was not raised: check-chart-version.sh <base commit>

set -euo pipefail

: "${CHART_DIR:?}"
base=${1:-}

if [[ "$base" =~ ^0*$ ]]; then
  echo "No base commit to compare with."
  exit 0
fi

git fetch --no-tags --depth=1 origin "$base"
if git diff --quiet "$base" HEAD -- "$CHART_DIR"; then
  echo "${CHART_DIR} unchanged."
  exit 0
fi

old=$(git show "${base}:${CHART_DIR}/Chart.yaml" | yq -e '.version')
new=$(yq -e '.version' "${CHART_DIR}/Chart.yaml")
echo "Chart version: ${old} -> ${new}"
if ! printf '%s\n' "$old" "$new" | sort -V -C -u; then
  echo "::error file=${CHART_DIR}/Chart.yaml::${CHART_DIR} changed, so 'version' must be raised above ${old}."
  exit 1
fi
