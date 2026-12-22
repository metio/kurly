#!/usr/bin/env bash
# SPDX-FileCopyrightText: The kurly Authors
# SPDX-License-Identifier: 0BSD

# Offline test of hack/trademark-probe.sh: the real probe runs against a stub
# curl that answers like GitHub does, so its logic is exercised without the
# network it normally reaches.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# The stub emulates curl -f: an HTTP error yields no output and exit 22, while
# without -f the body is what raw.githubusercontent.com returns for a missing
# path. A URL it does not know is logged as unexpected and fails, so the test
# can never reach the network.
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
fail=0
for a in "$@"; do
  case "$a" in --*) ;; -*f*) fail=1 ;; esac
done
url="${*: -1}"
missing() { if [ "$fail" = 1 ]; then exit 22; fi; printf '404: Not Found'; exit 0; }
case "$url" in
  https://api.github.com/repos/acme/widget/contents)
    printf '%s' '[{"name":"branding","type":"dir","html_url":"https://github.com/acme/widget/tree/dev/branding"},{"name":"TRADEMARK.md","type":"file","html_url":"https://github.com/acme/widget/blob/dev/TRADEMARK.md"}]' ;;
  https://api.github.com/repos/acme/dironly/contents)
    printf '%s' '[{"name":"branding","type":"dir","html_url":"https://github.com/acme/dironly/tree/dev/branding"},{"name":"README.md","type":"file","html_url":"https://github.com/acme/dironly/blob/dev/README.md"}]' ;;
  https://widget.example) printf '<html><body>no links</body></html>' ;;
  https://raw.githubusercontent.com/* | https://api.github.com/repos/*/readme) missing ;;
  *) printf '%s\n' "$url" >> "$STUB_UNEXPECTED"; exit 22 ;;
esac
STUB
chmod +x "$tmp/bin/curl"

cat > "$tmp/catalog.json" <<'JSON'
{"workloads":[
  {"id":"widget","upstream":{"homepage":"https://widget.example","repo":"https://github.com/acme/widget"}},
  {"id":"dironly","upstream":{"homepage":"https://widget.example","repo":"https://github.com/acme/dironly"}},
  {"id":"nohome","upstream":{"repo":"https://github.com/acme/widget"}}
]}
JSON

: > "$tmp/unexpected"
PATH="$tmp/bin:$PATH" STUB_UNEXPECTED="$tmp/unexpected" CAT="$tmp/catalog.json" OUT="$tmp/out.jsonl" \
  bash hack/trademark-probe.sh > /dev/null

failed=0
expect() {
  local id="$1" want="$2" got
  got="$(jq -c --arg id "$id" 'select(.id == $id) | .policy' "$tmp/out.jsonl")"
  if [ "$got" != "$want" ]; then
    echo "::error::trademark-probe: ${id} recorded policy ${got:-<no line>}, expected ${want}"
    failed=1
  fi
}
expect widget '"https://github.com/acme/widget/blob/dev/TRADEMARK.md"'
expect dironly 'null'
expect nohome '"https://github.com/acme/widget/blob/dev/TRADEMARK.md"'
if [ "$(jq -r 'select(.id == "widget") | .via' "$tmp/out.jsonl")" != repo-file ]; then
  echo "::error::trademark-probe: widget was not recorded via repo-file"
  failed=1
fi
if [ -s "$tmp/unexpected" ]; then
  echo "::error::trademark-probe fetched URLs the test does not expect:"
  cat "$tmp/unexpected"
  failed=1
fi
[ "$failed" = 0 ] || exit 1
echo "ok: trademark-probe records only repository files, by their own html_url"
