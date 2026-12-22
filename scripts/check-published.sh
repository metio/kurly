# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Every workload the catalogue carries must have a published artifact.
#
# A release matrix runs with fail-fast disabled, so one workload's job can fail
# while the other 274 succeed and the run still reads as a release. Nothing then
# says so again: the catalogue keeps listing the workload, its entry looks like
# every other, and a consumer offering it discovers at deploy time that there is
# nothing to pull. volsync was in that state for a week — added in the same
# commit as k8up, which released; volsync's job did not, and the only thing that
# eventually noticed was a consumer resolving digests by hand.
#
# So the claim is checked against the registry rather than against the release
# run's own exit status: what matters is whether the artifact is THERE, not
# whether a job once reported pushing it.
#
# A registry that will NOT answer is not the same as an artifact that is not
# there, and conflating them turns a rate limit into a fleet-wide alarm. The
# registry's own answer to the one lookup decides, matched positively: ghcr
# answers `denied` for a repository that does not exist (never 404) and
# `failed to resolve digest: <ref>: not found` for a repository without
# `:latest`, and both are a missing release, final and not asked again.
# Anything else (a 429, a 5xx, a network error, a message nobody has seen yet)
# is a question the registry did not answer: it is retried, and a workload
# whose registry stays unanswering is reported separately as unchecked. The run
# still fails then, because an unchecked claim is not a verified one, but it
# fails saying which of the two happened and what oras said.
#
# The lookup is anonymous, through an empty registry config, so a local login
# or credential helper cannot change the answers. A limit follows from it: a
# package whose visibility is private also answers `denied` and is reported as
# not published, which is what an anonymous consumer meets anyway.
#
# Network-bound: run it on demand or on a schedule, never in the per-PR gate.
set -uo pipefail

registry="${KURLY_REGISTRY:-ghcr.io/metio/kurly/workloads}"

[ -f .build/catalog.json ] || {
  echo "::error::.build/catalog.json is not there — run gen-catalog first" >&2
  exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
regconf="${work}/config.json"
echo '{}' >"$regconf"

# Prints `missing` for the two answers that mean the artifact is not there and
# `unchecked` for everything else. The not-found rule anchors on the registry's
# own prefix because a network error also says `failed to resolve digest`.
classify() {
  if grep -qE '^Error response from registry: denied: ' "$1" \
    || grep -qE '^Error response from registry: failed to resolve digest: .*: not found$' "$1"; then
    echo missing
  else
    echo unchecked
  fi
}

missing=""
unchecked=""
reasons="${work}/reasons"
: >"$reasons"
checked=0

while IFS= read -r id; do
  [ -n "$id" ] || continue
  checked=$((checked + 1))

  # Three attempts with backoff for an unanswered question, because a
  # fleet-sized sweep meets a rate limit sooner or later. `oras resolve` prints
  # a digest on success; the manifest itself is never fetched, so this costs one
  # HEAD-shaped request per workload.
  digest=""
  verdict=""
  for delay in 0 5 20; do
    [ "$delay" = 0 ] || sleep "$delay"
    if digest="$(oras resolve --registry-config "$regconf" "${registry}/${id}:latest" 2>"${work}/stderr")" \
      && [ -n "$digest" ]; then
      verdict=""
      break
    fi
    digest=""
    verdict="$(classify "${work}/stderr")"
    [ "$verdict" = missing ] && break
  done

  if [ -n "$digest" ]; then
    continue
  elif [ "$verdict" = missing ]; then
    missing="${missing}${id} "
  else
    unchecked="${unchecked}${id} "
    cat "${work}/stderr" >>"$reasons"
  fi
done < <(jq -r '.workloads[].id' .build/catalog.json)

echo "checked ${checked} workloads against ${registry}"

status=0
[ -n "$missing" ] && {
  echo "::error::carried in the catalogue but NOT published — their release never landed:"
  printf '%s\n' "$missing" | tr ' ' '\n' | grep -v '^$' | sort | paste -sd' ' -
  echo "::error::force-release each with: Actions -> Release -> unit=<id>"
  status=1
}
[ -n "$unchecked" ] && {
  echo "::error::the registry would not answer for these — asked, not answered:"
  printf '%s\n' "$unchecked" | tr ' ' '\n' | grep -v '^$' | sort | paste -sd' ' -
  grep -v "^$" "$reasons" | sort -u | head -n 5 | while IFS= read -r line; do
    printf "  oras said: %s\n" "$line"
  done
  status=1
}
[ "$status" = 0 ] && echo "every catalogued workload has a published artifact"
exit "$status"
