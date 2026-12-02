#!/usr/bin/env bash
# Register and unregister Desire Store clusters: one AuthConfig per partition,
# the stand-in for the Desire Store operator's bindings (HYPERFLEET-1831) until
# it lands. Deleting a partition's AuthConfig is revocation: requests on its
# hostname are denied again within the accepted 60-second window.
#
#   register <partition> --service-account system:serviceaccount:<ns>:<sa>
#   unregister <partition> | unregister --all
#   list
#   render <partition> --service-account ... --issuer ... --token-duration ... --signing-key ... --audience ...
#                                              (print the YAML from the arguments alone: no cluster access)
#
# A binding authenticates its cluster's callers with Kubernetes TokenReview
# (audience hyperfleet-desire-store), restricted to the one registered
# ServiceAccount, and only on paths whose partition equals the binding's. It
# issues the same Wristband as the fleet AuthConfig (desire-store-policy):
# issuer, lifetime, signing keys and audience are read from the live CR, so
# re-registering after a key rotation picks up the new keys. The remote
# management-cluster flow of the design (their own OIDC-issued JWTs, which Hub
# TokenReview cannot validate) is the operator's to implement.
#
# Callers reach their partition's hostname through the gateway with the Host
# header until the wildcard DNS of the certificate stage exists.

set -euo pipefail

NAMESPACE="${NAMESPACE:-}"
HELMFILE_ENV="${HELMFILE_ENV:-}"
FLEET_AUTHCONFIG=desire-store-policy
PARTITION_LABEL=hyperfleet.io/desire-store-partition
TOKEN_AUDIENCE=hyperfleet-desire-store

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

usage() {
    cat >&2 <<EOF
Usage:
  $0 register <partition> --service-account system:serviceaccount:<namespace>:<name>
  $0 unregister <partition> | $0 unregister --all
  $0 list
  $0 render <partition> --service-account system:serviceaccount:<namespace>:<name> \\
      --issuer <url> --token-duration <seconds> --signing-key <secret-name> [--signing-key ...] --audience <aud>

render prints the binding from its arguments and never reads the cluster; register
reads the issuer, lifetime, signing keys and audience from the fleet AuthConfig.

Environment: NAMESPACE (required), HELMFILE_ENV (kind contexts are checked).
EOF
    exit 1
}

require_namespace() {
    [[ -n "$NAMESPACE" ]] || fail "NAMESPACE must be set (env.kind or env.gcp set it; e2e runs pass their run namespace)"
    kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || fail "namespace $NAMESPACE does not exist"
    case "$HELMFILE_ENV" in
        kind|e2e-kind) ;;
        "") return 0 ;;
        *) return 0 ;;
    esac
    kubectl config current-context 2>/dev/null | grep -q '^kind-' \
        || fail "HELMFILE_ENV=$HELMFILE_ENV needs a kind context (got $(kubectl config current-context 2>/dev/null || echo none)); switch the kubectl context"
}

validate_partition() {
    [[ "$1" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || fail "partition '$1' must be a DNS label (lowercase alphanumerics and dashes)"
    # The partition is a label value and a hostname label, both limited to 63.
    (( ${#1} <= 63 )) || fail "partition '$1' is ${#1} characters; a DNS label is at most 63"
    # The partition is written as a label value (63 characters at most), so a
    # longer name would render a manifest the API server rejects.
    (( ${#1} <= 63 )) || fail "partition '$1' is ${#1} characters; a partition name is at most 63"
    [[ "desire-store-$1" != "$FLEET_AUTHCONFIG" ]] \
        || fail "partition '$1' would render the fleet AuthConfig's name ($FLEET_AUTHCONFIG); registering it would overwrite the fleet policy"
}

validate_service_account() {
    # Kubernetes names only: the name is written unquoted into the binding YAML,
    # so a quote, space or newline here would change the rendered document.
    [[ "$1" =~ ^system:serviceaccount:([a-z0-9]([-a-z0-9]*[a-z0-9])?):([a-z0-9]([-a-z0-9.]*[a-z0-9])?)$ ]] || fail "service account '$1' must look like system:serviceaccount:<namespace>:<name>"
    local sa_namespace="${BASH_REMATCH[1]}"
    [[ "$sa_namespace" == "$NAMESPACE" ]] || fail "the service account must live in this namespace ($NAMESPACE), got $sa_namespace"
}

# The wristband block every binding shares with the fleet AuthConfig: issuer,
# lifetime, signing keys and audience, read from the live CR. register fails
# closed, so a binding never references a signing key or issuer that does not
# exist.
read_fleet_wristband() {
    local fleet_json
    fleet_json=$(kubectl get authconfig "$FLEET_AUTHCONFIG" --namespace "$NAMESPACE" -o json 2>/dev/null) \
        || fail "could not read the fleet AuthConfig $FLEET_AUTHCONFIG; nothing was applied (is the Desire Store gateway deployed, and does this context have RBAC to read it?)"
    wristband_issuer=$(jq -r '.spec.response.success.dynamicMetadata.wristband.wristband.issuer' <<<"$fleet_json")
    wristband_duration=$(jq -r '.spec.response.success.dynamicMetadata.wristband.wristband.tokenDuration' <<<"$fleet_json")
    wristband_keys=$(jq -c '[.spec.response.success.dynamicMetadata.wristband.wristband.signingKeyRefs // [] | .[] | {name, algorithm}]' <<<"$fleet_json")
    wristband_audience=$(jq -r '.spec.response.success.dynamicMetadata.wristband.wristband.customClaims.aud.value' <<<"$fleet_json")
    [[ "$wristband_issuer" != "null" && -n "$wristband_issuer" ]] || fail "the fleet AuthConfig $FLEET_AUTHCONFIG has no wristband issuer; is the Desire Store gateway deployed?"
    [[ "$wristband_keys" != "null" && "$wristband_keys" != "[]" ]] || fail "the fleet AuthConfig $FLEET_AUTHCONFIG lists no signing keys"
    # jq -r prints the literal null for a missing path; it must never reach a binding.
    [[ "$wristband_duration" =~ ^[0-9]+$ && "$wristband_duration" -gt 0 ]] \
        || fail "the fleet AuthConfig $FLEET_AUTHCONFIG has no positive wristband tokenDuration (got '$wristband_duration')"
    [[ -n "$wristband_audience" && "$wristband_audience" != "null" ]] \
        || fail "the fleet AuthConfig $FLEET_AUTHCONFIG has no wristband audience (customClaims.aud.value)"
}

# The wristband block of render comes from its arguments. The values are written
# unquoted into the binding, so each is held to the characters it can contain.
wristband_from_arguments() {
    [[ "$wristband_issuer" =~ ^https?://[A-Za-z0-9._:/-]+$ ]] || fail "--issuer must be an http(s) URL without spaces or quotes"
    [[ "$wristband_duration" =~ ^[0-9]+$ && "$wristband_duration" -gt 0 ]] || fail "--token-duration must be a positive number of seconds"
    ((${#signing_keys[@]})) || fail "at least one --signing-key is required (the first signs)"
    local key
    for key in "${signing_keys[@]}"; do
        [[ "$key" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || fail "--signing-key '$key' must be a Secret name (lowercase alphanumerics, dashes and dots)"
    done
    [[ "$wristband_audience" =~ ^[A-Za-z0-9._:/-]+$ ]] || fail "--audience must not be empty or contain spaces or quotes"
    wristband_keys=$(jq -cn '$ARGS.positional | map({name: ., algorithm: "ES256"})' --args "${signing_keys[@]}")
}

render_binding() {
    local partition="$1" service_account="$2"
    cat <<EOF
apiVersion: authorino.kuadrant.io/v1beta3
kind: AuthConfig
metadata:
  name: desire-store-${partition}
  namespace: ${NAMESPACE}
  labels:
    hyperfleet.io/desire-store: "true"
    ${PARTITION_LABEL}: "${partition}"
spec:
  hosts:
    - ${partition}.desire-store
  authentication:
    "cluster-applier":
      when:
        - predicate: request.headers['authorization'].startsWith('ServiceAccount ')
      kubernetesTokenReview:
        audiences:
          - ${TOKEN_AUDIENCE}
      credentials:
        authorizationHeader:
          prefix: ServiceAccount
  authorization:
    "restrict-to-cluster":
      patternMatching:
        patterns:
          - selector: auth.identity.user.username
            operator: eq
            value: ${service_account}
    "restrict-to-partition":
      patternMatching:
        patterns:
          # Marker-anchored: the path's partition segment must equal the
          # binding's, so a registered cluster only reaches its own partition.
          # Suffix segments may not start with . or %: a .. segment would
          # traverse into another partition if the path is not normalized
          # before authorization, and %2e is its encoded form.
          - predicate: request.path.matches('^/api/hyperfleet/desire-store/v1/partitions/${partition}(/[^.%/][^/]*)*/?$')
  response:
    success:
      dynamicMetadata:
        wristband:
          wristband:
            issuer: ${wristband_issuer}
            tokenDuration: ${wristband_duration}
            signingKeyRefs: ${wristband_keys}
            customClaims:
              aud:
                value: ${wristband_audience}
              sub:
                selector: auth.identity.user.username
              hf_identity:
                selector: auth.identity.user.username
              hf_caller_class:
                value: remote-applier
              hf_partition:
                value: "${partition}"
      headers:
        x-hf-caller-class:
          plain:
            value: remote-applier
        x-hf-partition:
          plain:
            value: "${partition}"
EOF
}

command="${1:-}"
shift || true
case "$command" in
    register | render)
        [[ $# -ge 1 ]] || usage
        partition="$1"
        shift
        service_account=""
        wristband_issuer=""
        wristband_duration=""
        wristband_audience=""
        signing_keys=()
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --service-account) [[ -n "${2:-}" ]] || usage; service_account="$2"; shift 2 ;;
                # The wristband block is an argument of render only: register reads it from the cluster.
                --issuer | --token-duration | --signing-key | --audience)
                    [[ "$command" == "render" && -n "${2:-}" ]] || usage
                    case "$1" in
                        --issuer) wristband_issuer="$2" ;;
                        --token-duration) wristband_duration="$2" ;;
                        --signing-key) signing_keys+=("$2") ;;
                        --audience) wristband_audience="$2" ;;
                    esac
                    shift 2 ;;
                *) usage ;;
            esac
        done
        [[ -n "$service_account" ]] || usage
        if [[ "$command" == "render" ]]; then
            [[ -n "$wristband_issuer" && -n "$wristband_duration" && -n "$wristband_audience" ]] || usage
            ((${#signing_keys[@]})) || usage
            # The service account must live in the namespace the binding is for.
            : "${NAMESPACE:=default}"
        fi
        validate_partition "$partition"
        validate_service_account "$service_account"
        if [[ "$command" == "render" ]]; then
            wristband_from_arguments
            render_binding "$partition" "$service_account"
        else
            require_namespace
            read_fleet_wristband
            render_binding "$partition" "$service_account" | kubectl apply -f -
            echo "OK: registered partition ${partition} (host ${partition}.desire-store, caller ${service_account})"
            echo "Revoke with: $0 unregister ${partition}"
        fi
        ;;
    unregister)
        require_namespace
        if [[ "${1:-}" == "--all" ]]; then
            # Delete by label and report what the delete itself names, not an
            # earlier list: a binding registered in between is deleted too, and
            # a failure after partial progress must not claim all are registered.
            deleted=$(kubectl delete authconfig --namespace "$NAMESPACE" -l "$PARTITION_LABEL" --wait=false -o name) \
                || fail "the bulk delete failed in $NAMESPACE; revocation may be partial, run '$0 list' to see which partitions remain"
            if [[ -z "$deleted" || "$deleted" == "No resources found"* ]]; then
                echo "OK: no registered partitions"
                exit 0
            fi
            echo "Requested deletion of $(grep -c . <<<"$deleted") partition binding(s):"
            echo "  ${deleted//$'\n'/$'\n'  }"
            echo "Authorino stops authorizing them once it drops the AuthConfigs (target: within 60s; run '$0 list' to confirm they are gone)."
            echo "The fleet AuthConfig $FLEET_AUTHCONFIG is not labelled $PARTITION_LABEL and is kept."
        else
            [[ -n "${1:-}" ]] || usage
            partition="$1"
            validate_partition "$partition"
            kubectl delete authconfig "desire-store-${partition}" --namespace "$NAMESPACE" --ignore-not-found --wait=false
            echo "OK: requested deletion of partition ${partition}. Authorino stops authorizing ${partition}.desire-store once it drops the AuthConfig (target: within 60s, no upper bound if the control plane is partitioned)."
        fi
        ;;
    list)
        require_namespace
        listing=$(kubectl get authconfig --namespace "$NAMESPACE" -l "$PARTITION_LABEL" -o json) \
            || fail "could not list desire-store partitions in $NAMESPACE"
        if [[ "$(jq '.items | length' <<<"$listing")" == 0 ]]; then
            echo "(none)"
        else
            jq -r '["PARTITION","HOST","SERVICE_ACCOUNT","READY"],
                (.items[] | [
                    .metadata.labels["hyperfleet.io/desire-store-partition"],
                    (.spec.hosts[0] // ""),
                    (.spec.authorization["restrict-to-cluster"].patternMatching.patterns[0].value // ""),
                    ((.status.conditions // []) | map(select(.type == "Ready")) | .[0].status // "")
                ]) | @tsv' <<<"$listing" | column -t -s $'\t'
        fi
        ;;
    *)
        usage
        ;;
esac
