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

# Run the child make from a clean slate: the parent make exports every variable
# it resolved, and command-line overrides also travel through MAKEFLAGS and
# MAKEOVERRIDES. Clear all of them so each probe starts from the case's own
# arguments.
probe_make() {
  env -u RELEASE_REF -u GIT_BRANCH -u HELMFILE_ENV \
    -u API_CHART_REF -u SENTINEL_CHART_REF -u ADAPTER_CHART_REF -u APPLIER_CHART_REF \
    -u MAKEFLAGS -u MAKEOVERRIDES \
    make "$@"
}

resolved_refs() {
  probe_make -s print-chart-refs "$@"
}

expect_ref() {
  local description="$1" variable="$2" expected="$3" output="$4"
  grep -Fxq "${variable}=${expected}" <<<"$output" ||
    fail "${description}: ${variable} did not resolve to ${expected}"
}

expect_all_refs() {
  local description="$1" expected="$2" output="$3"
  for variable in API_CHART_REF SENTINEL_CHART_REF ADAPTER_CHART_REF APPLIER_CHART_REF; do
    expect_ref "$description" "$variable" "$expected" "$output"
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

# The install-repos recipe must defer the ref expansion to the shell, so a
# branch name cannot become shell syntax.
recipe="$(probe_make -n install-repos HELMFILE_ENV=kind GIT_BRANCH=main 2>&1)"
for variable in API_CHART_REF SENTINEL_CHART_REF ADAPTER_CHART_REF; do
  grep -Fq "@charts?ref=\${${variable}}&sparse=0" <<<"$recipe" ||
    fail "install-repos does not defer ${variable} expansion to the shell"
done

# main and master deploy main without a warning.
for branch in main master; do
  refs="$(resolved_refs GIT_BRANCH="$branch" 2>/dev/null)"
  expect_all_refs "branch ${branch}" main "$refs"
  expect_no_warning "branch ${branch}" "$(resolved_refs GIT_BRANCH="$branch" 2>&1)"
done

# Release branches deploy the matching branch.
refs="$(resolved_refs GIT_BRANCH=release-0.3 2>/dev/null)"
expect_all_refs "branch release-0.3" release-0.3 "$refs"
expect_no_warning "branch release-0.3" "$(resolved_refs GIT_BRANCH=release-0.3 2>&1)"

# Feature branches, detached HEAD and a missing git branch fall back to main and warn.
for branch in HYPERFLEET-814-some-work HEAD ""; do
  refs="$(resolved_refs GIT_BRANCH="$branch" 2>/dev/null)"
  expect_all_refs "branch '${branch:-<empty>}'" main "$refs"
  expect_warning "branch '${branch:-<empty>}'" "$(resolved_refs GIT_BRANCH="$branch" 2>&1)"
done

# An explicit RELEASE_REF wins over branch detection.
refs="$(resolved_refs GIT_BRANCH=main RELEASE_REF=release-9.9 2>/dev/null)"
expect_all_refs "explicit RELEASE_REF" release-9.9 "$refs"
expect_no_warning "explicit RELEASE_REF" "$(resolved_refs GIT_BRANCH=main RELEASE_REF=release-9.9 2>&1)"

# A component *_CHART_REF still overrides the shared RELEASE_REF.
refs="$(resolved_refs GIT_BRANCH=main RELEASE_REF=release-9.9 API_CHART_REF=release-0.1 2>/dev/null)"
expect_ref "component override" API_CHART_REF release-0.1 "$refs"
expect_ref "component override" SENTINEL_CHART_REF release-9.9 "$refs"

# Image tags do not follow RELEASE_REF: releases publish semver tags.
if grep -Eq '^(API|SENTINEL|ADAPTER|APPLIER)_IMAGE_TAG \?= .*RELEASE_REF' env.gcp env.kind; then
  fail "image tags must not be derived from RELEASE_REF"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures RELEASE_REF check(s) failed"
  exit 1
fi
echo "RELEASE_REF checks passed"
