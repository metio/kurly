# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Asks a real API server which bollwerk policies each workload stage violates,
# and writes the answers to catalog/bsi.gen.libsonnet.
#
# Why a cluster rather than a reading of the rules: bollwerk's policies are CEL,
# and the thing that evaluates CEL the way production will is the API server that
# will evaluate it in production. A hand-written "policy X means Y" mapping would
# be a second implementation of the rules, and it would drift silently. (The
# kyverno CLI can evaluate policies offline, but it ignores their matchConstraints
# here — it reports a PersistentVolumeClaim as violating a ServiceAccount policy —
# so its verdicts cannot be published.)
#
# Nothing here is authored by hand: the policies come from bollwerk (in this
# repository), the manifests from the workloads, the verdicts from the API server.
#
# Every binding is installed as **Warn**, which is what makes one pass enough. A
# Deny stops at the first policy that rejects, so a stage violating four would
# report one; Audit only reaches the audit log. Warn returns EVERY violation as a
# warning header on the very same dry-run, so each stage is asked once and
# answered completely — and nothing is ever rejected, so the sweep cannot leave a
# cluster that refuses workloads behind it.
#
# A stage whose kind is a custom resource is left out rather than reported as
# compliant: its CRD is absent here, so the API server rejects it before a policy
# sees it, and "not measured" must never read as "passed".
set -euo pipefail

# The workload glob below expands in the shell's collation order, and a locale
# that ignores punctuation orders `calibre-web` after `calibre` where C orders it
# before. The generated file would then differ between a contributor's machine
# and CI, and the drift check would fail on nothing but which one ran it.
export LC_ALL=C

# KURLY_BSI_OUT, KURLY_BSI_STAGES and KURLY_BSI_SETTLE exist for the test in
# scripts/check-tests.sh, which drives one stage through a stub kubectl: where
# the file is written, which `<id>/<stage>` keys are asked (space-separated, all
# when unset), and how long the bindings are given to take effect.
out="${KURLY_BSI_OUT:-catalog/bsi.gen.libsonnet}"
stages="${KURLY_BSI_STAGES:-}"
ns=bsi-probe

# The policies are cluster-scoped, so this must never run against a cluster
# anyone relies on — even as Warn, they would annotate everything admitted there.
context="$(kubectl config current-context 2>/dev/null || true)"
case "$context" in
  kind-*) ;;
  *)
    echo "::error::refusing to run against non-kind context '${context}'; this installs cluster-wide policies"
    exit 1
    ;;
esac

work="$(mktemp -d)"
cleanup() {
  kubectl delete --filename="${work}/policies.json" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# jb install CLEANS the vendor tree it manages, so the repo symlink has to be
# made after it and not before: created first, jb deletes it, every stage then
# fails to import its own workload, and the sweep reports the whole catalogue as
# unjudged — which reads like 300 missing CRDs rather than like a broken
# checkout.
[ -f vendor/.kurly-vendored ] || { jb install >/dev/null && touch vendor/.kurly-vendored; }
mkdir -p vendor/github.com/metio
ln -sfn ../../.. vendor/github.com/metio/kurly

kubectl create namespace "$ns" --dry-run=client --output=yaml | kubectl apply --filename=- >/dev/null

echo "== installing every bollwerk policy as Warn =="
jsonnet -e 'local b = import "bollwerk/bollwerk.libsonnet";
  {
    apiVersion: "v1",
    kind: "List",
    items: [
      if i.kind == "ValidatingAdmissionPolicyBinding" then i + { spec+: { validationActions: ["Warn"] } } else i
      for i in b.list.items
    ],
  }' > "${work}/policies.json"
kubectl apply --filename="${work}/policies.json" >/dev/null

# The policies are recorded by NAME: two of them share an id (both hostpath
# rules are 009), and the name is also what the API server reports. The catalog
# resolves a name to its id, category and BSI requirement from the policies
# themselves.
jsonnet -e 'local b = import "bollwerk/bollwerk.libsonnet";
  [ i.metadata.name for i in b.list.items if i.kind == "ValidatingAdmissionPolicy" ]' > "${work}/names.json"

# The resource types the policies actually match. A stage that renders nothing in
# this set cannot be judged by any of them — which is a different fact from "we
# could not ask", and the catalogue publishes it as one. Derived from the
# policies rather than listed here, so a new matchConstraint is picked up.
inScopeKinds="$(jsonnet -e 'local b = import "bollwerk/bollwerk.libsonnet";
  local used = std.set([
    r.resources[i]
    for p in b.list.items
    if p.kind == "ValidatingAdmissionPolicy"
    for r in p.spec.matchConstraints.resourceRules
    for i in std.range(0, std.length(r.resources) - 1)
  ]);
  // A resource the map does not name would silently drop out of scope.
  assert std.all([std.objectHas(b.resourceKinds, u) for u in used]) :
         "bollwerk matches a resource resourceKinds does not name";
  std.join("|", std.set([b.resourceKinds[u] for u in used]))' | jq -r .)"
export inScopeKinds

# A binding is not enforced the instant it lands; give the API server a moment to
# pick the set up before trusting a verdict.
sleep "${KURLY_BSI_SETTLE:-10}"

echo "== asking the API server about every stage =="
judged=0
recorded=0
unevaluated=""
: > "${work}/entries"
{
  printf '// %s: The kurly Authors\n' 'SPDX-FileCopyrightText'
  printf '// %s: 0BSD\n\n' 'SPDX-License-Identifier'
  printf '// Generated by scripts/gen-bsi.sh — do not edit; regenerate with: gen-bsi\n'
  printf '//\n'
  printf '// The bollwerk policies each stage violates, as judged by an API server\n'
  printf '// evaluating the policies themselves. A stage that breaks none carries an\n'
  printf '// empty list; one that could not be judged (a custom resource whose CRD is\n'
  printf '// absent) is absent here, because "not measured" is not "passed".\n'
  printf '{\n'
} > "${work}/out.libsonnet"

for dir in workloads/*/; do
  id="${dir#workloads/}"; id="${id%/}"
  for file in "$dir"*.libsonnet; do
    [ -f "$file" ] || continue
    stage="$(basename "$file" .libsonnet)"
    if [ -n "$stages" ]; then
      case " $stages " in *" ${id}/${stage} "*) ;; *) continue ;; esac
    fi
    render="${work}/render.json"
    # The stage exactly as a consumer renders it. It used to be composed with
    # k.hostUsers() — the relaxation the smoke scenarios need because kind
    # cannot nest user namespaces — but nothing here ever starts a pod: a
    # server-side dry run is admission only. Composing it meant every verdict
    # described a workload with hostUsers:true, which is not the workload kurly
    # ships, and it hid the user namespace from the very policies that read it.
    if ! jsonnet -J vendor -e \
      "local k = import 'github.com/metio/kurly/main.libsonnet'; k.list((import '${file}')())" \
      > "$render" 2>/dev/null; then
      unevaluated="${unevaluated}${id}/${stage} "
      continue
    fi
    # Judge the objects the policies can see. A stage that mixes a custom
    # resource with a ServiceAccount had the whole apply rejected for the CRD it
    # needs, taking the judgeable half with it — so the in-scope objects are
    # applied on their own. Each is moved into the probe namespace: kubectl
    # refuses, before admission, an object whose own namespace differs from
    # --namespace, so a stage installing into its own (spegel into `spegel`)
    # would never be asked. No binding selects by namespace and no validation
    # reads it, so the move changes no verdict.
    jq --arg re "^(${inScopeKinds})$" --arg ns "$ns" \
      '{apiVersion, kind, items: [.items[] | select(.kind | test($re))
        | if .metadata.namespace then .metadata.namespace = $ns else . end]}' \
      "$render" > "${render}.inscope"
    # Nothing in scope at all — a stage that is only custom resources. Applying
    # an empty list succeeds and draws no warnings, which would be written here
    # as "judged, violates nothing". It was never judged: no policy selects any
    # of it. Left out, so this file holds verdicts and not silence dressed as
    # one. catalog.jsonnet marks these applicable:false from what they render.
    if [ "$(jq '.items | length' "${render}.inscope")" -eq 0 ]; then
      continue
    fi
    # Only an admitted dry run is a verdict. Any refusal — a missing CRD, an
    # invalid object, a message nobody anticipated — leaves the stage unjudged,
    # because an empty warning list from a refused request would read as
    # "violates nothing".
    if warnings="$(kubectl apply --namespace="$ns" --dry-run=server --filename="${render}.inscope" 2>&1 >/dev/null)"; then rc=0; else rc=$?; fi
    if [ "$rc" -ne 0 ]; then
      echo "not judged: ${id}/${stage}: $(head -n 1 <<<"$warnings")" >&2
      unevaluated="${unevaluated}${id}/${stage} "
      continue
    fi
    names="$(sed -n "s/.*ValidatingAdmissionPolicy '\([^']*\)'.*/\1/p" <<<"$warnings" | sort -u | paste -sd' ' - || true)"
    recorded=$((recorded + $(wc -w <<<"$names")))
    printf "  '%s/%s': [" "$id" "$stage" >> "${work}/entries"
    first=true
    for policy in $names; do
      $first || printf ', ' >> "${work}/entries"
      printf "'%s'" "$policy" >> "${work}/entries"
      first=false
    done
    printf '],\n' >> "${work}/entries"
    judged=$((judged + 1))
  done
done
# Sorted here rather than left in the order the glob happened to produce: a
# locale that ignores punctuation walks `calibre-web` and `calibre` the other way
# round, and the file would differ between a contributor's machine and CI while
# saying exactly the same thing. Sorting the ENTRIES, not the directories, is
# what makes the two agree — `thanos/query` and `thanos/query-frontend` order one
# way as paths and the other way as keys.
LC_ALL=C sort "${work}/entries" >> "${work}/out.libsonnet"
printf '}\n' >> "${work}/out.libsonnet"

# Both checks run before the file is replaced, so a broken run leaves the
# committed verdicts as they were.
if [ "$judged" = 0 ]; then
  echo "::error::no stage could be judged at all — that is a broken run (an unusable vendor tree or an API server that never answered), not a catalogue with nothing to report" >&2
  exit 1
fi
# Every stage judged and not one policy name read back: the warning format
# changed under the parser, or the bindings were not in force. Either way each
# entry would claim "violates nothing" without anybody having checked.
if [ "$recorded" = 0 ]; then
  echo "::error::$judged stages judged and not one policy name recorded — the warning format no longer matches the parser, or the Warn bindings were not in force" >&2
  exit 1
fi
mv "${work}/out.libsonnet" "$out"
jsonnetfmt --in-place "$out"
echo "wrote ${out}: ${judged} stages judged against $(jq 'length' "${work}/names.json") policies"
[ -n "$unevaluated" ] && {
  echo "not judged (no CRD here, no default render, or the dry run was refused): $(printf '%s\n' "$unevaluated" | tr ' ' '\n' | grep -v '^$' | sort | paste -sd' ' -)"
}

# With KURLY_BSI_CHECK=1 this is the pull-request gate rather than the generator,
# and it compares ASYMMETRICALLY. The distinction is the whole point:
#
#   a verdict that MOVED for a stage already recorded is a regression — somebody
#   relaxed a security knob, or edited a policy — and the published claim would
#   otherwise stay behind. That is what this gate is for, and it fails.
#
#   a stage the committed file has never held is NOT a failure. Recording one
#   needs a cluster with all the policies installed, which the author of a pull
#   request adding a workload has no way to produce; making that a gate meant
#   every such pull request failed on infrastructure rather than on its content.
#   The file's own header already says an absent entry means "not measured", so
#   an absence is exactly what the format promises rather than a false claim, and
#   bsi-refresh.yml fills it in weekly.
#
# A stage that WAS recorded and can no longer be judged is reported and does not
# fail either: a CRD missing from one run is a fact about that cluster, and
# retracting the ledger over it would lose a measurement nobody disputed.
if [ "${KURLY_BSI_CHECK:-}" = "1" ]; then
  git show "HEAD:${out}" > "${work}/committed.libsonnet" 2>/dev/null || echo '{}' > "${work}/committed.libsonnet"
  jsonnet "${work}/committed.libsonnet" > "${work}/committed.json"
  jsonnet "$out" > "${work}/fresh.json"
  # Leave the tree as the gate found it; this mode reports, it does not rewrite.
  git checkout -- "$out" 2>/dev/null || true
  python3 - "${work}/committed.json" "${work}/fresh.json" <<'PY'
import json, sys

committed = json.load(open(sys.argv[1]))
fresh = json.load(open(sys.argv[2]))

moved = sorted(k for k in committed.keys() & fresh.keys() if committed[k] != fresh[k])
added = sorted(fresh.keys() - committed.keys())
gone = sorted(committed.keys() - fresh.keys())

if added:
    print(f"new, not yet recorded ({len(added)}) — bsi-refresh will add them: "
          + " ".join(added[:12]) + (" …" if len(added) > 12 else ""))
if gone:
    print(f"recorded but unjudged in this run ({len(gone)}) — keeping the committed verdict: "
          + " ".join(gone[:12]) + (" …" if len(gone) > 12 else ""))
if moved:
    print("::error::a BSI verdict MOVED for a stage already recorded — a security "
          "knob or a policy changed, and the published claim must not stay behind")
    for k in moved:
        print(f"  {k}: {committed[k]} -> {fresh[k]}")
    sys.exit(1)
print("no recorded verdict moved")
PY
fi
exit 0
