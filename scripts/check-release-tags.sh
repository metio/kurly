# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Release units are named so that one is a prefix of another (calibre,
# calibre-web, calibre-web-automated; nginx, nginx-proxy-manager) and some end in
# a number (pigallery-2), so the lookup of a unit's tags must match
# `<unit>-<calver>` exactly and order by version. This builds a throwaway
# repository whose tags exercise each of those traps, with commit dates that
# disagree with the version order, and asks both the helper and stamp-catalog.
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="${root}/scripts/release-tag.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
failed=0

expect() {
  local what="$1" want="$2" got="$3"
  if [ "$want" == "$got" ]; then
    echo "ok: ${what}"
  else
    echo "::error::${what}: expected '${want}', got '${got}'"
    failed=1
  fi
}

repo="${work}/repo"
git init -q "$repo"
cd "$repo" || exit 1
tag_at() {
  local tag="$1" date="$2"
  GIT_COMMITTER_DATE="${date}T12:00:00Z" GIT_AUTHOR_DATE="${date}T12:00:00Z" \
    git -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "$tag"
  git tag "$tag"
}
tag_at calibre-2026.7.20180320 2026-07-20
tag_at calibre-web-2026.10.1 2026-07-01
tag_at calibre-web-2026.8.2180959 2026-08-02
tag_at calibre-2026.8.3004614 2026-08-03
tag_at calibre-2026.8.14175551 2026-08-14
tag_at calibre-web-automated-2026.8.14175551 2026-08-14
tag_at pigallery-2-2026.8.14175551 2026-08-14
tag_at library-2026.11.1132209 2026-08-20
tag_at nginx-proxy-manager-2026.9.1 2026-09-01
tag_at calibre-web-2026.9.1 2026-09-01

# Under the flags the breto command runs it with.
helper() { bash -euo pipefail "$helper" "$@"; }
# The output and the exit status, for the cases where both are the contract.
outcome() {
  local out rc=0
  out="$(helper "$@" 2>/dev/null)" || rc=$?
  printf '%s|%s' "$rc" "$out"
}
previous() { helper previous "$@" 2>/dev/null; }

expect "previous calibre" calibre-2026.8.14175551 "$(previous calibre)"
expect "previous calibre excluding this run's version" calibre-2026.8.3004614 "$(previous calibre 2026.8.14175551)"
expect "previous calibre-web orders by version, not commit date" calibre-web-2026.10.1 "$(previous calibre-web)"
expect "previous calibre-web-automated" calibre-web-automated-2026.8.14175551 "$(previous calibre-web-automated)"
expect "previous nginx (never released) exits 0 with no output" "0|" "$(outcome previous nginx)"
expect "previous pigallery (never released) exits 0 with no output" "0|" "$(outcome previous pigallery)"
expect "previous pigallery-2" pigallery-2-2026.8.14175551 "$(previous pigallery-2)"

pattern="$(helper pattern calibre 2>/dev/null)"
expect "pattern calibre names exactly calibre's tags" \
  "calibre-2026.7.20180320 calibre-2026.8.14175551 calibre-2026.8.3004614" \
  "$(git tag --list | { grep -E -- "$pattern" || true; } | sort | paste -sd' ' -)"

for bad in '' 'cal.ibre'; do
  for sub in previous pattern; do
    expect "${sub} refuses the unit name '${bad}' with exit 2" "2|" "$(outcome "$sub" "$bad")"
  done
done

# stamp-catalog end to end, against a stub registry.
mkdir -p .build "${work}/bin"
for w in calibre calibre-web calibre-web-automated nginx; do mkdir -p "workloads/${w}"; done
catalog='{"workloads":[{"id":"calibre"},{"id":"calibre-web"},{"id":"calibre-web-automated"},{"id":"nginx"}]}'
printf '#!/bin/sh\necho sha256:%064d\n' 0 > "${work}/bin/skopeo"
chmod +x "${work}/bin/skopeo"

stamp() {
  printf '%s\n' "$catalog" > .build/catalog.json
  PATH="${work}/bin:${PATH}" VERSION=2026.12.1 RELEASED="$1" \
    bash -euo pipefail "${root}/scripts/stamp-catalog.sh" >/dev/null 2>&1
}
tagof() { jq -r --arg id "$1" '.workloads[] | select(.id == $id) | .artifact.tag // "none"' .build/catalog.json; }

stamp 'library calibre-web'
expect "stamp (calibre-web released): calibre" 2026.8.14175551 "$(tagof calibre)"
expect "stamp (calibre-web released): calibre-web" 2026.12.1 "$(tagof calibre-web)"
expect "stamp (calibre-web released): calibre-web-automated" 2026.8.14175551 "$(tagof calibre-web-automated)"
expect "stamp (calibre-web released): nginx" none "$(tagof nginx)"
expect "stamp (calibre-web released): library" 2026.12.1 "$(jq -r '.library.tag' .build/catalog.json)"

# A released list larger than a pipe buffer, with the units asked about in front,
# so that a membership test which stops reading at its match is still a match.
stamp "library calibre-web $(seq -f 'filler-%05g' 1 6000 | paste -sd' ' -)"
expect "stamp (long released list): calibre" 2026.8.14175551 "$(tagof calibre)"
expect "stamp (long released list): calibre-web" 2026.12.1 "$(tagof calibre-web)"
expect "stamp (long released list): library" 2026.12.1 "$(jq -r '.library.tag' .build/catalog.json)"

stamp ''
expect "stamp (nothing released): calibre" 2026.8.14175551 "$(tagof calibre)"
expect "stamp (nothing released): library" 2026.11.1132209 "$(jq -r '.library.tag' .build/catalog.json)"

[ "$failed" = 0 ] || exit 1
echo "ok: every release unit's tags are named exactly"
