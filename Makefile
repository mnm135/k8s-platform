SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

CLUSTER_NAME   := k8s-platform
KIND_CONFIG    := infra/kind/cluster.yaml
KUBE_CONTEXT   := kind-$(CLUSTER_NAME)
KUBECTL        := kubectl --context $(KUBE_CONTEXT)
REQUIRED_TOOLS := docker kind kubectl helm kubeconform pre-commit gitleaks

ARGOCD_APP     := gitops/apps/argocd.yaml
ARGOCD_VALUES  := gitops/platform/argocd/values.yaml
ARGOCD_CHART_VERSION := $(shell awk '/chart: argo-cd/ {f=1} f && /targetRevision:/ {print $$2; exit}' $(ARGOCD_APP))
ARGOCD_HELM_REPO     := https://argoproj.github.io/argo-helm

ORDERS_CHART   := charts/orders
ORDERS_SRC     := apps/orders
# Same toolchain as the build stage of apps/orders/Dockerfile; used when Go is not installed.
GO_IMAGE       := golang:1.27.5-alpine@sha256:373193bcdbf03ded14f4fce730caddd5fd877bebf719d7829c50a75589e45c8d
IMAGE_ENV      ?= dev
ORDERS_REPO    := $(shell awk '/^image:/ {f=1; next} f && /^  repository:/ {print $$2; exit}' $(ORDERS_CHART)/values.yaml)
ORDERS_TAG     := $(shell awk '/^image:/ {f=1; next} f && /^  tag:/ {gsub(/"/, "", $$2); print $$2; exit}' gitops/envs/$(IMAGE_ENV)/orders/values.yaml)
ORDERS_IMAGE   := $(ORDERS_REPO):$(ORDERS_TAG)

K6_IMAGE       := grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276
LOAD_RATE      ?= 20
LOAD_DURATION  ?= 1m
LOAD_ENV       ?= prod
LOAD_HOST      := $(if $(filter prod,$(LOAD_ENV)),orders,orders-$(LOAD_ENV)).platform.localhost

CRD_SCHEMAS := https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json

.PHONY: help
help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z_-]+:.*##/ {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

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
up: tools-check cluster argocd bootstrap ## Create the full local platform from scratch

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

.PHONY: argocd
argocd: ## Install Argo CD once with Helm
	@if helm --kube-context $(KUBE_CONTEXT) list -n argocd --deployed -q | grep -qx argocd; then \
	  echo "Argo CD already installed, it is now managed from Git (skipping Helm)."; \
	else \
	  if helm --kube-context $(KUBE_CONTEXT) status argocd -n argocd >/dev/null 2>&1; then \
	    echo "Removing an unfinished Argo CD release before installing again."; \
	    helm --kube-context $(KUBE_CONTEXT) uninstall argocd -n argocd --wait; \
	  fi; \
	  helm --kube-context $(KUBE_CONTEXT) install argocd argo-cd \
	    --repo $(ARGOCD_HELM_REPO) --version $(ARGOCD_CHART_VERSION) \
	    --namespace argocd --create-namespace \
	    --values $(ARGOCD_VALUES) --wait --timeout 10m; \
	fi

.PHONY: image
image: ## Offline: build the working tree under the tag deployed in IMAGE_ENV (default dev) and load it into kind
	docker build -t $(ORDERS_IMAGE) $(ORDERS_SRC)
	kind load docker-image $(ORDERS_IMAGE) --name $(CLUSTER_NAME)

.PHONY: bootstrap
bootstrap: ## Apply the root app-of-apps and wait until every Application is Synced and Healthy
	$(KUBECTL) apply -f gitops/bootstrap/root.yaml
	@# The root sync operation finishes only after the last sync wave, so every child
	@# Application exists before the next two waits list them with --all.
	$(KUBECTL) -n argocd wait application/root --for=jsonpath='{.status.operationState.phase}'=Succeeded --timeout=600s
	$(KUBECTL) -n argocd wait applications --all --for=jsonpath='{.status.sync.status}'=Synced --timeout=300s
	$(KUBECTL) -n argocd wait applications --all --for=jsonpath='{.status.health.status}'=Healthy --timeout=300s
	@$(KUBECTL) -n argocd get applications
	@echo "Argo CD UI: https://argocd.platform.localhost (trust the CA with 'make ca-cert')"
	@echo "Orders app: https://orders.platform.localhost (prod), https://orders-dev.platform.localhost (dev)"
	@echo "Grafana:    https://grafana.platform.localhost (user admin, 'make grafana-password')"

.PHONY: argocd-ui
argocd-ui: ## Fallback: port-forward the Argo CD UI to http://localhost:8080
	@echo "Login: admin / password from 'make argocd-password'"
	$(KUBECTL) -n argocd port-forward svc/argocd-server 8080:80

.PHONY: ca-cert
ca-cert: ## Export the local CA certificate to .local/ca.crt (to trust *.platform.localhost)
	@mkdir -p .local
	@$(KUBECTL) -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > .local/ca.crt
	@echo "Saved .local/ca.crt. Test: curl --cacert .local/ca.crt https://argocd.platform.localhost/healthz"
	@echo "A new CA is generated on every 'make up', so a trusted copy must be replaced after a rebuild."

.PHONY: load
load: ca-cert ## Run the k6 load test against the orders API (LOAD_ENV=prod LOAD_RATE=20 LOAD_DURATION=1m)
	@node_ip=$$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $(CLUSTER_NAME)-control-plane); \
	docker run --rm --network kind \
	  -v "$(CURDIR)/tests/load:/scripts:ro" -v "$(CURDIR)/.local/ca.crt:/etc/k6/ca.crt:ro" \
	  -e SSL_CERT_FILE=/etc/k6/ca.crt -e GATEWAY_ADDR=$$node_ip:30443 \
	  -e BASE_URL=https://$(LOAD_HOST) -e RATE=$(LOAD_RATE) -e DURATION=$(LOAD_DURATION) \
	  $(K6_IMAGE) run /scripts/orders.js

.PHONY: argocd-password
argocd-password: ## Print the initial Argo CD admin password
	@$(KUBECTL) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

.PHONY: grafana-password
grafana-password: ## Print the Grafana admin password (generated by the chart)
	@$(KUBECTL) -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo

.PHONY: destroy
destroy: ## Delete the local kind cluster
	kind delete cluster --name $(CLUSTER_NAME)

.PHONY: status
status: ## Show cluster nodes and pods in all namespaces
	kubectl --context $(KUBE_CONTEXT) get nodes
	kubectl --context $(KUBE_CONTEXT) get pods -A

.PHONY: test
test: ## Run the Go unit tests of the orders app (in a container if Go is not installed)
	@if command -v go >/dev/null 2>&1; then \
	  cd $(ORDERS_SRC) && go test -count=1 -cover ./...; \
	else \
	  docker run --rm -v "$(CURDIR)/$(ORDERS_SRC):/src" -w /src -e CGO_ENABLED=0 \
	    $(GO_IMAGE) go test -count=1 -cover ./...; \
	fi

.PHONY: test-terraform-filters
test-terraform-filters: ## Run the regression tests of the filter for published Terraform output
	.github/scripts/terraform/test.sh

.PHONY: test-terraform
test-terraform: ## Run the Terraform module tests against a mocked AWS provider (no account needed)
	@set -e; for module in network eks-cluster; do \
	  echo ">> modules/$$module"; \
	  terraform -chdir=infra/terraform/modules/$$module init -backend=false -input=false >/dev/null; \
	  terraform -chdir=infra/terraform/modules/$$module test; \
	done

.PHONY: aws-up
aws-up: ## AWS: create the billed-by-the-hour stacks of an environment; ENV=dev, AWS_PROFILE=<PlatformAdministrator profile>
	infra/terraform/envs/env.sh up "$(ENV)"

.PHONY: aws-plan
aws-plan: ## AWS: plan the same stacks without changing anything; ENV=dev, AWS_PROFILE as above
	infra/terraform/envs/env.sh plan "$(ENV)"

.PHONY: aws-destroy
aws-destroy: ## AWS: destroy the same stacks (base stays) and check that nothing billed by the hour is left; ENV=dev
	infra/terraform/envs/env.sh destroy "$(ENV)"

.PHONY: aws-leftovers
aws-leftovers: ## AWS: list resources billed by the hour in the environment's account; fails if there are any; ENV=dev
	infra/terraform/envs/env.sh leftovers "$(ENV)"

.PHONY: aws-kubeconfig
aws-kubeconfig: ## AWS: write .local/kubeconfig-<env> for the EKS cluster (the default kubeconfig stays on kind); ENV=dev
	infra/terraform/envs/env.sh kubeconfig "$(ENV)"

.PHONY: aws-bootstrap
aws-bootstrap: ## AWS: apply the bootstrap stack (state bucket, GitHub OIDC roles); needs AWS_PROFILE and TF_VAR_account_id; FIRST_RUN=true only before the bucket exists
	infra/terraform/bootstrap/bootstrap.sh

.PHONY: aws-bootstrap-member
aws-bootstrap-member: ## AWS: access roles for foundation in a workloads account; ENV=dev|prod, MEMBER_PROFILE=<Identity Center profile>
	@if [ -z "$(ENV)" ] || [ -z "$(MEMBER_PROFILE)" ]; then \
	  echo "usage: make aws-bootstrap-member ENV=dev|prod MEMBER_PROFILE=<Identity Center profile with PlatformAdministrator>"; \
	  exit 64; \
	fi
	MEMBER_PROFILE=$(MEMBER_PROFILE) infra/terraform/bootstrap/member/bootstrap-member.sh $(ENV)

.PHONY: lint
lint: ## Run pre-commit hooks (incl. Terraform: fmt, validate, tflint, Checkov) and validate Kubernetes manifests
	@for t in pre-commit terraform tflint helm kubeconform; do \
	  command -v $$t >/dev/null || { echo "make lint needs '$$t' on PATH (see README)."; exit 1; }; \
	done
	pre-commit run --all-files
	kubeconform -strict -summary -kubernetes-version 1.35.0 \
	  -schema-location default -schema-location '$(CRD_SCHEMAS)' \
	  -ignore-filename-pattern 'values\.yaml$$' -ignore-filename-pattern '^gitops/envs/' \
	  gitops policies
	helm lint --strict $(ORDERS_CHART)
	@set -e -o pipefail; for values in gitops/envs/*/orders/values.yaml; do \
	  env=$$(basename $$(dirname $$(dirname $$values))); echo "orders-$$env:"; \
	  helm lint --strict $(ORDERS_CHART) --values $$values --quiet; \
	  helm template orders $(ORDERS_CHART) --namespace orders-$$env --values $$values | kubeconform -strict -summary \
	    -kubernetes-version 1.35.0 -schema-location default -schema-location '$(CRD_SCHEMAS)'; \
	done
