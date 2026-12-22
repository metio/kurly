# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# kurly's own invariants, enforced on the RENDERED manifests with conftest
# (OPA/Rego). Rego reads structured data, so it runs on the JSON jsonnet emits —
# a policy layer the general best-practice tools can't express. These rules hold
# for EVERY kurly workload regardless of which features are composed (the
# security hatches relax pod-level settings, but never these structural
# guarantees), so the suite stays green by construction and any violation is a
# real regression in the recipes.
package main

import rego.v1

# The pod-bearing kinds and where their pod spec lives.
pod_spec(obj) := obj.spec.template.spec if obj.kind in {"Deployment", "DaemonSet", "StatefulSet", "Job"}

pod_spec(obj) := obj.spec.jobTemplate.spec.template.spec if obj.kind == "CronJob"

# Every container the pod pulls an image for: init and ephemeral containers
# are pulled and run like the regular ones, so the image and memory rules
# judge them too.
containers(obj) := [c |
	spec := pod_spec(obj)
	some field in ["initContainers", "containers", "ephemeralContainers"]
	some c in object.get(spec, field, [])
]

# A reference is pinned by a digest, or by a tag: a colon in its last path
# segment. A colon before the last slash is a registry port, not a tag.
pinned(image) if contains(image, "@")

pinned(image) if regex.match(`:[^/]+$`, image)

# The kinds kurly stamps with its managed-by label.
managed := {"Deployment", "Service", "CronJob", "DaemonSet", "Ingress", "PersistentVolumeClaim", "ConfigMap", "HTTPRoute", "Gateway", "ListenerSet", "NetworkPolicy", "GlobalNetworkPolicy", "CiliumNetworkPolicy", "CiliumClusterwideNetworkPolicy", "LimitRange", "ResourceQuota", "PriorityClass"}

# Every kurly-owned object carries the managed-by label, so an operator can tell
# what kurly produced from what they hand-wrote.
deny contains msg if {
	input.kind in managed
	object.get(input.metadata, ["labels", "app.kubernetes.io/managed-by"], "") != "kurly"
	msg := sprintf("%s/%s is missing the app.kubernetes.io/managed-by=kurly label", [input.kind, input.metadata.name])
}

# Images are pinned to a tag — never :latest, never untagged — so a rollout
# deploys a known, reproducible artifact.
deny contains msg if {
	some container in containers(input)
	endswith(container.image, ":latest")
	msg := sprintf("container %q uses the :latest tag — pin a specific tag or digest", [container.name])
}

deny contains msg if {
	some container in containers(input)
	not pinned(container.image)
	msg := sprintf("container %q image %q is untagged — pin a specific tag or digest", [container.name, container.image])
}

# Every long-running container carries a memory limit, so a workload that leaks
# or bursts is OOM-capped to its own pod rather than starving its node and getting
# the neighbours evicted. Only memory is required: CPU is deliberately
# request-only (a CPU limit throttles idle headroom; the request already splits
# CPU fairly under contention). Guaranteed by base.core's default resources, so
# this holds for every workload unless a feature strips the limit — which is the
# regression this catches.
deny contains msg if {
	some container in containers(input)
	object.get(container, ["resources", "limits", "memory"], "") == ""
	msg := sprintf("container %q has no memory limit — cap a noisy neighbour to its own pod", [container.name])
}

# Selector stability: a Deployment/DaemonSet matchLabels carries only the stable
# identity keys. User labels (from kurly.labels) reach metadata and the pod
# template but must never leak into an immutable selector, or a later
# `kubectl apply` that changes a label fails on the immutable field.
stable_selector_keys := {"name", "app.kubernetes.io/name"}

deny contains msg if {
	input.kind in {"Deployment", "DaemonSet"}
	some key in object.keys(input.spec.selector.matchLabels)
	not key in stable_selector_keys
	msg := sprintf("%s/%s selector matchLabels has the volatile key %q — selectors must stay stable", [input.kind, input.metadata.name, key])
}

# Every pod volume name is a DNS-1123 label. The apiserver refuses anything
# else, and kubeconform checks no pattern on the field, so this is the only
# gate that sees a dotted Secret name leak into a volume name.
deny contains msg if {
	spec := pod_spec(input)
	some volume in object.get(spec, "volumes", [])
	not regex.match(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`, volume.name)
	msg := sprintf("%s/%s volume %q is not a DNS-1123 label", [input.kind, input.metadata.name, volume.name])
}

# No two volumes of one pod share a name, so no volume can stand in for another.
deny contains msg if {
	spec := pod_spec(input)
	volumes := object.get(spec, "volumes", [])
	some i, j
	i < j
	volumes[i].name == volumes[j].name
	msg := sprintf("%s/%s declares the volume %q twice", [input.kind, input.metadata.name, volumes[i].name])
}

# A mounted volume and its container mount agree on the volume name, so a rename
# can never leave a mount dangling — in an init, regular or ephemeral container
# alike. A StatefulSet's claim templates are volumes its pods mount too.
deny contains msg if {
	spec := pod_spec(input)
	templates := {t.metadata.name | input.kind == "StatefulSet"; some t in object.get(input.spec, "volumeClaimTemplates", [])}
	volume_names := {v.name | some v in object.get(spec, "volumes", [])} | templates
	some container in containers(input)
	some mount in object.get(container, "volumeMounts", [])
	not mount.name in volume_names
	msg := sprintf("%s/%s container %q mounts %q, which has no matching volume", [input.kind, input.metadata.name, container.name, mount.name])
}
