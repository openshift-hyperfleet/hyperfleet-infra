#!/usr/bin/env bash
set -euo pipefail

# Read the rendered PostgreSQL Deployment on stdin and verify that the pod
# volume named tls references the expected Secret and that the postgresql
# container mounts that volume at /etc/postgresql/tls, the path its
# ssl_cert_file/ssl_key_file args require. The tls-reload sidecar mounts the
# same volume, so the mount check is scoped to the postgresql container and
# cannot pass on the sidecar's mount alone.
secret="${1:?expected TLS Secret name is required}"
mount_path=/etc/postgresql/tls
deployment="$(cat)"

volume_secret=$(
  yq '.spec.template.spec.volumes[]? | select(.name == "tls") | .secret.secretName' <<<"$deployment"
)
mount=$(
  yq '.spec.template.spec.containers[]? | select(.name == "postgresql") | .volumeMounts[]? | select(.name == "tls") | .mountPath' <<<"$deployment"
)

if [[ "$volume_secret" != "$secret" ]]; then
  echo "ERROR: the tls volume references the Secret '$volume_secret', expected '$secret'" >&2
  exit 1
fi
if [[ "$mount" != "$mount_path" ]]; then
  echo "ERROR: the postgresql container mounts tls at '$mount', expected '$mount_path'" >&2
  exit 1
fi
