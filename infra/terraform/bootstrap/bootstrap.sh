#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

: "${TF_VAR_account_id:?Set TF_VAR_account_id to the management account ID}"
region="${TF_VAR_region:-eu-north-1}"
first_run="${FIRST_RUN:-false}"

bucket="k8s-platform-tfstate-${TF_VAR_account_id}"
override="backend_override.tf"
trap 'rm -f "$override"' EXIT

# A wrong profile would otherwise show up only as a failed bucket lookup.
caller=$(aws sts get-caller-identity --query Account --output text) || {
  echo "No valid AWS session (aws login / AWS_PROFILE?)." >&2
  exit 1
}
if [ "$caller" != "$TF_VAR_account_id" ]; then
  echo "The AWS session is not in the account TF_VAR_account_id names." >&2
  exit 1
fi

set +e
head_output=$(aws s3api head-bucket --bucket "$bucket" --region "$region" 2>&1)
head_code=$?
set -e

if [ "$first_run" != "true" ]; then
  if [ "$head_code" -ne 0 ]; then
    echo "Cannot reach the state bucket ${bucket}:" >&2
    echo "$head_output" >&2
    echo "For the very first run (no bucket yet) set FIRST_RUN=true." >&2
    exit 1
  fi
  echo ">> State bucket exists, using the S3 backend."

  terraform init -input=false -reconfigure -backend-config="bucket=${bucket}"
  terraform apply
  exit 0
fi

if [ "$head_code" -eq 0 ]; then
  echo "FIRST_RUN=true, but the state bucket ${bucket} already exists. Run without FIRST_RUN." >&2
  exit 1
fi
if ! grep -q -E '\(404\)|Not Found' <<<"$head_output"; then
  echo "FIRST_RUN=true, but the bucket lookup failed for another reason than 'not found':" >&2
  echo "$head_output" >&2
  exit 1
fi

echo ">> State bucket ${bucket} not found: first run with a local backend."
cat >"$override" <<'OVERRIDE'
terraform {
  backend "local" {}
}
OVERRIDE
terraform init -input=false -reconfigure
terraform apply

echo ">> Moving state into s3://${bucket}/bootstrap/terraform.tfstate"
rm -f "$override"
terraform init -input=false -migrate-state -force-copy -backend-config="bucket=${bucket}"
terraform state list >/dev/null
rm -f terraform.tfstate terraform.tfstate.backup
echo ">> Done. Bootstrap state now lives in S3."
