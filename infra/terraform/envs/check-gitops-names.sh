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

# The /24 ranges that modules/network gives to one kind of subnets in an environment.
subnet_ranges() {
  local network="infra/terraform/envs/$2/network/main.tf" first prefix zones i
  first=$(sed -n "s/^  $1 *= .*, 8, \([0-9]*\) + i.*/\1/p" infra/terraform/modules/network/main.tf)
  prefix=$(sed -n 's/^  vpc_cidr *= *"\([0-9]*\.[0-9]*\)\..*/\1/p' "$network")
  zones=$(sed -n 's/^  azs *= *//p' "$network" | tr ',' '\n' | grep -c '"' || true)
  for ((i = 0; i < zones; i++)); do echo "${prefix}.$((first + i)).0/24"; done
}

policy_cidrs() {
  awk -v key="  $1:" '$0 == key {f=1; next} f {print; exit}' "$2" | grep -o '[0-9.]*/[0-9]*' || true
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

controller_version=$(sed -n 's/^  load_balancer_controller_version *= *"\(.*\)"$/\1/p' infra/terraform/modules/eks-cluster/load_balancer_controller.tf)
for app in gitops/apps/eks-*/aws-load-balancer-controller.yaml; do
  env=$(basename "$(dirname "$app")")
  env=${env#eks-}
  class="gitops/platform/alb-gateway/eks-${env}/gatewayclass.yaml"
  cluster=$(sed -n 's/^  name *= *"\(.*\)"$/\1/p' "infra/terraform/envs/${env}/eks/main.tf")
  vpc=$(sed -n 's/^  name *= *"\(.*\)"$/\1/p' "infra/terraform/envs/${env}/network/main.tf")

  expect "${app} chart version (IAM policy)" "$controller_version" \
    "$(awk '/chart: aws-load-balancer-controller/ {f=1} f && /targetRevision:/ {print $2; exit}' "$app")"
  expect "${app} clusterName" "$cluster" "$(values clusterName "$app")"
  expect "${app} VPC tag" "$vpc" "$(values Name "$app")"
  expect "${class} security group" "${cluster}-alb" \
    "$(awk '/securityGroups:/ {f=1; next} f {print $2; exit}' "$class")"

  edge="infra/terraform/envs/${env}/edge/main.tf"
  hostname=$(sed -n 's/^  hostname *= *"\(.*\)"$/\1/p' "$edge")
  edge_name=$(sed -n 's/^  name *= *"\(.*\)"$/\1/p;/^}/q' "$edge")
  if [ "$edge_name" != "$cluster" ]; then
    echo "${edge} name: envs/${env}/eks has '${cluster}', edge has '${edge_name}'" >&2
    failed=1
  fi
  expect "${class} loadBalancerName" "$edge_name" \
    "$(values loadBalancerName "$class")"
  expect "gitops/platform/alb-gateway/eks-${env}/gateway.yaml hostname" "$hostname" \
    "$(values hostname "gitops/platform/alb-gateway/eks-${env}/gateway.yaml")"
  expect "envs/${env}/base certificates for the hostname" "$hostname" \
    "$(sed -n 's/^  app_hostname *= *"\(.*\)"$/\1/p' "infra/terraform/envs/${env}/base/dns.tf")"
done

for values in gitops/envs/*/orders/values-eks.yaml; do
  env=$(basename "$(dirname "$(dirname "$values")")")
  services="infra/terraform/envs/${env}/services/main.tf"
  name=$(sed -n 's/^  name *= *"\(.*\)"$/\1/p;/^}/q' "$services")

  expect "${services} name (cluster and VPC)" \
    "$(sed -n 's/^  name *= *"\(.*\)"$/\1/p' "infra/terraform/envs/${env}/eks/main.tf")" "$name"
  expect "${services} namespace" "orders-${env}" "$(sed -n 's/^  namespace *= *"\(.*\)"$/\1/p' "$services")"
  expect "${values} queue" "${name}-orders" "$(values name "$values")"
  expect "${values} event bus" "${name}-orders" "$(values bus "$values")"
  expect "${services} domain of the sender" "$(sed -n 's/^  zone_name *= *"\(.*\)"$/\1/p' "infra/terraform/envs/${env}/base/dns.tf")" \
    "$(sed -n 's/^  sender *= *".*@\(.*\)"$/\1/p' "$services")"
  expect "${values} migrator secret" "${name}/orders/migrator" "$(values migrator "$values")"
  expect "${values} app secret" "${name}/orders/app" "$(values app "$values")"

  expect "${values} subnets of the database" "$(subnet_ranges isolated_subnets "$env")" "$(policy_cidrs database "$values")"
  expect "${values} subnets of the ALB" "$(subnet_ranges load_balancer_subnets "$env")" "$(policy_cidrs gateway "$values")"
  expect "${values} hostname" "$(sed -n 's/^  hostname *= *"\(.*\)"$/\1/p' "infra/terraform/envs/${env}/edge/main.tf")" \
    "$(values hostname "$values")"
  gateway="gitops/platform/alb-gateway/eks-${env}/gateway.yaml"
  expect "${gateway} allowed namespaces" "[orders-${env}]" "$(values values "$gateway")"
done

exit "$failed"
