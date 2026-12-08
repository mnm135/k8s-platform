SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

CLUSTER_NAME   := k8s-platform
KIND_CONFIG    := infra/kind/cluster.yaml
KUBE_CONTEXT   := kind-$(CLUSTER_NAME)
REQUIRED_TOOLS := docker kind kubectl helm kubeconform pre-commit gitleaks

.PHONY: help
help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z_-]+:.*##/ {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: tools-check
tools-check: ## Verify that required CLI tools are installed and Docker is running
	@missing=0; \
	for t in $(REQUIRED_TOOLS); do \
	  if command -v $$t >/dev/null 2>&1; then printf "  ok       %s\n" $$t; \
	  else printf "  MISSING  %s\n" $$t; missing=1; fi; \
	done; \
	if [ $$missing -ne 0 ]; then echo "Install missing tools (see README)."; exit 1; fi
	@docker info >/dev/null 2>&1 || { echo "Docker daemon is not running."; exit 1; }

.PHONY: up
up: tools-check cluster ## Create the full local platform from scratch

.PHONY: cluster
cluster: ## Create the local kind cluster (idempotent)
	@if kind get clusters 2>/dev/null | grep -qx "$(CLUSTER_NAME)"; then \
	  echo "Cluster $(CLUSTER_NAME) already exists, skipping creation."; \
	else \
	  kind create cluster --config $(KIND_CONFIG); \
	fi
	@kubectl config use-context $(KUBE_CONTEXT) >/dev/null
	kubectl wait --for=condition=Ready nodes --all --timeout=180s
	@kubectl get nodes -o wide

.PHONY: destroy
destroy: ## Delete the local kind cluster
	kind delete cluster --name $(CLUSTER_NAME)

.PHONY: status
status: ## Show cluster nodes and pods in all namespaces
	kubectl --context $(KUBE_CONTEXT) get nodes
	kubectl --context $(KUBE_CONTEXT) get pods -A

.PHONY: lint
lint: ## Run pre-commit hooks (gitleaks, YAML checks) on all files
	pre-commit run --all-files
