#!/usr/bin/env bash
# Deletes what controllers inside the cluster created in AWS (load balancers, volumes, nodes).
# Terraform does not know these resources: they would block the VPC or stay and cost money.
# Used by env.sh destroy, with KUBECONFIG set. "check" changes nothing: it lists what will be lost, asks
# and saves the confirmed list to a file. "release" deletes, and stops before the first change if there
# is a Service, Gateway or namespace that is not on that list.

set -euo pipefail

mode="${1:-}"
context="${2:-}"
confirmed="${3:-}"
if [[ "$mode" != check && "$mode" != release ]] || [ -z "$context" ] || [ -z "$confirmed" ]; then
  echo "usage: KUBECONFIG=<file> $0 check|release <context> <file with the confirmed list>" >&2
  exit 64
fi

k() { kubectl --context "$context" "$@" </dev/null; }

load_balancers() {
  k get services -A \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}'
}

gateways() {
  local crd
  crd=$(k get crd gateways.gateway.networking.k8s.io --ignore-not-found -o name) || return 1
  [ -n "$crd" ] || return 0
  k get gateways.gateway.networking.k8s.io -A \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}'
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
gateways=$(gateways)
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
  echo "Delete them and the workloads that use them, then run it again. Nothing was changed in the cluster." >&2
  exit 1
fi

# Nodes are left out: Karpenter replaces them all the time and they hold no data of their own.
to_delete=$({
  sed '/^$/d; s/^/Service /' <<<"$services"
  sed '/^$/d; s/^/Gateway /' <<<"$gateways"
  sed '/^$/d; s/^/Namespace /' <<<"$namespaces"
} | LC_ALL=C sort)

if [ "$mode" = release ]; then
  new=$(LC_ALL=C comm -23 <(sed '/^$/d' <<<"$to_delete") "$confirmed")
  if [ -n "$new" ]; then
    echo "These appeared after the confirmation. Nothing was changed in the cluster, run destroy again:" >&2
    echo "$new" >&2
    exit 1
  fi
fi

list() { if [ -n "$1" ]; then sed 's/^/  /' <<<"$1"; else echo "  none"; fi; }

confirm() {
  echo "This will be deleted from ${context}, and cancelling Terraform later does not bring it back:"
  echo "Load balancers (namespace, Service):"
  list "$services"
  echo "Load balancers (namespace, Gateway):"
  list "$gateways"
  echo "Whole namespaces with EVERYTHING in them (workloads, Secrets, ConfigMaps, volumes and data):"
  list "$namespaces"
  echo "Nodes of Karpenter with the pods on them (NodeClaim, node):"
  list "$nodes"
  echo "Argo CD is stopped and the PodDisruptionBudgets it manages outside kube-system are deleted as well."
  answer=""
  read -r -p "Type ${context} to continue: " answer || true
  if [ "$answer" != "$context" ]; then
    echo "Cancelled, nothing was changed." >&2
    exit 1
  fi
  sed '/^$/d' <<<"$to_delete" >"$confirmed"
}

if [ "$mode" = check ]; then
  confirm
  exit 0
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

# The same with a Gateway: the load balancer controller has to be running.
echo ">> Deleting Gateways"
while read -r namespace name; do
  [ -n "$name" ] || continue
  k -n "$namespace" delete gateways.gateway.networking.k8s.io "$name" --ignore-not-found --timeout=10m || {
    echo "The load balancer of ${namespace}/${name} was not released. See: kubectl -n kube-system logs deployment/aws-load-balancer-controller" >&2
    exit 1
  }
done <<<"$gateways"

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
gateways=$(gateways)
if [ -n "${services}${gateways}" ]; then
  echo "Services of type LoadBalancer or Gateways created in the meantime, run it again:" >&2
  echo "${services}${gateways}" >&2
  exit 1
fi

# Evicted pods have no node to move to, so a budget would hold every drain until the
# terminationGracePeriod of the NodePool ends. Only budgets tracked by Argo CD are deleted: it
# restores them if the cluster stays.
echo ">> Deleting PodDisruptionBudgets managed by Argo CD"
budgets=$(k get poddisruptionbudgets -A --field-selector metadata.namespace!=kube-system \
  -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{"\n"}{end}')
while read -r namespace name tracking; do
  [ -n "$tracking" ] || continue
  k -n "$namespace" delete poddisruptionbudget "$name" --ignore-not-found
done <<<"$budgets"

echo ">> Deleting the nodes of Karpenter (up to 15 minutes if something blocks a drain)"
for resource in nodepools.karpenter.sh nodeclaims.karpenter.sh ec2nodeclasses.karpenter.k8s.aws; do
  crd=$(karpenter_crd "$resource")
  [ -n "$crd" ] || continue
  k delete "$resource" --all --timeout=15m || {
    echo "Karpenter did not release ${resource}. See: kubectl -n kube-system logs deployment/karpenter" >&2
    exit 1
  }
done
