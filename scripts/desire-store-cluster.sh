#!/usr/bin/env bash
# Register and unregister Desire Store clusters: one AuthConfig per partition,
# the stand-in for the Desire Store operator's bindings (HYPERFLEET-1831) until
# it lands. Deleting a partition's AuthConfig is revocation: requests on its
# hostname are denied again within the accepted 60-second window.
#
#   register <partition> --service-account system:serviceaccount:<ns>:<sa>
#   unregister <partition> | unregister --all
#   list
#   render <partition> --service-account ...   (print the YAML instead of applying)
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
  $0 render <partition> --service-account system:serviceaccount:<namespace>:<name>

Environment: NAMESPACE (required), HELMFILE_ENV (kind contexts are checked).
EOF
    exit 1
}

require_namespace() {
    [[ -n "$NAMESPACE" ]] || fail "NAMESPACE must be set (env.kind or env.gcp set it; e2e runs pass their run namespace)"
    kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || fail "namespace $NAMESPACE does not exist"
    case "$HELMFILE_ENV" in
        kind|e2e-kind) ;;
        "") : ;;
        *) return 0 ;;
    esac
    kubectl config current-context 2>/dev/null | grep -q '^kind-' \
        || fail "HELMFILE_ENV=$HELMFILE_ENV needs a kind context (got $(kubectl config current-context 2>/dev/null or echo none)); switch the kubectl context"
}

validate_partition() {
    [[ "$1" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || fail "partition '$1' must be a DNS label (lowercase alphanumerics and dashes)"
    [[ "$1" != "desire-store-policy" ]] || fail "'desire-store-policy' is the fleet AuthConfig's name"
}

validate_service_account() {
    [[ "$1" =~ ^system:serviceaccount:([^:]+):([^:]+)$ ]] || fail "service account '$1' must look like system:serviceaccount:<namespace>:<name>"
    local sa_namespace="${BASH_REMATCH[1]}"
    [[ "$sa_namespace" == "$NAMESPACE" ]] || fail "the service account must live in this namespace ($NAMESPACE), got $sa_namespace"
}

# The wristband block every binding shares with the fleet AuthConfig: issuer,
# lifetime, signing keys and audience. Render falls back to placeholders when
# the fleet CR is unreachable (offline tests), and says so.
read_fleet_wristband() {
    local fleet_json
    if fleet_json=$(kubectl get authconfig "$FLEET_AUTHCONFIG" --namespace "$NAMESPACE" -o json 2>/dev/null); then
        wristband_issuer=$(jq -r '.spec.response.success.dynamicMetadata.wristband.wristband.issuer' <<<"$fleet_json")
        wristband_duration=$(jq -r '.spec.response.success.dynamicMetadata.wristband.wristband.tokenDuration' <<<"$fleet_json")
        wristband_keys=$(jq -c '[.spec.response.success.dynamicMetadata.wristband.wristband.signingKeyRefs[] | {name, algorithm}]' <<<"$fleet_json")
        wristband_audience=$(jq -r '.spec.response.success.dynamicMetadata.wristband.wristband.customClaims.aud.value' <<<"$fleet_json")
        [[ "$wristband_issuer" != "null" && -n "$wristband_issuer" ]] || fail "the fleet AuthConfig $FLEET_AUTHCONFIG has no wristband issuer; is the Desire Store gateway deployed?"
        [[ "$wristband_keys" != "null" && "$wristband_keys" != "[]" ]] || fail "the fleet AuthConfig $FLEET_AUTHCONFIG lists no signing keys"
    else
        echo "WARN: could not read the fleet AuthConfig; rendering with placeholder wristband values" >&2
        wristband_issuer="https://placeholder-authorino-oidc/wristband"
        wristband_duration=300
        wristband_keys='[{"name":"placeholder-key","algorithm":"RS256"}]'
        wristband_audience="$TOKEN_AUDIENCE"
    fi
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
          - predicate: request.path.matches('^/api/hyperfleet/desire-store/v1/partitions/${partition}(/.*)?$')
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
                value: ${partition}
      headers:
        x-hf-caller-class:
          plain:
            value: remote-applier
        x-hf-partition:
          plain:
            value: ${partition}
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
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --service-account) [[ -n "${2:-}" ]] || usage; service_account="$2"; shift 2 ;;
                *) usage ;;
            esac
        done
        [[ -n "$service_account" ]] || usage
        validate_partition "$partition"
        validate_service_account "$service_account"
        if [[ "$command" == "render" ]]; then
            # Offline: no cluster needed, and the wristband block falls back to
            # placeholders when the fleet AuthConfig is unreachable.
            : "${NAMESPACE:=default}"
            read_fleet_wristband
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
            mapfile -t partitions < <(kubectl get authconfig --namespace "$NAMESPACE" \
                -l "$PARTITION_LABEL" -o name | cut -d/ -f2)
            ((${#partitions[@]})) || { echo "OK: no registered partitions"; exit 0; }
            kubectl delete authconfig --namespace "$NAMESPACE" -l "$PARTITION_LABEL" --wait=false
            echo "OK: unregistered ${#partitions[@]} partition(s): ${partitions[*]}"
            echo "The fleet AuthConfig $FLEET_AUTHCONFIG is not labelled $PARTITION_LABEL and is kept."
        else
            [[ -n "${1:-}" ]] || usage
            partition="$1"
            validate_partition "$partition"
            kubectl delete authconfig "desire-store-${partition}" --namespace "$NAMESPACE" --ignore-not-found --wait=false
            echo "OK: unregistered partition ${partition}; requests on ${partition}.desire-store are denied within the 60s revocation window"
        fi
        ;;
    list)
        require_namespace
        kubectl get authconfig --namespace "$NAMESPACE" -l "$PARTITION_LABEL" \
            -o custom-columns='PARTITION:.metadata.labels.hyperfleet\.io/desire-store-partition,HOST:.spec.hosts[0],SERVICE ACCOUNT:.spec.authorization.restrict-to-cluster.patternMatching.patterns[0].value,READY:.status.conditions[?(@.type=="Ready")].status' \
            2>/dev/null || echo "(none)"
        ;;
    *)
        usage
        ;;
esac
