# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# A value as a Jsonnet string literal, for the catalogue generators that write
# what a forge, a registry or a certificate states into .libsonnet source. A
# fetched value is data and must never become source: an apostrophe would close
# a hand-quoted literal and turn the rest into code the catalogue render
# evaluates. A JSON string is a Jsonnet string literal with the same meaning, so
# jq's encoding is the whole rule; jsonnetfmt then picks the quote style.
jsonnet_string() {
  jq --null-input --raw-output --arg v "$1" '$v | tojson'
}
