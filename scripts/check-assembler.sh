# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Checks the docs site's assembler — the browser component that turns a catalog
# entry plus a visitor's choices into a Jsonnet snippet and the JaaS manifests to
# deploy it. Everything it emits is code a visitor pastes into their cluster, so
# "it renders" is not enough: the snippet has to PARSE as Jsonnet and the wiring
# has to parse as YAML.
#
# The component runs in a browser, so the harness stubs the two globals it uses
# (document, Alpine) and drives it exactly as the page does: select a workload's
# stage, then read the outputs.
#
# It is checked against the workloads whose names break naive generators — a
# hyphenated id (no Jsonnet identifier may contain one), an id starting with a
# digit (nor may one start with that), and a multi-stage workload (whose StageSet
# has to carry every stage, each pointing at its own snippet, or the gating orders
# nothing).
set -euo pipefail

# .build/catalog.json is a BUILD ARTIFACT with no committed copy, so a fresh
# checkout does not have one — CI included. Producing it here rather than
# failing means a gate depends on the DATA it needs instead of on somebody
# having remembered to render it first, which is exactly the step a CI job
# forgot.
[ -f .build/catalog.json ] || gen-catalog >/dev/null
catalog=.build/catalog.json

echo "== assembler: syntax =="
node --check docs/static/js/assembler.js

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "== assembler: render the outputs the page offers =="
node - "$catalog" "$work" <<'JS'
const fs = require('fs');
const [catalogPath, outDir] = process.argv.slice(2);
const catalog = fs.readFileSync(catalogPath, 'utf8');

// The two browser globals the component touches: the catalog is injected into a
// script tag by the layout, and Alpine registers the component factory.
let factory;
global.document = {
  addEventListener: (_event, fn) => fn(),
  getElementById: (id) => (id === 'kurly-catalog' ? { textContent: catalog } : null),
};
global.Alpine = { data: (_name, fn) => { factory = fn; } };
require(`${process.cwd()}/docs/static/js/assembler.js`);

const parsed = JSON.parse(catalog);
const pick = (id) => parsed.workloads.find((w) => w.id === id);
const multi = parsed.workloads.find((w) => w.stages.length > 1);
const cases = [pick('cal-com'), pick('2fauth'), multi].filter(Boolean);
if (cases.length === 0) { console.error('no representative workloads in the catalog'); process.exit(1); }

for (const w of cases) {
  const app = factory();
  app.init();
  app.select(w, w.stages[0]);
  fs.writeFileSync(`${outDir}/${w.id}.jsonnet`, app.snippet);
  fs.writeFileSync(`${outDir}/${w.id}.yaml`, app.jaas);
  // Every stage the workload declares has to appear in the StageSet, each
  // referencing a snippet of its own.
  for (const stage of w.stages) {
    if (!app.jaas.includes(`- name: ${stage.id}\n`)) {
      console.error(`${w.id}: the StageSet is missing stage ${stage.id}`);
      process.exit(1);
    }
  }
  // Anchored: a stage's sourceRef names the same kind, indented.
  const snippets = (app.jaas.match(/^kind: JsonnetSnippet$/gm) || []).length;
  if (snippets !== w.stages.length) {
    console.error(`${w.id}: ${snippets} snippet(s) for ${w.stages.length} stage(s)`);
    process.exit(1);
  }
  console.log(`rendered ${w.id} (${w.stages.length} stage(s))`);
}

// Two stages of one workload can share a default object name (valkey's cache
// and instance both default to `valkey`); their snippets must still be
// distinct objects, or the second apply overwrites the first and one stage's
// source is deployed twice.
for (const w of parsed.workloads.filter((x) => x.stages.length > 1)) {
  const app = factory();
  app.init();
  app.select(w, w.stages[0]);
  const names = [...app.jaas.matchAll(/^kind: JsonnetSnippet\nmetadata: \{ name: ([^,]+),/gm)].map((m) => m[1]);
  if (new Set(names).size !== names.length) {
    console.error(`${w.id}: JsonnetSnippet names collide: ${names.join(', ')}`);
    process.exit(1);
  }
}
console.log('every multi-stage workload names its snippets distinctly');

// A hard-coded `name` renames the controller, so the ready check has to name
// it too, or the StageSet never sees the stage ready and rolls it back.
{
  const w = pick('tik');
  const st = w.stages.find((x) => (x.args || []).some((a) => a.name === 'name'));
  const app = factory();
  app.init();
  app.select(w, st);
  app.workloadArgs.name.mode = 'value';
  app.workloadArgs.name.value = 'mytik';
  if (!/kind: (Deployment|StatefulSet|DaemonSet|CronJob)\n\s+name: mytik$/m.test(app.jaas)) {
    console.error('tik: the readyCheck ignores the hard-coded name');
    process.exit(1);
  }
  console.log('a hard-coded name reaches the readyCheck');
}

// A pass-through int parameter has to arrive as a number: the JaaS wiring and
// the snippet are written out here and rendered below with the TLA bound the
// way JaaS binds it.
{
  const w = pick('accent');
  const st = w.stages.find((x) => (x.args || []).some((a) => a.name === 'replicas' && a.type === 'int'));
  const app = factory();
  app.init();
  app.select(w, st);
  app.workloadArgs.replicas.mode = 'tla';
  fs.writeFileSync(`${outDir}/tla-int.jsonnet`, app.snippet);
  fs.writeFileSync(`${outDir}/tla-int.yaml`, app.jaas);
  fs.writeFileSync(`${outDir}/tla-int.stage`, st.id);
}

// Every array and object value the catalog publishes has to reach the snippet
// and the JaaS wiring as a Jsonnet literal EQUAL to that value. Each case is
// written as one boolean field, `(<emitted>) == <catalog value>`, which the
// shell evaluates: a parse error names the line, and the line names the case.
{
  const isContainer = (a) => a.type === 'array' || a.type === 'object';
  const app = factory();
  app.init();
  const cases = [];
  const fail = (msg) => { console.error(`value sweep: ${msg}`); process.exit(1); };
  const named = (exprs, name) => {
    const e = exprs.find((x) => x.startsWith(`${name}=`));
    return e == null ? null : e.slice(name.length + 1);
  };
  const tlaDefault = (name) => {
    const m = app.snippet.match(new RegExp(`function\\(${name}=([\\s\\S]*)\\)\\n  kurly\\.list\\(`));
    return m ? m[1] : null;
  };
  const tlaCode = (name) => {
    const m = app.jaas.match(new RegExp(`^    - name: ${name}\\n      value: (.*)\\n      code: true$`, 'm'));
    return m ? JSON.parse(m[1]) : null;
  };
  const record = (key, expr, expected) => {
    if (expr == null) fail(`${key}: the assembler emitted no expression`);
    cases.push(`  ${JSON.stringify(key)}: (${expr}) == ${JSON.stringify(expected)},`);
  };
  // Runs every case of one argument; `bindings` returns the argument's binding
  // map after `prepare` reset the component, `exprs` what argExprs emits.
  const sweep = (key, a, prepare, bindings, exprs) => {
    if (a.example != null) {
      prepare();
      bindings()[a.name].mode = 'value';
      record(`${key}/value`, named(exprs(), a.name), a.example);
    }
    if (a.default != null) {
      prepare();
      bindings()[a.name].mode = 'tla';
      record(`${key}/tla-default`, tlaDefault(a.name), a.default);
      record(`${key}/tla-code`, tlaCode(a.name), a.example != null ? a.example : a.default);
    }
  };
  const stageOfKind = (kinds) => {
    for (const w of parsed.workloads) {
      const st = w.stages.find((s) => kinds.includes(s.kind));
      if (st) return { w, st };
    }
    fail(`no stage of kind ${kinds.join('/')}`);
  };
  const sections = [
    ['features', 'feature', parsed.features],
    ['expose', 'expose', parsed.expose],
  ];
  for (const [label, section, items] of sections) {
    for (const f of items) {
      const { w, st } = stageOfKind(section === 'expose' ? ['http'] : f.kinds || []);
      for (const a of (f.args || []).filter(isContainer)) {
        const prepare = () => { app.select(w, st); app.add(section, f); };
        const bindings = () => app.composed[0].args;
        sweep(`${label}/${f.id}/${a.name}`, a, prepare, bindings, () => app.argExprs(f.args, bindings()));
      }
    }
  }
  for (const w of parsed.workloads) {
    for (const st of w.stages) {
      for (const a of (st.args || []).filter(isContainer)) {
        const prepare = () => app.select(w, st);
        const bindings = () => app.workloadArgs;
        sweep(`stage/${w.id}/${st.id}/${a.name}`, a, prepare, bindings, () => app.argExprs(st.args, bindings()));
      }
    }
  }
  fs.writeFileSync(`${outDir}/values.jsonnet`, `{\n${cases.join('\n')}\n}\n`);
  fs.writeFileSync(`${outDir}/values.count`, String(cases.length));
}

// One composed snippet, rendered below with the real library: a stage object
// default passed through, plus features whose array and object arguments take
// every shape the catalog publishes.
{
  const w = pick('accent');
  const st = w.stages.find((x) => x.id === 'server');
  const feature = (id) => parsed.features.find((f) => f.id === id);
  const app = factory();
  app.init();
  app.select(w, st);
  app.workloadArgs.resources.mode = 'tla';
  ['addCapabilities', 'supplementalGroups', 'env', 'apiServerClient', 'networkPolicy'].forEach((id) => app.add('feature', feature(id)));
  app.composed.find((c) => c.feature.id === 'apiServerClient').args.ports.mode = 'tla';
  fs.writeFileSync(`${outDir}/tla-composed.jsonnet`, app.snippet);
  fs.writeFileSync(`${outDir}/tla-composed.yaml`, app.jaas);
  const example = (id, name) => feature(id).args.find((a) => a.name === name).example;
  fs.writeFileSync(`${outDir}/tla-composed.expect.json`, JSON.stringify({
    capabilities: example('addCapabilities', 'capabilities'),
    groups: example('supplementalGroups', 'groups'),
    env: example('env', 'env'),
    rules: example('apiServerClient', 'rules'),
    ports: feature('apiServerClient').args.find((a) => a.name === 'ports').default,
    resources: st.args.find((a) => a.name === 'resources').default,
  }));
}

// Every feature, recipe and profile composed with its starting bindings, and
// every stage with every argument passed through: each snippet has to parse.
{
  const app = factory();
  app.init();
  fs.mkdirSync(`${outDir}/sweep`);
  const firstOf = (kinds) => {
    for (const w of parsed.workloads) {
      const st = w.stages.find((s) => kinds.includes(s.kind));
      if (st) return { w, st };
    }
    return null;
  };
  const sections = [['feature', parsed.features], ['expose', parsed.expose], ['security', parsed.security]];
  for (const [section, items] of sections) {
    for (const f of items) {
      const on = firstOf(section === 'feature' ? f.kinds || [] : ['http']);
      if (!on) continue;
      app.select(on.w, on.st);
      app.add(section, f);
      fs.writeFileSync(`${outDir}/sweep/${section}-${f.id}.jsonnet`, app.snippet);
    }
  }
  for (const w of parsed.workloads) {
    for (const st of w.stages) {
      app.select(w, st);
      Object.values(app.workloadArgs).forEach((b) => { b.mode = 'tla'; });
      fs.writeFileSync(`${outDir}/sweep/stage-${w.id}-${st.id}.jsonnet`, app.snippet);
    }
  }
}
JS

echo "== assembler: every array and object value is the catalog's value =="
jsonnet "$work/values.jsonnet" >"$work/values.json" || {
  echo "::error::the array and object values the assembler emits do not evaluate"; exit 1;
}
jq -e --argjson n "$(cat "$work/values.count")" '
  (to_entries | map(select(.value != true) | .key)) as $wrong
  | if ($wrong | length) > 0 then error("not the catalog value: \($wrong | join(", "))") else . end
  | length == $n
  and has("features/addCapabilities/capabilities/value")
  and has("features/supplementalGroups/groups/value")
  and has("features/env/env/value")
  and has("features/apiServerClient/ports/tla-default")
  and has("features/apiServerClient/ports/tla-code")
  and has("stage/accent/server/resources/tla-default")' "$work/values.json" >/dev/null || {
  echo "::error::the value sweep is incomplete or wrong"; exit 1;
}
rm "$work/values.jsonnet"
echo "ok: $(cat "$work/values.count") array and object values equal the catalog's"

echo "== assembler: every composed snippet parses =="
unparsed=0
total=0
for file in "$work"/sweep/*.jsonnet; do
  total=$((total + 1))
  jsonnetfmt "$file" >/dev/null 2>&1 || { echo "::error::${file##*/} does not parse as Jsonnet"; unparsed=$((unparsed + 1)); }
done
[ "$unparsed" -eq 0 ] || { echo "$unparsed of $total snippets do not parse"; exit 1; }
echo "ok: $total snippets parse"

echo "== assembler: the snippets parse as Jsonnet =="
for file in "$work"/*.jsonnet; do
  # jsonnetfmt parses without resolving imports, which is exactly the check here:
  # the snippet names libraries that only exist inside a cluster. Its output is
  # discarded — a snippet is generated code, so only whether it PARSES matters,
  # not whether it matches the formatter's layout.
  jsonnetfmt "$file" >/dev/null || {
    echo "::error::${file##*/} does not parse as Jsonnet:"
    jsonnetfmt "$file" 2>&1 >/dev/null | head -5
    exit 1
  }
  echo "ok: ${file##*/} parses"
done

echo "== assembler: a pass-through int TLA renders =="
# The snippet imports kurly by its canonical path, which a jpath entry pointing
# at this checkout serves, the way JaaS serves the library image.
[ -d vendor ] || jb install >/dev/null
mkdir -p "$work/jpath/github.com/metio"
ln -s "$PWD" "$work/jpath/github.com/metio/kurly"
stage="$(cat "$work/tla-int.stage")"
tla="$(yq -o=json 'select(.kind == "JsonnetSnippet" and .metadata.name == "accent-'"$stage"'") | .spec.tlas[] | select(.name == "replicas")' "$work/tla-int.yaml")"
value="$(jq -r .value <<<"$tla")"
if [ "$(jq -r '.code // false' <<<"$tla")" = true ]; then bind=(--tla-code "replicas=$value"); else bind=(--tla-str "replicas=$value"); fi
jsonnet -J "$work/jpath" -J vendor "${bind[@]}" "$work/tla-int.jsonnet" |
  jq -e '[.items[] | select(.kind == "Deployment") | .spec.replicas | numbers] | length == 1' >/dev/null || {
  echo "::error::the replicas TLA the assembler emits does not render as a number"; exit 1;
}
rm "$work/tla-int.jsonnet"
echo "ok: replicas binds as a number"

echo "== assembler: a composed snippet renders its array and object values =="
expect="$work/tla-composed.expect.json"
check_composed() {
  jq -e --slurpfile e "$expect" '
    $e[0] as $e
    | ([.items[] | select(.kind == "Deployment")][0].spec.template.spec) as $pod
    | ($pod.containers[0]) as $c
    | $c.securityContext.capabilities.add == $e.capabilities
    and $pod.securityContext.supplementalGroups == $e.groups
    and (([$c.env[] | {(.name): .value}] | add) | contains($e.env))
    and $c.resources == $e.resources
    and ([.items[] | select(.kind == "Role")][0].rules) == $e.rules
    and ([.items[] | select(.kind == "NetworkPolicy")][0].spec.egress | map(.ports // [] | map(.port)) | flatten) == $e.ports'
}
jsonnet -J "$work/jpath" -J vendor "$work/tla-composed.jsonnet" | check_composed >/dev/null || {
  echo "::error::the composed snippet's defaults do not render the catalog's values"; exit 1;
}
bind=()
while IFS= read -r tla; do
  name="$(jq -r .name <<<"$tla")"
  value="$(jq -r .value <<<"$tla")"
  if [ "$(jq -r '.code // false' <<<"$tla")" = true ]; then bind+=(--tla-code "$name=$value"); else bind+=(--tla-str "$name=$value"); fi
done < <(yq -o=json -I=0 'select(.kind == "JsonnetSnippet" and .metadata.name == "accent-server") | .spec.tlas[]' "$work/tla-composed.yaml")
[ "${#bind[@]}" -eq 4 ] || { echo "::error::expected two TLAs in the composed wiring"; exit 1; }
jsonnet -J "$work/jpath" -J vendor "${bind[@]}" "$work/tla-composed.jsonnet" | check_composed >/dev/null || {
  echo "::error::the composed snippet's TLAs do not render the catalog's values"; exit 1;
}
rm "$work/tla-composed.jsonnet"
echo "ok: the composed snippet renders with its defaults and with its TLAs"

echo "== assembler: the JaaS wiring parses as YAML =="
for file in "$work"/*.yaml; do
  yq --exit-status 'true' "$file" >/dev/null || {
    echo "::error::${file##*/} does not parse as YAML"; exit 1;
  }
  echo "ok: ${file##*/} parses"
done

echo "assembler outputs parse for every representative workload"
