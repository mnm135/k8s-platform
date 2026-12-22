#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

command="${1:-}"
env="${2:-}"
region="eu-north-1"

stacks=(network)

usage() {
  echo "usage: AWS_PROFILE=<PlatformAdministrator profile> $0 up|plan|destroy|leftovers dev" >&2
  exit 64
}

case "$command" in
  up | plan | destroy | leftovers) ;;
  *) usage ;;
esac
case "$env" in
  dev) ;;
  prod)
    echo "prod is applied by the pipeline only; its state refuses laptop sessions (ADR 0024)." >&2
    exit 64
    ;;
  *) usage ;;
esac

read -r account_id caller_arn < <(aws sts get-caller-identity --query '[Account,Arn]' --output text) || {
  echo "No valid AWS session (aws sso login / AWS_PROFILE?)." >&2
  exit 1
}
if [[ "$caller_arn" != *:assumed-role/AWSReservedSSO_PlatformAdministrator_* ]]; then
  echo "AWS_PROFILE must be an Identity Center profile with PlatformAdministrator in workloads-${env}." >&2
  exit 1
fi
management_id=$(aws organizations describe-organization --query Organization.MasterAccountId --output text)
state_bucket="k8s-platform-tfstate-${management_id}"

if ! aws s3api head-object --bucket "$state_bucket" --key "envs/${env}/base/terraform.tfstate" \
  --region "$region" >/dev/null; then
  echo "This session cannot read the ${env} state: wrong account, or make aws-bootstrap was not run after the state policy change." >&2
  exit 1
fi

export TF_VAR_account_id="$account_id"

run_stack() {
  local stack=$1
  shift
  echo ">> envs/${env}/${stack}: terraform $*"
  terraform -chdir="${env}/${stack}" init -input=false -reconfigure -lockfile=readonly \
    -backend-config="bucket=${state_bucket}" >/dev/null
  terraform -chdir="${env}/${stack}" "$@" -lock-timeout=5m
}

leftovers() {
  local found=0 name output
  check() {
    name=$1
    shift
    if ! output=$(aws "$@" --region "$region" --output text); then
      echo "  ${name}: lookup failed"
      found=1
      return
    fi
    if [ -n "$output" ] && [ "$output" != "None" ]; then
      echo "  ${name}: $(tr -s '[:space:]' ' ' <<<"$output")"
      found=1
    fi
  }

  echo ">> Resources billed by the hour in ${region}:"
  check "NAT gateways" ec2 describe-nat-gateways \
    --filter Name=state,Values=pending,available,deleting,failed --query 'NatGateways[].NatGatewayId'
  check "Elastic IPs" ec2 describe-addresses --query 'Addresses[].AllocationId'
  check "Interface endpoints" ec2 describe-vpc-endpoints \
    --filters Name=vpc-endpoint-type,Values=Interface --query 'VpcEndpoints[].VpcEndpointId'
  check "EC2 instances" ec2 describe-instances \
    --filters Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId'
  check "EBS volumes" ec2 describe-volumes --query 'Volumes[].VolumeId'
  check "Load balancers" elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'
  # A Service of type LoadBalancer gets one when no load balancer controller handles it.
  check "Classic load balancers" elb describe-load-balancers \
    --query 'LoadBalancerDescriptions[].LoadBalancerName'
  check "EKS clusters" eks list-clusters --query 'clusters[]'
  check "RDS instances" rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier'

  if [ "$found" -ne 0 ]; then
    return 1
  fi
  echo "  none"
}

case "$command" in
  plan)
    for stack in "${stacks[@]}"; do run_stack "$stack" plan; done
    ;;
  up)
    for stack in "${stacks[@]}"; do run_stack "$stack" apply; done
    echo ">> ${env} is up and billed by the hour until: make aws-destroy ENV=${env}"
    ;;
  destroy)
    for ((i = ${#stacks[@]} - 1; i >= 0; i--)); do run_stack "${stacks[$i]}" destroy; done
    leftovers || {
      echo "Something billed by the hour is still there (see above)." >&2
      exit 1
    }
    ;;
  leftovers)
    leftovers
    ;;
esac
