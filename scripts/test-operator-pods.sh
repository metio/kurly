#!/usr/bin/env bash
# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# cr-pss.sh and cr-bsi.sh judge the pods an operator runs, and an operator
# creates them one after another: CNPG makes instance n+1 only once instance n
# is ready, after an initdb Job pod it may delete again. A measurement that
# judges whatever exists at the first poll records one pod of three and
# publishes that as the stage's verdict. Both scripts are driven here against a
# stub kubectl whose answer depends on how many times a stub sleep has been
# called, so time passes in polls and the whole run takes seconds.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

stub="$(mktemp -d)"
trap 'rm -rf "$stub"' EXIT

cat >"$stub/sleep" <<'EOF'
#!/usr/bin/env bash
c="$(cat "$STUB_DIR/count" 2>/dev/null || echo 0)"
echo $((c + 1)) >"$STUB_DIR/count"
EOF

cat >"$stub/kubectl" <<'EOF'
#!/usr/bin/env bash
c="$(cat "$STUB_DIR/count" 2>/dev/null || echo 0)"
args=" $* "
pod() { # <name> <phase> <ready>
  printf '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"%s"},"spec":{"containers":[{"name":"c","image":"docker.io/library/busybox:1"}]},"status":{"phase":"%s","conditions":[{"type":"Ready","status":"%s"}]}}' "$1" "$2" "$3"
}
pods() {
  case "$STUB_SCENARIO" in
    grow) if [ "$c" -lt 2 ]; then pod c-1 Running True; else pod c-1 Running True; echo; pod c-2 Running True; echo; pod c-3 Running True; fi ;;
    vanish)
      if [ "$c" -lt 2 ]; then pod c-1-initdb Running True
      elif [ "$c" -eq 2 ]; then pod c-1-initdb Succeeded False
      else pod c-1 Running True; echo; pod c-2 Running True; echo; pod c-3 Running True; fi ;;
    pending) if [ "$c" -lt 20 ]; then pod c-1 Pending False; else pod c-1 Running True; echo; pod c-2 Running True; fi ;;
    unsettled) pod "p-${c}" Running True ;;
    none) ;;
  esac
}
case "$args" in
  *" get namespace "*) exit 1 ;;
  *" --dry-run=server "*) echo "Warning: Validation failed for ValidatingAdmissionPolicy 'require-probes' with binding 'require-probes': probes missing" >&2; exit 0 ;;
  *" get pods "*"-o name "*) pods | jq -r 'select(.metadata) | "pod/\(.metadata.name)"' ;;
  *" get pods "*"-o json "*) pods | jq -s '{items: .}' ;;
  *" get pod/"*) name="${args#* get pod/}"; name="${name%% *}"; pods | jq "select(.metadata.name == \"${name}\")" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$stub/sleep" "$stub/kubectl"

fail=0
check() { # <description> <jq predicate> <result file>
  if jq -e "$2" "$3" >/dev/null 2>&1; then
    echo "ok: $1"
  else
    echo "::error::$1 — got $(cat "$3" 2>/dev/null || echo 'no result')" >&2
    fail=1
  fi
}

stage=cnpg-cluster/cluster
for scenario in grow vanish pending unsettled none; do
  for script in cr-pss cr-bsi; do
    out="$stub/out-${scenario}-${script}"
    echo 0 >"$stub/count"
    PATH="$stub:$PATH" STUB_DIR="$stub" STUB_SCENARIO="$scenario" WRITE_LEDGER=0 \
      POD_WAIT=30 POD_SETTLE=120 \
      bash "hack/smoke/deep/${script}.sh" "$out" "$stage" >/dev/null 2>&1
    res="$out/cnpg-cluster__cluster.json"
    case "$scenario" in
      grow) check "${script} ${scenario}: every pod of the grown set is judged" '.pods == 3' "$res" ;;
      vanish)
        check "${script} ${scenario}: a pod gone before the set settled is still judged" \
          '.pods == 4 and (.names | index("c-1-initdb") != null)' "$res" ;;
      pending) check "${script} ${scenario}: a Pending pod holds the set open" '.pods == 2' "$res" ;;
      unsettled) check "${script} ${scenario}: a set that never settles is no verdict" \
        '.verdict == "unsettled" and (has("level") | not)' "$res" ;;
      none) check "${script} ${scenario}: no pod is still no-pods" '.verdict == "no-pods"' "$res" ;;
    esac
    if [ "$scenario" = grow ] && [ "$script" = cr-bsi ]; then
      check "cr-bsi grow: the policy a warning names is recorded" '.violates == ["require-probes"]' "$res"
    fi
  done
done
[ "$fail" = 0 ] || exit 1
echo "cr-pss and cr-bsi judge the operator's settled pod set"
