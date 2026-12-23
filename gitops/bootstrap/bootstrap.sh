#!/usr/bin/env bash
# Installs Argo CD once with Helm, hands it over to Git and waits until the platform is ready.
# Safe to run again. For EKS set KUBECONFIG first (make aws-up).

set -euo pipefail

cd "$(dirname "$0")/../.."

cluster="${1:-}"
context="${2:-}"
# The context has to fit the cluster, so one cluster never gets the root of another.
case "${cluster}:${context}" in
  local:kind-?*) ;;
  eks-dev: | eks-dev:eks-dev) context="eks-dev" ;;
  *)
    echo "usage: $0 local <kind context> | eks-dev" >&2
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

# An interrupted aws-destroy leaves these controllers at zero. Argo CD cannot repair that
# itself, and the statuses it saved before would pass the checks below.
restored=false
for workload in statefulset/argocd-application-controller deployment/argocd-applicationset-controller; do
  replicas=$(k -n argocd get "$workload" -o jsonpath='{.spec.replicas}')
  if [ "$replicas" = 0 ]; then
    echo "Starting ${workload}, it was stopped."
    k -n argocd scale "$workload" --replicas=1
    restored=true
  fi
  k -n argocd rollout status "$workload" --timeout=300s
done

k apply -f "gitops/bootstrap/${cluster}.yaml"

if [ "$restored" = true ]; then
  # The controller removes the annotation once it has compared the Application again.
  k -n argocd annotate applications --all argocd.argoproj.io/refresh=normal --overwrite >/dev/null
  for ((i = 0; i < 60; i++)); do
    stale=$(k -n argocd get applications \
      -o jsonpath='{range .items[*]}{.metadata.annotations.argocd\.argoproj\.io/refresh}{end}')
    [ -n "$stale" ] || break
    sleep 5
  done
  [ -z "$stale" ] || {
    echo "Argo CD did not refresh its Applications within 5 minutes." >&2
    exit 1
  }
fi

k -n argocd wait application/root --for=jsonpath='{.status.operationState.phase}'=Succeeded --timeout=1200s
if [ -n "$(k -n argocd get applicationsets -o name)" ]; then
  k -n argocd wait applicationsets --all --for=condition=ResourcesUpToDate --timeout=300s
fi
k -n argocd wait applications --all --for=jsonpath='{.status.sync.status}'=Synced --timeout=300s
k -n argocd wait applications --all --for=jsonpath='{.status.health.status}'=Healthy --timeout=300s
k -n argocd get applications
