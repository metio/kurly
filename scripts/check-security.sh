# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The Kubernetes static-analysis gate, weighted toward custom policy. Renders
# every example and workload, splits each into per-manifest files, then:
#   - conftest runs kurly's own invariants (policy/*.rego) over every manifest —
#     the primary gate, precise and free of ignore-list upkeep;
#   - pluto flags any removed or deprecated API version;
#   - kubesec scores the hardened workload controllers for security risk.
# kurly bakes in the hardened defaults these check, so its output passes and the
# gate guards that. The security-RELAXATION examples (legacy runs a baseline
# image, cron writes a scratch filesystem) exist to demonstrate the escape
# hatches, so they are exempt from the security SCORE — but still policy-checked.

# k8s-libsonnet floats at upstream HEAD; vendor it fresh so the gate checks what
# clusters actually run, and symlink the repo into the vendor tree so workloads
# resolve kurly's canonical import path the way JaaS does in-cluster.
[ "${KURLY_VENDORED:-}" = "1" ] || jb install
mkdir -p vendor/github.com/metio
ln -sfn ../../.. vendor/github.com/metio/kurly

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
mandir="$workdir/manifests"
mkdir -p "$mandir"

# Render every example and workload in ONE jsonnet process: a single invocation
# imports k8s-libsonnet once and shares it across every render, instead of paying
# the parse per source — the render cost stops scaling with the workload count.
# An example is a `kind: List`; a workload stage is a composable app rendered with
# defaults and wrapped in kurly.list like a consumer's JsonnetSnippet does.
exprof() {
  case "$1" in
    workloads/*/*.libsonnet) printf "(import 'github.com/metio/kurly/main.libsonnet').list((import '%s')())" "$1" ;;
    *) printf "(import '%s')" "$1" ;;
  esac
}
# Every example and workload by default; just the changed workloads (plus the
# examples) when KURLY_WORKLOADS narrows an incremental run.
if [ -n "${KURLY_WORKLOADS:-}" ]; then
  mapfile -t changed <<<"$KURLY_WORKLOADS"
  sources=(examples/*.jsonnet "${changed[@]}")
else
  sources=(examples/*.jsonnet workloads/*/*.libsonnet)
fi
program="{"
for src in "${sources[@]}"; do
  key="${src//\//-}"; key="${key%.*}"
  program+=$(printf '"%s": %s,' "$key" "$(exprof "$src")")
done
program+="}"
all="$workdir/all.json"
if ! jsonnet -J vendor -e "$program" >"$all" 2>"$workdir/err"; then
  cat "$workdir/err" >&2
  for src in "${sources[@]}"; do
    jsonnet -J vendor -e "$(exprof "$src")" >/dev/null 2>&1 || { echo "::error::$src failed to render"; exit 1; }
  done
  echo "::error::batched render failed (see above)"; exit 1
fi

# Split every manifest into its own file for conftest and pluto — one jq+split
# pass over the whole blob, not one jq per source.
jq -c '.[] | .items[]' "$all" \
  | split --lines=1 --additional-suffix=.json - "$mandir/manifest-"
echo "rendered $(find "$mandir" -name '*.json' | wc -l) manifests"

echo "== conftest (kurly Rego invariants) =="
conftest test --policy policy "$mandir"/*.json

# The cross-manifest invariants read every rendered object at once (--combine),
# under their own namespace so the per-object rules above are unaffected. A
# ServiceMonitor pointed at a port no selected Service exposes is caught here and
# nowhere else — the workload's own config cannot see a port a consumer adds to
# the Service by hand.
echo "== conftest (cross-manifest invariants) =="
conftest test --combine --namespace combined --policy policy "$mandir"/*.json

# Prove that pass actually bites: a ServiceMonitor scraping a port no Service
# exposes must FAIL it. jsonnet has no try/catch and this is a render-time
# cluster fault, not a jsonnet assert, so the only way to observe the guard is to
# feed it a broken pair and require a non-zero exit.
echo "== the cross-manifest ServiceMonitor guard fires on a bad port =="
badpair="$(mktemp -d)"
trap 'rm -rf "$workdir" "$badpair"' EXIT
jsonnet -J vendor -e \
  "local k = import 'github.com/metio/kurly/main.libsonnet';
   k.list(k.http('probe', 'img:1') + k.serviceMonitor(port='nonexistent'))" \
  | jq -c '.items[]' | split --lines=1 --additional-suffix=.json - "$badpair/probe-"
if conftest test --combine --namespace combined --policy policy "$badpair"/*.json >/dev/null 2>&1; then
  echo "::error::cross-manifest guard passed a ServiceMonitor scraping a port no Service exposes" >&2
  exit 1
fi
echo "the guard fires on a ServiceMonitor whose port no Service exposes"

# Prove the no-Secret invariant bites too: a rendered Secret of any shape must
# FAIL the per-object policy. No workload authors one, so the only way to observe
# the guard is to feed it a Secret and require a non-zero exit.
echo "== the no-Secret guard fires on a rendered Secret =="
badsecret="$(mktemp -d)"
trap 'rm -rf "$workdir" "$badpair" "$badsecret"' EXIT
printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"leaked"},"stringData":{"token":"hunter2"}}' \
  > "$badsecret/secret.json"
if conftest test --policy policy "$badsecret"/secret.json >/dev/null 2>&1; then
  echo "::error::no-Secret guard passed a rendered Secret" >&2
  exit 1
fi
echo "the guard fires on a rendered Secret"

# Prove the image and memory-limit rules reach every container a pod pulls: an
# init container on :latest, an init container without a memory limit, and an
# image whose only colon belongs to a registry port must each FAIL the policy.
echo "== the image and memory-limit guards fire on init containers and port-only references =="
badimage="$(mktemp -d)"
trap 'rm -rf "$workdir" "$badpair" "$badsecret" "$badimage"' EXIT
deploy() {
  printf '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"probe","labels":{"app.kubernetes.io/managed-by":"kurly"}},"spec":{"selector":{"matchLabels":{"name":"probe"}},"template":{"spec":{"initContainers":[%s],"containers":[%s]}}}}' "$1" "$2"
}
ok='{"name":"app","image":"docker.io/library/busybox:1.37","resources":{"limits":{"memory":"64Mi"}}}'
deploy '{"name":"init","image":"docker.io/library/busybox:latest","resources":{"limits":{"memory":"64Mi"}}}' "$ok" > "$badimage/init-latest.json"
deploy '{"name":"init","image":"docker.io/library/busybox:1.37"}' "$ok" > "$badimage/init-no-limit.json"
deploy "$ok" '{"name":"app","image":"registry.local:5000/app","resources":{"limits":{"memory":"64Mi"}}}' > "$badimage/port-untagged.json"
deploy "$ok" '{"name":"app","image":"registry.local:5000/app:1.0@sha256:0000000000000000000000000000000000000000000000000000000000000000","resources":{"limits":{"memory":"64Mi"}}}' > "$badimage/port-tagged.json"
for bad in init-latest init-no-limit port-untagged; do
  if conftest test --policy policy "$badimage/$bad.json" >/dev/null 2>&1; then
    echo "::error::image/memory-limit guard passed the $bad fixture" >&2
    exit 1
  fi
done
conftest test --policy policy "$badimage/port-tagged.json" >/dev/null \
  || { echo "::error::a tagged image on a registry with a port was refused" >&2; exit 1; }
echo "the guards fire on init containers and on a port-only image reference"

echo "== pluto (removed / deprecated APIs) =="
pluto detect-files --directory "$mandir" --target-versions k8s=v1.31.0

# kubesec scores the hardened controllers; a drop below the floor is a security
# regression (a missing readOnlyRootFilesystem / dropped-capabilities / seccomp).
# kubesec has no batch mode and a single scan costs ~0.4s, so scanning every
# controller is the gate's tallest pole AND the one part that grows with the
# workload count.
#
# But a kubesec score depends ONLY on the security posture — the pod- and
# container-level securityContext, resources, hostPath/host-namespace use, and the
# ServiceAccount-token settings — never on the image, name, ports or env. So many
# controllers share a byte-identical posture and therefore an identical score.
# Fingerprint each controller by exactly those fields, and scan ONE representative
# per DISTINCT posture: the floor is still proven for every posture the library
# emits, but the scan count is bounded by the (small, finite) number of security
# relaxations rather than by the number of workloads. The full per-controller scan
# stays available via KUBESEC_ALL=1 for a belt-and-suspenders sweep.
echo "== kubesec (security score, one scan per distinct posture) =="
export THRESHOLD=6

# The kubesec-relevant fields of a controller, as a canonical fingerprint. A pod
# lives directly under .spec; a CronJob nests it under jobTemplate; the rest under
# .spec.template.
fingerprint='
  def podspec:
    if .kind == "CronJob" then .spec.jobTemplate.spec.template.spec
    elif .kind == "Pod" then .spec
    else .spec.template.spec end;
  podspec | {
    psc: .securityContext,
    hostNetwork: .hostNetwork, hostPID: .hostPID, hostIPC: .hostIPC, hostUsers: .hostUsers,
    sa: (.serviceAccountName != null), automount: .automountServiceAccountToken,
    hostpath: ([.volumes[]? | select(has("hostPath"))] | length),
    containers: [.containers[] | { sc: .securityContext, res: .resources }],
    init: [.initContainers[]? | { sc: .securityContext, res: .resources }]
  }'

# Emit one line per scannable controller: <source-key> <TAB> <fingerprint b64> <TAB>
# <manifest b64>. base64 keeps the JSON safe across the line delimiter. The source
# key drives the escape-hatch exemptions below.
jq -rc "
  to_entries[] | .key as \$k
  | (.value.items[]? | select(.kind == \"Deployment\" or .kind == \"DaemonSet\" or .kind == \"CronJob\" or .kind == \"Pod\"))
  | [\$k, (($fingerprint) | @base64), (@base64)] | @tsv
" "$all" > "$workdir/controllers.tsv"

# Group by posture, honouring the exemptions (the escape-hatch demos and the node
# infrastructure that cannot reach the floor with hostPath or privileged present).
# For each distinct posture keep one representative manifest and count its members.
#
# The exemption is per CONTROLLER, not per workload, and that distinction is the
# whole point: of the node agents in this catalogue only coroot's genuinely needs
# to be privileged, and it scores -31. falco and cadvisor touch the node too and
# clear the floor comfortably — falco because the modern eBPF driver needs four
# capabilities rather than a privileged container, cadvisor because its hostPaths
# are read-only. So they are NOT listed here, and if either ever starts asking for
# more this gate says so.
declare -A rep_b64 members
while IFS="$(printf '\t')" read -r key fp mb64; do
  case "$key" in
    examples-legacy | examples-cron) continue ;;
    workloads-spegel-*) continue ;;
    workloads-coroot-node-agent) continue ;;
  esac
  if [ "${KUBESEC_ALL:-}" = "1" ]; then fp="$key-$fp"; fi  # full sweep: never merge
  members["$fp"]="${members["$fp"]:-0}"
  members["$fp"]=$(( members["$fp"] + 1 ))
  if [ -z "${rep_b64["$fp"]:-}" ]; then rep_b64["$fp"]="$key"$'\t'"$mb64"; fi
done < "$workdir/controllers.tsv"

echo "scanning $(printf '%s\n' "${!rep_b64[@]}" | wc -l) distinct posture(s) across $(wc -l < "$workdir/controllers.tsv") controller(s)"

scan_one() { # <key> <manifest-b64> <member-count>
  # Relies on no shell option: the real scan calls it from an xargs `bash -c`
  # child without -e or pipefail, so every failure is checked explicitly. The
  # exit status alone cannot tell a low score from an error (both exit 2), and
  # valid:false carries a score of 0 that is a parse failure, not a measurement,
  # so only a single valid answer yields a score.
  local key="$1" mb64="$2" n="$3" f errf out rc=0 score
  f="$(mktemp)"; errf="$(mktemp)"; printf '%s' "$mb64" | base64 -d > "$f"
  out="$(kubesec scan "$f" 2>"$errf")" || rc=$?
  score="$(printf '%s' "$out" | jq -r 'if type == "array" and length == 1 and .[0].valid == true then .[0].score else empty end' 2>/dev/null || true)"
  if ! [[ "$score" =~ ^-?[0-9]+$ ]]; then
    echo "  FAIL ${key}: kubesec returned no score (exit ${rc}): $(printf '%s %s' "$out" "$(cat "$errf")" | head -c 200)" >&2
    rm -f "$f" "$errf"
    return 1
  fi
  rm -f "$f" "$errf"
  if [ "$score" -lt "$THRESHOLD" ]; then
    echo "  FAIL ${key} scored ${score} (< ${THRESHOLD}) — posture shared by ${n} controller(s)" >&2
    return 1
  fi
  echo "  ok   ${key} scored ${score} (posture shared by ${n} controller(s))"
}
export -f scan_one
export THRESHOLD

# Prove the floor fails closed: kubesec answering without a valid score (an
# empty array, a parse error, nothing at all) must FAIL, a negative score must be
# read as a score, and a passing one must pass. Each case runs scan_one through
# `bash -c`, the same shell options the xargs child below gives it.
echo "== the kubesec floor fails without a score =="
stubdir="$(mktemp -d)"
trap 'rm -rf "$workdir" "$badpair" "$badsecret" "$badimage" "$stubdir"' EXIT
cat > "$stubdir/kubesec" <<'STUB'
#!/usr/bin/env bash
printf '%s' "${KUBESEC_STUB_OUT:-}"
exit "${KUBESEC_STUB_RC:-0}"
STUB
chmod +x "$stubdir/kubesec"
probe_b64="$(printf '{}' | base64 | tr -d '\n')"
stub_scan() { # <stdout> <exit> — prints scan_one's stderr, returns its status
  # Deliberate order: stderr goes to the captured stdout, stdout is discarded.
  # shellcheck disable=SC2069
  PATH="$stubdir:$PATH" KUBESEC_STUB_OUT="$1" KUBESEC_STUB_RC="$2" \
    bash -c 'scan_one "$@"' _ probe "$probe_b64" 1 2>&1 >/dev/null
}
for c in '[]|0' 'Invalid input|1' '|1' '[{"valid":false,"score":0}]|2'; do
  if stub_scan "${c%|*}" "${c##*|}" >/dev/null; then
    echo "::error::kubesec floor: output '${c%|*}' (exit ${c##*|}) passed without a score" >&2
    exit 1
  fi
done
if err="$(stub_scan '[{"valid":true,"score":-31}]' 2)" || [[ "$err" != *"scored -31"* ]]; then
  echo "::error::kubesec floor: a score of -31 was not judged as a score: ${err}" >&2
  exit 1
fi
if ! err="$(stub_scan '[{"valid":true,"score":7}]' 0)"; then
  echo "::error::kubesec floor: a score of 7 failed: ${err}" >&2
  exit 1
fi

# Scan the representatives in parallel across cores. Each line is
# <key><TAB><manifest-b64><TAB><count>; the child splits it and scans.
fail=0
# shellcheck disable=SC2016
if ! for fp in "${!rep_b64[@]}"; do
  key="${rep_b64["$fp"]%%$'\t'*}"
  mb64="${rep_b64["$fp"]#*$'\t'}"
  printf '%s\t%s\t%s\n' "$key" "$mb64" "${members["$fp"]}"
done | xargs -P"${KURLY_JOBS:-$(nproc)}" -d '\n' -I{} bash -c 'IFS=$(printf "\t") read -r k m n <<<"$1"; scan_one "$k" "$m" "$n"' _ {}; then
  fail=1
fi
if [ "$fail" != "0" ]; then
  echo "kubesec: a hardened controller scored below $THRESHOLD" >&2
  exit 1
fi

echo "all security checks passed"
