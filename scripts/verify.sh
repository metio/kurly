# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Run every gate the PR pipeline runs, in one shot, for a local pre-push check.
# check-catalog runs first and alone, because it writes the catalogue
# (.build/catalog.json and the catalog/*.gen.libsonnet files) that check-readme,
# check-coverage and check-assembler read; the other gates then run concurrently
# for the wall-clock of the slowest instead of the sum. CI runs them as separate
# jobs for granular failure attribution; check-gates keeps the two lists in step.
set -uo pipefail

# Vendor k8s-libsonnet and the canonical-path symlink ONCE up front, so the gates
# that need it can run in parallel without racing on vendor/ — each skips its own
# `jb install` when KURLY_VENDORED=1.
jb install
mkdir -p vendor/github.com/metio
ln -sfn ../../.. vendor/github.com/metio/kurly
export KURLY_VENDORED=1

# The gates run concurrently AND each fans out internally (xargs/kubeconform),
# so cap each gate's internal workers to a share of the cores — otherwise the
# heavy gates together spawn cores × gates workers and thrash. A quarter of the
# cores per gate keeps the total near the core count.
cores="$(nproc)"
export KURLY_JOBS="${KURLY_JOBS:-$(( cores / 4 > 0 ? cores / 4 : 1 ))}"

gates=(
  "check-fmt"
  "check-readme"
  "check-assembler"
  "check-tests"
  "check-examples"
  "check-readme-examples"
  "check-coverage"
  "check-security"
  "ci-reuse"
  "ci-yaml"
  "ci-actionlint"
  "ci-markdown"
  "ci-typos"
  "check-shell"
  "check-gates"
)

# Incremental mode: VERIFY_SINCE=<ref> restricts the per-workload gates to the
# workloads that changed against <ref>, so the common "add or edit one workload"
# check runs in seconds regardless of how many workloads the catalog holds. It
# activates ONLY when the change is confined to workloads/ (and docs): a change to
# the library, catalog, policy, examples, tests, gate scripts or toolchain can
# affect every workload, so that falls back to a full run. The catalog-coverage
# battery is driven by the feature catalog, not by individual workloads, so an
# incremental run drops it (a feature/kind change lands outside workloads/ and
# triggers a full run anyway).
if [ -n "${VERIFY_SINCE:-}" ]; then
  changed="$( { git diff --name-only "$VERIFY_SINCE" --; git ls-files --others --exclude-standard; } 2>/dev/null | sort -u)"
  shared="$(printf '%s\n' "$changed" | grep -vE '^(workloads/|docs/|.*\.md$)' | grep -v '^$' || true)"
  stages="$(printf '%s\n' "$changed" | grep -E '^workloads/[^/]+/[^/]+\.libsonnet$' | while read -r f; do [ -f "$f" ] && printf '%s\n' "$f"; done)"
  if [ -z "$shared" ] && [ -n "$stages" ]; then
    export KURLY_WORKLOADS="$stages"
    gates=("${gates[@]/check-coverage}")  # workloads do not drive the coverage battery
    echo "incremental verify: $(printf '%s\n' "$stages" | wc -l) changed workload(s) vs ${VERIFY_SINCE}"
  elif [ -n "$shared" ]; then
    echo "shared surface changed vs ${VERIFY_SINCE} — running full verify"
  fi
fi

# check-catalog before everything that reads what it writes: a gate run against a
# missing or stale catalogue fails in a way that points at the wrong gate.
catalog_log="$(mktemp)"
if ! check-catalog >"$catalog_log" 2>&1; then
  echo "::error::gate failed: check-catalog" >&2
  sed 's/^/  | /' "$catalog_log" >&2
  rm -f "$catalog_log"
  echo "the gates that read the catalogue were not run" >&2
  exit 1
fi
rm -f "$catalog_log"

# Each gate runs in the background with its output captured, so a failure can be
# reported with its own log rather than interleaved with the others'.
logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT
pids=()
for i in "${!gates[@]}"; do
  bash -c "${gates[$i]}" >"$logdir/$i.log" 2>&1 &
  pids+=("$!")
done

fail=0
for i in "${!pids[@]}"; do
  if ! wait "${pids[$i]}"; then
    fail=1
    echo "::error::gate failed: ${gates[$i]}" >&2
    sed 's/^/  | /' "$logdir/$i.log" >&2
  fi
done

if [ "$fail" != "0" ]; then
  echo "one or more gates failed (see above)" >&2
  exit 1
fi
echo "all gates passed"
