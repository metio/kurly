# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# The tags of one release unit.
release_tag_pattern() {
  printf '^%s-\n' "$1"
}

release_tag_previous() {
  git tag --list "${1}-*" --sort=-creatordate | head -1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cmd="${1:-}"; shift || true
  case "$cmd" in
    pattern) release_tag_pattern "$@" ;;
    previous) release_tag_previous "$@" ;;
    *) echo "usage: release-tag pattern <unit> | previous <unit> [<version>]" >&2; exit 2 ;;
  esac
fi
