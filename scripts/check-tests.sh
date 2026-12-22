# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The assertion suites plus the requiresService negative check. jsonnet has no
# try/catch, so the "compose an exposure onto a Service-less workload must
# fail" invariant can't live in an assertion file — it is exercised here.

# The k8s-libsonnet dependency floats at upstream HEAD (matching the JOI
# images); vendor it fresh so the suites test what clusters actually run.
[ "${KURLY_VENDORED:-}" = "1" ] || jb install

# The workload stages below import kurly by its canonical path — the one JaaS
# resolves in a cluster — so resolve it locally through the vendor tree, as
# check-examples and check-catalog do.
mkdir -p vendor/github.com/metio
ln -sfn ../../.. vendor/github.com/metio/kurly

# Every tests/*_test.jsonnet is an assertion suite whose every field is a
# std.assertEqual (unit tests, plus the order-independence, invariant, and
# metamorphic batteries); assert all fields evaluate true.
for suite in tests/*_test.jsonnet; do
  jsonnet -J vendor "$suite" | jq -e 'to_entries | all(.value == true)' >/dev/null \
    || { echo "::error::assertion failed in $suite" >&2; exit 1; }
  echo "assertions passed: $suite"
done

# Every `kurly.<name>` referenced ANYWHERE in the repo must be a real top-level
# export of main.libsonnet. The Jsonnet embedded in hack/smoke/*.sh (and in
# prose that no renderer reaches) is not evaluated by any other gate, so a helper
# that is renamed or removed would otherwise surface only in an e2e run against a
# live cluster — long after the change looked green.
#
# The ignored tokens are not API references: a docs URL
# (kurly.projects.metio.wtf), the policy file (policy/kurly.rego), the systemd
# unit the fleet walk runs under (hack/smoke/kurly.slice), the
# kurly.test/* and kurly.metio.wtf/* label keys the gates and workloads use, and
# and the artifact media types (application/vnd.metio.kurly.workload.v1+json,
# …kurly.library.v1+json, and …kurly.catalog.v1+json, which the library type
# replaced and which older published artifacts still carry), all of which read
# as `kurly.<word>` to a pattern looking for API references and are not ones.
# Only TRACKED files are scanned, so the vendored library and generated build
# output (docs/public, both gitignored) cannot fabricate a reference.
exports="$(jsonnet -J vendor -e "std.objectFieldsAll(import 'main.libsonnet')" | jq -r '.[]' | sort -u)"
# -d skip steps over the theme submodule, which git ls-files reports as a path.
referenced="$(git ls-files -z | xargs -0 grep -IhoE -d skip 'kurly\.[a-zA-Z_][a-zA-Z0-9_]*' \
  | sed 's/^kurly\.//' | sort -u | grep -vxE 'projects|rego|slice|test|metio|workload|catalog|library' || true)"
unknown="$(comm -23 <(printf '%s\n' "$referenced") <(printf '%s\n' "$exports"))"
if [ -n "$unknown" ]; then
  echo "::error::these kurly.<name> references are not exported by main.libsonnet:" >&2
  echo "$unknown" >&2
  exit 1
fi
echo "every kurly.<name> reference resolves to a main.libsonnet export"

# The requiresService assert must fire when an exposure is composed onto a
# workload with no Service.
if jsonnet -J vendor -e "local kurly = import 'main.libsonnet'; kurly.worker('w', 'img:1') + kurly.expose.ingress('h.example.com')" >/dev/null 2>&1; then
  echo "composing an exposure onto a worker rendered instead of failing" >&2
  exit 1
fi
echo "requiresService assert fired as expected"

# The exclusion assert must fire when two members of one exclusion group are
# composed — here two exposure recipes on one workload.
if jsonnet -J vendor -e "local kurly = import 'main.libsonnet'; kurly.http('h', 'img:1') + kurly.expose.ingress('h.example.com') + kurly.expose.gateway('h.example.com', 'gw')" >/dev/null 2>&1; then
  echo "composing two exposures rendered instead of failing" >&2
  exit 1
fi
echo "exposure exclusion assert fired as expected"

# The same exclusion assert must fire for two network policy variants on one
# workload — a workload firewalls one way, not two.
if jsonnet -J vendor -e "local kurly = import 'main.libsonnet'; kurly.http('h', 'img:1') + kurly.network.kubernetes() + kurly.network.calico()" >/dev/null 2>&1; then
  echo "composing two network policy variants rendered instead of failing" >&2
  exit 1
fi
echo "network policy exclusion assert fired as expected"

# A workload must never be handed two backup schemes, each of which would believe
# it owns the volumes.
if jsonnet -J vendor -e "local kurly = import 'main.libsonnet'; kurly.list(kurly.http('h', 'img:1') + kurly.store('/d', '1Gi') + kurly.backup.k8up() + kurly.backup.volsync(repository='r'))" >/dev/null 2>&1; then
  echo "composing two backup schemes rendered instead of failing" >&2
  exit 1
fi
echo "backup exclusion assert fired as expected"

# A network or mesh recipe configures a workload, so composing one onto anything
# that is not one — a bare manifest, a hand-authored custom resource — must fail
# rather than silently doing nothing. The recipe contributes `config` itself, so
# these guards have to read a knob only a kind sets; a guard asking merely whether
# `config` exists passes on every object and is worth nothing.
for recipe in "kurly.network.kubernetes()" "kurly.mesh.istio()" "kurly.backup.k8up()"; do
  if jsonnet -J vendor -e "local kurly = import 'main.libsonnet'; { kind: 'ConfigMap' } + ${recipe}" >/dev/null 2>&1; then
    echo "composing ${recipe} onto a non-workload rendered instead of failing" >&2
    exit 1
  fi
  echo "${recipe} composition assert fired as expected"
done

# Every glob-driven per-workload invariant, checked over a SINGLE batched render.
# Each invariant needs the same workload composed a few different ways (default,
# named, mirrored, and — for a feature-accepting workload — with pod features, a
# mesh, and an IP-family override composed on). Rendering those per stage paid ~60ms of
# jsonnet startup and k8s-libsonnet re-parse EVERY render, so the cost grew with
# the workload count. Instead, ONE jsonnet process renders every variant for every
# stage into a keyed blob (k8s-libsonnet parsed once), and check_stage reads its
# variants from that blob — the assertion logic is unchanged, only the render is
# shared. The only renders that stay per-stage are the process-exit probes for the
# handful of hand-authored workloads that must REJECT composition.
#
# A workload is classed as feature-ACCEPTING iff it has a hidden `config` (the
# base kinds do; a hand-authored custom resource or node agent like spegel does
# not, and composing a feature onto it fires its own assert). That is the same
# distinction the per-stage podLabels probe drew, read structurally instead.
# The stages to check: every workload by default, or just the ones named in
# KURLY_WORKLOADS (a newline-separated list) when verify runs incrementally
# against a changed set. The library-wide assertion suites and negative checks
# above always run — only this per-workload sweep narrows.
if [ -n "${KURLY_WORKLOADS:-}" ]; then
  mapfile -t stages <<<"$KURLY_WORKLOADS"
else
  stages=(workloads/*/*.libsonnet)
fi
# Each stage is a top-level field holding its variants object, so `jsonnet -m`
# writes one small JSON file PER STAGE in a single process — rather than one giant
# blob every check_stage would have to re-parse to reach its own slice. The file
# is named by the stage path with slashes turned to double-underscores.
program="local k = import 'github.com/metio/kurly/main.libsonnet'; {"
for stage in "${stages[@]}"; do
  program+="
  \"${stage//\//__}\": (
    local app = (import '${stage}')();
    local accepts = std.objectHasAll(app, 'config');
    {
      accepts: accepts,
      default: k.list(app),
      named: k.list((import '${stage}')(name='kurlytest')),
      mirrored: k.mirror('registry.test', k.list(app)),
    } + (if accepts then {
      composed: k.list(app
        + k.podLabels({ 'kurly.test/label': 'set' })
        + k.podAnnotations({ 'kurly.test/annotation': 'set' })
        + k.supplementalGroups([4242])
        + k.dns(config={ nameservers: ['10.0.0.10'] }, hostAliases=[{ ip: '10.0.0.5', hostnames: ['db.internal'] }])
        + k.mesh.istio()
        + k.runAs(1000700000)),
      ipfam: k.list(app + k.ipFamilies(['IPv6'], 'SingleStack')),
      storeOverride: (if std.length(app.config.stores) > 0
        then k.list(app + k.store(app.config.stores[0].mountPath, '7Gi', storageClass='kurly-test-class')) else null),
    } else {})
  ),"
done
program+="
}"
# The program is too large for `jsonnet -e` (it exceeds ARG_MAX at this scale), so
# write it to a file. It lives in the repo root, not $TMPDIR, so its relative
# imports (workloads/*, resolved via -J vendor for the kurly canonical path)
# resolve against the repo exactly as the per-stage `-e` renders did.
stagedir="$(mktemp -d)"
progfile="$(mktemp -p . .check-tests-program-XXXXXX.jsonnet)"
trap 'rm -rf "$stagedir" "$progfile" "$progfile.err"' EXIT
printf '%s\n' "$program" >"$progfile"
if ! jsonnet -J vendor -m "$stagedir" "$progfile" >/dev/null 2>"$progfile.err"; then
  cat "$progfile.err" >&2
  for stage in "${stages[@]}"; do
    jsonnet -J vendor -e "local k = import 'github.com/metio/kurly/main.libsonnet'; k.list((import '${stage}')())" >/dev/null 2>&1 \
      || { echo "::error::${stage}: does not render with defaults"; exit 1; }
  done
  echo "::error::batched invariant render failed (see above)"; exit 1
fi
export STAGEDIR="$stagedir"

check_stage() {
  local stage="$1" default templates strays over rendered metas count missing specs leaked accepts
  local blob="$STAGEDIR/${stage//\//__}"
  local K="local k = import 'github.com/metio/kurly/main.libsonnet';"
  # The pod templates a kurly workload actually renders — found only on the
  # controller kinds it emits (a Deployment/StatefulSet/DaemonSet/Job's
  # .spec.template, a CronJob's .spec.jobTemplate.spec.template), NEVER on a
  # template a custom resource embeds: those belong to an operator and no kurly
  # feature reaches them.
  local pod_templates='[.items[]? | if .kind == "CronJob" then .spec.jobTemplate.spec.template elif (.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet" or .kind == "Job") then .spec.template else empty end | select(. != null)]'

  default="$(jq -c '.default' "$blob")"
  accepts="$(jq -r '.accepts' "$blob")"
  templates="$(printf '%s' "$default" | jq "$pod_templates | length")"

  # Every workload must take a name, and everything it renders must follow it: a
  # namespace holds two of the same workload only if their object names differ,
  # and a workload named for its ENGINE rather than its ROLE leaks that engine
  # into every consumer. APIService is exempt — the aggregation layer mandates its
  # name be exactly `<version>.<group>`.
  strays="$(jq -r '[.named.items[] | select(.kind != "APIService") | select(.metadata.name | startswith("kurlytest") | not) | "\(.kind)/\(.metadata.name)"] | join(" ")' "$blob")"
  [ -z "$strays" ] || { echo "::error::${stage}: object(s) kept a name of their own after name=kurlytest: ${strays}" >&2; return 1; }

  # Every image a workload renders must follow kurly.mirror onto the private
  # registry — including an initContainer's, a grafted-on sidecar's, or a custom
  # resource's own field. ConfigMap/Secret payloads are dropped first (mirror
  # leaves application data alone, so a registry-looking string there is not a leak).
  leaked="$(jq '.mirrored | del(.. | objects | select(.kind == "ConfigMap" or .kind == "Secret") | .data)' "$blob" \
    | grep -oE '(docker\.io|ghcr\.io|quay\.io|gcr\.io|registry\.k8s\.io|public\.ecr\.aws)/[^"]*' \
    | sort -u || true)"
  [ -z "$leaked" ] || { echo "::error::${stage}: kurly.mirror left these on a public registry: ${leaked}" >&2; return 1; }

  # Every workload that renders a PVC must let a consumer choose its storage class
  # (classes differ per cluster). A kurly.store PVC is re-rendered with the class
  # overridden in the batch (storeOverride); a custom resource that renders a PVC
  # another way is re-rendered here through its own storageClass parameter.
  if [ "$(printf '%s' "$default" | jq '([.. | objects | select(.kind? == "PersistentVolumeClaim")] | length) + ([.. | objects | select(has("volumeClaimTemplates")) | .volumeClaimTemplates[]?] | length) + ([.. | objects | select(has("storage") and (.storage | type == "object") and (.storage | has("size")))] | length)')" != "0" ]; then
    over="$(jq -c '.storeOverride' "$blob")"
    if [ "$over" = "null" ]; then
      over="$(jsonnet -J vendor -e "$K k.list((import '${stage}')(storageClass='kurly-test-class'))" 2>/dev/null || true)"
      [ -n "$over" ] || { echo "::error::${stage}: renders a PVC but takes no storageClass parameter, and has no kurly.store to re-compose" >&2; return 1; }
    fi
    printf '%s' "$over" | grep -q 'kurly-test-class' \
      || { echo "::error::${stage}: renders a PVC whose storage class cannot be set" >&2; return 1; }
  fi

  # A hand-authored workload (no hidden config) must REJECT a composed feature —
  # otherwise the feature silently does nothing. Prove the rejection fires (a
  # process-exit probe, since jsonnet has no try/catch) and that the raw + escape
  # hatch, which touches no config, still works. Only the handful of such
  # workloads reach these two renders.
  if [ "$accepts" != "true" ]; then
    if jsonnet -J vendor -e "$K k.list((import '${stage}')() + k.podLabels({ 'kurly.test/label': 'set' }))" >/dev/null 2>&1; then
      echo "::error::${stage}: accepted kurly.podLabels() yet authors its own manifests — the feature silently does nothing here" >&2
      return 1
    fi
    jsonnet -J vendor -e "$K k.list((import '${stage}')() + { kurlyTestProbe:: true })" >/dev/null 2>&1 \
      || { echo "::error::${stage}: rejects the raw + escape hatch, which touches no config" >&2; return 1; }
    echo "ok ${stage} (hand-authored: features rejected, name/mirror/storage hold)"
    return 0
  fi

  # It accepts a feature, so it must have a pod template for the feature to land on;
  # accepting one with nowhere to put it is the silent no-op the reject contract guards.
  if [ "$templates" = "0" ]; then
    echo "::error::${stage}: accepted kurly.podLabels() yet renders no pod template — the feature silently does nothing here" >&2
    return 1
  fi

  # A pod workload: labels/annotations, IP families, supplemental groups + DNS,
  # and the composed uid must all reach EVERY pod template and container it
  # renders — a kind that drops any of them leaves the consumer's manifest saying
  # one thing and the pod doing another. All read from the pre-rendered `composed`.
  rendered="$(jq -c '.composed' "$blob")"
  metas="$(printf '%s' "$rendered" | jq "$pod_templates | map(.metadata)")"
  count="$(printf '%s' "$metas" | jq 'length')"
  missing="$(printf '%s' "$metas" | jq -r '[.[] | select((.labels["kurly.test/label"] != "set") or (.annotations["kurly.test/annotation"] != "set"))] | length')"
  [ "$missing" = "0" ] || { echo "::error::${stage}: ${missing} of ${count} pod template(s) dropped podLabels/podAnnotations" >&2; return 1; }

  specs="$(printf '%s' "$rendered" | jq "$pod_templates | map(.spec)")"
  missing="$(printf '%s' "$specs" | jq -r '[.[] | select((.securityContext.supplementalGroups != [4242]) or (.dnsConfig.nameservers != ["10.0.0.10"]) or ((.hostAliases | length) != 1))] | length')"
  [ "$missing" = "0" ] || { echo "::error::${stage}: pod template(s) dropped supplementalGroups/dns" >&2; return 1; }

  strays="$(printf '%s' "$rendered" | jq -r '[.. | objects | select(has("containers") or has("initContainers")) | ((.initContainers // []) + (.containers // []))[] | select(.securityContext.runAsUser != null and .securityContext.runAsUser != 1000700000) | "\(.name)=\(.securityContext.runAsUser)"] | unique | join(" ")')"
  [ -z "$strays" ] || { echo "::error::${stage}: container(s) keep a uid of their own after kurly.runAs(): ${strays}" >&2; return 1; }

  # A composed mesh must actually reach the workload, and there are two ways it
  # could fail to while looking perfectly fine in the manifest set. A kind that
  # drops the pod-template labels leaves pods the injector never sees — Istio's
  # webhook selects on labels, so an unmarked pod gets no sidecar and says
  # nothing about it. And a PeerAuthentication whose selector matches none of the
  # workload's own pods enforces mTLS on nothing at all, which renders, applies,
  # and reports Ready exactly like one that works.
  local mesh_verdict
  mesh_verdict="$(printf '%s' "$rendered" | jq -r "
    ${pod_templates} as \$pt
    | [.items[] | select(.kind == \"PeerAuthentication\")] as \$pa
    | if (\$pt | length) == 0 then \"ok\"
      elif (\$pa | length) != 1 then \"the stage rendered \(\$pa | length) PeerAuthentication(s), expected exactly one\"
      else (\$pa[0].spec.selector.matchLabels) as \$sel
        | [\$pt[] | select((.metadata.labels // {})[\"sidecar.istio.io/inject\"] != \"true\")] as \$unmarked
        | [\$pt[] | .metadata.labels as \$l | select([\$sel | to_entries[] | \$l[.key] == .value] | all | not)] as \$unselected
        | if (\$unmarked | length) > 0 then \"\(\$unmarked | length) pod template(s) never got the mesh injection marker\"
          elif (\$unselected | length) > 0 then \"the PeerAuthentication selects none of \(\$unselected | length) pod template(s)\"
          else \"ok\" end
      end")"
  [ "$mesh_verdict" = "ok" ] || { echo "::error::${stage}: ${mesh_verdict}" >&2; return 1; }

  # Every Service must follow the composed IP families — a workload that writes a
  # Service by hand otherwise keeps the cluster default on it while the rest
  # follow the consumer. Read from the pre-rendered `ipfam`.
  if [ "$(printf '%s' "$default" | jq '[.. | objects | select(.kind? == "Service")] | length')" != "0" ]; then
    strays="$(jq -r '[.ipfam | .. | objects | select(.kind? == "Service") | select(.spec.ipFamilies != ["IPv6"]) | .metadata.name] | join(" ")' "$blob")"
    [ -z "$strays" ] || { echo "::error::${stage}: Service(s) ignored the composed IP families: ${strays}" >&2; return 1; }
  fi

  echo "ok ${stage} (name, mirror, storage, labels, families, groups/dns, uid all hold)"
}
export -f check_stage

echo "== every workload's per-stage invariants (parallel over the batched render) =="
# check_stage runs in each xargs child; $1 is the child's positional (the stage
# path), expanded there, not here.
# shellcheck disable=SC2016
if ! printf '%s\n' "${stages[@]}" | xargs -P"${KURLY_JOBS:-$(nproc)}" -I{} bash -c 'check_stage "$1"' _ {}; then
  echo "::error::one or more workload invariant checks failed (see above)" >&2
  exit 1
fi

# CNPG runs its pods under a ServiceAccount it creates, so the only way an IAM
# binding for object-storage backups reaches that account is the operator's
# serviceAccountTemplate — the pod-level feature cannot. A silent drop means
# backups fail to authenticate at runtime, not at render.
sat="$(jsonnet -J vendor -e \
  "local k = import 'github.com/metio/kurly/main.libsonnet';
   k.list((import 'workloads/cnpg-cluster/cluster.libsonnet')(
     serviceAccountAnnotations={ 'eks.amazonaws.com/role-arn': 'arn:aws:iam::1:role/pg' }))" \
  | jq -r '[.. | objects | select(.kind? == "Cluster") | .spec.serviceAccountTemplate.metadata.annotations["eks.amazonaws.com/role-arn"]][0]')"
if [ "$sat" != "arn:aws:iam::1:role/pg" ]; then
  echo "::error::cnpg-cluster: serviceAccountAnnotations did not reach spec.serviceAccountTemplate (got '${sat}')" >&2
  exit 1
fi
echo "cnpg-cluster wires serviceAccountAnnotations to serviceAccountTemplate"

# Combinations that CANNOT start belong in the render, not in a CrashLoop. Each
# of these is a certain failure on a real cluster, and jsonnet has no try/catch,
# so an assert can only be observed by failing — which an assertion suite cannot
# express.
negative() { # <description> <expression that MUST fail to render>
  if jsonnet -J vendor -e "$2" >/dev/null 2>&1; then
    echo "$1: rendered instead of failing" >&2
    exit 1
  fi
  echo "assert fired as expected: $1"
}
positive() { # <description> <expression that MUST render>
  if ! jsonnet -J vendor -e "$2" >/dev/null 2>&1; then
    echo "$1: failed to render, but this combination is legitimate" >&2
    exit 1
  fi
  echo "renders as expected: $1"
}

K="local k = import 'github.com/metio/kurly/main.libsonnet';"
# uid 0 under runAsNonRoot: the kubelet refuses the container before it starts.
negative "runAsUser 0 contradicts runAsNonRoot" \
  "$K k.list(k.worker('w', 'img:1') + k.runAs(0))"
# Every honest way to actually run as root must still work, or the assert is a
# wall rather than a guard.
positive "runAs(0) + rootUser()" "$K k.list(k.worker('w', 'img:1') + k.runAs(0) + k.rootUser())"
positive "runAs(0) + security.baseline" "$K k.list(k.worker('w', 'img:1') + k.runAs(0) + k.security.baseline)"
positive "runAs(0) + security.privileged" "$K k.list(k.worker('w', 'img:1') + k.runAs(0) + k.security.privileged)"
# An arbitrary high uid is what OpenShift assigns; it must never trip the guard.
positive "an OpenShift-style arbitrary uid" "$K k.list(k.worker('w', 'img:1') + k.runAs(1000700000))"

# dnsPolicy 'None' replaces resolv.conf wholesale, so a pod with no nameservers
# of its own has no resolver at all — the apiserver rejects it.
negative "dnsPolicy None with no nameservers" \
  "$K k.list(k.worker('w', 'img:1') + k.dns(policy='None'))"
positive "dnsPolicy None with its own nameservers" \
  "$K k.list(k.worker('w', 'img:1') + k.dns(policy='None', config={ nameservers: ['10.0.0.10'] }))"

# tik is one writer on one ReadWriteOnce volume; a second pod cannot attach it.
negative "tik scaled past its single writer" \
  "$K k.list((import 'workloads/tik/backend.libsonnet')() + k.replicas(3))"
positive "tik at its one replica" \
  "$K k.list((import 'workloads/tik/backend.libsonnet')() + k.replicas(1))"

# huge_pages=on without an allocation: PostgreSQL refuses to start, by design.
negative "huge_pages=on with no hugepages resource" \
  "(import 'workloads/cnpg-cluster/cluster.libsonnet')(parameters={huge_pages: 'on'})"
# Kubernetes rejects a pod whose hugepages request and limit differ.
negative "a hugepages request that differs from its limit" \
  "(import 'workloads/cnpg-cluster/cluster.libsonnet')(resources={limits: {'hugepages-2Mi': '2Gi'}, requests: {'hugepages-2Mi': '1Gi'}})"
positive "huge_pages=on with a matching allocation" \
  "(import 'workloads/cnpg-cluster/cluster.libsonnet')(parameters={huge_pages: 'on'}, resources={limits: {'hugepages-2Mi': '2Gi'}, requests: {'hugepages-2Mi': '2Gi'}})"
positive "huge_pages=try with no allocation" \
  "(import 'workloads/cnpg-cluster/cluster.libsonnet')(parameters={huge_pages: 'try'})"

# An app's memory flag and the container limit are two views of one number, and
# only the limit is enforced by the kernel. kurly.resources() REPLACES the limits
# object rather than merging, so composing it for an unrelated reason drops the
# derived limit and leaves the cache unbounded — and overriding it directly makes
# the flag and the cgroup disagree, which is an OOMKill at exactly the moment the
# cache fills.
negative "memcached with a hand-set memory limit" \
  "$K k.list((import 'workloads/memcached/cache.libsonnet')(memoryMB=1024) + k.resources(limits={memory: '128Mi'}))"
negative "memcached losing its derived limit to an unrelated one" \
  "$K k.list((import 'workloads/memcached/cache.libsonnet')(memoryMB=1024) + k.resources(limits={'ephemeral-storage': '1Gi'}))"
# Sizing through the workload's own knob must keep working — the assert is a
# guard, not a wall.
positive "memcached sized through memoryMB" \
  "$K k.list((import 'workloads/memcached/cache.libsonnet')(memoryMB=4096))"

# Dragonfly exits at startup when maxmemory is under 256MiB per io thread, so
# the workload asserts the floor at render — the pod would otherwise CrashLoop
# with the reason buried in its log.

# A smoke scenario whose workload is gone. Removing a workload takes its
# directory, and a scenario left behind names something that cannot be rendered
# — it never runs, because the e2e matrix is built from workloads/*/ rather than
# from the scenario files, so it sits there looking like coverage that exists.
# Three did exactly that after the licence exclusions.
#
# The three named here are deliberate: they exercise a policy set and two
# operators, not a workload directory of their own.
orphans=""
for scenario in hack/smoke/scenario-*.sh; do
  id="$(basename "$scenario" .sh)"
  id="${id#scenario-}"
  case "$id" in bollwerk | cnpg | otel) continue ;; esac
  [ -d "workloads/${id}" ] || orphans="${orphans} ${scenario}"
done
if [ -n "$orphans" ]; then
  echo "::error::smoke scenarios without a workload —${orphans}"
  echo "  a removed workload takes its scenario with it (hack/exclude-workload.sh does this)"
  exit 1
fi
echo "ok: every smoke scenario has a workload"

# gen-smoke names a dependency-backed stage's Secret after the stage's own
# secretName default, read from the catalogue by its <workload>/<stage> key, and
# falls back to the workload id only when the stage declares none. The generator
# uses repo-relative paths only, so it runs against a fixture tree: one workload
# with a database dependency, a stage whose default differs from the id, and a
# stage without one.
smoke_fixture="$(mktemp -d)"
mkdir -p "$smoke_fixture/.build" "$smoke_fixture/hack/smoke" "$smoke_fixture/workloads/dep"
: >"$smoke_fixture/workloads/dep/app.libsonnet"
: >"$smoke_fixture/workloads/dep/plain.libsonnet"
echo '{}' >"$smoke_fixture/hack/smoke/extra.json"
cat >"$smoke_fixture/.build/catalog.json" <<'JSON'
{"workloads": [{"id": "dep", "requires": [{"kind": "database", "required": true, "engine": "postgresql"}],
  "stages": [
    {"id": "app", "importPath": "github.com/metio/kurly/workloads/dep/app.libsonnet", "posture": {"runsAsRoot": false},
     "args": [{"name": "secretName", "default": "custom-sec"}]},
    {"id": "plain", "importPath": "github.com/metio/kurly/workloads/dep/plain.libsonnet", "posture": {"runsAsRoot": false}, "args": []}]}]}
JSON
(cd "$smoke_fixture" && bash "$OLDPWD/scripts/gen-smoke.sh" >/dev/null) \
  || { echo "::error::gen-smoke failed on the secretName fixture" >&2; exit 1; }
smoke_out="$smoke_fixture/hack/smoke/scenario-dep.sh"
if ! grep -qx 'kurly::secret "$ns" custom-sec workloads/dep/app.libsonnet' "$smoke_out" \
  || ! grep -qx 'kurly::secret "$ns" dep workloads/dep/plain.libsonnet' "$smoke_out"; then
  echo "::error::gen-smoke did not take a stage's secretName from the catalogue" >&2
  grep 'kurly::secret' "$smoke_out" >&2
  exit 1
fi
rm -rf "$smoke_fixture"
echo "ok: gen-smoke reads a stage's secretName by its <workload>/<stage> key"
