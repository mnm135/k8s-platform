#!/usr/bin/env bash
# Publishes a plan report as a pull request comment, one per stack: comment.sh <report file>
# Needs STACK, PR_NUMBER, GITHUB_REPOSITORY and GH_TOKEN.
set -euo pipefail

report=$1
marker="<!-- terraform-plan:${STACK} -->"

# Update the comment from the previous push instead of adding a new one.
id=$(gh api --paginate "repos/${GITHUB_REPOSITORY}/issues/${PR_NUMBER}/comments" \
  --jq ".[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"${marker}\"))) | .id" | tail -1)

if [ -n "$id" ]; then
  request=(-X PATCH "repos/${GITHUB_REPOSITORY}/issues/comments/${id}")
else
  request=(-X POST "repos/${GITHUB_REPOSITORY}/issues/${PR_NUMBER}/comments")
fi
{ echo "$marker"; cat "$report"; } | gh api "${request[@]}" -F body=@- >/dev/null
