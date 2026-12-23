#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")/../../.."

failed=0

values() {
  awk -v key="$1: " '{ sub(/^ *(- )?/, "") } index($0, key) == 1 { print substr($0, length(key) + 1) }' "$2"
}

expect() {
  local what=$1 expected=$2 actual=$3
  if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
    echo "${what}: Terraform needs '${expected}', gitops has '$(tr '\n' ' ' <<<"$actual" | sed 's/ $//')'" >&2
    failed=1
  fi
}

for class in gitops/platform/karpenter/eks-*/ec2nodeclass.yaml; do
  env=$(basename "$(dirname "$class")")
  env=${env#eks-}
  app="gitops/apps/eks-${env}/karpenter.yaml"
  eks="infra/terraform/envs/${env}/eks/main.tf"
  network="infra/terraform/envs/${env}/network/main.tf"

  cluster=$(sed -n 's/^  name *= *"\(.*\)"$/\1/p' "$eks")
  subnet_tag=$(sed -n 's/^  cluster_name *= *"\(.*\)"$/\1/p' "$network")
  ami=$(sed -n 's/^  node_ami_release_version *= *"[0-9.]*-\([0-9]*\)"$/\1/p' "$eks")

  expect "${app} clusterName" "$cluster" "$(values clusterName "$app")"
  expect "${app} interruptionQueue" "${cluster}-karpenter" "$(values interruptionQueue "$app")"
  expect "${class} instanceProfile" "${cluster}-karpenter-node" "$(values instanceProfile "$class")"
  expect "${class} discovery tags (subnets, security group)" "${subnet_tag}"$'\n'"${cluster}" \
    "$(values karpenter.sh/discovery "$class")"
  expect "${class} AMI alias" "al2023@v${ami}" "$(values alias "$class")"
done

exit "$failed"
