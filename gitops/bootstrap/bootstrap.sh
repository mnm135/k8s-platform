#!/usr/bin/env bash
# Installs Argo CD once with Helm, hands it over to Git and waits until the platform is ready.
# Safe to run again. For EKS set KUBECONFIG first (make aws-up).

set -euo pipefail

cd "$(dirname "$0")/../.."

cluster="${1:-}"
case "$cluster" in
  local) context="kind-k8s-platform" ;;
  eks-dev) context="eks-dev" ;;
  *)
    echo "usage: $0 local|eks-dev" >&2
    exit 64
    ;;
esac

app="gitops/apps/base/argocd.yaml"
version=$(awk '/chart: argo-cd/ {f=1} f && /targetRevision:/ {print $2; exit}' "$app")
[ -n "$version" ] || {
  echo "No argo-cd chart version in ${app}." >&2
  exit 1
}

k() { kubectl --context "$context" "$@"; }
h() { helm --kube-context "$context" "$@"; }

deployed=$(h list -n argocd --deployed -q)
if grep -qx argocd <<<"$deployed"; then
  echo "Argo CD already installed, it is now managed from Git (skipping Helm)."
else
  if h status argocd -n argocd >/dev/null 2>&1; then
    echo "Removing an unfinished Argo CD release before installing again."
    h uninstall argocd -n argocd --wait
  fi
  h install argocd argo-cd \
    --repo https://argoproj.github.io/argo-helm --version "$version" \
    --namespace argocd --create-namespace \
    --values gitops/platform/argocd/values.yaml --wait --timeout 10m
fi

k apply -f "gitops/bootstrap/${cluster}.yaml"
k -n argocd wait application/root --for=jsonpath='{.status.operationState.phase}'=Succeeded --timeout=600s
k -n argocd wait applications --all --for=jsonpath='{.status.sync.status}'=Synced --timeout=300s
k -n argocd wait applications --all --for=jsonpath='{.status.health.status}'=Healthy --timeout=300s
k -n argocd get applications
