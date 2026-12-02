#!/usr/bin/env bash
# shellcheck disable=SC2016
# The single-quoted curl pod scripts and jq filters expand their own variables.
# Exercise the gateway identity boundary, tenant isolation, machine callers,
# reconciliation, tenant-model switching, the API ingress NetworkPolicy, and the
# Desire Store gateway: shard symmetry, cluster bindings, rate limiting and its
# ingress NetworkPolicy.

set -euo pipefail

PHASE="${1:-}"
NAMESPACE="${NAMESPACE:-}"
HELMFILE_ENV="${HELMFILE_ENV:-}"
OIDC_ISSUER_MODE="${OIDC_ISSUER_MODE:-}"
TENANT_ISOLATION_ENABLED="${TENANT_ISOLATION_ENABLED:-false}"
TENANT_MODEL="${TENANT_MODEL:-onprem}"
GATEWAY_SERVICE="${GATEWAY_SERVICE:-hyperfleet-gateway}"
# Name of the Gateway, which is also the Service name (both are the release name);
# Envoy Gateway labels its proxy pods with it.
GATEWAY_NAME="${GATEWAY_NAME:-$GATEWAY_SERVICE}"
API_SERVICE="${API_SERVICE:-hyperfleet-api}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.22.0@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777}"
GATEWAY_E2E_TIMEOUT="${GATEWAY_E2E_TIMEOUT:-300}"
GATEWAY_E2E_POLL_INTERVAL="${GATEWAY_E2E_POLL_INTERVAL:-5}"

api_path="/api/hyperfleet/v1"
ds_path="/api/hyperfleet/desire-store/v1"
DS_GATEWAY_NAME="${DS_GATEWAY_NAME:-desire-store-gateway}"
DS_API_SERVICE="${DS_API_SERVICE:-hyperfleet-desire-store}"
DS_AUDIENCE=hyperfleet-desire-store
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
run_id="$(date +%s)-${RANDOM}"
pod_labels="app.kubernetes.io/component=gateway-e2e,hyperfleet.io/gateway-e2e-run=${run_id}"
current_cluster_id=""
# Mock issuer tokens expire 600s after minting (helm/mock-oidc tokenExpiry).
# The Cluster owner's token is re-minted once it is half that old, so the
# reconciliation and deletion waits never send an expired token.
owner_token_max_age=300
owner_subject=""
owner_tenant=""
owner_subtenant=""
owner_token=""
owner_token_minted=0
restore_onprem=false
mint_log=""
# The background wristband key rotation and its output file.
rotation_pid=""
rotation_output=""
# The Desire Store partition this run registers (set only by run_desire_store,
# before it registers anything, so cleanup also covers a failed registration).
ds_partition=""
# The check running now, with a fix to print if it fails.
current_check=""
current_hint=""
passed=0

usage() {
    echo "usage: $0 {human|current-model|full|rotation|desire-store}" >&2
}

error() {
    echo "ERROR: $*" >&2
}

fail() {
    error "$@"
    exit 1
}

# Name the check that runs next. If the suite stops before pass, on_exit
# prints this check and the optional hint.
check() {
    current_check="$1"
    current_hint="${2:-}"
}

pass() {
    passed=$((passed + 1))
    printf 'PASS  %s  %s\n' "$TENANT_MODEL" "$current_check"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

response_status() {
    printf '%s' "$1" | head -n 1
}

response_body() {
    printf '%s' "$1" | tail -n +2
}

# The expected status is a regex such as 201 or '401|403'.
require_status() {
    local actual
    local expected="$2"
    local description="$3"
    actual=$(response_status "$1")
    [[ "$actual" =~ ^($expected)$ ]] || fail "$description returned HTTP $actual, expected $expected"
}

# Succeed when jq -e accepts the body with the remaining jq arguments.
body_matches() {
    local body="$1"
    shift
    printf '%s' "$body" | jq -e "$@" >/dev/null
}

configure_model() {
    case "$TENANT_MODEL" in
        onprem)
            required_key="org"
            optional_key="project"
            required_header="x-tenant-org"
            optional_header="x-tenant-project"
            tenant_a="hf-gateway-e2e-onprem-a-${run_id}"
            tenant_b="hf-gateway-e2e-onprem-b-${run_id}"
            subtenant_a="project-a"
            subtenant_b="project-b"
            ;;
        oracle)
            required_key="tenancy_ocid"
            optional_key="compartment_id"
            required_header="x-tenant-tenancy-ocid"
            optional_header="x-tenant-compartment"
            tenant_a="ocid1.tenancy.oc1..hf${run_id}a"
            tenant_b="ocid1.tenancy.oc1..hf${run_id}b"
            subtenant_a="ocid1.compartment.oc1..hf${run_id}a"
            subtenant_b="ocid1.compartment.oc1..hf${run_id}b"
            ;;
        *) fail "TENANT_MODEL must be onprem or oracle" ;;
    esac
}

validate_inputs() {
    case "$PHASE" in
        human|current-model|full|rotation|desire-store) ;;
        *) usage; exit 1 ;;
    esac
    if [[ "$PHASE" == "full" && "$HELMFILE_ENV" != "kind" ]]; then
        fail "full requires HELMFILE_ENV=kind because it verifies Cilium NetworkPolicy enforcement"
    fi
    require_command kubectl
    require_command jq
    [[ -n "$NAMESPACE" ]] || fail "NAMESPACE is required"
    if [[ "$PHASE" == "desire-store" ]]; then
        # The Desire Store phase mints no human tokens: it needs neither the
        # mock issuer nor tenant isolation.
        configure_model
        return
    fi
    [[ "$OIDC_ISSUER_MODE" == "mock" ]] || fail "$PHASE requires OIDC_ISSUER_MODE=mock"
    [[ "$TENANT_ISOLATION_ENABLED" == "true" ]] || fail "$PHASE requires TENANT_ISOLATION_ENABLED=true"
    configure_model
}

# Print a response as a status line followed by its body. Credentials are read
# from standard input inside the pod and never appear in pod specs or argv.
# Arguments after the body are extra "name: value" request headers.
api_request() {
    local method="$1"
    local path="$2"
    local scheme="$3"
    local token="$4"
    # The Desire Store checks target the other gateway through the same helper.
    local gateway_service="${REQUEST_GATEWAY:-$GATEWAY_SERVICE}"
    local body=""
    if (( $# >= 5 )); then
        body="$5"
        shift 5
    else
        shift 4
    fi

    printf '%s\n' "$token" | kubectl run "hf-gateway-e2e-request-${run_id}-${RANDOM}" \
        --namespace "$NAMESPACE" \
        --labels="$pod_labels" \
        --image="$CURL_IMAGE" \
        --restart=Never \
        --rm \
        --quiet \
        --stdin \
        --attach \
        --command -- sh -c '
set -eu
read -r token
method="$1"
path="$2"
scheme="$3"
body="$4"
gateway_service="$5"
shift 5
# Replace each remaining header argument with -H and the header.
n=$#
while [ "$n" -gt 0 ]; do
    set -- "$@" -H "$1"
    shift
    n=$((n - 1))
done
set -- "$@" -sS --connect-timeout 5 --max-time 20 -o /tmp/response -w "%{http_code}" -X "$method" "http://${gateway_service}:8000${path}"
if [ "$scheme" != "none" ]; then
    set -- "$@" -H "Authorization: ${scheme} ${token}"
fi
if [ -n "$body" ]; then
    set -- "$@" -H "Content-Type: application/json" --data-raw "$body"
fi
status=$(curl "$@")
printf "%s\\n" "$status"
cat /tmp/response
' -- "$method" "$path" "$scheme" "$body" "$gateway_service" "$@"
}

# The helper's diagnostics are shown only when minting fails. Callers override
# TOKEN_AUDIENCE or TENANT_MODEL by prefixing the call.
mint_human_token() {
    TOKEN_SUBJECT="$1" TOKEN_TENANT="$2" TOKEN_SUBTENANT="$3" TOKEN_MISSING_REQUIRED="${4:-false}" \
        "$SCRIPT_DIR/mint-human-token.sh" 2>"$mint_log" || { cat "$mint_log" >&2; return 1; }
}

# Mint the Cluster owner's token when it is missing or older than
# owner_token_max_age. Call it in this shell before each owner request.
refresh_owner_token() {
    if [[ -n "$owner_token" ]] && (( SECONDS - owner_token_minted < owner_token_max_age )); then
        return 0
    fi
    owner_token=$(mint_human_token "$owner_subject" "$owner_tenant" "$owner_subtenant") || return 1
    owner_token_minted=$SECONDS
}

set_owner() {
    owner_subject="$1"
    owner_tenant="$2"
    owner_subtenant="$3"
    owner_token=""
    refresh_owner_token
}

# Send a request on a path unique to this check and require that the gateway
# denied it. Envoy logs UAEX (denied by ext_authz) and no upstream host ("-")
# for a request it answered without contacting the API. Requiring that entry,
# rather than the absence of an API log line, fails when the evidence is
# missing.
expect_denied_at_gateway() {
    local name="$1"
    local scheme="$2"
    local token="$3"
    local expected="${4:-401|403}"
    # The Desire Store checks deny on the other gateway and under another path
    # base; extra arguments become request headers (e.g. the partition Host).
    local gateway="${REQUEST_GATEWAY_NAME:-$GATEWAY_NAME}"
    local base_path="${REQUEST_PATH_BASE:-$api_path}"
    local path="${base_path}/gateway-e2e-${name}-${TENANT_MODEL}-${run_id}"
    local response entry deadline
    shift 3
    if (( $# )); then expected="$1"; shift; fi
    response=$(api_request GET "$path" "$scheme" "$token" "" "$@")
    require_status "$response" "$expected" "$name request"
    deadline=$((SECONDS + GATEWAY_E2E_TIMEOUT))
    while (( SECONDS < deadline )); do
        # Envoy writes access log lines asynchronously, and a pod that cannot
        # serve logs yet is read again on the next poll.
        entry=$(kubectl logs --namespace "$NAMESPACE" -l "gateway.envoyproxy.io/owning-gateway-name=${gateway}" \
            --container envoy --since=10m --tail=-1 2>/dev/null | grep -F -- " ${path} " || true)
        if [[ -n "$entry" ]]; then
            [[ "$entry" == *" UAEX "* && "$entry" == *'"-"' ]] \
                || fail "gateway forwarded $path to the API instead of denying it at ext_authz"
            return
        fi
        sleep "$GATEWAY_E2E_POLL_INTERVAL"
    done
    fail "gateway access log has no entry for denied request $path within ${GATEWAY_E2E_TIMEOUT}s"
}

# The API returns tenancy as a flat map of the tenant headers it received, so
# an exact match also proves that no forged tenant header was stored.
assert_tenancy() {
    local body="$1"
    local tenant="$2"
    local subtenant="$3"
    body_matches "$body" --arg required "$required_key" --arg tenant "$tenant" \
        --arg optional "$optional_key" --arg subtenant "$subtenant" \
        '.tenancy == ({($required): $tenant} + (if $subtenant == "" then {} else {($optional): $subtenant} end))' \
        || fail "API stored tenancy $(printf '%s' "$body" | jq -c '.tenancy?' 2>/dev/null), expected ${required_key}=${tenant} and ${optional_key}=${subtenant:-<absent>}"
}

wait_for_reconciled() {
    local cluster_id="$1"
    local deadline=$((SECONDS + GATEWAY_E2E_TIMEOUT))
    local response
    while (( SECONDS < deadline )); do
        refresh_owner_token || fail "could not mint a token for the reconciliation poll"
        response=$(api_request GET "${api_path}/clusters/${cluster_id}" Bearer "$owner_token") || fail "reconciliation poll failed"
        if [[ "$(response_status "$response")" == "200" ]] && body_matches "$(response_body "$response")" \
            '.status.conditions[]? | select(.type == "Reconciled" and (.status == "True" or .status == true))'; then
            return
        fi
        sleep "$GATEWAY_E2E_POLL_INTERVAL"
    done
    fail "cluster $cluster_id did not reach Reconciled=True within ${GATEWAY_E2E_TIMEOUT}s"
}

cleanup_current_cluster() {
    if [[ -z "$current_cluster_id" ]]; then
        return 0
    fi
    local response status deadline
    refresh_owner_token || return 1
    response=$(api_request DELETE "${api_path}/clusters/${current_cluster_id}" Bearer "$owner_token") || return 1
    status=$(response_status "$response")
    case "$status" in
        200|202|404) ;;
        *) return 1 ;;
    esac
    deadline=$((SECONDS + GATEWAY_E2E_TIMEOUT))
    while (( SECONDS < deadline )); do
        refresh_owner_token || return 1
        response=$(api_request GET "${api_path}/clusters/${current_cluster_id}" Bearer "$owner_token") || return 1
        if [[ "$(response_status "$response")" == "404" ]]; then
            current_cluster_id=""
            return 0
        fi
        sleep "$GATEWAY_E2E_POLL_INTERVAL"
    done
    error "cluster cleanup did not return HTTP 404 within ${GATEWAY_E2E_TIMEOUT}s"
    return 1
}

cleanup_resources() {
    local rc=0
    cleanup_current_cluster || { error "failed to clean the suite-owned Cluster"; rc=1; }
    kubectl delete pod --namespace "$NAMESPACE" -l "$pod_labels" \
        --ignore-not-found --wait=false >/dev/null 2>&1 || rc=1
    kubectl delete authconfig,secret,serviceaccount --namespace "$NAMESPACE" -l hyperfleet.io/gateway-e2e-run="${run_id}" \
        --ignore-not-found --wait=false >/dev/null 2>&1 || rc=1
    # Only this run's partition. --all would also revoke partitions that
    # developers registered by hand in the same namespace.
    if [[ -n "$ds_partition" ]]; then
        NAMESPACE="$NAMESPACE" HELMFILE_ENV="${HELMFILE_ENV}" "$SCRIPT_DIR/desire-store-cluster.sh" \
            unregister "$ds_partition" >/dev/null 2>&1 \
            || { error "failed to unregister partition $ds_partition"; rc=1; }
    fi
    rm -f "$mint_log"
    [[ -z "$rotation_output" ]] || rm -f "$rotation_output"
    return "$rc"
}

# Helmfile waits for the gateway and API rollouts. It prints full release
# diffs, so show them only when the switch fails.
switch_model() {
    local output
    output=$(make -C "$REPO_ROOT" --no-print-directory switch-tenant-model TENANT_MODEL="$1" 2>&1) || {
        printf '%s\n' "$output" >&2
        return 1
    }
    TENANT_MODEL="$1"
    configure_model
}

# The AuthConfig can still apply the previous policy right after a switch, so
# poll until the gateway denies an on-prem token and accepts an Oracle one. A
# mint or request can fail while old gateway pods drain, so a failure counts
# as an unsuccessful attempt.
wait_for_oracle_policy() {
    local onprem_subject="$1"
    local onprem_tenant="$2"
    local deadline=$((SECONDS + GATEWAY_E2E_TIMEOUT))
    local onprem_token oracle_token onprem_response oracle_response onprem_status oracle_status
    while (( SECONDS < deadline )); do
        onprem_status="error"
        oracle_status="error"
        if onprem_token=$(TENANT_MODEL=onprem mint_human_token "$onprem_subject" "$onprem_tenant" "") \
            && oracle_token=$(mint_human_token "hf-gateway-e2e-policy-${run_id}@example.com" "$tenant_a" "") \
            && onprem_response=$(api_request GET "${api_path}/clusters" Bearer "$onprem_token") \
            && oracle_response=$(api_request GET "${api_path}/clusters" Bearer "$oracle_token"); then
            onprem_status=$(response_status "$onprem_response")
            oracle_status=$(response_status "$oracle_response")
            if [[ "$onprem_status" == "403" && "$oracle_status" == "200" ]]; then
                return
            fi
        fi
        sleep "$GATEWAY_E2E_POLL_INTERVAL"
    done
    fail "gateway did not enforce the Oracle model within ${GATEWAY_E2E_TIMEOUT}s (on-prem token HTTP ${onprem_status}, Oracle token HTTP ${oracle_status})"
}

# Print the failed check while TENANT_MODEL still names the failing model,
# then clean up, restore on-prem, and print the result.
on_exit() {
    local rc=$?
    trap - EXIT
    if (( rc != 0 )); then
        printf 'FAIL  %s  %s\n' "$TENANT_MODEL" "$current_check"
        [[ -z "$current_hint" ]] || printf '      Fix: %s\n' "$current_hint"
    fi
    # Stopping the rotation midway could leave the gateway release stuck in
    # pending-upgrade, so let it finish instead of outliving the suite.
    if [[ -n "$rotation_pid" ]]; then
        echo "Waiting for the background wristband key rotation to finish..." >&2
        wait "$rotation_pid" || {
            cat "$rotation_output" >&2
            error "wristband key rotation failed: rerun make rotate-wristband-key"
            rc=1
        }
    fi
    cleanup_resources || {
        error "cleanup failed: delete leftover hf-gateway-e2e-* pods and Clusters by hand"
        rc=1
    }
    if [[ "$restore_onprem" == "true" ]]; then
        echo "Restoring tenant model to onprem..." >&2
        switch_model onprem || {
            error "tenant model NOT restored. Run: HELMFILE_ENV=$HELMFILE_ENV OIDC_ISSUER_MODE=mock TENANT_ISOLATION_ENABLED=true make switch-tenant-model TENANT_MODEL=onprem"
            rc=1
        }
    fi
    if (( rc == 0 )); then
        printf '\nResult: PASSED (%d checks)\n' "$passed"
    else
        printf '\nResult: FAILED (%d checks passed)\n' "$passed"
    fi
    exit "$rc"
}

run_human_phase() {
    local subject tenant subtenant response body name token
    if [[ "$PHASE" == "human" ]]; then
        subject="${TOKEN_SUBJECT:-human@example.com}"
        tenant="${TOKEN_TENANT:-}"
        subtenant="${TOKEN_SUBTENANT:-}"
        [[ -n "$tenant" ]] || fail "TOKEN_TENANT is required for the human phase"
    else
        subject="hf-gateway-e2e-human-${run_id}@example.com"
        tenant="$tenant_a"
        subtenant="$subtenant_a"
    fi
    check "valid human token creates a Cluster stamped with its tenant"
    name="hf-gateway-e2e-human-${TENANT_MODEL}-${run_id}"
    set_owner "$subject" "$tenant" "$subtenant"
    response=$(api_request POST "${api_path}/clusters" Bearer "$owner_token" \
        "{\"kind\":\"Cluster\",\"name\":\"${name}\",\"spec\":{\"region\":\"us-east-1\"}}")
    require_status "$response" 201 "valid human token cluster creation"
    body=$(response_body "$response")
    current_cluster_id=$(printf '%s' "$body" | jq -er '.id | select(type == "string" and length > 0)') \
        || fail "valid human token response did not contain a cluster id"
    assert_tenancy "$body" "$tenant" "$subtenant"
    cleanup_current_cluster || fail "could not clean human token smoke resource"
    pass

    # The gateway JWT authentication enforces the audience, so a mismatch fails
    # authentication (401) rather than authorization (403).
    check "token for another audience fails authentication (401)"
    token=$(TOKEN_AUDIENCE=some-other-app mint_human_token "$subject" "$tenant" "$subtenant")
    response=$(api_request GET "${api_path}/clusters" Bearer "$token")
    require_status "$response" 401 "wrong-audience token"
    pass

    check "token without the required ${required_key} claim is denied (403)"
    token=$(mint_human_token "$subject" "$tenant" "$subtenant" true)
    response=$(api_request GET "${api_path}/clusters" Bearer "$token")
    require_status "$response" 403 "missing required claim token"
    pass
}

run_current_model() {
    local subject_a="hf-gateway-e2e-a-${run_id}@example.com"
    local response body name token method
    run_human_phase

    check "missing, invalid, and unknown-scheme credentials are denied at the gateway, never reaching the API"
    expect_denied_at_gateway missing none ""
    expect_denied_at_gateway invalid Bearer "not-a-jwt-${run_id}"
    # Only Bearer (humans) and ServiceAccount (machines) select an
    # authentication method, so any other scheme must be denied.
    expect_denied_at_gateway unknown-scheme Basic "aGY6Z2F0ZXdheS1lMmU="
    pass

    # Authorino overwrites the forged required tenant, system, and identity
    # headers. Tenant A's token has no optional claim, so Authorino sets no
    # optional tenant header and only Envoy's stripping keeps the forged one
    # out of the stored tenancy.
    check "forged identity and tenant headers are replaced, and a forged ${optional_header} is stripped"
    set_owner "$subject_a" "$tenant_a" ""
    name="hf-gateway-e2e-${TENANT_MODEL}-${run_id}"
    response=$(api_request POST "${api_path}/clusters" Bearer "$owner_token" \
        "{\"kind\":\"Cluster\",\"name\":\"${name}\",\"spec\":{\"region\":\"us-east-1\"}}" \
        "${required_header}: forged-tenant" "${optional_header}: forged-subtenant" \
        'x-hyperfleet-system: true' "x-hyperfleet-identity: forged-${run_id}@example.com")
    require_status "$response" 201 "forged-header cluster creation"
    body=$(response_body "$response")
    current_cluster_id=$(printf '%s' "$body" | jq -er '.id | select(type == "string" and length > 0)') \
        || fail "forged-header cluster response did not contain a cluster id"
    assert_tenancy "$body" "$tenant_a" ""
    # The wristband gives the API a caller identity, its subject.
    body_matches "$body" --arg subject "$subject_a" '.created_by == $subject' \
        || fail "API did not record the gateway-derived identity $subject_a as created_by"
    pass

    # The namespace's default ServiceAccount is never on the gateway allow-list.
    check "unlisted ServiceAccount and a ServiceAccount token sent as Bearer are denied"
    token=$(kubectl create token default --namespace "$NAMESPACE" --audience=hyperfleet-api)
    response=$(api_request GET "${api_path}/clusters" ServiceAccount "$token")
    require_status "$response" 403 "unlisted ServiceAccount"
    response=$(api_request GET "${api_path}/clusters" Bearer "$token")
    require_status "$response" '401|403' "ServiceAccount token sent as Bearer"
    pass

    check "Cluster reaches Reconciled=True through Sentinel and adapters" \
        "check the Sentinel and adapter logs; they authenticate to the gateway with their ServiceAccounts"
    wait_for_reconciled "$current_cluster_id"
    pass

    # Tenant B's token is minted here, so it is never older than these requests.
    check "tenant B cannot list, read, patch, or delete tenant A's Cluster after reconciliation"
    token=$(mint_human_token "hf-gateway-e2e-b-${run_id}@example.com" "$tenant_b" "$subtenant_b")
    response=$(api_request GET "${api_path}/clusters" Bearer "$token")
    require_status "$response" 200 "tenant B cluster list"
    body_matches "$(response_body "$response")" --arg id "$current_cluster_id" 'all(.items[]; .id != $id)' \
        || fail "tenant B list contains tenant A cluster $current_cluster_id"
    for method in GET DELETE; do
        response=$(api_request "$method" "${api_path}/clusters/${current_cluster_id}" Bearer "$token")
        require_status "$response" 404 "tenant B $method on tenant A cluster"
    done
    response=$(api_request PATCH "${api_path}/clusters/${current_cluster_id}" Bearer "$token" \
        '{"spec":{"region":"us-west-2"}}')
    require_status "$response" 404 "tenant B PATCH on tenant A cluster"
    pass

    check "Cluster is hard-deleted"
    cleanup_current_cluster || fail "could not hard-delete lifecycle Cluster"
    pass
}

# The probe pod reaches the gateway, then sends the same request directly to
# the API, which the NetworkPolicy must drop (curl exit 28, no HTTP status).
run_network_policy_probe() {
    local output result_pattern='gateway=([0-9]+) api_exit=([0-9]+) api=([0-9]+)'
    check "direct in-cluster request to the API is dropped while the gateway stays reachable" \
        "use the kind cluster from make local-up-kind, which installs Cilium and the NetworkPolicies"
    output=$(kubectl run "hf-gateway-e2e-netpol-${run_id}" --namespace "$NAMESPACE" \
        --labels="$pod_labels" \
        --image="$CURL_IMAGE" --restart=Never --rm --quiet --attach --command -- sh -c '
gateway=$(curl -s --connect-timeout 5 --max-time 10 -o /dev/null -w "%{http_code}" "http://$1:8000/api/hyperfleet/v1/clusters")
api=$(curl -k -s --connect-timeout 5 --max-time 10 -o /dev/null -w "%{http_code}" "https://$2:8000/api/hyperfleet/v1/clusters")
api_exit=$?
printf "gateway=%s api_exit=%s api=%s\\n" "$gateway" "$api_exit" "$api"
' -- "$GATEWAY_SERVICE" "$API_SERVICE") || fail "NetworkPolicy probe pod failed"
    [[ "$output" =~ $result_pattern ]] || fail "NetworkPolicy probe printed no result: $output"
    [[ "${BASH_REMATCH[1]}" != "000" ]] || fail "gateway is unreachable from the probe pod"
    [[ "${BASH_REMATCH[2]}" == "28" && "${BASH_REMATCH[3]}" == "000" ]] \
        || fail "direct API request was not dropped by NetworkPolicy (curl exit ${BASH_REMATCH[2]}, HTTP ${BASH_REMATCH[3]})"
    pass
}

# A request forwarded by the Desire Store gateway: the data plane is not
# mounted yet (HYPERFLEET-1671), so the response is its plain-text 404 — and the
# access log must show via_upstream, never the UAEX flag of an ext_authz denial.
expect_ds_forwarded() {
    local name="$1"
    local scheme="$2"
    local token="$3"
    local extra_host="${4:-}"
    # The path partition makes the request unique; the fleet policy's shape rule
    # requires the /partitions/ prefix, so the unique segment lives there.
    local path_partition="${5:-gateway-e2e-${name}-${run_id}}"
    local path="${ds_path}/partitions/${path_partition}/desires"
    local response entry deadline
    local headers=()
    [[ -z "$extra_host" ]] || headers=("Host: ${extra_host}")
    response=$(REQUEST_GATEWAY="$DS_GATEWAY_NAME" api_request GET "$path" "$scheme" "$token" "" ${headers[@]+"${headers[@]}"})
    require_status "$response" 404 "$name request"
    [[ "$(response_body "$response")" == *"404 page not found"* ]] \
        || fail "$name was answered by the gateway, not the Desire Store data plane (body: $(response_body "$response" | head -c 80))"
    deadline=$((SECONDS + GATEWAY_E2E_TIMEOUT))
    while (( SECONDS < deadline )); do
        entry=$(kubectl logs --namespace "$NAMESPACE" -l "gateway.envoyproxy.io/owning-gateway-name=${DS_GATEWAY_NAME}" \
            --container envoy --since=10m --tail=-1 2>/dev/null | grep -F -- " ${path} " || true)
        if [[ -n "$entry" ]]; then
            [[ "$entry" == *" via_upstream "* ]] \
                || fail "the Desire Store gateway denied $path at ext_authz instead of forwarding it"
            return
        fi
        sleep "$GATEWAY_E2E_POLL_INTERVAL"
    done
    fail "Desire Store gateway access log has no entry for $path within ${GATEWAY_E2E_TIMEOUT}s"
}

# A denial on the Desire Store gateway. Status codes are ambiguous there —
# Authorino's no-AuthConfig denial is a 404, the same code the data plane
# answers — so the proof is the UAEX access-log flag, never the code.
expect_ds_denied() {
    local name="$1"
    local scheme="$2"
    local token="$3"
    local extra_host="${4:-}"
    local path_partition="${5:-gateway-e2e-${name}-${run_id}}"
    local headers=()
    # Arguments beyond the fifth are extra request headers (forged-header checks).
    if (( $# > 5 )); then shift 5; else shift $#; fi
    [[ -z "$extra_host" ]] || headers=("Host: ${extra_host}")
    headers+=("$@")
    REQUEST_GATEWAY="$DS_GATEWAY_NAME" REQUEST_GATEWAY_NAME="$DS_GATEWAY_NAME" \
        REQUEST_PATH_BASE="$ds_path/partitions/${path_partition}" \
        expect_denied_at_gateway "$name" "$scheme" "$token" "${DS_EXPECTED:-401|403|404}" ${headers[@]+"${headers[@]}"}
}

# Mint a projected ServiceAccount token for one audience.
mint_sa_token() {
    local sa_name="$1"
    local audience="$2"
    kubectl create token "$sa_name" --namespace "$NAMESPACE" --audience="$audience"
}

# One service account from the fleet AuthConfig's allow-list, the desire-store
# adapters this environment deploys. The CR is the source of truth.
fleet_allow_listed_sa() {
    local pattern
    pattern=$(kubectl get authconfig desire-store-policy --namespace "$NAMESPACE" \
        -o jsonpath='{.spec.authorization.restrict-system-subjects.patternMatching.patterns[0].value}') \
        || return 1
    # The value is ^system:serviceaccount:<ns>:(sa-a|sa-b|...)$: strip the
    # anchors and the group parens and take the first alternative.
    [[ -n "$pattern" ]] || return 1
    printf '%s' "$pattern" | tr -d '^$()' | cut -d'|' -f1
}

run_desire_store() {
    local ds_sa ds_sa_name ds_token api_token sentinel_sa sentinel_token partition nonallowlisted_sa nonallowlisted_token response
    kubectl wait --for=condition=Programmed "gateway/${DS_GATEWAY_NAME}" --namespace "$NAMESPACE" \
        --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
    kubectl wait --for=condition=Available deployment --namespace "$NAMESPACE" \
        -l "gateway.envoyproxy.io/owning-gateway-name=${DS_GATEWAY_NAME}" \
        --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
    kubectl wait --for=condition=Available "deployment/${DS_API_SERVICE}" --namespace "$NAMESPACE" \
        --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
    kubectl wait --for=condition=Ready authconfig/desire-store-policy \
        --namespace "$NAMESPACE" --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null

    # A ServiceAccount this run creates, so it is never on the fleet allow-list.
    nonallowlisted_sa="gateway-e2e-unlisted-${run_id}"
    kubectl create serviceaccount "$nonallowlisted_sa" --namespace "$NAMESPACE" >/dev/null
    kubectl label serviceaccount "$nonallowlisted_sa" --namespace "$NAMESPACE" "hyperfleet.io/gateway-e2e-run=${run_id}" >/dev/null
    nonallowlisted_token=$(mint_sa_token "$nonallowlisted_sa" "$DS_AUDIENCE") \
        || fail "could not mint a token for $nonallowlisted_sa"

    ds_sa=$(fleet_allow_listed_sa) || fail "could not read the fleet AuthConfig's allow-list"
    [[ -n "$ds_sa" ]] || fail "the fleet AuthConfig allow-lists no service account; is the Desire Store gateway deployed?"
    ds_sa_name="${ds_sa##*:}"
    sentinel_sa=$(kubectl get serviceaccount --namespace "$NAMESPACE" \
        -l app.kubernetes.io/name=hyperfleet-sentinel -o name | head -n 1 | cut -d/ -f2)
    [[ -n "$sentinel_sa" ]] || fail "no Sentinel service account found in $NAMESPACE"
    partition="e2e-${run_id}"
    ds_partition="$partition"

    check "the same credential authenticates on one gateway and is denied on the other, both ways" \
        "the two Authorinos must stay disjoint: audience and shard label separate them"
    sentinel_token=$(mint_sa_token "$sentinel_sa" hyperfleet-api)
    response=$(api_request GET "${api_path}/clusters" ServiceAccount "$sentinel_token")
    require_status "$response" 200 "sentinel request through the general gateway"
    expect_ds_denied shard-sentinel ServiceAccount "$sentinel_token"
    ds_token=$(mint_sa_token "$ds_sa_name" "$DS_AUDIENCE")
    expect_denied_at_gateway shard-ds-credential ServiceAccount "$ds_token" '401|403'
    pass

    check "the Desire Store fleet policy admits only its audience, its callers and the partition path shape"
    api_token=$(mint_sa_token "$ds_sa_name" hyperfleet-api)
    expect_ds_forwarded fleet-token ServiceAccount "$ds_token"
    expect_ds_denied fleet-no-credential none ""
    expect_ds_denied fleet-wrong-audience ServiceAccount "$api_token"
    expect_ds_denied fleet-unlisted-service-account ServiceAccount "$nonallowlisted_token"
    # The malformed-path case needs a path outside /partitions/, which the
    # DS helpers never build (they put the unique segment in the partition
    # position so the fleet policy's shape rule accepts it).
    REQUEST_GATEWAY="$DS_GATEWAY_NAME" REQUEST_GATEWAY_NAME="$DS_GATEWAY_NAME" \
        REQUEST_PATH_BASE="$ds_path" \
        expect_denied_at_gateway fleet-malformed-path ServiceAccount "$ds_token" '401|403|404'
    pass

    # The full forged-header check (the API echoing what it received) waits for
    # the data plane (HYPERFLEET-1671); provable now: a forged wristband, with
    # the caller-class and partition headers forged alongside it, authenticates
    # nothing.
    check "a forged wristband is not a credential"
    # No partition Host: the fleet policy itself must deny the forged wristband.
    expect_ds_denied forged-wristband none "" "" "gateway-e2e-forged-${run_id}" \
        "x-wristband: forged" "x-hf-partition: forged" "x-hf-caller-class: forged"
    pass

    check "registering a cluster binds its service account to its partition hostname"
    NAMESPACE="$NAMESPACE" HELMFILE_ENV="$HELMFILE_ENV" "$SCRIPT_DIR/desire-store-cluster.sh" \
        register "$partition" --service-account "$ds_sa" >/dev/null \
        || fail "registering partition $partition failed"
    kubectl wait --for=condition=Ready "authconfig/desire-store-${partition}" \
        --namespace "$NAMESPACE" --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
    expect_ds_forwarded binding-own-partition ServiceAccount "$ds_token" "${partition}.desire-store" "$partition"
    DS_EXPECTED=403 expect_ds_denied binding-other-service-account ServiceAccount "$nonallowlisted_token" "${partition}.desire-store" "$partition"
    expect_ds_denied binding-cross-partition ServiceAccount "$ds_token" "${partition}.desire-store" "other-${partition}"
    REQUEST_PATH_BASE="$ds_path/partitions/${partition}" \
        expect_denied_at_gateway binding-on-general-gateway ServiceAccount "$ds_token" '404' "Host: ${partition}.desire-store"
    pass

    check "traffic the gateway denies is rate limited before authorization, and the 429 carries Retry-After and the problem type"
    # Every request goes to a hostname with no binding, so Authorino denies it
    # and the after-auth limit never sees it: a 429 can only come from the
    # before-auth filter, which counts denied traffic. 60 requests run in
    # parallel from one pod (one curl, [1-60] expands to 60 transfers), so they
    # arrive within milliseconds, far above the per-IP bucket whatever the speed
    # of the pod. Each transfer keeps its body and all headers land in one file,
    # so every 429 is checked, not one sample: each must carry a Retry-After
    # header and the rate-limit problem body.
    ds_ratelimit_output=$(kubectl exec --namespace "$NAMESPACE" deploy/"$DS_API_SERVICE" -- sh -c '
host="$1"
authorization="$2"
url="$3"
dir=$(mktemp -d)
codes=$(curl -Z --parallel-max 30 -s -o "$dir/body_#1" -D "$dir/headers" -w "%{http_code}\n" --max-time 10 \
    -H "Host: $host" -H "Authorization: $authorization" "${url}?n=[1-60]")
limited=$(printf "%s\n" "$codes" | grep -c "^429$")
retry_after=$(tr -d "\r" < "$dir/headers" | grep -ci "^retry-after: ")
problem_bodies=$(grep -l "HYPERFLEET-LMT-001" "$dir"/body_* 2>/dev/null | wc -l)
rm -rf "$dir"
printf "LIMITED:%s RETRY_AFTER:%s PROBLEM_BODIES:%s\n" "$limited" "$retry_after" "$problem_bodies"
' -- "unregistered-${run_id}.desire-store" "ServiceAccount ${ds_token}" \
        "http://${DS_GATEWAY_NAME}:8000${ds_path}/partitions/gateway-e2e-burst-${run_id}/desires" 2>&1) \
        || fail "the rate-limit burst pod failed: $ds_ratelimit_output"
    [[ "$ds_ratelimit_output" =~ LIMITED:([0-9]+)\ RETRY_AFTER:([0-9]+)\ PROBLEM_BODIES:([0-9]+) ]] \
        || fail "the rate-limit burst printed no result: $ds_ratelimit_output"
    local limited="${BASH_REMATCH[1]}" retry_after="${BASH_REMATCH[2]}" problem_bodies="${BASH_REMATCH[3]}"
    (( limited > 0 )) || fail "a 60-request parallel burst produced no 429 ($ds_ratelimit_output)"
    (( retry_after == limited )) || fail "$limited requests were rate limited but $retry_after carry a Retry-After header"
    (( problem_bodies == limited )) || fail "$limited requests were rate limited but $problem_bodies carry the rate-limit problem body (HYPERFLEET-LMT-001)"
    pass

    # The accepted revocation window is 60s from the delete. Probes are sent
    # only inside it, and only a gateway denial ends the wait: a 429 is the rate
    # limiter and a 5xx an outage, neither shows the partition is revoked.
    check "unregistering a cluster revokes it within the 60s window" \
        "the AuthConfig delete did not stop Authorino authorizing the partition within the 60s revocation window"
    NAMESPACE="$NAMESPACE" HELMFILE_ENV="$HELMFILE_ENV" "$SCRIPT_DIR/desire-store-cluster.sh" \
        unregister "$partition" >/dev/null || fail "unregistering partition $partition failed"
    local revoked=false revoke_window_end=$((SECONDS + 60)) probe_status probe_body
    while (( SECONDS < revoke_window_end )); do
        response=$(REQUEST_GATEWAY="$DS_GATEWAY_NAME" api_request GET \
            "${ds_path}/partitions/${partition}/gateway-e2e-revoked-${run_id}/desires" ServiceAccount "$ds_token" \
            "" "Host: ${partition}.desire-store")
        probe_status=$(response_status "$response")
        probe_body=$(response_body "$response")
        # Still forwarded: the data plane answers 404 "404 page not found".
        if [[ "$probe_status" =~ ^(401|403)$ || ( "$probe_status" == 404 && "$probe_body" != *"404 page not found"* ) ]]; then
            revoked=true
            break
        fi
        sleep "$GATEWAY_E2E_POLL_INTERVAL"
    done
    [[ "$revoked" == true ]] || fail "partition $partition was not denied within the 60s revocation window after unregistering (last response: HTTP $probe_status)"
    # The denial must be ext_authz's (UAEX in the access log).
    expect_ds_denied revoked ServiceAccount "$ds_token" "${partition}.desire-store" "$partition"
    pass

    check "partition cleanup never touches the fleet AuthConfig"
    NAMESPACE="$NAMESPACE" HELMFILE_ENV="$HELMFILE_ENV" "$SCRIPT_DIR/desire-store-cluster.sh" \
        unregister "$partition" >/dev/null || fail "unregistering partition $partition again failed"
    kubectl get authconfig desire-store-policy --namespace "$NAMESPACE" >/dev/null 2>&1 \
        || fail "unregistering partition $partition deleted the fleet AuthConfig"
    pass

    check "the Desire Store API is reachable only through its gateway" \
        "use the kind cluster from make local-up-kind, which installs Cilium and the NetworkPolicies"
    local ds_result_pattern='gateway=([0-9]+) store_exit=([0-9]+) store=([0-9]+)'
    local output
    output=$(kubectl run "hf-gateway-e2e-ds-netpol-${run_id}" --namespace "$NAMESPACE" \
        --labels="$pod_labels" \
        --image="$CURL_IMAGE" --restart=Never --rm --quiet --attach --command -- sh -c '
gateway=$(curl -s --connect-timeout 5 --max-time 10 -o /dev/null -w "%{http_code}" "http://$1:8000/api/hyperfleet/desire-store/v1/partitions/p/desires")
store=$(curl -s --connect-timeout 5 --max-time 10 -o /dev/null -w "%{http_code}" "http://$2:8000/api/hyperfleet/desire-store/v1/partitions/p/desires")
store_exit=$?
printf "gateway=%s store_exit=%s store=%s\n" "$gateway" "$store_exit" "$store"
' -- "$DS_GATEWAY_NAME" "$DS_API_SERVICE") || fail "Desire Store NetworkPolicy probe pod failed"
    [[ "$output" =~ $ds_result_pattern ]] || fail "Desire Store NetworkPolicy probe printed no result: $output"
    [[ "${BASH_REMATCH[1]}" != "000" ]] || fail "the Desire Store gateway is unreachable from the probe pod"
    [[ "${BASH_REMATCH[2]}" == "28" && "${BASH_REMATCH[3]}" == "000" ]] \
        || fail "direct Desire Store request was not dropped by NetworkPolicy (curl exit ${BASH_REMATCH[2]}, HTTP ${BASH_REMATCH[3]})"
    pass
}

# Authorino caches a successful TokenReview per Authorization header for the cache TTL
# of the hyperfleet-components method. The check binds a token to a Secret.
# Deleting the Secret revokes the token.
# The next request must still pass: this shows that the cache stores entries.
# A request sent one TTL after the revocation must be rejected.
# Each Authorino replica has its own cache, so the check needs exactly one replica.
run_machine_token_cache() {
    local ttl replicas service_account secret token response status stored revoked sent
    check "a revoked machine token is served from the TokenReview cache, then rejected within one cache ttl" \
        "Rejected at once means the TokenReview result was not cached. Check evaluatorCacheSize on the Authorino CR. At debug level, Authorino logs 'unable to store data in the cache'."
    ttl=$(kubectl get authconfig hyperfleet-tenant-policy --namespace "$NAMESPACE" -o json \
        | jq -er '.spec.authentication["hyperfleet-components"].cache.ttl | select(type == "number" and . > 0)') \
        || fail "the live AuthConfig has no positive TokenReview cache ttl"
    # Count the ready Authorino pods behind the Service the suite already reads.
    replicas=$(kubectl get endpoints authorino-authorino-oidc --namespace "$NAMESPACE" -o json \
        | jq '[.subsets[]?.addresses[]?] | length') \
        || fail "could not read the Authorino endpoints"
    [[ "$replicas" == "1" ]] \
        || fail "the cache check needs one Authorino replica, found '${replicas}': each replica has its own cache"
    # Helmfile puts every sentinel ServiceAccount on the gateway allow-list.
    service_account=$(kubectl get deployment --namespace "$NAMESPACE" -l app.kubernetes.io/name=hyperfleet-sentinel \
        -o jsonpath='{.items[0].spec.template.spec.serviceAccountName}')
    [[ -n "$service_account" ]] || fail "no sentinel ServiceAccount found"
    secret="hf-gateway-e2e-revoke-${run_id}"
    # Create the Secret with its label in one call, so cleanup always finds it.
    kubectl create secret generic "$secret" --namespace "$NAMESPACE" --dry-run=client -o yaml \
        | kubectl label --local -f - hyperfleet.io/gateway-e2e-run="${run_id}" -o yaml \
        | kubectl create -f - >/dev/null
    token=$(kubectl create token "$service_account" --namespace "$NAMESPACE" --audience=hyperfleet-api \
        --bound-object-kind Secret --bound-object-name "$secret")
    response=$(api_request GET "${api_path}/clusters" ServiceAccount "$token")
    require_status "$response" 200 "machine token before the revocation"
    stored=$SECONDS
    kubectl delete secret "$secret" --namespace "$NAMESPACE" --wait=true >/dev/null
    revoked=$SECONDS
    response=$(api_request GET "${api_path}/clusters" ServiceAccount "$token")
    status=$(response_status "$response")
    if [[ "$status" == "401" ]] && (( SECONDS - stored > ttl )); then
        fail "the revocation took $((SECONDS - stored))s, longer than the cache ttl ${ttl}s, so the cache entry expired before the check"
    fi
    require_status "$response" 200 "revoked machine token inside the cache ttl"
    # SECONDS counts whole seconds. The cached entry was stored before the revocation.
    # A request sent at revoked + ttl + 1 or later comes after that entry expired.
    while true; do
        sent=$SECONDS
        response=$(api_request GET "${api_path}/clusters" ServiceAccount "$token")
        status=$(response_status "$response")
        case "$status" in
            401) break ;;
            200) (( sent - revoked <= ttl )) \
                || fail "revoked machine token still accepted $((sent - revoked))s after the revocation, cache ttl ${ttl}s" ;;
            *) fail "revoked machine token returned HTTP $status, expected 200 or 401" ;;
        esac
        sleep 1
    done
    pass
}

run_full() {
    [[ "$TENANT_MODEL" == "onprem" ]] || fail "full must start with TENANT_MODEL=onprem"
    local onprem_subject="hf-gateway-e2e-old-${run_id}@example.com"
    local onprem_tenant="$tenant_a"
    local token
    run_network_policy_probe
    run_current_model
    run_desire_store
    run_machine_token_cache

    # The mock issuer serves both models, so on-prem tokens are minted after
    # the switch with the claims the on-prem pass just accepted. No token has
    # to outlive the switch.
    check "tenant model switches to Oracle through configuration only" \
        "nothing else may redeploy the gateway or API while the suite runs"
    restore_onprem=true
    switch_model oracle
    wait_for_oracle_policy "$onprem_subject" "$onprem_tenant"
    pass

    check "on-prem token is rejected at the gateway after the switch" \
        "nothing else may redeploy the gateway or API while the suite runs"
    token=$(TENANT_MODEL=onprem mint_human_token "$onprem_subject" "$onprem_tenant" "")
    expect_denied_at_gateway old-token Bearer "$token" 403
    pass

    run_current_model
}

signing_keys() {
    kubectl get authconfig hyperfleet-tenant-policy --namespace "$NAMESPACE" \
        -o jsonpath='{.spec.response.success.dynamicMetadata.wristband.wristband.signingKeyRefs[*].name}'
}

jwks_key_ids() {
    kubectl get --raw "/api/v1/namespaces/${NAMESPACE}/services/https:authorino-authorino-oidc:8083/proxy/${NAMESPACE}/hyperfleet-tenant-policy/wristband/.well-known/openid-connect/certs" \
        | jq -r '[.keys[].kid] | join(" ")'
}

# Require that the rotation left exactly one key, a new one, that Authorino
# publishes only it, and that every key it replaced is deleted.
assert_rotated() {
    local before="$1" after="$2" key
    [[ -n "$after" && "$after" != *" "* ]] || fail "AuthConfig signs with '$after', expected one key"
    [[ " $before " != *" $after "* ]] || fail "AuthConfig still signs with $after, a key from before the rotation"
    [[ "$(jwks_key_ids)" == "$after" ]] || fail "Authorino publishes '$(jwks_key_ids)', expected only $after"
    for key in $before; do
        ! kubectl get secret "$key" --namespace "$NAMESPACE" >/dev/null 2>&1 \
            || fail "replaced signing key Secret $key was not deleted"
    done
    [[ "$(kubectl get secret --namespace "$NAMESPACE" -l hyperfleet.io/wristband-signing-key=hyperfleet-gateway -o name)" == "secret/$after" ]] \
        || fail "signing key Secrets other than $after remain"
}

# The API gateway's rotation must leave the Desire Store gateway's signing key
# alone: its fleet AuthConfig key list and issuer, the key Secret (identity,
# version, label, content), the keys its Authorino publishes and the Secrets
# its release labels. The Desire Store gateway is deployed in every
# environment, so a missing AuthConfig or any failed read is a failure, never a
# skip. Each read is checked: inside $(...) errexit is off, so a failed read
# would otherwise be hidden by the next command. Capture a snapshot only with
# `snap=$(ds_key_state) || fail ...`, never inside another command's arguments,
# where the substitution's status is lost.
ds_key_state() {
    kubectl get authconfig desire-store-policy --namespace "$NAMESPACE" -o json \
        | jq -cS '.spec.response.success.dynamicMetadata.wristband.wristband | {signingKeyRefs, issuer, tokenDuration}' || return 1
    kubectl get secret desire-store-wristband-signing-key --namespace "$NAMESPACE" \
        -o jsonpath='{.metadata.uid} {.metadata.resourceVersion} {.metadata.labels.hyperfleet\.io/wristband-signing-key}{"\n"}' || return 1
    kubectl get secret desire-store-wristband-signing-key --namespace "$NAMESPACE" -o json \
        | jq -cS .data | sha256sum || return 1
    kubectl get secret --namespace "$NAMESPACE" -l "hyperfleet.io/wristband-signing-key=${DS_GATEWAY_NAME}" -o name \
        | sort || return 1
    kubectl get --raw "/api/v1/namespaces/${NAMESPACE}/services/https:authorino-ds-authorino-oidc:8083/proxy/${NAMESPACE}/desire-store-policy/wristband/.well-known/openid-connect/certs" \
        | jq -r '[.keys[].kid] | sort | join(" ")' || return 1
}

# The Desire Store gateway's Helm revision and pods: unchanged across a rotation
# of the API key, which syncs only the API gateway's release.
ds_release_state() {
    helm list --namespace "$NAMESPACE" -f "^${DS_GATEWAY_NAME}\$" -o json \
        | jq -er '.[0] // empty | "\(.revision) \(.updated)"' || return 1
    kubectl get pods --namespace "$NAMESPACE" -l "gateway.envoyproxy.io/owning-gateway-name=${DS_GATEWAY_NAME}" \
        -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort || return 1
    kubectl get pods --namespace "$NAMESPACE" -l authorino-resource=authorino-ds \
        -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort || return 1
}

# $1 is the snapshot taken before, $2 the function that takes it again, $3 what
# it describes.
assert_ds_unchanged() {
    local after
    after=$("$2") || fail "could not read $3"
    [[ "$1" == "$after" ]] || fail "$3 changed:
--- before
$1
--- after
$after"
}

# A rotation without REVOKE must not fail a single request, so the requests
# run one after another for as long as the rotation runs, including its wait
# for old wristbands to expire.
run_rotation() {
    local before after output response status requests=0 failures=0 rotation_rc=0
    local ds_keys_before ds_release_before
    set_owner "hf-gateway-e2e-rotation-${run_id}@example.com" "$tenant_a" ""
    ds_keys_before=$(ds_key_state) || fail "could not read the Desire Store signing key state; is the Desire Store gateway deployed?"

    check "wristband signing key rotates without a failed request, and the Desire Store key is untouched"
    before=$(signing_keys)
    ds_release_before=$(ds_release_state) || fail "could not read the Desire Store gateway release state"
    rotation_output=$(mktemp)
    make -C "$REPO_ROOT" --no-print-directory rotate-wristband-key REVOKE=false >"$rotation_output" 2>&1 &
    rotation_pid=$!
    while kill -0 "$rotation_pid" 2>/dev/null; do
        refresh_owner_token || fail "could not mint a token during the rotation"
        status="error"
        response=$(api_request GET "${api_path}/clusters" Bearer "$owner_token") \
            && status=$(response_status "$response")
        requests=$((requests + 1))
        [[ "$status" == "200" ]] || failures=$((failures + 1))
    done
    wait "$rotation_pid" || rotation_rc=$?
    rotation_pid=""
    (( rotation_rc == 0 )) || { cat "$rotation_output" >&2; fail "make rotate-wristband-key failed"; }
    (( failures == 0 )) || fail "$failures of $requests requests failed during the rotation"
    after=$(signing_keys)
    assert_rotated "$before" "$after"
    assert_ds_unchanged "$ds_keys_before" ds_key_state "the Desire Store signing key state"
    assert_ds_unchanged "$ds_release_before" ds_release_state "the Desire Store gateway release or pods"
    pass

    # sync always upgrades, so the chart re-renders the keys from the live
    # AuthConfig without the rotation's one-off value.
    check "a gateway redeploy keeps the rotated key"
    output=$(helmfile -f "$REPO_ROOT/helmfile/helmfile.yaml.gotmpl" -e "$HELMFILE_ENV" \
        -l component=gateway sync 2>&1) || { printf '%s\n' "$output" >&2; fail "gateway sync failed"; }
    [[ "$(signing_keys)" == "$after" ]] || fail "gateway redeploy changed the signing keys to '$(signing_keys)', expected $after"
    assert_ds_unchanged "$ds_keys_before" ds_key_state "the Desire Store signing key state after the redeploy"
    pass

    check "revoked unlabeled wristband signing key is replaced at once and requests succeed, the Desire Store key untouched"
    before="$after"
    ds_release_before=$(ds_release_state) || fail "could not read the Desire Store gateway release state"
    # A key from a deployment before keys were labeled has no label.
    kubectl label secret "$before" --namespace "$NAMESPACE" hyperfleet.io/wristband-signing-key- >/dev/null
    output=$(make -C "$REPO_ROOT" --no-print-directory rotate-wristband-key REVOKE=true 2>&1) \
        || { printf '%s\n' "$output" >&2; fail "make rotate-wristband-key REVOKE=true failed"; }
    assert_rotated "$before" "$(signing_keys)"
    assert_ds_unchanged "$ds_keys_before" ds_key_state "the Desire Store signing key state after the revocation"
    assert_ds_unchanged "$ds_release_before" ds_release_state "the Desire Store gateway release or pods after the revocation"
    refresh_owner_token || fail "could not mint a token after the revocation"
    response=$(api_request GET "${api_path}/clusters" Bearer "$owner_token")
    require_status "$response" 200 "request after the revocation"
    pass
}

validate_inputs
# mint-human-token.sh reads these from the environment.
export NAMESPACE OIDC_ISSUER_MODE TENANT_MODEL
mint_log=$(mktemp)
trap on_exit EXIT
check "HyperFleet stack is deployed and ready" \
    "bring it up with: HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock TENANT_ISOLATION_ENABLED=true make local-up-kind"
kubectl wait --for=condition=Programmed "gateway/${GATEWAY_NAME}" --namespace "$NAMESPACE" \
    --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
kubectl wait --for=condition=Available deployment --namespace "$NAMESPACE" \
    -l "gateway.envoyproxy.io/owning-gateway-name=${GATEWAY_NAME}" \
    --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
kubectl wait --for=condition=Available deployment --namespace "$NAMESPACE" \
    -l 'app.kubernetes.io/name in (mock-oidc,hyperfleet-api,hyperfleet-sentinel,hyperfleet-adapter)' \
    --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
kubectl wait --for=condition=Ready authconfig/hyperfleet-tenant-policy \
    --namespace "$NAMESPACE" --timeout="${GATEWAY_E2E_TIMEOUT}s" >/dev/null
pass
case "$PHASE" in
    human) run_human_phase ;;
    current-model) run_current_model ;;
    full) run_full ;;
    rotation) run_rotation ;;
    desire-store) run_desire_store ;;
esac
