// SPDX-FileCopyrightText: The kurly Authors
// SPDX-License-Identifier: 0BSD

// pasejo/server — pasejo-server, the sync server for pasejo remote stores: it
// keeps each organization's encrypted objects, encrypted index and signed
// membership log, signs people in through an OpenID Connect provider, and
// records every access in a tamper-evident audit trail. It never sees a secret,
// a secret name or a store name. A plain composable kurly.http workload on the
// signed upstream image, backed by an external PostgreSQL:
//
//   local kurly = import 'github.com/metio/kurly/main.libsonnet';
//   local cnpg = import 'github.com/metio/kurly/workloads/cnpg-cluster/cluster.libsonnet';
//   local server = import 'github.com/metio/kurly/workloads/pasejo/server.libsonnet';
//   kurly.list([
//     cnpg(name='pasejo-db', database='pasejo', owner='pasejo'),
//     server(publicUrl='https://pasejo.example.com'),
//   ])
//
// Serves the API and the browser console on :8080 — compose an exposure onto it.
//
// DATABASE: the defaults pair with a cnpg-cluster named `pasejo-db`. The
// configuration names the host, port, database and TLS mode, and the user and
// password reach libpq's PGUSER/PGPASSWORD from the `-app` Secret CloudNativePG
// mints, so no credential lands in the rendered ConfigMap. The server applies its
// own migrations on start.
//
// SECRETS: kurly authors none. `secretName` holds `master-key` (32 random bytes,
// unpadded base64url, as `pasejo-server keygen` prints it) and, when `oidc` is
// set, `oidc-client-secret`. Keep a copy of the master key offline: a server
// started with a different one signs with a different checkpoint key, which
// every client refuses.
//
// Stateless apart from caches (organizations live in PostgreSQL), so this is a
// rolling Deployment of two replicas.
local kurly = import 'github.com/metio/kurly/main.libsonnet';

// kurly's own packaging version, stamped as kurly.metio.wtf/version; the release
// pipeline overwrites version.txt with the calver. The application's version is
// app.kubernetes.io/version, which comes from the image tag.
local version = std.rstripChars(importstr './version.txt', '\n');
local defaultImage = std.rstripChars(importstr './server.image', '\n');

local configDir = '/etc/pasejo-server';
local secretDir = '/var/run/secrets/pasejo-server';

function(
  name='pasejo-server',
  image=defaultImage,
  replicas=2,
  // The URL clients and browsers reach the server at; OIDC redirects and the
  // console's links are built against it. The server refuses to start without it.
  publicUrl=null,
  dbHost='pasejo-db-rw',
  dbPort=5432,
  dbName='pasejo',
  // The Secret holding the database `username` and `password` keys — the `-app`
  // Secret CloudNativePG mints for the cluster's owner.
  dbSecret='pasejo-db-app',
  // libpq's sslmode. CloudNativePG serves TLS, so the connection is encrypted by
  // default; `verify-full` also checks the server's certificate and needs the CA
  // in `sslrootcert` through `settings.database_url`.
  dbSslMode='require',
  // The Secret holding `master-key` and, with `oidc`, `oidc-client-secret`.
  secretName='pasejo-server',
  // The identity provider people sign in through: { issuer, clientId, scopes? }.
  // Register <publicUrl>/auth/callback as its redirect URI. Null runs without
  // one, leaving workload identities and the break-glass account.
  oidc=null,
  // Further keys of config.toml, merged over the above — `workload` issuers,
  // `break_glass`, `audit`, `orgs`, `trusted_proxies`, `limits`, `apps`.
  settings={},
  // Further files beside config.toml in /etc/pasejo-server, such as the JWKS of a
  // workload issuer named by `jwks_file`. A ConfigMap, so nothing secret.
  files={},
  // The port /metrics is served on, apart from the main listener. Null serves no
  // metrics.
  metricsPort=null,
  // The tracing filter, read from RUST_LOG.
  logLevel='warn',
  resources={ requests: { cpu: '50m', memory: '64Mi' }, limits: { memory: '256Mi' } },
  labels={},
  annotations={},
)
  local config = std.prune({
    public_url: publicUrl,
    database_url: 'postgres://%s:%d/%s?sslmode=%s' % [dbHost, dbPort, dbName, dbSslMode],
    master_key_file: secretDir + '/master-key',
    metrics_listen: if metricsPort == null then null else '0.0.0.0:%d' % metricsPort,
    oidc: if oidc == null then null else {
      issuer: oidc.issuer,
      client_id: oidc.clientId,
      client_secret_file: secretDir + '/oidc-client-secret',
      scopes: std.get(oidc, 'scopes', null),
    },
  }) + settings;

  kurly.http(name, image)
  + kurly.version(version)
  + kurly.replicas(replicas)
  + kurly.port(8080)
  + kurly.servicePort(8080)
  + (if metricsPort == null then {} else kurly.extraPort('metrics', metricsPort))
  + kurly.env({ RUST_LOG: logLevel })
  + kurly.envSecretKey('PGUSER', dbSecret, 'username')
  + kurly.envSecretKey('PGPASSWORD', dbSecret, 'password')
  // The image's own nonroot account; the fsGroup lets it read the Secret's
  // files at mode 0440.
  + kurly.runAs(65532, gid=65532, fsGroup=65532)
  + kurly.config({ 'config.toml': std.manifestTomlEx(config, '  ') } + files, mountPath=configDir)
  + kurly.secretMount(secretName, secretDir, defaultMode=288)
  + kurly.startupProbe({ httpGet: { path: '/healthz', port: 'http' }, periodSeconds: 5, failureThreshold: 24 })
  // /readyz answers 200 only while the database is reachable.
  + kurly.readinessProbe({ httpGet: { path: '/readyz', port: 'http' } })
  + kurly.livenessProbe({ httpGet: { path: '/healthz', port: 'http' } })
  + kurly.resources(
    requests=std.get(resources, 'requests', {}),
    limits=std.get(resources, 'limits', {}),
  )
  + kurly.labels(labels)
  + kurly.annotations(annotations)
