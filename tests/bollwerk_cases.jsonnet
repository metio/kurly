// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// Cases for scripts/check-bollwerk.sh: whether ONE named bollwerk policy warns
// on a manifest when every binding is Warn. Each case asserts a single policy,
// because a bare pod also trips several unrelated ones and an exact set of
// warnings would break on every unrelated policy change.
local container(extra={}) = {
  name: 'app',
  image: 'docker.io/library/busybox:1.37',
} + extra;

local podSpec(spec) = { serviceAccountName: 'app' } + spec;

local deployment(name, spec) = {
  apiVersion: 'apps/v1',
  kind: 'Deployment',
  metadata: { name: name },
  spec: {
    selector: { matchLabels: { app: name } },
    template: {
      metadata: { labels: { app: name } },
      spec: podSpec(spec),
    },
  },
};

local pod(name, spec) = {
  apiVersion: 'v1',
  kind: 'Pod',
  metadata: { name: name },
  spec: podSpec(spec),
};

[
  {
    name: 'deployment-unsafe-sysctl',
    policy: 'restrict-kernel-access',
    warns: true,
    manifest: deployment(self.name, {
      securityContext: { sysctls: [{ name: 'kernel.msgmax', value: '65536' }] },
      containers: [container()],
    }),
  },
  {
    name: 'pod-allowed-sysctl',
    policy: 'restrict-kernel-access',
    warns: false,
    manifest: pod(self.name, {
      securityContext: { sysctls: [{ name: 'net.ipv4.tcp_syncookies', value: '1' }] },
      containers: [container()],
    }),
  },
  {
    name: 'deployment-envfrom-configmap-no-prefix',
    policy: 'require-secrets-in-secret',
    warns: false,
    manifest: deployment(self.name, {
      containers: [container({ envFrom: [{ configMapRef: { name: 'settings' } }] })],
    }),
  },
  {
    name: 'deployment-envfrom-configmap-sensitive-prefix',
    policy: 'require-secrets-in-secret',
    warns: true,
    manifest: deployment(self.name, {
      containers: [container({ envFrom: [{ configMapRef: { name: 'settings' }, prefix: 'SECRET_' }] })],
    }),
  },
  {
    name: 'deployment-envfrom-secret-sensitive-prefix',
    policy: 'require-secrets-in-secret',
    warns: false,
    manifest: deployment(self.name, {
      containers: [container({ envFrom: [{ secretRef: { name: 'creds' }, prefix: 'SECRET_' }] })],
    }),
  },
]
