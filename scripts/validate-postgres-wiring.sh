#!/usr/bin/env bash
set -euo pipefail

has_dag_dependency() {
  awk -v release="$NAMESPACE/$1" -v dependency="$NAMESPACE/$2" '
    $2 == release {
      for (i = 3; i <= NF; i++) {
        sub(/,$/, "", $i)
        if ($i == dependency) found = 1
      }
    }
    END { exit !found }
  '
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
scripts/prepare-helmfile-render-inputs.sh --generated-dir "$tmp/generated" \
  --rabbitmq-namespace hf-validate-kind
export GENERATED_RABBITMQ_DIR="$tmp/generated/rabbitmq" GENERATED_DIR="$tmp/generated/terraform"
export NAMESPACE=hf-validate-postgres RUN_ID=1828 OIDC_ISSUER_MODE=mock OIDC_ISSUER_URL=
state=(-f helmfile/helmfile.yaml.gotmpl)

helmfile "${state[@]}" -e e2e-kind repos >/dev/null
for environment in kind gcp e2e-kind e2e-gcp; do
  if [[ "$environment" == gcp ]]; then
    export OIDC_ISSUER_MODE=external OIDC_ISSUER_URL=https://issuer.invalid
  else
    export OIDC_ISSUER_MODE=mock OIDC_ISSUER_URL=
  fi
  export NAMESPACE="hf-validate-$environment" RUN_ID="hf-validate-$environment"

  helmfile "${state[@]}" -e "$environment" build > "$tmp/state"
  grep -q 'provision-postgres-secrets.sh' "$tmp/state"
  helmfile "${state[@]}" -e "$environment" show-dag > "$tmp/dag"
  has_dag_dependency hyperfleet-postgresql hyperfleet-gateway < "$tmp/dag" || {
    echo "ERROR: $environment PostgreSQL must depend on the gateway" >&2
    exit 1
  }
  has_dag_dependency hyperfleet-api hyperfleet-postgresql < "$tmp/dag" || {
    echo "ERROR: $environment API must depend on PostgreSQL" >&2
    exit 1
  }

  helmfile "${state[@]}" -e "$environment" -l name=hyperfleet-api template --skip-deps > "$tmp/api"
  grep -q 'secretName: hyperfleet-api-db' "$tmp/api"
  grep -q 'mode: verify-full' "$tmp/api"
  grep -q 'max_connections: 20' "$tmp/api"
  if grep -q 'name: hyperfleet-api-postgresql' "$tmp/api"; then
    echo "ERROR: $environment still renders API-embedded PostgreSQL" >&2
    exit 1
  fi

  helmfile "${state[@]}" -e "$environment" -l name=hyperfleet-desire-store template --skip-deps > "$tmp/store"
  awk '/^      initContainers:/{in_init=1; next} /^      containers:/{in_init=0} in_init' "$tmp/store" > "$tmp/migration"
  awk '/^      containers:/{in_runtime=1; next} /^      volumes:/{in_runtime=0} in_runtime' "$tmp/store" > "$tmp/runtime"
  grep -q 'name: migrate' "$tmp/migration"
  grep -q 'name: "hyperfleet-desire-store-migrate"' "$tmp/migration"
  grep -q 'name: "hyperfleet-desire-store-db"' "$tmp/runtime"
  if grep -q 'name: "hyperfleet-desire-store-migrate"' "$tmp/runtime" || \
    grep -q 'name: "hyperfleet-desire-store-db"' "$tmp/migration"; then
    echo "ERROR: $environment Desire Store runtime and migration credentials overlap" >&2
    exit 1
  fi
  grep -q 'HYPERFLEET_WRISTBAND_JWKS_CA_FILE: "/etc/hyperfleet/wristband-ca/ca.crt"' "$tmp/store"
  [[ "$(grep -c 'value: verify-full' "$tmp/store")" == 2 ]]
  grep -q 'HYPERFLEET_DB_MAX_CONCURRENCY: "5"' "$tmp/store"

  helmfile "${state[@]}" -e "$environment" -l name=hyperfleet-postgresql template --skip-deps > "$tmp/postgres"
  grep -q 'name: hyperfleet-postgresql-ingress' "$tmp/postgres"
  grep -q 'app.kubernetes.io/instance: hyperfleet-api' "$tmp/postgres"
  grep -q 'app.kubernetes.io/instance: hyperfleet-desire-store' "$tmp/postgres"
  grep -q 'CREATE DATABASE desire_store CONNECTION LIMIT 20' "$tmp/postgres"
  grep -q 'CREATE ROLE hyperfleet LOGIN' "$tmp/postgres"
  grep -q 'ALTER SCHEMA public OWNER TO hyperfleet' "$tmp/postgres"
  grep -q 'ssl=on' "$tmp/postgres"
  grep -q 'name: tls-reload' "$tmp/postgres"
  awk '/^        - name: postgresql$/{in_postgres=1} /^        - name: tls-reload$/{in_postgres=0} in_postgres' "$tmp/postgres" > "$tmp/postgres-container"
  grep -q 'tcpSocket:' "$tmp/postgres-container"
  if grep -q 'psql\|pg_isready' "$tmp/postgres-container"; then
    echo "ERROR: $environment runs a database probe inside the PostgreSQL container" >&2
    exit 1
  fi
  grep -q "has_schema_privilege('desire_store_app', 'desire_store', 'USAGE')" "$tmp/postgres"
  if grep -q '^kind: PersistentVolumeClaim$' "$tmp/postgres"; then
    echo "ERROR: $environment PostgreSQL must remain ephemeral by default" >&2
    exit 1
  fi
  echo "OK: $environment shared PostgreSQL, TLS and application wiring render"
done

helmfile "${state[@]}" -e kind \
  --state-values-set postgres.persistence.enabled=true \
  --state-values-set postgres.persistence.size=2Gi \
  --state-values-set postgres.persistence.storageClass=fixture-storage \
  -l name=hyperfleet-postgresql template --skip-deps > "$tmp/postgres-pvc"
grep -q '^kind: PersistentVolumeClaim$' "$tmp/postgres-pvc"
grep -q 'claimName: hyperfleet-postgresql' "$tmp/postgres-pvc"
grep -q 'storage: "2Gi"' "$tmp/postgres-pvc"
grep -q 'storageClassName: "fixture-storage"' "$tmp/postgres-pvc"
grep -q 'value: /var/lib/postgresql/data/pgdata' "$tmp/postgres-pvc"
echo 'OK: optional PostgreSQL PVC and PGDATA render'
