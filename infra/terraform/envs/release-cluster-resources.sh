#!/usr/bin/env bash
# Deletes what controllers inside the cluster created in AWS (load balancers, volumes, nodes).
# Terraform does not know these resources: they would block the VPC or stay and cost money.
# Used by env.sh destroy, with KUBECONFIG set. Lists what will be lost and asks first.

set -euo pipefail

context="${1:?usage: KUBECONFIG=<file> $0 <context>}"

k() { kubectl --context "$context" "$@" </dev/null; }

load_balancers() {
  k get services -A \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}'
}

karpenter_crd() { k get crd "$1" --ignore-not-found -o name; }

karpenter_nodes() {
  local crd
  crd=$(karpenter_crd nodeclaims.karpenter.sh) || return 1
  [ -n "$crd" ] || return 0
  k get nodeclaims.karpenter.sh \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.nodeName}{"\n"}{end}'
}

# Every read goes to a variable first: set -e does not see a failure inside [ "$(...)" ], and
# an API error must not look like "nothing there".
services=$(load_balancers)
nodes=$(karpenter_nodes)
claims=$(k get persistentvolumeclaims -A \
  -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}')

# A claim in use is not deleted and a StatefulSet would create it again, so the whole
# namespace goes. That is no option for the namespaces of the cluster and of Argo CD.
namespaces=""
blocked=""
while read -r namespace name; do
  case "$namespace" in
    "") ;;
    default | kube-* | argocd) blocked+="  ${namespace}/${name}"$'\n' ;;
    *) namespaces+="${namespace}"$'\n' ;;
  esac
done <<<"$claims"
namespaces=$(sort -u <<<"$namespaces" | sed '/^$/d')

if [ -n "$blocked" ]; then
  echo "Volume claims in namespaces that this script does not delete:" >&2
  printf '%s' "$blocked" >&2
  echo "Delete them and the workloads that use them, then run it again. Nothing was changed." >&2
  exit 1
fi

list() { if [ -n "$1" ]; then sed 's/^/  /' <<<"$1"; else echo "  none"; fi; }
echo "This will be deleted from ${context}, and cancelling Terraform later does not bring it back:"
echo "Load balancers (namespace, Service):"
list "$services"
echo "Whole namespaces with EVERYTHING in them (workloads, Secrets, ConfigMaps, volumes and data):"
list "$namespaces"
echo "Nodes of Karpenter with the pods on them (NodeClaim, node):"
list "$nodes"
echo "Argo CD is stopped as well."
answer=""
read -r -p "Type ${context} to continue: " answer || true
if [ "$answer" != "$context" ]; then
  echo "Cancelled, nothing was changed." >&2
  exit 1
fi

# Without this Argo CD would recreate everything deleted below.
echo ">> Stopping Argo CD"
argocd=$(k get namespace argocd --ignore-not-found -o name)
if [ -n "$argocd" ]; then
  for workload in statefulset/argocd-application-controller deployment/argocd-applicationset-controller; do
    found=$(k -n argocd get "$workload" --ignore-not-found -o name)
    [ -z "$found" ] || k -n argocd scale "$workload" --replicas=0
  done
  for name in argocd-application-controller argocd-applicationset-controller; do
    k -n argocd wait pod -l "app.kubernetes.io/name=${name}" --for=delete --timeout=120s
  done
fi

# A deleted Service disappears only after its load balancer is gone (finalizer).
echo ">> Deleting Services of type LoadBalancer"
while read -r namespace name; do
  [ -n "$name" ] || continue
  k -n "$namespace" delete service "$name" --ignore-not-found --timeout=5m
done <<<"$services"

echo ">> Deleting namespaces with volumes"
while read -r namespace; do
  [ -n "$namespace" ] || continue
  k delete namespace "$namespace" --ignore-not-found --timeout=10m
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

# The list above is older than the answer and the stop of Argo CD.
services=$(load_balancers)
if [ -n "$services" ]; then
  echo "Services of type LoadBalancer created in the meantime, run it again:" >&2
  echo "$services" >&2
  exit 1
fi

echo ">> Deleting the nodes of Karpenter (up to 15 minutes if something blocks a drain)"
for resource in nodepools.karpenter.sh nodeclaims.karpenter.sh ec2nodeclasses.karpenter.k8s.aws; do
  crd=$(karpenter_crd "$resource")
  [ -n "$crd" ] || continue
  k delete "$resource" --all --timeout=15m || {
    echo "Karpenter did not release ${resource}. See: kubectl -n kube-system logs deployment/karpenter" >&2
    exit 1
  }
done
