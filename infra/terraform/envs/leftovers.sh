#!/usr/bin/env bash
# Lists what is still billed by the hour in the account. Run by env.sh, which checks the account.

set -euo pipefail

found=0

check() {
  local name=$1 output
  shift
  if ! output=$(aws "$@" --output text); then
    output="lookup failed"
  fi
  if [ -n "$output" ] && [ "$output" != "None" ]; then
    echo "  ${name}: $(tr -s '[:space:]' ' ' <<<"$output")"
    found=1
  fi
}

echo ">> Resources billed by the hour in ${AWS_REGION:?}, CloudFront and its web ACLs (us-east-1):"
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
check "Classic load balancers" elb describe-load-balancers \
  --query 'LoadBalancerDescriptions[].LoadBalancerName'
check "EKS clusters" eks list-clusters --query 'clusters[]'
check "RDS instances" rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier'
check "RDS snapshots" rds describe-db-snapshots --query 'DBSnapshots[].DBSnapshotIdentifier'
check "Secrets" secretsmanager list-secrets --query 'SecretList[].Name'
check "KMS keys" kms list-aliases --query "Aliases[?starts_with(AliasName, 'alias/k8s-platform')].AliasName"
check "CloudFront distributions" cloudfront list-distributions --query 'DistributionList.Items[].Id'
check "CloudFront VPC origins" cloudfront list-vpc-origins --query 'VpcOriginList.Items[].Id'
AWS_REGION=us-east-1 check "CloudFront web ACLs" wafv2 list-web-acls --scope CLOUDFRONT --query 'WebACLs[].Name'

if [ "$found" -ne 0 ]; then
  echo "Something billed by the hour is still there (see above)." >&2
  exit 1
fi
echo "  none"
