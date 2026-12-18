#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

env="${1:-}"
case "$env" in
  dev | prod) ;;
  *)
    echo "usage: MEMBER_PROFILE=<profile> $0 dev|prod" >&2
    exit 64
    ;;
esac

: "${MEMBER_PROFILE:?Set MEMBER_PROFILE to an IAM Identity Center profile of workloads-${env}}"
mgmt_profile="${MGMT_PROFILE:-k8s-platform-mgmt}"
region="eu-north-1"

caller_account() {
  aws sts get-caller-identity --profile "$1" --query Account --output text
}

mgmt_id=$(caller_account "$mgmt_profile")
member_id=$(caller_account "$MEMBER_PROFILE")
expected_id=$(aws organizations list-accounts --profile "$mgmt_profile" \
  --query "Accounts[?Name=='workloads-${env}' && State=='ACTIVE'].Id" --output text)

if [ -z "$expected_id" ] || [ "$member_id" != "$expected_id" ]; then
  echo "MEMBER_PROFILE does not point to the account workloads-${env}." >&2
  exit 1
fi

export TF_VAR_env="$env"
export TF_VAR_account_id="$member_id"
export TF_VAR_management_account_id="$mgmt_id"

terraform init -input=false -reconfigure \
  -backend-config="bucket=k8s-platform-tfstate-${mgmt_id}" \
  -backend-config="key=bootstrap/member-${env}/terraform.tfstate" \
  -backend-config="region=${region}" \
  -backend-config="profile=${mgmt_profile}"

AWS_PROFILE="$MEMBER_PROFILE" terraform "${TF_COMMAND:-apply}"
