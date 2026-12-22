# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The PodMonitor twin of the ServiceMonitor port rule: a PodMonitor scrapes a
# CONTAINER port by name, and a name no selected pod declares yields a monitor
# Prometheus wires up and never scrapes. Runs over the combined render, in the
# same namespace as servicemonitor.rego.
package combined

import rego.v1

pod_monitors := [o | some o in objects; o.kind == "PodMonitor"]

template_of(o) := o.spec.template if {
	o.kind in {"Deployment", "StatefulSet", "DaemonSet", "Job"}
}

template_of(o) := o.spec.jobTemplate.spec.template if {
	o.kind == "CronJob"
}

pod_templates := [t | some o in objects; t := template_of(o)]

# A PodMonitor selects a pod template when its labels carry every matchLabels
# pair.
selects_pod(pm, tpl) if {
	every key, val in pm.spec.selector.matchLabels {
		tpl.metadata.labels[key] == val
	}
}

container_port_named(tpl, name) if {
	some c in array.concat(object.get(tpl.spec, "containers", []), object.get(tpl.spec, "initContainers", []))
	some port in c.ports
	port.name == name
}

pod_port_served(pm, name) if {
	some tpl in pod_templates
	selects_pod(pm, tpl)
	container_port_named(tpl, name)
}

deny contains msg if {
	some pm in pod_monitors
	some endpoint in pm.spec.podMetricsEndpoints
	not pod_port_served(pm, endpoint.port)
	msg := sprintf("PodMonitor/%s scrapes port %q, which no container of a pod it selects declares — Prometheus would wire it up and never scrape it", [pm.metadata.name, endpoint.port])
}
