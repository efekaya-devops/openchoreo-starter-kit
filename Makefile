# Your own kubeconfig, captured before the k3d override below. Only the cluster-*
# targets use it. Override with `make cluster-up CLUSTER_KUBECONFIG=/path/to/config`.
CLUSTER_KUBECONFIG := $(or $(KUBECONFIG),$(HOME)/.kube/config)
# Local platform on k3d. The kubeconfig is never merged into ~/.kube/config.
export KUBECONFIG := $(HOME)/.kube/k3d-openchoreo.yaml
SHELL := /bin/bash
SCRIPTS := $(wildcard scripts/*.sh tests/acceptance/*.sh tests/lib/*.sh scripts/cluster/*.sh scripts/ci/*.sh) scripts/install/prod-dataplane.sh scripts/install/finops.sh
# multicluster/ holds Helm values and a k3d config, not Kubernetes manifests.
# base/ is checked as rendered by scripts/platform-manifests.sh; overlays/ holds kustomizations;
# gitops/ needs the gitops namespace (make gitops) and is checked client-side.
YAML := $(shell find platform \( -path platform/multicluster -o -path platform/overlays -o -path platform/gitops -o -path platform/base \) -prune -o -name '*.yaml' -print 2>/dev/null)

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

.PHONY: up up-prod gitops finops down verify-down check platform acceptance preflight demo cluster-up cluster-platform cluster-smoke cluster-down

up:
	@if k3d cluster list $(CLUSTER_NAME) >/dev/null 2>&1; then \
	  echo "cluster $(CLUSTER_NAME) exists: skipping install (if an earlier install failed, run make down first)"; \
	else \
	  k3d_kc=$(HOME)/.kube/k3d-openchoreo.yaml; \
	  KUBECONFIG=$$k3d_kc bash scripts/install/install.sh $(INSTALL_FLAGS); \
	fi

# Checks tools, Docker, VM memory and ports before an install. Changes nothing.
preflight:
	@bash scripts/preflight.sh $(PROFILE)

# First look: light install (profiles/demo.env), platform base, the hello sample,
# then the URLs. See docs/learn/first-look.md.
DEMO_PROFILE ?= demo
demo:
	@bash scripts/preflight.sh demo
	@$(MAKE) --no-print-directory up PROFILE=$(DEMO_PROFILE)
	@$(MAKE) --no-print-directory platform PROFILE=$(DEMO_PROFILE)
	@bash scripts/demo.sh

# Optional second cluster as data plane `prod` (about 1 GiB of VM memory). Not part of
# `make up` or `make acceptance`; see docs/learn/multi-cluster.md.
up-prod:
	@bash scripts/check-memory.sh before >/dev/null && bash scripts/install/prod-dataplane.sh

# Apply the platform base manifests (default Project, three Environments,
# default DeploymentPipeline) via server-side apply. Idempotent: re-runs are
# a no-op. Uses the cluster kubeconfig exported at the top of this file.
platform:
	@bash scripts/platform-manifests.sh | kubectl apply --server-side --force-conflicts --field-manager=starter-kit -f -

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
	@bash scripts/platform-manifests.sh | kubectl apply --dry-run=server -f - >/dev/null || exit 1
	@kubectl kustomize --load-restrictor LoadRestrictionsNone platform/overlays/single-dataplane >/dev/null || exit 1
	@kubectl apply --dry-run=client -f platform/gitops/gitea.yaml >/dev/null || exit 1
	@echo "check ok"

# Every test in tests/acceptance must pass against the running cluster.
acceptance:
	@scripts/with-cluster-lock.sh sh -c 'for t in tests/acceptance/*.sh; do echo "== $$t"; bash $$t || exit 1; done'
	@echo "acceptance ok"

# -- Live cluster mode (any Kubernetes 1.34+ with a LoadBalancer); see docs/learn/cluster-install.md --
# These targets run with your own kubeconfig: each recipe sets KUBECONFIG=$(CLUSTER_KUBECONFIG),
# which replaces the k3d KUBECONFIG exported above for that command only.
# make cluster-up CONTEXT=<ctx> [ADDONS=build,observability] [DOMAIN_IP=<ip>] [EKS=true]
comma := ,
ADDON_LIST := $(subst $(comma), ,$(ADDONS))
define need_context
@if [ -z "$(CONTEXT)" ]; then echo "ERROR: CONTEXT is required, e.g. make $@ CONTEXT=my-cluster" >&2; exit 1; fi
@set -f; for p in $$STARTER_KIT_DENY_CONTEXTS; do case "$(CONTEXT)" in $$p) echo "ERROR: context $(CONTEXT) matches STARTER_KIT_DENY_CONTEXTS" >&2; exit 1;; esac; done
endef

cluster-up:
	$(need_context)
	@if [ -n "$(filter-out build observability,$(ADDON_LIST))" ]; then echo "ERROR: unknown ADDONS '$(filter-out build observability,$(ADDON_LIST))'; use build,observability" >&2; exit 1; fi
	@KUBECONFIG=$(CLUSTER_KUBECONFIG) bash scripts/cluster/install.sh --context "$(CONTEXT)" \
	  $(if $(filter build,$(ADDON_LIST)),--with-build) \
	  $(if $(filter observability,$(ADDON_LIST)),--with-observability) \
	  $(if $(DOMAIN_IP),--domain-ip $(DOMAIN_IP)) \
	  $(if $(filter true,$(EKS)),--eks)

# Same server-side apply and field manager as `platform`, against CONTEXT.
# Note: platform/base points the production Environment at ClusterDataPlane `prod`,
# which the live install does not create.
cluster-platform:
	$(need_context)
	@KUBECONFIG=$(CLUSTER_KUBECONFIG) bash scripts/platform-manifests.sh --context "$(CONTEXT)" | \
	  KUBECONFIG=$(CLUSTER_KUBECONFIG) kubectl --context "$(CONTEXT)" apply --server-side --force-conflicts --field-manager=starter-kit -f -

# Smoke tests against the live cluster (tests/cluster-smoke.list). Add ADDONS=true for the
# add-on tests, IN_CLUSTER_CURL=true when this machine cannot reach the LoadBalancer.
cluster-smoke:
	$(need_context)
	@KUBECONFIG=$(CLUSTER_KUBECONFIG) bash scripts/cluster/smoke.sh --context "$(CONTEXT)" \
	  $(if $(filter true,$(ADDONS)),--addons) $(if $(filter true,$(IN_CLUSTER_CURL)),--in-cluster-curl)

# DESTRUCTIVE: removes OpenChoreo from CONTEXT. Asks first; pass YES=true to skip the prompt.
cluster-down:
	$(need_context)
	@KUBECONFIG=$(CLUSTER_KUBECONFIG) bash scripts/cluster/uninstall.sh --context "$(CONTEXT)" $(if $(filter true,$(YES)),--yes)
