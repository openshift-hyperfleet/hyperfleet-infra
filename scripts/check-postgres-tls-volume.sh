#!/usr/bin/env bash
set -euo pipefail

# Read the rendered PostgreSQL Deployment on stdin and check the Secret source
# of its pod volume named tls (not an unrelated reference elsewhere).
secret="${1:?expected TLS Secret name is required}"
awk -v secret="$secret" '
  /^      volumes:$/ { in_volumes = 1; next }
  in_volumes && /^      [^ ]/ { in_volumes = 0 }
  in_volumes && /^        - name: / {
    in_tls = ($0 == "        - name: tls")
    in_secret = 0
    next
  }
  in_volumes && in_tls && /^          secret:$/ { in_secret = 1; next }
  in_volumes && in_tls && in_secret && /^            secretName: / {
    if ($2 == secret) found = 1
  }
  END { exit !found }
'
