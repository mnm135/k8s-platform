#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
export CALLS="$tmp/calls" ECR_DIGEST="$tmp/ecr-digest"

cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$CALLS"
if [ -n "${DOCKER_ERROR:-}" ]; then echo "$DOCKER_ERROR" >&2; exit 1; fi
case "$3" in
  inspect) echo "$GHCR_DIGEST" ;;
  create) echo "$COPIED_DIGEST" >"$ECR_DIGEST" ;;
esac
EOF
cat >"$tmp/bin/aws" <<'EOF'
#!/usr/bin/env bash
if [ -n "${AWS_ERROR:-}" ]; then echo "$AWS_ERROR" >&2; exit 254; fi
if [ ! -s "$ECR_DIGEST" ]; then echo "An error occurred (ImageNotFoundException)" >&2; exit 254; fi
cat "$ECR_DIGEST"
EOF
chmod +x "$tmp/bin/docker" "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH"

digest=sha256:$(printf 'a%.0s' {1..64})
other=sha256:$(printf 'b%.0s' {1..64})
ref=ghcr.io/example/orders:sha-1234567

# check <name> <expected exit code> <expected text in the output> <command...>
check() {
  local name=$1 want=$2 text=$3 code=0
  shift 3
  : >"$CALLS"
  "$@" >"$tmp/stdout" 2>"$tmp/stderr" || code=$?
  if [ "$code" != "$want" ] ||
    { [ -n "$text" ] && ! grep -qF -- "$text" "$tmp/stdout" "$tmp/stderr"; }; then
    echo "FAIL ${name}: exit code ${code}, expected ${want} and '${text}'"
    cat "$tmp/stdout" "$tmp/stderr"
    exit 1
  fi
  echo "ok   ${name}"
}

copied() { grep -q 'imagetools create' "$CALLS"; }

fail() {
  echo "FAIL $1"
  exit 1
}

GHCR_DIGEST=$digest check "ghcr-digest: artifact exists" 0 "$digest" ./ghcr-digest.sh "$ref"
[ "$(cat "$tmp/stdout")" = "$digest" ] || fail "ghcr-digest: stdout is not just the digest"

DOCKER_ERROR="ERROR: ${ref}: not found" check "ghcr-digest: artifact missing" 0 "" ./ghcr-digest.sh "$ref"
[ ! -s "$tmp/stdout" ] || fail "ghcr-digest: output for a missing artifact"

DOCKER_ERROR="ERROR: 403 Forbidden" check "ghcr-digest: registry error" 1 "Cannot tell whether" ./ghcr-digest.sh "$ref"
DOCKER_ERROR="ERROR: lookup ghcr.io: host not found" check "ghcr-digest: other 'not found'" 1 "Cannot tell whether" ./ghcr-digest.sh "$ref"
GHCR_DIGEST="" check "ghcr-digest: no digest" 1 "Unexpected digest" ./ghcr-digest.sh "$ref"
[ ! -s "$tmp/stdout" ] || fail "ghcr-digest: error on stdout"

export IMAGE=ghcr.io/example/orders DIGEST=$digest TAG=sha-1234567
export REGISTRY=registry.example.com ECR_REPOSITORY=orders COPIED_DIGEST=$digest

echo "$digest" >"$ECR_DIGEST"
check "copy-to-ecr: image exists" 0 "skipping the copy" ./copy-to-ecr.sh
if copied; then fail "copy-to-ecr: copied an existing image"; fi

: >"$ECR_DIGEST"
check "copy-to-ecr: image missing" 0 "orders:sha-1234567@${digest}" ./copy-to-ecr.sh
grep -qxF "docker buildx imagetools create --prefer-index=false --tag registry.example.com/orders:sha-1234567 ${IMAGE}@${digest}" "$CALLS" ||
  fail "copy-to-ecr: wrong copy command"

echo "$other" >"$ECR_DIGEST"
check "copy-to-ecr: other digest in ECR" 1 "in ECR but" ./copy-to-ecr.sh
if copied; then fail "copy-to-ecr: overwrote an existing tag"; fi

: >"$ECR_DIGEST"
COPIED_DIGEST=$other check "copy-to-ecr: digest changed by the copy" 1 "in ECR but" ./copy-to-ecr.sh

: >"$ECR_DIGEST"
DOCKER_ERROR="ERROR: push failed" check "copy-to-ecr: copy failed" 1 "push failed" ./copy-to-ecr.sh

AWS_ERROR="An error occurred (AccessDeniedException)" check "copy-to-ecr: access denied" 1 "Cannot tell whether" ./copy-to-ecr.sh
if copied; then fail "copy-to-ecr: copied after an AWS error"; fi

DIGEST=latest check "copy-to-ecr: invalid digest" 1 "Unexpected digest" ./copy-to-ecr.sh
if copied; then fail "copy-to-ecr: copied an invalid digest"; fi
