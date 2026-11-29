// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// pasejo/bridge — pasejo-bridge, which serves single secret values of pasejo
// remote stores to the Generic Webhook provider of external-secrets-operator. It
// runs as a machine device of one organization on a pasejo server and decrypts
// on its own, so the server never sees a value; the server records every read
// under the tenant whose bearer token the request carried. A plain composable
// kurly.http workload on the signed upstream image:
//
//   local kurly = import 'github.com/metio/kurly/main.libsonnet';
//   local bridge = import 'github.com/metio/kurly/workloads/pasejo/bridge.libsonnet';
//   kurly.list(bridge(
//     server='https://pasejo.example.com',
//     org='<organization identifier>',
//     genesis='<genesis hash>',
//     credentials=[{ tenant: 'team-a', token_sha256: '<sha256 of the token>' }],
//   ))
//
// Serves GET /v1/secrets/<store>/<name> on :8080 inside the cluster; it is not
// meant to be exposed. Compose a NetworkPolicy that admits external-secrets-
// operator only, since the bearer tokens and the values travel in plain HTTP.
//
// IDENTITY: the bridge signs in with a token for its own ServiceAccount, issued
// for `audience` and rotated by the kubelet. The server's `[[workload]]` rules map
// `system:serviceaccount:<namespace>:<name>` to a machine name. The pod carries no
// apiserver token.
//
// SECRETS: kurly authors none. `deviceSecret` holds `device.json`, the device
// keys `pasejo-bridge keygen` writes. The credentials keep only the SHA-256 of
// each tenant's bearer token, so the configuration is a ConfigMap.
//
// Until an organization admin approves the device, every read answers 503 and
// /readyz keeps the pod out of the Service. One replica by default: every
// replica signs in as the same device and reads are serialized per process.
local kurly = import 'github.com/metio/kurly/main.libsonnet';

// kurly's own packaging version, stamped as kurly.metio.wtf/version; the release
// pipeline overwrites version.txt with the calver. The application's version is
// app.kubernetes.io/version, which comes from the image tag.
local version = std.rstripChars(importstr './version.txt', '\n');
local defaultImage = std.rstripChars(importstr './bridge.image', '\n');

local configDir = '/etc/pasejo-bridge';
local deviceDir = '/var/run/secrets/pasejo-bridge';
local tokenDir = '/var/run/secrets/pasejo';

function(
  name='pasejo-bridge',
  image=defaultImage,
  replicas=1,
  // The pasejo server's base URL.
  server=null,
  // The organization's `id` and `genesis` hash, as `pasejo org join` stored them
  // in the `[[servers.orgs]]` table of the pasejo configuration. The bridge
  // verifies the membership log against that hash on every read.
  org=null,
  genesis=null,
  // The device label approvers see. Null keeps the bridge's default.
  label=null,
  // [{ tenant, token_sha256 }], one per tenant, as `pasejo-bridge credential
  // --tenant <tenant>` prints them. The bridge refuses to start without one.
  credentials=[],
  // The Secret holding `device.json`.
  deviceSecret='pasejo-bridge-device',
  // The audience of the ServiceAccount token, which the server's workload issuer
  // must expect.
  audience='pasejo-server',
  // Further keys of config.toml, merged over the above (`timeout_seconds`).
  settings={},
  // The tracing filter, read from RUST_LOG.
  logLevel='warn',
  resources={ requests: { cpu: '20m', memory: '32Mi' }, limits: { memory: '128Mi' } },
  labels={},
  annotations={},
)
  local config = std.prune({
    server: server,
    org: org,
    genesis: genesis,
    label: label,
    device_file: deviceDir + '/device.json',
    workload_token_file: tokenDir + '/token',
    credentials: credentials,
  }) + settings;

  kurly.http(name, image)
  + kurly.version(version)
  + kurly.replicas(replicas)
  + kurly.port(8080)
  + kurly.servicePort(8080)
  + kurly.env({ RUST_LOG: logLevel })
  // The image's own nonroot account; the fsGroup lets it read the device keys
  // at mode 0440.
  + kurly.runAs(65532, gid=65532, fsGroup=65532)
  + kurly.config({ 'config.toml': std.manifestTomlEx(config, '  ') }, mountPath=configDir)
  + kurly.secretMount(deviceSecret, deviceDir, defaultMode=288)
  + kurly.serviceAccountToken(tokenDir, audience)
  // /readyz answers 200 only once the device is active.
  + kurly.readinessProbe({ httpGet: { path: '/readyz', port: 'http' } })
  + kurly.livenessProbe({ httpGet: { path: '/healthz', port: 'http' } })
  + kurly.resources(
    requests=std.get(resources, 'requests', {}),
    limits=std.get(resources, 'limits', {}),
  )
  + kurly.labels(labels)
  + kurly.annotations(annotations)
