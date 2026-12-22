# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Asks deps.dev what the OpenSSF Scorecard says about each workload's UPSTREAM
# PROJECT, and writes the answers to catalog/scorecard.gen.libsonnet.
#
# THIS IS A FACT ABOUT THE PROJECT, NOT ABOUT THE IMAGE KURLY PINS, and that
# distinction is the reason it is a separate field rather than folded in with the
# others. `pss`, `posture` and `bsi` describe the manifest kurly renders;
# `signature` describes the specific bytes of a pinned image. A Scorecard score
# describes how the software is DEVELOPED — whether releases are signed, whether
# dependencies are pinned, whether a branch is protected, whether anybody has
# touched it lately. A consumer weighing "should we host this for a tenant" wants
# both halves and must not mistake one for the other.
#
# The score is anchored to what was measured: the date Scorecard ran and the
# commit it ran against are recorded beside it. Unlike a signature, the claim does
# not go stale the moment an image is bumped — it is about the repository — but a
# score from a year ago is a different statement from one from last week, so the
# date is published rather than hidden.
#
# THE LICENCE DEPS.DEV REPORTS IS DELIBERATELY IGNORED. kurly already derives the
# licence twice — from the image's own OCI label and from the project's forge —
# and a third source would only mean a third answer to reconcile. Ask this for
# what nothing else can answer.
#
# An absent entry means NOT ASKED, or a forge deps.dev does not index (it knows
# GitHub, GitLab and Bitbucket; the catalogue also carries Codeberg and a handful
# of self-hosted forges). It never means a bad score.
#
# Network-bound, like gen-forge and gen-architectures: run on demand or on a
# schedule, never in the per-PR gate.
set -euo pipefail

# The workload glob below expands in the shell's collation order, and a locale
# that ignores punctuation orders `calibre-web` after `calibre` where C orders it
# before — which would make the generated file differ between a contributor's
# machine and CI while saying the same thing.
export LC_ALL=C

# .build/catalog.json is a BUILD ARTIFACT with no committed copy, so a fresh
# checkout does not have one. Producing it here means this depends on the DATA it
# needs rather than on somebody having remembered to render it first.
[ -f .build/catalog.json ] || gen-catalog >/dev/null

only="$(printf '%s\n' "${WORKLOADS:-}" | tr ' ' '\n' | grep -v '^$' || true)"
out=catalog/scorecard.gen.libsonnet
# Written progressively next to the output: a sweep over five hundred projects is
# measured in minutes, and a run interrupted near the end must not throw away its
# answers. The partial holds ONLY answers a run obtained and is append-only, so
# a run interrupted twice keeps the first run's answers, and the next run asks
# only what is not in it. Entries carried from earlier runs — outside the
# requested subset, or a project deps.dev did not answer — are written once, when
# the run completes, so a resumed run asks an unanswered project again.
tmp="${out}.partial"
previous="$(mktemp)"
partial="$(mktemp)"
trap 'rm -f "$previous" "$partial"' EXIT

# Exact membership in a newline-separated list: `calibre` is not in
# `calibre-web`, which a word or prefix match says it is.
inList() { grep -Fxq -- "$1" <<<"$2"; }

closePartial() {
  [ -f "$tmp" ] || return 1
  cat "$tmp" > "$partial"
  printf '}\n' >> "$partial"
  jsonnet "$partial" 2>/dev/null
}

# A partial cut off in the middle of an entry no longer closes into an object,
# and an append-only file that is broken once stays broken. Start over.
if [ -f "$tmp" ] && ! closePartial >/dev/null; then
  echo "partial file ${tmp} does not parse; starting over" >&2
  rm -f "$tmp"
fi

{
  if [ -f "$out" ]; then jsonnet "$out" 2>/dev/null || echo '{}'; else echo '{}'; fi
  closePartial || echo '{}'
} | jq --slurp '.[0] * .[1]' > "$previous"

answered_already=""
if [ -f "$tmp" ]; then
  answered_already="$(closePartial | jq --raw-output 'keys[]')"
  [ -z "$answered_already" ] || echo "resuming: $(wc -l <<<"$answered_already" | tr -d ' ') workloads already answered by the interrupted run" >&2
fi

# One entry on one line, in a fixed field order with the checks sorted by name,
# every value through tojson: jsonnet sorts an object's fields when it reads a
# carried entry back, so only a canonical layout lets a carried entry come out
# exactly as it went in, and a subset run rewrite nothing but what it asked.
canonical='
  . as $e
  | ["repo","score","date","commit","stars","checks"] as $order
  | ($e + (if $e.checks then {checks: ($e.checks | to_entries | sort_by(.key) | from_entries)} else {} end)) as $e
  | [($order + (($e | keys) - $order))[] | select($e[.] != null) | "\(. | tojson): \($e[.] | tojson)"]
  | "{ " + join(", ") + " }"'

# One project, answered by deps.dev. Emits a JSON object, telling three answers
# apart: {"unreachable":true} when deps.dev did not answer (a transport failure,
# an unexpected status, a body that is not a project), {} when it answered with
# nothing to record (it does not know the project, or knows it without a
# Scorecard), and the entry otherwise. Only the first keeps the previous entry:
# a project that lost its Scorecard must not keep a stale score forever.
ask() {
  local url="$1" key="" response="" status="" body=""
  case "$url" in
    https://github.com/*) key="github.com/${url#https://github.com/}" ;;
    https://gitlab.com/*) key="gitlab.com/${url#https://gitlab.com/}" ;;
    https://bitbucket.org/*) key="bitbucket.org/${url#https://bitbucket.org/}" ;;
    # Every other forge — Codeberg, a self-hosted Forgejo, SourceForge — is not
    # indexed there. Left unasked rather than asked and misreported.
    *) echo '{}'; return 0 ;;
  esac
  key="${key%/}"
  key="${key%.git}"
  if ! response="$(curl --silent --show-error --location --max-time 30 --write-out '\n%{http_code}' \
    "https://api.deps.dev/v3alpha/projects/${key//\//%2F}" 2>/dev/null)"; then
    echo '{"unreachable":true}'
    return 0
  fi
  status="${response##*$'\n'}"
  body="${response%$'\n'*}"
  case "$status" in
    404) echo '{}'; return 0 ;;
    200) ;;
    *) echo '{"unreachable":true}'; return 0 ;;
  esac
  jq --exit-status '.projectKey.id' >/dev/null 2>&1 <<<"$body" || { echo '{"unreachable":true}'; return 0; }
  jq --compact-output '
    if .scorecard == null then {} else {
      repo: .projectKey.id,
      score: .scorecard.overallScore,
      date: (.scorecard.date | split("T")[0]),
      commit: .scorecard.repository.commit,
      stars: .starsCount,
      checks: (reduce (.scorecard.checks[]? | select(.score >= 0)) as $c ({}; . + { ($c.name): $c.score })),
    } end' <<<"$body"
}

# Every workload with an upstream, before any subset is taken: the output is
# written over this list, so an entry for a workload the catalogue no longer
# lists is not carried.
targets="$(jq --raw-output '.workloads[] | select(.upstream.repo != null) | "\(.id)\t\(.upstream.repo)"' .build/catalog.json | LC_ALL=C sort)"

header() {
  printf '// %s: The kurly Authors\n' 'SPDX-FileCopyrightText'
  printf '// %s: 0BSD\n\n' 'SPDX-License-Identifier'
  printf '// Generated by scripts/gen-scorecard.sh from deps.dev — do not edit;\n'
  printf '// regenerate with: gen-scorecard\n'
  printf '//\n'
  printf '// What the OpenSSF Scorecard says about each workload UPSTREAM PROJECT: the\n'
  printf '// overall score, the per-check scores behind it, and the date and commit the\n'
  printf '// scan ran against. A fact about how the software is DEVELOPED, not about the\n'
  printf '// image kurly pins or the manifest it renders.\n'
  printf '//\n'
  printf '// Absent means not asked, or a forge deps.dev does not index. Never a bad score.\n'
  printf '{\n'
}
[ -f "$tmp" ] || header > "$tmp"

asked=0
answered=0
outside=0
ids=""
carry=""
kept=""
while IFS=$'\t' read -r id repo; do
  [ -n "$id" ] || continue
  ids="${ids}${id}"$'\n'
  inList "$id" "$answered_already" && continue
  if [ -n "$only" ] && ! inList "$id" "$only"; then
    outside=$((outside + 1))
    carry="${carry}${id}"$'\n'
    continue
  fi
  asked=$((asked + 1))
  result="$(ask "$repo")"
  if [ "$result" = '{"unreachable":true}' ]; then
    kept="${kept}${id} "
    carry="${carry}${id}"$'\n'
  elif [ "$result" != "{}" ]; then
    printf "  %s: %s,\n" "$(jq --raw-output --null-input --arg id "$id" '$id | tojson')" "$(jq --raw-output "$canonical" <<<"$result")" >> "$tmp"
    answered=$((answered + 1))
  fi
done <<<"$targets"

{
  header
  jq --raw-output \
    --argjson fresh "$(closePartial)" \
    --argjson ids "$(printf '%s' "$ids" | jq -R . | jq -s .)" \
    --argjson carry "$(printf '%s' "$carry" | jq -R . | jq -s .)" '
    . as $previous
    | $ids[]
    | . as $id
    | ($fresh[$id] // (if ($carry | index([$id])) then $previous[$id] else null end)) as $e
    | select($e != null)
    | "  \($id | tojson): \($e | '"$canonical"'),"' "$previous"
  printf '}\n'
} > "${out}.next"
jsonnetfmt --in-place "${out}.next"
mv "${out}.next" "$out"
# Only once the output holds every answer may the partial go: a kill before this
# leaves a partial whose answers the next run resumes from.
rm -f "$tmp"

echo "wrote ${out}: asked ${asked} projects, ${answered} answered with a Scorecard, ${outside} carried outside WORKLOADS, $(wc -w <<<"$kept" | tr -d ' ') kept unanswered"
# A warning rather than a failure: this runs in the middle of the weekly
# catalogue refresh, and one deps.dev timeout must not stop the generators after
# it. A kept entry still names the date its scan ran, so it does not misstate
# its age.
[ -z "$kept" ] || {
  echo "::warning::deps.dev did not answer for: $(printf '%s\n' "$kept" | tr ' ' '\n' | grep -v '^$' | sort | paste -sd' ' -)"
  echo "::warning::their previous entries were kept — rerun once deps.dev answers"
}
exit 0
