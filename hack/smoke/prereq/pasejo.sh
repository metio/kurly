# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# pasejo-server reads its master key from the Secret `pasejo-server`, and kurly
# authors none: the key must be 32 random bytes as UNPADDED base64url, which no
# catalogue generator produces. This mints one for the throwaway server.
#
# The bridge needs device keys from `pasejo-bridge keygen` and an approval by an
# organization admin before it reports ready, so the deep check delivers only the
# server (stageOrder in extra.json) and the fast scenario dry-runs the bridge.
#
# Sourced with $ns set, by the fast scenario and by the deep check alike.

: "${ns:?prerequisites are sourced by kurly::prereq, which sets ns}"

master_key="$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')"
kubectl --namespace="$ns" create secret generic pasejo-server \
  --from-literal=master-key="$master_key" \
  --dry-run=client --output=yaml | kubectl apply --filename=-
