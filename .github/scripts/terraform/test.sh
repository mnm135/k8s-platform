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

mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--jq*)
    if [ -n "${READ_ERROR:-}" ]; then echo "$READ_ERROR" >&2; exit 1; fi
    jq -r "${!#}" "$COMMENTS"
    ;;
  *) echo "$*" >"$REQUEST"; cat >"$BODY" ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" COMMENTS="$tmp/comments.json" REQUEST="$tmp/request" BODY="$tmp/body"
export GITHUB_REPOSITORY=example/repo PR_NUMBER=7
echo "The report" >"$tmp/report.md"

# check_comment <name> <expected request> <comments in the pull request>
check_comment() {
  echo "$3" >"$COMMENTS"
  : >"$REQUEST"
  : >"$BODY"
  ./comment.sh "$tmp/report.md"
  [ "$(cat "$REQUEST")" = "api $2 -F body=@-" ] || fail "comment.sh: $1: $(cat "$REQUEST")"
  diff "$BODY" <(printf '<!-- terraform-plan:envs/dev/base -->\nThe report\n') || fail "comment.sh: $1: wrong body"
}

create="-X POST repos/example/repo/issues/7/comments"
check_comment "first comment" "$create" '[]'
check_comment "no comment of this stack" "$create" '[
  {"id": 1, "user": {"login": "someone"}, "body": "<!-- terraform-plan:envs/dev/base -->"},
  {"id": 2, "user": {"login": "github-actions[bot]"}, "body": "<!-- terraform-plan:foundation -->"}
]'
check_comment "update" "-X PATCH repos/example/repo/issues/comments/3" '[
  {"id": 2, "user": {"login": "github-actions[bot]"}, "body": "<!-- terraform-plan:foundation -->"},
  {"id": 3, "user": {"login": "github-actions[bot]"}, "body": "<!-- terraform-plan:envs/dev/base -->\nOld report"}
]'

: >"$REQUEST"
if READ_ERROR="HTTP 403" ./comment.sh "$tmp/report.md" 2>/dev/null; then fail "comment.sh: ignores an API error"; fi
[ ! -s "$REQUEST" ] || fail "comment.sh: writes after a failed read"
echo "ok   comment.sh"
