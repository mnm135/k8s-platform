#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

: "${TF_VAR_account_id:?Set TF_VAR_account_id to the management account ID}"
bucket="k8s-platform-tfstate-${TF_VAR_account_id}"
override="backend_override.tf"
trap 'rm -f "$override"' EXIT

# A wrong profile would otherwise show up only as a failed terraform init.
caller=$(aws sts get-caller-identity --query Account --output text) || {
  echo "No valid AWS session (aws login / AWS_PROFILE?)." >&2
  exit 1
}
if [ "$caller" != "$TF_VAR_account_id" ]; then
  echo "The AWS session is not in the account TF_VAR_account_id names." >&2
  exit 1
fi

if [ "${FIRST_RUN:-false}" != "true" ]; then
  terraform init -input=false -reconfigure -backend-config="bucket=${bucket}"
  terraform apply
  exit 0
fi

# list-buckets returns an empty result for a missing bucket, so any AWS error stops the script.
existing=$(aws s3api list-buckets --query "Buckets[?Name=='${bucket}'].Name" --output text)
if [ -n "$existing" ]; then
  echo "FIRST_RUN=true, but the state bucket ${bucket} already exists. Run without FIRST_RUN." >&2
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
