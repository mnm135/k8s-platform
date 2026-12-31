#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "FAIL $1"
  exit 1
}

actual=$(./sanitize.sh <testdata/plan.input)
if ! diff <(echo "$actual") testdata/plan.expected || grep -q 'internal-value-not-to-publish' <<<"$actual"; then
  fail "sanitize.sh"
fi
echo "ok   sanitize.sh"

export STACK=envs/dev/base ARTIFACT=envs-dev-base HEAD_SHA=0123456789abcdef
export RUN_URL=https://example.com/runs/1 APPLY_NOTE="Apply note."

EXITCODE=2 ./report.sh testdata/plan.expected >"$tmp/changes.md"
diff "$tmp/changes.md" testdata/report.expected || fail "report.sh: changes"

echo "No changes. Your infrastructure matches the configuration." >"$tmp/plan.txt"
EXITCODE=0 ./report.sh "$tmp/plan.txt" >"$tmp/no-changes.md"
grep -qxF '**No changes.**' "$tmp/no-changes.md" || fail "report.sh: no changes"

: >"$tmp/plan.txt"
EXITCODE=1 ./report.sh "$tmp/plan.txt" >"$tmp/failed.md"
grep -qF '**terraform plan failed (exit code 1);' "$tmp/failed.md" || fail "report.sh: failed plan"

line='  # aws_example.this will be created'
for _ in {1..2000}; do echo "$line"; done >"$tmp/plan.txt"
echo "Plan: 2000 to add, 0 to change, 0 to destroy." >>"$tmp/plan.txt"
EXITCODE=2 ./report.sh "$tmp/plan.txt" >"$tmp/long.md"
grep -qxF '**Plan: 2000 to add, 0 to change, 0 to destroy.**' "$tmp/long.md" || fail "report.sh: summary of a long plan"
grep -qxF '... truncated.' "$tmp/long.md" || fail "report.sh: long plan is not marked as truncated"
[ "$(wc -c <"$tmp/long.md")" -lt 65536 ] || fail "report.sh: long plan is over the comment limit"
grep -qxF "$line" "$tmp/long.md" || fail "report.sh: long plan has no operations"
if grep -F '  #' "$tmp/long.md" | grep -qvxF "$line"; then fail "report.sh: long plan is cut in the middle of a line"; fi
echo "ok   report.sh"
