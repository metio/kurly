# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# verify.sh is the local stand-in for the PR gate, so it and verify.yml must run
# the same check-* gates: one only CI runs fails a pull request nobody could
# reproduce, one only verify.sh runs guards nothing that merges. The ci-* gates
# are bundled differently on each side (individually here, `ci-lint` in CI) and
# renovate runs only in CI, so only check-* is compared.

gates_of() { # <file> — the check-* commands named on its non-comment lines
  grep -vE '^[[:space:]]*#' "$1" \
    | grep -oE '(^|[^a-z-])check-[a-z-]+' | grep -oE 'check-[a-z-]+' \
    | grep -vx 'check-gates\.sh' | sort -u || true
}

local_gates="$(gates_of scripts/verify.sh)"
ci_gates="$(gates_of .github/workflows/verify.yml)"
for side in local_gates ci_gates; do
  if [ -z "${!side}" ]; then
    echo "::error::check-gates found no check-* gate in ${side%_gates} list" >&2
    exit 1
  fi
done

only_local="$(comm -23 <(printf '%s\n' "$local_gates") <(printf '%s\n' "$ci_gates"))"
only_ci="$(comm -13 <(printf '%s\n' "$local_gates") <(printf '%s\n' "$ci_gates"))"
if [ -n "$only_local" ] || [ -n "$only_ci" ]; then
  [ -z "$only_local" ] || echo "::error::only scripts/verify.sh runs: $(tr '\n' ' ' <<<"$only_local")" >&2
  [ -z "$only_ci" ] || echo "::error::only .github/workflows/verify.yml runs: $(tr '\n' ' ' <<<"$only_ci")" >&2
  exit 1
fi
echo "verify.sh and verify.yml run the same gates: $(tr '\n' ' ' <<<"$local_gates")"
