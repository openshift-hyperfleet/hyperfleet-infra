#!/usr/bin/env bash
set -euo pipefail

# Inspect the recipe without accessing a cluster or installing prerequisites.
recipe="$(env -u MAKEFLAGS -u MAKEOVERRIDES make -n switch-tenant-model \
  HELMFILE_ENV=kind OIDC_ISSUER_MODE=mock TENANT_MODEL=onprem CHART_REF=main)"
if ! grep -Eq '^helmfile .* -l component=api apply --include-needs$' <<<"$recipe"; then
  echo 'ERROR: switch-tenant-model must apply the API with its dependencies' >&2
  exit 1
fi
echo 'OK: tenant-model switch includes API dependencies'
