# Local platform on k3d. The kubeconfig is never merged into ~/.kube/config.
export KUBECONFIG := $(HOME)/.kube/k3d-openchoreo.yaml
SHELL := /bin/bash
SCRIPTS := $(wildcard scripts/*.sh tests/acceptance/*.sh) scripts/install/prod-dataplane.sh scripts/install/finops.sh
# multicluster/ holds Helm values and a k3d config, not Kubernetes manifests.
YAML := $(shell find platform -path platform/multicluster -prune -o -name '*.yaml' -print 2>/dev/null)

# Install options come from profiles/$(PROFILE).env; see docs/learn/install.md.
PROFILE ?= local
ifeq ($(wildcard profiles/$(PROFILE).env),)
$(error profile 'profiles/$(PROFILE).env' not found; available: $(patsubst profiles/%.env,%,$(wildcard profiles/*.env)))
endif
include profiles/$(PROFILE).env
export OPENSEARCH_CPU_REQUEST
INSTALL_FLAGS := --version $(OPENCHOREO_VERSION) \
  $(if $(filter true,$(WITH_BUILD)),--with-build) \
  $(if $(filter true,$(WITH_OBSERVABILITY)),--with-observability) \
  --cluster-name $(CLUSTER_NAME)

.PHONY: up up-prod gitops finops down verify-down check platform acceptance

up:
	@if k3d cluster list $(CLUSTER_NAME) >/dev/null 2>&1; then \
	  echo "cluster $(CLUSTER_NAME) exists: skipping install"; \
	else \
	  k3d_kc=$(HOME)/.kube/k3d-openchoreo.yaml; \
	  KUBECONFIG=$$k3d_kc bash scripts/install/install.sh $(INSTALL_FLAGS); \
	fi

# Optional second cluster as data plane `prod` (about 1 GiB of VM memory). Not part of
# `make up` or `make acceptance`; see docs/learn/multi-cluster.md.
up-prod:
	@bash scripts/check-memory.sh before >/dev/null && bash scripts/install/prod-dataplane.sh

# Apply the platform base manifests (default Project, three Environments,
# default DeploymentPipeline) via server-side apply. Idempotent: re-runs are
# a no-op. Uses the cluster kubeconfig exported at the top of this file.
platform:
	@kubectl apply --server-side --force-conflicts --field-manager=app-platform -f platform/base/

# In-cluster Gitea and Argo CD; Application platform-base syncs platform/base from Gitea.
# Idempotent. See docs/learn/gitops-argocd.md.
gitops:
	@bash scripts/check-memory.sh after >/dev/null && bash scripts/install/gitops.sh

# FinOps module (OpenCost + adapter) on the observability plane's Prometheus.
# Idempotent. See docs/learn/cost-insight.md.
finops:
	@bash scripts/check-memory.sh after >/dev/null && bash scripts/install/finops.sh

# DESTRUCTIVE: deletes the k3d cluster openchoreo and its kubeconfig.
# Never wire this (or verify-down) into `make acceptance`.
down:
	@bash scripts/check-down.sh

# DESTRUCTIVE: same teardown as `down`, plus an assertion that the
# k3d cluster list no longer contains openchoreo. See docs/learn/teardown.md.
verify-down:
	@bash scripts/check-down.sh

# Fast static checks: shell syntax, plus server-side dry-run of every manifest under platform/.
check:
	@for f in $(SCRIPTS); do bash -n $$f || exit 1; done
	@if command -v shellcheck >/dev/null; then shellcheck -S warning $(SCRIPTS); fi
	@for f in $(YAML); do kubectl apply --dry-run=server -f $$f >/dev/null || exit 1; done
	@echo "check ok"

# Every test in tests/acceptance must pass against the running cluster.
acceptance:
	@scripts/with-cluster-lock.sh sh -c 'for t in tests/acceptance/*.sh; do echo "== $$t"; bash $$t || exit 1; done'
	@echo "acceptance ok"
