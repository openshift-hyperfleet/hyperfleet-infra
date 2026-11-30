# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
This repository does not follow traditional semantic versioning — Terraform modules are versioned
via git tags, Helm charts are versioned in their component repositories, and infrastructure changes
are deployed directly from `main`. See [CONTRIBUTING.md](CONTRIBUTING.md#release-process) for details.

## [Unreleased]

### Added

- The Desire Store API is deployed as a `hyperfleet-desire-store` Helmfile release in every environment (HYPERFLEET-1829), pulling the chart from its repo via helm-git like the API. `make install-desire-store`/`uninstall-desire-store` manage it, kind image builds build it (`DESIRE_STORE_REPOSITORY`, `DESIRE_STORE_IMAGE_TAG`, `DESIRE_STORE_CHART_REF`), and `values/base-desire-store.yaml.gotmpl` supplies its required config. Its data plane answers 404 until the Postgres store backend mounts (HYPERFLEET-1671); the wristband and sweeper settings in the values are provisional until the Desire Store gateway and its operator land.
- The Desire Store gateway is deployed as a second `hyperfleet-gateway` release (`desire-store-gateway`) in every environment (HYPERFLEET-1829): it fronts the Desire Store API, uses a dedicated Authorino (`authorino-ds`, shard `hyperfleet.io/desire-store`) and the `x-wristband` hand-off, and renders no AuthConfig — its Authorino fails closed and denies every request until the operator's AuthConfigs land (HYPERFLEET-1831). The new `upstream.tls` value (default `true`) turns off Envoy's TLS to an upstream that does not serve TLS: the upstream Certificate, the upstream BackendTLSPolicy and the waiter's wait on it do not render. The Desire Store sets it to `false` until it gains TLS serving.
- `make register-desire-store-cluster` / `unregister-desire-store-cluster` / `list-desire-store-clusters` (`scripts/desire-store-cluster.sh`) manage Desire Store cluster bindings as a stand-in for the operator (HYPERFLEET-1831): one AuthConfig per partition on `<partition>.desire-store`, TokenReview (audience `hyperfleet-desire-store`) restricted to the registered ServiceAccount, the path partition pinned to the binding, and the fleet AuthConfig's Wristband (issuer, keys and audience read from the live `desire-store-policy`, so re-registering after a key rotation picks up the new keys). Deleting the CR is revocation. The remote management-cluster JWT flow of the design is the operator's to implement.
- The Desire Store gateway renders the fleet-scoped AuthConfig (`desire-store-policy`, HYPERFLEET-1829): TokenReview for the dedicated `hyperfleet-desire-store` audience, the deployed desire-store adapters allow-listed, the partition-path shape rule, and wristband/response claims carrying `hf_caller_class`, `hf_identity` and the path-extracted `hf_partition` — which the after-auth rate limit keys on. Its signing key is chart-managed (`desire-store-wristband-signing-key`, its own hooks). The wristband issuer matches the Desire Store API's deployed issuer and audience exactly. Chart changes behind it, with the general gateway's render unchanged: `authorino.authConfigName` and `authorino.authConfigLabels` are values (the label has no default — Helm merges maps, so a default would leak into every release); `authorino.policy.identityProviders` is optional (a machine-only policy is fail-closed); and wristband claims, success headers and extra authorization rules moved from the hardcoded template into `wristband.customClaims`, `responseHeaders` and `extraAuthorization` values (the tenant-model logic now lives in `values/api-gateway.yaml.gotmpl`).
- The gateway chart rate limits locally in two layers (`traffic.rateLimit`, default null). `beforeAuth` (per source IP, per header value, or one shared bucket for a missing header) is an `EnvoyPatchPolicy`: a second local rate limit filter patched in before `ext_authz` — Envoy Gateway adds at most one, after `ext_authz` — so junk traffic is counted even when Authorino denies it. `afterAuth` (per header value, `Exact` or `Distinct`) is the `BackendTrafficPolicy`'s own local limit, keyed on the headers Authorino sets, which join the always-stripped list. Every 429 carries `Retry-After` and the rate-limit problem type. The Desire Store gateway ships provisional rules: its after-auth layer is inert until the operator's AuthConfigs emit `x-hf-caller-class` and `x-hf-partition`. `install-envoy-gateway` now also enables the `EnvoyPatchPolicy` API on the controller.

### Changed

- **BREAKING:** the `hyperfleet-gateway` chart now renders Envoy Gateway and Gateway API resources (`Gateway`, `EnvoyProxy`, `HTTPRoute`, policies) instead of a hand-written Envoy Deployment, ConfigMap and Services (HYPERFLEET-1910, ADR-0036). `make install-envoy-gateway` (pinned, patched upstream manifest plus the shared `hyperfleet` GatewayClass) is a new prerequisite of `install-hyperfleet` and `install-gateway`. In-place upgrades are not supported: redeploy the environment.
- **BREAKING:** the only authentication model is the former `EDGE+API`: Authorino validates the caller at the gateway and issues the wristband the API trusts. `AUTH_MODE` (`NONE`, `EDGE`, `API`) is removed from the Makefile, the env files, the Helmfile, the scripts and the docs, along with `authorino.mode` (earlier `auth.mode`), `authorino.enabled` and `authorino.policy.wristband.enabled` in the gateway chart (Authorino, the SecurityPolicy and the wristband hand-off are always rendered), the Kubernetes OIDC discovery prerequisite that only API mode used, and the `maybe-install-authorino-operator` target (`install-authorino-operator` always runs). A human issuer is required: `OIDC_ISSUER_URL`, or `OIDC_ISSUER_MODE=mock`. The wristband hook image is `authorino.wristbandHookImage` instead of `auth.wristband.lifecycle.image`; `headers.stripOverride` replaces `envoy.stripHeaders` and only adds to a fixed list, so the identity and tenant headers are always stripped; only `GET`, `HEAD`, `PUT` and `DELETE` are retried.
- `make rotate-wristband-key` rotates the API gateway's key (release `hyperfleet-gateway`) and is scoped to that one release: the AuthConfig, the Authorino instance, the sweep label and the helmfile redeploy no longer target every `component=gateway` release, so a second gateway in the namespace is never re-synced with the API gateway's signing keys (the Desire Store's keys come from its operator, not this chart).
- The gateway chart assumes nothing about its callers either: `authorino.policy.machineIdentity.audience`, `authorino.policy.wristband.audience` and `authorino.policy.identityProviders` are required with no defaults, and `machineIdentity.allowedServiceAccounts` no longer defaults to the kind environment's Sentinels and adapters (Helmfile derives the real list; an empty list is valid and denies every machine caller). The renders are unchanged.
- The gateway chart has no default upstream: `upstream.host`, `upstream.port` and `upstream.podSelector` are all required, so a release declares the backend it fronts in full (`ci/lint-values.yaml` supplies them for `helm lint`). The Helmfile follows the adapter pattern: each environment lists its gateways in `helmfile/environments/<env>/gateway-configs.yaml.gotmpl`, the API gateway's values moved from `base-gateway.yaml.gotmpl` to `values/api-gateway.yaml.gotmpl`, and `base-gateway.yaml.gotmpl` keeps only what every gateway shares. The renders are unchanged.
- `make check-gateway-e2e` verifies shard isolation live: a decoy AuthConfig labeled for another shard must stay status-less and authorize nothing while the real policy stays Ready, so a selector that failed open in Authorino fails the suite.
- The gateway chart labels the AuthConfig it renders `hyperfleet.io/gateway: general` and its Authorino selects exactly that (`authorino.authConfigLabelSelectors`, now required and validated: only `key`, `!key`, `key=value` and `key!=value` terms, because Authorino treats a selector it cannot parse as matching everything), so a second Authorino in the namespace, with its own shard label, never loads the same AuthConfig.
- The gateway chart renders the NetworkPolicy that admits its own Envoy pods to its upstream (`upstream.podSelector`, `upstream.port`), so a second gateway gets one automatically; `helm/network-policies` no longer names the gateway and `gatewayName` is removed.
- The wristband lifetime is a value again: `authorino.policy.wristband.tokenDuration` (seconds, default 300, minimum 1) replaces the duration the Envoy Gateway rework had hardcoded in the AuthConfig.
- The gateway chart's `authorino.wristbandHeader` sets the header the wristband leaves in: the default `authorization` keeps `Bearer <wristband>` over the caller's credential, and a custom name such as `x-wristband` carries the raw token and deletes the caller's `Authorization` header after authorization, which a release with `authorino.policy: null` (the Desire Store) can use.
- Wristband signing-key Secrets are labelled `hyperfleet.io/wristband-signing-key=<release>`, and the sweep only deletes the keys of its own release.

### Added

- CONTRIBUTING.md with development setup and common tasks
- CHANGELOG.md following Keep a Changelog format
- CLAUDE.md with AI agent optimization guidelines

## [0.1.0](https://github.com/openshift-hyperfleet/hyperfleet-infra/releases/tag/v0.1.0) - 2026-02-23

### Added

- Initial infrastructure repository for HyperFleet development environments
- Makefile-driven workflow for provisioning and deployment
- Terraform modules for GCP infrastructure (GKE clusters, Pub/Sub, VPC)
- Helm charts for HyperFleet components (API, Sentinels, Adapters)
- Support for two message broker backends: Google Pub/Sub and RabbitMQ
- Automated Helm values generation from Terraform outputs
- Maestro server and agent deployment support
- Multi-environment support via Terraform workspaces
- Development RabbitMQ manifest for non-GCP deployments
- Comprehensive README with quick start guides for both broker types
