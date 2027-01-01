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
cat >"$tmp/bin/helm" <<'EOF'
#!/usr/bin/env bash
echo "helm $*" >>"$CALLS"
case "$1" in
  package) touch "$4/orders-0.1.0.tgz" ;;
  push) [ "$(grep -c '^helm push' "$CALLS")" -gt "$PUSH_FAILURES" ] ;;
esac
EOF
printf '#!/usr/bin/env bash\n' >"$tmp/bin/sleep"
chmod +x "$tmp"/bin/*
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

# check_publish <name> <expected exit code> <expected text> <failed pushes> <expected pushes>
check_publish() {
  PUSH_FAILURES=$4 CHART_DIR=charts/orders CHART_REPO=ghcr.io/example/charts \
    check "publish-chart: $1" "$2" "$3" ./publish-chart.sh
  [ "$(grep -c '^helm push .*/orders-0.1.0.tgz oci://ghcr.io/example/charts$' "$CALLS")" = "$5" ] ||
    fail "publish-chart: wrong push commands"
}

check_publish "first push succeeds" 0 "" 0 1
check_publish "third push succeeds" 0 "::warning::helm push failed." 2 3
check_publish "every push fails" 1 "failed after 3 attempts" 3 3

# commit_chart <version> <values>, prints the commit
commit_chart() {
  local origin="$tmp/origin"
  echo "version: $1" >"$origin/charts/orders/Chart.yaml"
  echo "$2" >"$origin/charts/orders/values.yaml"
  git -C "$origin" add .
  git -C "$origin" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q --allow-empty -m test
  git -C "$origin" rev-parse HEAD
}

# check_version <name> <expected exit code> <expected text> <base commit>, in a shallow clone as in CI
check_version() {
  rm -rf "$tmp/clone"
  git clone -q --depth=1 "file://$tmp/origin" "$tmp/clone"
  (cd "$tmp/clone" && check "check-chart-version: $1" "$2" "$3" "$scripts/check-chart-version.sh" "$4")
}

scripts=$PWD
export CHART_DIR=charts/orders
mkdir -p "$tmp/origin/$CHART_DIR"
git init -q "$tmp/origin"
base=$(commit_chart 0.9.0 a)

check_version "new branch" 0 "No base commit" 0000000000000000000000000000000000000000
check_version "no base commit" 0 "No base commit" ""
check_version "chart unchanged" 0 "charts/orders unchanged." "$base"
commit_chart 0.9.0 b >/dev/null
check_version "version not raised" 1 "must be raised above 0.9.0" "$base"
commit_chart 0.8.0 b >/dev/null
check_version "version lowered" 1 "must be raised above 0.9.0" "$base"
commit_chart 0.10.0 b >/dev/null
check_version "version raised" 0 "Chart version: 0.9.0 -> 0.10.0" "$base"
check_version "unknown base commit" 128 "" 1111111111111111111111111111111111111111

export DEV_CONFIG="$tmp/dev.yaml" PROD_CONFIG="$tmp/prod.yaml" REPO_URL=https://github.com/example/repo
export GITHUB_OUTPUT="$tmp/output" GITHUB_STEP_SUMMARY="$tmp/summary"

# check_promotion <name> <expected exit code> <expected text> <dev chart> <dev image>; prod has 0.1.0 and sha-1111111
check_promotion() {
  printf 'chartVersion: "%s"\nimageTag: "%s"\n' "$4" "$5" >"$DEV_CONFIG"
  printf 'chartVersion: "0.1.0"\nimageTag: "sha-1111111"\n' >"$PROD_CONFIG"
  : >"$GITHUB_OUTPUT"
  : >"$GITHUB_STEP_SUMMARY"
  check "prepare-promotion: $1" "$2" "$3" ./prepare-promotion.sh
}

check_promotion "nothing to promote" 0 "nothing to promote" 0.1.0 sha-1111111
[ ! -s "$GITHUB_OUTPUT" ] || fail "prepare-promotion: outputs without a change"
grep -qF "nothing to promote" "$GITHUB_STEP_SUMMARY" || fail "prepare-promotion: no summary"

check_promotion "new image and chart" 0 "" 0.2.0 sha-2222222
diff "$GITHUB_OUTPUT" - <<'EOF' || fail "prepare-promotion: wrong outputs"
changed=true
from_tag=sha-1111111
from_chart=0.1.0
to_tag=sha-2222222
to_chart=0.2.0
image_changes=[between the two images](https://github.com/example/repo/compare/1111111...2222222)
EOF
cmp "$DEV_CONFIG" "$PROD_CONFIG" || fail "prepare-promotion: prod does not have the dev release"

check_promotion "new chart only" 0 "image_changes=image unchanged" 0.2.0 sha-1111111

echo 'chartVersion: "0.2.0"' >"$DEV_CONFIG"
: >"$GITHUB_OUTPUT"
check "prepare-promotion: no image in dev" 1 "" ./prepare-promotion.sh
[ ! -s "$GITHUB_OUTPUT" ] || fail "prepare-promotion: outputs after an error"
