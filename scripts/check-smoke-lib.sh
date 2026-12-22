#!/usr/bin/env bash
# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Exercises hack/smoke/lib.sh's delivery path against stubbed tools, without a
# cluster. Every caller runs kurly::deep as `kurly::deep "$id" || …`, and bash
# switches errexit off for the whole call tree of a command on the left of `||`.
# A failed step therefore stops nothing unless the step is checked explicitly, and
# a walk that failed to build an image went on to deliver whatever the registry
# already held under that tag. These cases call the helpers exactly that way.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "::error::check-smoke-lib: $*"; failures=$((failures + 1)); }

# Runs one case in a fresh bash: sources lib.sh from a scratch tree holding a
# minimal catalogue, then runs the case body, which stubs what it needs.
#   run_case <name> <body>   (name is the scratch directory)
run_case() {
  local body="$2" dir="${work}/$1"
  mkdir -p "${dir}/.build" "${dir}/hack/smoke"
  cat >"${dir}/.build/catalog.json" <<'EOF'
{ "workloads": [ { "id": "demo", "stages": [ { "id": "server" } ] } ] }
EOF
  echo '{}' >"${dir}/hack/smoke/extra.json"
  : >"${dir}/calls.log"
  (cd "$dir" && bash -c "source '${root}/hack/smoke/lib.sh'; sleep() { :; }; ${body}") >"${dir}/out.log" 2>&1 </dev/null || true
}

stubs='
log() { echo "$*" >>calls.log; }
kurly::render() { echo "{\"items\":[{\"kind\":\"Deployment\",\"apiVersion\":\"apps/v1\",\"metadata\":{\"name\":\"demo\"}}]}"; }
kurly::composes_features() { echo no; }
kurly::namespace() { :; }
kurly::grant_tenant_publish_rbac() { :; }
kurly::provision_deps() { :; }
kurly::prereq() { :; }
kubectl() { log "kubectl $*"; if [ ! -t 0 ]; then cat >>calls.log; fi; return 0; }
kurly::emit_oci_library() { log "emit_oci_library $*"; }
kurly::wait_ocirepository() { log "wait_ocirepository $*"; }
kurly::wait_ready() { log "wait_ready $*"; }
'

# A failed image publish ends the delivery before anything is pointed at the
# registry: a stale image under the same tag must never be delivered.
run_case publish "${stubs}"'
kurly::publish_images() { log "publish_images $*"; return 1; }
if kurly::deep demo; then echo "RC=0"; else echo "RC=$?"; fi'
if grep -q '^RC=0$' "${work}/publish/out.log"; then fail "kurly::deep returned 0 although publish_images failed"; fi
if grep -qE 'kind: OCIRepository|emit_oci_library|wait_ocirepository' "${work}/publish/calls.log"; then
  fail "kurly::deep went on to the OCIRepository after publish_images failed"
fi
if grep -q 'delivered end-to-end' "${work}/publish/out.log"; then fail "kurly::deep reported a delivery after publish_images failed"; fi

# A failed build is a failed publish, even when a push of the same tag succeeds.
run_case build '
KURLY_REGISTRY_PUSH=registry.invalid KURLY_IMAGE_TAG=e2e
docker() { case "$*" in build*) return 1 ;; *--help*) echo --tls-verify ;; esac; return 0; }
if kurly::publish_images demo || false; then echo "RC=0"; else echo "RC=1"; fi'
grep -q '^RC=1$' "${work}/build/out.log" || fail "kurly::publish_images returned 0 although docker build failed"

# A provisioner returns the status of its last command only; a database that never
# rolled out must fail it even though the Secret applied afterwards succeeds.
run_case postgres '
kubectl() { case "$*" in *"rollout status"*) return 1 ;; *) if [ ! -t 0 ]; then cat >/dev/null; fi; return 0 ;; esac; }
if kurly::postgres ns demo-db-rw demo demo || false; then echo "RC=0"; else echo "RC=1"; fi'
grep -q '^RC=1$' "${work}/postgres/out.log" || fail "kurly::postgres returned 0 although its rollout failed"

# A prerequisite script runs under errexit even when its caller is on the left of `||`.
run_case prereq '
mkdir -p hack/smoke/prereq
printf "false\necho reached >>calls.log\n" >hack/smoke/prereq/demo.sh
if kurly::prereq demo ns || false; then echo "RC=0"; else echo "RC=1"; fi'
grep -q '^RC=1$' "${work}/prereq/out.log" || fail "kurly::prereq returned 0 although its script failed"
if grep -q reached "${work}/prereq/calls.log"; then fail "kurly::prereq ran past a failed step"; fi

if [ "$failures" -gt 0 ]; then
  for d in "$work"/*/; do echo "--- $(basename "$d")"; cat "${d}out.log"; done
  exit 1
fi
echo "ok: the smoke delivery path stops at its first failed step"
