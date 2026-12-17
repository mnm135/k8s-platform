#!/usr/bin/env bash

set -euo pipefail

dir=$(cd "$(dirname "$0")" && pwd)
failed=0

for mode in plan apply; do
  actual=$("$dir/sanitize.sh" "$mode" <"$dir/testdata/$mode.input")
  if [ "$actual" != "$(cat "$dir/testdata/$mode.expected")" ] ||
    grep -q 'internal-value-not-to-publish' <<<"$actual"; then
    echo "FAIL $mode"
    diff <(echo "$actual") "$dir/testdata/$mode.expected" || true
    failed=1
  else
    echo "ok   $mode"
  fi
done
exit "$failed"
