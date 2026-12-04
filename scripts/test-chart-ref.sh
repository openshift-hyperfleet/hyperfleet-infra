#!/usr/bin/env bash
# Verifies how the Makefile derives CHART_REF and how the chart refs consume
# it. Branch detection is driven through GIT_BRANCH, so no checkout is needed.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

work_dir="$(mktemp -d)"
cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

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
  env -u CHART_REF -u GIT_BRANCH -u HELMFILE_ENV \
    -u API_CHART_REF -u SENTINEL_CHART_REF -u ADAPTER_CHART_REF -u APPLIER_CHART_REF -u DESIRE_STORE_CHART_REF \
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
  for variable in API_CHART_REF SENTINEL_CHART_REF ADAPTER_CHART_REF APPLIER_CHART_REF DESIRE_STORE_CHART_REF; do
    expect_ref "$description" "$variable" "$expected" "$output"
  done
}

expect_no_warning() {
  local description="$1" output="$2"
  if grep -Fq "WARNING: CHART_REF is not set" <<<"$output"; then
    fail "${description}: unexpected branch-detection warning"
  fi
}

expect_warning() {
  local description="$1" output="$2"
  grep -Fq "WARNING: CHART_REF is not set" <<<"$output" ||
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

# Only release-X.Y branches deploy the matching branch.
refs="$(resolved_refs GIT_BRANCH=release-0.3 2>/dev/null)"
expect_all_refs "branch release-0.3" release-0.3 "$refs"
expect_no_warning "branch release-0.3" "$(resolved_refs GIT_BRANCH=release-0.3 2>&1)"

# Feature branches, detached HEAD, a missing git branch and release-like names
# that are not release-X.Y fall back to main and warn.
for branch in HYPERFLEET-814-some-work HEAD "" release-0.3.1 release-0.3-rc1 release-.0.3; do
  refs="$(resolved_refs GIT_BRANCH="$branch" 2>/dev/null)"
  expect_all_refs "branch '${branch:-<empty>}'" main "$refs"
  expect_warning "branch '${branch:-<empty>}'" "$(resolved_refs GIT_BRANCH="$branch" 2>&1)"
done

# Hostile branch names must fall back to main and never execute anything.
index=0
# shellcheck disable=SC2016 # the $() and backticks are literal branch-name payloads
for template in \
  'release-$(touch PAYLOAD)' \
  'release-`touch PAYLOAD`' \
  'release-0.3;touch' \
  'release-0.3|true' \
  'release-0.3&ref=main'; do
  index=$((index + 1))
  payload="${work_dir}/payload-${index}"
  branch="${template//PAYLOAD/$payload}"
  refs="$(resolved_refs GIT_BRANCH="$branch" 2>/dev/null)"
  expect_all_refs "hostile branch ${index}" main "$refs"
  expect_warning "hostile branch ${index}" "$(resolved_refs GIT_BRANCH="$branch" 2>&1)"
  if [ -e "$payload" ]; then
    fail "hostile branch ${index} executed a command"
  fi
done

# An explicit CHART_REF wins over branch detection.
refs="$(resolved_refs GIT_BRANCH=main CHART_REF=release-9.9 2>/dev/null)"
expect_all_refs "explicit CHART_REF" release-9.9 "$refs"
expect_no_warning "explicit CHART_REF" "$(resolved_refs GIT_BRANCH=main CHART_REF=release-9.9 2>&1)"

# A component *_CHART_REF still overrides the shared CHART_REF.
refs="$(resolved_refs GIT_BRANCH=main CHART_REF=release-9.9 API_CHART_REF=release-0.1 2>/dev/null)"
expect_ref "component override" API_CHART_REF release-0.1 "$refs"
expect_ref "component override" SENTINEL_CHART_REF release-9.9 "$refs"

# A ref that would change the helm-git URL is rejected before helm runs.
stub_dir="${work_dir}/stub"
mkdir -p "$stub_dir"
cat >"$stub_dir/helm" <<'STUB'
#!/usr/bin/env sh
printf '%s\n' "$*" >>"$HELM_CALLS"
STUB
chmod +x "$stub_dir/helm"
if PATH="${stub_dir}:${PATH}" HELM_CALLS="${work_dir}/helm-calls" \
  probe_make -o check-helmfile-env install-repos CHART_REF=release-9.9 \
  API_CHART_REF='main&ref=other' >/dev/null 2>"${work_dir}/reject.err"; then
  fail "install-repos accepted an API_CHART_REF with a query string"
fi
grep -Fq "API_CHART_REF must be a git ref" "${work_dir}/reject.err" ||
  fail "install-repos did not explain the rejected API_CHART_REF"
if [ -s "${work_dir}/helm-calls" ]; then
  fail "helm ran before the chart ref validation"
fi

# Image tags do not follow CHART_REF: releases publish semver tags.
if grep -Eq '^(API|SENTINEL|ADAPTER|APPLIER|DESIRE_STORE)_IMAGE_TAG \?= .*CHART_REF' env.gcp env.kind; then
  fail "image tags must not be derived from CHART_REF"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures CHART_REF check(s) failed"
  exit 1
fi
echo "CHART_REF checks passed"
