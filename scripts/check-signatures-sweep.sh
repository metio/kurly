#!/usr/bin/env bash
# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Drives gen-signatures offline against eight fake workloads, with cosign and
# openssl stubbed so every stage takes the signed path, and checks the file it
# writes. The sweep runs its stages in parallel workers; a slowed printf makes
# every write of an entry yield to the other workers, so an output that lets
# one stage's writes land inside another's entry is caught on every run instead
# of on an unlucky one.
set -euo pipefail

gen="$(cd "$(dirname "$0")" && pwd)/gen-signatures.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin" "$work/repo/catalog"
cat >"$work/bin/cosign" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  verify)
    ref="${*: -1}"
    if [ -n "${STUB_UNSIGNED:-}" ] && grep -qxF -- "$ref" "$STUB_UNSIGNED"; then
      echo 'Error: no signatures found' >&2
      exit 1
    fi
    exit 0 ;;
  download) echo '{"verificationMaterial":{"certificate":{"rawBytes":"AAAA"}}}' ;;
esac
EOF
cat >"$work/bin/openssl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null || true
cat <<'TEXT'
            X509v3 Subject Alternative Name: critical
                URI:https://github.com/example/project/.github/workflows/release.yml@refs/tags/v1.0.0
            1.3.6.1.4.1.57264.1.1:
                https://token.actions.githubusercontent.com
            1.3.6.1.4.1.57264.1.12:
                https://github.com/example/project
TEXT
EOF
chmod +x "$work/bin/cosign" "$work/bin/openssl"

cd "$work/repo"
git init -q
for i in 1 2 3 4 5 6 7 8; do
  mkdir -p "workloads/w${i}"
  printf 'example.test/w%s:1@sha256:%064d\n' "$i" "$i" >"workloads/w${i}/s.image"
done
git add -A

out=catalog/signatures.gen.libsonnet
identity='https://github.com/example/project/.github/workflows/release.yml@refs/tags/v1.0.0'
export PATH="$work/bin:$PATH"

run() { bash -euo pipefail "$gen" >/dev/null 2>"$work/stderr"; }
fail() {
  echo "::error::check-signatures-sweep: $*"
  cat "$work/stderr" >&2 || true
  exit 1
}

# Case 1: parallel workers with every write slowed still give well-formed entries.
(
  # shellcheck disable=SC2059
  printf() {
    builtin printf "$@"
    sleep 0.05
  }
  export -f printf
  run
) || fail "the sweep failed under slowed writes"
jsonnet "$out" | jq -e --arg id "$identity" '
  (keys | length) == 8 and all(.[];
    .signed == true and .identity == $id
    and .issuer == "https://token.actions.githubusercontent.com"
    and .sourceRepository == "https://github.com/example/project")' >/dev/null ||
  fail "interleaved or missing entries in $out"
cp "$out" "$work/good"

# Case 2: a STAGES run re-asks one stage and carries the other seven.
cat workloads/w1/s.image >"$work/unsigned"
STAGES=w1/s STUB_UNSIGNED="$work/unsigned" run || fail "the STAGES run failed"
jsonnet "$out" | jq -e '
  (keys | length) == 8 and .["w1/s"].signed == false
  and ([.[] | select(.signed == true)] | length) == 7' >/dev/null ||
  fail "a STAGES run did not keep the other entries"

# Case 3: an unparsable previous file is refused, not treated as empty.
echo '{ broken' >"$out"
cp "$out" "$work/broken"
if STAGES=w1/s run; then fail "an unparsable previous file was accepted"; fi
cmp -s "$out" "$work/broken" || fail "an unparsable previous file was rewritten"

# Case 4: output that fails to format leaves the committed file as it was.
cp "$work/good" "$out"
printf '#!/usr/bin/env bash\nexit 1\n' >"$work/bin/jsonnetfmt"
chmod +x "$work/bin/jsonnetfmt"
if run; then fail "a failed format step was reported as success"; fi
cmp -s "$out" "$work/good" || fail "a failed format step replaced $out"

echo "ok: gen-signatures writes whole entries and replaces its file only with output that parses"
