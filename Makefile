
.DEFAULT_GOAL := help

# check-gateway-e2e and check-wristband-rotation only run against a kind
# deployment with mock OIDC and tenant isolation, so they default to that setup
# instead of gcp.
ifneq ($(filter check-gateway-e2e check-wristband-rotation,$(MAKECMDGOALS)),)
HELMFILE_ENV ?= kind
OIDC_ISSUER_MODE ?= mock
TENANT_ISOLATION_ENABLED ?= true
endif

# Possible envs are gcp, e2e-gcp, kind, e2e-kind
# Default to gcp
HELMFILE_ENV ?= gcp

# Chart ref selects each component chart (helm-git ref) through the matching
# *_CHART_REF variable. An explicit CHART_REF always wins; otherwise it is
# inferred from the current git branch, so a release branch deploys the charts
# from that same branch without extra overrides. Image tags are deliberately not
# derived from it: release images are published from semver git tags, not from
# the branch name.
ifeq ($(strip $(CHART_REF)),)
# GIT_BRANCH is overridable so tests can exercise the detection rules without
# checking out branches.
GIT_BRANCH ?= $(shell git rev-parse --abbrev-ref HEAD 2>/dev/null)
# Only release-X.Y is auto-detected. Validate with make functions: a branch name
# is untrusted input, git accepts backticks, $(...), '&ref=' and other shell or
# URL syntax, and it must never reach a shell.
strip_digits = $(subst 0,,$(subst 1,,$(subst 2,,$(subst 3,,$(subst 4,,$(subst 5,,$(subst 6,,$(subst 7,,$(subst 8,,$(subst 9,,$(1)))))))))))
is_digits = $(and $(1),$(if $(call strip_digits,$(1)),,yes))
RELEASE_VERSION := $(patsubst release-%,%,$(GIT_BRANCH))
RELEASE_VERSION_PARTS := $(subst ., ,$(RELEASE_VERSION))
RELEASE_MAJOR := $(word 1,$(RELEASE_VERSION_PARTS))
RELEASE_MINOR := $(word 2,$(RELEASE_VERSION_PARTS))
RELEASE_BRANCH := $(if $(filter release-%,$(GIT_BRANCH)),$(if $(and \
	$(call is_digits,$(RELEASE_MAJOR)), \
	$(call is_digits,$(RELEASE_MINOR)), \
	$(if $(word 3,$(RELEASE_VERSION_PARTS)),,yes), \
	$(if $(filter $(RELEASE_MAJOR).$(RELEASE_MINOR),$(RELEASE_VERSION)),yes,)),$(GIT_BRANCH)))
CHART_REF := $(or $(RELEASE_BRANCH),main)
ifneq ($(or $(RELEASE_BRANCH),$(filter main master,$(GIT_BRANCH))),)
# A release branch or main/master: nothing to warn about.
else ifeq ($(GIT_BRANCH),HEAD)
$(warning WARNING: CHART_REF is not set and HEAD is detached (CI or tag checkout); defaulting to 'main'. Set CHART_REF to override.)
else ifeq ($(GIT_BRANCH),)
$(warning WARNING: CHART_REF is not set and the current git branch could not be detected; defaulting to 'main'. Set CHART_REF to override.)
else
$(warning WARNING: CHART_REF is not set and branch '$(GIT_BRANCH)' is not a release-X.Y branch; defaulting to 'main'. Set CHART_REF to override.)
endif
endif

ifeq ($(findstring gcp,$(HELMFILE_ENV)),)
	-include env.kind
else
	-include env.gcp
endif

# E2E environments use the namespace-local mock issuer. All development and
# production-like environments require an explicit external issuer by default.
E2E_MOCK_OIDC_ENVIRONMENTS := e2e-kind e2e-gcp
ifneq ($(filter $(HELMFILE_ENV),$(E2E_MOCK_OIDC_ENVIRONMENTS)),)
OIDC_ISSUER_MODE ?= mock
else
OIDC_ISSUER_MODE ?= external
endif

export
GIT_SHA ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
TF_ENV           ?= dev
TF_BACKEND       ?= envs/gke/$(TF_ENV).tfbackend
TF_VARS          ?= envs/gke/$(TF_ENV).tfvars

DRY_RUN            ?=
AUTO_APPROVE       ?=
# Derived flags from boolean variables (only true/1 are treated as truthy)
TRUTHY_VALUES     := true 1
DRY_RUN_FLAG      := $(if $(filter $(TRUTHY_VALUES),$(strip $(DRY_RUN))),--dry-run)
AUTO_APPROVE_FLAG := $(if $(filter $(TRUTHY_VALUES),$(strip $(AUTO_APPROVE))),-auto-approve)
BUILD_IMAGES_ENABLED := $(if $(filter $(TRUTHY_VALUES),$(strip $(BUILD_IMAGES))),1,)


# Default Dirs
MANIFESTS_DIR    ?= manifests
HELM_DIR         ?= helm
TF_DIR           ?= terraform
OCI_TF_DIR       ?= terraform/oci
GENERATED_RABBITMQ_DIR ?= generated-values-rabbitmq
GENERATED_DIR ?= generated-values-from-terraform
RABBITMQ_URL ?=  "amqp://guest:guest@rabbitmq:5672"
KUBECONFIG ?= $(HOME)/.kube/config
NETWORK_POLICY_CONTEXT ?=
export NETWORK_POLICY_CONTEXT

# Human token helper defaults. TOKEN_TENANT is intentionally empty so callers
# must choose the active tenant value rather than accidentally minting a token
# for a shared test tenant.
TOKEN_SUBJECT ?= human@example.com
TOKEN_TENANT ?=
TOKEN_SUBTENANT ?=
TOKEN_MISSING_REQUIRED ?= false
CURL_IMAGE ?= curlimages/curl:8.22.0@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777

# Machine-token helper defaults. E2E environments deploy cl-desire instead of
# adapter1; override MACHINE_SERVICE_ACCOUNT to exercise a different allowed
# (or denied) ServiceAccount through TokenReview.
ifneq ($(filter $(HELMFILE_ENV),e2e-kind e2e-gcp),)
MACHINE_SERVICE_ACCOUNT ?= cl-desire-hyperfleet-adapter
else
MACHINE_SERVICE_ACCOUNT ?= adapter1-hyperfleet-adapter
endif
MACHINE_TOKEN_AUDIENCE ?= hyperfleet-api
# The Kubernetes API server requires TokenRequest durations of at least 10m.
MACHINE_TOKEN_DURATION ?= 10m

# Authorino operator (Kuadrant). Cluster-singleton prerequisite for the gateway
# ext_authz auth boundary; installs the AuthConfig / Authorino CRDs. Pinned by commit (not the mutable version tag) and
# checksum-verified before being applied. Bumping AUTHORINO_OPERATOR_VERSION
# requires updating COMMIT and SHA256 together.
AUTHORINO_OPERATOR_VERSION        ?= v0.27.0
AUTHORINO_OPERATOR_COMMIT         ?= 9965ff8cafce14f98b99ebc3756bc4c37841fa4a
AUTHORINO_OPERATOR_NAMESPACE      ?= authorino-operator
AUTHORINO_OPERATOR_MANIFEST       ?= https://raw.githubusercontent.com/Kuadrant/authorino-operator/$(AUTHORINO_OPERATOR_COMMIT)/config/deploy/manifests.yaml
AUTHORINO_OPERATOR_MANIFEST_SHA256 ?= baa4b6d8cac1a84ec48c3c9ec7661eb250c667e9eff63b8abcb6945a4663ec99

CERT_MANAGER_VERSION         ?= v1.21.2
CERT_MANAGER_NAMESPACE       ?= cert-manager
CERT_MANAGER_MANIFEST        ?= https://github.com/cert-manager/cert-manager/releases/download/$(CERT_MANAGER_VERSION)/cert-manager.yaml
CERT_MANAGER_MANIFEST_SHA256 ?= e03b668ec8675214af6b0a671699d088f2601fa3878e0dbe1b41d3feafd1879f

# Envoy Gateway (control plane + Gateway API CRDs): cluster-singleton prerequisite
# of the gateway chart (ADR-0036), installed like cert-manager and the Authorino
# operator — pinned upstream install.yaml, checksum-verified, applied with kubectl,
# so there is no Helm release to lock. The manifest is patched
# (scripts/patch-envoy-gateway.sh) so each Gateway's Envoy runs in the Gateway's own
# namespace and Lua EnvoyExtensionPolicies work (without Lua the wristband hand-off
# is rejected and every request gets a 500); the cluster-wide RBAC that mode needs
# is manifests/envoy-gateway-rbac.yaml, the shared GatewayClass is
# manifests/envoy-gateway-gatewayclass.yaml, and the controller namespace
# (envoy-gateway-system) is fixed by both files. On a version bump: update the
# checksum, check the patches still apply, and check the RBAC still matches (see
# AGENTS.md).
ENVOY_GATEWAY_VERSION         ?= v1.9.4
ENVOY_GATEWAY_MANIFEST        ?= https://github.com/envoyproxy/gateway/releases/download/$(ENVOY_GATEWAY_VERSION)/install.yaml
ENVOY_GATEWAY_MANIFEST_SHA256 ?= 0581247f7c182db57365b1585f84f4b370c06db0088cf612e41e96788452051d

LIFECYCLE_DIR        ?= functions/lifecycle-enforcer
OCI_SWEEP_DIR        ?= functions/oci-ci-sweep

# CI tools image (the Prow build root). The platform variable is not PLATFORM:
# make exports every variable, and kind-build-images.sh reads PLATFORM.
CI_TOOLS_DIR         ?= ci/tools
CI_TOOLS_IMAGE       ?= localhost/hyperfleet-infra-tools:dev
CI_TOOLS_PLATFORM    ?= linux/amd64

# Wristband signing-key lifecycle image (Konflux-built; see ci/wristband-tools).
WRISTBAND_TOOLS_DIR     ?= ci/wristband-tools
WRISTBAND_TOOLS_IMAGE   ?= localhost/hyperfleet-infra-wristband-tools:dev
# Native platform by default (kind nodes run the host architecture).
WRISTBAND_TOOLS_PLATFORM ?= linux/$(shell uname -m | sed -e 's/x86_64/amd64/' -e 's/aarch64/arm64/')
# Scoped name on purpose: a global APP_VERSION would leak through the bare
# export below into scripts/kind-build-images.sh, which stamps the sibling
# repos' dev images with it.
WRISTBAND_TOOLS_VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo "0.0.0-dev")
CONTAINER_TOOL       ?= $(shell command -v podman 2>/dev/null || command -v docker 2>/dev/null)

CLEANER_NAMESPACE    ?= $(NAMESPACE)
CLEANER_SCHEDULE     ?= 0 * * * *
CLEANER_LABEL_SELECTOR ?= hyperfleet.io/cluster-id hyperfleet.io/test-run e2e.hyperfleet.io/run-id
CLEANER_AGE_MINUTES  ?= 120
CLEANER_DRY_RUN      ?= false
# Orphan rules (Pub/Sub and cluster RBAC of deleted E2E run namespaces).
# Pub/Sub cleanup runs only on CLEANER_OWNER_CLUSTER, the GKE cluster that runs
# the E2E jobs for CLEANER_PUBSUB_PROJECT. RBAC cleanup uses local namespaces.
CLEANER_ORPHANS_ENABLED ?= false
CLEANER_PUBSUB_PROJECT  ?=
CLEANER_OWNER_CLUSTER   ?=

# ==== Terraform Targets ====
.PHONY: install-terraform
install-terraform: check-terraform check-tf-files ## Run Terraform init and apply
	cd $(TF_DIR) && terraform init -backend-config=$(TF_BACKEND)
	cd $(TF_DIR) && terraform apply -var-file=$(TF_VARS) $(AUTO_APPROVE_FLAG) -lock=false

.PHONY: plan-terraform
plan-terraform: check-terraform check-tf-files ## Run terraform plan (preview only, no apply)
	cd $(TF_DIR) && terraform init -backend-config=$(TF_BACKEND)
	cd $(TF_DIR) && terraform plan -var-file=$(TF_VARS)

.PHONY: destroy-terraform
destroy-terraform: check-terraform check-tf-files ## Destroy Terraform-managed infrastructure
	cd $(TF_DIR) && terraform init -backend-config=$(TF_BACKEND)
	# Always use -auto-approve to prevent CI cleanup from hanging on interactive prompt
	cd $(TF_DIR) && terraform destroy -var-file=$(TF_VARS) -auto-approve -lock=false

.PHONY: get-credentials
get-credentials: check-terraform ## Configure kubectl credentials from Terraform outputs
	@echo "Fetching cluster credentials..."
	@eval $$(cd $(TF_DIR) && terraform output -raw connect_command)
	@echo "OK: kubectl configured"


# ==== Kind Targets ====
KIND_CONFIG ?= scripts/kind-config.yaml

# kind's default CNI (kindnet) has no NetworkPolicy enforcement, so it's
# disabled (see scripts/kind-config.yaml) and install-kind-cilium installs
# Cilium as the sole CNI, providing both pod networking and policy enforcement.
# GKE gets enforcement via Dataplane V2 or Calico (see terraform/modules/cluster/gke),
# though its managed Cilium build may differ in version/config from this pinned chart.
CILIUM_VERSION   ?= 1.20.6
CILIUM_NAMESPACE ?= kube-system

.PHONY: create-kind-cluster
create-kind-cluster: check-kind ## Create a new kind cluster or export kubeconfig if exists
	@test -n "$(KIND_CLUSTER_NAME)" || { echo "ERROR: KIND_CLUSTER_NAME is empty. HELMFILE_ENV=$(HELMFILE_ENV) does not include env.kind (only HELMFILE_ENV values without 'gcp' do) - run with HELMFILE_ENV=kind or e2e-kind."; exit 1; }
	@if kind get clusters 2>/dev/null | grep -q "^$(KIND_CLUSTER_NAME)$$"; then \
		echo "kind cluster '$(KIND_CLUSTER_NAME)' already exists ..."; \
		_kindnet_check_kubeconfig=$$(mktemp); \
		kind get kubeconfig --name $(KIND_CLUSTER_NAME) > $$_kindnet_check_kubeconfig; \
		_has_kindnet=0; \
		kubectl --kubeconfig $$_kindnet_check_kubeconfig get daemonset -n kube-system kindnet >/dev/null 2>&1 && _has_kindnet=1; \
		rm -f $$_kindnet_check_kubeconfig; \
		if [ "$$_has_kindnet" = "1" ]; then \
			echo "ERROR: existing kind cluster '$(KIND_CLUSTER_NAME)' still runs the default CNI (kindnet)."; \
			echo "It predates disableDefaultCNI, so Cilium NetworkPolicy enforcement will not be effective."; \
			echo "Delete and recreate it: make delete-kind-cluster KIND_CLUSTER_NAME=$(KIND_CLUSTER_NAME) && make create-kind-cluster KIND_CLUSTER_NAME=$(KIND_CLUSTER_NAME)"; \
			exit 1; \
		fi; \
	else \
		echo "Creating new kind cluster '$(KIND_CLUSTER_NAME)'..."; \
		kind create cluster --name $(KIND_CLUSTER_NAME) --config $(KIND_CONFIG); \
	fi
	@kind export kubeconfig --name $(KIND_CLUSTER_NAME) --kubeconfig $(KUBECONFIG)
	@kubectl config use-context kind-$(KIND_CLUSTER_NAME) --kubeconfig $(KUBECONFIG)
	@echo "OK: kubeconfig exported and context set for cluster $(KIND_CLUSTER_NAME)" \

.PHONY: delete-kind-cluster
delete-kind-cluster: ## Delete the kind cluster
	kind delete cluster --name $(KIND_CLUSTER_NAME)
	@echo "OK: deleted kind cluster $(KIND_CLUSTER_NAME)"

.PHONY: kind-build-images
kind-build-images: check-kind check-kubectl-context ## Build and load images to kind (skipped if BUILD_IMAGES=true in env.kind)
ifeq ($(BUILD_IMAGES), true)
	@./scripts/kind-build-images.sh
else
	@echo ""
	@echo "[NOTE: Skipping building images for kind cluster]"
	@echo "To enable kind image builds set BUILD_IMAGES=true in env.kind"
endif

# macOS + podman: the podman machine must run rootful (podman machine set
# --rootful <name>) or Cilium's bpf-mount init container crash-loops -
# rootless podman can't mount bpffs.
.PHONY: install-kind-cilium
install-kind-cilium: check-helm check-kubectl-context ## Install Cilium CNI on the kind cluster (GKE uses Dataplane V2 instead)
	@echo "Installing Cilium $(CILIUM_VERSION)..."
	@helm repo add cilium https://helm.cilium.io/ >/dev/null
	@helm repo update cilium >/dev/null
	helm upgrade --install $(DRY_RUN_FLAG) cilium cilium/cilium \
		--version $(CILIUM_VERSION) \
		--namespace $(CILIUM_NAMESPACE) \
		--set ipam.mode=kubernetes \
		--set operator.replicas=1 \
		--wait --timeout 5m
	@kubectl wait --for=condition=Ready pod -l k8s-app=cilium --namespace $(CILIUM_NAMESPACE) --timeout=180s
	@echo "OK: Cilium is ready"

.PHONY: uninstall-kind-cilium
uninstall-kind-cilium: check-helm check-kubectl-context ## Uninstall Cilium CNI from the kind cluster
	@helm uninstall cilium --namespace $(CILIUM_NAMESPACE) || true
	@echo "OK: Cilium uninstalled (cluster networking is broken until Cilium is reinstalled or the cluster is deleted)"

# ==== Helmfile Targets ====
.PHONY: template-helmfile
template-helmfile: check-helmfile ## Template the helmfile for the current environment
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) template

.PHONY: build-helmfile
build-helmfile: check-helmfile ## Build the helmfile for the current environment
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) build

.PHONY: lint-helmfile
lint-helmfile: check-helmfile ## Lint the helmfile for the current environment
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) lint

.PHONY: validate-helmfile-config
validate-helmfile-config: check-helmfile-env ## Validate Helmfile inputs before applying imperative prerequisites
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) build

# fetch_manifest: download $(1) into "$$tmp", making 4 attempts
# Usage: $(call fetch_manifest,<url>,<label>)
#
# The retries are done in shell rather than with curl --retry on purpose: curl
# honors a Retry-After header, --max-time does not cover that wait, and the curl
# 7.76.1 shipped with UBI 9 (the e2e runtime image) ignores --retry-max-time for
# it, so a single 429/503 could stall setup for hours. The retry count is fixed,
# so there is no retry setting to validate. A fast failure is retried over about
# a minute; the worst case, when attempts hang until --max-time, is five minutes.
# A 4xx other than 408/429 is permanent (wrong pin, no auth), so it fails at once.
define fetch_manifest
ok=; for i in 1 2 3 4; do \
	code=$$(curl -fsSL --connect-timeout 10 --max-time 60 -o "$$tmp" -w '%{http_code}' "$(1)") && { ok=1; break; }; \
	case "$$code" in 4??) [ "$$code" = 408 ] || [ "$$code" = 429 ] || { echo "ERROR: $(2) download returned HTTP $$code, not retrying"; rm -f "$$tmp"; exit 1; } ;; esac; \
	[ "$$i" -eq 4 ] || { echo "WARN: $(2) download failed (attempt $$i/4), retrying in 20s"; sleep 20; }; \
done; \
[ -n "$$ok" ] || { echo "ERROR: failed to download $(2) after 4 attempts"; rm -f "$$tmp"; exit 1; }
endef

# ==== Gateway Security Targets ====
.PHONY: install-cert-manager
install-cert-manager: check-kubectl ## Install cert-manager (pinned, cluster-wide) for gateway internal TLS
	@echo "Installing cert-manager $(CERT_MANAGER_VERSION)..."
	@tmp=$$(mktemp) && \
	$(call fetch_manifest,$(CERT_MANAGER_MANIFEST),cert-manager manifest); \
	actual=$$( (command -v sha256sum >/dev/null 2>&1 && sha256sum "$$tmp" || shasum -a 256 "$$tmp") | cut -d' ' -f1 ); \
	if [ "$$actual" != "$(CERT_MANAGER_MANIFEST_SHA256)" ]; then \
		echo "ERROR: cert-manager manifest checksum mismatch (expected $(CERT_MANAGER_MANIFEST_SHA256), got $$actual)"; rm -f "$$tmp"; exit 1; \
	fi; \
	kubectl apply -f "$$tmp"; \
	rc=$$?; rm -f "$$tmp"; exit $$rc
	@kubectl wait --for=condition=Available deployment/cert-manager deployment/cert-manager-cainjector deployment/cert-manager-webhook --namespace $(CERT_MANAGER_NAMESPACE) --timeout=180s
	@echo "OK: cert-manager installed"

.PHONY: uninstall-cert-manager
uninstall-cert-manager: check-kubectl ## Uninstall cert-manager explicitly (cluster-wide)
	@echo "Uninstalling cert-manager $(CERT_MANAGER_VERSION)..."
	@tmp=$$(mktemp) && \
	$(call fetch_manifest,$(CERT_MANAGER_MANIFEST),cert-manager manifest); \
	actual=$$( (command -v sha256sum >/dev/null 2>&1 && sha256sum "$$tmp" || shasum -a 256 "$$tmp") | cut -d' ' -f1 ); \
	if [ "$$actual" != "$(CERT_MANAGER_MANIFEST_SHA256)" ]; then \
		echo "ERROR: cert-manager manifest checksum mismatch (expected $(CERT_MANAGER_MANIFEST_SHA256), got $$actual)"; rm -f "$$tmp"; exit 1; \
	fi; \
	kubectl delete -f "$$tmp" --ignore-not-found; \
	rc=$$?; rm -f "$$tmp"; exit $$rc
	@echo "OK: cert-manager uninstalled"

.PHONY: install-envoy-gateway
install-envoy-gateway: check-kubectl ## Install Envoy Gateway (pinned, patched, cluster-wide) and the shared GatewayClass - prerequisite for the gateway chart
	@echo "Installing Envoy Gateway $$ENVOY_GATEWAY_VERSION..."
	@kubectl apply -f "$$MANIFESTS_DIR/envoy-gateway-rbac.yaml"
	@tmp=$$(mktemp) && \
	$(call fetch_manifest,$$ENVOY_GATEWAY_MANIFEST,Envoy Gateway manifest); \
	actual=$$( (command -v sha256sum >/dev/null 2>&1 && sha256sum "$$tmp" || shasum -a 256 "$$tmp") | cut -d' ' -f1 ); \
	if [ "$$actual" != "$$ENVOY_GATEWAY_MANIFEST_SHA256" ]; then \
		echo "ERROR: Envoy Gateway manifest checksum mismatch (expected $$ENVOY_GATEWAY_MANIFEST_SHA256, got $$actual)"; rm -f "$$tmp"; exit 1; \
	fi; \
	./scripts/patch-envoy-gateway.sh < "$$tmp" > "$$tmp.patched" || { rm -f "$$tmp" "$$tmp.patched"; exit 1; }; \
	kubectl apply --server-side --force-conflicts -f "$$tmp.patched"; \
	rc=$$?; rm -f "$$tmp" "$$tmp.patched"; exit $$rc
	@kubectl wait --for=condition=Available deployment/envoy-gateway --namespace envoy-gateway-system --timeout=180s
	@kubectl apply -f "$$MANIFESTS_DIR/envoy-gateway-gatewayclass.yaml"
	@kubectl wait --for=condition=Accepted gatewayclass/hyperfleet --timeout=60s
	@echo "OK: Envoy Gateway installed"

.PHONY: uninstall-envoy-gateway
uninstall-envoy-gateway: check-kubectl ## Uninstall Envoy Gateway, its GatewayClass and namespace; deletes the CRDs, and with them every Gateway, route and policy, so uninstall the gateway release first
	@echo "Uninstalling Envoy Gateway $$ENVOY_GATEWAY_VERSION..."
	@kubectl delete -f "$$MANIFESTS_DIR/envoy-gateway-gatewayclass.yaml" --ignore-not-found
	@tmp=$$(mktemp) && \
	$(call fetch_manifest,$$ENVOY_GATEWAY_MANIFEST,Envoy Gateway manifest); \
	actual=$$( (command -v sha256sum >/dev/null 2>&1 && sha256sum "$$tmp" || shasum -a 256 "$$tmp") | cut -d' ' -f1 ); \
	if [ "$$actual" != "$$ENVOY_GATEWAY_MANIFEST_SHA256" ]; then \
		echo "ERROR: Envoy Gateway manifest checksum mismatch (expected $$ENVOY_GATEWAY_MANIFEST_SHA256, got $$actual)"; rm -f "$$tmp"; exit 1; \
	fi; \
	kubectl delete -f "$$tmp" --ignore-not-found; \
	rc=$$?; rm -f "$$tmp"; exit $$rc
	@kubectl delete -f "$$MANIFESTS_DIR/envoy-gateway-rbac.yaml" --ignore-not-found
	@echo "OK: Envoy Gateway uninstalled"

.PHONY: install-authorino-operator
install-authorino-operator: check-kubectl ## Install the Authorino operator (pinned, cluster-wide) - prerequisite for gateway ext_authz
	@echo "Installing Authorino operator $(AUTHORINO_OPERATOR_VERSION)..."
	@tmp=$$(mktemp) && \
	$(call fetch_manifest,$(AUTHORINO_OPERATOR_MANIFEST),Authorino operator manifest); \
	actual=$$( (command -v sha256sum >/dev/null 2>&1 && sha256sum "$$tmp" || shasum -a 256 "$$tmp") | cut -d' ' -f1 ); \
	if [ "$$actual" != "$(AUTHORINO_OPERATOR_MANIFEST_SHA256)" ]; then \
		echo "ERROR: Authorino operator manifest checksum mismatch (expected $(AUTHORINO_OPERATOR_MANIFEST_SHA256), got $$actual)"; rm -f "$$tmp"; exit 1; \
	fi; \
	kubectl apply -f "$$tmp"; \
	rc=$$?; rm -f "$$tmp"; exit $$rc
	@echo "Waiting for the Authorino operator to be Available..."
	@kubectl wait --for=condition=Available deployment/authorino-operator --namespace $(AUTHORINO_OPERATOR_NAMESPACE) --timeout=180s
	@echo "OK: Authorino operator installed"

.PHONY: uninstall-authorino-operator
uninstall-authorino-operator: check-kubectl ## Uninstall the Authorino operator
	@echo "Uninstalling Authorino operator $(AUTHORINO_OPERATOR_VERSION)..."
	@tmp=$$(mktemp) && \
	$(call fetch_manifest,$(AUTHORINO_OPERATOR_MANIFEST),Authorino operator manifest); \
	actual=$$( (command -v sha256sum >/dev/null 2>&1 && sha256sum "$$tmp" || shasum -a 256 "$$tmp") | cut -d' ' -f1 ); \
	if [ "$$actual" != "$(AUTHORINO_OPERATOR_MANIFEST_SHA256)" ]; then \
		echo "ERROR: Authorino operator manifest checksum mismatch (expected $(AUTHORINO_OPERATOR_MANIFEST_SHA256), got $$actual)"; rm -f "$$tmp"; exit 1; \
	fi; \
	kubectl delete -f "$$tmp" --ignore-not-found; \
	rc=$$?; rm -f "$$tmp"; exit $$rc
	@echo "OK: Authorino operator uninstalled"

.PHONY: mint-human-token
mint-human-token: ## Mint a test-only mock human JWT
	@$(MAKE) --no-print-directory check-kubectl-context check-jq >&2
	@./scripts/mint-human-token.sh

.PHONY: mint-machine-token
mint-machine-token: ## Mint a projected ServiceAccount JWT for gateway authentication
	@$(MAKE) --no-print-directory check-kubectl-context >&2
	@./scripts/mint-machine-token.sh

.PHONY: check-human-token
check-human-token: check-kubectl-context check-jq ## Check mock human JWT tenant propagation and denial cases
	@./scripts/check-gateway-e2e.sh human

.PHONY: check-gateway-e2e
check-gateway-e2e: check-kubectl-context check-jq ## Run the full kind gateway identity, lifecycle, tenant-isolation, and NetworkPolicy suite
	@./scripts/check-gateway-e2e.sh full

.PHONY: check-wristband-rotation
check-wristband-rotation: check-kubectl-context check-jq ## Rotate and then revoke the wristband signing key while checking that requests keep working
	@./scripts/check-gateway-e2e.sh rotation

# ==== RabbitMQ Components ====
.PHONY: generate-rabbitmq-values
generate-rabbitmq-values: ## Generate Helm values for RabbitMQ deployments (HELMFILE_ENV=kind only)
ifeq ($(HELMFILE_ENV),kind)
	./scripts/generate-rabbitmq-values.sh \
		--out-dir $(GENERATED_RABBITMQ_DIR) \
		--rabbitmq-url $(RABBITMQ_URL) \
		--namespace $(NAMESPACE)
else
	@echo "OK: generate-rabbitmq-values is not supported for HELMFILE_ENV=$(HELMFILE_ENV)"
endif


# ==== Hyperfleet Targets ====
# add-helm-repo: add a helm repo for a component
# Usage: $(call add-helm-repo,<component-name>,<chart-ref-variable>)
# The chart ref is expanded by the shell from the exported environment instead
# of by make, so a branch name (an implicit input through CHART_REF) cannot
# inject shell syntax into the command. The value is also restricted to the
# characters a git ref needs, because helm-git parses the query string: a ref
# containing '&ref=' would silently change the fetched revision.
define add-helm-repo
	@case "$${$(2)}" in \
		""|*[!A-Za-z0-9._/-]*) \
			echo "ERROR: $(2) must be a git ref using only letters, digits, '.', '_', '/' and '-': '$${$(2)}'" >&2; exit 1 ;; \
	esac
	helm repo add hyperfleet-$(1) "git+https://github.com/$(CHART_ORG)/hyperfleet-$(1)@charts?ref=$${$(2)}&sparse=0"
	helm repo update hyperfleet-$(1)
endef

.PHONY: install-repos
install-repos: check-helmfile-env ## Add all hyperfleet helm repos
	$(call add-helm-repo,api,API_CHART_REF)
	$(call add-helm-repo,sentinel,SENTINEL_CHART_REF)
	$(call add-helm-repo,adapter,ADAPTER_CHART_REF)

.PHONY: install-hyperfleet
install-hyperfleet: validate-helmfile-config check-hyperfleet-namespace install-authorino-operator install-cert-manager install-envoy-gateway ## Install all HyperFleet components with mandatory request-path TLS
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) apply

.PHONY: install-gateway
install-gateway: validate-helmfile-config check-hyperfleet-namespace install-authorino-operator install-cert-manager install-envoy-gateway ## Install or update HyperFleet gateway, Authorino, and AuthConfig only
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=gateway apply --include-needs

.PHONY: switch-tenant-model
switch-tenant-model: validate-helmfile-config install-authorino-operator ## Switch the active tenant model
	@case "$(TENANT_MODEL)" in \
		onprem|oracle) ;; \
		*) echo "ERROR: TENANT_MODEL='$(TENANT_MODEL)' must be 'onprem' or 'oracle'"; exit 1 ;; \
	esac
	@echo "Switching tenant model to '$(TENANT_MODEL)'..."
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=gateway apply
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=api apply --include-needs
	@echo "OK: tenant model switched to '$(TENANT_MODEL)' (same AuthConfig name replaces the policy; old-model tokens are rejected at the gateway)"

.PHONY: rotate-wristband-key
rotate-wristband-key: validate-helmfile-config check-jq ## Rotate the API gateway wristband signing key; REVOKE=true drops the old key without waiting
	@./scripts/rotate-wristband-key.sh

.PHONY: install-api
install-api: install-gateway ## Install HyperFleet API with its gateway and database prerequisites
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=api apply --include-needs

.PHONY: install-desire-store
install-desire-store: install-gateway ## Install the Desire Store API service and database prerequisites
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=desire-store apply --include-needs

.PHONY: register-desire-store-cluster
register-desire-store-cluster: check-kubectl ## Register a Desire Store cluster partition (PARTITION=<dns-label> SERVICE_ACCOUNT=system:serviceaccount:<ns>:<name>)
	@./scripts/desire-store-cluster.sh register "$(PARTITION)" --service-account "$(SERVICE_ACCOUNT)"

.PHONY: unregister-desire-store-cluster
unregister-desire-store-cluster: check-kubectl ## Unregister a Desire Store cluster partition (PARTITION=<dns-label>, or ALL=true for every partition)
	@if [ "$(ALL)" = "true" ]; then ./scripts/desire-store-cluster.sh unregister --all; else ./scripts/desire-store-cluster.sh unregister "$(PARTITION)"; fi

.PHONY: list-desire-store-clusters
list-desire-store-clusters: check-kubectl ## List registered Desire Store cluster partitions
	@./scripts/desire-store-cluster.sh list

.PHONY: install-sentinels
install-sentinels: validate-helmfile-config ## Install Hyperfleet Sentinels
	helmfile apply -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=sentinel

.PHONY: install-adapters
install-adapters: validate-helmfile-config ## Install Hyperfleet Adapters
	helmfile apply -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=adapter

.PHONY: install-desire-delivery
install-desire-delivery: validate-helmfile-config check-hyperfleet-namespace ## Install the desire delivery stack (Redis desire store + hyperfleet-applier)
	helmfile apply -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=redis -l component=applier

.PHONY: uninstall-hyperfleet
uninstall-hyperfleet: check-kubectl-context ## Uninstall all HyperFleet components
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) destroy

.PHONY: uninstall-api
uninstall-api: check-kubectl-context ## Uninstall Hyperfleet API
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=api destroy

.PHONY: uninstall-desire-store
uninstall-desire-store: check-kubectl-context ## Uninstall the Desire Store API service
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=desire-store destroy

.PHONY: uninstall-sentinels
uninstall-sentinels: check-kubectl-context ## Uninstall Hyperfleet Sentinels
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=sentinel destroy

.PHONY: uninstall-adapters
uninstall-adapters: check-kubectl-context ## Uninstall Hyperfleet Adapters
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=adapter destroy

.PHONY: uninstall-desire-delivery
uninstall-desire-delivery: check-kubectl-context ## Uninstall the desire delivery stack (Redis desire store + hyperfleet-applier)
	helmfile -f helmfile/helmfile.yaml.gotmpl -e $(HELMFILE_ENV) -l component=redis -l component=applier destroy


# ==== Lifecycle Function Targets ====
.PHONY: test-lifecycle-function
test-lifecycle-function: ## Run unit tests for the lifecycle enforcer function
	@command -v go >/dev/null 2>&1 || { echo "ERROR: go is not installed"; exit 1; }
	cd "$(LIFECYCLE_DIR)" && go test ./... -v

.PHONY: build-lifecycle-function
build-lifecycle-function: ## Build the lifecycle enforcer function
	@command -v go >/dev/null 2>&1 || { echo "ERROR: go is not installed"; exit 1; }
	cd "$(LIFECYCLE_DIR)" && go build ./...

.PHONY: lint-lifecycle-function
lint-lifecycle-function: ## Lint the lifecycle enforcer function
	@command -v go >/dev/null 2>&1 || { echo "ERROR: go is not installed"; exit 1; }
	cd "$(LIFECYCLE_DIR)" && go vet ./...

# ==== OCI CI Sweep Function Targets ====
.PHONY: test-oci-sweep-function
test-oci-sweep-function: ## Run unit tests for the OCI CI compartment sweep function
	@command -v go >/dev/null 2>&1 || { echo "ERROR: go is not installed"; exit 1; }
	cd "$(OCI_SWEEP_DIR)" && go test ./... -v

.PHONY: build-oci-sweep-function
build-oci-sweep-function: ## Build the OCI CI compartment sweep function
	@command -v go >/dev/null 2>&1 || { echo "ERROR: go is not installed"; exit 1; }
	cd "$(OCI_SWEEP_DIR)" && go build ./...

.PHONY: lint-oci-sweep-function
lint-oci-sweep-function: ## Lint the OCI CI compartment sweep function
	@command -v go >/dev/null 2>&1 || { echo "ERROR: go is not installed"; exit 1; }
	cd "$(OCI_SWEEP_DIR)" && go vet ./...

.PHONY: add-ttl-labels
add-ttl-labels: ## Add TTL labels to existing GKE clusters (DRY_RUN=true by default)
	./scripts/add-ttl-labels.sh

# ==== CI Tools Image Targets ====
.PHONY: build-ci-tools
build-ci-tools: check-container-tool ## Build the CI tools image (the Prow build root) as CI_TOOLS_IMAGE
	$(CONTAINER_TOOL) build --platform $(CI_TOOLS_PLATFORM) -t $(CI_TOOLS_IMAGE) $(CI_TOOLS_DIR)

# test-ci-tools runs the working tree in the image as an arbitrary UID, like
# Prow. A temporary index turns the working tree into a git tree: new files are
# in it, and gitignored paths such as .terraform directories and lock files are
# not. The real index does not change. The terraform init without network access
# proves that the providers come from the image's mirror.
.PHONY: test-ci-tools
test-ci-tools: build-ci-tools ## Run ci-dry-run, then terraform init without network access, in the CI tools image
	@set -eu; \
	index=$$(mktemp); trap 'rm -f "$$index"' EXIT; \
	cp "$$(git rev-parse --git-path index)" "$$index"; \
	GIT_INDEX_FILE="$$index" git add -A; \
	tree=$$(GIT_INDEX_FILE="$$index" git write-tree); \
	git archive "$$tree" | $(CONTAINER_TOOL) run -i --rm --platform $(CI_TOOLS_PLATFORM) --user 12345:0 -e CI=true \
		$(CI_TOOLS_IMAGE) bash -euc 'mkdir /tmp/infra && tar -x -C /tmp/infra && cd /tmp/infra && make ci-dry-run'; \
	git archive "$$tree" | $(CONTAINER_TOOL) run -i --rm --platform $(CI_TOOLS_PLATFORM) --user 12345:0 --network none \
		$(CI_TOOLS_IMAGE) bash -euc 'mkdir /tmp/infra && tar -x -C /tmp/infra && cd /tmp/infra && for dir in $(TF_DIR) $(OCI_TF_DIR); do (cd "$$dir" && terraform init -backend=false && terraform validate); done'; \
	echo "OK: $(CI_TOOLS_IMAGE) passed ci-dry-run and installed the providers without network access"

# ==== Wristband Tools Image Targets ====
.PHONY: build-wristband-tools
build-wristband-tools: check-container-tool ## Build the wristband tools image as WRISTBAND_TOOLS_IMAGE
	$(CONTAINER_TOOL) build --platform $(WRISTBAND_TOOLS_PLATFORM) --build-arg APP_VERSION='$(WRISTBAND_TOOLS_VERSION)' -t $(WRISTBAND_TOOLS_IMAGE) -f $(WRISTBAND_TOOLS_DIR)/Dockerfile .

# test-wristband-tools repeats the provisioner's key operations as UID 1001 on a
# read-only root filesystem, with a tmpfs /tmp standing in for the chart Job's
# HOME=/work emptyDir mount. The exact chart runtime is covered on kind by
# test-wristband-hooks.
.PHONY: test-wristband-tools
test-wristband-tools: build-wristband-tools ## Build, then run the wristband hook key operations in the image
	$(CONTAINER_TOOL) run --rm --platform $(WRISTBAND_TOOLS_PLATFORM) --user 1001:1001 \
		--read-only --tmpfs /tmp:rw,size=16m \
		$(WRISTBAND_TOOLS_IMAGE) bash -ec '\
			umask 077; \
			key_file=$$(mktemp /tmp/wristband-key.XXXXXX); \
			encoded_file=$$(mktemp /tmp/wristband-key-encoded.XXXXXX); \
			trap "rm -f $$key_file $$encoded_file" EXIT HUP INT TERM; \
			openssl genrsa -traditional -out "$$key_file" 3072 >/dev/null 2>&1; \
			[[ $$(head -n 1 "$$key_file") == "-----BEGIN RSA PRIVATE KEY-----" ]] || { echo "FAIL: not PKCS#1" >&2; exit 1; }; \
			base64 "$$key_file" > "$$encoded_file"; \
			base64 --decode "$$encoded_file" | openssl rsa -check -noout >/dev/null || { echo "FAIL: base64 round-trip or invalid key" >&2; exit 1; }; \
			key_bits=$$(openssl rsa -in "$$key_file" -noout -text 2>/dev/null | sed -n "s/^Private-Key: (\([0-9][0-9]*\) bit.*/\1/p"); \
			[[ "$$key_bits" == "3072" ]] || { echo "FAIL: $$key_bits bits, want 3072" >&2; exit 1; }; \
			kubectl create secret generic wristband-test-key --from-file=key.pem="$$key_file" --dry-run=client -o yaml | grep -q "key.pem: " || { echo "FAIL: secret render" >&2; exit 1; }; \
			kubectl version --client >/dev/null; \
			echo "OK: wristband key operations passed as UID 1001 on a read-only filesystem"'

# test-wristband-hooks exercises the gateway chart's wristband hook Jobs on the
# kind cluster of the current kubectl context (see scripts/test-wristband-hooks.sh).
.PHONY: test-wristband-hooks
test-wristband-hooks: check-kubectl-context check-helm check-container-tool ## Run the wristband hook scenarios on the kind cluster (current context)
	@./scripts/test-wristband-hooks.sh

# ==== Namespace Cleaner Targets ====
.PHONY: install-cleaner
install-cleaner: check-helm check-kubectl install-priority-classes ## Install namespace cleaner CronJob (CLEANER_SCHEDULE, CLEANER_LABEL_SELECTOR, CLEANER_AGE_MINUTES, CLEANER_DRY_RUN, CLEANER_ORPHANS_ENABLED, CLEANER_PUBSUB_PROJECT, CLEANER_OWNER_CLUSTER)
	$(call check-namespace,CLEANER_NAMESPACE)
	helm upgrade --install namespace-cleaner $(HELM_DIR)/namespace-cleaner \
		--namespace $(CLEANER_NAMESPACE) \
		--set-string "schedule=$(CLEANER_SCHEDULE)" \
		--set-string "labelSelector=$(CLEANER_LABEL_SELECTOR)" \
		--set "ageMinutes=$(CLEANER_AGE_MINUTES)" \
		--set "dryRun=$(CLEANER_DRY_RUN)" \
		--set "orphans.enabled=$(CLEANER_ORPHANS_ENABLED)" \
		--set-string "orphans.pubsubProject=$(CLEANER_PUBSUB_PROJECT)" \
		--set-string "orphans.ownerCluster=$(CLEANER_OWNER_CLUSTER)" \
		--wait
	@echo "OK: namespace cleaner installed in namespace $(CLEANER_NAMESPACE)"

.PHONY: uninstall-cleaner
uninstall-cleaner: check-helm check-kubectl ## Uninstall namespace cleaner CronJob
	helm uninstall namespace-cleaner --namespace $(CLEANER_NAMESPACE) || true
	@echo "OK: namespace cleaner uninstalled"

# ==== Observability Targets ====
OBSERVABILITY_HELMFILE := helmfile/observability.yaml.gotmpl
GRAFANA_ADMIN_USER     ?= admin
GRAFANA_ADMIN_PASSWORD ?=

.PHONY: maybe-install-grafana
maybe-install-grafana:
ifneq ($(strip $(OBSERVABILITY_ENABLED)),true)
	@echo "[NOTE: Skipping observability stack]"
	@echo "To enable set OBSERVABILITY_ENABLED=true in env.kind or env.gcp"
else
	$(MAKE) install-grafana
endif

.PHONY: install-grafana
install-grafana: check-helmfile check-kubectl-context ## Install kube-prometheus-stack (Prometheus + Grafana + Operator + CRDs)
	@test -n "$(GRAFANA_ADMIN_PASSWORD)" || { echo "ERROR: GRAFANA_ADMIN_PASSWORD is required"; exit 1; }
	$(call check-namespace,MONITORING_NAMESPACE)
	@kubectl create secret generic grafana-admin-credentials \
		--namespace $(MONITORING_NAMESPACE) \
		--from-literal=admin-user=$(GRAFANA_ADMIN_USER) \
		--from-literal=admin-password=$(GRAFANA_ADMIN_PASSWORD) \
		--dry-run=client -o yaml | kubectl apply -f -
	helmfile -f $(OBSERVABILITY_HELMFILE) -e $(HELMFILE_ENV) -l component=kube-prometheus-stack apply

.PHONY: uninstall-grafana
uninstall-grafana: check-kubectl-context ## Uninstall kube-prometheus-stack
	@if helm list --namespace $(MONITORING_NAMESPACE) --short | grep -q '^kube-prometheus-stack$$'; then \
		helmfile -f $(OBSERVABILITY_HELMFILE) -e $(HELMFILE_ENV) -l component=kube-prometheus-stack destroy; \
		kubectl delete secret grafana-admin-credentials --namespace $(MONITORING_NAMESPACE) --ignore-not-found; \
	else \
		echo "[NOTE: kube-prometheus-stack not installed, skipping uninstall]"; \
	fi

.PHONY: maybe-install-tracing
maybe-install-tracing:
ifneq ($(strip $(TRACING_ENABLED)),true)
	@echo "[NOTE: Skipping tracing backend]"
	@echo "To enable set TRACING_ENABLED=true in env.kind or env.gcp"
else
	@if [ "$(strip $(OBSERVABILITY_ENABLED))" != "true" ]; then \
		echo "ERROR: TRACING_ENABLED=true requires OBSERVABILITY_ENABLED=true"; exit 1; \
	fi
	$(MAKE) install-tracing
endif

.PHONY: install-tracing
install-tracing: check-helmfile check-kubectl-context ## Install Tempo + OpenTelemetry Collector tracing backend
	$(call check-dns-label,MONITORING_NAMESPACE)
	$(call check-namespace,MONITORING_NAMESPACE)
	helmfile -f "$(OBSERVABILITY_HELMFILE)" -e "$(HELMFILE_ENV)" -l component=tempo apply
	helmfile -f "$(OBSERVABILITY_HELMFILE)" -e "$(HELMFILE_ENV)" -l component=otel-collector apply

.PHONY: uninstall-tracing
uninstall-tracing: check-kubectl-context ## Uninstall Tempo + OpenTelemetry Collector
	$(call check-dns-label,MONITORING_NAMESPACE)
	@helm_out=$$(helm list --namespace "$(MONITORING_NAMESPACE)" --short) || exit 1; \
	if echo "$$helm_out" | grep -q '^otel-collector$$'; then \
		helmfile -f "$(OBSERVABILITY_HELMFILE)" -e "$(HELMFILE_ENV)" -l component=otel-collector destroy; \
	else \
		echo "[NOTE: otel-collector not installed, skipping uninstall]"; \
	fi
	@helm_out=$$(helm list --namespace "$(MONITORING_NAMESPACE)" --short) || exit 1; \
	if echo "$$helm_out" | grep -q '^tempo$$'; then \
		helmfile -f "$(OBSERVABILITY_HELMFILE)" -e "$(HELMFILE_ENV)" -l component=tempo destroy; \
	else \
		echo "[NOTE: tempo not installed, skipping uninstall]"; \
	fi

# ==== Prerequisite/Utility Targets ====
.PHONY: check-helm
check-helm: ## Verify helm and helm-git plugin are installed
	@command -v helm >/dev/null 2>&1 || { echo "ERROR: helm is not installed"; exit 1; }
	@helm plugin list | grep -q "helm-git" || { echo "ERROR: helm-git plugin is not installed. Install with: helm plugin install https://github.com/aslafy-z/helm-git"; exit 1; }
	@echo "OK: helm and helm-git plugin found"

.PHONY: check-helmfile
check-helmfile: check-helm ## Verify helmfile is installed
	@command -v helmfile >/dev/null 2>&1 || { echo "ERROR: helmfile is not installed"; exit 1; }
	@echo "OK: helmfile found"
	@helm diff version >/dev/null 2>&1 || { echo "ERROR: helm diff plugin is not installed. Install with: helm plugin install https://github.com/databus23/helm-diff --verify=false"; exit 1; }
	@echo "OK: helm diff plugin found"

.PHONY: check-kind
check-kind: ## Verify kind is installed
	@command -v kind >/dev/null 2>&1 || { echo "ERROR: kind is not installed"; exit 1; }
	@echo "OK: kind found"

.PHONY: check-kubectl
check-kubectl: ## Verify kubectl is installed and context is set
	@command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl is not installed"; exit 1; }
	@kubectl config current-context >/dev/null 2>&1 || { echo "ERROR: no kubectl context set"; exit 1; }
	@echo "OK: kubectl found, context: $$(kubectl config current-context)"

.PHONY: check-jq
check-jq: ## Verify jq is installed
	@command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is not installed. Install with: brew install jq"; exit 1; }
	@echo "OK: jq found"

# yq v4 for render validation. UBI9 ships no yq package (and the EPEL one is
# the incompatible kislyuk build), and the Prow build-root image is built from
# ci/tools/Dockerfile on main only after merge, so check-yq provisions the
# pinned build into .bin when no mikefarah yq is on PATH. macOS developers
# install it once with brew instead.
YQ_VERSION ?= v4.55.1
YQ_SHA256_AMD64 ?= 9712220c831772cd6f82598900dafb30542ba525d0345d8b0b7eda5fe7bd12ee
YQ_SHA256_ARM64 ?= 8c6ab9c3986a59dc25ae18ae26218e06f8195539879057cc1455acaaf197e9c0

# Provisioned tools (see YQ_VERSION above) take precedence over PATH.
export PATH := $(CURDIR)/.bin:$(PATH)

.PHONY: check-yq
check-yq: ## Verify yq v4 (mikefarah/yq) is installed; provision the pinned build on Linux when missing
	@if command -v yq >/dev/null 2>&1 && yq --version | grep -q 'mikefarah/yq'; then \
		echo "OK: yq found"; \
		exit 0; \
	fi; \
	case "$$(uname -s)-$$(uname -m)" in \
		Linux-x86_64) arch=amd64; sha256='$(YQ_SHA256_AMD64)' ;; \
		Linux-aarch64|Linux-arm64) arch=arm64; sha256='$(YQ_SHA256_ARM64)' ;; \
		*) echo "ERROR: yq v4 (https://github.com/mikefarah/yq) is required. Install with: brew install yq"; exit 1 ;; \
	esac; \
	mkdir -p .bin; \
	curl -fsSL -o .bin/yq.tar.gz "https://github.com/mikefarah/yq/releases/download/$(YQ_VERSION)/yq_linux_$${arch}.tar.gz" \
		&& echo "$${sha256}  .bin/yq.tar.gz" | sha256sum -c - \
		&& tar -xzf .bin/yq.tar.gz -C .bin "./yq_linux_$${arch}" \
		&& mv ".bin/yq_linux_$${arch}" .bin/yq \
		&& chmod +x .bin/yq \
		&& rm .bin/yq.tar.gz \
		|| { echo "ERROR: provisioning yq $(YQ_VERSION) failed"; exit 1; }; \
	echo "OK: yq $(YQ_VERSION) provisioned to .bin/yq"

.PHONY: check-container-tool
check-container-tool: ## Verify podman or docker is installed
	@[ -n "$(CONTAINER_TOOL)" ] || { echo "ERROR: podman or docker is not installed. Install one, or set CONTAINER_TOOL"; exit 1; }
	@echo "OK: container tool found: $(CONTAINER_TOOL)"

.PHONY: check-helmfile-env
check-helmfile-env: check-helmfile check-kubectl-context check-helmfile-env-generated ## Verify kubectl context and generated values directory exists

.PHONY: check-helmfile-env-generated
check-helmfile-env-generated: ## Check that the generated directory exists based on HELMFILE_ENV
	@if [ "$(HELMFILE_ENV)" = "gcp" ]; then \
		test -d $(GENERATED_DIR) || { echo "ERROR: HELMFILE_ENV=gcp requires Terraform-generated Google Pub/Sub values in $(GENERATED_DIR). The GCP Helmfile has no RabbitMQ fallback; set use_pubsub=true and configure pubsub_topic_configs in $(TF_DIR)/$(TF_VARS), then run make install-terraform."; exit 1; }; \
		echo "OK: generated-values-from-terraform directory exists"; \
	elif [ "$(HELMFILE_ENV)" = "kind" ]; then \
		test -d $(GENERATED_RABBITMQ_DIR) || { echo "ERROR: generated-values-rabbitmq directory does not exist"; exit 1; }; \
		echo "OK: generated-values-rabbitmq directory exists"; \
	fi
	@echo "OK: Did not need to validate generated values for environment: $(HELMFILE_ENV)"

.PHONY: check-kubectl-context
check-kubectl-context: check-kubectl ## Verify kubectl context matches HELMFILE_ENV for kind and e2e-kind
	@if [ "$(HELMFILE_ENV)" = "kind" ] || [ "$(HELMFILE_ENV)" = "e2e-kind" ]; then \
		if ! kubectl config current-context | grep -q "kind-"; then \
			echo "ERROR: HELMFILE_ENV=$(HELMFILE_ENV) requires kind context"; \
			exit 1; \
		fi; \
		echo "OK: kubectl context matches HELMFILE_ENV=$(HELMFILE_ENV)"; \
	fi;

.PHONY: check-terraform
check-terraform: ## Verify terraform is installed
	@command -v terraform >/dev/null 2>&1 || { echo "ERROR: terraform is not installed"; exit 1; }
	@echo "OK: terraform found"

.PHONY: check-tf-files
check-tf-files: ## Verify terraform env files exist
	@test -f $(TF_DIR)/$(TF_BACKEND) || { echo "ERROR: backend file not found: $(TF_DIR)/$(TF_BACKEND)";  echo "Create a copy from $(TF_DIR)/$(TF_BACKEND).example and customize it"; exit 1; }
	@test -f $(TF_DIR)/$(TF_VARS) || { echo "ERROR: tfvars file not found: $(TF_DIR)/$(TF_VARS)";  echo "Create a copy from $(TF_DIR)/$(TF_VARS).example and customize it"; exit 1; }
	@echo "OK: terraform env files found for $(TF_ENV)"

# check-dns-label: validate a Make variable as a Kubernetes DNS label.
# Pass the variable name (not its value) so the shell expands it safely.
# Usage: $(call check-dns-label,VAR_NAME)
define check-dns-label
	@printf '%s' "$${$(1)}" | grep -qE '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$$' \
		|| { echo "ERROR: $(1) '$${$(1)}' is not a valid DNS label (lowercase alphanumeric and hyphens, 1-63 chars)"; exit 1; }
endef

# check-namespace: check if a namespace exists and create it if it doesn't.
# Pass the variable name (not its value) so the shell expands it safely.
# Usage: $(call check-namespace,VAR_NAME)
define check-namespace
	@kubectl get namespace "$${$(1)}" >/dev/null 2>&1 || kubectl create namespace "$${$(1)}" \
		|| { echo "ERROR: failed to create namespace $${$(1)}"; exit 1; }
	@echo "OK: namespace $${$(1)} ready"
endef

.PHONY: check-hyperfleet-namespace
check-hyperfleet-namespace: ## Create Hyperfleet namespace if it doesn't exist and label it
	$(call check-dns-label,NAMESPACE)
	$(call check-namespace,NAMESPACE)
	@kubectl label namespace "$${NAMESPACE}" "hyperfleet.io/test-run=$${NAMESPACE}" --overwrite >/dev/null
	@echo "OK: namespace $${NAMESPACE} labeled with hyperfleet.io/test-run=$${NAMESPACE}"

.PHONY: install-priority-classes
install-priority-classes: check-kubectl ## Install PriorityClasses for critical infrastructure pods
	@kubectl apply -f "$(MANIFESTS_DIR)/priority-classes.yaml"
	@echo "OK: PriorityClasses applied"

.PHONY: check-gke-context
check-gke-context: check-kubectl ## Verify kubectl context points to GKE cluster
	@CONTEXT=$$(kubectl config current-context); \
	if echo "$$CONTEXT" | grep -q "gke_"; then \
		echo "OK: connected to GKE cluster (context: $$CONTEXT)"; \
	else \
		echo "WARNING: current context '$$CONTEXT' does not appear to be a GKE cluster"; \
		echo "         Expected context name containing 'gke_'"; \
		echo "         Continuing anyway, but verify your cluster is correct"; \
	fi

.PHONY: clean-generated
clean-generated: ## Remove generated dir
	rm -rf $(GENERATED_DIR)
	rm -rf $(GENERATED_RABBITMQ_DIR)
	@echo "OK: cleaned generated terraform values"

.PHONY: helm-deps
helm-deps: check-helm ## Run helm dependency update for all charts
	@for chart in $(HELM_DIR)/*/; do \
		echo "Updating dependencies for $$chart..."; \
		helm dependency update "$$chart"; \
	done

.PHONY: status
status: check-kubectl check-helmfile-env ## Show helm releases and pod status
	@echo "=== Helm Releases ==="
	@helm list --namespace $(NAMESPACE) 2>/dev/null || true
	@helm list --namespace $(MONITORING_NAMESPACE) 2>/dev/null || true
	@echo ""
	@echo "=== Pods ==="
	@kubectl get pods --namespace $(NAMESPACE) 2>/dev/null || true
	@kubectl get pods --namespace $(MONITORING_NAMESPACE) 2>/dev/null || true

.PHONY: help
help: ## Show this help message
	@echo "HyperFleet Infrastructure - Available Make Targets"
	@echo ""
	@echo "Usage: make [target] [VARIABLE=value ...]"
	@echo ""
	@echo "Environment: HELMFILE_ENV=$(HELMFILE_ENV) (gcp|kind|e2e-gcp|e2e-kind)"
	@echo ""
	@awk '/^# ====/ { \
		section = $$0; \
		sub(/^# ==== /, "", section); \
		sub(/ ====$$/,"", section); \
		next; \
	} \
	/^[a-zA-Z0-9_-]+:.*?## / { \
		if (section) { \
			if (!(section in seen)) { \
				if (count > 0) print ""; \
				printf "\033[1m%s:\033[0m\n", section; \
				seen[section] = 1; \
				count++; \
			} \
			split($$0, parts, ":"); \
			target = parts[1]; \
			sub(/.*## /, "", $$0); \
			printf "  \033[36m%-35s\033[0m %s\n", target, $$0; \
		} \
	}' $(MAKEFILE_LIST)



# ==== CI Targets ====
# ci-dry-run: validate terraform, lint charts and scripts, and check chart and
#   Helmfile renders (network policies, namespace cleaner, desire delivery, fixture entities),
#   and test the namespace-cleaner script against stubs
# ci-test: install terraform, then deploy and health check the desire delivery
#   stack (Redis desire store + hyperfleet-applier)
# ci-cleanup: uninstall the desire delivery stack and destroy terraform resources

# TODO: HYPERFLEET-1067 - Will add more complete helmfile linting and validation


# CI-DRY-RUN
.PHONY: validate-terraform
validate-terraform: check-terraform ## Validate Terraform syntax and formatting (all stacks)
	cd $(TF_DIR) && terraform fmt -check -recursive -diff
	terraform fmt -check -diff $(CI_TOOLS_DIR)
	@for dir in $(TF_DIR) $(OCI_TF_DIR); do \
		echo "Validating Terraform in $$dir..."; \
		( cd "$$dir" && terraform init -backend=false && terraform validate ) || exit 1; \
	done

.PHONY: test-terraform-network-policy
test-terraform-network-policy: check-terraform ## Test GKE policy modes with mock providers (Terraform >= 1.7)
	cd $(TF_DIR) && terraform init -backend=false -test-directory=tests/gke
	cd $(TF_DIR) && terraform test -test-directory=tests/gke

.PHONY: test-network-policy-enforcement
test-network-policy-enforcement: check-kubectl ## Check default-deny enforcement in a scratch namespace (NETWORK_POLICY_CONTEXT required)
	@test -n "$${NETWORK_POLICY_CONTEXT}" || { echo "ERROR: NETWORK_POLICY_CONTEXT must explicitly identify the cluster to test"; exit 1; }
	bash scripts/test-network-policy-enforcement.sh "$${NETWORK_POLICY_CONTEXT}"

.PHONY: lint-helm
lint-helm: check-helm helm-deps ## Lint all Helm charts
	@for chart in $(HELM_DIR)/*/; do \
		echo "Linting $$chart..."; \
		values=""; \
		if [ -f "$$chart/ci/lint-values.yaml" ]; then values="-f $$chart/ci/lint-values.yaml"; fi; \
		helm lint $$values "$$chart" || exit 1; \
	done

.PHONY: lint-shellcheck
lint-shellcheck: ## Validate shell scripts with shellcheck
	@if command -v shellcheck >/dev/null 2>&1; then \
		find . -name '*.sh' -not -path './.terraform/*' -not -path './.git/*' -exec shellcheck {} +; \
	elif [ -n "$$CI" ]; then \
		echo "ERROR: shellcheck is required in CI but not installed"; exit 1; \
	else \
		echo "WARN: shellcheck not installed, skipping"; \
	fi
.PHONY: validate-authorino
validate-authorino: check-helm check-helmfile ## Validate internal TLS, the gateway templates and the tenant models
	@./scripts/validate-authorino.sh

.PHONY: validate-network-policies
validate-network-policies: check-helm ## Validate network-policies Helm chart rendering
	@echo "Validating network-policies chart..."
	@out=$$(helm template netpol $(HELM_DIR)/network-policies --set namespace=hyperfleet-local) \
		|| { echo "ERROR: network-policies chart failed to render"; exit 1; }; \
	echo "$$out" | grep -q "name: hyperfleet-api-ingress" \
		|| { echo "ERROR: hyperfleet-api-ingress NetworkPolicy not rendered"; exit 1; }; \
	if echo "$$out" | grep -q "name: hyperfleet-api-postgres-ingress"; then \
		echo "ERROR: PostgreSQL ingress must be owned by the PostgreSQL chart"; exit 1; \
	fi; \
	if echo "$$out" | grep -q "gateway.envoyproxy.io"; then \
		echo "ERROR: network-policies must not name the gateway: the hyperfleet-gateway chart renders the gateway-to-upstream policy"; exit 1; \
	fi; \
	echo "$$out" | grep -q "port: 9090" \
		|| { echo "ERROR: the Prometheus rule of hyperfleet-api-ingress is missing"; exit 1; }
	@echo "OK: network-policies chart rendered successfully"

.PHONY: validate-namespace-cleaner
validate-namespace-cleaner: check-helm ## Validate namespace-cleaner Helm chart rendering
	@echo "Validating namespace-cleaner chart..."
	@out=$$(helm template namespace-cleaner $(HELM_DIR)/namespace-cleaner --namespace hyperfleet --show-only templates/cronjob.yaml) \
		|| { echo "ERROR: namespace-cleaner chart failed to render"; exit 1; }; \
	echo "$$out" | grep -q '^  concurrencyPolicy: Replace$$' \
		|| { echo "ERROR: namespace-cleaner concurrency policy is not Replace"; exit 1; }; \
	echo "$$out" | grep -q '^  startingDeadlineSeconds: 300$$' \
		|| { echo "ERROR: namespace-cleaner starting deadline is not 300 seconds"; exit 1; }; \
	echo "$$out" | grep -q '^          priorityClassName: hyperfleet-critical$$' \
		|| { echo "ERROR: namespace-cleaner priority class is not hyperfleet-critical at Pod level"; exit 1; }; \
	echo "$$out" | grep -q '^      backoffLimit: 0$$' \
		|| { echo "ERROR: namespace-cleaner backoffLimit is not 0"; exit 1; }; \
	echo "$$out" | grep -q '^          restartPolicy: Never$$' \
		|| { echo "ERROR: namespace-cleaner restartPolicy is not Never"; exit 1; }; \
	echo "$$out" | awk '/- name: AGE_MINUTES/{getline; if ($$0 ~ /value: "120"/) found=1} END{exit !found}' \
		|| { echo "ERROR: namespace-cleaner AGE_MINUTES is not 120"; exit 1; }; \
	echo "$$out" | awk '/- name: ORPHANS_ENABLED/{getline; if ($$0 ~ /value: "false"/) found=1} END{exit !found}' \
		|| { echo "ERROR: namespace-cleaner orphan rules are not off by default"; exit 1; }; \
	role=$$(helm template namespace-cleaner $(HELM_DIR)/namespace-cleaner --namespace hyperfleet --show-only templates/clusterrole.yaml) \
		|| { echo "ERROR: namespace-cleaner ClusterRole failed to render"; exit 1; }; \
	! echo "$$role" | grep -q 'apiGroups: \["rbac.authorization.k8s.io"\]' \
		|| { echo "ERROR: namespace-cleaner grants RBAC access with orphan rules off"; exit 1; }
	@echo "OK: namespace-cleaner chart rendered with scheduled-run replacement and critical priority"
	@orphans="--namespace hyperfleet --set orphans.enabled=true --set-string orphans.pubsubProject=hcm-hyperfleet --set-string orphans.ownerCluster=hyperfleet-dev-prow"; \
	out=$$(helm template namespace-cleaner $(HELM_DIR)/namespace-cleaner $$orphans --show-only templates/cronjob.yaml) \
		|| { echo "ERROR: namespace-cleaner chart failed to render with orphan rules on"; exit 1; }; \
	echo "$$out" | awk '/- name: ORPHANS_ENABLED/{getline; if ($$0 ~ /value: "true"/) found=1} END{exit !found}' \
		|| { echo "ERROR: namespace-cleaner ORPHANS_ENABLED is not true"; exit 1; }; \
	echo "$$out" | awk '/- name: PUBSUB_PROJECT/{getline; if ($$0 ~ /value: "hcm-hyperfleet"/) found=1} END{exit !found}' \
		|| { echo "ERROR: namespace-cleaner PUBSUB_PROJECT is not hcm-hyperfleet"; exit 1; }; \
	echo "$$out" | awk '/- name: OWNER_CLUSTER/{getline; if ($$0 ~ /value: "hyperfleet-dev-prow"/) found=1} END{exit !found}' \
		|| { echo "ERROR: namespace-cleaner OWNER_CLUSTER is not hyperfleet-dev-prow"; exit 1; }; \
	role=$$(helm template namespace-cleaner $(HELM_DIR)/namespace-cleaner $$orphans --show-only templates/clusterrole.yaml) \
		|| { echo "ERROR: namespace-cleaner ClusterRole failed to render with orphan rules on"; exit 1; }; \
	echo "$$role" | awk '/apiGroups: \["rbac.authorization.k8s.io"\]/{getline r; getline v; if (r ~ /resources: \["clusterroles", "clusterrolebindings"\]/ && v ~ /verbs: \["list", "delete"\]/) found=1} END{exit !found}' \
		|| { echo "ERROR: namespace-cleaner ClusterRole lacks list and delete on clusterroles and clusterrolebindings"; exit 1; }; \
	if err=$$(helm template namespace-cleaner $(HELM_DIR)/namespace-cleaner --set orphans.enabled=true 2>&1); then \
		echo "ERROR: namespace-cleaner rendered with orphan rules on and no orphans.pubsubProject"; exit 1; \
	fi; \
	echo "$$err" | grep -q 'orphans.pubsubProject is required when orphans.enabled is true' \
		|| { echo "ERROR: namespace-cleaner failed to render for another reason: $$err"; exit 1; }; \
	if err=$$(helm template namespace-cleaner $(HELM_DIR)/namespace-cleaner --set orphans.enabled=true --set-string orphans.pubsubProject=hcm-hyperfleet 2>&1); then \
		echo "ERROR: namespace-cleaner rendered with orphan rules on and no orphans.ownerCluster"; exit 1; \
	fi; \
	echo "$$err" | grep -q 'orphans.ownerCluster is required when orphans.enabled is true' \
		|| { echo "ERROR: namespace-cleaner failed to render for another reason: $$err"; exit 1; }
	@echo "OK: namespace-cleaner orphan rules render their env and RBAC, and require orphans.pubsubProject and orphans.ownerCluster"

.PHONY: test-namespace-cleaner
test-namespace-cleaner: check-jq ## Run the namespace-cleaner script against stub kubectl and curl
	@./scripts/test-namespace-cleaner.sh

.PHONY: test-chart-ref
test-chart-ref: ## Verify CHART_REF defaulting and chart-ref precedence
	@./scripts/test-chart-ref.sh

.PHONY: print-chart-refs
print-chart-refs: ## Print the resolved component chart refs for the current environment
	@env | grep -E '^(API|SENTINEL|ADAPTER|APPLIER|DESIRE_STORE)_CHART_REF=' | sort

.PHONY: ci-validate
ci-validate: validate-terraform lint-helm lint-shellcheck validate-authorino ## Ci validate: validate terraform (all stacks) + lint helm + lint shellcheck + gateway Authorino templates

# validate-desire-delivery renders the desire delivery stack for every
# environment and checks that each remote adapter serves this run: every
# transport is remote with target_cluster set to the run namespace, which is the
# store partition the applier serves, and the Redis NetworkPolicy admits the
# adapter. The remote adapters are the releases labelled desire-store-client.
# kind and gcp read generated broker values, so the render points
# GENERATED_RABBITMQ_DIR and GENERATED_DIR at placeholders in a temp directory.
# The template renders only the remote adapters, Redis and the applier (against
# its chart schema), so only those charts are fetched. The chart repositories
# are added once before the loop, and each render skips that step.
.PHONY: validate-desire-delivery
validate-desire-delivery: check-helm ## Validate the desire delivery render (remote transport, run-namespace partition, Redis admission)
	@echo "Validating desire delivery render..."
	@set -eu; \
	generated=$$(mktemp -d); \
	trap 'rm -rf "$$generated"' EXIT; \
	namespace_prefix=hf-validate; \
	scripts/prepare-helmfile-render-inputs.sh --generated-dir "$$generated" \
		--rabbitmq-namespace "$$namespace_prefix-kind"; \
	export GENERATED_RABBITMQ_DIR="$$generated/rabbitmq" GENERATED_DIR="$$generated/terraform"; \
	selectors="-l desire-store-client=true -l name=redis -l name=hyperfleet-applier"; \
	extract_doc() { \
		awk -v name="$$1" ' \
			/^---/ { if (keep) printf "%s", doc; doc = ""; keep = 0; next } \
			{ doc = doc $$0 "\n" } \
			$$0 == "  name: " name { keep = 1 } \
			END { if (keep) printf "%s", doc }'; \
	}; \
	NAMESPACE=$$namespace_prefix RUN_ID=$$namespace_prefix OIDC_ISSUER_MODE=mock OIDC_ISSUER_URL= helmfile -f helmfile/helmfile.yaml.gotmpl -e e2e-kind repos >/dev/null \
		|| { echo "ERROR: Helmfile desire delivery repository setup failed"; exit 1; }; \
	for env in e2e-kind e2e-gcp kind gcp; do \
		ns=$$namespace_prefix-$$env; \
		mode=mock; url=; \
		if [ "$$env" = gcp ]; then mode=external; url=https://issuer.invalid; fi; \
		export NAMESPACE=$$ns RUN_ID=$$ns OIDC_ISSUER_MODE=$$mode OIDC_ISSUER_URL=$$url; \
		out=$$(helmfile -f helmfile/helmfile.yaml.gotmpl -e $$env $$selectors template --skip-deps) \
			|| { echo "ERROR: Helmfile desire delivery template failed for $$env"; exit 1; }; \
		adapters=$$(echo "$$out" | sed -n 's/^  name: \(.*\)-hyperfleet-adapter-config$$/\1/p'); \
		[ -n "$$adapters" ] || { echo "ERROR ($$env): no remote adapter (desireStoreClient) was rendered"; exit 1; }; \
		policy=$$(echo "$$out" | extract_doc redis-ingress); \
		for adapter in $$adapters; do \
			echo "$$out" | extract_doc "$$adapter-hyperfleet-adapter-config" | awk -v ns="$$ns" ' \
				/^    [^ #]/ { in_transports = ($$0 ~ /^    transports:/); next } \
				in_transports && /^        type:/ { types++; if ($$2 != "remote") bad = 1 } \
				in_transports && /^        target_cluster:/ { targets++; v = $$2; gsub(/"/, "", v); if (v != ns) bad = 1 } \
				END { exit !(types > 0 && targets == types && !bad) }' \
				|| { echo "ERROR ($$env): every $$adapter transport must be type remote with target_cluster \"$$ns\""; exit 1; }; \
			echo "$$policy" | grep -Eq "^ +app\.kubernetes\.io/instance: $$adapter$$" \
				|| { echo "ERROR ($$env): the redis-ingress NetworkPolicy does not admit $$adapter"; exit 1; }; \
			echo "OK: $$env routes $$adapter to partition $$ns and Redis admits it"; \
		done; \
	done

.PHONY: validate-tenant-claims
validate-tenant-claims: check-helm check-helmfile ## Validate that tenant claims config survives the API chart render (catches a stale API_CHART_REF)
	@echo "Validating tenant claims render..."
	@set -eu; \
	ns=hf-validate-claims; \
	export NAMESPACE=$$ns RUN_ID=$$ns OIDC_ISSUER_MODE=mock OIDC_ISSUER_URL=; \
	export TENANT_ISOLATION_ENABLED=true TENANT_MODEL=onprem; \
	helmfile -f helmfile/helmfile.yaml.gotmpl -e e2e-kind repos >/dev/null \
		|| { echo "ERROR: Helmfile repository setup failed"; exit 1; }; \
	out=$$(helmfile -f helmfile/helmfile.yaml.gotmpl -e e2e-kind -l component=api template --skip-deps) \
		|| { echo "ERROR: API release template failed"; exit 1; }; \
	echo "$$out" | grep -q "claims_enabled: true" \
		|| { echo "ERROR: claims_enabled: true not rendered — is API_CHART_REF stale (chart without claims support)?"; exit 1; }; \
	echo "$$out" | grep -q 'claim: "org_id"' \
		|| { echo "ERROR: the onprem org_id claim is not rendered"; exit 1; }; \
	echo "OK: tenant claims rendered into the API ConfigMap"

# Every environment uses the infra-owned PostgreSQL server with verified TLS.
.PHONY: validate-embedded-postgres-tls
validate-embedded-postgres-tls: check-helm check-helmfile check-yq ## Validate shared PostgreSQL TLS and API database wiring in every environment
	@echo "Validating shared PostgreSQL TLS render..."
	@set -eu; \
	generated=$$(mktemp -d); \
	trap 'rm -rf "$$generated"' EXIT; \
	namespace_prefix=hf-validate; \
	scripts/prepare-helmfile-render-inputs.sh --generated-dir "$$generated" \
		--rabbitmq-namespace "$$namespace_prefix-kind"; \
	export GENERATED_RABBITMQ_DIR="$$generated/rabbitmq" GENERATED_DIR="$$generated/terraform"; \
	NAMESPACE=$$namespace_prefix RUN_ID=$$namespace_prefix OIDC_ISSUER_MODE=mock OIDC_ISSUER_URL= helmfile -f helmfile/helmfile.yaml.gotmpl -e e2e-kind repos >/dev/null \
		|| { echo "ERROR: Helmfile repository setup failed"; exit 1; }; \
	for env in e2e-kind e2e-gcp kind gcp; do \
		ns=$$namespace_prefix-$$env; \
		mode=mock; url=; \
		if [ "$$env" = gcp ]; then mode=external; url=https://issuer.invalid; fi; \
		export NAMESPACE=$$ns RUN_ID=$$ns OIDC_ISSUER_MODE=$$mode OIDC_ISSUER_URL=$$url; \
		out=$$(helmfile -f helmfile/helmfile.yaml.gotmpl -e $$env -l name=hyperfleet-api -l name=hyperfleet-gateway -l name=hyperfleet-postgresql template --skip-deps) \
			|| { echo "ERROR: Helmfile PostgreSQL TLS template failed for $$env"; exit 1; }; \
		config=$$(printf '%s\n' "$$out" | yq 'select(.kind == "ConfigMap" and .metadata.name == "hyperfleet-api-config")'); \
		echo "$$config" | grep -Eq '^ +mode: verify-full$$' \
			|| { echo "ERROR ($$env): the API must verify PostgreSQL TLS"; exit 1; }; \
		echo "$$config" | grep -Eq '^ +dev_opt_down: false$$' \
			|| { echo "ERROR ($$env): the API config must not enable the database TLS opt-down"; exit 1; }; \
		[ -z "$$(printf '%s\n' "$$out" | yq 'select(.kind == "Deployment" and .metadata.name == "hyperfleet-api-postgresql")')" ] \
			|| { echo "ERROR ($$env): the API still renders its embedded PostgreSQL"; exit 1; }; \
		deployment=$$(printf '%s\n' "$$out" | yq 'select(.kind == "Deployment" and .metadata.name == "hyperfleet-postgresql")'); \
		echo "$$deployment" | grep -q 'ssl=on' \
			|| { echo "ERROR ($$env): shared PostgreSQL does not enable TLS"; exit 1; }; \
		echo "$$deployment" | grep -q 'name: tls-reload' \
			|| { echo "ERROR ($$env): shared PostgreSQL TLS reload sidecar is missing"; exit 1; }; \
		certificate=$$(printf '%s\n' "$$out" | yq 'select(.kind == "Certificate" and .metadata.name == "hyperfleet-postgresql")'); \
		echo "$$certificate" | grep -Eq '^  secretName: hyperfleet-postgresql-tls$$' \
			|| { echo "ERROR ($$env): shared PostgreSQL certificate is missing"; exit 1; }; \
		printf '%s\n' "$$deployment" | bash scripts/check-postgres-tls-volume.sh hyperfleet-postgresql-tls \
			|| { echo "ERROR ($$env): shared PostgreSQL does not mount its issued TLS Secret"; exit 1; }; \
		echo "OK: $$env uses shared PostgreSQL with verified TLS"; \
	 done

.PHONY: test-postgres-tls-volume
test-postgres-tls-volume: check-yq ## Test the PostgreSQL TLS volume validation
	@bash scripts/test-postgres-tls-volume.sh

.PHONY: test-switch-tenant-model
test-switch-tenant-model: ## Verify tenant switching includes the API's dependencies
	@bash scripts/test-switch-tenant-model.sh

.PHONY: validate-fixture-entities
validate-fixture-entities: check-helmfile ## Validate E2E fixture entities, Sentinels and non-E2E isolation
	@./scripts/validate-fixture-entities.sh

.PHONY: validate-postgres-wiring
validate-postgres-wiring: check-helmfile check-yq ## Validate shared PostgreSQL wiring in every Helmfile environment
	@bash scripts/validate-postgres-wiring.sh

.PHONY: ci-dry-run
ci-dry-run: ci-validate ## Ci dry-run: ci-validate + test GKE policy modes + validate chart rendering + test the namespace-cleaner script
	$(MAKE) test-terraform-network-policy
	$(MAKE) validate-network-policies
	$(MAKE) validate-namespace-cleaner
	$(MAKE) test-namespace-cleaner
	$(MAKE) validate-desire-delivery
	$(MAKE) validate-tenant-claims
	$(MAKE) validate-embedded-postgres-tls
	$(MAKE) test-postgres-tls-volume
	$(MAKE) test-switch-tenant-model
	$(MAKE) validate-fixture-entities
	$(MAKE) validate-postgres-wiring
	$(MAKE) test-chart-ref

.PHONY: health-check-desire-delivery
health-check-desire-delivery: check-kubectl ## Verify desire delivery components (Redis + applier)
	@echo "Checking desire delivery components..."
	kubectl rollout status deployment/redis --namespace $(NAMESPACE) --kubeconfig $(KUBECONFIG) --timeout=300s
	@# Found by release label: the Deployment name is shortened for long namespaces
	@applier=$$(kubectl get deployment -l app.kubernetes.io/instance=hyperfleet-applier -o name --namespace $(NAMESPACE) --kubeconfig $(KUBECONFIG)) \
		|| { echo "ERROR: failed to look up the hyperfleet-applier Deployment"; exit 1; }; \
	[ -n "$$applier" ] || { echo "ERROR: no hyperfleet-applier Deployment in namespace $(NAMESPACE)"; exit 1; }; \
	kubectl rollout status $$applier --namespace $(NAMESPACE) --kubeconfig $(KUBECONFIG) --timeout=300s
	@echo "OK: desire delivery components healthy"

.PHONY: ci-test
ci-test: install-terraform get-credentials install-priority-classes install-desire-delivery health-check-desire-delivery ## Ci test: install terraform + get credentials + install priority classes + install desire delivery + health check desire delivery (run with HELMFILE_ENV=e2e-gcp)

.PHONY: ci-tf-env
ci-tf-env: ## Render ephemeral CI Terraform env files from the ci templates (CI_ID required)
	$(call check-dns-label,CI_ID)
	@# GKE names are capped at 40 chars: hyperfleet-dev-ci-infra-<CI_ID>-pool leaves 11
	@[ $${#CI_ID} -le 11 ] || { echo "ERROR: CI_ID '$${CI_ID}' is longer than 11 characters, the GKE cluster and node pool names would exceed 40"; exit 1; }
	@sed "s|__CI_ID__|$${CI_ID}|" $(TF_DIR)/envs/gke/ci.tfbackend.template > $(TF_DIR)/envs/gke/ci-$${CI_ID}.tfbackend
	@sed "s|__CI_NAME__|ci-infra-$${CI_ID}|" $(TF_DIR)/envs/gke/ci.tfvars.template > $(TF_DIR)/envs/gke/ci-$${CI_ID}.tfvars
	@echo "OK: rendered $(TF_DIR)/envs/gke/ci-$${CI_ID}.tfvars and ci-$${CI_ID}.tfbackend"

# CI-CLEANUP
.PHONY: ci-cleanup
ci-cleanup: uninstall-desire-delivery destroy-terraform ## Ci cleanup: uninstall desire delivery + destroy terraform (run with HELMFILE_ENV=e2e-gcp)

# ==== Full Deployment Targets ====
# Kind targets

.PHONY: local-up-kind
local-up-kind: create-kind-cluster install-kind-cilium kind-build-images install-priority-classes generate-rabbitmq-values maybe-install-grafana maybe-install-tracing install-hyperfleet health-check-desire-delivery ## Full local kind setup

.PHONY: local-down-kind
local-down-kind: uninstall-hyperfleet uninstall-tracing uninstall-grafana delete-kind-cluster ## Tear down kind stack and delete cluster

# GKE targets
.PHONY: local-up-gcp
local-up-gcp: install-terraform get-credentials install-priority-classes maybe-install-grafana maybe-install-tracing install-hyperfleet health-check-desire-delivery ## Full gke setup

.PHONY: local-down-gcp
local-down-gcp: get-credentials uninstall-hyperfleet uninstall-tracing uninstall-grafana destroy-terraform ## Tear down gke stack and destroy terraform
