#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

: "${TF_VAR_account_id:?Set TF_VAR_account_id to the management account ID}"
region="${TF_VAR_region:-eu-north-1}"

bucket="k8s-platform-tfstate-${TF_VAR_account_id}"
override="backend_override.tf"
trap 'rm -f "$override"' EXIT

if aws s3api head-bucket --bucket "$bucket" --region "$region" 2>/dev/null; then
  echo ">> State bucket exists, using the S3 backend."
  terraform init -input=false -backend-config="bucket=${bucket}"
  terraform apply
  exit 0
fi

echo ">> State bucket ${bucket} not found: first run with a local backend."
cat >"$override" <<'EOF'
terraform {
  backend "local" {}
}
EOF
terraform init -input=false -reconfigure
terraform apply

echo ">> Moving state into s3://${bucket}/bootstrap/terraform.tfstate"
rm -f "$override"
terraform init -input=false -migrate-state -force-copy -backend-config="bucket=${bucket}"
terraform state list >/dev/null
rm -f terraform.tfstate terraform.tfstate.backup
echo ">> Done. Bootstrap state now lives in S3."
