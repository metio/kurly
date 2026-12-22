# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# scripts/check-published.sh asks a live registry, so the gate never runs it;
# this proves its classification of oras's answers against a stubbed oras that
# prints the messages measured from ghcr.io with oras 1.5.0.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin" "$work/.build"

cat >"$work/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

cat >"$work/bin/oras" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
[ "${1:-}" = resolve ] || { echo "stub: unexpected subcommand $1" >&2; exit 2; }
case " $* " in *" --registry-config "*) ;; *) echo "stub: no --registry-config" >&2; exit 2 ;; esac
ref="${*: -1}"
name="${ref%:*}"
name="${name##*/}"
case "$name" in
  present) echo "sha256:$(printf 'a%.0s' $(seq 64))" ;;
  absent) echo "Error response from registry: denied: requested access to the resource is denied" >&2; exit 1 ;;
  notag) echo "Error response from registry: failed to resolve digest: ${ref}: not found" >&2; exit 1 ;;
  ratelimited) echo "Error response from registry: response status code 429: toomanyrequests: retry-after: 1s" >&2; exit 1 ;;
  offline) echo "Error: failed to resolve digest: Head \"https://example.invalid/v2/w/${name}/manifests/latest\": dial tcp 127.0.0.1:1: connect: connection refused" >&2; exit 1 ;;
  *) echo "stub: unknown $name" >&2; exit 2 ;;
esac
STUB
chmod +x "$work/bin/sleep" "$work/bin/oras"

export PATH="$work/bin:$PATH" STUB_LOG="$work/calls.log" KURLY_REGISTRY=example.invalid/w

fail() {
  echo "::error::check-published: $1" >&2
  printf '%s\n' "$out" >&2
  exit 1
}

run() {
  status=0
  out="$(cd "$work" && bash "$repo/scripts/check-published.sh" 2>&1)" || status=$?
}

echo '{"workloads":[{"id":"present"},{"id":"ratelimited"},{"id":"absent"},{"id":"notag"},{"id":"offline"}]}' >"$work/.build/catalog.json"
: >"$work/calls.log"
run

[ "$status" = 1 ] || fail "exit status $status, expected 1"
[ "$(printf '%s\n' "$out" | grep -A1 'NOT published' | sed -n 2p)" = "absent notag" ] \
  || fail "the not-published list is not exactly 'absent notag'"
[ "$(printf '%s\n' "$out" | grep -A1 'would not answer' | sed -n 2p)" = "offline ratelimited" ] \
  || fail "the unchecked list is not exactly 'offline ratelimited'"
! printf '%s\n' "$out" | grep -qw present || fail "a published workload was listed"
for case in absent:1 notag:1 ratelimited:3 offline:3; do
  n="$(grep -c "/${case%:*}:latest\$" "$work/calls.log" || true)"
  [ "$n" = "${case#*:}" ] || fail "${case%:*} asked $n times, expected ${case#*:}"
done
! grep -q '^repo' "$work/calls.log" || fail "oras repo was called"
printf '%s\n' "$out" | grep 'oras said:' | grep -q 429 || fail "no 'oras said:' line names the 429"

echo '{"workloads":[{"id":"present"}]}' >"$work/.build/catalog.json"
run
[ "$status" = 0 ] || fail "exit status $status with every workload published"
printf '%s\n' "$out" | grep -q 'every catalogued workload has a published artifact' \
  || fail "the all-published line is missing"

echo "ok: check-published tells a refusing registry from a missing artifact"
