# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The tags of one release unit, which are exactly `<unit>-<calver>`. Unit names
# are prefixes of each other (calibre, calibre-web, calibre-web-automated) and
# some end in a number (pigallery-2), so neither `<unit>-` nor `<unit>-[0-9]`
# names one unit's tags: the calver is anchored whole. Tags are ordered by
# version, never by creatordate, because a lightweight tag's date is its
# commit's and two releases cut from one commit tie.
#
# Sourced, this defines the functions; run, it dispatches
# `pattern <unit>` and `previous <unit> [<version>]` to them.

release_tag_unit_ok() {
  if [[ ! "${1:-}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    echo "release-tag: '${1:-}' is not a release unit name" >&2
    return 2
  fi
}

# An ERE that grep -E and git-cliff's Rust regex read the same way.
release_tag_pattern() {
  release_tag_unit_ok "${1:-}" || return 2
  printf '^%s-[0-9]{4}\\.[0-9]+\\.[0-9]+$\n' "$1"
}

# The highest-versioned tag of exactly this unit, other than <unit>-<version>
# when a version is given (a re-run whose tag exists still gets the release
# before it), or nothing when the unit has never been released.
release_tag_previous() {
  local unit="${1:-}" version="${2:-}" pattern
  pattern="$(release_tag_pattern "$unit")" || return 2
  git tag --list --sort=-version:refname "${unit}-[0-9]*" \
    | { grep -E -- "$pattern" || true; } \
    | { grep -Fxv -- "${unit}-${version}" || true; } \
    | head -n1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cmd="${1:-}"
  shift || true
  case "$cmd" in
    pattern) release_tag_pattern "$@" ;;
    previous) release_tag_previous "$@" ;;
    *)
      echo "usage: release-tag pattern <unit> | previous <unit> [<version>]" >&2
      exit 2
      ;;
  esac
fi
