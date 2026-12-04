REPO_ROOT := $(shell dirname $(realpath $(lastword $(MAKEFILE_LIST))))

kind-up kind-down kind-observability-on kind-from-local-folders: export CLUSTER_NAME = odg-local
kind-up kind-update kind-from-local-folders kind-observability-on: export KUBECONFIG = $(REPO_ROOT)/local-setup/kind/kubeconfig
kind-up kind-update kind-from-local-folders: export PATH_CLUSTER_CHART = $(REPO_ROOT)/local-setup/kind/cluster
# local observability charts come from the sibling odg-observability checkout
kind-observability-on: export ODG_OBSERVABILITY ?= $(REPO_ROOT)/../odg-observability

kind-up: $(KIND) $(KUBECTL) $(HELM) $(OCM) ## Start local KinD cluster with ODG
	./local-setup/kind/kind-up.sh \
		--cluster-name $(CLUSTER_NAME) \
		--path-cluster-chart $(PATH_CLUSTER_CHART)
kind-update: $(KIND) $(KUBECTL) $(HELM) $(OCM) ## Update existing KinD cluster with latest changes
	./local-setup/kind/kind-update.sh \
		--path-cluster-chart $(PATH_CLUSTER_CHART)
kind-down: $(KIND) ## Tear down local KinD cluster
	./local-setup/kind/kind-down.sh \
		--cluster-name $(CLUSTER_NAME)
kind-observability-on: $(HELM) $(KUBECTL) ## Observability: opensearch, dashboards, prometheus, perses, collector — all in kind
	./local-setup/kind/observability-on.sh
# No kind-observability-off: the stack is part of the kind cluster, and kind is
# throwaway — `make kind-down` removes everything in one step.
kind-otlp-env: ## Print the OTEL_EXPORTER_OTLP_ENDPOINT export for locally-run ODG apps (eval this)
	@echo 'export OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4317'

kind-local-image: ## Switch all ODG workloads in kind to a locally built image: make kind-local-image TAG=0.1391.0
	@if [ -z "$(TAG)" ]; then echo "usage: make kind-local-image TAG=<tag>"; exit 1; fi
	./local-setup/kind/kind-local-image.sh $(TAG)

kind-from-local-folders: $(KIND) $(KUBECTL) $(HELM) ## Start fresh KinD cluster from local odg-core + odg-ui sibling checkouts (no OCM). TAG read from built wheel; override with TAG=x.
	./local-setup/kind/kind-from-local-folders.sh \
		--cluster-name $(CLUSTER_NAME) \
		--path-cluster-chart $(PATH_CLUSTER_CHART)

# BTP backend support was removed with the chart rework — backend=btp still
# exists in the chart values; re-add make targets when needed.

.PHONY: kind-up kind-update kind-down kind-observability-on kind-otlp-env kind-local-image kind-from-local-folders website-build website-setup website-dev website-serve website-clean help

# Default target
.DEFAULT_GOAL := help

# Build website documentation
website-build: ## Build the website using Sphinx
	uv run --project docs/website sphinx-build -Eav docs/website $(REPO_ROOT)/website-out

# Setup website dependencies
website-setup: ## Install website dependencies
	uv sync --project docs/website

# Development mode with auto-rebuild and live server
website-dev: ## Setup and run website development server with auto-rebuild
	uv run --project docs/website sphinx-autobuild -Eav docs/website $(REPO_ROOT)/website-out

# Serve built website with Python HTTP server
website-serve: ## Serve the built website on http://localhost:8000
	@if [ ! -d "website-out" ]; then \
		echo "Error: website-out directory not found. Run 'make website-build' first."; \
		exit 1; \
	fi
	@echo "Serving website at http://localhost:8000"
	@echo "Press Ctrl+C to stop the server"
	cd website-out && uv run python3 -m http.server 8000

# Clean website build artifacts
website-clean: ## Remove website build artifacts
	rm -rf website-out

# Help target
help: ## Show this help message
	@echo "Available targets:"
	@echo ""
	@echo "KinD (Local Development):"
	@grep -E '^kind-[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'
	@echo ""
	@echo "Website:"
	@grep -E '^website-[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'
