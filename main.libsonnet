// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// kurly — a bookstore of Kubernetes workload recipes, written in Jsonnet on
// top of k8s-libsonnet. Start from a kind (a base "default" for that shape),
// then add capabilities as composable `+` features; the visible fields of the
// result are the manifests.
//
//   kurly.http('tik', image)                 // the base
//   + kurly.args(['backend', '--config=…'])  // features, in any order
//   + kurly.store('/var/lib/tik', '1Gi')
//   + kurly.runAs(12345)
//   + kurly.expose.gateway(host, 'shared')   // exposure & security are features too
//
// A feature only ever contributes to the hidden `config`, so the manifests
// late-bind against the merged config regardless of compose order. Exposed as
// a JsonnetLibrary for JaaS: author a workload as `function(params) …` and
// JaaS feeds the parameters as TLAs.

// Builds one flat array from parts that may be null (dropped) or nested arrays
// (flattened in one level), so a caller assembles a set with conditionals and
// optional groups. `if cond then value` with no else is null when cond is
// false, so an unmet condition simply drops out.
local join(parts) =
  local flatten(acc, part) =
    if std.isArray(part) then acc + part else acc + [part];
  std.foldl(flatten, std.filter(function(part) part != null, parts), []);

// The manifests a value contributes to a `kind: List`, resolved by what the
// value IS: an array is flattened element-by-element; a null drops out; a bare
// manifest (a top-level `kind`) is taken as-is, and a nested `kind: List` is
// unwrapped to its items; any other object is a manifest BAG — a composed app,
// or a hand-authored workload's set — whose visible fields are its manifests
// (plus, for a composed app, its hidden owned ones). This is what lets `list`
// take a single app or a mixed set of apps, manifests, and sublists uniformly:
// a manifest carries a `kind`, a bag does not, so the two are told apart without
// a wrapper.
local itemsOf(value) =
  if value == null then []
  else if std.isArray(value) then std.flattenArrays([itemsOf(e) for e in value])
  else if std.objectHas(value, 'kind') then
    (if value.kind == 'List' then value.items else [value])
  else std.objectValues(value)
       + (if std.objectHasAll(value, 'ownedManifests') then value.ownedManifests else []);

{
  // Base kinds — each a `function(name, image)` (cron also takes a schedule).
  http: import './lib/http.libsonnet',
  worker: import './lib/worker.libsonnet',
  cron: import './lib/cron.libsonnet',
  daemon: import './lib/daemon.libsonnet',
  stateful: import './lib/stateful.libsonnet',
  job: import './lib/job.libsonnet',

  // Composable axes.
  expose: import './lib/expose.libsonnet',
  security: import './lib/security.libsonnet',
  network: import './lib/network.libsonnet',
  mesh: import './lib/mesh.libsonnet',
  backup: import './lib/backup.libsonnet',
  migrations: import './lib/migrations.libsonnet',

  // list renders manifests as a single `kind: List`, ready for
  // `kubectl apply --filename -` or as a JsonnetSnippet's published output. It
  // takes either ONE composed app, or an array assembling several — apps,
  // standalone manifests (a Certificate, an ExternalSecret, a denyAll policy),
  // sublists, and `if cond then …` entries that drop out when false:
  //
  //   kurly.list(server())                          // one app
  //   kurly.list([                                  // several, one List
  //     cnpg(name='app-db', database='app'),        // apps expand to their manifests
  //     server() + kurly.expose.gateway(host, 'shared'),
  //     kurly.certificate('app-tls', [host], 'letsencrypt-prod'),  // a bare manifest
  //     if withCache then valkey(name='app-cache'), // dropped when false
  //   ])
  //
  // An app's owned manifests (its store PVC, its config ConfigMap) ride along —
  // they are hidden fields, so std.objectValues skips them, and itemsOf appends
  // them.
  list(parts):: {
    apiVersion: 'v1',
    kind: 'List',
    items: itemsOf(parts),
  },

  // join builds one flat array from parts that may be null or nested arrays —
  // assemble the parts of a value (a set of args, a list of manifests) with
  // conditionals and optional groups:
  //
  //   kurly.join([
  //     alwaysThis,
  //     if enabled then optionalThis,   // dropped when `enabled` is false
  //     [aGroupOfThings],               // flattened in
  //   ])
  join(parts):: join(parts),

  // mirror points every image in already-rendered manifests at another
  // registry, for a cluster that pulls from a private one:
  //
  //   kurly.mirror('harbor.internal/dockerhub', kurly.list(app))
  //
  //   docker.io/valkey/valkey:9.0.3
  //     -> harbor.internal/dockerhub/valkey/valkey:9.0.3
  //
  // It rewrites the rendered output rather than the config on purpose, because
  // a workload's images are not all reachable from config. An initContainer's
  // spec is passed through verbatim, a sidecar can be grafted on with the raw
  // `+` escape hatch, and a custom resource's image is a field of someone
  // else's API — kurly.image() reaches none of them, so a config-level knob
  // would silently redirect the main container and leave the rest pulling from
  // the public internet. On a private-registry cluster that is not a partial
  // success: the pod does not start.
  //
  // Only the registry changes. Every image kurly renders is fully qualified
  // (docker.io/library/… , never library/…), so the registry is always the
  // first path segment and swapping it needs no reference parsing — the
  // repository, tag and digest are carried through untouched. `registry` may
  // itself carry a path (`harbor.internal/dockerhub`), which is what a
  // proxy-cache project wants.
  //
  // A transparent registry mirror configured on the nodes does this without
  // touching manifests at all, and is the better answer where it applies; this
  // is for a registry that renames the path, or an air-gapped copy.
  mirror(registry, manifests)::
    // Only `image` (containers, initContainers, sidecars, an ImageCatalog's
    // entries), `imageName` (a CNPG Cluster) and the mesh's proxy-image
    // annotation are rewritten. Rewriting every field that merely looks like an
    // image would reach into ConfigMap data and arbitrary CR fields that happen
    // to share a name.
    //
    // The annotation is here because the image it names is pulled by a container
    // that does not exist yet — the mesh injects it at admission, after this has
    // run. Leaving it out mirrors the workload onto the private registry and
    // leaves its sidecar reaching for the public internet, which on an
    // air-gapped cluster is not a partial success either: the pod does not start.
    local imageFields = ['image', 'imageName', 'sidecar.istio.io/proxyImage', 'config.linkerd.io/proxy-image'];
    local rewriteRef(ref) =
      local slash = std.findSubstr('/', ref);
      // A reference with no slash carries no registry to replace, so it is left
      // alone rather than guessed at.
      if std.length(slash) == 0 then ref
      else registry + std.substr(ref, slash[0], std.length(ref) - slash[0]);
    local walk(node) =
      if std.isObject(node) then {
        [k]:
          // A ConfigMap's or Secret's payload is opaque application data that
          // happens to sit in a Kubernetes object; a key called `image` in there
          // is the application's, not the kubelet's. Descending into it would
          // rewrite a config value the moment it contained a slash — and
          // kurly.config({ image: 'foo/bar' }) is an ordinary thing to write.
          if k == 'data' || k == 'stringData' then node[k]
          else if std.member(imageFields, k) && std.isString(node[k])
          then rewriteRef(node[k])
          else walk(node[k])
        for k in std.objectFields(node)
      }
      else if std.isArray(node) then [walk(item) for item in node]
      else node;
    walk(manifests),

  // externalSecret authors an External Secrets Operator (ESO) ExternalSecret —
  // the CR ESO reconciles INTO a Kubernetes Secret by pulling the values from an
  // external store (Vault, AWS/GCP Secrets Manager, …). kurly never mints key
  // material: every workload names the Secret it needs (imagePullSecrets, a
  // secretMount, a LokiStack's storage Secret) and authors none — a policy
  // invariant, not a convention (see policy/secret.rego). So ANY named Secret a
  // workload references can be filled by ESO instead of applied by hand:
  //
  //   kurly.externalSecret('loki-storage', { name: 'vault', kind: 'ClusterSecretStore' }, [
  //     { secretKey: 'access_key_id',     remoteRef: { key: 'loki/s3', property: 'access_key_id' } },
  //     { secretKey: 'access_key_secret', remoteRef: { key: 'loki/s3', property: 'access_key_secret' } },
  //   ])
  //
  // The target Secret takes the ExternalSecret's own name, so it matches the
  // name the workload parameter points at (storageSecret, …) with nothing to
  // wire up. secretStoreRef and the data entries pass through VERBATIM — kurly
  // does not model ESO's remoteRef schema (dataFrom, generators, template,
  // rewrites), which would drift against its API, the same restraint migrations()
  // takes with stageset Actions.
  externalSecret(name, secretStoreRef, data, refreshInterval='1h'):: {
    apiVersion: 'external-secrets.io/v1',
    kind: 'ExternalSecret',
    metadata: {
      name: name,
      labels: { 'app.kubernetes.io/managed-by': 'kurly' },
    },
    spec: {
      refreshInterval: refreshInterval,
      secretStoreRef: secretStoreRef,
      target: { name: name },
      data: data,
    },
  },

  // certificate authors a cert-manager Certificate — the CR cert-manager
  // reconciles INTO a TLS Secret by obtaining a certificate for `dnsNames` from an
  // issuer (Let's Encrypt, a private CA, …). It is the mint end of the same seam
  // externalSecret sits on: a workload names the tls Secret it terminates on
  // (kurly.expose's `tls`, keycloak's tlsSecret, …) and authors none, so this
  // fills that named Secret with a real, auto-renewed certificate:
  //
  //   kurly.certificate('storefront-tls', ['storefront.example.com'], 'letsencrypt-prod')
  //
  // The Certificate's `secretName` is the Secret cert-manager writes into, so it
  // defaults to the Certificate's own name — point a workload's tls parameter at
  // that same name and the two line up. issuerRef defaults to a ClusterIssuer (the
  // usual cluster-wide issuer); name a namespaced Issuer with issuerKind='Issuer'.
  // duration/renewBefore are dropped when null, leaving cert-manager's defaults.
  certificate(name, dnsNames, issuer, secretName=null, issuerKind='ClusterIssuer', duration=null, renewBefore=null):: {
    apiVersion: 'cert-manager.io/v1',
    kind: 'Certificate',
    metadata: {
      name: name,
      labels: { 'app.kubernetes.io/managed-by': 'kurly' },
    },
    spec: {
      secretName: (if secretName == null then name else secretName),
      issuerRef: { name: issuer, kind: issuerKind, group: 'cert-manager.io' },
      dnsNames: dnsNames,
    } + std.prune({ duration: duration, renewBefore: renewBefore }),
  },

  // limitRange authors a LimitRange — the namespace-scoped default that stops a
  // noisy neighbour before it starts. Every kurly workload already caps its own
  // memory, but a hand-applied pod (or a Deployment from outside kurly) can still
  // be BestEffort and eat a node; a LimitRange gives EVERY container in the
  // namespace a default request and a default LIMIT (so nothing runs uncapped),
  // and an optional per-container `max`. Drop it into a namespace once:
  //
  //   kurly.list([ kurly.limitRange(maxMemory='4Gi') ])
  //
  // `default*` are the limit/request a container inherits when it declares none;
  // `max*` reject a container asking for more. CPU carries only a default request
  // (no limit — a CPU limit throttles idle headroom, unlike memory). ephemeral-
  // storage is opt-in: set it to bound the node-disk vector too.
  limitRange(name='resource-defaults', defaultMemory='512Mi', requestMemory='128Mi', requestCpu='100m', maxMemory=null, defaultEphemeral=null, maxEphemeral=null):: {
    apiVersion: 'v1',
    kind: 'LimitRange',
    metadata: { name: name, labels: { 'app.kubernetes.io/managed-by': 'kurly' } },
    spec: {
      limits: [std.prune({
        type: 'Container',
        default: std.prune({ memory: defaultMemory, 'ephemeral-storage': defaultEphemeral }),
        defaultRequest: std.prune({ cpu: requestCpu, memory: requestMemory, 'ephemeral-storage': defaultEphemeral }),
        max: (
          if maxMemory == null && maxEphemeral == null then null
          else std.prune({ memory: maxMemory, 'ephemeral-storage': maxEphemeral })
        ),
      })],
    },
  },

  // resourceQuota authors a ResourceQuota — the namespace's total ceiling, so one
  // tenant namespace cannot starve the cluster no matter how many pods it runs.
  // It caps the SUM across the namespace (each field omitted when null): the
  // aggregate requests and limits, the ephemeral-storage requested, and the pod
  // count. A namespace with a requests quota needs every pod to declare requests —
  // pair it with a limitRange so kurly's (and everyone's) pods always do.
  //
  //   kurly.list([
  //     kurly.limitRange(),
  //     kurly.resourceQuota(requestsCpu='8', requestsMemory='16Gi', limitsMemory='24Gi', pods=50),
  //   ])
  resourceQuota(name='namespace-quota', requestsCpu=null, requestsMemory=null, limitsCpu=null, limitsMemory=null, requestsStorage=null, ephemeralStorage=null, pods=null):: {
    apiVersion: 'v1',
    kind: 'ResourceQuota',
    metadata: { name: name, labels: { 'app.kubernetes.io/managed-by': 'kurly' } },
    spec: {
      hard: std.prune({
        'requests.cpu': requestsCpu,
        'requests.memory': requestsMemory,
        'limits.cpu': limitsCpu,
        'limits.memory': limitsMemory,
        'requests.storage': requestsStorage,
        'requests.ephemeral-storage': ephemeralStorage,
        pods: (if pods == null then null else std.toString(pods)),
      }),
    },
  },

  // priorityClass authors a PriorityClass — the cluster-scoped tier that decides
  // who wins when a node runs short: under memory pressure the kubelet evicts the
  // LOWEST-priority pods first, and a pending high-priority pod can preempt lower
  // ones to schedule. It is the other half of noisy-neighbour control — limits cap
  // each pod, priority decides who survives contention. Create the tiers once, then
  // assign them per workload with kurly.priorityClassName:
  //
  //   kurly.list([ kurly.priorityClass('critical', 1000000),
  //                kurly.priorityClass('bulk', 100, preemptionPolicy='Never') ])
  //   // then, on a workload:  + kurly.priorityClassName('critical')
  //
  // `value` orders the tiers (higher wins). preemptionPolicy 'Never' lets a pod
  // wait for room rather than evicting others (a batch tier that must not disturb
  // serving pods). globalDefault applies the tier to every pod that names none —
  // at most one PriorityClass cluster-wide may set it.
  priorityClass(name, value, description=null, preemptionPolicy=null, globalDefault=false):: {
    apiVersion: 'scheduling.k8s.io/v1',
    kind: 'PriorityClass',
    metadata: { name: name, labels: { 'app.kubernetes.io/managed-by': 'kurly' } },
    value: value,
    globalDefault: globalDefault,
  } + std.prune({ description: description, preemptionPolicy: preemptionPolicy }),

  // production bundles the standard production concerns onto a composed app, so a
  // consumer — a self-service portal deploying one tenant — writes ONE call
  // instead of hand-assembling exposure + TLS + DNS + a firewall + a resource
  // tier every time. It returns the parts kurly.list renders: the app with those
  // features composed on, plus the cert-manager Certificate the exposure
  // terminates on when an issuer is named.
  //
  //   kurly.list(kurly.production(
  //     server(),
  //     // A string, or a list when a tenant brings a domain of their own: the
  //     // allocated name has to keep working, or the day their DNS breaks they
  //     // have no way in and it looks like the platform's fault.
  //     host=['tenant1.example.com', 'www.tenant1.com'], gateway='shared',
  //     tls='tenant1-tls', issuer='letsencrypt-prod',
  //     cpu='250m', memory='256Mi', replicas=2, priorityClassName='standard',
  //     allowFrom=[{ pods: { 'app.kubernetes.io/name': 'gateway' }, namespace: 'ingress' }],
  //   ))
  //
  // Each concern is applied only when asked for: no `host` skips exposure (a
  // worker/backend that only reaches out); cpu and memory go together, and one
  // without the other is refused, because reserve() makes memory both request
  // and limit and a lone cpu would still leave the default limit in place; no
  // `issuer` leaves the certificate to the operator; empty allow-lists skip the
  // NetworkPolicy. Exposure attaches an HTTPRoute to a shared `gateway`, or
  // generates a dedicated one with `gatewayClass`. The pieces are the same
  // composable features a consumer could apply by hand — this only spares the
  // portal from repeating the recipe per tenant, and it renders and tests like any
  // other composition.
  production(
    app,
    host=null,
    gateway=null,
    gatewayNamespace=null,
    sectionName=null,
    gatewayClass=null,
    gatewayAnnotations={},
    tls=null,
    issuer=null,
    issuerKind='ClusterIssuer',
    cpu=null,
    memory=null,
    allowFrom=[],
    allowTo=[],
    networkVariant='kubernetes',
    replicas=null,
    priorityClassName=null,
    pdb=null,
    spread=null,
    serviceMonitor=null,
    mesh=null,
    alerts=null,
    runbooks=null,
    drain=null,
    grace=null,
  )::
    // `replicas` is what the caller WANTS, and what the workload gets is what it
    // can actually run. A Deployment that owns a ReadWriteOnce claim cannot have
    // a second replica: the volume attaches to one node and every pod after the
    // first waits for it forever. Two-thirds of the catalogue is shaped that
    // way, so this is the common case, not an edge.
    //
    // It CLAMPS rather than refuses, so that one production profile can be
    // applied across a fleet without the caller having to know each workload's
    // storage topology — which is knowledge this library already has and the
    // caller would only be re-deriving. A portal that wants to explain why a
    // tenant's "make it highly available" did nothing reads `scaling.topology`
    // from the catalog, where the same fact is published per stage.
    //
    // A ReadWriteMany claim is not taken as permission either: the volume allows
    // concurrency, and whether the application survives it is a fact about the
    // application that nothing here knows.
    local singleWriter =
      std.objectHasAll(app, 'deployment')
      && std.length(std.get(app.config, 'stores', [])) > 0;
    local wantedReplicas = if singleWriter && replicas != null && replicas > 1 then 1 else replicas;
    // The same clamp applies to everything replicas would have justified. A
    // PodDisruptionBudget asking for two of a one-replica workload blocks every
    // node drain in the cluster, and spreading one pod across zones is a
    // constraint with nothing to constrain.
    local wantedPdb = if singleWriter && pdb != null && pdb > 1 then 1 else pdb;
    local wantedSpread = if singleWriter then null else spread;
    local exposed =
      if host == null then app
      else if gatewayClass != null then app + $.expose.ownGateway(host, gatewayClass, annotations=gatewayAnnotations, tls=tls)
      else app + $.expose.gateway(host, gateway, gatewayNamespace=gatewayNamespace, sectionName=sectionName);
    assert (cpu == null) == (memory == null) :
           'production: cpu and memory are set together (got cpu=%s, memory=%s)' % [cpu, memory];
    local composed =
      exposed
      + (if cpu == null || memory == null then {} else $.reserve(cpu, memory))
      + (if allowFrom == [] && allowTo == [] then {} else $.network[networkVariant](allowFrom=allowFrom, allowTo=allowTo))
      + (if wantedReplicas == null then {} else $.replicas(wantedReplicas))
      + (if priorityClassName == null then {} else $.priorityClassName(priorityClassName))
      // The rest of what an operator does before calling something production.
      // Each stays opt-in and null by default, for the reason the exposure is:
      // a default that fires on every workload is a default that is wrong on
      // some of them, and silently.
      //
      // pdb keeps a voluntary drain from taking the last pod. It is deliberately
      // NOT defaulted on: a PodDisruptionBudget with minAvailable=1 over a
      // single-replica workload blocks node drains outright, which turns every
      // cluster upgrade into a manual step.
      + (if wantedPdb == null then {} else $.pdb(minAvailable=wantedPdb))
      // spread takes a list of topology keys and asks the scheduler to even the
      // pods across each. Meaningless below two replicas, so it is the caller's
      // to pair with them.
      + (
        if wantedSpread == null then {} else $.topologySpread([
          {
            maxSkew: 1,
            topologyKey: key,
            whenUnsatisfiable: 'ScheduleAnyway',
            labelSelector: { matchLabels: { 'app.kubernetes.io/name': app.config.name } },
          }
          for key in (if std.isArray(wantedSpread) then wantedSpread else [wantedSpread])
        ])
      )
      + (if serviceMonitor == null then {} else $.serviceMonitor(port=serviceMonitor))
      + (if mesh == null then {} else $.mesh[mesh]())
      // `alerts` is the namespace the rules are scoped to — a rule left
      // unscoped matches this workload's name in every namespace, which is a
      // quieter mistake than it sounds.
      + (if alerts == null then {} else $.alerts(namespace=alerts, runbooks=runbooks))
      // Graceful shutdown, which only means anything for a workload behind a
      // Service: there is nothing to drain from a worker nobody routes to.
      + (if drain == null && grace == null then {} else $.shutdown(drain=drain, grace=grace));
    [composed]
    // The certificate covers every name the workload answers on: `host` takes a
    // string or a list, and a certificate naming only the first would leave the
    // rest served by a name the certificate does not cover.
    + (
      if issuer != null && tls != null
      then [$.certificate(tls, (if std.isArray(host) then host else [host]), issuer, issuerKind=issuerKind)]
      else []
    ),

  // A workload's stages are the ORDERED, GATED phases of installing ONE
  // application — apply a phase, wait for it to go healthy, then the next — not
  // environment tiers. Each stage is its OWN file under workloads/<name>/: a
  // `function(params)` returning a COMPOSABLE app (a base with defaults, no
  // exposure), which a consumer imports, adapts with `+` features, and renders
  // with kurly.list — one stage file maps to one stageset stage. Many workloads
  // need only ONE stage; do not manufacture ordering an application lacks.
  // (A PVC that binds WaitForFirstConsumer must ride with the pod that consumes
  // it, so it cannot be gated into a stage of its own.)
} + (import './lib/features.libsonnet')
