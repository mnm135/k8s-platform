#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

actual=$(./sanitize.sh <testdata/plan.input)
if ! diff <(echo "$actual") testdata/plan.expected || grep -q 'internal-value-not-to-publish' <<<"$actual"; then
  echo "FAIL sanitize.sh"
  exit 1
fi
echo "ok   sanitize.sh"
