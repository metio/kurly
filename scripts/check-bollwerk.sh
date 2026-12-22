# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Asks a real API server whether bollwerk's rules fire on the manifests they
# name. CEL is judged only by an API server, so each case in
# tests/bollwerk_cases.jsonnet is server-side dry-run against every policy bound
# as Warn — the shipped Audit bindings reach only the audit log, where nothing
# here can read them — and the warnings are checked for the one policy the case
# names. A case that EXPECTS no warning is only evidence once enforcement is
# live, so the run waits for a control that must warn before asking.
ns=bollwerk-check

context="$(kubectl config current-context 2>/dev/null || true)"
case "$context" in
  kind-*) ;;
  *)
    echo "::error::refusing to run against non-kind context '${context}'; this installs cluster-wide policies"
    exit 1
    ;;
esac

echo "== server =="
kubectl version

work="$(mktemp -d)"
cleanup() {
  kubectl delete --filename="${work}/policies.json" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

echo "== installing every bollwerk policy as Warn =="
jsonnet -e 'local b = import "bollwerk/bollwerk.libsonnet";
  {
    apiVersion: "v1",
    kind: "List",
    items: [
      if i.kind == "ValidatingAdmissionPolicyBinding" then i + { spec+: { validationActions: ["Warn"] } } else i
      for i in b.list.items
    ],
  }' >"${work}/policies.json"
kubectl apply --filename="${work}/policies.json" >/dev/null
kubectl create namespace "$ns" --dry-run=client --output=yaml | kubectl apply --filename=- >/dev/null

# Names of the policies that warned, one per line, from a dry-run's stderr.
warned() {
  grep -oE "ValidatingAdmissionPolicy '[^']+'" <<<"$1" | sed -E "s/^ValidatingAdmissionPolicy '//; s/'$//" | sort -u || true
}

echo "== waiting for enforcement =="
cat >"${work}/probe.json" <<'JSON'
{"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "probe-privileged"},
 "spec": {"serviceAccountName": "app", "containers": [{"name": "app",
   "image": "docker.io/library/busybox:1.37", "securityContext": {"privileged": true}}]}}
JSON
deadline=$((SECONDS + 120))
until warned "$(kubectl apply --namespace="$ns" --dry-run=server --filename="${work}/probe.json" 2>&1 >/dev/null || true)" |
  grep -qx 'disallow-privileged-containers'; do
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "::error::bollwerk policies did not start warning within 120s"
    exit 1
  fi
  sleep 3
done

jsonnet tests/bollwerk_cases.jsonnet >"${work}/cases.json"
count="$(jq length "${work}/cases.json")"
failed=0
for i in $(seq 0 $((count - 1))); do
  name="$(jq -r ".[$i].name" "${work}/cases.json")"
  policy="$(jq -r ".[$i].policy" "${work}/cases.json")"
  warns="$(jq -r ".[$i].warns" "${work}/cases.json")"
  jq ".[$i].manifest" "${work}/cases.json" >"${work}/manifest.json"
  # A non-zero exit fails the case whatever it expected: an evaluation error
  # that rejects instead of warning is a defect too.
  if ! out="$(kubectl apply --namespace="$ns" --dry-run=server --filename="${work}/manifest.json" 2>&1 >/dev/null)"; then
    echo "FAIL ${name}: dry-run was rejected"
    printf '%s\n' "$out"
    failed=$((failed + 1))
    continue
  fi
  if warned "$out" | grep -qx "$policy"; then got=true; else got=false; fi
  if [ "$got" = "$warns" ]; then
    echo "ok   ${name}"
  else
    if [ "$warns" = true ]; then expectation="to warn"; else expectation="not to warn"; fi
    echo "FAIL ${name}: expected ${policy} ${expectation}"
    printf '%s\n' "$out"
    failed=$((failed + 1))
  fi
done

if [ "$failed" -gt 0 ]; then
  echo "::error::${failed} of ${count} bollwerk cases failed"
  exit 1
fi
echo "all ${count} bollwerk cases passed"
