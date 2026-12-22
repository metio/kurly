# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The catalogue generators write values a forge, a registry or a certificate
# states into .libsonnet source, and the refresh workflow merges what they write
# unattended. A value is data: whatever characters it carries, the generated file
# must evaluate back to exactly that value and never to code. This runs each
# generator offline against stub curl/skopeo/cosign/openssl answering hostile
# values, on the freshly asked path and on the path that carries a previous
# answer forward, and compares what the written file evaluates to.
#
# Every fixture holds a catalog/planted.txt, so a payload that did become code
# and ran its importstr shows up as a wrong value rather than as an evaluation error.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

stubs="$work/bin"
mkdir -p "$stubs"
# Each stub answers from files under $STUB_DATA, chosen by what it was asked.
cat >"$stubs/curl" <<'EOF'
#!/usr/bin/env bash
for url; do :; done
cat "$STUB_DATA/curl/${url##*/}"
EOF
cat >"$stubs/skopeo" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" --raw "*) cat "$STUB_DATA/skopeo-raw.json" ;;
  *) cat "$STUB_DATA/skopeo.json" ;;
esac
EOF
cat >"$stubs/cosign" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  verify) exit 0 ;;
  download) cat "$STUB_DATA/bundle.json" ;;
esac
EOF
cat >"$stubs/openssl" <<'EOF'
#!/usr/bin/env bash
cat "$STUB_DATA/cert.txt"
EOF
chmod +x "$stubs"/*

apostrophe="it's"
backslash='a\b'
quote='a"b'
newline=$'line one\nline two'
payload="https://example.org/' + (importstr 'planted.txt') + '"
# A certificate identity is read up to the first space or comma, so the payload
# it can carry is the same one written without them.
tight_payload="https://example.org/'+(importstr'planted.txt')+'"

failures=0
fail() {
  echo "::error::$1" >&2
  failures=$((failures + 1))
}

# fixture <name>: a fresh directory holding planted.txt, with STUB_DATA set.
fixture() {
  dir="$work/$1"
  mkdir -p "$dir/stub/curl" "$dir/catalog"
  # importstr resolves beside the importing file, which is under catalog/.
  printf 'PLANTED' >"$dir/catalog/planted.txt"
  export STUB_DATA="$dir/stub"
}

# run_generator <script> [VAR=value...]: runs the real generator from the
# fixture, with the stubs first on PATH.
run_generator() {
  local script="$1"
  shift
  if ! (cd "$dir" && env PATH="$stubs:$PATH" "$@" bash "$repo/scripts/$script") >"$dir/log" 2>&1; then
    fail "$script exited non-zero: $(tail -3 "$dir/log" | tr '\n' ' ')"
    return 1
  fi
}

# expect <file> <jq path> <value>: the file evaluates to exactly that value.
expect() {
  local file="$1" path="$2" value="$3" got
  if ! got="$(cd "$dir" && jsonnet "$file" 2>&1)"; then
    fail "$file does not evaluate: $got"
    return
  fi
  jq -e --arg v "$value" "$path == \$v" >/dev/null <<<"$got" ||
    fail "$file: $path is $(jq -c "$path" <<<"$got"), expected $(jq -n --arg v "$value" '$v')"
}

expect_absent() {
  local file="$1" path="$2" got
  got="$(cd "$dir" && jsonnet "$file" 2>/dev/null)" || return 0
  jq -e "$path == null" >/dev/null <<<"$got" ||
    fail "$file: $path is $(jq -c "$path" <<<"$got"), expected absent"
}

formatted() {
  (cd "$dir" && jsonnetfmt --test "$1") || fail "$1 is not jsonnetfmt-clean"
}

# --- gen-forge --------------------------------------------------------------
fixture forge
mkdir -p "$dir/.build"
jq -n '{workloads: [
  {id: "carried", upstream: {repo: "https://github.com/o/carried"}},
  {id: "fresh", upstream: {repo: "https://github.com/o/fresh"}},
  {id: "script", upstream: {repo: "https://github.com/o/script"}}
]}' >"$dir/.build/catalog.json"
jq -n --arg name "$apostrophe$backslash$quote$newline" --arg license "$apostrophe" --arg homepage "$payload" \
  '{id: 1, name: $name, license: {spdx_id: $license}, homepage: $homepage, archived: false}' >"$dir/stub/curl/fresh"
jq -n '{id: 2, name: "script", license: {spdx_id: "MIT"}, homepage: "javascript:alert(1)", archived: false}' >"$dir/stub/curl/script"
jq -n --arg name "$apostrophe$newline" --arg homepage "$payload" \
  '{carried: {name: $name, homepage: $homepage, archived: true}}' >"$dir/catalog/forge.gen.libsonnet"
if run_generator gen-forge.sh GITHUB_TOKEN=stub WORKLOADS="fresh script"; then
  f=catalog/forge.gen.libsonnet
  formatted "$f"
  expect "$f" '.fresh.name' "$apostrophe$backslash$quote$newline"
  expect "$f" '.fresh.license' "$apostrophe"
  expect "$f" '.fresh.homepage' "$payload"
  expect "$f" '.carried.name' "$apostrophe$newline"
  expect "$f" '.carried.homepage' "$payload"
  expect "$f" '.carried.archived | tostring' "true"
  expect_absent "$f" '.script.homepage'
fi

# --- gen-upstream -----------------------------------------------------------
fixture upstream
mkdir -p "$dir/workloads/carried" "$dir/workloads/fresh"
echo 'docker.io/library/carried:1' >"$dir/workloads/carried/s.image"
echo 'docker.io/library/fresh:1' >"$dir/workloads/fresh/s.image"
jq -n --arg title "$apostrophe$backslash$quote$newline" --arg url "$payload" '{Labels: {
  "org.opencontainers.image.licenses": "MIT",
  "org.opencontainers.image.title": $title,
  "org.opencontainers.image.source": $url,
  "org.opencontainers.image.url": $url
}}' >"$dir/stub/skopeo.json"
jq -n --arg title "$apostrophe$newline" --arg source "$payload" \
  '{carried: {title: $title, source: $source}}' >"$dir/catalog/upstream.gen.libsonnet"
if run_generator gen-upstream.sh WORKLOADS=fresh; then
  f=catalog/upstream.gen.libsonnet
  formatted "$f"
  expect "$f" '.fresh.title' "$apostrophe$backslash$quote$newline"
  expect "$f" '.fresh.source' "$payload"
  expect "$f" '.fresh.homepage' "$payload"
  expect "$f" '.fresh.license' "MIT"
  expect "$f" '.carried.title' "$apostrophe$newline"
  expect "$f" '.carried.source' "$payload"
fi

# --- gen-signatures and gen-architectures ------------------------------------
# Both enumerate stages with git ls-files, so their fixtures are repositories.
pinned_fixture() {
  fixture "$1"
  mkdir -p "$dir/workloads/carried" "$dir/workloads/fresh"
  local digest
  digest="sha256:$(printf '%064d' 0)"
  echo "docker.io/library/carried:1@$digest" >"$dir/workloads/carried/s.image"
  echo "docker.io/library/fresh:1@$digest" >"$dir/workloads/fresh/s.image"
  git -C "$dir" init --quiet
  git -C "$dir" add workloads
}

pinned_fixture signatures
identity="$tight_payload$apostrophe$backslash/.github/workflows/release.yml@refs/tags/v1"
printf '{"verificationMaterial":{"certificate":{"rawBytes":"%s"}}}\n' "$(printf 'der' | base64)" >"$dir/stub/bundle.json"
cat >"$dir/stub/cert.txt" <<EOF
        X509v3 Subject Alternative Name: critical
            URI:$identity
        1.3.6.1.4.1.57264.1.1:
            https://token.actions.githubusercontent.com
        1.3.6.1.4.1.57264.1.12:
            ..$tight_payload
EOF
jq -n --arg identity "$apostrophe$backslash$tight_payload" \
  '{"carried/s": {digest: "sha256:1", signed: true, identity: $identity}}' >"$dir/catalog/signatures.gen.libsonnet"
if run_generator gen-signatures.sh STAGES=fresh/s; then
  f=catalog/signatures.gen.libsonnet
  formatted "$f"
  expect "$f" '.["fresh/s"].identity' "$identity"
  expect "$f" '.["fresh/s"].issuer' "https://token.actions.githubusercontent.com"
  expect "$f" '.["fresh/s"].sourceRepository' "$tight_payload"
  expect "$f" '.["fresh/s"].signed | tostring' "true"
  expect "$f" '.["carried/s"].identity' "$apostrophe$backslash$tight_payload"
fi

pinned_fixture architectures
jq -n --arg arch "$apostrophe$backslash" \
  '{manifests: [{platform: {os: "linux", architecture: $arch}}]}' >"$dir/stub/skopeo-raw.json"
jq -n --arg arch "$payload" \
  '{"carried/s": {digest: "sha256:1", architectures: [$arch]}}' >"$dir/catalog/architectures.gen.libsonnet"
if run_generator gen-architectures.sh STAGES=fresh/s; then
  f=catalog/architectures.gen.libsonnet
  formatted "$f"
  expect "$f" '.["fresh/s"].architectures[0]' "$apostrophe$backslash"
  expect "$f" '.["carried/s"].architectures[0]' "$payload"
  expect "$f" '.["carried/s"].digest' "sha256:1"
fi

if [ "$failures" -gt 0 ]; then
  echo "::error::$failures generator checks failed: a fetched value must be written as data, never as source" >&2
  exit 1
fi
echo "ok: the catalogue generators write fetched and carried values as data"
