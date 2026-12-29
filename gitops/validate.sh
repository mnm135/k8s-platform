#!/usr/bin/env bash
# Validates the Kubernetes manifests and the Orders chart with the release and values of every environment.

set -euo pipefail

cd "$(dirname "$0")/.."

kubernetes_version="1.36.0"
crd_schemas="https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
chart="charts/orders"

check_schemas() {
  kubeconform -strict -summary -kubernetes-version "$kubernetes_version" \
    -schema-location default -schema-location "$crd_schemas" "$@"
}

echo "gitops, policies:"
check_schemas \
  -ignore-filename-pattern 'values\.yaml$' \
  -ignore-filename-pattern '^gitops/envs/' \
  -ignore-filename-pattern 'kustomization\.yaml$' \
  gitops policies

# A file missing from kustomization.yaml is silently not deployed.
for file in gitops/apps/*/*.yaml; do
  name=$(basename "$file")
  [ "$name" != kustomization.yaml ] || continue
  NAME="$name" yq -e '.resources[] | select(. == strenv(NAME))' \
    "$(dirname "$file")/kustomization.yaml" >/dev/null 2>&1 || {
    echo "${file} is not listed in its kustomization.yaml" >&2
    exit 1
  }
done

for cluster in local eks-dev; do
  echo "gitops/apps/${cluster}:"
  kubectl kustomize "gitops/apps/${cluster}" | check_schemas
done

helm lint --strict "$chart"

for config in gitops/envs/*/orders/config.yaml; do
  yq -e '(.chartVersion | test("^[0-9]+\.[0-9]+\.[0-9]+$")) and (.imageTag | test("^sha-[0-9a-f]{7,40}$"))' \
    "$config" >/dev/null || {
    echo "${config} must set chartVersion: \"x.y.z\" and imageTag: \"sha-<commit>\"" >&2
    exit 1
  }
done

for values in gitops/envs/*/orders/values*.yaml; do
  dir=$(dirname "$values")
  env=$(basename "$(dirname "$dir")")
  tag=$(yq '.imageTag' "${dir}/config.yaml")
  args=(--values "${dir}/values.yaml" --set-string "image.tag=${tag}")
  if [[ $values != "${dir}/values.yaml" ]]; then
    args+=(--values "$values")
  fi
  if [[ $values == *-eks.yaml ]]; then
    # Placeholders for what the Argo CD cluster Secret provides on EKS.
    args+=(--set externalDatabase.host=db.example.com --set externalDatabase.secrets.master=example)
  fi

  echo "orders-${env} ($(basename "$values")):"
  helm lint --strict "$chart" "${args[@]}" --quiet
  helm template orders "$chart" --namespace "orders-${env}" "${args[@]}" | check_schemas
done
