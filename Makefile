SHELL := /bin/bash
.DEFAULT_GOAL := help

CLUSTER_NAME   := k8s-platform
KIND_CONFIG    := infra/kind/cluster.yaml
KUBE_CONTEXT   := kind-$(CLUSTER_NAME)
KUBECTL        := kubectl --context $(KUBE_CONTEXT)
REQUIRED_TOOLS := docker kind kubectl helm yq

ORDERS_CHART   := charts/orders
ORDERS_SRC     := apps/orders
NOTIFIER_SRC   := apps/notifier
# Same toolchain as the build stage of apps/orders/Dockerfile.
GO_IMAGE       := golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa
GO_RUN         := docker run --rm -v "$(CURDIR)/$(ORDERS_SRC):/src" -w /src -e CGO_ENABLED=0 \
                  -v k8s-platform-go-cache:/go -e GOCACHE=/go/build-cache
IMAGE_ENV      ?= dev

K6_IMAGE       := grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276
LOAD_RATE      ?= 20
LOAD_DURATION  ?= 1m
LOAD_ENV       ?= prod

TERRAFORM_TEST_DIRS := $(patsubst %/tests,%,$(wildcard infra/terraform/modules/*/tests infra/terraform/envs/*/tests))

.PHONY: help
help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z_-]+:.*##/ {printf "  \033[36m%-24s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: tools-check
tools-check: ## Check the local CLI tools and Docker
	@missing=0; \
	for t in $(REQUIRED_TOOLS); do \
	  if command -v $$t >/dev/null 2>&1; then printf "  ok       %s\n" $$t; \
	  else printf "  MISSING  %s\n" $$t; missing=1; fi; \
	done; \
	if [ $$missing -ne 0 ]; then echo "Install missing tools (see README)."; exit 1; fi
	@docker info >/dev/null 2>&1 || { echo "Docker daemon is not running."; exit 1; }

.PHONY: up
up: tools-check cluster bootstrap ## Create the full local platform from scratch

.PHONY: cluster
cluster: ## Create the local kind cluster (idempotent)
	@if kind get clusters 2>/dev/null | grep -qx "$(CLUSTER_NAME)"; then \
	  echo "Cluster $(CLUSTER_NAME) already exists, skipping creation."; \
	else \
	  kind create cluster --name $(CLUSTER_NAME) --config $(KIND_CONFIG); \
	fi
	@kubectl config use-context $(KUBE_CONTEXT) >/dev/null
	kubectl wait --for=condition=Ready nodes --all --timeout=180s
	@kubectl get nodes -o wide

.PHONY: image
image: ## Build the Orders image and load it into kind (IMAGE_ENV=dev)
	@set -euo pipefail; repo=$$(yq -e '.image.repository' $(ORDERS_CHART)/values.yaml); \
	tag=$$(yq -e '.imageTag' gitops/envs/$(IMAGE_ENV)/orders/config.yaml); \
	set -x; \
	docker build -t "$$repo:$$tag" $(ORDERS_SRC); \
	kind load docker-image "$$repo:$$tag" --name $(CLUSTER_NAME)

.PHONY: bootstrap
bootstrap: ## Install Argo CD and wait until the platform is healthy
	gitops/bootstrap/bootstrap.sh $(KUBE_CONTEXT)
	@echo "Argo CD UI: https://argocd.platform.localhost (trust the CA with 'make ca-cert')"
	@echo "Orders app: https://orders.platform.localhost (prod), https://orders-dev.platform.localhost (dev)"
	@echo "Grafana:    https://grafana.platform.localhost (user admin, 'make grafana-password')"

.PHONY: argocd-ui
argocd-ui: ## Port-forward the Argo CD UI to http://localhost:8080
	@echo "Login: admin / password from 'make argocd-password'"
	$(KUBECTL) -n argocd port-forward svc/argocd-server 8080:80

.PHONY: ca-cert
ca-cert: ## Export the local CA certificate to .local/ca.crt
	@mkdir -p .local
	@set -euo pipefail; $(KUBECTL) -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > .local/ca.crt
	@echo "Saved .local/ca.crt. Test: curl --cacert .local/ca.crt https://argocd.platform.localhost/healthz"
	@echo "A new CA is generated on every 'make up', so a trusted copy must be replaced after a rebuild."

.PHONY: load
load: ca-cert ## Run the k6 load test (LOAD_ENV=prod LOAD_RATE=20 LOAD_DURATION=1m)
	@set -euo pipefail; host=$$(yq -e '.route.hostname' gitops/envs/$(LOAD_ENV)/orders/values.yaml); \
	node_ip=$$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $(CLUSTER_NAME)-control-plane); \
	docker run --rm --network kind \
	  -v "$(CURDIR)/tests/load:/scripts:ro" -v "$(CURDIR)/.local/ca.crt:/etc/k6/ca.crt:ro" \
	  -e SSL_CERT_FILE=/etc/k6/ca.crt -e GATEWAY_ADDR=$$node_ip:30443 \
	  -e BASE_URL=https://$$host -e RATE=$(LOAD_RATE) -e DURATION=$(LOAD_DURATION) \
	  $(K6_IMAGE) run /scripts/orders.js

.PHONY: argocd-password
argocd-password: ## Print the initial Argo CD admin password
	@set -euo pipefail; $(KUBECTL) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

.PHONY: grafana-password
grafana-password: ## Print the Grafana admin password
	@set -euo pipefail; $(KUBECTL) -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo

.PHONY: destroy
destroy: ## Delete the local kind cluster
	kind delete cluster --name $(CLUSTER_NAME)

.PHONY: status
status: ## Show cluster nodes and pods in all namespaces
	$(KUBECTL) get nodes
	$(KUBECTL) get pods -A

.PHONY: test
test: ## Run the Orders unit tests in a container
	$(GO_RUN) $(GO_IMAGE) go test -count=1 -cover ./...

.PHONY: test-integration
test-integration: ## Run all Orders tests with PostgreSQL and NATS in containers
	$(GO_RUN) -v /var/run/docker.sock:/var/run/docker.sock \
	  --add-host host.docker.internal:host-gateway \
	  -e TESTCONTAINERS_HOST_OVERRIDE=host.docker.internal \
	  $(GO_IMAGE) go test -tags=integration -count=1 -cover ./...

.PHONY: test-notifier
test-notifier: ## Lint, test and build the notifier Lambda
	docker build --platform linux/arm64 --target test $(NOTIFIER_SRC)
	docker build --platform linux/arm64 --provenance=false -t notifier:test $(NOTIFIER_SRC)
	docker run --rm --platform linux/arm64 --entrypoint python -e IDEMPOTENCY_TABLE=test -e AWS_DEFAULT_REGION=eu-north-1 \
	  notifier:test -c 'import app; assert callable(app.handler)'

.PHONY: test-terraform-filters
test-terraform-filters: ## Test the scripts that publish Terraform plans
	.github/scripts/terraform/test.sh

.PHONY: test-release-scripts
test-release-scripts: ## Test the release scripts with mocked docker, aws and helm
	.github/scripts/release/test.sh

.PHONY: test-terraform
test-terraform: ## Run Terraform tests with mocked AWS providers
	@set -euo pipefail; for dir in $(TERRAFORM_TEST_DIRS); do \
	  echo ">> $$dir"; \
	  terraform -chdir=$$dir init -backend=false -input=false >/dev/null; \
	  terraform -chdir=$$dir test; \
	done

.PHONY: aws-up
aws-up: ## Create the AWS environment (ENV=dev)
	infra/terraform/envs/env.sh up "$(ENV)"

.PHONY: aws-plan
aws-plan: ## Plan changes to a running AWS environment (ENV=dev)
	infra/terraform/envs/env.sh plan "$(ENV)"

.PHONY: aws-destroy
aws-destroy: ## Destroy the AWS environment except the base stack (ENV=dev)
	infra/terraform/envs/env.sh destroy "$(ENV)"

.PHONY: aws-leftovers
aws-leftovers: ## Check for hourly-billed resources and CloudFront (ENV=dev)
	infra/terraform/envs/env.sh leftovers "$(ENV)"

.PHONY: aws-kubeconfig
aws-kubeconfig: ## Write .local/kubeconfig-<env> for the EKS cluster (ENV=dev)
	infra/terraform/envs/env.sh kubeconfig "$(ENV)"

.PHONY: aws-bootstrap
aws-bootstrap: ## Apply the Terraform bootstrap stack (state bucket, CI roles)
	infra/terraform/bootstrap/bootstrap.sh

.PHONY: aws-bootstrap-member
aws-bootstrap-member: ## Create the access roles in a workloads account (ENV=dev|prod MEMBER_PROFILE=...)
	MEMBER_PROFILE="$(MEMBER_PROFILE)" infra/terraform/bootstrap/member/bootstrap-member.sh "$(ENV)"

.PHONY: lint
lint: ## Run pre-commit hooks and validate Kubernetes manifests
	@for t in pre-commit terraform tflint helm kubeconform kubectl yq; do \
	  command -v $$t >/dev/null || { echo "make lint needs '$$t' on PATH (see README)."; exit 1; }; \
	done
	pre-commit run --all-files
	gitops/validate.sh
