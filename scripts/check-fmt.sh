# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# jsonnetfmt in check mode across every source (empty output == clean). The
# file set lives here, so CI and a local run format-check the same files.
#
# The workload stages are *.libsonnet, and check-catalog reads stage parameters
# line by line, relying on this gate to hold them to jsonnetfmt's layout. An
# unmatched glob expands to nothing rather than to its own pattern (no workload
# ships a .jsonnet, and the literal pattern would reach jsonnetfmt as a
# filename), which is also how a wrong stage pattern could drop every stage
# without a word — so an empty stage set fails rather than passes.
shopt -s nullglob
stages=(./workloads/*/*.libsonnet)
if [ "${#stages[@]}" -eq 0 ]; then
  echo "::error::check-fmt matched no workload stage" >&2
  exit 1
fi
jsonnetfmt --test ./*.libsonnet ./lib/*.libsonnet ./catalog/*.libsonnet ./catalog/*.jsonnet ./examples/*.jsonnet ./workloads/*/*.jsonnet "${stages[@]}" ./tests/*.jsonnet
