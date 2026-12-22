// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// features: the composable capabilities of a workload, each a function
// returning a `{ config+:: … }` mixin you add with `+`. A feature only ever
// contributes to config — never to a manifest directly — so the kind's
// computed manifests late-bind against the merged config regardless of the
// order features are composed:
//
//   kurly.http('tik', image)
//   + kurly.args(['backend', '--config=/etc/tik/pipelines.edn'])
//   + kurly.store('/var/lib/tik', '1Gi')
//   + kurly.config({ 'pipelines.edn': edn })
//   + kurly.runAs(12345)
//   + kurly.recreate()
{
  // Container basics.
  image(image):: { config+:: { image: image } },
  port(port):: { config+:: { port: port } },
  // A port beside the primary `http` one, for a workload that listens on more
  // than one (a mail server's SMTP + web UI, a game server's TCP + UDP, a second
  // admin port). Composable several times — each call appends. `name` is the
  // shared identity of the container port and its Service port (≤15 chars,
  // lowercase, per the Kubernetes port-name rules); servicePort defaults to the
  // container port. expose=false keeps the port on the pod but off the Service
  // (a metrics port scraped in-cluster). protocol is 'TCP' or 'UDP'.
  extraPort(name, port, servicePort=null, protocol='TCP', appProtocol=null, expose=true):: {
    config+:: {
      extraPorts+: [{
        name: name,
        containerPort: port,
        servicePort: if servicePort == null then port else servicePort,
        protocol: protocol,
        appProtocol: appProtocol,
        expose: expose,
      }],
    },
  },
  replicas(replicas):: { config+:: { replicas: replicas } },
  // args appends arguments to the image's own entrypoint (a subcommand
  // selecting the workload); command overrides the entrypoint itself.
  args(args):: { config+:: { args: args } },
  command(command):: { config+:: { command: command } },
  env(env):: { config+:: { env+: env } },
  // An environment variable read from the pod's OWN metadata — its name,
  // namespace, node or IP — rather than from a literal. Kubernetes expands
  // $(VAR) in `command` and `args` from the container's declared environment and
  // leaves an UNDECLARED one as the literal text `$(VAR)`, so a stage that
  // advertises itself as `$(POD_NAME).<service>` without this starts, runs, and
  // tells its peers to connect to a hostname that does not exist. Composable
  // several times; each call appends.
  envField(name, fieldPath):: { config+:: { envFields+: [{ name: name, fieldPath: fieldPath }] } },
  // An environment variable read from ONE key of an EXISTING Secret. envFrom
  // names each variable after its key, so a Secret written by somebody else (the
  // `<cluster>-app` Secret CloudNativePG mints holds `username` and `password`)
  // cannot feed an application that reads PGPASSWORD. kurly mints no Secret.
  // Composable several times; each call appends.
  envSecretKey(name, secretName, key, optional=false):: {
    config+:: { envSecretKeys+: [{ name: name, secretName: secretName, key: key, optional: optional }] },
  },
  // Pull every key of a Secret into the container environment as env vars — for
  // apps that read their configuration, secrets included, from the environment
  // (envFrom secretRef) rather than files. kurly mints no Secret; the consumer
  // provides it. An optional prefix is prepended to each key's variable name.
  envFromSecret(secretName, prefix=''):: {
    config+:: { envFrom+: [{ secretRef: { name: secretName } } + (if prefix == '' then {} else { prefix: prefix })] },
  },
  // The ConfigMap equivalent — non-secret configuration read from the environment.
  envFromConfigMap(configMapName, prefix=''):: {
    config+:: { envFrom+: [{ configMapRef: { name: configMapName } } + (if prefix == '' then {} else { prefix: prefix })] },
  },
  // The workload version, stamped as app.kubernetes.io/version on every object.
  version(version):: { config+:: { version: version } },
  labels(labels):: { config+:: { labels+: labels } },
  annotations(annotations):: { config+:: { annotations+: annotations } },
  // podLabels/podAnnotations land on the pod template ONLY (never the workload
  // metadata, never the immutable selector) — for network-policy selectors, log
  // collection, and sidecar-injection annotations that are meaningless on the
  // controller object.
  podLabels(podLabels):: { config+:: { podLabels+: podLabels } },
  podAnnotations(podAnnotations):: { config+:: { podAnnotations+: podAnnotations } },
  // imagePullSecrets names existing Secrets the kubelet uses to pull the image;
  // priorityClassName sets the pod's scheduling priority.
  imagePullSecrets(names):: { config+:: { imagePullSecrets+: names } },
  priorityClassName(priorityClassName):: { config+:: { priorityClassName: priorityClassName } },
  // runtimeClassName picks the sandbox the pod runs under (gVisor, Kata). The
  // class names are the cluster's, so kurly cannot default one.
  runtimeClassName(runtimeClassName):: { config+:: { runtimeClassName: runtimeClassName } },
  resources(requests=null, limits=null):: {
    config+:: {
      resources+:
        (if requests == null then {} else { requests: requests })
        + (if limits == null then {} else { limits: limits }),
    },
  },
  // reserve sets a reservation from given quantities. It replaced five named sizes
  // (nano/micro/small/medium/large), which were removed once their only consumer
  // stopped pricing from them: a consumer whose customers choose CPU and memory
  // directly produces pairs no name can express — 370m and 608Mi — and rounding
  // such an order to the nearest name would run a tenant on a reservation they did
  // not buy while billing them for the one they did.
  //
  // It applies the SAME limit policy as the presets, deliberately: the memory limit
  // equals the memory request, and there is no CPU limit. Equal memory request and
  // limit makes the pod Guaranteed for memory, so it is not evicted for exceeding
  // its request — which is what lets an OOM kill be read as a statement about this
  // workload rather than about whatever else shared its node. No CPU limit because
  // throttling is usually worse than letting a pod burst.
  //
  // Replaces the resources wholesale, so compose it BEFORE any single-knob
  // resources() tweak. Applies to the workload's container; a stage
  // running more than one has no defined answer here, and splitting a total between
  // containers is a question for whoever knows how the work divides.
  //
  // ephemeralStorage is optional and defaults to unbounded, which is what every
  // caller had before it existed. Given, it becomes both request and limit, for
  // the same reason memory does: a container that exceeds its own budget is
  // evicted, which is a statement about that workload, while one inside its
  // budget cannot be evicted for a neighbour filling the node. Unbounded is the
  // dangerous state — the kubelet ranks pods for disk eviction by what they are
  // using rather than by what they promised, so the tenant who wrote the most
  // wins the argument, whatever anybody agreed. Setting it also lets the
  // scheduler count disk, so it stops packing a node past what its disk holds.
  reserve(cpu, memory, ephemeralStorage=null):: {
    local disk = if ephemeralStorage == null then {} else { 'ephemeral-storage': ephemeralStorage },
    config+:: {
      resources: {
        requests: { cpu: cpu, memory: memory } + disk,
        limits: { memory: memory } + disk,
      },
    },
  },
  // The Service's port — the contract with clients, not with the container.
  servicePort(port):: { config+:: { servicePort: port } },
  // Its type. LoadBalancer and NodePort exist only where the cluster provides
  // them, so kurly names none.
  serviceType(type):: { config+:: { serviceType: type } },
  // Annotations on the Service. A cloud load balancer is configured through
  // these and nothing else, and the keys differ per provider — kurly cannot know
  // them, and a Service that cannot carry them cannot be a working LoadBalancer.
  serviceAnnotations(annotations):: { config+:: { serviceAnnotations+: annotations } },
  // The IP families every Service kurly renders should ask for. A cluster is
  // single-stack IPv4, single-stack IPv6, or dual-stack; pinning the family it
  // does not have gets the Service rejected, so there is no default.
  ipFamilies(families, policy=null):: {
    config+:: {
      ipFamilies: families,
      [if policy != null then 'ipFamilyPolicy']: policy,
    },
  },
  serviceAccount(serviceAccountName):: { config+:: { serviceAccountName: serviceAccountName } },
  // Annotations for the ServiceAccount kurly mints for a workload that declares
  // RBAC — the usual home of cloud workload identity. Bringing your own account
  // with kurly.serviceAccount() instead makes this moot: kurly then mints none.
  serviceAccountAnnotations(annotations):: { config+:: { serviceAccountAnnotations+: annotations } },
  // HTTP readiness+liveness probes on the named `http` port.
  probes(path='/healthz'):: { config+:: { probePath: path } },
  // Explicit probe specs (exec, tcpSocket, httpGet, …) that override the default
  // http probes — passed through verbatim.
  readinessProbe(probe):: { config+:: { readinessProbe: probe } },
  livenessProbe(probe):: { config+:: { livenessProbe: probe } },
  startupProbe(probe):: { config+:: { startupProbe: probe } },
  // Suppresses the legacy {SVCNAME}_SERVICE_* environment variables Kubernetes
  // injects — needed by apps that read their own NAME-prefixed env as config (a
  // Service named after the app then collides with its configuration keys).
  disableServiceLinks():: { config+:: { enableServiceLinks: false } },
  // Container lifecycle handlers (postStart / preStop), passed through verbatim.
  lifecycle(preStop=null, postStart=null):: {
    config+:: { lifecycle+: std.prune({ preStop: preStop, postStart: postStart }) },
  },
  // An init container that runs to completion before the main one starts —
  // the full container spec, passed through. Composes more than once.
  initContainer(container):: { config+:: { initContainers+: [container] } },
  // An extra container beside the workload's own, sharing the pod. It inherits
  // the composed security posture unless it carries its own securityContext —
  // so a sidecar does not have to restate a uid, and does not silently keep one
  // when the consumer changes it.
  sidecar(container):: { config+:: { sidecars+: [container] } },
  // How long the pod gets to shut down gracefully (a preStop hook's window).
  terminationGracePeriod(seconds):: { config+:: { terminationGracePeriodSeconds: seconds } },
  // shutdown sets the two halves of a graceful stop TOGETHER, because setting
  // either alone is how a rolling update drops requests.
  //
  // What actually happens when a pod goes away: its removal from the Service
  // endpoints and the SIGTERM to its container are dispatched CONCURRENTLY, and
  // neither waits for the other. Every proxy in the cluster has to hear about
  // the endpoint change and stop sending new connections — which takes as long
  // as it takes — while the application has already been told to stop. Requests
  // arriving in that window reach a process that is shutting down.
  //
  //   drain  seconds to do nothing after the pod is doomed and before SIGTERM
  //          is sent. That is the whole trick: the container keeps serving while
  //          the endpoint removal propagates, and only then is it asked to stop.
  //   grace  seconds the kubelet waits after SIGTERM before SIGKILL.
  //
  // THE DRAIN IS SPENT OUT OF THE GRACE PERIOD, not added to it. Both clocks
  // start when the pod is marked for deletion, so `drain` seconds of a `grace`
  // second budget are gone before the application is even told to stop. Set them
  // equal and it is killed with no time to finish anything, which is the exact
  // opposite of what somebody configuring a graceful shutdown intended — so
  // that composition is refused rather than rendered.
  //
  // The drain uses Kubernetes' NATIVE sleep handler rather than
  // `exec: ["/bin/sh", "-c", "sleep N"]`. On a distroless or scratch image there
  // is no shell and no sleep binary, so the exec form fails — and a failed
  // preStop hook does not stop the shutdown or raise anything a person sees. You
  // would get no drain, no error, and a rollout that quietly drops connections.
  // Any distroless or FROM-scratch image is in that position, and the native
  // handler is correct for every image regardless, so there is no reason to
  // reach for the shell form at all.
  //
  // `preStop` replaces the sleep with a verbatim handler, for an application
  // that needs to be told to quiesce rather than merely waited for.
  shutdown(drain=null, grace=null, preStop=null)::
    assert drain == null || grace == null || drain < grace :
           'kurly.shutdown: drain=%s is spent out of grace=%s, not added to it — leaving the workload %s seconds to stop. Give it a grace period longer than the drain.'
           % [drain, grace, grace - drain];
    assert drain == null || preStop == null :
           'kurly.shutdown: a container has one preStop handler — pass either a drain (which becomes a sleep) or a preStop of your own, not both';
    {
      config+::
        (if grace == null then {} else { terminationGracePeriodSeconds: grace })
        + (
          if drain != null then { lifecycle+: { preStop: { sleep: { seconds: drain } } } }
          else if preStop != null then { lifecycle+: { preStop: preStop } }
          else {}
        ),
    },
  // A headless Service (clusterIP: None) selecting the pods, for DNS peer
  // discovery. publishNotReady lists pods before they are Ready.
  // Lists the workload's pods in its own Service before they are Ready. For a
  // clustering member whose readiness DEPENDS on reaching its peers — it resolves
  // them by DNS while forming the cluster — a Service that waits for readiness
  // resolves to nothing and neither pod ever gets there.
  publishNotReady(enabled=true):: { config+:: { publishNotReadyAddresses: enabled } },
  headlessService(port=null, publishNotReady=false):: {
    config+:: { headlessService: { port: port, publishNotReadyAddresses: publishNotReady } },
  },
  // RollingUpdate tuning so a new pod can surge alongside the old during an
  // update — the overlap a replication hand-off needs.
  rollingUpdate(maxSurge=null, maxUnavailable=null):: {
    config+:: { strategy: 'RollingUpdate', rollingUpdate: std.prune({ maxSurge: maxSurge, maxUnavailable: maxUnavailable }) },
  },

  // CronJob tuning (only kurly.cron reads these).
  schedule(schedule):: { config+:: { schedule: schedule } },
  concurrencyPolicy(concurrencyPolicy):: { config+:: { concurrencyPolicy: concurrencyPolicy } },

  // Storage and mounts. store adds the workload's own PVC and mounts it; config
  // renders a ConfigMap from a filename->content map and mounts it read-only;
  // secretMount mounts an EXISTING Secret (kurly never mints key material);
  // scratch adds a writable emptyDir — the escape valve a read-only root
  // filesystem needs for /tmp and the like.
  //
  // store may be composed more than once — each call adds a DISTINCT PVC at its own
  // mount path, for an app that keeps data in several directories. The first store
  // keeps the historical names (volume 'store', PVC '<name>-store'); the rest are
  // named after their mount path.
  store(mountPath, size, accessModes=['ReadWriteOnce'], storageClass=null, selector={}, annotations={}):: {
    config+:: {
      stores+: [{
        mountPath: mountPath,
        size: size,
        accessModes: accessModes,
        storageClass: storageClass,
        selector: selector,
        annotations: annotations,
      }],
    },
  },
  // Renders a ConfigMap from a filename->content map and mounts it read-only. By
  // default the whole ConfigMap mounts as a DIRECTORY at mountPath (replacing
  // whatever is there). With subPath=true each file is instead mounted
  // INDIVIDUALLY at mountPath/<filename> via a subPath mount, so a single config
  // file drops into a directory the image already populates (e.g. an app's
  // config.json beside its assets) without shadowing the rest — the standard
  // Kubernetes single-file-mount pattern. (A subPath mount does not receive later
  // ConfigMap updates, which is the accepted trade-off for config read at startup.)
  config(files, mountPath='/etc/config', subPath=false):: {
    config+:: { configFiles: { mountPath: mountPath, files: files, subPath: subPath } },
  },
  // Mounts a Secret the consumer provides. By default the whole Secret mounts as a
  // DIRECTORY at mountPath, replacing whatever the image put there.
  //
  // `subPath` names ONE key and mounts it as a single FILE at mountPath, leaving
  // the directory around it intact — the same shape kurly.config offers, and
  // needed for the same reason: an application that reads a credential from a
  // fixed path inside its own install tree cannot have that tree shadowed. It is
  // also how such a file survives a restart when the application would otherwise
  // GENERATE one (a Django SECRET_KEY written beside the code, regenerated on
  // every boot and silently invalidating every session).
  //
  // A subPath mount does not receive later Secret updates. For a value read once
  // at startup that is the accepted trade-off; for one that rotates, mount the
  // directory instead.
  secretMount(secretName, mountPath, readOnly=true, optional=false, defaultMode=null, subPath=null):: {
    config+:: {
      secretMounts+: [{
        secretName: secretName,
        mountPath: mountPath,
        readOnly: readOnly,
        optional: optional,
        defaultMode: defaultMode,
        subPath: subPath,
      }],
    },
  },
  // Mounts a token for the pod's own ServiceAccount, issued for `audience`, as
  // the file mountPath/path. It is how a workload proves its identity to a
  // service outside the apiserver (a secrets server, a cloud's workload
  // identity) without a long-lived credential: the kubelet rotates the file
  // before expirationSeconds pass, and a token minted for that audience is
  // worthless against the apiserver. It leaves automountServiceAccountToken
  // alone, so a workload holding no RBAC still carries no apiserver token. The
  // apiserver refuses an expiry below ten minutes, so the render does too.
  serviceAccountToken(mountPath, audience, expirationSeconds=3600, path='token'):: {
    assert expirationSeconds >= 600 : 'serviceAccountToken: expirationSeconds must be at least 600 — the apiserver refuses a shorter projected token',
    config+:: {
      serviceAccountTokens+: [{
        mountPath: mountPath,
        audience: audience,
        expirationSeconds: expirationSeconds,
        path: path,
      }],
    },
  },
  scratch(mountPath, sizeLimit=null):: {
    config+:: { scratch+: [{ mountPath: mountPath, sizeLimit: sizeLimit }] },
  },

  // A pinned run-as user/group (and matching fsGroup) for images that do not
  // declare a non-root USER themselves, or that must own a mounted volume's
  // files. gid defaults to uid; fsGroup defaults to gid.
  runAs(uid, gid=null, fsGroup=null):: {
    config+:: {
      runAsUser: uid,
      runAsGroup: if gid == null then uid else gid,
      fsGroup: if fsGroup == null then (if gid == null then uid else gid) else fsGroup,
    },
  },

  // Deployment update strategy. recreate is the single-writer case: a
  // ReadWriteOnce store cannot be mounted by a second pod while the old one
  // holds it, so a rolling update would deadlock.
  strategy(strategy):: { config+:: { strategy: strategy } },
  recreate():: { config+:: { strategy: 'Recreate' } },

  // Pod scheduling and placement. Each is merged onto the pod template verbatim
  // — kurly does not model the Kubernetes schema (it would drift), the same
  // pass-through stance as migration actions. nodeSelector and tolerations
  // accumulate; topologySpread appends constraints; affinity merges the object.
  nodeSelector(nodeSelector):: { config+:: { nodeSelector+: nodeSelector } },
  tolerations(tolerations):: { config+:: { tolerations+: tolerations } },
  topologySpread(constraints):: { config+:: { topologySpread+: constraints } },
  affinity(affinity):: { config+:: { affinity+: affinity } },

  // Owned manifests — each adds a resource beyond the pod controller, targeting
  // the workload's own pods by its stable selector. pdb caps voluntary
  // disruption; hpa autoscales the Deployment or StatefulSet on CPU/memory; networkPolicy
  // firewalls the pods (rules passed through verbatim); serviceMonitor wires
  // Prometheus scraping; rbac mints a ServiceAccount + Role + RoleBinding and
  // runs the pod under it.
  pdb(minAvailable=null, maxUnavailable=null):: {
    config+:: { pdb: { minAvailable: minAvailable, maxUnavailable: maxUnavailable } },
  },
  hpa(minReplicas, maxReplicas, targetCPU=null, targetMemory=null):: {
    // An object-level assert fires on any field access, so it catches a render
    // through std.objectValues as well as through list().
    assert std.member(['Deployment', 'StatefulSet'], self.controllerKind) : self.config.name + ': kurly.hpa scales a Deployment or a StatefulSet; this workload renders a ' + self.controllerKind + ', which has no replica count for an autoscaler to set',
    config+:: { hpa: { minReplicas: minReplicas, maxReplicas: maxReplicas, targetCPU: targetCPU, targetMemory: targetMemory } },
  },
  // networkPolicy is the low-level Kubernetes variant of the kurly.network axis:
  // it takes verbatim networking.k8s.io/v1 ingress/egress rules. For an
  // allow-list written in the neutral vocabulary (and the Calico/Cilium
  // variants), reach for kurly.network.* instead; both feed the same slot and
  // share the `networkPolicy` exclusion group, so a workload firewalls one way.
  networkPolicy(ingress=[], egress=[], policyTypes=null):: {
    config+:: {
      networkPolicy: {
        variant: 'kubernetes',
        allowFrom: [],
        allowTo: [],
        ingress: ingress,
        egress: egress,
        policyTypes: policyTypes,
        extraSpec: {},
      },
      exclusive+: { networkPolicy+: ['kubernetes'] },
    },
  },
  serviceMonitor(port='http', path='/metrics', interval=null):: {
    assert std.objectHas(self, 'service') : self.config.name + ': kurly.serviceMonitor discovers its targets through a Service, and this workload renders none; compose kurly.podMonitor() to scrape its pods directly',
    config+:: { serviceMonitor: { port: port, path: path, interval: interval } },
  },
  // podMonitor scrapes the named CONTAINER port on every pod, for a workload
  // with no Service or a metrics port kept off it. It may sit beside a
  // serviceMonitor: the two are picked up by different Prometheus selectors.
  podMonitor(port='http', path='/metrics', interval=null):: {
    config+:: { podMonitor: { port: port, path: path, interval: interval } },
  },
  // alerts writes a PrometheusRule of rules bound to THIS workload's objects.
  // The PromQL is the easy half; the hard half is the selectors, and kurly named
  // every object they have to match — the controller, the container, each claim.
  //
  // Rules that cannot fire are never emitted: no memory rule without a memory
  // limit to breach, no storage rule without a claim to fill, and no
  // availability rule for a controller kind that has no ready-versus-desired
  // metric pair. A rule that cannot fire reads as coverage and is not.
  //
  //   namespace  scopes every expression. Leave it null ONLY if the Prometheus
  //              scraping these sets enforcedNamespaceLabel, which rewrites
  //              rules to their own namespace — without either, a rule matches
  //              this workload's name in EVERY namespace, which is the quiet
  //              failure this argument exists to prevent.
  //   for        how long the condition must hold. An SLO, so it is yours.
  //   storageFull / memoryPressure  percentages, null to skip.
  //   runbooks   base URL of your book repository. Each rule already names the
  //              gumshoe book that investigates or fixes it (as `runbook`, the
  //              command to run); giving a base turns that into the
  //              `runbook_url` an Alertmanager UI links. Absent by default,
  //              because where your books live is not kurly's to assume.
  //   rules      verbatim extra rules, appended — for everything above, which is
  //              every alert that depends on what the application MEANS rather
  //              than on whether it is running.
  alerts(
    namespace=null,
    severity='warning',
    for_='10m',
    unavailable=true,
    crashLooping=true,
    storageFull=85,
    memoryPressure=90,
    runbooks=null,
    labels={},
    annotations={},
    rules=[],
  ):: {
    config+:: {
      alerts: {
        namespace: namespace,
        severity: severity,
        'for': for_,
        unavailable: unavailable,
        crashLooping: crashLooping,
        storageFull: storageFull,
        memoryPressure: memoryPressure,
        runbooks: runbooks,
        labels: labels,
        annotations: annotations,
        rules: rules,
      },
    },
  },
  rbac(rules):: { config+:: { rbac: { rules: rules } } },
  // Declares that a pod (or one of its sidecars) is a Kubernetes API client: it
  // needs the given Role `rules` AND network egress to the apiserver. Both travel
  // as cross-cutting requirements, so a consumer's own rbac() and networkPolicy()
  // compose with — rather than clobber — this grant. The egress is best-effort on
  // vanilla NetworkPolicy (it cannot name the apiserver, so it allows the given
  // TCP ports to any destination); operators on Calico/Cilium can tighten it.
  apiServerClient(rules, ports=[443, 6443]):: {
    config+:: {
      requiredRbac+: rules,
      requiredEgress+: [{ ports: [{ protocol: 'TCP', port: port } for port in ports] }],
    },
  },
  // A CLUSTER-WIDE grant: a ClusterRole and the ClusterRoleBinding tying it to the
  // workload's ServiceAccount. What an admission controller, a node agent, a
  // cluster dashboard or a scale-to-zero proxy needs, and what an ordinary tenant
  // workload must never ask for — the catalogue publishes `clusterScoped` off the
  // objects this renders, so a consumer can refuse it without reading the rules.
  //
  // `namespace` is REQUIRED and kurly refuses to guess it. A ClusterRoleBinding's
  // subject is not resolved against the object it sits beside — the binding has no
  // namespace of its own — so a subject without one grants nothing at all while
  // looking perfectly correct, which is a failure nobody notices until the
  // workload's first API call is denied.
  //
  // The objects are named `<workload>-<namespace>`, because cluster-scoped names
  // are global: two tenants deploying the same workload would otherwise share one
  // ClusterRole, and whichever applied last would quietly redefine the other's
  // permissions.
  clusterRbac(rules, namespace):: {
    config+:: { clusterRbac: { rules: rules }, clusterRbacNamespaces+: [namespace] },
  },
  // The cluster-wide counterpart of apiServerClient: a grant a CAPABILITY needs,
  // travelling as a cross-cutting requirement so a consumer's own clusterRbac()
  // composes with it instead of replacing it. It names the namespace for the same
  // reason clusterRbac() does — a capability that cannot render on its own is one
  // a workload author has to work around — and the namespaces every cluster grant
  // contributes are checked against each other rather than silently overwritten.
  clusterApiServerClient(rules, namespace, ports=[443, 6443]):: {
    config+:: {
      requiredClusterRbac+: rules,
      clusterRbacNamespaces+: [namespace],
      requiredEgress+: [{ ports: [{ protocol: 'TCP', port: port } for port in ports] }],
    },
  },

  // Host access. Each of these takes a workload out of the isolation a pod
  // normally has, and each is its own decision rather than a bundle: a runtime
  // security agent reads the node's processes but wants nothing to do with its
  // network, and a CNI is the other way round.
  //
  // A pod sharing any host namespace cannot also have its own user namespace, so
  // kurly drops hostUsers automatically rather than making a consumer discover
  // that the kubelet refuses the pod it accepted.
  //
  // hostNetwork additionally sets dnsPolicy to ClusterFirstWithHostNet unless the
  // consumer states one: without it the pod inherits the node's resolver and
  // cannot resolve a single in-cluster Service, while starting and running
  // perfectly.
  hostNetwork():: { config+:: { hostNetwork: true } },
  hostPID():: { config+:: { hostPID: true } },
  hostIPC():: { config+:: { hostIPC: true } },
  // Mounts a directory or file from the NODE. `type` is not decoration and
  // defaults to a checked one: left empty the kubelet creates whatever is
  // missing, so a mistyped path yields an empty directory and an agent that
  // reads nothing instead of a pod that fails. Use 'Directory', 'File',
  // 'Socket', or the 'OrCreate' variants when the workload genuinely means to
  // create it.
  hostPath(mountPath, path=null, type='Directory', readOnly=true):: {
    config+:: {
      hostPaths+: [{
        mountPath: mountPath,
        path: if path == null then mountPath else path,
        type: type,
        readOnly: readOnly,
      }],
    },
  },
  // Removes the container's isolation entirely: every capability, every device,
  // and the ability to reconfigure the node it runs on. A container that holds
  // this can take over the cluster, so it belongs only to software that cannot do
  // its job without it — a CNI programming the dataplane, a security agent
  // reading kernel events — and never to an application. kurly renders it rather
  // than leaving such workloads outside the library, because a hand-written
  // DaemonSet gets no policy check, no PSS verdict and no catalogue entry saying
  // what it holds; this way `pss` reports `privileged` and `clusterScoped` says
  // why. The drop-ALL and no-escalation fields are suppressed alongside it, since
  // a privileged container has neither.
  privileged():: { config+:: { privileged: true } },

  // Security escape hatches — each downgrades one default for a workload that
  // genuinely needs it. The kurly.security.* mixins relax whole PSS profiles.
  rootUser():: { config+:: { runAsNonRoot: false } },
  writableRootFilesystem():: { config+:: { readOnlyRootFilesystem: false } },
  hostUsers():: { config+:: { hostUsers: true } },
  // Allow the process to gain privileges its parent lacks — required to exec a
  // binary that carries file capabilities (e.g. an image whose entrypoint has
  // cap_net_bind_service set), which the default noNewPrivileges posture blocks.
  allowPrivilegeEscalation():: { config+:: { allowPrivilegeEscalation: true } },
  // Keep the container runtime's default Linux capabilities instead of dropping
  // ALL — the way an app that binds a privileged port (<1024) as root keeps
  // CAP_NET_BIND_SERVICE.
  keepCapabilities():: { config+:: { dropAllCapabilities: false } },
  // Grant named Linux capabilities on top of the dropped-ALL default — the way an
  // app that needs a specific privilege (a DNS server binding :53 and managing
  // routes wants NET_BIND_SERVICE and NET_ADMIN) keeps the hardened posture for
  // everything else. Composes with the drop: the capabilities are added back
  // explicitly, so the manifest states exactly which privileges the app holds.
  addCapabilities(capabilities):: { config+:: { addCapabilities: capabilities } },

  // Extra group memberships for every container in the pod — the way to reach
  // storage owned by a fixed GID the pod does not run as (a shared NFS/CephFS
  // export whose files are group-owned). Distinct from fsGroup, which changes
  // the ownership of the pod's OWN volumes; these grant access to groups that
  // already exist.
  supplementalGroups(groups):: { config+:: { supplementalGroups: groups } },

  // Pod name resolution: a resolver policy, extra nameservers/searches/options,
  // and static /etc/hosts entries for names no DNS serves. dnsPolicy 'None'
  // replaces the pod's resolv.conf wholesale, so it MUST bring its own
  // nameservers — the apiserver rejects the pod otherwise, which this catches at
  // render.
  dns(policy=null, config=null, hostAliases=[])::
    assert policy != 'None' || (config != null && std.length(std.get(config, 'nameservers', [])) > 0) :
           "kurly.dns: dnsPolicy 'None' needs config.nameservers — with no resolver the pod is rejected. "
           + 'Pass config={ nameservers: [ … ] }, or use a different dnsPolicy.';
    {
      config+:: std.prune({
        dnsPolicy: policy,
        dnsConfig: config,
        hostAliases: if hostAliases == [] then null else hostAliases,
      }),
    },
}
