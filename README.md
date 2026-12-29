# HyperFleet Infrastructure

Infrastructure as Code for HyperFleet development environments using **Makefile + Helmfile + Terraform**.

`make help` is the canonical entry point.

## Overview

Two message broker backends are supported:

- **Google Pub/Sub** (default) — managed by GCP, provisioned via Terraform
- **RabbitMQ** — self-hosted via `helm/rabbitmq/`, used for kind/local deployments

**Terraform manages (GCP only):**

- Shared VPC, subnets, firewall rules (one-time per project)
- Per-developer GKE clusters
- Google Pub/Sub topics, subscriptions, Workload Identity
- Helm values files written to `generated-values-from-terraform/`

**Helmfile manages:**

- All HyperFleet components (API, Sentinels, Adapters, *RabbitMQ)
- Environment-specific configurations across four environments

## Prerequisites

### All environments

- `helm` + [`helm-git` plugin](https://github.com/aslafy-z/helm-git) + [`helm-diff` plugin](https://github.com/databus23/helm-diff)
- `helmfile`
- `yq` v4 ([mikefarah/yq](https://github.com/mikefarah/yq)) for render validation
- `kubectl` with a configured context

```bash
helm plugin install https://github.com/aslafy-z/helm-git
helm plugin install https://github.com/databus23/helm-diff --verify=false
```

### GCP only

- `terraform 1.17.3` (pinned via `.tool-versions`; use [asdf](https://asdf-vm.com/))
- [Google Cloud SDK](https://cloud.google.com/sdk/docs/install) (`gcloud`) + `gke-gcloud-auth-plugin`
- Access to the `hcm-hyperfleet` GCP project

### OCI external-dns (optional)

The OCI external-dns addon is disabled by default. It uses instance principals on OKE worker nodes to publish records for Kubernetes Services. For Helmfile configuration and installation usage, see [`helm/external-dns/README.md`](helm/external-dns/README.md). For OCI DNS resource configuration, see [`terraform/oci/README.md`](terraform/oci/README.md).

### kind only

- `kind`
- `podman` or `docker` (for image builds)

## Deployment Environments

| `HELMFILE_ENV` | Cluster | Broker | Notes |
| ---------------- | --------- | -------- | ------- |
| `gcp` | GKE (Terraform) | Google Pub/Sub | Requires Terraform-generated values |
| `kind` | kind (local) | RabbitMQ | Requires script-generated values |
| `e2e-gcp` | GKE (Terraform) | Google Pub/Sub | Broker config hardcoded in helmfile |
| `e2e-kind` | kind (local) | RabbitMQ | Broker config hardcoded in helmfile |

`HELMFILE_ENV` defaults to `gcp` if not set.

All four environments use an infra-owned PostgreSQL instance shared by the API and Desire Store, with separate databases and roles. The `hyperfleet-gateway` release issues the server certificate from the namespace CA, and both clients verify it with `sslmode=verify-full`; the kind environments no longer use the database TLS dev opt-down. The PostgreSQL server still accepts plaintext connections: the clients enforce TLS. A sidecar reloads the server certificate after renewal.

The shared database is ephemeral by default, with optional persistence through Helmfile's `postgres.persistence` values. Its fixed credentials and the database itself are intended only for development and E2E, not production. Redis remains the adapter-to-applier delivery path.

**Upgrade warning:** Existing data in the API's former embedded PostgreSQL is **not migrated** to the shared database. Back up and arrange a migration before upgrading an environment if that data is needed; applying the new configuration starts the API against a different database.

### E2E fixture entities

`e2e-kind` and `e2e-gcp` load `fixtureEntities` from
[`helmfile/environments/e2e/fixture-entities.yaml`](helmfile/environments/e2e/fixture-entities.yaml).
These five test-only types are appended to the five production types in the API's
`config.entities`; they define resource types, not individual test resources.

| Kind | Plural | Parent / delete policy | Reference | Sentinel |
| ---- | ------ | ---------------------- | --------- | -------- |
| Parent | `parents` | Root | None | `parents` |
| CascadeChild | `cascadechildren` | Parent / cascade | None | `cascadechildren` |
| RestrictChild | `restrictchildren` | Parent / restrict | None | None |
| Referencer | `referencers` | Root | Optional `target` → Target, at most one | None |
| Target | `targets` | Root | None | None |

Both E2E environments have ten entity types and four Sentinels. The CascadeChild
Sentinel includes the parent's owner references in its events, as NodePool does.
`kind` and `gcp` retain five entity types and two Sentinels, and reject nonempty
`fixtureEntities` overrides.

For every entity, `required_adapters` is derived from adapter entries whose
`resourceType` matches its plural. No match renders an empty list. The fixture
success adapters are separate work (HYPERFLEET-1729); until they are configured,
fixture creation verifies API routing, not adapter-backed reconciliation.

Run `make validate-fixture-entities` to render and check all four environments.
It uses temporary broker values and mocked Kubernetes OIDC discovery, so it does
not need a cluster or alter generated values in the repository. Chart downloads
still require network access; `API_CHART_REF` and `SENTINEL_CHART_REF` select their
revisions. This check is included in `make ci-dry-run`.

### Environment variable loading

The Makefile selects the env file based on `HELMFILE_ENV`:

- contains `gcp` → sources `env.gcp`
- does not contain `gcp` → sources `env.kind` (so `kind`, `e2e-kind`, etc.)

All variables use `?=`. CLI overrides always win:

```bash
HELMFILE_ENV=kind NAMESPACE=my-namespace REGISTRY=quay.io make install-hyperfleet
```

Configuration precedence (highest to lowest):

1. CLI variables
2. `env.gcp` or `env.kind`
3. Makefile defaults

### Chart ref detection

`CHART_REF` is the git ref used by every `*_CHART_REF` that has no explicit
value, so a release branch deploys the charts from the same branch without
extra overrides. You never need to set it on a release branch; set it only to
deploy a different ref than the branch you have checked out:

```bash
# Checkout release-0.3, charts come from release-0.3 automatically
make install-hyperfleet

# Main and master deploy main
# Detached HEAD (CI, tag checkout) and any other branch deploy main with a warning
# Override it explicitly, and it wins over detection:
CHART_REF=release-0.2 make install-hyperfleet
```

Detection runs only when `CHART_REF` is empty, and each `*_CHART_REF` can
still be set individually to override the shared value. Only `release-X.Y`
branches are auto-detected: a name such as `release-0.3.1`, a release candidate
or a feature branch falls back to `main` with the same warning. Run
`make print-chart-refs` to see the refs the current checkout and environment
resolve to. `*_IMAGE_TAG` is not derived from `CHART_REF`: release images are
published from semver git tags (for example `0.3.1`), not from the branch name,
so set the image tag explicitly when deploying a release.

## Makefile Targets

### HyperFleet

| Target | Description |
| -------- | ------------- |
| `make install-hyperfleet` | Install all HyperFleet components |
| `make install-gateway` | Install or update HyperFleet gateway (Gateway API resources), Authorino, and AuthConfig only |
| `make install-api` | Install HyperFleet API only |
| `make register-desire-store-cluster PARTITION=<dns-label> SERVICE_ACCOUNT=system:serviceaccount:<ns>:<name>` | Register a Desire Store cluster partition: one AuthConfig on its partition hostname, TokenReview-restricted to that ServiceAccount; `make unregister-desire-store-cluster PARTITION=<p>` revokes (`ALL=true` for every partition), `make list-desire-store-clusters` lists |
| `make install-sentinels` | Install Sentinels only |
| `make install-adapters` | Install Adapters only |
| `make install-desire-delivery` | Install the desire delivery stack only (Redis + the applier) |
| `make uninstall-hyperfleet` | Uninstall all HyperFleet components |
| `make uninstall-api` | Uninstall API only |
| `make uninstall-sentinels` | Uninstall Sentinels only |
| `make uninstall-adapters` | Uninstall Adapters only |
| `make uninstall-desire-delivery` | Uninstall the desire delivery stack only (Redis + the applier) |

### Gateway (Envoy Gateway)

| Target | Description |
| -------- | ------------- |
| `make install-envoy-gateway` | Install Envoy Gateway (cluster-wide): the pinned upstream manifest, checksum-verified and patched, plus the shared GatewayClass; a prerequisite of `install-hyperfleet` and `install-gateway` |
| `make uninstall-envoy-gateway` | Uninstall Envoy Gateway, its GatewayClass and its namespace. This deletes the CRDs, and with them every Gateway, route and policy, so uninstall the gateway release first |

### Gateway Authentication (Authorino)

| Target | Description |
| -------- | ------------- |
| `make install-authorino-operator` | Install the pinned Kuadrant Authorino operator (cluster-wide; prerequisite for gateway ext_authz) |
| `make uninstall-authorino-operator` | Uninstall the Authorino operator |
| `make switch-tenant-model` | Switch the active tenant model (`TENANT_MODEL=onprem\|oracle`); re-applies the gateway AuthConfig and API together |
| `make rotate-wristband-key` | Rotate the API gateway wristband signing key; `REVOKE=true` drops the old key without the overlap wait |
| `make mint-human-token` | Mint a test-only JWT from the mock issuer |
| `make mint-machine-token` | Mint a short-lived ServiceAccount JWT for gateway authentication (the gateway validates it through TokenReview) |
| `make check-human-token` | Verify human JWT tenant propagation, audience enforcement, and missing-claim denial |
| `make check-gateway-e2e` | Run the full kind gateway identity, lifecycle, tenant-isolation, NetworkPolicy, and Desire Store suite (shard symmetry, cluster bindings, rate limiting) |
| `make check-wristband-rotation` | Rotate and then revoke the wristband signing key while checking that requests keep working |

`make install-hyperfleet` installs the Authorino operator automatically before
deploying, so `install-authorino-operator` only needs to be run explicitly for a
standalone/one-off install.

### Terraform

| Target | Description |
| -------- | ------------- |
| `make install-terraform` | `terraform init` + `apply`; writes generated values |
| `make plan-terraform` | `terraform plan` (no apply) |
| `make validate-terraform` | `terraform init -backend=false` + fmt check + validate |
| `make get-credentials` | Configure kubectl from terraform output |
| `make destroy-terraform` | Destroy Terraform-managed infrastructure |

### Tracing

Set `TRACING_ENABLED=true` and `OBSERVABILITY_ENABLED=true`.

| Target | Description |
| -------- | ------------- |
| `make install-tracing` | Install Tempo + OpenTelemetry Collector tracing backend |
| `make uninstall-tracing` | Uninstall Tempo + OpenTelemetry Collector |

### kind

| Target | Description |
| -------- | ------------- |
| `make create-kind-cluster` | Create kind cluster or export kubeconfig if it exists |
| `make delete-kind-cluster` | Delete the kind cluster |
| `make kind-build-images` | Build and load the API, Sentinel, adapter and applier images into kind |
| `make local-up-kind` | Full local kind setup, including the [desire delivery](#desire-delivery) stack |
| `make local-down-kind` | Tear down kind stack and delete cluster |
| `make health-check-desire-delivery` | Wait for Redis and the applier |

### Generated values

| Target | Description |
|--------|-------------|
| `make generate-rabbitmq-values` | Generate RabbitMQ broker Helm values (`HELMFILE_ENV=kind` only) |
| `make clean-generated` | Remove all generated value directories |

### Namespace Cleaner

`make install-cleaner` first provisions the shared `hyperfleet-critical`
PriorityClass, then installs the hourly namespace-cleaner CronJob. The cleaner
uses `Replace` concurrency so stale active Jobs do not block later schedules;
missed schedules are limited to 300 seconds. These scheduling bounds are
configurable in the chart values.

Each run applies two rules:

- **Namespaces** (always on): delete each Active namespace that carries a label
  key in `CLEANER_LABEL_SELECTOR` and is older than `CLEANER_AGE_MINUTES`.
- **Orphans of E2E runs** (off unless `CLEANER_ORPHANS_ENABLED=true`): an E2E
  run namespace is `e2e-<19 digits>` or `rc-e2e-<19 digits>`. When that
  namespace no longer exists, delete the Pub/Sub subscriptions and topics in
  `CLEANER_PUBSUB_PROJECT` whose name starts with `<run namespace>-`, then the
  ClusterRoleBindings and ClusterRoles labelled
  `app.kubernetes.io/managed-by=Helm` whose `meta.helm.sh/release-namespace`
  annotation is that namespace. This covers adapter and applier RBAC whose
  Helm release record is gone.

The orphan rule lists these resources before the namespaces, and a Terminating
namespace counts as present, so a live run keeps its resources. Pub/Sub and
RBAC are checked separately: Pub/Sub is skipped when the cluster is not
`CLEANER_OWNER_CLUSTER`, the token request fails or a Pub/Sub list fails; RBAC
is skipped when an RBAC list fails. Both are skipped when the namespace list
fails or is empty. A skipped kind logs `[ERROR] ... orphan cleanup skipped`
and fails the job, after the namespace rule has run. A failed delete
is logged as `[WARN]` and the others continue, like a failed namespace delete,
and does not fail the job; a 404 counts as deleted. A run whose namespace list
succeeds logs one `Orphan cleanup summary` line with `found`, `kept`, `deleted`
and `failed`.
`CLEANER_DRY_RUN=true` logs what both rules would delete without deleting
anything.

The cleaner calls Pub/Sub with the pod's Workload Identity token from the GKE
metadata server, so its Kubernetes ServiceAccount needs permission to list and
delete topics and subscriptions in `CLEANER_PUBSUB_PROJECT`. All clusters that
run E2E against a project share its Pub/Sub, but only the cluster that runs a
job has its namespace. A project-wide IAM grant does not tell clusters apart,
so before listing Pub/Sub resources the cleaner reads the cluster name from the
GKE metadata server and skips Pub/Sub cleanup unless it is
`CLEANER_OWNER_CLUSTER`. RBAC cleanup uses the local namespace list and runs
independently of this check.
Every `e2e-<19 digits>` name in `hcm-hyperfleet` belongs to
`hyperfleet-dev-prow`; see the [Prow cluster install steps](https://github.com/openshift-hyperfleet/architecture/blob/main/hyperfleet/docs/prow-cicd-cluster.md#install-the-namespace-cleaner).

| Target | Description |
|--------|-------------|
| `make install-cleaner` | Install namespace cleaner CronJob (configurable via `CLEANER_*` variables) |
| `make uninstall-cleaner` | Uninstall namespace cleaner CronJob |

### Lifecycle Enforcer

| Target | Description |
| -------- | ------------- |
| `make test-lifecycle-function` | Run unit tests for the lifecycle enforcer Cloud Function |
| `make build-lifecycle-function` | Build the lifecycle enforcer Cloud Function |
| `make lint-lifecycle-function` | Lint the lifecycle enforcer Cloud Function |
| `make add-ttl-labels` | Add TTL labels to existing GKE clusters (`DRY_RUN=true` by default) |

### Validation / CI

| Target | Description |
| -------- | ------------- |
| `make ci-dry-run` | Run `ci-validate`, Terraform network policy tests, chart render validations, script tests, PostgreSQL wiring checks, and chart-ref tests |
| `make test-namespace-cleaner` | Run the namespace-cleaner script against stub `kubectl` and `curl`; check that orphans of deleted E2E run namespaces are deleted and that live, Terminating and non-E2E resources are kept (part of `ci-dry-run`) |
| `make validate-fixture-entities` | Render API, Sentinel and gateway configuration for every environment; check fixture isolation, entity metadata, adapter matching and Sentinel owner references (part of `ci-dry-run`) |
| `make validate-desire-delivery` | Render the remote adapters (the `desire-store-client` releases), Redis and the applier for every environment; fail if a remote adapter transport is not remote with `target_cluster` set to the namespace, or if the Redis NetworkPolicy does not admit the adapter (part of `ci-dry-run`) |
| `make validate-embedded-postgres-tls` | Render the API, gateway and shared PostgreSQL releases for every environment; check verified API TLS, the issued and mounted PostgreSQL certificate Secret, and removal of the embedded database (part of `ci-dry-run`) |
| `make test-postgres-tls-volume` | Test that PostgreSQL TLS volume validation rejects a wrong or missing Secret (part of `ci-dry-run`) |
| `make test-switch-tenant-model` | Check that the tenant-model switch applies the API with its dependencies (part of `ci-dry-run`) |
| `make validate-postgres-wiring` | Render and check shared PostgreSQL dependencies, Secrets, application settings and optional persistence across environments (part of `ci-dry-run`) |
| `make ci-test` | `install-terraform` + `get-credentials` + `install-priority-classes` + `install-desire-delivery` + `health-check-desire-delivery`. Run with `HELMFILE_ENV=e2e-gcp`: the default `gcp` needs Terraform-generated values |
| `make ci-cleanup` | `uninstall-desire-delivery` + `destroy-terraform`. Run with `HELMFILE_ENV=e2e-gcp`, like `ci-test` |
| `make ci-tf-env CI_ID=<id>` | Render `envs/gke/ci-<id>.tfvars` and `.tfbackend` for an ephemeral CI cluster from `ci.tfvars.template` and `ci.tfbackend.template` |
| `make build-ci-tools` | Build the CI tools image (the Prow build root) from `ci/tools/` as `CI_TOOLS_IMAGE` (default `localhost/hyperfleet-infra-tools:dev`), with podman or docker (`CONTAINER_TOOL`) |
| `make test-ci-tools` | `build-ci-tools`, then run `ci-dry-run` and a terraform init without network access in the image as an arbitrary UID. See [ci/tools/README.md](ci/tools/README.md) |
| `make build-wristband-tools` | Build the wristband signing-key lifecycle image (the gateway chart's wristband hooks) from `ci/wristband-tools/` as `WRISTBAND_TOOLS_IMAGE` (default `localhost/hyperfleet-infra-wristband-tools:dev`) for `WRISTBAND_TOOLS_PLATFORM` (default: the host platform), versioned with `WRISTBAND_TOOLS_VERSION` (default: `git describe`), with podman or docker (`CONTAINER_TOOL`) |
| `make test-wristband-tools` | `build-wristband-tools`, then run the hook key operations in the image as UID 1001 with a read-only root filesystem. See [ci/wristband-tools/README.md](ci/wristband-tools/README.md) |
| `make test-wristband-hooks` | Run the four wristband hook scenarios (creation, preservation, rejection, cleanup) of the `hyperfleet-gateway` chart on the kind cluster of the current kubectl context, in `WRISTBAND_HOOK_TEST_NAMESPACE` (default `wristband-hooks-test`; only namespaces labeled by this script are reused). See [ci/wristband-tools/README.md](ci/wristband-tools/README.md) |

## Environment Variables

| Variable | GCP default | kind default | Notes |
| ---------- | ------------ | -------------- | ------- |
| `HELMFILE_ENV` | `gcp` | `kind` | Also `e2e-gcp`, `e2e-kind` |
| `NAMESPACE` | `hyperfleet` | `hyperfleet-local` | e2e envs use `hyperfleet-e2e[-$USER]` |
| `REGISTRY` | `quay.io` | `localhost` | |
| `API_REPOSITORY` | `redhat-services-prod/hyperfleet-tenant/hyperfleet/hyperfleet-api` | `hyperfleet-api` | |
| `SENTINEL_REPOSITORY` | `redhat-services-prod/hyperfleet-tenant/hyperfleet/hyperfleet-sentinel` | `hyperfleet-sentinel` | |
| `ADAPTER_REPOSITORY` | `redhat-services-prod/hyperfleet-tenant/hyperfleet/hyperfleet-adapter` | `hyperfleet-adapter` | |
| `APPLIER_REPOSITORY` | `redhat-services-prod/hyperfleet-tenant/hyperfleet/hyperfleet-applier` | `hyperfleet-applier` | |
| `DESIRE_STORE_REPOSITORY` | `redhat-services-prod/hyperfleet-tenant/hyperfleet/hyperfleet-desire-store` | `hyperfleet-desire-store` | |
| `API_IMAGE_TAG` | `dev` | `local` | |
| `SENTINEL_IMAGE_TAG` | `dev` | `local` | |
| `ADAPTER_IMAGE_TAG` | `dev` | `local` | |
| `APPLIER_IMAGE_TAG` | `latest` | `local` | The applier repository publishes no `dev` tag |
| `DESIRE_STORE_IMAGE_TAG` | `dev` | `local` | |
| `IMAGE_PULL_POLICY` | `Always` | `IfNotPresent` | |
| `CHART_ORG` | `openshift-hyperfleet` | `openshift-hyperfleet` | GitHub org for helm-git chart repos |
| `API_CHART_REF` | `CHART_REF` | `CHART_REF` | Git ref for API chart |
| `SENTINEL_CHART_REF` | `CHART_REF` | `CHART_REF` | Git ref for Sentinel chart |
| `ADAPTER_CHART_REF` | `CHART_REF` | `CHART_REF` | Git ref for Adapter chart |
| `APPLIER_CHART_REF` | `CHART_REF` | `CHART_REF` | Git ref for the applier chart |
| `DESIRE_STORE_CHART_REF` | `CHART_REF` | `CHART_REF` | Git ref for the Desire Store chart |
| `CHART_REF` | current branch | current branch | Branch used by every `*_CHART_REF` without an explicit value — see [Chart ref detection](#chart-ref-detection) |
| `TF_ENV` | `dev` | N/A | Selects `envs/gke/<TF_ENV>.tfvars` |
| `RABBITMQ_URL` | N/A | `amqp://guest:guest@rabbitmq:5672` | |
| `CLEANER_NAMESPACE` | `$(NAMESPACE)` | `$(NAMESPACE)` | Namespace to install the cleaner into |
| `CLEANER_SCHEDULE` | `0 * * * *` | `0 * * * *` | Cron schedule for the cleaner job |
| `CLEANER_LABEL_SELECTOR` | `hyperfleet.io/cluster-id hyperfleet.io/test-run e2e.hyperfleet.io/run-id` | `hyperfleet.io/cluster-id hyperfleet.io/test-run e2e.hyperfleet.io/run-id` | Space-separated label selectors to identify orphan namespaces; a namespace matching any of them is eligible |
| `CLEANER_AGE_MINUTES` | `120` | `120` | Minimum age (minutes) before a namespace is eligible for cleanup |
| `CLEANER_DRY_RUN` | `false` | `false` | Log what the cleaner would delete without deleting anything |
| `CLEANER_ORPHANS_ENABLED` | `false` | `false` | Delete the Pub/Sub resources and Helm-managed cluster RBAC of deleted E2E run namespaces. Enable only on the cluster that runs the E2E jobs for `CLEANER_PUBSUB_PROJECT` (`hyperfleet-dev-prow`) |
| `CLEANER_PUBSUB_PROJECT` | (empty) | (empty) | GCP project of the E2E Pub/Sub resources; required when `CLEANER_ORPHANS_ENABLED=true` |
| `CLEANER_OWNER_CLUSTER` | (empty) | (empty) | GKE cluster that runs the E2E jobs for `CLEANER_PUBSUB_PROJECT`; required when `CLEANER_ORPHANS_ENABLED=true`. On another cluster, Pub/Sub cleanup is skipped and the job fails; local RBAC cleanup still runs |
| `OBSERVABILITY_ENABLED` | `false` | `false` | Set to `true` to deploy kube-prometheus-stack (Prometheus + Grafana) and enable ServiceMonitors |
| `TRACING_ENABLED` | `false` | `false` | Set to `true` to deploy Tempo + OpenTelemetry Collector and enable OTLP tracing (requires `OBSERVABILITY_ENABLED=true`) |
| `MONITORING_NAMESPACE` | `monitoring` | `monitoring` | Namespace for the observability helmfile releases |
| `TENANT_ISOLATION_ENABLED` | `false` | `false` | Enforce API data isolation from the tenant claims in the gateway wristband |

### Authentication

There is one authentication model. Authorino, behind the gateway, validates the caller and
mints a wristband; the API validates only that wristband. The earlier `AUTH_MODE` choices
(`NONE`, `EDGE`, `API`) no longer exist.

| Caller | Credential sent to the gateway |
| ------ | ------------------------------ |
| Machine (Sentinels, adapters) | `ServiceAccount <projected JWT>` |
| Human | `Bearer <OIDC JWT>` from the configured issuer |

All JWTs use the `hyperfleet-api` audience and the `sub` identity claim. A human issuer is
required: an external `https://` URL (`OIDC_ISSUER_URL`), or the development-only mock
issuer (`OIDC_ISSUER_MODE=mock`).

### Gateway (Envoy Gateway)

The API entry point is an Envoy fleet managed by [Envoy Gateway](https://gateway.envoyproxy.io/)
and configured through Gateway API resources, as decided in ADR-0036. The
`helm/hyperfleet-gateway` chart no longer ships a hand-written Envoy: it renders
these namespaced resources, and Envoy Gateway turns them into the proxy
Deployment and Service.

| Resource | Purpose |
| -------- | ------- |
| `EnvoyProxy` | Proxy infrastructure: replicas, resources, PodDisruptionBudget, the generated Service (type, name, annotations), access log format |
| `Gateway` | The entry point; its listeners come from `gateway.listeners` (plaintext `:8000` for now) |
| `HTTPRoute` | Routes `/` to the API; the retried methods get their own rule |
| `BackendTLSPolicy` | Verifies the API's and Authorino's internal-CA certificates |
| `ClientTrafficPolicy` | Strips the client-supplied headers listed in `headers.strip` (none by default) before authorization |
| `BackendTrafficPolicy` | Request timeout and retries |
| `NetworkPolicy` | Admits this gateway's Envoy pods to the pods behind the upstream (`upstream.podSelector`) on `upstream.port`; the API's other policies stay in `helm/network-policies` |
| `SecurityPolicy` | Authorino ext_authz on the whole serving listener |
| `EnvoyExtensionPolicy` | Hands the wristband to the upstream: by default it copies it into `Authorization` |

Envoy Gateway is installed once per cluster by `make install-envoy-gateway`, like
cert-manager and the Authorino operator: the pinned upstream `install.yaml`,
checksum-verified, applied with `kubectl`. There is no Helm release, so parallel jobs
on a shared cluster cannot lock each other out. `scripts/patch-envoy-gateway.sh`
changes three things in it: the controller runs in `GatewayNamespace` mode, so each
Gateway's Envoy runs in its own namespace next to Authorino and the API; Lua
`EnvoyExtensionPolicy` support is enabled, which the wristband hand-off needs
(without it Envoy Gateway rejects the policy and answers every request on the Gateway
with a 500); and the topology-injector webhook covers all namespaces. The
cluster-wide RBAC that mode needs is `manifests/envoy-gateway-rbac.yaml`.

The one GatewayClass, `hyperfleet`, is `manifests/envoy-gateway-gatewayclass.yaml`,
applied by the same target. It is cluster-scoped and identical for every release, so
the chart does not render it: the Gateway names it with the `gatewayClassName` value.
When you bump `ENVOY_GATEWAY_VERSION`, update `ENVOY_GATEWAY_MANIFEST_SHA256`, then
check by hand that `scripts/patch-envoy-gateway.sh` still applies (it fails if an
upstream edit no longer matches) and that `manifests/envoy-gateway-rbac.yaml` still
matches the ClusterRole the upstream `gateway-helm` chart renders in this mode.

**Upgrading from the hand-written Envoy chart is a breaking change, and an in-place
upgrade is not supported.** Redeploy the environment instead. The proxy Deployment
and its pod labels change (the gateway release now renders the NetworkPolicy that
admits its Envoy pods to the API, so `make install-gateway` applies it; the older API
policy in `network-policies` keeps its old gateway selector until the next full
install, which is harmless), the generated Service is recreated (on GKE the LoadBalancer IP changes), and Envoy Gateway and the Gateway API
CRDs become cluster-wide prerequisites. A fresh `make install-hyperfleet` creates
everything in the right order.

Names to know:

| Name | Value | Why |
| ---- | ----- | --- |
| Service | `hyperfleet-gateway` | What Sentinel and the adapters call (`http://hyperfleet-gateway:8000`); the generated Service is named after the release |
| Gateway, Envoy Deployment and pods | `hyperfleet-gateway` | The release name; the gateway's own NetworkPolicy admits traffic to the API only from pods labelled `gateway.envoyproxy.io/owning-gateway-name` with this name |

**Values.** Only what differs between environments or gateways is a value; the
rest (timeouts, retry counts, the security contexts, the PodDisruptionBudget, the
ext_authz port) is written into the templates. `values.yaml` has these blocks:

| Block | What it sets |
| ----- | ------------ |
| `gatewayClassName` | The shared GatewayClass the Gateway uses (default `hyperfleet`, created by `make install-envoy-gateway`) |
| `gateway` | The Gateway `listeners` (port, protocol, optional `hostname` and `tls`). Routes and authentication attach to every listener except one marked `authenticated: false`, such as the ACME solver listener |
| `upstream` | The backend this gateway fronts, declared in full by every release (`host`, `port`, `podSelector`): all three are required with no default, so the chart assumes nothing about its upstream. `podSelector` is what the NetworkPolicy selects. `tls` (default `true`) turns off Envoy's TLS to the upstream for a backend that does not serve TLS: no upstream Certificate or BackendTLSPolicy renders. Optionally, the Secret with the upstream's serving certificate |
| `envoyProxy` | Replicas, resources, log level, and the Service type and annotations |
| `monitoring.podMonitor.enabled` | Renders a PodMonitor that scrapes the proxy pods; Helmfile sets it when `OBSERVABILITY_ENABLED=true` |
| `headers.strip`, `traffic.retry` | Headers removed before authorization (none by default: a release lists the headers its Authorino sets), and the triggers that are retried (only `GET`, `HEAD`, `PUT` and `DELETE` are, fixed in the route) |
| `traffic.rateLimit` | Layered local rate limiting, `null` by default. `beforeAuth` (per source IP, or one shared bucket for a missing header; client-chosen headers cannot key it, since the client sets them before authorization) is an `EnvoyPatchPolicy`: a second local rate limit filter patched in before `ext_authz`, so its buckets also count the requests Authorino denies. `afterAuth` (per header value, `Exact` or `Distinct`) is the `BackendTrafficPolicy`'s own local limit and runs after authorization; the headers it keys on are not stripped automatically, so list the Authorino-set ones in `headers.strip`. Every limit is `requests` per second (there is no unit), and every 429 Envoy generates carries `Retry-After: 1`, a hint and not a guarantee that a retry succeeds, and the rate-limit problem type; an upstream 429 passes through unchanged. Buckets are per Envoy replica |
| `authorino` | Everything Authorino: the instance (`name`, `image`, `logLevel`, `hosts`, `authConfigLabelSelectors`, `mockIssuerCASecretName`), `wristbandHookImage` (the image of the signing-key hook Jobs, read in every state), `wristbandHeader` (the header the wristband leaves in: the default `authorization` writes `Bearer <wristband>` over the caller's credential; any other name, such as `x-wristband`, carries the raw token and the caller's `authorization` header is deleted after authorization; see below) and its `policy` |
| `authorino.policy` | The AuthConfig this chart renders: identity providers (optional: a machine-only policy is valid), machine identity, the wristband and, as pass-through lists, `extraAuthorization`, `wristband.claims` and `responseHeaders` (the tenant model lives in `helmfile/values/api-gateway.yaml.gotmpl`). The chart assumes nothing about the callers or the upstream: `machineIdentity.audience` (the TokenReview audience) and `wristband.audience` (what the upstream validates the wristband against) are required with no defaults, and `machineIdentity.allowedServiceAccounts` (exact names, empty denies every machine caller) must list the machine callers. `policy.wristband.tokenDuration` defaults to 300; `signingKeySecretName` is the key created on a fresh install; `signingKeys` is set only by `make rotate-wristband-key`. Set `policy: null` for a gateway whose AuthConfigs come from elsewhere: no AuthConfig and no signing-key hooks are rendered |

The certificate Secrets are not values: they are named `<upstream.host>-server-cert`,
`<authorino.name>-server-cert` and `<authorino.name>-oidc-server-cert`.

**The wristband header.** The caller's credential always arrives in `Authorization`. By
default the gateway writes the wristband back there as `Bearer <wristband>`, replacing it.
With `authorino.wristbandHeader: x-wristband` the raw token leaves in that header instead,
and the caller's `Authorization` header is deleted, so the upstream receives the wristband in
one header and nothing else. The token comes from Authorino's ext_authz metadata or, for a
custom name, from the header Authorino set itself; a request with neither is denied (403).
List a custom name in `headers.strip` so it is removed from client requests before authorization and only Authorino can
have set it. It works for a release whose AuthConfigs come from elsewhere (`policy: null`).
The Desire Store gateway is not one of those: it renders its own fleet AuthConfig, and only its
per-partition AuthConfigs come from outside the chart (`desire-store-cluster.sh`). `authorization` is rejected in
`headers.strip`, because removing it before authorization would deny every request.

A second gateway is a second release of the same chart with its own
`fullnameOverride`, `upstream` (all of `host`, `port` and `podSelector`, and
`tls: false` when the backend serves plain HTTP), `authorino.name` and
`authorino.authConfigLabelSelectors`, and `authorino.policy: null` when its
AuthConfigs come from elsewhere; `make validate-authorino` renders two releases
side by side and fails if their objects collide.

The Desire Store gateway is deployed this way in every environment (release
`desire-store-gateway`, values `helmfile/values/desire-store-gateway.yaml.gotmpl`):
it fronts the Desire Store API over plain HTTP (`upstream.tls: false`, until the
Desire Store serves TLS). It renders the fleet-scoped AuthConfig
(`desire-store-policy`): the Adapter and the sweeper authenticate with Hub
service-account tokens minted for the dedicated `hyperfleet-desire-store`
TokenReview audience — a token for the general API's `hyperfleet-api` audience is
not a Desire Store credential. Mint one with the ServiceAccount the policy
allow-lists, the adapter marked `desireStoreClient` (`adapter2-hyperfleet-adapter`
in kind and gcp, where `make mint-machine-token` defaults to `adapter1`; the e2e
environments already default to the right one):
`MACHINE_SERVICE_ACCOUNT=adapter2-hyperfleet-adapter
MACHINE_TOKEN_AUDIENCE=hyperfleet-desire-store make mint-machine-token`. The wristband it issues carries the caller class,
identity and partition (read from the request path) and leaves in `x-wristband`,
matching the Desire Store API's issuer and audience. Per-partition bindings —
one AuthConfig per registered management cluster, on that partition's hostname —
come with the operator (HYPERFLEET-1831), and `make
register-desire-store-cluster` stands in for it (below). A partition hostname
without a registered binding is denied (Authorino matches no AuthConfig for it).

**Rate limiting.** `traffic.rateLimit` layers two local limits (the Desire Store
design: limit invalid traffic before authorization, caller-class and partition
limits after). The before-auth layer can only exist as an `EnvoyPatchPolicy` —
Envoy Gateway adds at most one local rate limit filter, positioned after
`ext_authz` — so the chart patches a second one in at the front of the filter
chain. That patch depends on Envoy Gateway's generated xDS layout; `make
install-envoy-gateway` enables the `EnvoyPatchPolicy` API on the controller, and
every Envoy Gateway version bump must re-verify the patch (the controller
reports `Programmed: False` when the layout changed). The after-auth layer is
the `BackendTrafficPolicy`'s own local limit; the Desire Store gateway's rules
key on `x-hf-caller-class` and `x-hf-partition`, which its AuthConfigs set (the
fleet policy sets `fleet-scoped`, a registered binding `remote-applier`). Every limit
is `requests` per second, and every 429 Envoy generates carries `Retry-After: 1` and the
rate-limit problem type; an upstream 429 passes through unchanged. Buckets are per Envoy
replica, not fleet-wide quotas.

**How gateways are deployed.** Like adapters and Sentinels: each environment lists
its gateways in `helmfile/environments/<env>/gateway-configs.yaml.gotmpl`, and each
entry names the per-gateway values file (the API gateway's is
`helmfile/values/api-gateway.yaml.gotmpl`; values shared by every gateway are in
`base-gateway.yaml.gotmpl`). The API gateway's release name must stay
`hyperfleet-gateway`: object names and the API's CA secret reference derive from it.

**Which AuthConfigs an Authorino loads.** Each Authorino loads only the AuthConfigs whose
labels match its `authorino.authConfigLabelSelectors`, so two instances in one namespace stay
disjoint. The label on the rendered AuthConfig is the release's `authorino.authConfigLabels`
(no default) and must match its own selector: the API gateway's carries
`hyperfleet.io/gateway: api`, matching the selector `hyperfleet.io/gateway=api`,
and the Desire Store's (fleet and per-partition AuthConfigs) carries `hyperfleet.io/desire-store`. The selector has no default: every release sets it, and the API gateway sets `hyperfleet.io/gateway=api` in its values. The selector may use only `key`, `!key`, `key=value` and `key!=value` terms separated
by commas, and it cannot be empty: Authorino treats a selector it cannot parse as matching
everything. The schema only requires a non-empty string; `make validate-authorino` checks
both releases' real Helmfile renders for exactly their own selector and AuthConfig label.

**Leader election.** Each release renders a Role and RoleBinding (`<authorino.name>-leader-election`)
for its own Authorino's leader election, which the operator turns on only when `replicas` is above 1.
The operator also creates a Role of its own, but with one fixed name
(`authorino-leader-election-role`) per namespace, shared by every Authorino in it and
garbage-collected with the one that created it. Lease election does not need it, because the
operator's `authorino-manager-role` grants `leases`, so the release's own Role is defense in depth:
uninstalling one gateway never changes the other's RBAC. `make validate-authorino` checks that both
releases render their own.

### Gateway Authentication (Authorino)

Every API request must have a valid identity before it reaches HyperFleet:
authentication at the gateway is always on and cannot be disabled. Deploying
with a human issuer looks like:

```bash
OIDC_ISSUER_URL=https://issuer.example.com make install-hyperfleet
```

That means:

- human users must send `Authorization: Bearer <token>` from the configured
  OIDC issuer;
- adapters and sentinels authenticate automatically with their Kubernetes
  ServiceAccount tokens as `Authorization: ServiceAccount <token>`;
- unknown ServiceAccounts and unauthenticated requests are denied;
- human identity and tenant information is passed to the API in trusted
  headers; and
- requests are denied if the authentication service is unavailable or does
  not respond in time.

<details>
<summary>Who can access the API?</summary>

```mermaid
flowchart LR
    request["API request"] --> caller{"Who is calling?"}
    caller -->|Human| human{"Valid OIDC token with required tenant claim?"}
    caller -->|Adapter or sentinel| machine{"Valid token from an allowed ServiceAccount?"}
    human -->|Yes| allowed["Request reaches the API"]
    machine -->|Yes| allowed
    human -->|No| denied["Request denied"]
    machine -->|No| denied
```

</details>

#### Before you enable it

Choose an OIDC issuer for human users and confirm that its tokens contain the
claims required by your tenant model. E2E environments default to the namespace-local mock issuer; other environments default to an external issuer:

| `HELMFILE_ENV` | Default `OIDC_ISSUER_MODE` | Mock human issuer used by API/gateway |
| -------------- | -------------------------- | --------------------------- |
| `e2e-gcp`, `e2e-kind` | `mock` | Namespace-local `hyperfleet-mock-oidc` Service |
| `gcp`, `kind` | `external` | Set `OIDC_ISSUER_MODE=mock` explicitly to use the namespace-local `hyperfleet-mock-oidc` Service |

Mock mode is development-only, including in GCP. **Never use it in production.**
It uses the pinned `navikt/mock-oauth2-server` image,
keeps the TLS issuer behind a ClusterIP Service, allows ingress only from Authorino
and the labeled token helper, and uses in-memory signing keys. A mock issuer
restart invalidates previously minted tokens, so mint a fresh token after every
rollout. E2E environments select mock mode by default; set it explicitly for other test deployments.
External mode requires a reachable `https://` `OIDC_ISSUER_URL`. In mock mode,
`OIDC_ISSUER_URL` must be unset because Helmfile derives the mock Service URL.
The mock is installed only in mock mode, and it is ordered before the gateway.
Helmfile retains the disabled release in state so an `install-hyperfleet` mode
change or `uninstall-hyperfleet` removes a previously installed mock issuer.

You do not need to configure credentials manually for adapters and sentinels
deployed by this Helmfile. Their authentication is enabled automatically and
their ServiceAccounts are added to the allow-list. In e2e environments, Helmfile
installs the `hyperfleet-e2e` support chart, which owns `hyperfleet-e2e-runner`.
The E2E process requests a machine token for that ServiceAccount. Temporary
adapters and runner identity are added through e2e-only Helmfile values.

The distinct authorization schemes select mutually exclusive Authorino
authentication methods: `ServiceAccount` invokes Kubernetes TokenReview, while
`Bearer` invokes human OIDC JWT validation. Unknown schemes are denied.

#### Choose a tenant model

`TENANT_MODEL` determines which claims must be present in a human user's token
and which tenant dimensions the API uses to scope resource access:

| Model | Required claim → API key | Optional claim → API key | Use when |
| ----- | ------------------------ | ------------------------ | -------- |
| `onprem` | `org_id` → `org` | `project_id` → `project` | Tenants are organized by organization and optionally project |
| `oracle` | `tenancy_ocid` → `tenancy_ocid` | `compartment_id` → `compartment_id` | Tenants use OCI tenancy and optionally compartment identifiers |

A user whose token is missing the required claim is denied. The optional claim
may be omitted.

> [!IMPORTANT]
> Gateway authentication alone verifies identity and extracts tenant
> information, but does not enable API data isolation. Set
> `TENANT_ISOLATION_ENABLED=true` when tenant separation must be enforced.

#### Deploy

For GCP, enable `use_pubsub` and configure `pubsub_topic_configs` in your
Terraform variables before provisioning. See [Enable Pub/Sub](terraform/README.md#enable-pubsub).
Without them, Terraform does not generate the broker values required by
`HELMFILE_ENV=gcp`. Use an external issuer by default:

```bash
make install-terraform
TENANT_ISOLATION_ENABLED=true \
  OIDC_ISSUER_URL=https://issuer.example.com \
  make install-hyperfleet
```

For a local Kind test deployment, select the development-only mock issuer explicitly:

```bash
HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_ISOLATION_ENABLED=true \
  make install-hyperfleet

HELMFILE_ENV=e2e-gcp NAMESPACE=<your-namespace> \
  TENANT_ISOLATION_ENABLED=true \
  make install-hyperfleet
```

To use a real issuer in an e2e environment, override the mode explicitly:

```bash
HELMFILE_ENV=e2e-gcp NAMESPACE=<your-namespace> \
  OIDC_ISSUER_MODE=external \
  TENANT_ISOLATION_ENABLED=true \
  OIDC_ISSUER_URL=https://issuer.example.com \
  TENANT_MODEL=oracle \
  make install-hyperfleet
```

The deployment command ensures that the shared Authorino operator is installed
before deploying HyperFleet. It serves the whole cluster, so do not uninstall
it while another HyperFleet namespace is using gateway authentication.

#### Settings

| Variable | Default | When to set it |
| -------- | ------- | -------------- |
| `TENANT_ISOLATION_ENABLED` | `false` | Scope API data using the tenant claims in the gateway wristband |
| `OIDC_ISSUER_MODE` | `mock` in `e2e-gcp` and `e2e-kind`; `external` otherwise | Set explicitly to override the environment default |
| `OIDC_ISSUER_URL` | unset | HTTPS human issuer; required unless `OIDC_ISSUER_MODE=mock` |
| `TENANT_MODEL` | `onprem` | Set to `oracle` when tokens use OCI tenancy claims |
| `AUTHORINO_HOSTS` | unset | Add comma-separated external gateway hostnames if users access the gateway through them |
| `AUTHORINO_LOG_LEVEL` | `info` | Increase only when diagnosing authentication problems |
| `ENVOY_LOG_LEVEL` | `info` | Increase only when diagnosing gateway problems |
| `ENVOY_GATEWAY_VERSION` | `v1.9.4` | Pinned Envoy Gateway release; update `ENVOY_GATEWAY_MANIFEST_SHA256` with it and recheck the patches and the RBAC file |
| `ENVOY_GATEWAY_MANIFEST` | the release's `install.yaml` | Point at a mirror for disconnected installs |
| `ENVOY_GATEWAY_MANIFEST_SHA256` | pinned | Checksum of the manifest; the install fails if it does not match |

Internal gateway DNS names and `localhost` work without `AUTHORINO_HOSTS`. If
requests through a LoadBalancer or custom DNS name are denied while local
requests work, add the external hostname, for example:

```bash
AUTHORINO_HOSTS=api.example.com,api-alt.example.com \
  OIDC_ISSUER_MODE=external \
  OIDC_ISSUER_URL=https://issuer.example.com \
  make install-hyperfleet
```

#### Change the tenant model

Reapply the deployment with the new model:

```bash
TENANT_ISOLATION_ENABLED=true \
  OIDC_ISSUER_MODE=external \
  OIDC_ISSUER_URL=https://issuer.example.com \
  make switch-tenant-model TENANT_MODEL=oracle
```

After the switch, human tokens must contain the new model's required claim.
All human tokens must also include `hyperfleet-api` in the JWT `aud` claim.

#### Mock human tokens and gateway checks

The mock issuer exposes a documented Make interface for later gateway suites
and for manual checks. The helper prints only the raw JWT to stdout and sends
mode, model, and claim diagnostics to stderr. It never stores the token in a
Kubernetes Secret, ConfigMap, annotation, or file. Tenant values are sent to a
short-lived pinned curl pod through stdin rather than pod command arguments.
Stdout is therefore a credential-bearing interface: callers must capture it
directly and must not redirect it to logs or other persistent output.

Mint an on-prem token with only its required claim:

```bash
token=$(HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_MODEL=onprem TOKEN_TENANT=org-acme \
  make mint-human-token)
```

Mint one with the optional project claim:

```bash
HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_MODEL=onprem TOKEN_TENANT=org-acme TOKEN_SUBTENANT=project-blue \
  make mint-human-token
```

Mint Oracle and deliberately invalid tokens with the same interface:

```bash
HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_MODEL=oracle TOKEN_TENANT=ocid1.tenancy.oc1..example \
  TOKEN_SUBTENANT=ocid1.compartment.oc1..example make mint-human-token

HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_MODEL=onprem TOKEN_MISSING_REQUIRED=true \
  TOKEN_TENANT=org-acme make mint-human-token

HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_MODEL=oracle TOKEN_MISSING_REQUIRED=true \
  TOKEN_TENANT=ocid1.tenancy.oc1..example make mint-human-token
```

Run the narrow propagation check after installing with tenant isolation. It
creates and cleans up one temporary Cluster, verifies the selected tenancy
values in the API response, and confirms that a token with the wrong audience
receives HTTP 401 and a token without the required claim receives HTTP 403. For `kind` and `e2e-kind`, both
token helpers verify that the active kubectl context is a kind context before
they mutate the cluster:

```bash
HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock \
  TENANT_ISOLATION_ENABLED=true \
  TENANT_MODEL=onprem TOKEN_TENANT=org-acme TOKEN_SUBTENANT=project-blue \
  make check-human-token
```

The helper checks the fixed explicit headers (`x-tenant-org` /
`x-tenant-project` or `x-tenant-tenancy-ocid` / `x-tenant-compartment`). It does
not create a JSON tenancy-context header or support arbitrary future tenant
dimensions. Those require a coordinated gateway AuthConfig and API change.

Envoy replaces the validated original credential with a short-lived Authorino
wristband, and the API validates that wristband against Authorino's OIDC endpoint
using the namespace-local gateway CA. The API never accepts the original human or
ServiceAccount credentials.

#### Rotate the wristband signing key

Run the target with the same variables you deployed with, because it
redeploys the gateway release:

```bash
HELMFILE_ENV=kind make rotate-wristband-key              # overlap, about 6 minutes
HELMFILE_ENV=kind make rotate-wristband-key REVOKE=true  # compromised key
```

The target rotates the API gateway's key (release `hyperfleet-gateway`), the
only gateway whose wristband keys this chart manages. The AuthConfig, the
Authorino instance and the signing-key Secrets are resolved by that release's
labels, and the redeploy is scoped to it, so a second gateway in the namespace
is never touched.

Authorino signs with the first key in the AuthConfig and publishes every key
in its JWKS. The JWT key ID is the Secret name, so every rotation creates a new
Secret, `hyperfleet-wristband-signing-key-<UTC timestamp>`, in-cluster through
the gateway chart's provisioner hook.

- Without `REVOKE`, the AuthConfig goes from `[old]` to `[new, old]`. The
  target waits until Authorino publishes both keys, then the wristband
  `tokenDuration` plus the API's 30-second leeway (330 seconds), then drops the
  old key. No request fails: the API fetches the JWKS again when it sees an
  unknown key ID.
- With `REVOKE=true`, the AuthConfig goes from `[old]` to `[new]` at once.
  Requests in flight with an old wristband can fail. The API stops trusting the
  old key at its next JWKS refresh: the first request with the new key, or at
  most 5 minutes later.

The AuthConfig is the state: it lists the trusted keys and its first entry
signs. The target passes the new key list to the gateway chart, and a plain
`make install-gateway` keeps whatever the AuthConfig already lists. The chart's
provisioner hook creates the new Secret, labeled
`hyperfleet.io/wristband-signing-key=<release>`, before the AuthConfig changes.
After an upgrade, a sweep hook deletes the Secrets labeled for this release that
the AuthConfig no longer lists, so it never touches another release's keys.

If the target stops early, run it again. A rerun issues another key and ends
with only that key. After a stop with `REVOKE=true`, requests with old
wristbands can fail until a run completes. Any labeled Secret that a stopped
run left behind is deleted by the next gateway deploy.

The AuthConfig decides trust, so the right to edit it, like cluster-admin, is an
authentication-boundary privilege. The label only scopes deletion: the sweep
deletes any labeled Secret the AuthConfig does not list.

`helm rollback` of the gateway release to a revision before a completed
rotation is not supported. The restored AuthConfig names a deleted Secret, and
the gateway denies every request. Rolling back to a previous key is not supported: a completed
rotation deletes the old Secret.

#### Machine tokens and TokenReview smoke checks

`make mint-machine-token` requests a short-lived TokenRequest API JWT for a
ServiceAccount. It defaults to `adapter1-hyperfleet-adapter` for `kind` and
`gcp`, and `cl-desire-hyperfleet-adapter` for `e2e-kind` and `e2e-gcp`. It
uses the `hyperfleet-api` audience and a 10-minute duration—the Kubernetes API
server minimum—and prints only the JWT to stdout. Override
`MACHINE_SERVICE_ACCOUNT`, `MACHINE_TOKEN_AUDIENCE`, or
`MACHINE_TOKEN_DURATION` as needed.

```bash
token=$(HELMFILE_ENV=kind \
  make mint-machine-token)

curl -i -H "Authorization: ServiceAccount $token" \
  http://localhost:8000/api/hyperfleet/v1/clusters
```

The `ServiceAccount` authorization scheme is intentional: it selects
Authorino's Kubernetes TokenReview path. To verify a rejection case, request a
token for a ServiceAccount not included in the Helmfile-derived allow-list.

Authorino caches each successful TokenReview for 30 seconds. The cache key is
the whole `Authorization` header. Each sentinel or adapter token causes about
one TokenReview per 30 seconds on each Authorino replica. Authorino does not
cache a rejected token. After a token is revoked, the gateway can accept it for
up to 30 seconds.

The Authorino CR sets `evaluatorCacheSize: 8` (MiB). Authorino does not store a
cache entry larger than 1/1024 of the cache size. With the default 1 MiB, the
limit is 1 KiB, and a ServiceAccount token entry is larger. Then Authorino
caches nothing and logs this only at debug level.

`make validate-authorino` checks the cache key, a positive TTL, and the cache
size. `make check-gateway-e2e` checks that the
gateway rejects a revoked token within one TTL.

#### Gateway end-to-end suite

`make check-gateway-e2e` is the local regression suite for the gateway
boundary. It needs a kind deployment with mock OIDC and tenant isolation:

```bash
HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock TENANT_ISOLATION_ENABLED=true \
  make local-up-kind

make check-gateway-e2e
```

The target defaults to those three values, and values you pass still win. The
suite runs every check on the on-prem tenant model, switches to Oracle, runs
them again, and restores on-prem even when a check fails. Do not redeploy the
gateway or API while it runs. It prints a `PASS` line per check, and on failure
the failing check with a suggested fix.

`make check-human-token` runs only the human token checks.
`GATEWAY_E2E_TIMEOUT` (default 300 seconds) bounds each wait.

`make check-wristband-rotation` needs the same deployment. It is not part of
`check-gateway-e2e` because it takes about 8 minutes. It rotates the key while
it sends one request after another and requires that none fails. It then
redeploys the gateway and checks that the rotated key stays, and finally
revokes the key.

### Desire delivery

Every environment runs the delivery chain API → Sentinel → remote adapter →
desire store → applier. In the run namespace Helmfile deploys:

- `redis`: the desire store (`helm/redis`, Service `redis:6379`, no auth, no
  persistence). The `redis-ingress` NetworkPolicy admits only the remote
  adapter and applier pods.
- `hyperfleet-applier`: the applier chart from the `hyperfleet-applier` repository,
  named `hyperfleet-applier-<namespace>` (shortened with a hash suffix when that
  exceeds 63 characters). It serves the store partition named
  after the namespace and may manage only Namespaces and ConfigMaps.
- The remote adapter: `cl-desire` in `e2e-kind` and `e2e-gcp`, `adapter2` in
  `kind` and `gcp`. It runs the task in `helmfile/configs/base/adapters/remote/`,
  routed through a remote transport to the same partition
  (`helmfile/values/remote-adapter.yaml.gotmpl`). The API
  requires it for clusters like any other adapter.

Kind image builds include the applier and the Desire Store API, so `PROJECTS_DIR` must contain
`hyperfleet-applier` and `hyperfleet-desire-store` (or set `BUILD_IMAGES=false`). `make local-up-kind` and
`make local-up-gcp` both end with `make health-check-desire-delivery`.

The Desire Store API is the service that fronts the desire transport; its data plane
answers 404 until the Postgres store backend mounts (HYPERFLEET-1671).
`make install-desire-store` and `make uninstall-desire-store` manage its release.

**Registering Desire Store clusters.** `make register-desire-store-cluster` is
the stand-in for the operator's bindings (HYPERFLEET-1831): one
AuthConfig per partition, served on `<partition>.desire-store`, authenticating
that cluster's callers with TokenReview (audience `hyperfleet-desire-store`)
restricted to the registered ServiceAccount, and pinning the request's path
partition to the binding's. It issues the same Wristband as the fleet
AuthConfig (issuer, keys and audience are read from the live
`desire-store-policy`, so re-register after a key rotation). Test a registered
cluster with `MACHINE_SERVICE_ACCOUNT=<sa> MACHINE_TOKEN_AUDIENCE=hyperfleet-desire-store
make mint-machine-token` and the request's Host header set to the partition
hostname (wildcard DNS arrives with the certificate stage). Unregistering
deletes the CR, which is revocation: requests on that hostname are denied again
within the accepted 60-second window. The remote management-cluster flow of the
design — their own OIDC-issued JWTs, which Hub TokenReview cannot validate — is
the operator's to implement.

`make install-desire-delivery` and `make uninstall-desire-delivery` manage only
the `redis` and `hyperfleet-applier` releases, for example in a cluster where
the rest of HyperFleet is managed separately:

```bash
HELMFILE_ENV=e2e-gcp NAMESPACE=<namespace> make install-desire-delivery health-check-desire-delivery
```

### E2E specific variables

Variables only needed for e2e environments (HELMFILE_ENV=e2e-gcp/e2e-kind).

| Variable | Default | Description |
|----------|---------|-------------|
| `RUN_ID` | `NAMESPACE` | The runId for the e2e environment |

### Kind specific variables

Variables only needed for kind environments (HELMFILE_ENV=kind/e2e-kind).

| Variable | Default | Description |
| ---------- | --------- | ------------- |
| `PROJECTS_DIR` | `~/openshift-hyperfleet` | Parent dir for sibling repos (image builds) |
| `BUILD_IMAGES` | true | Set to false to skip image builds |
| `KIND_CLUSTER_NAME` | `kind` | The name of the kind cluster |

## Repository Structure

```
hyperfleet-infra/
├── Makefile                          # Entry point: run 'make help'
├── env.gcp, env.kind                 # Variable defaults (GCP: Pub/Sub, LoadBalancer; kind: RabbitMQ, ClusterIP)
├── helmfile/                         # Helmfile state: per-env adapter and sentinel lists, adapter configs, value templates
├── helm/                             # Local charts (gateway, E2E support, Redis, RabbitMQ, mock OIDC, ...)
├── manifests/                        # Plain Kubernetes manifests (priority classes, ...)
├── scripts/                          # Helper scripts, most run through make targets
├── terraform/                        # GKE and shared VPC stacks, OCI CI stack in terraform/oci/ (see terraform/README.md)
├── functions/                        # Go cloud functions
├── ci/tools/                         # Prow build root tools image (see ci/tools/README.md)
├── generated-values-from-terraform/  # Generated, gitignored
└── generated-values-rabbitmq/        # Generated, gitignored
```

The tree lists only the top level, which rarely changes, so it stays accurate.

## Generated Helm Values

Both generated directories are gitignored and must exist before `make install-hyperfleet`.

| Env | How generated | Directory |
| ----- | --------------- | ----------- |
| `gcp` | `make install-terraform` (Terraform `local_file`) | `generated-values-from-terraform/` |
| `kind` | `make generate-rabbitmq-values` (shell script) | `generated-values-rabbitmq/` |
| `e2e-gcp` / `e2e-kind` | Not needed — hardcoded in helmfile | — |

Files written per component:

| File | Component |
| ------ | ----------- |
| `sentinel-clusters.yaml` | Sentinel (cluster events) |
| `sentinel-nodepools.yaml` | Sentinel (nodepool events) |
| `adapter1.yaml` | Adapter 1 |
| `adapter2.yaml` | Adapter 2 |
| `adapter3.yaml` | Adapter 3 |

## Shared Infrastructure (one-time admin setup)

The shared VPC must be deployed once before any developer clusters. This is an admin-only operation:

```bash
cd terraform/shared
terraform init -backend-config=shared.tfbackend
terraform apply
```

See [terraform/shared/README.md](terraform/shared/README.md) for details.

## Lifecycle Enforcer

A Cloud Function (Go) that enforces the [GCP Developer Cluster Lifecycle Policy](https://github.com/openshift-hyperfleet/architecture/blob/main/hyperfleet/docs/gcp-developer-cluster-lifecycle.md) — idle shutdown (>12h), TTL expiration, and missing owner enforcement. Runs hourly via Cloud Scheduler, deployed via Terraform (`enable_lifecycle_enforcer = true`).

See [functions/lifecycle-enforcer/README.md](functions/lifecycle-enforcer/README.md) for architecture, deployment, rollout, and configuration details.

## Related Repositories

- [hyperfleet-api](https://github.com/openshift-hyperfleet/hyperfleet-api) — API server
- [hyperfleet-sentinel](https://github.com/openshift-hyperfleet/hyperfleet-sentinel) — Sentinel
- [hyperfleet-adapter](https://github.com/openshift-hyperfleet/hyperfleet-adapter) — Adapter Framework
- [architecture](https://github.com/openshift-hyperfleet/architecture) — System architecture and standards

## License

Apache License 2.0
