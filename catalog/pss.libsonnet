// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// Which bar of the Kubernetes Pod Security Standards a stage clears, evaluated
// against what it RENDERS rather than against what its recipes intended.
//
// This is a different claim from `posture` and a much more portable one. `posture`
// reports four knobs kurly happens to set; PSS is a published, versioned
// definition that every Kubernetes operator already knows, enforced by an
// admission controller shipped with the cluster. "Clears restricted" means
// something to somebody who has never heard of this catalogue.
//
// The controls below are the ones the standard names, in its own vocabulary, so
// a failure can be looked up rather than interpreted. Each is checked over every
// pod template the stage renders and over every container in it — regular, init
// and ephemeral alike, because the admission controller checks all three and a
// privileged init container makes the whole pod privileged.
//
// A stage that renders no pod template reports null. Its pods belong to an
// operator, which decides their security context, and reading that silence as
// "privileged" would libel a workload nobody measured.
//
// Kept in its own file so the assertion suite can exercise the controls directly
// against synthetic workloads, rather than only through whatever the catalogue
// happens to contain. A rule this long that is only ever exercised by real data
// is one whose edge cases nobody has tried.
//
// The baseline controls follow Kubernetes 1.35, the version lib/k.libsonnet pins,
// as release-1.35 of kubernetes/pod-security-admission (policy/check_*.go)
// implements them: AppArmor and the SELinux type are allow-lists, the safe
// sysctls stop at the 1.32 set (tcp_slow_start_after_idle and tcp_notsent_lowat
// arrive in 1.37), and container_engine_t is an allowed type. When the pin moves,
// re-read check_sysctls.go, check_seLinuxOptions.go and check_appArmorProfile.go.
{
  // The pod templates a manifest set renders. Shared with the catalog's other
  // derived facts so there is ONE definition: a second copy would drift the day
  // a new controller kind appeared, and drift silently.
  podTemplates(items):: [
    if m.kind == 'CronJob' then m.spec.jobTemplate.spec.template else m.spec.template
    for m in items
    if std.member(['Deployment', 'StatefulSet', 'DaemonSet', 'Job', 'CronJob'], m.kind)
  ],

  // Two entry points over one implementation.
  //
  //   of(items)      what a stage RENDERS — the pod templates in its manifests.
  //   ofPods(pods)   what an OPERATOR RAN — real pods taken off a cluster, for
  //                  the stages that render only a custom resource and so have
  //                  no template to read.
  //
  // A pod's `spec` is the same shape a template's is, so both reduce to the same
  // evaluation. They are kept as separate entry points rather than one clever
  // one because the two produce DIFFERENT KINDS OF EVIDENCE — derived from what
  // we wrote, versus measured from what ran — and a catalogue that let them
  // share a field would be claiming the second while holding the first.
  of(items):: $.evaluate($.podTemplates(items)),
  ofPods(pods):: $.evaluate([{ metadata: std.get(p, 'metadata', {}), spec: p.spec } for p in pods]),

  evaluate(tmpls)::
    if tmpls == [] then null
    else
      // Every container the admission controller would look at.
      local allContainers(t) =
        std.get(t.spec, 'containers', [])
        + std.get(t.spec, 'initContainers', [])
        + std.get(t.spec, 'ephemeralContainers', []);
      local podSec(t) = std.get(t.spec, 'securityContext', {});
      local ctrSec(c) = std.get(c, 'securityContext', {});
      // A container's effective value: its own if set, otherwise the pod's.
      local effective(t, c, field) =
        if std.objectHas(ctrSec(c), field) then ctrSec(c)[field]
        else std.get(podSec(t), field, null);

      // ── baseline ──────────────────────────────────────────────────────────────
      local baselineCapabilities = std.set([
        'AUDIT_WRITE',
        'CHOWN',
        'DAC_OVERRIDE',
        'FOWNER',
        'FSETID',
        'KILL',
        'MKNOD',
        'NET_BIND_SERVICE',
        'SETFCAP',
        'SETGID',
        'SETPCAP',
        'SETUID',
        'SYS_CHROOT',
      ]);
      // The safe sysctls of Kubernetes 1.35 (release-1.35 check_sysctls.go).
      local allowedSysctls = std.set([
        'kernel.shm_rmid_forced',
        'net.ipv4.ip_local_port_range',
        'net.ipv4.ip_unprivileged_port_start',
        'net.ipv4.tcp_syncookies',
        'net.ipv4.ping_group_range',
        'net.ipv4.ip_local_reserved_ports',
        'net.ipv4.tcp_keepalive_time',
        'net.ipv4.tcp_fin_timeout',
        'net.ipv4.tcp_keepalive_intvl',
        'net.ipv4.tcp_keepalive_probes',
        'net.ipv4.tcp_rmem',
        'net.ipv4.tcp_wmem',
      ]);
      local allowedSELinuxTypes = std.set(['', 'container_t', 'container_init_t', 'container_kvm_t', 'container_engine_t']);
      local badSELinux(sc) =
        local o = std.get(sc, 'seLinuxOptions', null);
        o != null && (
          !std.member(allowedSELinuxTypes, std.get(o, 'type', ''))
          || std.get(o, 'user', '') != ''
          || std.get(o, 'role', '') != ''
        );
      local badAppArmor(sc) =
        local o = std.get(sc, 'appArmorProfile', null);
        o != null && !std.member(['RuntimeDefault', 'Localhost'], std.get(o, 'type', ''));
      local appArmorAnnotationPrefix = 'container.apparmor.security.beta.kubernetes.io/';
      local appArmorAnnotationAllowed(v) =
        v == '' || v == 'runtime/default' || std.startsWith(v, 'localhost/');
      // kubectl gives a missing or a null `annotations`; both mean none.
      local annotationsOf(t) =
        local a = std.get(std.get(t, 'metadata', {}), 'annotations', null);
        if a == null then {} else a;
      local hostProcess(sc) = std.get(std.get(sc, 'windowsOptions', {}), 'hostProcess', false) == true;
      local hostSet(handler) =
        handler != null && std.any([
          std.get(std.get(handler, k, {}), 'host', '') != ''
          for k in ['httpGet', 'tcpSocket']
        ]);

      local anyTmpl(pred) = std.any([pred(t) for t in tmpls]);
      local anyCtr(pred) = std.any([pred(t, c) for t in tmpls for c in allContainers(t)]);

      local baselineFailures = std.prune([
        if anyTmpl(function(t) std.any([std.get(t.spec, f, false) == true for f in ['hostNetwork', 'hostPID', 'hostIPC']]))
        then 'hostNamespaces' else null,
        if anyCtr(function(t, c) std.get(ctrSec(c), 'privileged', false) == true)
        then 'privileged' else null,
        if anyCtr(function(t, c) std.length(std.setDiff(
          std.set(std.get(std.get(ctrSec(c), 'capabilities', {}), 'add', [])), baselineCapabilities
        )) > 0) then 'capabilities' else null,
        if anyTmpl(function(t) std.any([std.objectHas(v, 'hostPath') for v in std.get(t.spec, 'volumes', [])]))
        then 'hostPathVolumes' else null,
        if anyCtr(function(t, c) std.any([
          std.get(p, 'hostPort', 0) != 0
          for p in std.get(c, 'ports', [])
        ])) then 'hostPorts' else null,
        if anyCtr(function(t, c) std.get(ctrSec(c), 'procMount', 'Default') != 'Default')
        then 'procMount' else null,
        // Unconfined is the only seccomp value baseline rejects; unset is allowed.
        if anyTmpl(function(t) std.get(std.get(podSec(t), 'seccompProfile', {}), 'type', '') == 'Unconfined')
           || anyCtr(function(t, c) std.get(std.get(ctrSec(c), 'seccompProfile', {}), 'type', '') == 'Unconfined')
        then 'seccompProfile' else null,
        if anyTmpl(function(t) std.any([
          !std.member(allowedSysctls, std.get(s, 'name', ''))
          for s in std.get(podSec(t), 'sysctls', [])
        ])) then 'sysctls' else null,
        // Pod-level and each container's own object are judged separately, as
        // the admission controller does; no effective-value merging here.
        if anyTmpl(function(t) badSELinux(podSec(t))) || anyCtr(function(t, c) badSELinux(ctrSec(c)))
        then 'seLinuxOptions' else null,
        if anyTmpl(function(t) badAppArmor(podSec(t))
                               || std.any([
                                 std.startsWith(k, appArmorAnnotationPrefix)
                                 && !appArmorAnnotationAllowed(annotationsOf(t)[k])
                                 for k in std.objectFields(annotationsOf(t))
                               ]))
           || anyCtr(function(t, c) badAppArmor(ctrSec(c)))
        then 'appArmorProfile' else null,
        if anyTmpl(function(t) hostProcess(podSec(t))) || anyCtr(function(t, c) hostProcess(ctrSec(c)))
        then 'windowsHostProcess' else null,
        if anyCtr(function(t, c) std.any(
          [hostSet(std.get(c, p, null)) for p in ['livenessProbe', 'readinessProbe', 'startupProbe']]
          + [hostSet(std.get(std.get(c, 'lifecycle', {}), h, null)) for h in ['postStart', 'preStop']]
        )) then 'hostProbesAndHostLifecycle' else null,
      ]);

      // ── restricted, which is baseline plus these ──────────────────────────────
      local restrictedVolumeTypes = std.set([
        'configMap',
        'csi',
        'downwardAPI',
        'emptyDir',
        'ephemeral',
        'persistentVolumeClaim',
        'projected',
        'secret',
      ]);
      // A volume's type is whichever key it carries besides its name.
      local volumeTypeOf(v) = std.setDiff(std.set(std.objectFields(v)), std.set(['name']));

      local restrictedFailures = std.prune([
        if anyTmpl(function(t) std.any([
          std.length(std.setDiff(volumeTypeOf(v), restrictedVolumeTypes)) > 0
          for v in std.get(t.spec, 'volumes', [])
        ])) then 'volumeTypes' else null,
        if anyCtr(function(t, c) std.get(ctrSec(c), 'allowPrivilegeEscalation', true) != false)
        then 'allowPrivilegeEscalation' else null,
        if anyCtr(function(t, c) effective(t, c, 'runAsNonRoot') != true)
        then 'runAsNonRoot' else null,
        if anyCtr(function(t, c) effective(t, c, 'runAsUser') == 0)
        then 'runAsUser' else null,
        // Restricted requires seccomp to be SET, not merely not-Unconfined.
        if anyCtr(function(t, c)
          local ctr = std.get(std.get(ctrSec(c), 'seccompProfile', {}), 'type', null);
          local pod = std.get(std.get(podSec(t), 'seccompProfile', {}), 'type', null);
          local eff = if ctr != null then ctr else pod;
          !std.member(['RuntimeDefault', 'Localhost'], std.get({ v: eff }, 'v', '')))
        then 'seccompProfile' else null,
        // Must drop ALL; only NET_BIND_SERVICE may then be added back.
        if anyCtr(function(t, c)
          local caps = std.get(ctrSec(c), 'capabilities', {});
          !std.member(std.get(caps, 'drop', []), 'ALL')
          || std.length(std.setDiff(std.set(std.get(caps, 'add', [])), std.set(['NET_BIND_SERVICE']))) > 0)
        then 'capabilities' else null,
      ]);

      if baselineFailures != [] then { level: 'privileged', violates: baselineFailures }
      else if restrictedFailures != [] then { level: 'baseline', violates: restrictedFailures }
      else { level: 'restricted', violates: [] },
}
