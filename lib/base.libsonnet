// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// The shared core of every kurly workload: a hidden config object and the
// manifest fields computed from it. A base kind (http/worker/cron/daemon)
// composes this; features (kurly.store, kurly.expose.gateway, …) are mixins
// merged on with `+`, each contributing to `config` so the computed manifests
// late-bind regardless of compose order. The visible fields of the result ARE
// the manifests.
local k = import './k.libsonnet';
local networkPolicy = import './networkpolicy.libsonnet';

// A volume name derived from a mount path or a Secret name: '/var/lib/tik' ->
// 'var-lib-tik'. The result is always a DNS-1123 label: every character a label
// may not carry (a dot in '/etc/clickhouse-server/users.d', an upper-case letter,
// an underscore) collapses to the same separator the path separator does, and
// leading/trailing separators are trimmed. A name that is already a label comes
// back unchanged. One that sanitises to nothing ('/') or past 63 characters gets
// a hash suffix of the UNSANITISED input, so inputs differing only in characters
// the sanitising erases ('/a.b', '/a-b') still differ wherever a suffix applies;
// where none does, the whole-set resolution in base.core keeps them apart.
local hashSuffix(raw) = std.substr(std.md5(raw), 0, 8);
local boundLabel(name, raw) =
  std.rstripChars(std.substr(name, 0, 54), '-') + '-' + hashSuffix(raw);
local volumeName(path) =
  local safe = 'abcdefghijklmnopqrstuvwxyz0123456789-';
  local sanitized = std.stripChars(std.join('', [
    local lower = std.asciiLower(c);
    if std.member(safe, lower) then lower else '-'
    for c in std.stringChars(path)
  ]), '-');
  if sanitized == '' then 'v-' + hashSuffix(path)
  else if std.length(sanitized) > 63 then boundLabel(sanitized, path)
  else sanitized;

// The volume name of the i-th store. The first keeps the historical 'store';
// additional ones are named after their mount path. Shared by the pod's mounts
// and a StatefulSet's volumeClaimTemplates, whose names are immutable PVC
// identity and must never drift from the mounts that reference them.
local storeVolumeName(i, mountPath) = if i == 0 then 'store' else volumeName(mountPath);

// Resolves the name of every pod volume from the whole set at once, so a volume
// of one source can never silently replace a volume of another. Each entry is
// { source, key, preferred, fixed, paths }: `preferred` is the name the volume
// would take alone, `fixed` marks the store and config volumes, whose names are
// PVC and ConfigMap identity and hand-written init mounts rely on. Entries are
// walked in an order that depends only on the set (never on compose order):
// store, config, secret, scratch, serviceAccountToken, hostPath, then by key. An
// entry whose preferred name is free keeps it, so a render without a collision
// names every volume exactly as it would alone. A colliding derived volume is
// renamed with a hash of its identity; two fixed volumes colliding fail the
// render, since renaming either would move a claim.
local sourceRank = { store: 0, config: 1, secret: 2, scratch: 3, serviceAccountToken: 4, hostPath: 5 };
local resolveVolumeNames(entries) =
  local id(e) = e.source + ':' + e.key;
  local sorted = std.sort(entries, function(e) '%d:%s' % [sourceRank[e.source], e.key]);
  local walked = std.foldl(
    function(acc, e)
      if !std.objectHas(acc.taken, e.preferred) then
        acc { taken+: { [e.preferred]: e }, names+: { [id(e)]: e.preferred } }
      else if e.fixed then
        error 'kurly: the volumes for %s and %s would both be named %s; give one of them a different mount path'
              % [std.join(', ', acc.taken[e.preferred].paths), std.join(', ', e.paths), e.preferred]
      else
        local renamed = boundLabel(e.preferred, id(e));
        acc { taken+: { [renamed]: e }, names+: { [id(e)]: renamed } },
    sorted,
    { taken: {}, names: {} }
  );
  local names = std.objectValues(walked.names);
  assert std.length(std.set(names)) == std.length(names) : 'kurly: volume names collide after resolution: %s' % [names];
  walked.names;

// The PersistentVolumeClaim backing a store, and the ConfigMap holding a
// workload's config files, are written as plain manifests (like the expose
// recipes) so the render-time dependency closure stays at k8s-libsonnet alone.
// The annotations a store's PVC carries. Several CSI drivers are configured
// through PVC annotations and nothing else, so dropping them does not degrade a
// volume — it provisions a different one.
local storeAnnotations(spec) = if spec.annotations == {} then {} else { annotations: spec.annotations };

// A backup scheme's marker belongs on the CLAIM, because that is the object the
// operator selects on. It is merged UNDER the store's own annotations, so a
// consumer who set the same key by hand keeps their value.
local claimAnnotations(spec, backup) =
  local extra = if backup == null then {} else backup.claimAnnotations;
  local merged = extra + spec.annotations;
  if merged == {} then {} else { annotations: merged };

local pvcManifest(name, spec, labels, backup=null) = {
  apiVersion: 'v1',
  kind: 'PersistentVolumeClaim',
  metadata: { name: name, labels: labels } + claimAnnotations(spec, backup),
  spec: {
          accessModes: spec.accessModes,
          resources: { requests: { storage: spec.size } },
        } + (if spec.storageClass == null then {} else { storageClassName: spec.storageClass })
        + (if spec.selector == {} then {} else { selector: spec.selector }),
};

local configMapManifest(name, files, labels) = {
  apiVersion: 'v1',
  kind: 'ConfigMap',
  metadata: { name: name, labels: labels },
  data: files,
};

// The owned manifests a feature can add beyond the pod controller — each written
// as a plain manifest (like the PVC/ConfigMap above and the expose recipes) so
// the render-time dependency closure stays at k8s-libsonnet alone, and so CRD
// kinds k8s-libsonnet does not model (ServiceMonitor) render the same way. Each
// selects the workload's own pods by its stable selectorLabels.
local pdbManifest(name, spec, selectorLabels, labels) = std.prune({
  apiVersion: 'policy/v1',
  kind: 'PodDisruptionBudget',
  metadata: { name: name, labels: labels },
  spec: {
    selector: { matchLabels: selectorLabels },
    minAvailable: spec.minAvailable,
    maxUnavailable: spec.maxUnavailable,
  },
});

local hpaManifest(name, spec, labels) = {
  apiVersion: 'autoscaling/v2',
  kind: 'HorizontalPodAutoscaler',
  metadata: { name: name, labels: labels },
  spec: {
    scaleTargetRef: { apiVersion: 'apps/v1', kind: 'Deployment', name: name },
    minReplicas: spec.minReplicas,
    maxReplicas: spec.maxReplicas,
    metrics:
      local utilization(resource, target) =
        { type: 'Resource', resource: { name: resource, target: { type: 'Utilization', averageUtilization: target } } };
      (if spec.targetCPU == null then [] else [utilization('cpu', spec.targetCPU)])
      + (if spec.targetMemory == null then [] else [utilization('memory', spec.targetMemory)]),
  },
};

// A headless Service (clusterIP: None) selecting the workload's pods, for
// peer discovery by DNS. publishNotReadyAddresses lists pods before they are
// Ready, so peers stay discoverable across a rollout.
local headlessServiceManifest(name, spec, selectorLabels, labels, ipFamilies) = {
  apiVersion: 'v1',
  kind: 'Service',
  metadata: { name: name + '-headless', labels: labels },
  spec: std.prune({
    clusterIP: 'None',
    selector: selectorLabels,
    publishNotReadyAddresses: (if spec.publishNotReadyAddresses then true else null),
    ports: (if spec.port == null then null else [{ name: 'tcp', port: spec.port, targetPort: spec.port }]),
  }) + ipFamilies,
};

// The alerting rules a workload can have written FOR it, and the reason this
// belongs in a library rather than in a copied YAML file: the PromQL is the easy
// half. The hard half is binding it to the right series — this controller's
// name, this container's name, this claim's name — and getting one selector
// wrong yields a rule that is syntactically perfect, evaluates forever, and
// never fires. kurly named every one of those objects, so it can bind them.
//
// Two rules are followed throughout:
//
// NEVER EMIT AN ALERT THAT CANNOT FIRE. No memory-pressure rule without a memory
// limit to breach, no storage rule without a claim to fill. A rule that cannot
// fire is worse than no rule: it reads as coverage on a dashboard and is not.
//
// NO THRESHOLDS THAT ARE REALLY SLOs. `for` and the percentages are arguments,
// because how long a workload may be down before somebody is woken is a decision
// about that workload's importance to its owner, which nothing here knows.
local alertRules(name, spec, controllerKind, containerName, claimSelectors, hasMemoryLimit) =
  // The workload's own pods, however the metric names them. kube-state-metrics
  // and cAdvisor disagree about which label carries the identity, so each rule
  // uses the one its own metric actually has.
  local sel(inner) = if spec.namespace == null then inner else 'namespace="%s", %s' % [spec.namespace, inner];
  local book(path) =
    (if spec.runbooks == null then {} else { runbook_url: spec.runbooks + path })
    + { runbook: 'bb ' + path };
  local rule(alertName, expr, summary, path) = {
    alert: alertName,
    expr: expr,
    'for': spec['for'],
    labels: { severity: spec.severity } + spec.labels,
    annotations: { summary: summary } + book(path) + spec.annotations,
  };
  // Ready replicas below desired. The metric pair differs per controller, so a
  // rule is emitted only for the kinds where the pair exists — a Job has no
  // notion of "fewer ready than desired" and gets none.
  local availability =
    if !spec.unavailable then []
    else if controllerKind == 'Deployment' then [rule(
      '%sUnavailable' % name,
      'kube_deployment_status_replicas_ready{%s} < kube_deployment_spec_replicas{%s}'
      % [sel('deployment="%s"' % name), sel('deployment="%s"' % name)],
      '%s has fewer ready replicas than it wants' % name,
      'runbooks/detectives/workloads.clj',
    )]
    else if controllerKind == 'StatefulSet' then [rule(
      '%sUnavailable' % name,
      'kube_statefulset_status_replicas_ready{%s} < kube_statefulset_replicas{%s}'
      % [sel('statefulset="%s"' % name), sel('statefulset="%s"' % name)],
      '%s has fewer ready replicas than it wants' % name,
      'runbooks/detectives/workloads.clj',
    )]
    else if controllerKind == 'DaemonSet' then [rule(
      '%sNotOnEveryNode' % name,
      'kube_daemonset_status_number_ready{%s} < kube_daemonset_status_desired_number_scheduled{%s}'
      % [sel('daemonset="%s"' % name), sel('daemonset="%s"' % name)],
      '%s is not ready on every node it is scheduled to' % name,
      'runbooks/detectives/workloads.clj',
    )]
    else [];
  local crash =
    if !spec.crashLooping then []
    else [rule(
      '%sCrashLooping' % name,
      'increase(kube_pod_container_status_restarts_total{%s}[15m]) > 0'
      % sel('container="%s"' % containerName),
      '%s is restarting repeatedly' % name,
      'runbooks/detectives/pods.clj',
    )];
  // One rule per claim, named after it, so an alert says which volume is full
  // rather than that one of them is. The book here FIXES rather than diagnoses.
  // A StatefulSet's storage is a volumeClaimTemplate, so Kubernetes names the
  // real claims `<template>-<set>-<ordinal>` at scale-out time and no exact
  // selector can name them. Each claim therefore arrives as a SELECTOR — exact
  // where kurly owns the PVC, a pattern where the set generates them — because a
  // rule matching a claim that will never exist is the failure this whole file
  // is written to avoid.
  local storage =
    if spec.storageFull == null then []
    else [
      rule(
        '%sStorageFilling' % name,
        'kubelet_volume_stats_available_bytes{%s} / kubelet_volume_stats_capacity_bytes{%s} * 100 < %s'
        % [sel(c.selector), sel(c.selector), 100 - spec.storageFull],
        '%s is over %s%% full' % [c.label, spec.storageFull],
        'runbooks/kubernetes/statefulsets/enlarge_volumes.clj',
      )
      for c in claimSelectors
    ];
  // Only where a limit exists to be measured against: without one the
  // denominator is zero and the rule is decoration.
  local memory =
    if spec.memoryPressure == null || !hasMemoryLimit then []
    else [rule(
      '%sMemoryPressure' % name,
      'container_memory_working_set_bytes{%s} / container_spec_memory_limit_bytes{%s} * 100 > %s'
      % [sel('container="%s"' % containerName), sel('container="%s"' % containerName), spec.memoryPressure],
      '%s is close to its memory limit and will be OOM-killed' % name,
      'runbooks/detectives/workloads.clj',
    )];
  availability + crash + storage + memory + spec.rules;

// One ReplicationSource per volume, because that is what VolSync's schema is:
// sourcePVC names exactly one claim. A workload with two volumes that emitted
// one source would back up one of them and say it was covered.
local replicationSourceManifest(name, claim, spec, labels) = {
  apiVersion: 'volsync.backube/v1alpha1',
  kind: 'ReplicationSource',
  metadata: { name: claim + '-backup', labels: labels },
  spec: std.prune({
    sourcePVC: claim,
    trigger:
      if spec.manual != null then { manual: spec.manual }
      else if spec.schedule != null then { schedule: spec.schedule }
      else null,
    restic: std.prune({
      repository: spec.repository,
      copyMethod: spec.copyMethod,
      retain: (if spec.retain == {} then null else spec.retain),
      pruneIntervalDays: spec.pruneIntervalDays,
      cacheCapacity: spec.cacheCapacity,
      storageClassName: spec.storageClassName,
      volumeSnapshotClassName: spec.volumeSnapshotClassName,
    }) + spec.restic,
  }),
};

local prometheusRuleManifest(name, rules, labels) = {
  apiVersion: 'monitoring.coreos.com/v1',
  kind: 'PrometheusRule',
  metadata: { name: name, labels: labels },
  spec: { groups: [{ name: name, rules: rules }] },
};

local serviceMonitorManifest(name, spec, selectorLabels, labels) = {
  apiVersion: 'monitoring.coreos.com/v1',
  kind: 'ServiceMonitor',
  metadata: { name: name, labels: labels },
  spec: {
    selector: { matchLabels: selectorLabels },
    endpoints: [std.prune({ port: spec.port, path: spec.path, interval: spec.interval })],
  },
};

// The ServiceAccount kurly mints for a workload's own identity, named after the
// workload. Every pod runs under a dedicated, non-default account so it never
// falls back to `default` — a bare identity even when the workload holds no RBAC.
// The token rides along only when the workload actually reaches the apiserver
// (mountToken); an identity-only account keeps automount off, so the pod carries
// no credential it never uses.
local serviceAccountManifest(name, labels, annotations, mountToken) = {
  apiVersion: 'v1',
  kind: 'ServiceAccount',
  metadata: { name: name, labels: labels }
            + (if annotations == {} then {} else { annotations: annotations }),
  automountServiceAccountToken: mountToken,
};

// A namespaced Role and the RoleBinding tying it to the identity the pod runs
// under. Minted only when a workload holds RBAC rules (an explicit rbac() or a
// capability's requiredRbac).
//
// The binding follows the RESOLVED account rather than the workload's name: a
// consumer who brings their own ServiceAccount is usually doing it to carry an
// annotation kurly cannot know — an IRSA role ARN, a GKE or Azure workload
// identity — and a grant bound to some other account would leave the pod without
// the rules the workload needs.
local roleManifests(name, rules, labels, account) = [
  { apiVersion: 'rbac.authorization.k8s.io/v1', kind: 'Role', metadata: { name: name, labels: labels }, rules: rules },
  {
    apiVersion: 'rbac.authorization.k8s.io/v1',
    kind: 'RoleBinding',
    metadata: { name: name, labels: labels },
    roleRef: { apiGroup: 'rbac.authorization.k8s.io', kind: 'Role', name: name },
    subjects: [{ kind: 'ServiceAccount', name: account }],
  },
];

// The cluster-wide counterpart. The BINDING NAMES THE NAMESPACE, which a
// RoleBinding does not have to: a ClusterRoleBinding's subject is not resolved
// against the object's own namespace, because the binding has none — a subject
// without one silently grants nothing, or worse, matches an account of the same
// name in whichever namespace the apiserver defaults to. `namespace` is
// therefore required rather than optional, and kurly takes it from the render
// rather than guessing.
//
// The objects are named `<workload>-<namespace>` rather than after the workload
// alone. Cluster-scoped names are global: two tenants each deploying the same
// workload would otherwise write to one ClusterRole, and the second apply would
// silently take the first one's grant away.
local clusterRoleManifests(name, namespace, rules, labels, account) =
  local objectName = name + '-' + namespace;
  [
    { apiVersion: 'rbac.authorization.k8s.io/v1', kind: 'ClusterRole', metadata: { name: objectName, labels: labels }, rules: rules },
    {
      apiVersion: 'rbac.authorization.k8s.io/v1',
      kind: 'ClusterRoleBinding',
      metadata: { name: objectName, labels: labels },
      roleRef: { apiGroup: 'rbac.authorization.k8s.io', kind: 'ClusterRole', name: objectName },
      subjects: [{ kind: 'ServiceAccount', name: account, namespace: namespace }],
    },
  ];

// Keeps the LAST entry per key, dropping earlier ones — the list form of kurly's
// late binding, where a later compose wins. Kubernetes constrains these lists
// itself (a pod's volumes are unique by name, a container's mounts unique by
// mountPath), so without this a consumer re-declaring a mount the workload
// already has produces a duplicate the apiserver rejects outright, with no way
// to adapt it short of forking the recipe.
local dedupeLast(items, key) =
  local n = std.length(items);
  [
    items[i]
    for i in std.range(0, n - 1)
    if !std.member([key(items[j]) for j in std.range(i + 1, n - 1)], key(items[i]))
  ];

// The exclusion groups a config has composed conflicting members into: a map
// of group name -> the feature names that claimed it. A group with more than
// one distinct member is a composition error (e.g. two exposure recipes).
local exclusionConflicts(exclusive) = [
  group
  for group in std.objectFields(exclusive)
  if std.length(std.set(exclusive[group])) > 1
];

{
  // Exposed so the StatefulSet path renders a store's PVC metadata by the same
  // rule as the Deployment path — the two drifted, and the annotations silently
  // stopped at the volumeClaimTemplate. storeVolumeName is exposed for the same
  // reason: the StatefulSet names each volumeClaimTemplate by the same rule the
  // pod's store volume is named, so mounts and templates stay in lockstep.
  storeAnnotations:: storeAnnotations,
  volumeName:: volumeName,
  storeVolumeName:: storeVolumeName,

  // core carries everything common to all workload kinds.
  core(name, image):: {
    // Late-bound handle on the composed app object, for fields whose value is
    // a nested object literal (where a bare `self` would bind to the literal).
    local this = self,

    // A feature that must not co-occur with another adds its name under a
    // shared group here (config+:: { exclusive+: { exposure+: ['gateway'] } });
    // composing a second member of the same group fails the render below.
    assert exclusionConflicts(this.config.exclusive) == [] :
           'kurly: conflicting features composed — only one member of each exclusive group is allowed. Conflicts: '
           + std.join('; ', [
      group + ' (' + std.join(' + ', this.config.exclusive[group]) + ')'
      for group in exclusionConflicts(this.config.exclusive)
    ]),

    // Asking for uid 0 while promising the kubelet a non-root user is a pod that
    // never starts: admission accepts it and the kubelet then refuses the
    // container with "has runAsNonRoot and image will run as root". The two knobs
    // are set by different features (runAs and the security profiles), so the
    // contradiction usually arrives by composition rather than on purpose —
    // which is why it is asserted here, against the MERGED config, rather than
    // in whichever feature was written last.
    assert !(this.config.runAsNonRoot && this.config.runAsUser == 0) :
           'kurly: runAsUser 0 contradicts runAsNonRoot — the kubelet refuses the container before it starts. '
           + 'Run as a non-zero uid, or compose kurly.rootUser() (or kurly.security.baseline/privileged) to drop the non-root requirement.',

    config:: {
      name: name,
      image: image,
      port: null,
      command: [],
      args: [],
      env: {},
      // Environment variables whose value comes from the pod's own metadata
      // rather than from a literal — the only way a container learns its own
      // name, namespace or node, and the only way a StatefulSet member can
      // advertise the address its peers reach it at.
      envFields: [],  // [ { name, fieldPath }, … ]
      // Environment variables whose value is ONE key of an existing Secret, for
      // an application that reads a credential from a fixed variable name the
      // Secret's own keys do not match (envFrom would need them to).
      envSecretKeys: [],  // [ { name, secretName, key, optional }, … ]
      // envFrom sources — Secret/ConfigMap references whose keys become container
      // environment variables, for apps that read their configuration (secrets
      // included) from the environment rather than files or explicit env().
      envFrom: [],
      // The workload version, stamped as app.kubernetes.io/version. Left null
      // by default; a workload sets it from its `version` constant (which the
      // release pipeline rewrites from 'dev' to the calver).
      version: null,
      labels: {},
      annotations: {},
      // A default memory LIMIT (not just a request) so a workload that leaks or
      // bursts is OOM-capped to its own pod rather than pushing its node into
      // memory pressure and getting its neighbours evicted — a workload firewalls
      // its blast radius by default. CPU carries no limit on purpose: a CPU limit
      // throttles even idle headroom, while the request already splits CPU fairly
      // under contention. A workload with a heavier footprint raises the limit
      // through kurly.resources (which merges, keeping these requests).
      resources: { requests: { cpu: '100m', memory: '128Mi' }, limits: { memory: '512Mi' } },
      // The Service in front of the workload. Its port is the contract with
      // clients; its type and annotations are the cluster's business — a cloud
      // load balancer is configured through Service ANNOTATIONS and nothing
      // else, and those keys differ per provider, so a Service that cannot be
      // annotated cannot be a working LoadBalancer anywhere.
      servicePort: 80,
      serviceType: null,
      serviceAnnotations: {},
      // Ports beside the primary `http` one, for workloads that listen on more
      // than one (a mail server's SMTP + web UI, a game server's TCP + UDP). Each
      // entry is { name, containerPort, servicePort, protocol, appProtocol,
      // expose }; the name is the shared identity of the container port and its
      // Service port (targetPort references it by name). expose=false keeps a port
      // on the pod but off the Service (a metrics port scraped via a PodMonitor).
      // Empty by default, so a single-port workload renders exactly as before.
      extraPorts: [],
      // Which IP families a Service asks for. A cluster is single-stack IPv4,
      // single-stack IPv6, or dual-stack, and a Service that pins the wrong one
      // is rejected — so kurly names none and lets the cluster's default stand
      // unless a consumer says otherwise.
      ipFamilies: [],
      ipFamilyPolicy: null,
      serviceAccountName: null,
      // Annotations for the ServiceAccount kurly mints — where cloud workload
      // identity is wired (eks.amazonaws.com/role-arn, iam.gke.io/…). Ignored
      // when the consumer brings their own account, which is theirs to annotate.
      serviceAccountAnnotations: {},
      probePath: null,
      // Probes and container lifecycle. probePath renders the default http
      // readiness+liveness probes; readinessProbe/livenessProbe are full probe
      // specs (exec, tcpSocket, …) that override it when set. lifecycle carries
      // postStart/preStop handlers, initContainers a list of extra containers
      // that run before the main one — all passed through verbatim.
      readinessProbe: null,
      livenessProbe: null,
      startupProbe: null,
      lifecycle: {},
      initContainers: [],
      // Extra containers beside the workload's own. Like initContainers they are
      // passed through, but both inherit containerSecurity first.
      sidecars: [],
      terminationGracePeriodSeconds: null,
      // A headless Service ({ port, publishNotReadyAddresses }) selecting the
      // workload's pods, for peer discovery by DNS (clusterIP: None).
      headlessService: null,
      // Whether the kind's OWN Service lists pods before they are Ready. A
      // clustering member discovers its peers through DNS while it is still
      // forming the cluster it needs in order to become Ready, so a Service that
      // waits for readiness resolves to nothing and the cluster never forms.
      publishNotReadyAddresses: false,
      // RollingUpdate tuning ({ maxSurge, maxUnavailable }); with strategy
      // 'RollingUpdate' it lets a new pod surge alongside the old.
      rollingUpdate: null,
      // Exclusion-group membership (group name -> [feature names]); asserted above.
      exclusive: {},
      // Storage and mounts. A workload has at most one store (its owned PVC)
      // and one config bundle (its owned ConfigMap); secret mounts and scratch
      // volumes are lists because a workload may need several of each. Every
      // slot is empty by default, so a stateless workload renders exactly as a
      // bare kind. Names: the store's PVC is `<name>-store`, the config's
      // ConfigMap is `<name>-config`; in-pod volume names derive from the mount
      // path (secret volumes from the Secret name).
      stores: [],  // [{ mountPath, size, accessModes, storageClass, selector, annotations }] — one PVC each
      configFiles: null,  // { mountPath, files, subPath }
      secretMounts: [],  // [{ secretName, mountPath, readOnly, optional, defaultMode, subPath }]
      serviceAccountTokens: [],  // [{ mountPath, audience, expirationSeconds, path }]
      scratch: [],  // [{ mountPath, sizeLimit }]
      // Deployment update strategy ('Recreate' for a single-writer workload on
      // a ReadWriteOnce store, where a rolling update would deadlock on the
      // volume). null leaves the Kubernetes default (RollingUpdate).
      strategy: null,
      // Pod scheduling. Each is passed to the pod template verbatim (kurly does
      // not model the Kubernetes schema, which would drift): a node-label map, a
      // toleration list, a topology-spread-constraint list, and an affinity
      // object. Empty slots render nothing, so a workload with no scheduling
      // constraints is untouched.
      nodeSelector: {},
      tolerations: [],
      topologySpread: [],
      affinity: {},
      // Pod-template extras. podLabels/podAnnotations land on the pod template
      // ONLY (never the workload metadata, never the selector) — for network
      // policies, log collection, sidecar injection. imagePullSecrets and
      // priorityClassName go on the pod spec. Empty slots render nothing.
      podLabels: {},
      podAnnotations: {},
      imagePullSecrets: [],
      priorityClassName: null,
      // The sandbox a cluster runs pods under (gVisor, Kata). Which classes
      // exist, and whether any is required, is the cluster's business — a
      // workload that cannot name one cannot run where sandboxing is mandatory.
      runtimeClassName: null,
      // Pod name-resolution overrides, each omitted when unset. dnsPolicy picks
      // the resolver source (e.g. 'None' to take resolv.conf entirely from
      // dnsConfig); dnsConfig adds nameservers/searches/options; hostAliases
      // writes extra /etc/hosts lines for names no DNS serves.
      dnsPolicy: null,
      dnsConfig: null,  // { nameservers, searches, options }
      hostAliases: [],  // [ { ip, hostnames }, … ]
      // null keeps the Kubernetes default (service-link env injection on); false
      // suppresses the legacy {SVCNAME}_SERVICE_* env vars that collide with apps
      // reading their own NAME-prefixed env as configuration.
      enableServiceLinks: null,
      // Owned manifests a feature adds beyond the pod controller (null/absent by
      // default). rbac additionally makes the pod run under the ServiceAccount it
      // creates (podServiceAccount below).
      pdb: null,  // { minAvailable, maxUnavailable }
      hpa: null,  // { minReplicas, maxReplicas, targetCPU, targetMemory }
      networkPolicy: null,  // { variant, allowFrom, allowTo, ingress, egress, policyTypes, extraSpec } — see kurly.network
      // { variant, inject, injectAnnotations, mtls, peerAuthentication } — see
      // kurly.mesh. Null renders nothing: a workload outside a mesh must not
      // carry a policy that only means something inside one.
      mesh: null,
      // { variant, repository, schedule, retain, claimAnnotations, … } — see
      // kurly.backup. Null renders nothing and marks nothing: a workload nobody
      // decided about must not look like one somebody excluded.
      backup: null,
      // { for, severity, labels, annotations, runbooks, unavailable,
      //   crashLooping, storageFull, memoryPressure, rules } — see kurly.alerts
      alerts: null,
      serviceMonitor: null,  // { port, path, interval }
      rbac: null,  // { rules }
      // A CLUSTER-WIDE grant, for a workload that reads or acts on objects in
      // every namespace: an admission controller, a node agent, a dashboard, a
      // scale-to-zero proxy. Kept apart from `rbac` because the two are not
      // degrees of the same thing — a Role is scoped to the tenant that owns the
      // workload, and a ClusterRole is a decision about the cluster, which is
      // exactly the kind of fact `clusterScoped` publishes so a consumer can
      // refuse it.
      clusterRbac: null,  // { rules }
      // The namespace a cluster-wide binding's subject lives in. Accumulated
      // rather than assigned, so two features that both need a cluster grant are
      // caught disagreeing instead of one silently winning.
      clusterRbacNamespaces: [],  // [ 'namespace', … ]
      // Cross-cutting requirements a capability declares so the manifest that
      // owns the concern honors them without the capabilities reaching into each
      // other — they meet here in config. requiredRbac accumulates Role rules the
      // rbac manifests union in (so a feature's grant survives a consumer's own
      // rbac()); requiredEgress accumulates NetworkPolicy egress rules the policy
      // manifest always allows (so a consumer's networkPolicy() cannot cut off a
      // sidecar's apiserver access). A non-empty requiredRbac also mints the
      // ServiceAccount even when the consumer never calls rbac().
      requiredRbac: [],  // [ {apiGroups, resources, verbs}, … ]
      requiredClusterRbac: [],  // [ {apiGroups, resources, verbs}, … ]
      requiredEgress: [],  // [ egress rule, … ]
      // Host access. Each of these takes the workload out of the isolation a pod
      // normally has, so each is off by default and named for what it opens:
      // hostNetwork puts the pod on the node's network stack (its ports ARE node
      // ports and there is no Service in the path), hostPID and hostIPC drop the
      // walls around the node's processes and shared memory, and hostPaths mounts
      // directories from the node itself.
      hostNetwork: false,
      hostPID: false,
      hostIPC: false,
      hostPaths: [],  // [ { mountPath, path, type, readOnly }, … ]
      // Security knobs, defaulting to the Pod Security Standards `restricted`
      // profile plus extra hardening (read-only root filesystem, user
      // namespaces). Feature functions relax them (one knob, or a whole profile
      // via kurly.security.*). A relaxed knob omits its field from the manifest
      // rather than writing the Kubernetes default explicitly.
      runAsNonRoot: true,
      runAsUser: null,
      runAsGroup: null,
      fsGroup: null,
      // Extra group memberships every container in the pod carries, on top of
      // its primary group — how a pod reaches storage owned by a fixed GID it
      // does not run as (a shared NFS/CephFS export). Empty by default.
      supplementalGroups: [],
      seccompProfile: 'RuntimeDefault',
      allowPrivilegeEscalation: false,
      dropAllCapabilities: true,
      addCapabilities: [],  // named capabilities granted back on top of the drop
      readOnlyRootFilesystem: true,
      hostUsers: false,
      // The one knob that is not a knob: `privileged` does not relax a control,
      // it removes the container's isolation entirely — every capability, every
      // device, and the ability to reconfigure the node. It is here because some
      // software genuinely cannot do its job without it (a CNI, a runtime
      // security agent reading kernel events), and the honest way to package
      // those is to say so where a consumer can see it rather than to leave them
      // outside the library.
      privileged: false,
    },

    // Selector labels feed immutable matchLabels fields, so they stay minimal
    // and stable — user labels must never leak in here.
    selectorLabels:: { 'app.kubernetes.io/name': this.config.name },

    // `app.kubernetes.io/version` is the APPLICATION's version by Kubernetes
    // convention — what the container actually runs — so it comes from the image
    // reference's tag. kurly's own packaging version is a different fact and gets
    // its own label; putting kurly's calver under the well-known key told every
    // consumer that 2FAuth 8.0.1 was version "2026.7.29".
    //
    // The tag is the last colon-separated segment of the reference with any
    // digest stripped, and only when that segment is not part of the path — a
    // registry with a port (`registry:5000/app`) has a colon and no tag, and a
    // reference pinned by digest alone has none either. No tag, no claim.
    local imageTag =
      local ref = this.config.image;
      local withoutDigest = std.split(ref, '@')[0];
      local parts = std.split(withoutDigest, ':');
      local last = parts[std.length(parts) - 1];
      if std.length(parts) > 1 && std.length(std.findSubstr('/', last)) == 0 then last else null,

    labels:: self.selectorLabels {
      'app.kubernetes.io/managed-by': 'kurly',
    } + (
      if imageTag == null then {} else { 'app.kubernetes.io/version': imageTag }
    ) + (
      if this.config.version == null
      then {}
      else { 'kurly.metio.wtf/version': this.config.version }
    ) + self.config.labels,

    // The volume/mount plumbing, computed once from config so the container
    // (mounts) and the pod template (volumes) stay in lockstep, and the owned
    // PVC/ConfigMap surface as manifests. Every source contributes a matching
    // (volume, mount) pair keyed on a name resolveVolumeNames chose from the
    // whole set, so no source can replace another's volume by sharing its name.
    // A workload may compose kurly.store more than once — a distinct PVC per mount.
    // The FIRST store keeps the historical names (volume 'store', PVC '<name>-store')
    // so existing single-store workloads render byte-identically; additional stores
    // are named after their mount path, both for the volume and the PVC.
    local storeName = this.config.name + '-store',
    local storeVol(i, s) = storeVolumeName(i, s.mountPath),
    local storePvc(i, s) = this.config.name + '-' + storeVol(i, s),
    local storeIndexes = std.range(0, std.length(this.config.stores) - 1),
    local configName = this.config.name + '-config',

    // Within a source a volume is unique per key — one per Secret, one per mount
    // path — so re-declaring one overrides it and one Secret at two paths stays
    // one volume.
    local secretsU = dedupeLast(this.config.secretMounts, function(m) m.secretName),
    local scratchU = dedupeLast(this.config.scratch, function(s) s.mountPath),
    local tokensU = dedupeLast(this.config.serviceAccountTokens, function(t) t.mountPath),
    local hostPathsU = dedupeLast(this.config.hostPaths, function(h) h.mountPath),
    local resolved = resolveVolumeNames(
      [
        { source: 'store', key: '%d' % i, preferred: storeVol(i, this.config.stores[i]), fixed: true, paths: [this.config.stores[i].mountPath] }
        for i in storeIndexes
      ]
      + (
        if this.config.configFiles == null then []
        else [{ source: 'config', key: 'config', preferred: 'config', fixed: true, paths: [this.config.configFiles.mountPath] }]
      )
      + [
        {
          source: 'secret',
          key: s.secretName,
          preferred: volumeName(s.secretName),
          fixed: false,
          paths: [m.mountPath for m in this.config.secretMounts if m.secretName == s.secretName],
        }
        for s in secretsU
      ]
      + [{ source: 'scratch', key: s.mountPath, preferred: volumeName(s.mountPath), fixed: false, paths: [s.mountPath] } for s in scratchU]
      + [{ source: 'serviceAccountToken', key: t.mountPath, preferred: volumeName(t.mountPath), fixed: false, paths: [t.mountPath] } for t in tokensU]
      + [{ source: 'hostPath', key: h.mountPath, preferred: volumeName(h.mountPath), fixed: false, paths: [h.mountPath] } for h in hostPathsU]
    ),
    local nameOf(source, key) = resolved[source + ':' + key],

    // The resolved name of every volume kurly derives, for a stage whose init
    // container or sidecar mounts one of the workload's own volumes by hand:
    // `app.volumeNames.secret[secretName]` names the Secret's volume exactly as
    // the pod does, whatever the Secret is called and whatever it sits beside.
    volumeNames:: {
      store: [nameOf('store', '%d' % i) for i in storeIndexes],
      config: if this.config.configFiles == null then null else nameOf('config', 'config'),
      secret: { [s.secretName]: nameOf('secret', s.secretName) for s in secretsU },
      scratch: { [s.mountPath]: nameOf('scratch', s.mountPath) for s in scratchU },
      serviceAccountToken: { [t.mountPath]: nameOf('serviceAccountToken', t.mountPath) for t in tokensU },
      hostPath: { [h.mountPath]: nameOf('hostPath', h.mountPath) for h in hostPathsU },
    },

    // Mounts are unique per mountPath, so re-declaring one the workload already
    // has overrides it rather than colliding with it. Mounting the same Secret at
    // two paths still yields two mounts, which is what Kubernetes wants.
    volumeMounts::
      local cfg = this.config;
      dedupeLast(
        [{ name: nameOf('store', '%d' % i), mountPath: cfg.stores[i].mountPath } for i in storeIndexes]
        + (
          if cfg.configFiles == null then []
          // subPath: one mount per file at mountPath/<filename>, so the files land
          // inside the target directory without shadowing what the image put there.
          else if std.get(cfg.configFiles, 'subPath', false) then [
            {
              name: nameOf('config', 'config'),
              mountPath: std.rstripChars(cfg.configFiles.mountPath, '/') + '/' + fname,
              subPath: fname,
              readOnly: true,
            }
            for fname in std.objectFields(cfg.configFiles.files)
          ]
          // default: mount the whole ConfigMap as a directory.
          else [{ name: nameOf('config', 'config'), mountPath: cfg.configFiles.mountPath, readOnly: true }]
        )
        + [
          // A subPath entry mounts ONE key as a file at mountPath; without it the
          // whole Secret mounts as a directory there.
          std.prune({
            name: nameOf('secret', m.secretName),
            mountPath: m.mountPath,
            readOnly: m.readOnly,
            subPath: std.get(m, 'subPath', null),
          })
          for m in cfg.secretMounts
        ]
        + [{ name: nameOf('scratch', s.mountPath), mountPath: s.mountPath } for s in cfg.scratch]
        + [{ name: nameOf('serviceAccountToken', t.mountPath), mountPath: t.mountPath, readOnly: true } for t in cfg.serviceAccountTokens]
        + [
          std.prune({
            name: nameOf('hostPath', h.mountPath),
            mountPath: h.mountPath,
            readOnly: if h.readOnly then true else null,
          })
          for h in cfg.hostPaths
        ],
        function(m) m.mountPath
      ),

    // One volume per resolved name, already unique across sources.
    volumes::
      [{ name: nameOf('store', '%d' % i), persistentVolumeClaim: { claimName: storePvc(i, this.config.stores[i]) } } for i in storeIndexes]
      + (if this.config.configFiles == null then [] else [{ name: nameOf('config', 'config'), configMap: { name: configName } }])
      + [
        { name: nameOf('secret', m.secretName), secret: std.prune({
          secretName: m.secretName,
          optional: if m.optional then true else null,
          defaultMode: m.defaultMode,
        }) }
        for m in secretsU
      ]
      + [
        { name: nameOf('scratch', s.mountPath), emptyDir: (if s.sizeLimit == null then {} else { sizeLimit: s.sizeLimit }) }
        for s in scratchU
      ]
      + [
        // The kubelet requests this token for the pod's own ServiceAccount and
        // rotates it before it expires, independently of
        // automountServiceAccountToken, which governs only the apiserver token.
        {
          name: nameOf('serviceAccountToken', t.mountPath),
          projected: { sources: [{ serviceAccountToken: {
            audience: t.audience,
            expirationSeconds: t.expirationSeconds,
            path: t.path,
          } }] },
        }
        for t in tokensU
      ]
      + [
        // `type` is not decoration: without it the kubelet creates whatever is
        // missing, so a typo in the path silently produces an empty directory
        // and the agent reads nothing rather than failing.
        { name: nameOf('hostPath', h.mountPath), hostPath: std.prune({ path: h.path, type: h.type }) }
        for h in hostPathsU
      ],

    // The manifests a workload owns beyond its pod controller, exposed as named
    // handles so an author can place each into a stage: the store's PVC and the
    // config's ConfigMap (null when the workload has neither).
    // Every store's owned PVC. storeClaim is the FIRST (or null) — the historical
    // single-PVC handle an author may place explicitly; storeClaims is all of them,
    // which is what list()/ownedManifests emit.
    storeClaims::
      [pvcManifest(storePvc(i, this.config.stores[i]), this.config.stores[i], this.labels, this.config.backup) for i in storeIndexes],
    storeClaim::
      if this.config.stores == [] then null else this.storeClaims[0],
    configMap::
      if this.config.configFiles == null then null else configMapManifest(configName, this.config.configFiles.files, this.labels),
    pdb::
      if this.config.pdb == null then null else pdbManifest(this.config.name, this.config.pdb, this.selectorLabels, this.labels),
    hpa::
      if this.config.hpa == null then null else hpaManifest(this.config.name, this.config.hpa, this.labels),
    // The workload's firewall, rendered by the composed kurly.network variant
    // (Kubernetes/Calico/Cilium) from its neutral allow-list. The variant builder
    // always unions in the requiredEgress a sidecar declared (e.g. apiserver
    // access), so a consumer's own allow-list cannot cut off a capability.
    networkPolicy::
      if this.config.networkPolicy == null then null
      else networkPolicy.render(this.config.name, this.config.networkPolicy, this.selectorLabels, this.labels, this.config.requiredEgress),
    // The object that makes a sidecar refuse plaintext. Selects this workload's
    // own pods by the same stable labels the controller does, so it cannot drift
    // onto a neighbour's.
    peerAuthentication::
      local m = this.config.mesh;
      if m == null || m.variant != 'istio' || m.mtls == null then null
      else {
        apiVersion: 'security.istio.io/v1',
        kind: 'PeerAuthentication',
        metadata: { name: this.config.name, labels: this.labels },
        spec: { selector: { matchLabels: this.selectorLabels }, mtls: { mode: m.mtls } }
              + m.peerAuthentication,
      },
    // The volumes this workload owns, as the names VolSync has to be given.
    // A StatefulSet's claims are created per pod as `<template>-<set>-<ordinal>`,
    // so they are enumerated from the replicas being RENDERED — which means a
    // set scaled out later has volumes no source covers until it is rendered
    // again. That is a real limit and stated rather than hidden; the alternative
    // is a source pointed at a claim that does not exist, which VolSync reports
    // as an error rather than as a gap.
    backupClaims::
      if this.controllerKind == 'StatefulSet' then [
        '%s-%s-%d' % [t.metadata.name, this.config.name, ordinal]
        for t in std.get(this.statefulset.spec, 'volumeClaimTemplates', [])
        for ordinal in std.range(0, std.max(this.config.replicas, 1) - 1)
      ]
      else [claim.metadata.name for claim in this.storeClaims],
    backupSources::
      local b = this.config.backup;
      if b == null || b.variant != 'volsync' then []
      else [replicationSourceManifest(this.config.name, claim, b, this.labels) for claim in this.backupClaims],
    // The controller kind the workload actually renders, which decides which
    // availability metric pair exists for it.
    controllerKind::
      if std.objectHasAll(this, 'statefulset') then 'StatefulSet'
      else if std.objectHasAll(this, 'daemonset') then 'DaemonSet'
      else if std.objectHasAll(this, 'cronjob') then 'CronJob'
      else if std.objectHasAll(this, 'job') then 'Job'
      else if std.objectHasAll(this, 'deployment') then 'Deployment'
      else null,
    prometheusRule::
      local a = this.config.alerts;
      if a == null then null
      else
        local rules = alertRules(
          this.config.name,
          a,
          this.controllerKind,
          this.config.name,
          // Owned PVCs are named exactly; a StatefulSet's are generated per pod
          // as `<template>-<set>-<ordinal>`. The template name is READ BACK OFF
          // THE RENDERED OBJECT rather than re-derived here: the rule that
          // computes it lives in the stateful kind, and a copy of it in this
          // file would go quietly wrong the day that one changed — leaving a
          // selector that matches nothing and an alert that never fires.
          if this.controllerKind == 'StatefulSet' then [
            {
              selector: 'persistentvolumeclaim=~"%s-%s-.*"' % [t.metadata.name, this.config.name],
              label: '%s (per-pod volumes)' % t.metadata.name,
            }
            for t in std.get(this.statefulset.spec, 'volumeClaimTemplates', [])
          ] else [
            { selector: 'persistentvolumeclaim="%s"' % claim.metadata.name, label: claim.metadata.name }
            for claim in this.storeClaims
          ],
          std.objectHas(std.get(this.config.resources, 'limits', {}), 'memory'),
        );
        // A PrometheusRule with no rules is a valid object that alerts on
        // nothing; emit nothing instead, so an empty one is never mistaken for
        // coverage.
        if rules == [] then null else prometheusRuleManifest(this.config.name, rules, this.labels),
    serviceMonitor::
      if this.config.serviceMonitor == null then null else serviceMonitorManifest(this.config.name, this.config.serviceMonitor, this.selectorLabels, this.labels),
    headlessService::
      if this.config.headlessService == null then null else headlessServiceManifest(this.config.name, this.config.headlessService, this.selectorLabels, this.labels, this.ipFamilySpec),
    // The Role's rules are the consumer's rbac() grant (if any) plus every
    // requiredRbac rule a capability declared, so a feature's grant survives a
    // consumer calling rbac() and neither clobbers the other.
    rbacRules::
      (if this.config.rbac == null then [] else this.config.rbac.rules) + this.config.requiredRbac,
    // The same union, one scope up.
    clusterRbacRules::
      (if this.config.clusterRbac == null then [] else this.config.clusterRbac.rules) + this.config.requiredClusterRbac,
    // Whether the pod needs its ServiceAccount token mounted: only when it holds
    // RBAC rules (it talks to the apiserver) or the consumer brought their own
    // account (usually to carry a workload-identity annotation they mean to use).
    // A kurly-minted identity-only account keeps the token off.
    needsToken:: this.config.serviceAccountName != null || this.rbacRules != [] || this.clusterRbacRules != [],

    // The ServiceAccount kurly mints for the workload, unless the consumer brought
    // their own (then the account is theirs to own and annotate).
    serviceAccount::
      if this.config.serviceAccountName != null then null
      else serviceAccountManifest(
        this.config.name,
        this.labels,
        this.config.serviceAccountAnnotations,
        this.needsToken,
      ),

    // The Role and RoleBinding, minted whenever any rule exists — an explicit
    // rbac() or a requiredRbac.
    rbacManifests::
      if this.rbacRules == [] then []
      else roleManifests(this.config.name, this.rbacRules, this.labels, this.podServiceAccount),

    // The ClusterRole and ClusterRoleBinding. A cluster-wide grant has to name
    // the namespace its subject lives in, and kurly does not know it — the
    // manifests it renders carry no namespace, by design, so the consumer's
    // tooling can place them. So this is the one capability that REFUSES rather
    // than guesses: kurly.clusterRbac() takes the namespace, and a wrong or
    // missing one produces a binding that grants nothing while looking correct,
    // which is the worst failure available here.
    clusterRbacManifests::
      if this.clusterRbacRules == [] then []
      else
        local namespaces = std.set(this.config.clusterRbacNamespaces);
        assert namespaces != [] : this.config.name
                                  + ': a cluster-wide grant must name the namespace its ServiceAccount lives in — '
                                  + 'a ClusterRoleBinding subject is not resolved against the object it is written beside, '
                                  + 'so a subject without a namespace silently grants nothing. Pass namespace= to kurly.clusterRbac().';
        assert std.length(namespaces) == 1 : this.config.name
                                             + ': two cluster-wide grants name different namespaces ('
                                             + std.join(', ', namespaces)
                                             + '). One pod runs in one namespace, so one of them would grant nothing.';
        clusterRoleManifests(this.config.name, namespaces[0], this.clusterRbacRules, this.labels, this.podServiceAccount),

    // The owned manifests as a list, hidden so it stays out of
    // std.objectValues(app); list() appends it explicitly.
    ownedManifests::
      this.storeClaims
      + std.filter(function(manifest) manifest != null, [
        this.configMap,
        this.pdb,
        this.hpa,
        this.networkPolicy,
        this.peerAuthentication,
        this.prometheusRule,
        this.serviceMonitor,
        this.headlessService,
        this.serviceAccount,
      ]) + this.rbacManifests + this.clusterRbacManifests + this.backupSources,

    // The pod-level half of the security posture; each workload kind merges
    // this into its pod template spec. The container-level half lives in
    // `container`. hostUsers=false runs the pod in its own user namespace, so
    // even a container-breakout lands in an unprivileged host user. fsGroup is
    // set when a workload pins one — a non-root pod needs it to own a mounted
    // PersistentVolume's files. The ServiceAccount token is only mounted when a
    // ServiceAccount is explicitly configured — workloads that never talk to
    // the apiserver should not carry credentials for it.
    podSecurity::
      local cfg = this.config;
      local securityContext =
        (if cfg.runAsNonRoot then { runAsNonRoot: true } else {})
        + (
          if cfg.seccompProfile == null
          then {}
          else { seccompProfile: { type: cfg.seccompProfile } }
        )
        + (
          if cfg.fsGroup == null
          then {}
          else { fsGroup: cfg.fsGroup, fsGroupChangePolicy: 'OnRootMismatch' }
        )
        + (if cfg.supplementalGroups == [] then {} else { supplementalGroups: cfg.supplementalGroups });
      (if securityContext == {} then {} else { securityContext: securityContext })
      + { automountServiceAccountToken: this.needsToken }
      // A pod sharing ANY host namespace cannot also have its own user
      // namespace — the kubelet rejects the combination — so hostUsers follows
      // the others rather than having to be relaxed separately. Getting this
      // wrong renders a pod the apiserver accepts and the node refuses.
      + (if cfg.hostUsers || cfg.hostNetwork || cfg.hostPID || cfg.hostIPC then {} else { hostUsers: false })
      + (if cfg.hostNetwork then { hostNetwork: true } else {})
      + (if cfg.hostPID then { hostPID: true } else {})
      + (if cfg.hostIPC then { hostIPC: true } else {}),

    // The ServiceAccount the pod runs under. A consumer's explicit choice wins:
    // they are usually bringing an account that carries an annotation kurly
    // cannot know (an IRSA role ARN, a GKE or Azure workload identity).
    // Otherwise every workload runs under a dedicated account named after itself,
    // never the namespace `default` — so a cluster that forbids the default
    // account (BSI SYS.1.6.A5 / bollwerk 019) still admits the pod. Whether that
    // account's token is mounted is a separate question (see needsToken).
    podServiceAccount::
      if this.config.serviceAccountName != null then this.config.serviceAccountName
      else this.config.name,

    // Pod-template metadata: the workload labels plus pod-only labels, and the
    // workload annotations plus pod-only annotations. The selector is unaffected
    // (it keys on selectorLabels alone), so pod labels never reach the immutable
    // field.
    // A mesh's injection marker goes UNDER the consumer's own labels and
    // annotations, so an explicit podLabels/podAnnotations still wins — a
    // consumer opting one workload out of injection on a mesh-wide cluster says
    // so and is obeyed. Which of the two a mesh uses is the mesh's business:
    // Istio's injector selects on a LABEL, Linkerd's reads an ANNOTATION.
    podTemplateLabels::
      (if this.config.mesh == null then {} else this.config.mesh.injectLabels)
      + this.labels + this.config.podLabels,
    podTemplateAnnotations::
      (if this.config.mesh == null then {} else this.config.mesh.injectAnnotations)
      + this.config.annotations + this.config.podAnnotations,

    // Pod-spec extras every kind merges alongside podSecurity/podVolumes/
    // podScheduling: image-pull secrets, a priority class, and the resolved
    // ServiceAccount. Each is omitted when unset.
    podExtras::
      local cfg = this.config;
      (if cfg.imagePullSecrets == [] then {} else { imagePullSecrets: [{ name: s } for s in cfg.imagePullSecrets] })
      + (if cfg.priorityClassName == null then {} else { priorityClassName: cfg.priorityClassName })
      + (if cfg.runtimeClassName == null then {} else { runtimeClassName: cfg.runtimeClassName })
      + (
        if cfg.initContainers == []
        then {}
        // The posture goes UNDER the container, so a spec that sets its own
        // securityContext still wins — but one that says nothing now follows the
        // consumer's uid instead of whatever the recipe's author had in mind.
        else {
          initContainers: [
            (if this.containerSecurity == {} then {} else { securityContext: this.containerSecurity })
            // The workload's own resources, as a floor. An init container runs
            // the same image doing setup — a migration, a schema install — so
            // what the application needs is the closest thing to a right answer
            // available, and a container with no requests at all is one the
            // scheduler cannot place deliberately and the kubelet will evict
            // first. Like the security context it goes UNDER, so an init that
            // states its own still wins.
            + { resources: cfg.resources }
            + c
            for c in cfg.initContainers
          ],
        }
      )
      + (if cfg.terminationGracePeriodSeconds == null then {} else { terminationGracePeriodSeconds: cfg.terminationGracePeriodSeconds })
      // A pod on the host's network keeps the NODE's resolver unless it is told
      // otherwise, so every in-cluster name it looks up fails — a workload that
      // starts, runs, and cannot reach one Service. ClusterFirstWithHostNet is
      // the fix, applied here rather than left to be rediscovered; a consumer
      // who states a policy of their own still wins.
      + (
        if cfg.dnsPolicy != null then { dnsPolicy: cfg.dnsPolicy }
        else if cfg.hostNetwork then { dnsPolicy: 'ClusterFirstWithHostNet' }
        else {}
      )
      + (if cfg.dnsConfig == null then {} else { dnsConfig: cfg.dnsConfig })
      + (if cfg.hostAliases == [] then {} else { hostAliases: cfg.hostAliases })
      + (if cfg.enableServiceLinks == null then {} else { enableServiceLinks: cfg.enableServiceLinks })
      + (if this.podServiceAccount == null then {} else { serviceAccountName: this.podServiceAccount }),

    // The volumes half of the pod template, kept alongside podSecurity so every
    // Deployment/CronJob/DaemonSet-backed kind merges the same fragment.
    podVolumes::
      if this.volumes == [] then {} else { volumes: this.volumes },

    // The scheduling half of the pod template — node selector, tolerations,
    // topology-spread constraints, and affinity — merged into the pod spec by
    // every kind alongside podSecurity and podVolumes. Each field is omitted
    // when its config slot is empty, so a workload with no constraints renders
    // no scheduling stanza at all.
    podScheduling::
      local cfg = this.config;
      (if cfg.nodeSelector == {} then {} else { nodeSelector: cfg.nodeSelector })
      + (if cfg.tolerations == [] then {} else { tolerations: cfg.tolerations })
      + (if cfg.topologySpread == [] then {} else { topologySpreadConstraints: cfg.topologySpread })
      + (if cfg.affinity == {} then {} else { affinity: cfg.affinity }),

    // The IP-family fields a Service carries, derived from config so EVERY
    // Service kurly renders agrees — the routable one, the headless one, and any
    // a workload writes for itself (valkey/cache's primary Service does). A
    // workload reaching this instead of writing the fields itself is what keeps
    // one Service from quietly holding a family the others do not: a cluster is
    // single-stack IPv4, single-stack IPv6, or dual-stack, and a Service pinning
    // a family the cluster lacks is rejected. Empty unless asked for.
    ipFamilySpec:: std.prune({
      ipFamilies: (if this.config.ipFamilies == [] then null else this.config.ipFamilies),
      ipFamilyPolicy: this.config.ipFamilyPolicy,
    }),

    // The Service ports for the extra ports a workload declares, beside the
    // primary `http` one. Each targets its container port by name, so the two
    // stay in lockstep. A port marked expose=false stays off the Service.
    extraServicePorts:: [
      k.core.v1.servicePort.newNamed(p.name, p.servicePort, p.name)
      + (if p.protocol == 'TCP' then {} else { protocol: p.protocol })
      + (if p.appProtocol == null then {} else { appProtocol: p.appProtocol })
      for p in this.config.extraPorts
      if p.expose
    ],

    // The container-level security posture, derived from config so that EVERY
    // container in the pod can carry it — not just the workload's own. A recipe
    // that writes these fields as literals into an initContainer or a sidecar
    // puts them beyond reach of kurly.runAs() and the security profiles, and the
    // pod then half-obeys the composed posture: exactly what stops a workload
    // running where uids are not the consumer's to choose (OpenShift assigns an
    // arbitrary uid per namespace and rejects anything else).
    //
    // A relaxed knob omits its field rather than writing the Kubernetes default,
    // so security.privileged produces {} here and no container carries a
    // securityContext at all.
    containerSecurity::
      local cfg = self.config;
      std.prune({
        // Written only when true. A container that is privileged already has
        // every capability and every escalation, so the drop-ALL and
        // no-escalation fields beside it would describe a posture it does not
        // have — they are suppressed rather than left to contradict it.
        privileged: if cfg.privileged then true else null,
        allowPrivilegeEscalation: if cfg.allowPrivilegeEscalation || cfg.privileged then null else false,
        readOnlyRootFilesystem: if cfg.readOnlyRootFilesystem then true else null,
        capabilities:
          local dropped = if cfg.dropAllCapabilities && !cfg.privileged then { drop: ['ALL'] } else {};
          local added = if std.length(cfg.addCapabilities) > 0 then { add: cfg.addCapabilities } else {};
          if dropped == {} && added == {} then null else dropped + added,
        runAsUser: cfg.runAsUser,
        runAsGroup: cfg.runAsGroup,
      }),

    // The workload's container followed by any sidecars, each inheriting the
    // composed security posture unless it carries its own. Every kind builds its
    // pod from this, so a sidecar is not a Deployment-only privilege.
    podContainers::
      local inherited = if this.containerSecurity == {} then {} else { securityContext: this.containerSecurity };
      [this.container] + [inherited + s for s in this.config.sidecars],

    container::
      local cfg = self.config;
      local httpPort = if cfg.port == null then [] else [k.core.v1.containerPort.newNamed(cfg.port, 'http')];
      local extraContainerPorts = [
        k.core.v1.containerPort.newNamed(p.containerPort, p.name)
        + (if p.protocol == 'TCP' then {} else k.core.v1.containerPort.withProtocol(p.protocol))
        for p in cfg.extraPorts
      ];
      local containerPorts = httpPort + extraContainerPorts;
      k.core.v1.container.new(cfg.name, cfg.image)
      + (if containerPorts == [] then {} else k.core.v1.container.withPorts(containerPorts))
      + (if cfg.command == [] then {} else k.core.v1.container.withCommand(cfg.command))
      + (if cfg.args == [] then {} else k.core.v1.container.withArgs(cfg.args))
      + k.core.v1.container.resources.withRequests(cfg.resources.requests)
      + (
        if std.objectHas(cfg.resources, 'limits')
        then k.core.v1.container.resources.withLimits(cfg.resources.limits)
        else {}
      )
      + (
        if cfg.env == {}
        then {}
        else k.core.v1.container.withEnv([
          k.core.v1.envVar.new(variable, cfg.env[variable])
          for variable in std.objectFields(cfg.env)
        ])
      )
      + (
        if cfg.envFields == []
        then {}
        else k.core.v1.container.withEnvMixin([
          { name: f.name, valueFrom: { fieldRef: { fieldPath: f.fieldPath } } }
          for f in cfg.envFields
        ])
      )
      + (
        if cfg.envSecretKeys == []
        then {}
        else k.core.v1.container.withEnvMixin([
          {
            name: e.name,
            valueFrom: { secretKeyRef: { name: e.secretName, key: e.key } + (if e.optional then { optional: true } else {}) },
          }
          for e in cfg.envSecretKeys
        ])
      )
      + (if cfg.envFrom == [] then {} else { envFrom: cfg.envFrom })
      + (
        if self.volumeMounts == []
        then {}
        else k.core.v1.container.withVolumeMountsMixin(self.volumeMounts)
      )
      // Readiness/liveness: an explicit probe spec (exec, tcpSocket, …) wins;
      // otherwise probePath renders the default http probes on the named port.
      + (
        if cfg.readinessProbe != null then { readinessProbe: cfg.readinessProbe }
        else if cfg.probePath == null then {}
        else k.core.v1.container.readinessProbe.httpGet.withPath(cfg.probePath)
             + k.core.v1.container.readinessProbe.httpGet.withPort('http')
      )
      + (
        if cfg.livenessProbe != null then { livenessProbe: cfg.livenessProbe }
        else if cfg.probePath == null then {}
        else k.core.v1.container.livenessProbe.httpGet.withPath(cfg.probePath)
             + k.core.v1.container.livenessProbe.httpGet.withPort('http')
      )
      // A startupProbe gates readiness and liveness until the app first comes up,
      // so a slow starter is not killed by liveness before it binds.
      + (if cfg.startupProbe != null then { startupProbe: cfg.startupProbe } else {})
      + (if cfg.lifecycle == {} then {} else { lifecycle: cfg.lifecycle })
      + (if this.containerSecurity == {} then {} else { securityContext: this.containerSecurity }),
  },

  // deployment adds the Deployment manifest plus a replica count knob. Composed
  // onto core by every Deployment-backed kind (http, worker).
  deployment:: {
    config+:: { replicas: 1 },

    deployment:
      local cfg = self.config;
      // Captured before the nested `spec+` literal, where `self` would rebind.
      local podSpec = self.podSecurity + self.podVolumes + self.podScheduling + self.podExtras;
      k.apps.v1.deployment.new(cfg.name, replicas=cfg.replicas, containers=self.podContainers, podLabels=self.selectorLabels)
      + k.apps.v1.deployment.metadata.withLabels(self.labels)
      + k.apps.v1.deployment.spec.template.metadata.withLabelsMixin(self.podTemplateLabels)
      + { spec+: { template+: { spec+: podSpec } } }
      + (
        if cfg.strategy == null
        then {}
        else { spec+: { strategy: { type: cfg.strategy } + (if cfg.rollingUpdate == null then {} else { rollingUpdate: cfg.rollingUpdate }) } }
      )
      + (if cfg.annotations == {} then {} else k.apps.v1.deployment.metadata.withAnnotations(cfg.annotations))
      + (
        if self.podTemplateAnnotations == {}
        then {}
        else k.apps.v1.deployment.spec.template.metadata.withAnnotations(self.podTemplateAnnotations)
      ),
  },

  // service adds a ClusterIP Service in front of the workload's named `http`
  // container port. Composed onto core by the HTTP-facing kind.
  service:: {
    local this = self,
    service:
      local cfg = self.config;
      k.core.v1.service.new(cfg.name, self.selectorLabels, [k.core.v1.servicePort.newNamed('http', cfg.servicePort, 'http')] + this.extraServicePorts)
      + k.core.v1.service.metadata.withLabels(self.labels)
      + (if cfg.serviceAnnotations == {} then {} else { metadata+: { annotations: cfg.serviceAnnotations } })
      + (if cfg.serviceType == null then {} else { spec+: { type: cfg.serviceType } })
      + { spec+: this.ipFamilySpec },
  },
}
