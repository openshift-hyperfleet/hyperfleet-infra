#!/usr/bin/env bash
set -euo pipefail

namespace="${1:?namespace is required}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kubectl -n "$namespace" get secret hyperfleet-postgresql-tls \
  -o 'jsonpath={.data.ca\.crt}' | base64 -d > "$tmp/ca.crt"
[[ -s "$tmp/ca.crt" ]] || { echo "ERROR: PostgreSQL CA is not ready" >&2; exit 1; }
echo "WARNING: existing API-embedded PostgreSQL data is not migrated to the shared database." >&2

create_secret() {
  local name="$1"
  shift
  kubectl -n "$namespace" create secret generic "$name" "$@" \
    --from-file=ca.crt="$tmp/ca.crt" \
    --dry-run=client -o yaml | kubectl -n "$namespace" apply -f - >/dev/null
}

# Development-only fixed credentials; never use these secrets in production.
create_secret hyperfleet-api-db \
  --from-literal=db.host=hyperfleet-postgresql \
  --from-literal=db.port=5432 \
  --from-literal=db.name=hyperfleet \
  --from-literal=db.user=hyperfleet \
  --from-literal=db.password=hyperfleet

create_desire_store_secret() {
  local name="$1" username="$2" password="$3"
  create_secret "$name" \
    --from-literal=db.host=hyperfleet-postgresql \
    --from-literal=db.port=5432 \
    --from-literal=db.name=desire_store \
    --from-literal=db.user="$username" \
    --from-literal=db.password="$password"
}

create_desire_store_secret hyperfleet-desire-store-db desire_store_app desire_store_app
create_desire_store_secret hyperfleet-desire-store-migrate desire_store_migrate desire_store_migrate
echo "OK: PostgreSQL connection Secrets are ready"
