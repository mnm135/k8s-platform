#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

command="${1:-}"
env="${2:-}"

# Prod is not applied from a laptop: its state refuses these sessions.
case "${command}:${env}" in
  up:dev | plan:dev | destroy:dev | leftovers:dev | kubeconfig:dev) ;;
  *)
    echo "usage: AWS_PROFILE=<PlatformAdministrator profile> $0 up|plan|destroy|leftovers|kubeconfig dev" >&2
    exit 64
    ;;
esac

cluster="k8s-platform-${env}"
context="eks-${env}"
export AWS_REGION="eu-north-1"
repo_root=$(git rev-parse --show-toplevel)
export KUBECONFIG="${repo_root}/.local/kubeconfig-${env}"

read -r account_id caller_arn < <(aws sts get-caller-identity --query '[Account,Arn]' --output text) || {
  echo "No valid AWS session (aws sso login / AWS_PROFILE?)." >&2
  exit 1
}
if [[ "$caller_arn" != *:assumed-role/AWSReservedSSO_PlatformAdministrator_* ]]; then
  echo "AWS_PROFILE must be an Identity Center profile with PlatformAdministrator in workloads-${env}." >&2
  exit 1
fi
export TF_VAR_account_id="$account_id"
management_id=$(aws organizations describe-organization --query Organization.MasterAccountId --output text)
state_bucket="k8s-platform-tfstate-${management_id}"

# Only the account of this environment can read its state.
aws s3api head-object --bucket "$state_bucket" --key "envs/${env}/base/terraform.tfstate" >/dev/null || {
  echo "This session cannot read the ${env} state: wrong account?" >&2
  exit 1
}

k() { kubectl --context "$context" "$@"; }

write_kubeconfig() {
  mkdir -p "$(dirname "$KUBECONFIG")"
  aws eks update-kubeconfig --name "$cluster" --alias "$context" --kubeconfig "$KUBECONFIG"
  chmod 600 "$KUBECONFIG"
}

run_stack() {
  local stack=$1
  shift
  echo ">> envs/${env}/${stack}: terraform $*"
  terraform -chdir="${env}/${stack}" init -input=false -reconfigure -lockfile=readonly \
    -backend-config="bucket=${state_bucket}" >/dev/null
  terraform -chdir="${env}/${stack}" "$@" -lock-timeout=5m
}

set_stack_inputs() {
  local ip email
  ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com)
  export TF_VAR_api_access_ipv4="$ip"
  email=$(aws sesv2 list-email-identities --output text \
    --query "EmailIdentities[?IdentityType=='EMAIL_ADDRESS'].IdentityName")
  if [[ ! "$email" =~ ^[^[:space:]]+$ ]]; then
    echo "Expected exactly one e-mail identity in SES; the stack envs/${env}/base creates it." >&2
    exit 1
  fi
  export TF_VAR_notification_email="$email"
}

register_cluster() {
  local registry host master
  registry="${account_id}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  host=$(terraform -chdir="${env}/services" output -raw database_host)
  master=$(terraform -chdir="${env}/services" output -raw database_master_secret_name)
  CLUSTER_ENV="$env" REGISTRY="$registry" HOST="$host" MASTER="$master" yq '
    with(select(.kind == "Secret").metadata;
      .labels.env = strenv(CLUSTER_ENV) |
      .annotations.ecr_registry = strenv(REGISTRY) |
      .annotations.orders_database_host = strenv(HOST) |
      .annotations.orders_database_master_secret_name = strenv(MASTER))
    ' "${repo_root}/gitops/bootstrap/eks-cluster.yaml" |
    k apply --server-side --field-manager=k8s-platform-env -f -
}

upload_frontend() {
  local bucket image page
  bucket=$(terraform -chdir="${env}/edge" output -raw frontend_bucket)
  image=$(k -n "orders-${env}" get deployment orders-api -o jsonpath='{.spec.template.spec.containers[0].image}')
  page="${image##*:sha-}:apps/orders/index.html"
  echo ">> Uploading ${page}, the version of the API"
  git cat-file -e "$page" 2>/dev/null || git fetch --quiet origin main
  git cat-file -e "$page"
  git show "$page" | aws s3 cp - "s3://${bucket}/index.html" \
    --content-type "text/html; charset=utf-8" --cache-control no-cache
}

# Before anything is deleted: is there a cluster to clean up, and does it answer? Sets clean_cluster.
prepare_cluster_cleanup() {
  local found
  clean_cluster=false
  if [ "${SKIP_CLUSTER_CLEANUP:-false}" = true ]; then return; fi

  found=$(aws eks list-clusters --query "clusters[?@=='${cluster}']" --output text)
  if [ -z "$found" ]; then return; fi

  write_kubeconfig
  k --request-timeout=15s get namespaces >/dev/null || {
    echo "Cannot reach the API of ${cluster}. Nothing was deleted. If your IP address changed, run aws-up first; for a broken cluster set SKIP_CLUSTER_CLEANUP=true." >&2
    exit 1
  }
  clean_cluster=true
}

# Terraform does not know the load balancer and the nodes that controllers in the cluster created.
release_cluster_resources() {
  local controllers resource crd
  echo ">> Stopping Argo CD, it would recreate what is deleted next"
  controllers=$(k -n argocd get statefulset/argocd-application-controller \
    deployment/argocd-applicationset-controller --ignore-not-found -o name)
  # shellcheck disable=SC2086
  [ -z "$controllers" ] || k -n argocd scale $controllers --replicas=0
  k -n argocd wait pod --for=delete --timeout=120s \
    -l 'app.kubernetes.io/name in (argocd-application-controller,argocd-applicationset-controller)'

  # Evicted pods have no node to move to, so a budget would hold every drain for 10 minutes.
  k -n "orders-${env}" delete poddisruptionbudgets --all

  for resource in gateways.gateway.networking.k8s.io \
    nodepools.karpenter.sh nodeclaims.karpenter.sh ec2nodeclasses.karpenter.k8s.aws; do
    echo ">> Deleting ${resource}"
    crd=$(k get crd "$resource" --ignore-not-found -o name)
    [ -z "$crd" ] || k delete "$resource" -A --all --timeout=15m
  done
}

stop_on_karpenter_instances() {
  local found
  found=$(aws ec2 describe-instances --query 'Reservations[].Instances[].InstanceId' --output text \
    --filters "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" Name=tag-key,Values=karpenter.sh/nodepool \
    Name=instance-state-name,Values=pending,running,stopping,stopped)
  [ -z "$found" ] || {
    echo "Instances of Karpenter are still there, terminate them in EC2 and run destroy again: ${found}" >&2
    exit 1
  }
}

# Late control plane logs recreate the log group, and the next aws-up would fail on it.
delete_remaining_log_group() {
  local log_group found
  log_group="/aws/eks/${cluster}/cluster"
  found=$(aws logs describe-log-groups --log-group-name-prefix "$log_group" \
    --query "logGroups[?logGroupName=='${log_group}'].logGroupName" --output text)
  [ -z "$found" ] || aws logs delete-log-group --log-group-name "$log_group"
}

case "$command" in
  plan)
    set_stack_inputs
    for stack in network eks services edge; do run_stack "$stack" plan; done
    ;;
  up)
    for tool in kubectl helm yq; do
      command -v "$tool" >/dev/null || { echo "'${tool}' is not on PATH (see README)." >&2; exit 1; }
    done
    set_stack_inputs
    for stack in network eks services; do run_stack "$stack" apply; done
    write_kubeconfig
    register_cluster
    "${repo_root}/gitops/bootstrap/bootstrap.sh" "$context"
    aws elbv2 wait load-balancer-available --names "$cluster"
    run_stack edge apply
    upload_frontend
    url=$(terraform -chdir="${env}/edge" output -raw url)
    echo ">> ${url} is up and billed by the hour until: make aws-destroy ENV=${env}"
    ;;
  destroy)
    read -r -p "Everything in ${context} will be deleted, data included. Type ${context} to continue: " answer
    [ "$answer" = "$context" ] || { echo "Cancelled, nothing was changed." >&2; exit 1; }

    # The value does not matter for a destroy, and a missing identity must not block it.
    export TF_VAR_notification_email="unused@example.com"

    prepare_cluster_cleanup

    # No refresh for edge and services: they look up the ALB and the security group of the nodes, which may be gone already.
    run_stack edge destroy -refresh=false
    if [ "$clean_cluster" = true ]; then release_cluster_resources; fi
    stop_on_karpenter_instances
    run_stack services destroy -refresh=false
    run_stack eks destroy
    run_stack network destroy

    delete_remaining_log_group
    ./leftovers.sh
    ;;
  leftovers)
    ./leftovers.sh
    ;;
  kubeconfig)
    write_kubeconfig
    echo "export KUBECONFIG=${KUBECONFIG}"
    ;;
esac
