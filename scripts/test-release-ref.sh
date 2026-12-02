#!/usr/bin/env bash
# Verifies how the Makefile derives RELEASE_REF and how the chart refs consume
# it. Branch detection is driven through GIT_BRANCH, so no checkout is needed.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

failures=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

render_repos() {
  # Clear the variables the parent make exports, so each case starts from the
  # requested branch instead of inheriting the caller's resolved values.
  env -u RELEASE_REF -u GIT_BRANCH -u HELMFILE_ENV \
    -u API_CHART_REF -u SENTINEL_CHART_REF -u ADAPTER_CHART_REF -u APPLIER_CHART_REF \
    make -n install-repos HELMFILE_ENV=kind "$@" 2>&1
}

expect_chart_ref() {
  local description="$1" component="$2" expected="$3" output="$4"
  grep -Fq "@charts?ref=${expected}&sparse=0" <<<"$output" ||
    fail "${description}: hyperfleet-${component} chart did not use ref ${expected}"
}

expect_all_chart_refs() {
  local description="$1" expected="$2" output="$3"
  for component in api sentinel adapter; do
    expect_chart_ref "$description" "$component" "$expected" "$output"
  done
}

expect_no_warning() {
  local description="$1" output="$2"
  if grep -Fq "WARNING: RELEASE_REF is not set" <<<"$output"; then
    fail "${description}: unexpected branch-detection warning"
  fi
}

expect_warning() {
  local description="$1" output="$2"
  grep -Fq "WARNING: RELEASE_REF is not set" <<<"$output" ||
    fail "${description}: missing branch-detection warning"
}

# main and master deploy main without a warning.
for branch in main master; do
  output="$(render_repos GIT_BRANCH="$branch")"
  expect_all_chart_refs "branch ${branch}" main "$output"
  expect_no_warning "branch ${branch}" "$output"
done

# Release branches deploy the matching branch.
output="$(render_repos GIT_BRANCH=release-0.3)"
expect_all_chart_refs "branch release-0.3" release-0.3 "$output"
expect_no_warning "branch release-0.3" "$output"

# Feature branches, detached HEAD and a missing git branch fall back to main and warn.
for branch in HYPERFLEET-814-some-work HEAD ""; do
  output="$(render_repos GIT_BRANCH="$branch")"
  expect_all_chart_refs "branch '${branch:-<empty>}'" main "$output"
  expect_warning "branch '${branch:-<empty>}'" "$output"
done

# An explicit RELEASE_REF wins over branch detection.
output="$(render_repos GIT_BRANCH=main RELEASE_REF=release-9.9)"
expect_all_chart_refs "explicit RELEASE_REF" release-9.9 "$output"
expect_no_warning "explicit RELEASE_REF" "$output"

# A component *_CHART_REF still overrides the shared RELEASE_REF.
output="$(render_repos GIT_BRANCH=main RELEASE_REF=release-9.9 API_CHART_REF=release-0.1)"
expect_chart_ref "component override" api release-0.1 "$output"
expect_chart_ref "component override" sentinel release-9.9 "$output"

# Image tags do not follow RELEASE_REF: releases publish semver tags.
if grep -Eq '^(API|SENTINEL|ADAPTER|APPLIER)_IMAGE_TAG \?= .*RELEASE_REF' env.gcp env.kind; then
  fail "image tags must not be derived from RELEASE_REF"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures RELEASE_REF check(s) failed"
  exit 1
fi
echo "RELEASE_REF checks passed"
