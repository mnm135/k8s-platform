#!/usr/bin/env bash
# Deletes what controllers inside the cluster created in AWS (load balancers, volumes).
# Terraform does not know these resources: they would block the VPC or stay and cost money.
# Used by env.sh destroy, with KUBECONFIG set. Everything in the affected namespaces is lost.

set -euo pipefail

context="${1:?usage: KUBECONFIG=<file> $0 <context>}"

k() { kubectl --context "$context" "$@" </dev/null; }

# Without this Argo CD would recreate everything deleted below.
echo ">> Stopping Argo CD"
if [ -n "$(k get namespace argocd --ignore-not-found -o name)" ]; then
  for workload in statefulset/argocd-application-controller deployment/argocd-applicationset-controller; do
    [ -z "$(k -n argocd get "$workload" --ignore-not-found -o name)" ] ||
      k -n argocd scale "$workload" --replicas=0
  done
  for name in argocd-application-controller argocd-applicationset-controller; do
    k -n argocd wait pod -l "app.kubernetes.io/name=${name}" --for=delete --timeout=120s
  done
fi

# A deleted Service disappears only after its load balancer is gone (finalizer).
echo ">> Deleting Services of type LoadBalancer"
services=$(k get services -A \
  -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}')
while read -r namespace name; do
  [ -n "$name" ] || continue
  k -n "$namespace" delete service "$name" --timeout=5m
done <<<"$services"

# A volume claim in use is not deleted and a StatefulSet would create it again, so the whole
# namespace goes. Namespaces that cannot or must not be deleted lose only the claims.
echo ">> Deleting volumes"
namespaces=$(k get persistentvolumeclaims -A \
  -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | sort -u)
while read -r namespace; do
  case "$namespace" in
    "") ;;
    default | kube-* | argocd) k -n "$namespace" delete persistentvolumeclaims --all --timeout=5m ;;
    *) k delete namespace "$namespace" --timeout=10m ;;
  esac
done <<<"$namespaces"

for ((i = 0; i < 30; i++)); do
  volumes=$(k get persistentvolumes -o name)
  [ -n "$volumes" ] || break
  sleep 10
done
if [ -n "$volumes" ]; then
  echo "Volumes still there after 5 minutes (reclaim policy Retain, or the CSI driver failed):" >&2
  echo "$volumes" >&2
  exit 1
fi
