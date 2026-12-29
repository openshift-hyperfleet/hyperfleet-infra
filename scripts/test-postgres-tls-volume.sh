#!/usr/bin/env bash
set -euo pipefail

check=scripts/check-postgres-tls-volume.sh
expected=hyperfleet-postgresql-tls

# One rendered PostgreSQL Deployment: the tls pod volume references the issued
# Secret, and both the postgresql container and the tls-reload sidecar mount
# it. Every mutation below must be rejected; the sidecar's identical mount in
# particular must not satisfy the postgresql mount check.
fixture() {
  cat <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: hyperfleet-postgresql
spec:
  template:
    spec:
      containers:
        - name: postgresql
          env:
            - name: POSTGRES_DB
              value: hyperfleet
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql/data
            - name: tls
              mountPath: /etc/postgresql/tls
              readOnly: true
        - name: tls-reload
          volumeMounts:
            - name: tls
              mountPath: /etc/postgresql/tls
              readOnly: true
      volumes:
        - name: other
          secret:
            secretName: hyperfleet-postgresql-tls
        - name: tls
          secret:
            secretName: hyperfleet-postgresql-tls
            defaultMode: 0640
EOF
}

# Mutate the fixture structurally with the yq expression and require the
# checker to reject the result (its expected-vs-got error goes to stderr).
reject() {
  local description=$1 expression=$2
  if fixture | yq "$expression" | bash "$check" "$expected" 2>/dev/null; then
    echo "ERROR: PostgreSQL TLS volume validation accepted $description" >&2
    exit 1
  fi
}

fixture | bash "$check" "$expected"
reject 'the wrong Secret' \
  '(.spec.template.spec.volumes[] | select(.name == "tls") | .secret.secretName) = "wrong-tls"'
reject 'a missing tls volume' \
  'del(.spec.template.spec.volumes[] | select(.name == "tls"))'
reject 'a non-Secret tls volume' \
  '(.spec.template.spec.volumes[] | select(.name == "tls") | .secret) = null'
reject 'a missing postgresql TLS mount' \
  'del(.spec.template.spec.containers[] | select(.name == "postgresql") | .volumeMounts[] | select(.name == "tls"))'
reject 'a postgresql TLS mount at the wrong path' \
  '(.spec.template.spec.containers[] | select(.name == "postgresql") | .volumeMounts[] | select(.name == "tls") | .mountPath) = "/wrong/postgresql/tls"'
echo 'OK: PostgreSQL TLS volume validation rejects incorrect Secrets and missing mounts'
