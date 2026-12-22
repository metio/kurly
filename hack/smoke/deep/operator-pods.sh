# shellcheck shell=bash
# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The pods an operator runs for a custom resource, collected once the operator
# has finished creating them. Sourced by cr-pss.sh and cr-bsi.sh.
#
# An operator creates pods one after another: CNPG starts an initdb Job pod,
# then instance 1, and instance n+1 only after instance n is ready. Judging
# whatever exists at the first poll records one pod of three, so this waits for
# the set to settle and judges every pod seen on the way.
#
#   kurly::operator_pods <namespace> <snapshot-file>
#
# The snapshot is a JSON array of pod objects, one per pod name, each the latest
# copy seen. A pod that vanished keeps its last copy: admission judged it when
# the operator created it, so a completed Job pod belongs in the verdict.
#
# The set is settled once the name/phase/readiness of the current pods has not
# changed for POD_QUIET seconds and none is Pending. Readiness is never
# required, so a crash-looping pod still settles and stays measurable; a flip of
# it only restarts the window, because the operator acts on it. Pending holds the
# window open because an image pull changes nothing visible for minutes, and
# that is exactly when the next pod has not been created yet.
#
# POD_WAIT bounds the wait for the first pod, POD_SETTLE the time from the first
# pod to the settled set; a failed `get` is no observation and only spends
# budget. Time is counted in polls of POD_POLL seconds.
#
# Returns 0 when settled, 1 when no pod appeared, 2 when the set never settled.
kurly::operator_pods() {
  local ns="$1" snap="$2"
  local poll=${POD_POLL:-5} wait=${POD_WAIT:-300} quiet=${POD_QUIET:-60} settle=${POD_SETTLE:-600}
  local elapsed=0 first=-1 changed=0 last="" sig current="$snap.current"
  echo '[]' >"$snap"
  while :; do
    if kubectl -n "$ns" get pods -o json >"$current" 2>/dev/null && jq -e '.items | type == "array"' "$current" >/dev/null 2>&1; then
      if [ "$first" -ge 0 ] || [ "$(jq '.items | length' "$current")" -gt 0 ]; then
        if [ "$first" -lt 0 ]; then
          first=$elapsed
          changed=$elapsed
          last=""
        fi
        jq --slurpfile cur "$current" \
          '(map({key: .metadata.name, value: .}) + ($cur[0].items | map({key: .metadata.name, value: .}))) | from_entries | [.[]]' \
          "$snap" >"$snap.new" && mv "$snap.new" "$snap"
        sig="$(jq -r '[.items[] | "\(.metadata.name) \(.status.phase) \([.status.conditions[]? | select(.type == "Ready") | .status][0] // "Unknown")"] | sort | join(",")' "$current")"
        if [ "$sig" != "$last" ] || jq -e 'any(.items[]; .status.phase == "Pending")' "$current" >/dev/null; then
          last="$sig"
          changed=$elapsed
        elif [ $((elapsed - changed)) -ge "$quiet" ]; then
          rm -f "$current"
          return 0
        fi
      fi
    fi
    if [ "$first" -lt 0 ] && [ "$elapsed" -ge "$wait" ]; then
      rm -f "$current"
      return 1
    fi
    if [ "$first" -ge 0 ] && [ $((elapsed - first)) -ge "$settle" ]; then
      rm -f "$current"
      return 2
    fi
    sleep "$poll"
    elapsed=$((elapsed + poll))
  done
}
