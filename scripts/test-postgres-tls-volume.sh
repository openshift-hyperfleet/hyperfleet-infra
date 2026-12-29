#!/usr/bin/env bash
set -euo pipefail

check=scripts/check-postgres-tls-volume.sh
expected=hyperfleet-postgresql-tls
data_mount='            - name: data
              mountPath: /var/lib/postgresql/data'
tls_mount='            - name: tls
              mountPath: /etc/postgresql/tls
              readOnly: true'

# $1: secretName wired into the tls pod volume; $2: volumeMounts of the
# postgresql container. The tls-reload sidecar mirrors the rendered template
# and mounts tls too, so a checker that matches any container's mount cannot
# pass these cases on the sidecar alone.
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
          volumeMounts:
$2
        - name: tls-reload
          env:
            - name: SECRET_NAME
              value: $expected
          volumeMounts:
$tls_mount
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

postgresql_mounts="$data_mount
$tls_mount"

fixture "$expected" "$postgresql_mounts" | bash "$check" "$expected"
if fixture wrong-tls "$postgresql_mounts" | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted the wrong Secret' >&2
  exit 1
fi
if fixture "$expected" "$postgresql_mounts" | sed 's/^        - name: tls$/        - name: not-tls/' | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted a missing TLS volume' >&2
  exit 1
fi
if fixture "$expected" "$postgresql_mounts" | sed 's/^          secret:$/          configMap:/' | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted a non-Secret volume' >&2
  exit 1
fi
if fixture "$expected" "$data_mount" | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation passed without the postgresql TLS mount' >&2
  exit 1
fi
if fixture "$expected" "$data_mount
            - name: tls
              mountPath: /wrong/postgresql/tls" | bash "$check" "$expected"; then
  echo 'ERROR: PostgreSQL TLS volume validation accepted a wrong mount path' >&2
  exit 1
fi
echo 'OK: PostgreSQL TLS volume validation rejects incorrect Secrets and missing mounts'
