#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

command="${1:-}"
env="${2:-}"
region="eu-north-1"

stacks=(network eks services)

usage() {
  echo "usage: AWS_PROFILE=<PlatformAdministrator profile> $0 up|plan|destroy|leftovers|kubeconfig dev" >&2
  exit 64
}

case "$command" in
  up | plan | destroy | leftovers | kubeconfig) ;;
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

cluster="k8s-platform-${env}"
context="eks-${env}"
kubeconfig="$(git rev-parse --show-toplevel)/.local/kubeconfig-${env}"

require_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || {
      echo "'${tool}' is not on PATH (see README)." >&2
      exit 1
    }
  done
}

write_kubeconfig() {
  mkdir -p "$(dirname "$kubeconfig")"
  aws eks update-kubeconfig --region "$region" --name "$cluster" --alias "$context" \
    --kubeconfig "$kubeconfig"
  chmod 600 "$kubeconfig"
}

# What Argo CD needs to know about the account and is not in Git (ADR 0037). Visible in its UI: no passwords.
register_cluster() {
  local host master
  host=$(terraform -chdir="${env}/services" output -raw database_host) || exit 1
  master=$(terraform -chdir="${env}/services" output -raw database_master_secret_name) || exit 1
  KUBECONFIG="$kubeconfig" kubectl --context "$context" apply --server-side --field-manager=k8s-platform-env -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: argocd
---
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    env: "${env}"
  annotations:
    ecr_registry: "${account_id}.dkr.ecr.${region}.amazonaws.com"
    orders_database_host: "${host}"
    orders_database_master_secret_name: "${master}"
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
  config: '{"tlsClientConfig":{"insecure":false}}'
EOF
}

bootstrap_argocd() {
  echo ">> Argo CD on ${cluster}"
  write_kubeconfig
  register_cluster
  KUBECONFIG="$kubeconfig" ../../../gitops/bootstrap/bootstrap.sh "$context"
}

check_cluster_cleanup() {
  local found status
  cleanup=false
  found=$(aws eks list-clusters --region "$region" --query "clusters[?@=='${cluster}']" --output text) || exit 1
  [ -n "$found" ] || return 0
  status=$(aws eks describe-cluster --region "$region" --name "$cluster" --query cluster.status --output text) || exit 1
  case "$status" in
    ACTIVE | UPDATING) ;;
    *)
      echo ">> ${cluster} is ${status}: nothing to release inside the cluster"
      return 0
      ;;
  esac
  if [ "${SKIP_CLUSTER_CLEANUP:-false}" = true ]; then
    echo ">> SKIP_CLUSTER_CLEANUP=true: load balancers, volumes and nodes made by the cluster may stay" >&2
    return 0
  fi

  require_tools kubectl
  write_kubeconfig
  if ! KUBECONFIG="$kubeconfig" kubectl --context "$context" --request-timeout=15s get namespaces >/dev/null; then
    cat >&2 <<EOF
Cannot reach the API of ${cluster}, so its load balancers, volumes and Karpenter nodes cannot be deleted first.
Address of this machine changed: make aws-up ENV=${env}, then destroy again.
Cluster broken for good: SKIP_CLUSTER_CLEANUP=true make aws-destroy ENV=${env}, then check what is left.
EOF
    exit 1
  fi

  confirmed_list=$(mktemp)
  trap 'rm -f "$confirmed_list"' EXIT
  KUBECONFIG="$kubeconfig" ./release-cluster-resources.sh check "$context" "$confirmed_list"
  cleanup=true
}

release_cluster_resources() {
  KUBECONFIG="$kubeconfig" ./release-cluster-resources.sh release "$context" "$confirmed_list"
}

stop_on_karpenter_instances() {
  local found
  found=$(aws ec2 describe-instances --region "$region" \
    --filters "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" \
    Name=tag-key,Values=karpenter.sh/nodepool \
    Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId' --output text) || exit 1
  [ -n "$found" ] || return 0
  cat >&2 <<EOF
Instances started by Karpenter are still there: $(tr -s '[:space:]' ' ' <<<"$found")
Terraform does not know them, so terraform destroy was not started. The cleanup inside the cluster
may have deleted resources already. Terminate the instances in EC2, then destroy again.
EOF
  exit 1
}

allow_current_ip() {
  local ip
  ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com) || {
    echo "Cannot find the public address of this machine (checkip.amazonaws.com)." >&2
    exit 1
  }
  if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Unexpected answer from checkip.amazonaws.com, expected an IPv4 address." >&2
    exit 1
  fi
  export TF_VAR_api_public_access_cidrs="[\"${ip}/32\"]"
}

find_notification_email() {
  local found address status
  found=$(aws sesv2 list-email-identities --region "$region" --output text \
    --query "EmailIdentities[?IdentityType=='EMAIL_ADDRESS'].[IdentityName,VerificationStatus]") || return 1
  if [ -z "$found" ] || [ "$(wc -l <<<"$found")" -ne 1 ]; then
    echo "Expected one e-mail address among the SES identities of envs/${env}/base (docs/operations/email.md)." >&2
    return 1
  fi
  read -r address status <<<"$found"
  if [ "$status" != SUCCESS ]; then
    echo "WARNING: the recipient of order e-mails is not verified in SES (${status}), so no e-mail will be sent (docs/operations/email.md)." >&2
  fi
  export TF_VAR_notification_email="$address"
}

skip_without_dependency() {
  local found needs
  case "$1" in
    eks)
      needs="network"
      found=$(aws ec2 describe-vpcs --region "$region" --filters "Name=tag:Name,Values=${cluster}" \
        --query 'Vpcs[].VpcId' --output text) || exit 1
      ;;
    services)
      needs="cluster"
      found=$(aws eks list-clusters --region "$region" --query "clusters[?@=='${cluster}']" --output text) || exit 1
      ;;
    *) return 1 ;;
  esac
  [ -z "$found" ] || return 1
  echo ">> envs/${env}/${1}: skipped, the ${needs} is not there"
}

delete_late_log_group() {
  local group="/aws/eks/${cluster}/cluster" found
  found=$(aws eks list-clusters --region "$region" --query "clusters[?@=='${cluster}']" --output text) || exit 1
  if [ -n "$found" ]; then
    echo ">> Keeping the log group ${group}: the cluster still exists" >&2
    return 0
  fi
  found=$(aws logs describe-log-groups --region "$region" --log-group-name-prefix "$group" \
    --query 'logGroups[].logGroupName' --output text) || exit 1
  [ -n "$found" ] || return 0
  echo ">> Deleting the log group left by the deleted cluster: ${group}"
  aws logs delete-log-group --region "$region" --log-group-name "$group"
}

init_stack() {
  terraform -chdir="${env}/${1}" init -input=false -reconfigure -lockfile=readonly \
    -backend-config="bucket=${state_bucket}" >/dev/null
}

run_stack() {
  local stack=$1
  shift
  echo ">> envs/${env}/${stack}: terraform $*"
  init_stack "$stack" || return 1
  terraform -chdir="${env}/${stack}" "$@" -lock-timeout=5m
}

gateway_alb() {
  aws elbv2 describe-load-balancers --region "$region" \
    --query "LoadBalancers[?LoadBalancerName=='${cluster}'].LoadBalancerArn" --output text
}

wait_for_gateway() {
  echo ">> Waiting for the load balancer of the Gateway"
  KUBECONFIG="$kubeconfig" kubectl --context "$context" -n gateway wait \
    gateways.gateway.networking.k8s.io/platform --for=condition=Programmed --timeout=10m || {
    echo "The Gateway has no load balancer. See: kubectl -n gateway describe gateway platform" >&2
    exit 1
  }
  aws elbv2 wait load-balancer-available --region "$region" --names "$cluster"
}

upload_frontend() {
  local bucket image commit page
  bucket=$(terraform -chdir="${env}/edge" output -raw frontend_bucket)
  image=$(KUBECONFIG="$kubeconfig" kubectl --context "$context" -n "orders-${env}" get deployment orders-api \
    -o jsonpath='{.spec.template.spec.containers[0].image}')
  if [[ ! "$image" =~ :sha-([0-9a-f]{7,40})$ ]]; then
    echo "Cannot read the commit from the image of orders-api: '${image##*/}'." >&2
    exit 1
  fi
  commit=${BASH_REMATCH[1]}
  page="${commit}:apps/orders/index.html"
  git cat-file -e "$page" 2>/dev/null || git fetch --quiet origin main
  git cat-file -e "$page"
  echo ">> Uploading the frontend of ${commit}, the version of the API"
  git show "$page" | aws s3 cp - "s3://${bucket}/index.html" --region "$region" \
    --content-type "text/html; charset=utf-8" --cache-control no-cache
}

plan_edge() {
  local alb
  alb=$(gateway_alb)
  if [ -z "$alb" ]; then
    echo ">> envs/${env}/edge: skipped, the load balancer is not there"
    return 0
  fi
  run_stack edge plan
}

nothing_in_state() {
  local state
  init_stack "$1" || exit 1
  state=$(terraform -chdir="${env}/${1}" state pull) || exit 1
  ! grep -q '"mode": "managed"' <<<"$state" || return 1
  echo ">> envs/${env}/${1}: skipped, nothing in its state"
}

destroy_edge() {
  local alb
  if nothing_in_state edge; then return 0; fi
  alb=$(gateway_alb)
  if [ -n "$alb" ]; then
    run_stack edge destroy
  else
    # The stack looks the load balancer up, so a refresh would fail without it.
    run_stack edge destroy -refresh=false
  fi
}

destroy_services() {
  local nodes
  if nothing_in_state services; then return 0; fi
  nodes=$(aws ec2 describe-security-groups --region "$region" \
    --filters "Name=tag:karpenter.sh/discovery,Values=${cluster}" \
    --query 'SecurityGroups[].GroupId' --output text) || exit 1
  if [ -n "$nodes" ]; then
    run_stack services destroy
  else
    # The cluster was deleted outside Terraform. The stack looks this group up, as with edge above.
    run_stack services destroy -refresh=false
  fi
}

warn_without_alarm_email() {
  local topic="arn:aws:sns:${region}:${account_id}:${cluster}-alerts" confirmed
  if ! confirmed=$(aws sns list-subscriptions-by-topic --region "$region" --topic-arn "$topic" --output text \
    --query "Subscriptions[?Protocol=='email' && starts_with(SubscriptionArn, 'arn:')].SubscriptionArn"); then
    echo "WARNING: cannot check the e-mail subscription of ${cluster}-alerts." >&2
  elif [ -z "$confirmed" ]; then
    echo "WARNING: ${cluster}-alerts has no confirmed e-mail subscription, so nobody receives the alarms." >&2
  fi
}

explain_cloudfront_group() {
  local group
  group=$(aws ec2 describe-security-groups --region "$region" \
    --filters "Name=group-name,Values=CloudFront-VPCOrigins-Service-SG" \
    --query 'SecurityGroups[].GroupId' --output text) || return 0
  [ -n "$group" ] || return 0
  cat >&2 <<EOF
The security group that CloudFront made for its VPC origin is still there: ${group}
It is managed by AWS and blocks the deletion of the VPC. If Terraform stopped at the VPC, wait until
CloudFront removes it and run make aws-destroy ENV=${env} again.
EOF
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

  echo ">> Resources billed by the hour in ${region}, CloudFront and its web ACLs (us-east-1):"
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
  check "RDS snapshots" rds describe-db-snapshots --query 'DBSnapshots[].DBSnapshotIdentifier'
  check "Secrets" secretsmanager list-secrets --query 'SecretList[].Name'
  check "KMS keys" kms list-aliases --query "Aliases[?starts_with(AliasName, 'alias/k8s-platform')].AliasName"
  check "CloudFront distributions" cloudfront list-distributions --query 'DistributionList.Items[].Id'
  check "CloudFront VPC origins" cloudfront list-vpc-origins --query 'VpcOriginList.Items[].Id'
  region=us-east-1 check "CloudFront web ACLs" wafv2 list-web-acls --scope CLOUDFRONT --query 'WebACLs[].Name'

  if [ "$found" -ne 0 ]; then
    return 1
  fi
  echo "  none"
}

case "$command" in
  plan)
    allow_current_ip
    find_notification_email
    for stack in "${stacks[@]}"; do
      skip_without_dependency "$stack" || run_stack "$stack" plan
    done
    plan_edge
    ;;
  up)
    require_tools kubectl helm
    allow_current_ip
    find_notification_email
    for stack in "${stacks[@]}"; do run_stack "$stack" apply; done
    bootstrap_argocd
    wait_for_gateway
    run_stack edge apply
    upload_frontend
    url=$(terraform -chdir="${env}/edge" output -raw url)
    echo ">> ${url}"
    echo ">> ${env} is up and billed by the hour until: make aws-destroy ENV=${env}"
    warn_without_alarm_email
    ;;
  destroy)
    # The value does not matter for a destroy, and a missing identity must not block it.
    export TF_VAR_notification_email="unused@example.com"
    check_cluster_cleanup
    [ "$cleanup" = true ] || stop_on_karpenter_instances
    destroy_edge
    [ "$cleanup" = false ] || release_cluster_resources
    stop_on_karpenter_instances
    destroy_services
    skip_without_dependency eks || run_stack eks destroy
    run_stack network destroy || {
      explain_cloudfront_group
      exit 1
    }
    delete_late_log_group
    leftovers || {
      echo "Something billed by the hour is still there (see above)." >&2
      exit 1
    }
    ;;
  leftovers)
    leftovers
    ;;
  kubeconfig)
    write_kubeconfig
    echo "export KUBECONFIG=${kubeconfig}"
    ;;
esac
