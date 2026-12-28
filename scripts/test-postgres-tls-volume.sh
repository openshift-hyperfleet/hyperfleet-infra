#!/usr/bin/env bash
set -euo pipefail

check=scripts/check-postgres-tls-volume.sh
expected=hyperfleet-postgresql-tls
fixture() {
  cat <<EOF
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
            - name: SECRET_NAME
              value: $expected
      volumes:
        - name: other
          secret:
            secretName: $expected
        - name: tls
          secret:
            secretName: $1
            defaultMode: 0640
        - name: init
          configMap:
            name: hyperfleet-postgresql-init
EOF
}

fixture "$expected" | bash "$check" "$expected"
if fixture wrong-tls | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted the wrong Secret' >&2
  exit 1
fi
if fixture "$expected" | sed 's/- name: tls$/- name: not-tls/' | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted a missing TLS volume' >&2
  exit 1
fi
if fixture "$expected" | sed 's/^          secret:$/          configMap:/' | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted a non-Secret volume' >&2
  exit 1
fi
echo 'OK: PostgreSQL TLS volume validation rejects incorrect and missing Secrets'
