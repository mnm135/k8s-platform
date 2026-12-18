#!/usr/bin/env bash
set -euo pipefail

mode=${1:-}
case "$mode" in
  plan)
    allow='^  # |^Plan: |^No changes\.|^Changes to Outputs:|^Note: Objects have changed'
    ;;
  apply)
    addr='(module\.[A-Za-z0-9_-]+(\[[^]]*\])?\.)*(data\.)?[A-Za-z0-9_]+\.[A-Za-z0-9_-]+(\[[^]]*\])?'
    id='( \[id=[^]]*\])?'
    took='after [0-9hms.]+'
    elapsed='\[(id=[^]]*, )?[0-9hms]+ elapsed\]'
    ops="Creating\.\.\.|(Modifying|Destroying|Importing)\.\.\.${id}|Reading\.\.\."
    ops+="|Still (creating|modifying|destroying|reading)\.\.\. ${elapsed}"
    ops+="|(Creation|Modifications) complete ${took}${id}|Destruction complete ${took}"
    ops+="|Import complete${id}|Read complete ${took}${id}"
    allow="^${addr}: (${ops})\$|^Apply complete! Resources: [0-9a-z, ]+\.\$"
    ;;
  *)
    echo "usage: $0 plan|apply <raw-output >public-output" >&2
    exit 64
    ;;
esac

if sed --version >/dev/null 2>&1; then
  unbuffered=-u
else
  unbuffered=-l
fi

{ grep --line-buffered -E "$allow" || {
  code=$?
  [ "$code" -eq 1 ] || exit "$code"
}; } |
  sed "$unbuffered" -E \
    -e 's/\[id=[^]]*, ([0-9hms]+ elapsed)\]$/[\1]/' \
    -e 's/ \[id=[^]]*\]$//' \
    -e ':ids' \
    -e 's/(^|[^0-9])[0-9]{12}([^0-9]|$)/\1************\2/' \
    -e 't ids' \
    -e 's/[[:alnum:]._%+-]+@[[:alnum:].-]+\.[[:alpha:]]{2,}/<e-mail>/g'
