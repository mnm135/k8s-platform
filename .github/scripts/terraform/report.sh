#!/usr/bin/env bash
# Prints the Markdown report of a sanitized plan: report.sh <plan file>
# Needs STACK, EXITCODE, HEAD_SHA, RUN_URL, APPLY_NOTE and ARTIFACT.
set -euo pipefail

plan=$1

case "$EXITCODE" in
  0) summary="No changes." ;;
  2) summary=$(grep -m1 -E '^(Plan:|Changes to Outputs:)' "$plan" || true) ;;
  *) summary="terraform plan failed (exit code ${EXITCODE}); the full output is the encrypted artifact plan-text-${ARTIFACT}." ;;
esac

# GitHub rejects comments over 65536 characters.
limit=60000
operations=$(head -c "$limit" "$plan")
if [ "$(wc -c <"$plan")" -gt "$limit" ]; then
  operations="${operations%$'\n'*}"$'\n... truncated.'
fi

cat <<EOF
### Terraform plan: \`${STACK}\`

**${summary}**

Commit ${HEAD_SHA:0:7}, [workflow run](${RUN_URL}). ${APPLY_NOTE}
Only the planned operations are shown; the full plan is the encrypted artifact \`plan-text-${ARTIFACT}\` of the run.

<details><summary>Planned operations</summary>

~~~
${operations}
~~~
</details>
EOF
