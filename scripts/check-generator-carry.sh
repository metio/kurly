# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# What gen-scorecard and gen-upstream carry from one run to the next. Both ask a
# network service about hundreds of workloads, take WORKLOADS=… to ask a subset,
# and resume from a partial file when interrupted, so the facts a run did NOT
# ask about are exactly the ones a defect loses without anybody noticing.
#
# Each case runs the real generator inside a throwaway fixture with stub curl,
# skopeo and sleep first on PATH, so the network is unreachable by construction.
# A stub logs every key it was asked for to calls.log and answers from a table
# in the fixture; the cases then read the generated file through jsonnet.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
scorecard="$here/gen-scorecard.sh"
upstream="$here/gen-upstream.sh"

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
failures=0

fail() {
  echo "::error::$1: $2" >&2
  failures=$((failures + 1))
}

# A fixture: a directory with the stubs on its own bin/ and an empty answer
# table. Stubs read FIX to find it, since they run with the fixture as cwd.
fixture() {
  local fix="$root/$1"
  mkdir -p "$fix/bin" "$fix/curl" "$fix/skopeo" "$fix/catalog" "$fix/.build"
  : > "$fix/calls.log"

  # curl: answers the deps.dev project key from curl/<key with / as _>, whose
  # first line is the HTTP status or `fail` for a connection failure.
  cat > "$fix/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="" writeout=""
while [ $# -gt 0 ]; do
  case "$1" in
    --write-out | -w) writeout="$2"; shift ;;
    --max-time) shift ;;
    https://*) url="$1" ;;
  esac
  shift
done
key="${url#https://api.deps.dev/v3alpha/projects/}"
key="${key//%2F//}"
echo "$key" >> "$FIX/calls.log"
answer="$FIX/curl/${key//\//_}"
[ -f "$answer" ] || exit 7
status="$(head -n 1 "$answer")"
[ "$status" != fail ] || exit 7
tail -n +2 "$answer"
[ -z "$writeout" ] || printf '\n%s' "$status"
EOF

  # skopeo: answers an image reference from skopeo/<ref with / : @ as _>, and
  # fails when there is no answer. On the call numbered in killat, or for the
  # reference named in killref, it kills the generator whose pid is in pid —
  # an interruption at a chosen point of the sweep.
  cat > "$fix/bin/skopeo" <<'EOF'
#!/usr/bin/env bash
ref=""
for a in "$@"; do case "$a" in docker://*) ref="${a#docker://}" ;; esac; done
echo "$ref" >> "$FIX/calls.log"
n="$(wc -l < "$FIX/calls.log" | tr -d ' ')"
if { [ -f "$FIX/killat" ] && [ "$(cat "$FIX/killat")" = "$n" ]; } \
  || { [ -f "$FIX/killref" ] && [ "$(cat "$FIX/killref")" = "$ref" ]; }; then
  while [ ! -s "$FIX/pid" ]; do /bin/sleep 0.1; done
  kill -9 "$(cat "$FIX/pid")"
  exit 1
fi
safe="${ref//\//_}"; safe="${safe//:/_}"; safe="${safe//@/_}"
[ -f "$FIX/skopeo/$safe" ] || exit 1
cat "$FIX/skopeo/$safe"
EOF

  # The back-off between inspects is seconds of nothing here.
  printf '#!/bin/sh\nexit 0\n' > "$fix/bin/sleep"
  chmod +x "$fix/bin/"*
  echo "$fix"
}

# Runs a generator in a fixture with the given environment assignments;
# stdout+stderr go to out.log, the exit code to rc. The generator writes its own
# pid first, so the skopeo stub can kill exactly it.
run() {
  local fix="$1" gen="$2" rc=0
  shift 2
  rm -f "$fix/pid"
  (cd "$fix" && env FIX="$fix" PATH="$fix/bin:$PATH" "$@" \
    bash -c 'echo $$ > "$FIX/pid"; exec bash "$0"' "$gen" > "$fix/out.log" 2>&1) 2>/dev/null || rc=$?
  echo "$rc" > "$fix/rc"
}

rc() { cat "$1/rc"; }
asked() { grep -Fxq -- "$2" "$1/calls.log"; }
# The generated file as JSON, or nothing when it does not evaluate.
evaluated() { jsonnet "$1" 2>/dev/null || true; }
check() { jq -e "$2" >/dev/null 2>&1 <<<"$1"; }
# The partial closed the way the generators close it.
closed() {
  local f
  f="$(mktemp)"
  cat "$1" > "$f"
  printf '}\n' >> "$f"
  jsonnet "$f" 2>/dev/null || echo 'null'
  rm -f "$f"
}

# ---------------------------------------------------------------- gen-scorecard

# A deps.dev answer for a project with a Scorecard.
scored() {
  printf '200\n{"projectKey":{"id":"%s"},"starsCount":1,"scorecard":{"overallScore":%s,"date":"2026-01-01T00:00:00Z","repository":{"commit":"c0ffee"},"checks":[{"name":"Maintained","score":10},{"name":"Code-Review","score":0}]}}' "$1" "$2"
}
entry() { printf '{"repo":"%s","score":%s,"date":"2025-01-01","commit":"old","stars":1,"checks":{"Maintained":1}}' "$1" "$2"; }
catalog() {
  local fix="$1"
  shift
  printf '%s\n' "$@" | jq -R 'split("=") | {id: .[0], upstream: {repo: ("https://" + .[1])}}' \
    | jq -s '{workloads: .}' > "$fix/.build/catalog.json"
}
sc="catalog/scorecard.gen.libsonnet"

# S1: a subset run keeps the workloads outside the subset, unasked.
f="$(fixture s1)"
catalog "$f" a=github.com/x/a b=github.com/x/b
jq -n "{a: $(entry github.com/x/a 5), b: $(entry github.com/x/b 7)}" > "$f/$sc"
scored github.com/x/a 6 > "$f/curl/github.com_x_a"
run "$f" "$scorecard" WORKLOADS=a
out="$(evaluated "$f/$sc")"
check "$out" '.a.score == 6 and .b.score == 7' || fail S1 "WORKLOADS=a must refresh a and keep b: $out"
! asked "$f" github.com/x/b || fail S1 "b is outside the subset and must not be asked"

# S2: a project deps.dev did not answer keeps its entry, and is named.
for how in fail 503; do
  f="$(fixture "s2-$how")"
  catalog "$f" a=github.com/x/a b=github.com/x/b
  jq -n "{a: $(entry github.com/x/a 5), b: $(entry github.com/x/b 7)}" > "$f/$sc"
  scored github.com/x/a 6 > "$f/curl/github.com_x_a"
  printf '%s\n{"error":"unavailable"}' "$how" > "$f/curl/github.com_x_b"
  run "$f" "$scorecard"
  out="$(evaluated "$f/$sc")"
  check "$out" '.a.score == 6 and .b.score == 7' || fail "S2 ($how)" "an unanswered b must keep its entry: $out"
  grep -q '::warning::.*\bb\b' "$f/out.log" || fail "S2 ($how)" "an unanswered b must be named in a warning"
  [ "$(rc "$f")" = 0 ] || fail "S2 ($how)" "exit $(rc "$f"), want 0"
done

# S3: deps.dev answering that it does not know a project, or knows it without
# a Scorecard, is an answer — the stale score goes.
f="$(fixture s3)"
catalog "$f" c=github.com/x/c d=github.com/x/d
jq -n "{c: $(entry github.com/x/c 5), d: $(entry github.com/x/d 7)}" > "$f/$sc"
printf '404\n{"error":"not found"}' > "$f/curl/github.com_x_c"
printf '200\n{"projectKey":{"id":"github.com/x/d"},"starsCount":1}' > "$f/curl/github.com_x_d"
run "$f" "$scorecard"
out="$(evaluated "$f/$sc")"
check "$out" 'has("c") or has("d") | not' || fail S3 "a 404 and a 200 without a scorecard must drop: $out"

# S4: an entry for a workload the catalogue no longer lists is not carried.
f="$(fixture s4)"
catalog "$f" a=github.com/x/a
jq -n "{a: $(entry github.com/x/a 5), z: $(entry github.com/x/z 7)}" > "$f/$sc"
scored github.com/x/a 6 > "$f/curl/github.com_x_a"
run "$f" "$scorecard"
out="$(evaluated "$f/$sc")"
check "$out" '(has("z") | not) and .a.score == 6' || fail S4 "a removed workload must not be carried: $out"

# S5: a resumed run skips what the partial answered, writes it once, keeps an
# unanswered project, and removes the partial.
f="$(fixture s5)"
catalog "$f" a=github.com/x/a b=github.com/x/b
jq -n "{a: $(entry github.com/x/a 5), b: $(entry github.com/x/b 7)}" > "$f/$sc"
printf "{\n  a: %s,\n" "$(entry github.com/x/a 9)" > "$f/$sc.partial"
run "$f" "$scorecard"
out="$(evaluated "$f/$sc")"
check "$out" '.a.score == 9 and .b.score == 7' || fail S5 "resume must keep the partial's a and the unanswered b: $out"
! asked "$f" github.com/x/a || fail S5 "a was answered by the interrupted run and must not be asked"
[ "$(grep -c "^  a:" "$f/$sc" || true)" = 1 ] || fail S5 "a must be written exactly once"
[ ! -e "$f/$sc.partial" ] || fail S5 "a completed run must remove the partial"

# S6: carrying everything reproduces the committed file byte for byte.
f="$(fixture s6)"
jsonnet "$repo/$sc" | jq '{workloads: (to_entries | map({id: .key, upstream: {repo: ("https://" + .value.repo)}}))}' > "$f/.build/catalog.json"
cp "$repo/$sc" "$f/$sc"
run "$f" "$scorecard" WORKLOADS=__none__
cmp -s "$repo/$sc" "$f/$sc" || fail S6 "WORKLOADS=__none__ must reproduce $sc byte for byte"
[ ! -s "$f/calls.log" ] || fail S6 "WORKLOADS=__none__ must ask nothing"

# ---------------------------------------------------------------- gen-upstream

up="catalog/upstream.gen.libsonnet"
image() {
  mkdir -p "$1/workloads/$2"
  echo "registry.test/$2:1" > "$1/workloads/$2/s.image"
}
labelled() { printf '{"Labels":{"org.opencontainers.image.licenses":"%s"}}' "$3" > "$1/skopeo/registry.test_$2_1"; }
uentry() { printf '{"license":"%s"}' "$1"; }
upartial() {
  local fix="$1"
  shift
  printf '// header\n{\n' > "$fix/$up.partial"
  for id in "$@"; do printf "  '%s': {\n    license: 'MIT',\n  },\n" "$id" >> "$fix/$up.partial"; done
}

# U1: a resumed run asks only what the partial does not hold.
f="$(fixture u1)"
for id in a1 a2 b1; do image "$f" "$id"; labelled "$f" "$id" Apache-2.0; done
upartial "$f" a1 a2
run "$f" "$upstream"
out="$(evaluated "$f/$up")"
[ "$(cat "$f/calls.log")" = "registry.test/b1:1" ] || fail U1 "resume must ask only b1, asked: $(paste -sd' ' - < "$f/calls.log")"
check "$out" '.a1.license == "MIT" and .a2.license == "MIT" and .b1.license == "Apache-2.0"' || fail U1 "all three must be written: $out"

# U2: a second interruption keeps what the first one answered.
f="$(fixture u2)"
for id in a1 a2 b1 b2; do image "$f" "$id"; labelled "$f" "$id" Apache-2.0; done
upartial "$f" a1 a2
echo 2 > "$f/killat"
run "$f" "$upstream"
part="$(closed "$f/$up.partial")"
check "$part" 'has("a1") and has("a2") and has("b1")' || fail U2 "the partial must hold a1, a2 and b1 after a second interruption: $part"

# U3: WORKLOADS matches ids exactly, so calibre-web does not pull in calibre.
f="$(fixture u3)"
for id in calibre calibre-web; do image "$f" "$id"; labelled "$f" "$id" GPL-3.0-only; done
jq -n "{calibre: $(uentry MIT), \"calibre-web\": $(uentry MIT)}" > "$f/$up"
run "$f" "$upstream" WORKLOADS=calibre-web
out="$(evaluated "$f/$up")"
[ "$(cat "$f/calls.log")" = "registry.test/calibre-web:1" ] || fail U3 "only calibre-web must be asked, asked: $(paste -sd' ' - < "$f/calls.log")"
check "$out" '.calibre.license == "MIT" and .["calibre-web"].license == "GPL-3.0-only"' || fail U3 "calibre must be carried unchanged: $out"

# U4: a workload whose registry did not answer is not recorded as answered, so
# a resumed run asks it again and still fails, naming it.
f="$(fixture u4)"
for id in a u w; do image "$f" "$id"; done
labelled "$f" a MIT
labelled "$f" w MIT
rm "$f/skopeo/registry.test_w_1"
jq -n "{u: $(uentry BSD-3-Clause)}" > "$f/$up"
echo "registry.test/w:1" > "$f/killref"
run "$f" "$upstream"
part="$(closed "$f/$up.partial")"
check "$part" 'has("a") and (has("u") | not)' || fail U4 "the partial must hold a and not the unreachable u: $part"
rm "$f/killref"
labelled "$f" w MIT
: > "$f/calls.log"
run "$f" "$upstream"
out="$(evaluated "$f/$up")"
asked "$f" registry.test/u:1 || fail U4 "the resumed run must ask u again"
[ "$(rc "$f")" = 1 ] || fail U4 "exit $(rc "$f"), want 1"
grep -q '::error::registry unreachable for: u' "$f/out.log" || fail U4 "u must be named in the error"
check "$out" '.u.license == "BSD-3-Clause" and .a.license == "MIT" and .w.license == "MIT"' || fail U4 "u must keep its previous entry: $out"

# U5: a partial cut off mid-entry is discarded with a notice, not trusted.
f="$(fixture u5)"
for id in a1 b1; do image "$f" "$id"; labelled "$f" "$id" MIT; done
printf "// header\n{\n  'a1': {\n    license: 'MI" > "$f/$up.partial"
run "$f" "$upstream"
out="$(evaluated "$f/$up")"
grep -q 'does not parse' "$f/out.log" || fail U5 "a broken partial must be reported"
[ "$(rc "$f")" = 0 ] || fail U5 "exit $(rc "$f"), want 0: $(tail -n 3 "$f/out.log")"
check "$out" '.a1.license == "MIT" and .b1.license == "MIT"' || fail U5 "the run must complete: $out"

# U6: carrying everything reproduces the committed file byte for byte.
f="$(fixture u6)"
(cd "$repo" && find workloads -mindepth 2 -maxdepth 2 -name '*.image') | while read -r img; do
  mkdir -p "$f/$(dirname "$img")"
  cp "$repo/$img" "$f/$img"
done
cp "$repo/$up" "$f/$up"
run "$f" "$upstream" WORKLOADS=__none__
cmp -s "$repo/$up" "$f/$up" || fail U6 "WORKLOADS=__none__ must reproduce $up byte for byte"
[ ! -s "$f/calls.log" ] || fail U6 "WORKLOADS=__none__ must ask nothing"

# Every generated file that exists must be formatted as check-fmt demands.
for g in "$root"/*/catalog/*.gen.libsonnet; do
  [ -f "$g" ] || continue
  jsonnetfmt --test "$g" || fail fmt "${g#"$root"/} is not jsonnetfmt-clean"
done

[ "$failures" = 0 ] || { echo "::error::${failures} generator carry case(s) failed" >&2; exit 1; }
echo "ok: gen-scorecard and gen-upstream carry exactly what they did not ask"
