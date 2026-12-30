#!/usr/bin/env bash
# Reads the raw output of terraform plan and prints only the lines that may be published.
set -euo pipefail

allow='^  # |^Plan: |^No changes\.|^Changes to Outputs:|^Note: Objects have changed'

{ grep -E "$allow" || {
  code=$?
  [ "$code" -eq 1 ] || exit "$code"
}; } |
  sed -E \
    -e ':ids' \
    -e 's/(^|[^0-9])[0-9]{12}([^0-9]|$)/\1************\2/' \
    -e 't ids' \
    -e 's/[[:alnum:]._%+-]+@[[:alnum:].-]+\.[[:alpha:]]{2,}/<e-mail>/g'
