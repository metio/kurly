<!--
SPDX-FileCopyrightText: The kurly Authors
SPDX-License-Identifier: 0BSD
-->

# pasejo

[pasejo](https://github.com/metio/pasejo) is a password manager whose remote stores sync through `pasejo-server`. The server keeps encrypted objects, encrypted indexes and signed membership logs, signs people in through an OpenID Connect provider and records every access in a tamper-evident audit trail; it never sees a secret, a secret name or a store name. `pasejo-bridge` serves single secret values of those stores to the Generic Webhook provider of [external-secrets-operator](https://external-secrets.io/). Both stages run the signed upstream images as uid 65532 with a read-only root filesystem, and kurly authors no Secret for either.

## Server

The server keeps its data in PostgreSQL. Its defaults pair with a [cnpg-cluster](../cnpg-cluster/) named `pasejo-db`: the rendered `config.toml` names the host, port, database and `sslmode`, and the server reads the user and password from the `username` and `password` keys of the `pasejo-db-app` Secret CloudNativePG mints, as `PGUSER` and `PGPASSWORD`. It applies its migrations on start, and it is stateless apart from caches, so it runs as a rolling Deployment of two replicas.

```jsonnet
local kurly = import 'github.com/metio/kurly/main.libsonnet';
local cnpg = import 'github.com/metio/kurly/workloads/cnpg-cluster/cluster.libsonnet';
local server = import 'github.com/metio/kurly/workloads/pasejo/server.libsonnet';
kurly.list([
  cnpg(name='pasejo-db', database='pasejo', owner='pasejo'),
  server(
    publicUrl='https://pasejo.example.com',
    oidc={ issuer: 'https://id.example.com', clientId: 'pasejo' },
    settings={ trusted_proxies: ['10.0.0.0/8'] },
  )
  + kurly.expose.gateway('pasejo.example.com', 'shared-gateway'),
])
```

The Secret named by `secretName` (`pasejo-server`) holds `master-key` and, when `oidc` is set, `oidc-client-secret`. The master key derives the server's checkpoint signing key, so create it once and keep a copy offline: a server started with a different one signs with a key every client refuses.

```sh
podman run --rm ghcr.io/metio/pasejo-server:<version> keygen > master-key
kubectl create secret generic pasejo-server --from-file=master-key --from-literal=oidc-client-secret=<secret>
```

Register `<publicUrl>/auth/callback` as the redirect URI at the identity provider. Behind a gateway, list its networks in `trusted_proxies`, so audit events, sign-in rate limits and the break-glass networks see the client's address. `settings` takes the other tables of `config.toml` (`workload`, `break_glass`, `audit`, `orgs`, `limits`, `apps`), and `files` adds files beside it in `/etc/pasejo-server`, such as the JWKS a `[[workload]]` issuer reads through `jwks_file`. `metricsPort` serves `/metrics` on a port of its own; the main listener never serves it. `/readyz` answers 200 only while the database is reachable.

`dbSslMode` defaults to `require`, which encrypts the connection without checking the server's certificate. The administrative commands run in the same image: `kubectl exec deploy/pasejo-server -- pasejo-server break-glass create`.

## Bridge

The bridge runs as a machine device of one organization. Create its device keys and one credential per tenant with the `pasejo-bridge` binary, then deploy it beside external-secrets-operator:

```sh
pasejo-bridge keygen --output device.json
kubectl create secret generic pasejo-bridge-device --from-file=device.json
pasejo-bridge credential --tenant team-a
```

```jsonnet
local kurly = import 'github.com/metio/kurly/main.libsonnet';
local bridge = import 'github.com/metio/kurly/workloads/pasejo/bridge.libsonnet';
kurly.list(
  bridge(
    server='https://pasejo.example.com',
    org='<organization identifier>',
    genesis='<genesis hash>',
    label='cluster-1',
    credentials=[{ tenant: 'team-a', token_sha256: '<token_sha256 printed by pasejo-bridge credential>' }],
  )
  + kurly.network.kubernetes(allowFrom=[{ namespace: 'external-secrets', ports: [8080] }])
)
```

`org` and `genesis` are the `id` and `genesis` values `pasejo org join` stored for the organization. The configuration keeps only the SHA-256 of each bearer token, so it is a ConfigMap; the device keys come from `deviceSecret`. The bridge serves plain HTTP inside the cluster, which is why the example admits external-secrets-operator's namespace and nothing else.

The bridge signs in with a token for its own ServiceAccount (`pasejo-bridge`), issued for the audience `pasejo-server` and rotated by the kubelet. The server maps it to a machine name through a workload issuer whose `issuer` is the cluster's service-account issuer, for example `settings={ workload: [{ issuer: 'https://kubernetes.default.svc.cluster.local', jwks_file: '/etc/pasejo-server/jwks.json', rules: [{ subject: 'system:serviceaccount:pasejo:pasejo-bridge', machine: 'cluster-1' }] }] }` with the cluster's JWKS (`kubectl get --raw /openid/v1/jwks`) passed through `files`. Until an admin approves the device, every read answers 503 and `/readyz` keeps the pod out of the Service:

```sh
pasejo org role machine:cluster-1 member
pasejo org approve <device> --fingerprint "<fingerprint from keygen>"
pasejo store grant machine:cluster-1 reader --store prod
```

Each tenant namespace then gets its credential and a SecretStore pointing at the bridge's Service:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: pasejo-bridge-credential
  namespace: team-a
  labels:
    external-secrets.io/type: webhook
stringData:
  token: "<token printed by pasejo-bridge credential>"
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: pasejo
  namespace: team-a
spec:
  provider:
    webhook:
      url: "http://pasejo-bridge.pasejo.svc:8080/v1/secrets/prod/{{ .remoteRef.key }}"
      result:
        jsonPath: "$.value"
      headers:
        Authorization: "Bearer {{ .auth.token }}"
      secrets:
        - name: auth
          secretRef:
            name: pasejo-bridge-credential
```

An `ExternalSecret` referencing the `pasejo` SecretStore then reads `remoteRef.key: db/production` from the store `prod`. The bridge answers 404, which triggers the ExternalSecret's `deletionPolicy`, only for a name absent from an index it fetched and verified.

Both stages log at `warn` through `RUST_LOG`; set `logLevel` to `info` or `debug` to investigate.

<!-- BEGIN generated: jaas-deploy -->

## Maturity

**e2e** — this workload is deployed to a live cluster by a smoke scenario and observed reaching readiness, on top of its test coverage.

## Deploy with JaaS

Make the kurly library and this workload importable as `JsonnetLibrary`s, render
each stages with a `JsonnetSnippet`, and roll them out with a `StageSet`. Both images
are single-layer, so a plain Flux `OCIRepository` pulls each one directly.

```yaml
# The kurly library (recipes) and this workload (source), both single-layer
# images from their release pipelines, pulled by plain OCIRepositories.
#
# Pinned by VERSION, not by `latest`: a moveable tag means the source you
# render can change under you between reconciles, and there is no saying
# afterwards which one produced what is running. Renovate keeps these
# current, and can pin the digest on top if reproducibility has to survive a
# retagged registry. The catalog names the version each release published.
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata: { name: kurly, namespace: pasejo }
spec: { interval: 12h, url: oci://ghcr.io/metio/kurly, ref: { tag: 2026.7.29 } }
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata: { name: kurly-pasejo, namespace: pasejo }
spec: { interval: 12h, url: oci://ghcr.io/metio/kurly/workloads/pasejo, ref: { tag: 2026.7.29 } }
---
apiVersion: jaas.metio.wtf/v1
kind: JsonnetLibrary
metadata: { name: kurly, namespace: pasejo }
spec: { sourceRef: { kind: OCIRepository, name: kurly } }
---
apiVersion: jaas.metio.wtf/v1
kind: JsonnetLibrary
metadata: { name: kurly-pasejo, namespace: pasejo }
spec: { sourceRef: { kind: OCIRepository, name: kurly-pasejo } }
---
apiVersion: jaas.metio.wtf/v1
kind: JsonnetSnippet
metadata: { name: pasejo-bridge, namespace: pasejo }
spec:
  serviceAccountName: pasejo-renderer
  files:
    main.jsonnet: |
      local kurly = import 'github.com/metio/kurly/main.libsonnet';
      local bridge = import 'github.com/metio/kurly/workloads/pasejo/bridge.libsonnet';
      // Compose your exposure and any + features here, then render.
      kurly.list(bridge())
  libraries:
    - { kind: JsonnetLibrary, name: kurly, importPath: github.com/metio/kurly }
    - { kind: JsonnetLibrary, name: kurly-pasejo, importPath: github.com/metio/kurly/workloads/pasejo }
---
apiVersion: jaas.metio.wtf/v1
kind: JsonnetSnippet
metadata: { name: pasejo-server, namespace: pasejo }
spec:
  serviceAccountName: pasejo-renderer
  files:
    main.jsonnet: |
      local kurly = import 'github.com/metio/kurly/main.libsonnet';
      local server = import 'github.com/metio/kurly/workloads/pasejo/server.libsonnet';
      // Compose your exposure and any + features here, then render.
      kurly.list(server())
  libraries:
    - { kind: JsonnetLibrary, name: kurly, importPath: github.com/metio/kurly }
    - { kind: JsonnetLibrary, name: kurly-pasejo, importPath: github.com/metio/kurly/workloads/pasejo }
```

A `StageSet` deploys the stages in order, pinning artifact revisions at the start of
the run and gating each stage before the next.

```yaml
apiVersion: stages.metio.wtf/v1
kind: StageSet
metadata: { name: pasejo, namespace: pasejo }
spec:
  serviceAccountName: pasejo-deployer
  rollbackOnFailure: true
  # stageset gives a stage FIVE MINUTES unless told otherwise, which is shorter
  # than a first deploy takes for anything that migrates a database before it
  # serves. Paired with rollbackOnFailure that is not merely a failed check: the
  # stage is rolled back mid-migration, the retry starts over, and it never
  # converges. Raise it past the startup budget the workload itself allows.
  timeout: 15m
  stages:
    - name: bridge
      sourceRef:
        apiVersion: jaas.metio.wtf/v1
        kind: JsonnetSnippet
        name: pasejo-bridge
      readyChecks:
        checks:
          - { apiVersion: apps/v1, kind: Deployment, name: pasejo-bridge }
    - name: server
      sourceRef:
        apiVersion: jaas.metio.wtf/v1
        kind: JsonnetSnippet
        name: pasejo-server
      readyChecks:
        checks:
          - { apiVersion: apps/v1, kind: Deployment, name: pasejo-server }
```

<!-- END generated: jaas-deploy -->
