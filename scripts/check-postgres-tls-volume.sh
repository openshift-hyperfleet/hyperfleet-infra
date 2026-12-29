#!/usr/bin/env bash
set -euo pipefail

# Read the rendered PostgreSQL Deployment on stdin and verify both that the pod
# volume named tls references the expected Secret (not an unrelated reference
# elsewhere) and that the postgresql container mounts that volume at
# /etc/postgresql/tls, the path its ssl_cert_file/ssl_key_file args require.
# The tls-reload sidecar mounts the same volume, so the mount check is scoped
# to the postgresql container and cannot pass on the sidecar's mount alone.
secret="${1:?expected TLS Secret name is required}"
awk -v secret="$secret" '
  /^      volumes:$/ { in_volumes = 1; in_containers = 0; next }
  /^      containers:$/ { in_containers = 1; next }
  in_volumes && /^      [^ ]/ { in_volumes = 0 }
  in_containers && /^      [^ ]/ { in_containers = 0 }
  in_volumes && /^        - name: / {
    in_tls = ($0 == "        - name: tls")
    in_secret = 0
    next
  }
  in_volumes && in_tls && /^          secret:$/ { in_secret = 1; next }
  in_volumes && in_tls && in_secret && /^            secretName: / {
    if ($2 == secret) found_volume = 1
  }
  in_containers && /^        - name: postgresql$/ { in_postgresql = 1; in_mounts = 0; next }
  in_containers && /^        - name: / { in_postgresql = 0; in_mounts = 0; next }
  in_containers && in_postgresql && /^          volumeMounts:$/ { in_mounts = 1; next }
  in_containers && in_postgresql && in_mounts && /^          [^ ]/ { in_mounts = 0 }
  in_containers && in_postgresql && in_mounts && /^            - name: / {
    in_tls_mount = ($0 == "            - name: tls")
    next
  }
  in_containers && in_postgresql && in_mounts && in_tls_mount && /^              mountPath: / {
    if ($2 == "/etc/postgresql/tls") found_mount = 1
  }
  END { exit !(found_volume && found_mount) }
'
