#!/usr/bin/env bash
# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# e2e for the pasejo workload. The server boots against the throwaway PostgreSQL,
# reading the user and password from the `pasejo-db-app` Secret kurly::postgres
# publishes in place of CloudNativePG's, and the master key hack/smoke/prereq/
# pasejo.sh mints. The throwaway database serves plaintext, so the boot asks for
# sslmode=disable, with the same parameters extra.json hands the deep check.
#
# The bridge cannot become Ready in a smoke: it answers /readyz only once an
# organization admin has approved its device on a running server, which takes an
# organization, a signed-in admin and the pasejo CLI. Its manifests are dry-run
# against the live apiserver instead, which checks the projected token volume and
# the rest of the pod spec without waiting for an approval that cannot come.
cd "$(dirname "$0")/../.."
# shellcheck source=hack/smoke/lib.sh
source hack/smoke/lib.sh
kurly::vendor

ns="$(kurly::namespace_unique kurly-pasejo)"
kurly::namespace "$ns"

kurly::postgres "$ns" pasejo-db-rw pasejo pasejo

kurly::prereq pasejo "$ns"

kurly::boot workloads/pasejo/server.libsonnet "$ns" "" \
  "publicUrl='http://pasejo-server:8080', dbSslMode='disable'"

echo "== dry-run workloads/pasejo/bridge.libsonnet against the apiserver =="
kurly::render workloads/pasejo/bridge.libsonnet "+ k.hostUsers()" \
  "server='http://pasejo-server:8080', org='smoke', genesis='smoke', credentials=[{ tenant: 'smoke', token_sha256: '$(printf '0%.0s' {1..64})' }]" \
  | kubectl apply --namespace="$ns" --server-side --dry-run=server --filename=-
